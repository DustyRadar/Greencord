import SwiftUI
import TransportCore

@main
struct GreencordApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            MainWindowView(model: model)
                .frame(minWidth: 820, minHeight: 520)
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
                    Task { await model.disconnect() }
                }
            } else {
                Text("No phone connected")
                Button("Connect Phone") {
                    Task { await model.connect(mode: model.preferredEngine) }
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
