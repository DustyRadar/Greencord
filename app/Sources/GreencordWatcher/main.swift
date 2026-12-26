import AppKit
import CoreFoundation
import Foundation
import GreencordFFI
import IOKit
import IOKit.usb

/// Tiny background Login Item helper (0% idle CPU) that waits on macOS IOKit
/// USB attachment notifications and automatically launches Greencord when an Android phone
/// is ready for File Transfer — verifying real MTP storage is exposed so phones in
/// "No data transfer" or locked mode don't trigger unwanted launches.
private let kAndroidVendorIDs: Set<Int> = [
    0x18D1, // Google (Pixel series)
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
private let rearmNotificationName = Notification.Name("io.github.greencord.watcher.rearm")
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
    private var addedIter: io_iterator_t = 0
    private var ifaceAddedIter: io_iterator_t = 0
    private var ifaceRemovedIter: io_iterator_t = 0
    private var lastLaunch: Date = .distantPast

    private var attachedMTP: [UInt64: AttachedMTPDevice] = [:]
    private var launchedEntryIDs: Set<UInt64> = []
    private var errorRetryCounts: [UInt64: Int] = [:]
    private var isProbing = false
    private var pollTimer: DispatchSourceTimer?
    private var rearmObserver: NSObjectProtocol?

    private let probeQueue = DispatchQueue(label: "io.github.greencord.watcher.probe", qos: .utility)

    func start() {
        notifyPort = IONotificationPortCreate(kIOMainPortDefault)
        guard let notifyPort else {
            fputs("greencord-watcher: failed to create IONotificationPort\n", stderr)
            exit(1)
        }
        let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // 1. Watch MTP USB interfaces (6 / 1 / 1) appearing.
        if let ifaceAddMatch = makeMTPInterfaceMatchingDict() {
            IOServiceAddMatchingNotification(
                notifyPort,
                kIOFirstMatchNotification,
                ifaceAddMatch,
                { ctx, iter in
                    guard let ctx else { return }
                    let watcher = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        watcher.drainMTPAdded(iter: iter, initial: false)
                    }
                },
                selfPtr,
                &ifaceAddedIter
            )
            drainMTPAdded(iter: ifaceAddedIter, initial: true)
        }

        // 2. Watch MTP USB interfaces terminating so unplugging resets launch state and stops polling.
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

        // 3. Watch Android USB devices directly (only used if user disabled autoOpenRequireMTP).
        if let devMatch = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? {
            IOServiceAddMatchingNotification(
                notifyPort,
                kIOFirstMatchNotification,
                devMatch,
                { ctx, iter in
                    guard let ctx else { return }
                    let watcher = Unmanaged<USBWatcher>.fromOpaque(ctx).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        watcher.drainDevices(iter: iter, initial: false)
                    }
                },
                selfPtr,
                &addedIter
            )
            drainDevices(iter: addedIter, initial: true)
        }

        // 4. Listen for auto-close re-arm signals from Greencord so switching back to File Transfer
        // re-opens the app even when Android reuses the same USB interface without re-enumerating.
        rearmObserver = DistributedNotificationCenter.default().addObserver(
            forName: rearmNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleRearm(retriesLeft: 6)
            }
        }

        CFRunLoopRun()
    }

    private func handleRearm(retriesLeft: Int) {
        if isGreencordRunning() {
            guard retriesLeft > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleRearm(retriesLeft: retriesLeft - 1)
                }
            }
            return
        }
        launchedEntryIDs.removeAll()
        errorRetryCounts.removeAll()
        scheduleProbeIfNeeded()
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

    private func drainMTPAdded(iter: io_iterator_t, initial: Bool) {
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
            guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else {
                continue
            }
            let serial = readSerial(service: service)
            attachedMTP[entryID] = AttachedMTPDevice(entryID: entryID, serial: serial)
            errorRetryCounts[entryID] = 0

            // Don't pop Greencord unexpectedly when watcher starts or if Greencord is already open.
            if initial || isGreencordRunning() {
                launchedEntryIDs.insert(entryID)
                continue
            }

            let defaults = UserDefaults(suiteName: prefsDomain)
            let enabled = defaults?.object(forKey: "autoOpenEnabled") as? Bool ?? true
            guard enabled else { continue }

            let requireMTP = defaults?.object(forKey: "autoOpenRequireMTP") as? Bool ?? true
            if !requireMTP {
                launchedEntryIDs.insert(entryID)
                triggerLaunch()
                continue
            }

            scheduleProbeIfNeeded()
        }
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
        if !hasPendingUnlaunchedDevice() {
            stopPolling()
        }
    }

    private func drainDevices(iter: io_iterator_t, initial: Bool) {
        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if initial { continue }
            guard let vendor = readIntProperty(service: service, key: "idVendor") ?? readParentIntProperty(service: service, key: "idVendor"),
                  kAndroidVendorIDs.contains(vendor) else {
                continue
            }
            let defaults = UserDefaults(suiteName: prefsDomain)
            let enabled = defaults?.object(forKey: "autoOpenEnabled") as? Bool ?? true
            guard enabled else { continue }

            let requireMTP = defaults?.object(forKey: "autoOpenRequireMTP") as? Bool ?? true
            guard !requireMTP else { continue }

            triggerLaunch()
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
            return
        }

        guard let target = attachedMTP.values.first(where: { !launchedEntryIDs.contains($0.entryID) }) else {
            stopPolling()
            return
        }

        if isGreencordRunning() {
            // Mark active device as handled so quitting Greencord won't immediately relaunch it.
            launchedEntryIDs.insert(target.entryID)
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
            }
            return
        }

        guard !isProbing else { return }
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
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
            }
            return
        }

        if isGreencordRunning() {
            launchedEntryIDs.insert(entryID)
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
            }
            return
        }

        switch result {
        case .ready:
            launchedEntryIDs.insert(entryID)
            errorRetryCounts.removeValue(forKey: entryID)
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
            }
            triggerLaunch()
        case .noStorage:
            // Phone is locked or in "No data transfer" mode; keep polling gently until File Transfer is selected.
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
                }
            }
        case .notFound:
            attachedMTP.removeValue(forKey: entryID)
            errorRetryCounts.removeValue(forKey: entryID)
            if !hasPendingUnlaunchedDevice() {
                stopPolling()
            }
        }
    }

    private func startPolling() {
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

    private func isGreencordRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID).isEmpty
    }

    private func triggerLaunch() {
        let now = Date()
        guard now.timeIntervalSince(lastLaunch) > 3.0 else { return }
        lastLaunch = now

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
        // Resolve sibling Greencord.app from `Greencord.app/Contents/MacOS/greencord-watcher`.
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
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        NSWorkspace.shared.openApplication(at: targetURL, configuration: config)
    }
}

MainActor.assumeIsolated {
    let watcher = USBWatcher()
    watcher.start()
}
