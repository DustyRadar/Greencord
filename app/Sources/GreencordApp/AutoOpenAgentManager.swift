import Foundation

/// Manages the optional tiny `greencord-watcher` Login Item via a standard user LaunchAgent plist.
/// Runs with 0% idle CPU and < 1 MB RAM while waiting for macOS IOKit USB match events.
@MainActor
final class AutoOpenAgentManager {
    static let shared = AutoOpenAgentManager()

    static let prefsDomain = "io.github.greencord.app"
    static let agentLabel = "io.github.greencord.watcher"

    /// Kept in sync with `GreencordWatcher/main.swift`.
    private static let androidVendorIDs: [Int] = [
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

    private let defaults: UserDefaults?
    private let plistURL: URL

    private init() {
        self.defaults = UserDefaults(suiteName: Self.prefsDomain)
        let agentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        self.plistURL = agentsDir.appendingPathComponent("\(Self.agentLabel).plist")
    }

    var isEnabled: Bool {
        get { defaults?.object(forKey: "autoOpenEnabled") as? Bool ?? true }
        set {
            defaults?.set(newValue, forKey: "autoOpenEnabled")
            syncLaunchAgent(enabled: newValue)
        }
    }

    var requireMTP: Bool {
        get { defaults?.object(forKey: "autoOpenRequireMTP") as? Bool ?? true }
        set { defaults?.set(newValue, forKey: "autoOpenRequireMTP") }
    }

    var bringToFront: Bool {
        get { defaults?.object(forKey: "autoOpenBringToFront") as? Bool ?? true }
        set { defaults?.set(newValue, forKey: "autoOpenBringToFront") }
    }

    var isAgentInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    private func watcherBinaryMtime(at url: URL) -> Double? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else {
            return nil
        }
        return date.timeIntervalSince1970
    }

    /// Registers or reloads the LaunchAgent whenever it's missing, moved, or replaced by an updated app bundle.
    func syncLaunchAgentIfNeeded() {
        guard isEnabled, let watcherURL = watcherExecutableURL() else { return }
        if !isAgentInstalled {
            syncLaunchAgent(enabled: true)
            return
        }
        let plistDict: [String: Any]? = {
            guard let data = try? Data(contentsOf: plistURL) else { return nil }
            return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        }()
        let installedPath = (plistDict?["ProgramArguments"] as? [String])?.first
        let hasLegacyKeys = (plistDict?["KeepAlive"] != nil)
            || (plistDict?["RunAtLoad"] != nil)
            || (plistDict?["LaunchEvents"] == nil)
        let launchEvents = plistDict?["LaunchEvents"] as? [String: Any]
        let matching = launchEvents?["com.apple.iokit.matching"] as? [String: Any]
        let hasDeviceRules = (matching?["io.github.greencord.usb-18d1"] != nil)
        let modeMismatch = (hasDeviceRules != !requireMTP)
        let currentMtime = watcherBinaryMtime(at: watcherURL)
        let savedMtime = defaults?.object(forKey: "watcherBinaryMtime") as? Double
        let mtimeChanged = (currentMtime != nil && savedMtime != currentMtime)
        if installedPath != watcherURL.path || mtimeChanged || hasLegacyKeys || modeMismatch {
            syncLaunchAgent(enabled: true)
        }
    }

    func watcherExecutableURL() -> URL? {
        let bundleURL = Bundle.main.bundleURL
        let sibling = bundleURL.appendingPathComponent("Contents/MacOS/greencord-watcher")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        // SwiftPM dev fallback (same directory as executable)
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let dev = execDir.appendingPathComponent("greencord-watcher")
            if FileManager.default.isExecutableFile(atPath: dev.path) {
                return dev
            }
        }
        return nil
    }

    @discardableResult
    func syncLaunchAgent(enabled: Bool) -> String? {
        let domain = "gui/\(getuid())"
        if enabled {
            guard let watcherURL = watcherExecutableURL() else {
                return "Watcher helper not found inside app bundle. Build Greencord.app with scripts/build-app.sh."
            }
            var matchingRules: [String: Any] = [
                "io.github.greencord.mtp-interface": [
                    "IOProviderClass": "IOUSBHostInterface",
                    "bInterfaceClass": 6,
                    "bInterfaceSubClass": 1,
                    "bInterfaceProtocol": 1,
                    "IOMatchLaunchStream": true,
                ]
            ]
            if !requireMTP {
                for vendor in Self.androidVendorIDs {
                    matchingRules[String(format: "io.github.greencord.usb-%04x", vendor)] = [
                        "IOProviderClass": "IOUSBHostDevice",
                        "idVendor": vendor,
                        "IOMatchLaunchStream": true,
                    ]
                }
            }
            // Event-driven LaunchEvents: launchd only runs greencord-watcher when a matching USB
            // device connects, so nothing stays running in the background when idle.
            let plist: [String: Any] = [
                "Label": Self.agentLabel,
                "ProgramArguments": [watcherURL.path],
                "LaunchEvents": [
                    "com.apple.iokit.matching": matchingRules
                ],
                "ProcessType": "Background",
                "LowPriorityIO": true,
            ]
            do {
                try FileManager.default.createDirectory(
                    at: plistURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: plistURL, options: .atomic)
                if let mtime = watcherBinaryMtime(at: watcherURL) {
                    defaults?.set(mtime, forKey: "watcherBinaryMtime")
                }
                _ = runLaunchctl(["bootout", "\(domain)/\(Self.agentLabel)"])
                _ = runLaunchctl(["unload", plistURL.path])
                if runLaunchctl(["bootstrap", domain, plistURL.path]) != 0 {
                    _ = runLaunchctl(["load", "-w", plistURL.path])
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        } else {
            _ = runLaunchctl(["bootout", "\(domain)/\(Self.agentLabel)"])
            _ = runLaunchctl(["unload", "-w", plistURL.path])
            try? FileManager.default.removeItem(at: plistURL)
            return nil
        }
    }

    private func runLaunchctl(_ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
}
