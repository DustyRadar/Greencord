import Foundation

/// Manages the optional tiny `greencord-watcher` Login Item via a standard user LaunchAgent plist.
/// Runs with 0% idle CPU and < 1 MB RAM while waiting for macOS IOKit USB match events.
@MainActor
final class AutoOpenAgentManager {
    static let shared = AutoOpenAgentManager()

    static let prefsDomain = "io.github.greencord.app"
    static let agentLabel = "io.github.greencord.watcher"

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
        let installedPath: String? = {
            guard let data = try? Data(contentsOf: plistURL),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let args = dict["ProgramArguments"] as? [String] else {
                return nil
            }
            return args.first
        }()
        let currentMtime = watcherBinaryMtime(at: watcherURL)
        let savedMtime = defaults?.object(forKey: "watcherBinaryMtime") as? Double
        let mtimeChanged = (currentMtime != nil && savedMtime != currentMtime)
        if installedPath != watcherURL.path || mtimeChanged {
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
        if enabled {
            guard let watcherURL = watcherExecutableURL() else {
                return "Watcher helper not found inside app bundle. Build Greencord.app with scripts/build-app.sh."
            }
            let plist: [String: Any] = [
                "Label": Self.agentLabel,
                "ProgramArguments": [watcherURL.path],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false],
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
                _ = runLaunchctl(["unload", plistURL.path])
                _ = runLaunchctl(["load", "-w", plistURL.path])
                return nil
            } catch {
                return error.localizedDescription
            }
        } else {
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
