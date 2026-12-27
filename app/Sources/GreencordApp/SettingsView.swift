import SwiftUI
import TransportCore

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var autoOpenEnabled = AutoOpenAgentManager.shared.isEnabled
    @State private var autoOpenRequireMTP = AutoOpenAgentManager.shared.requireMTP
    @State private var autoOpenBringToFront = AutoOpenAgentManager.shared.bringToFront
    @State private var agentStatusError: String?
    @State private var quickShareNameDraft = ""

    var body: some View {
        Form {
            Section("Auto-Open on USB Connect") {
                Toggle("Automatically open Greencord when an Android phone connects", isOn: $autoOpenEnabled)
                    .onChange(of: autoOpenEnabled) { _, newValue in
                        AutoOpenAgentManager.shared.isEnabled = newValue
                        agentStatusError = AutoOpenAgentManager.shared.syncLaunchAgent(enabled: newValue)
                    }

                Toggle("Only open in File Transfer (MTP) mode", isOn: $autoOpenRequireMTP)
                    .disabled(!autoOpenEnabled)
                    .onChange(of: autoOpenRequireMTP) { _, v in
                        AutoOpenAgentManager.shared.requireMTP = v
                        if autoOpenEnabled {
                            agentStatusError = AutoOpenAgentManager.shared.syncLaunchAgent(enabled: true)
                        }
                    }

                Toggle("Bring window to front automatically", isOn: $autoOpenBringToFront)
                    .disabled(!autoOpenEnabled)
                    .onChange(of: autoOpenBringToFront) { _, v in
                        AutoOpenAgentManager.shared.bringToFront = v
                    }

                if let err = agentStatusError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text(autoOpenEnabled && AutoOpenAgentManager.shared.isAgentInstalled
                        ? "On-demand USB trigger active (nothing runs in the background while unplugged)."
                        : (autoOpenEnabled
                            ? "Toggle off and back on once to activate the USB trigger."
                            : "Auto-open on USB connect disabled."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Quick Share (Wi-Fi LAN)") {
                Toggle(
                    "Enable Quick Share over local Wi-Fi",
                    isOn: Binding(
                        get: { model.quickShareEnabled },
                        set: { model.updateQuickShareEnabled($0) }
                    )
                )

                TextField("Device name", text: $quickShareNameDraft)
                    .disabled(!model.quickShareEnabled)
                    .onSubmit {
                        model.updateQuickShareDeviceName(quickShareNameDraft)
                    }
                    .onAppear {
                        quickShareNameDraft = model.quickShareDeviceName
                    }
                    .onDisappear {
                        if quickShareNameDraft != model.quickShareDeviceName {
                            model.updateQuickShareDeviceName(quickShareNameDraft)
                        }
                    }

                HStack {
                    Text("Save received files to")
                    Spacer()
                    Text(model.quickShareSaveFolder.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 190, alignment: .trailing)
                    Button("Choose…") {
                        model.chooseQuickShareSaveFolder()
                    }
                    Button {
                        NSWorkspace.shared.open(model.quickShareSaveFolder)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Open folder in Finder")
                }

                if model.quickShareSaveFolder.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").standardizedFileURL {
                    Button("Reset to Downloads") {
                        model.resetQuickShareSaveFolder()
                    }
                    .controlSize(.small)
                }

                Toggle(
                    "Start Greencord at login (keeps Quick Share ready)",
                    isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    )
                )

                if let err = model.launchAtLoginError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Text(model.quickShareError ?? "Closing the window hides Greencord from the Dock and keeps Quick Share listening in the Menu Bar. Press ⌘Q to quit completely.")
                    .font(.caption)
                    .foregroundStyle(model.quickShareError != nil ? .orange : .secondary)
            }

            Section("Connection & Transfers") {
                Picker("Default mode", selection: $model.preferredEngine) {
                    Text("MTP (Plug & play — recommended)").tag(TransportMode.mtp)
                    Text("ADB (Faster — requires USB Debugging)").tag(TransportMode.adb)
                }
                Text("ADB mode only activates if Developer Options → USB Debugging is turned on in your phone's settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Automatically save edited files back to phone", isOn: $model.autoSyncEdits)
                Toggle("Show Greencord in Menu Bar", isOn: $model.showMenuBarExtra)
            }

            Section("In-Place Preview Cache") {
                HStack {
                    Text("Cache Limit")
                    Slider(value: $model.cacheLimitGB, in: 0.5...10.0, step: 0.5)
                    Text(String(format: "%.1f GB", model.cacheLimitGB))
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
                HStack {
                    Text("Currently used: \(ByteCountFormatter.string(fromByteCount: Int64(model.cacheSizeBytes), countStyle: .file))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Cache") {
                        Task { await model.clearPreviewCache() }
                    }
                }
            }

            Section("About") {
                LabeledContent("License", value: "MIT (Open Source)")
                LabeledContent("Engine", value: "Rust nusb (IOKit) · Quick Share · ADB")
                LabeledContent("Version", value: "0.2.0")
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 675)
    }
}
