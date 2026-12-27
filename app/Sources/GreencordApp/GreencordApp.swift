import AppKit
import SwiftUI
import TransportCore

@MainActor
final class GreencordAppDelegate: NSObject, NSApplicationDelegate {
    var onReopen: (() -> Void)?
    var shouldStayAliveWhenWindowsClosed: (() -> Bool)?
    private var windowObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = NotificationCenter.default
        let closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let closingWindow = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self,
                      let closingWindow,
                      Self.isAppManagedWindow(closingWindow),
                      self.shouldStayAliveWhenWindowsClosed?() == true else {
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self,
                              self.shouldStayAliveWhenWindowsClosed?() == true,
                              !self.hasVisibleManagedWindow(excluding: closingWindow),
                              NSApp.activationPolicy() != .accessory else {
                            return
                        }
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
            }
        }

        let keyObserver = center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            let keyWindow = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let keyWindow,
                      Self.isAppManagedWindow(keyWindow),
                      NSApp.activationPolicy() != .regular else {
                    return
                }
                NSApp.setActivationPolicy(.regular)
            }
        }

        windowObservers = [closeObserver, keyObserver]
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(shouldStayAliveWhenWindowsClosed?() ?? false)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onReopen?()
        }
        return false
    }

    private func hasVisibleManagedWindow(excluding excluded: NSWindow? = nil) -> Bool {
        NSApp.windows.contains { win in
            win !== excluded && win.isVisible && Self.isAppManagedWindow(win)
        }
    }

    private static func isAppManagedWindow(_ window: NSWindow) -> Bool {
        window.level == .normal
            && window.styleMask.contains(.titled)
            && window.sheetParent == nil
            && !(window is NSPanel)
    }
}

private struct WindowOpenerBinder: View {
    let model: AppModel
    let appDelegate: GreencordAppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                model.onOpenMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.onReopen = {
                    model.showMainWindow()
                }
                appDelegate.shouldStayAliveWhenWindowsClosed = {
                    model.shouldRunInMenuBarOnly
                }
            }
    }
}

@main
struct GreencordApp: App {
    @NSApplicationDelegateAdaptor(GreencordAppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Greencord", id: "main") {
            MainWindowView(model: model)
                .frame(minWidth: 820, minHeight: 520)
                .background(WindowOpenerBinder(model: model, appDelegate: appDelegate))
                .onAppear {
                    // Start connecting immediately so watcher maintenance never delays loading files.
                    if model.transport == nil {
                        Task { await model.connect(mode: model.preferredEngine) }
                    }
                    // Register or reload background USB watcher automatically when launched from an .app bundle.
                    if Bundle.main.bundleURL.pathExtension == "app" {
                        Task { @MainActor in
                            AutoOpenAgentManager.shared.syncLaunchAgentIfNeeded()
                        }
                    }
                }
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Folder") {
                    model.showNewFolderSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(model.transport == nil)

                Button("Add Files…") {
                    model.chooseFilesToAdd()
                }
                .keyboardShortcut("u", modifiers: [.command])
                .disabled(model.transport == nil)
            }

            CommandMenu("File Actions") {
                Button("Quick Look") {
                    Task { await model.quickLookSelected() }
                }
                .disabled(model.selectedItems.isEmpty)

                Button("Open") {
                    if let first = model.selectedItems.first {
                        Task { await model.openItem(first) }
                    }
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(model.selectedItems.isEmpty)

                Button("Get Info") {
                    if let first = model.selectedItems.first {
                        model.infoTarget = first
                    }
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(model.selectedItems.isEmpty)

                Divider()

                Button("Copy") {
                    model.copyToClipboard(model.selectedItems)
                }
                .keyboardShortcut("c", modifiers: [.command])
                .disabled(model.selectedItems.filter { !$0.isDirectory }.isEmpty)

                Button("Paste") {
                    model.pasteFromClipboard()
                }
                .keyboardShortcut("v", modifiers: [.command])
                .disabled(model.transport == nil)

                Button("Delete…") {
                    model.confirmDeleteSelected()
                }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(model.selectedItems.isEmpty)
            }

            CommandGroup(before: .toolbar) {
                Button("Back") {
                    Task { await model.goBack() }
                }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(model.backStack.isEmpty)

                Button("Forward") {
                    Task { await model.goForward() }
                }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(model.forwardStack.isEmpty)

                Divider()

                Button(model.isDualPane ? "Single Pane" : "Dual Pane (Mac Side-by-Side)") {
                    model.isDualPane.toggle()
                }
                .keyboardShortcut("d", modifiers: [.command])

                Button("Refresh") {
                    Task { await model.reloadCurrentDirectory() }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(model.transport == nil)

                Divider()
            }
        }

        Settings {
            SettingsView(model: model)
        }

        MenuBarExtra(
            "Greencord",
            systemImage: model.transport != nil ? "cable.connector.horizontal" : "cable.connector",
            isInserted: $model.showMenuBarExtra
        ) {
            if let transport = model.transport {
                Text("\(transport.summary.name) (\(transport.mode.displayName))")
                if let storage = model.activeStorage {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(storage.freeSpaceBytes), countStyle: .file)) free")
                }
                Divider()
                Button("Disconnect Safely") {
                    Task { await model.disconnect(userInitiated: true) }
                }
            } else {
                Text("No USB phone connected")
                Button("Connect Phone") {
                    Task { await model.connect(mode: model.preferredEngine) }
                }
            }
            Divider()
            if model.quickShareEnabled {
                Text(model.quickShareReady ? "Quick Share: Ready" : "Quick Share: Starting…")
                if model.quickSharePeers.isEmpty {
                    Button("Send via Quick Share…") {
                        model.promptQuickShareSend(to: nil)
                    }
                } else {
                    ForEach(model.quickSharePeers) { peer in
                        Button("Send to \(peer.name)…") {
                            model.promptQuickShareSend(to: peer)
                        }
                    }
                }
                Button("Open Received Folder (\(model.quickShareSaveFolder.lastPathComponent))") {
                    NSWorkspace.shared.open(model.quickShareSaveFolder)
                }
                Button("Disable Quick Share") {
                    model.updateQuickShareEnabled(false)
                }
            } else {
                Button("Enable Quick Share") {
                    model.updateQuickShareEnabled(true)
                }
            }
            Divider()
            Button("Quit Greencord") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}
