import AppKit
import CoreFoundation
import Foundation
import GreencordFFI
import IOKit
import IOKit.usb
import XPC

/// On-demand USB helper launched by `launchd` via `LaunchEvents` (`com.apple.iokit.matching`)
/// when a matching Android USB device or MTP interface attaches — or directly with `--wait-mtp`
/// when Greencord closes because a plugged-in phone switched back to "No data transfer".
///
/// Always exits immediately once Greencord opens, the device unplugs, or nothing needs monitoring,
/// so no helper process lingers in the background or triggers macOS "Running in Background" Dock icons.
private let kAndroidVendorIDs: Set<Int> = [
    0x18D1, // Google
    0x04E8, // Samsung
    0x22B8, // Motorola
    0x2A70, // OnePlus
    0x2717, // Xiaomi
    0x0BB4, // HTC
    0x12D1, // Huawei
    0x0FCE, // Sony
    0x1004, // LG
    0x0B05, // ASUS
    0x22D9, // OPPO / Realme
    0x2D95, // vivo
    0x17EF, // Lenovo
    0x19D2, // ZTE
    0x0E8D, // MediaTek
    0x2E04, // Nothing
]

private let prefsDomain = "io.github.greencord.app"
private let appBundleID = "io.github.greencord.app"
private let pollIntervalSeconds: TimeInterval = 2.0
private let maxTransientErrorRetries = 15

private struct WatcherStorageVolume: Decodable {
    let maxCapacity: UInt64

    enum CodingKeys: String, CodingKey {
        case maxCapacity = "max_capacity"
    }
}

private struct WatcherFFIError: Decodable {
    let kind: String
}

private struct AttachedMTPDevice {
    let entryID: UInt64
    let serial: String?
}

private enum StorageProbeResult: Sendable {
    case ready
    case noStorage
    case transientError
    case notFound
}

private func probeHasUsableStorage(serial: String?) -> StorageProbeResult {
    var errPtr: UnsafeMutablePointer<CChar>?
    let session: OpaquePointer?
    if let serial, !serial.isEmpty {
        session = serial.withCString { cStr in
            gc_session_connect(cStr, &errPtr)
        }
    } else {
        session = gc_session_connect(nil, &errPtr)
    }

    guard let session else {
        guard let errPtr else { return .transientError }
        let raw = String(cString: errPtr)
        gc_free_string(errPtr)
        if let data = raw.data(using: .utf8),
           let payload = try? JSONDecoder().decode(WatcherFFIError.self, from: data),
           payload.kind == "not_found" {
            return .notFound
        }
        return .transientError
    }

    defer { gc_session_close(session) }

    var storageErr: UnsafeMutablePointer<CChar>?
    guard let jsonPtr = gc_session_storages_json(session, &storageErr) else {
        if let storageErr { gc_free_string(storageErr) }
        return .transientError
    }
    let json = String(cString: jsonPtr)
    gc_free_string(jsonPtr)

    guard let data = json.data(using: .utf8),
          let volumes = try? JSONDecoder().decode([WatcherStorageVolume].self, from: data) else {
        return .transientError
    }
    return volumes.contains(where: { $0.maxCapacity > 0 }) ? .ready : .noStorage
}

@MainActor
private final class USBWatcher {
    private var notifyPort: IONotificationPortRef?
    private var ifaceRemovedIter: io_iterator_t = 0
    private var lastLaunch: Date = .distantPast

    private var attachedMTP: [UInt64: AttachedMTPDevice] = [:]
    private var launchedEntryIDs: Set<UInt64> = []
    private var errorRetryCounts: [UInt64: Int] = [:]
    private var isProbing = false
    private var isLaunchingApp = false
    private var pollTimer: DispatchSourceTimer?
    private var idleExitTimer: DispatchSourceTimer?
    private let waitMTPMode: Bool
    private var waitMTPGraceRemaining = 8

    private let probeQueue = DispatchQueue(label: "io.github.greencord.watcher.probe", qos: .utility)

    init(waitMTPMode: Bool) {
        self.waitMTPMode = waitMTPMode
    }

    func start() {
        notifyPort = IONotificationPortCreate(kIOMainPortDefault)
        guard let notifyPort else {
            fputs("greencord-watcher: failed to create IONotificationPort\n", stderr)
            exit(1)
        }
        let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // Watch MTP interface removals so unplugging lets the helper exit cleanly immediately.
        if let ifaceRemoveMatch = makeMTPInterfaceMatchingDict() {
            IOServiceAddMatchingNotification(
                notifyPort,
                kIOTerminatedNotification,
                ifaceRemoveMatch,
                { ctx, iter in
                    guard let ctx else { return }
                    let watcher = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        watcher.drainMTPRemoved(iter: iter, initial: false)
                    }
                },
                selfPtr,
                &ifaceRemovedIter
            )
            drainMTPRemoved(iter: ifaceRemovedIter, initial: true)
        }

        if waitMTPMode {
            // Spawned by Greencord right as it exits after the phone switched back to No data transfer.
            // Wait briefly for Greencord to finish exiting, then scan currently attached MTP interfaces.
            waitForParentExitThenScan()
        } else {
            // Consume launchd's `com.apple.iokit.matching` XPC event stream so events are never dropped or looped.
            xpc_set_event_stream_handler("com.apple.iokit.matching", .main) { [weak self] event in
                let serviceID = xpc_dictionary_get_uint64(event, "IOMatchLaunchServiceID")
                MainActor.assumeIsolated {
                    self?.handleXPCEvent(serviceID: serviceID)
                }
            }
            // Exit promptly if invoked without any actionable matching event.
            scheduleIdleExit(delay: 1.5)
        }

        CFRunLoopRun()
    }

    private func waitForParentExitThenScan() {
        guard isGreencordRunning() else {
            scanExistingMTPInterfaces()
            if !hasPendingUnlaunchedDevice() {
                exit(0)
            }
            scheduleProbeIfNeeded()
            return
        }
        guard waitMTPGraceRemaining > 0 else {
            exit(0)
        }
        waitMTPGraceRemaining -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                self?.waitForParentExitThenScan()
            }
        }
    }

    private func handleXPCEvent(serviceID: UInt64) {
        cancelIdleExit()

        let defaults = UserDefaults(suiteName: prefsDomain)
        let enabled = defaults?.object(forKey: "autoOpenEnabled") as? Bool ?? true
        guard enabled else {
            scheduleIdleExit(delay: 0.4)
            return
        }

        if isGreencordRunning() {
            scheduleIdleExit(delay: 0.4)
            return
        }

        let requireMTP = defaults?.object(forKey: "autoOpenRequireMTP") as? Bool ?? true

        if serviceID != 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(serviceID))
            if service != 0 {
                defer { IOObjectRelease(service) }
                handleMatchedService(service, requireMTP: requireMTP)
                if !isLaunchingApp && !isProbing && !hasPendingUnlaunchedDevice() {
                    scheduleIdleExit(delay: 0.4)
                }
                return
            }
        }

        // Fallback if IOMatchLaunchServiceID wasn't provided or already transitioned.
        if !requireMTP {
            if hasAttachedAndroidDevice() {
                triggerLaunchAndExit()
            } else {
                scheduleIdleExit(delay: 0.4)
            }
            return
        }

        scanExistingMTPInterfaces()
        if hasPendingUnlaunchedDevice() {
            scheduleProbeIfNeeded()
        } else {
            scheduleIdleExit(delay: 0.4)
        }
    }

    private func handleMatchedService(_ service: io_service_t, requireMTP: Bool) {
        guard let vendor = readIntProperty(service: service, key: "idVendor") ?? readParentIntProperty(service: service, key: "idVendor"),
              kAndroidVendorIDs.contains(vendor) else {
            return
        }

        if !requireMTP {
            triggerLaunchAndExit()
            return
        }

        // Only probe MTP interfaces (6 / 1 / 1).
        guard readIntProperty(service: service, key: "bInterfaceClass") == 6,
              readIntProperty(service: service, key: "bInterfaceSubClass") == 1,
              readIntProperty(service: service, key: "bInterfaceProtocol") == 1 else {
            return
        }

        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else {
            return
        }
        guard !launchedEntryIDs.contains(entryID) else { return }

        let serial = readSerial(service: service)
        attachedMTP[entryID] = AttachedMTPDevice(entryID: entryID, serial: serial)
        errorRetryCounts[entryID] = 0
        scheduleProbeIfNeeded()
    }

    private func scanExistingMTPInterfaces() {
        guard let match = makeMTPInterfaceMatchingDict() else { return }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            guard let vendor = readIntProperty(service: service, key: "idVendor") ?? readParentIntProperty(service: service, key: "idVendor"),
                  kAndroidVendorIDs.contains(vendor) else {
                continue
            }
            var entryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS,
                  !launchedEntryIDs.contains(entryID) else {
                continue
            }
            attachedMTP[entryID] = AttachedMTPDevice(entryID: entryID, serial: readSerial(service: service))
            errorRetryCounts[entryID] = 0
        }
    }

    private func hasAttachedAndroidDevice() -> Bool {
        guard let match = IOServiceMatching("IOUSBHostDevice") else { return false }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if let vendor = readIntProperty(service: service, key: "idVendor"),
               kAndroidVendorIDs.contains(vendor) {
                return true
            }
        }
        return false
    }

    private func makeMTPInterfaceMatchingDict() -> NSMutableDictionary? {
        guard let dict = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary? else {
            return nil
        }
        dict["bInterfaceClass"] = 6
        dict["bInterfaceSubClass"] = 1
        dict["bInterfaceProtocol"] = 1
        return dict
    }

    private func drainMTPRemoved(iter: io_iterator_t, initial: Bool) {
        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if initial { continue }
            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS {
                attachedMTP.removeValue(forKey: entryID)
                launchedEntryIDs.remove(entryID)
                errorRetryCounts.removeValue(forKey: entryID)
            }
        }
        if !initial && !isLaunchingApp && !hasPendingUnlaunchedDevice() {
            stopPolling()
            scheduleIdleExit(delay: 0.4)
        }
    }

    private func hasPendingUnlaunchedDevice() -> Bool {
        attachedMTP.keys.contains { !launchedEntryIDs.contains($0) }
    }

    private func scheduleProbeIfNeeded() {
        let defaults = UserDefaults(suiteName: prefsDomain)
        let enabled = defaults?.object(forKey: "autoOpenEnabled") as? Bool ?? true
        let requireMTP = defaults?.object(forKey: "autoOpenRequireMTP") as? Bool ?? true
        guard enabled, requireMTP else {
            stopPolling()
            if !isLaunchingApp {
                scheduleIdleExit(delay: 0.4)
            }
            return
        }

        guard let target = attachedMTP.values.first(where: { !launchedEntryIDs.contains($0.entryID) }) else {
            stopPolling()
            if !isLaunchingApp {
                scheduleIdleExit(delay: 0.4)
            }
            return
        }

        if isGreencordRunning() {
            stopPolling()
            scheduleIdleExit(delay: 0.4)
            return
        }

        guard !isProbing && !isLaunchingApp else { return }
        isProbing = true
        let entryID = target.entryID
        let serial = target.serial

        probeQueue.async { [weak self] in
            let result = probeHasUsableStorage(serial: serial)
            DispatchQueue.main.async {
                guard let self else { return }
                self.handleProbeResult(result, for: entryID)
            }
        }
    }

    private func handleProbeResult(_ result: StorageProbeResult, for entryID: UInt64) {
        isProbing = false

        guard attachedMTP[entryID] != nil, !launchedEntryIDs.contains(entryID) else {
            if !isLaunchingApp && !hasPendingUnlaunchedDevice() {
                stopPolling()
                scheduleIdleExit(delay: 0.4)
            }
            return
        }

        if isGreencordRunning() {
            stopPolling()
            scheduleIdleExit(delay: 0.4)
            return
        }

        switch result {
        case .ready:
            launchedEntryIDs.insert(entryID)
            errorRetryCounts.removeValue(forKey: entryID)
            stopPolling()
            triggerLaunchAndExit()
        case .noStorage:
            // Phone is locked or in "No data transfer" mode; keep polling gently until File Transfer is selected or unplugged.
            errorRetryCounts[entryID] = 0
            startPolling()
        case .transientError:
            let count = (errorRetryCounts[entryID] ?? 0) + 1
            errorRetryCounts[entryID] = count
            if count < maxTransientErrorRetries {
                startPolling()
            } else {
                launchedEntryIDs.insert(entryID)
                if !hasPendingUnlaunchedDevice() {
                    stopPolling()
                    scheduleIdleExit(delay: 0.4)
                }
            }
        case .notFound:
            attachedMTP.removeValue(forKey: entryID)
            errorRetryCounts.removeValue(forKey: entryID)
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
                scheduleIdleExit(delay: 0.4)
            }
        }
    }

    private func startPolling() {
        cancelIdleExit()
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + pollIntervalSeconds, repeating: pollIntervalSeconds)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleProbeIfNeeded()
            }
        }
        timer.resume()
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func scheduleIdleExit(delay: TimeInterval) {
        idleExitTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isLaunchingApp, !self.isProbing, !self.hasPendingUnlaunchedDevice() else {
                    return
                }
                exit(0)
            }
        }
        timer.resume()
        idleExitTimer = timer
    }

    private func cancelIdleExit() {
        idleExitTimer?.cancel()
        idleExitTimer = nil
    }

    private func isGreencordRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID).isEmpty
    }

    private func triggerLaunchAndExit() {
        guard !isLaunchingApp else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLaunch) > 3.0 else {
            scheduleIdleExit(delay: 0.4)
            return
        }
        lastLaunch = now
        isLaunchingApp = true
        cancelIdleExit()
        stopPolling()

        let defaults = UserDefaults(suiteName: prefsDomain)
        let bringToFront = defaults?.object(forKey: "autoOpenBringToFront") as? Bool ?? true
        launchApp(activates: bringToFront)
    }

    private func readSerial(service: io_service_t) -> String? {
        readStringProperty(service: service, key: "USB Serial Number")
            ?? readStringProperty(service: service, key: "kUSBSerialNumberString")
            ?? readParentStringProperty(service: service, key: "USB Serial Number")
            ?? readParentStringProperty(service: service, key: "kUSBSerialNumberString")
    }

    private func readIntProperty(service: io_service_t, key: String) -> Int? {
        guard let cf = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (cf as? NSNumber)?.intValue
    }

    private func readParentIntProperty(service: io_service_t, key: String) -> Int? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(parent) }
        return readIntProperty(service: parent, key: key)
    }

    private func readStringProperty(service: io_service_t, key: String) -> String? {
        guard let cf = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return cf as? String
    }

    private func readParentStringProperty(service: io_service_t, key: String) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(parent) }
        return readStringProperty(service: parent, key: key)
    }

    private func launchApp(activates: Bool) {
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let appURL = selfURL
            .deletingLastPathComponent() // MacOS
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // Greencord.app

        let targetURL: URL
        if appURL.pathExtension == "app" && FileManager.default.fileExists(atPath: appURL.path) {
            targetURL = appURL
        } else if let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appBundleID) {
            targetURL = found
        } else {
            exit(0)
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        NSWorkspace.shared.openApplication(at: targetURL, configuration: config) { _, _ in
            exit(0)
        }
        // Safety exit if completion callback is ever delayed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            exit(0)
        }
    }
}

MainActor.assumeIsolated {
    let waitMTP = CommandLine.arguments.contains("--wait-mtp")
    let watcher = USBWatcher(waitMTPMode: waitMTP)
    watcher.start()
}
