import SwiftUI
import TransportCore

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var autoOpenEnabled = AutoOpenAgentManager.shared.isEnabled
    @State private var autoOpenRequireMTP = AutoOpenAgentManager.shared.requireMTP
    @State private var autoOpenBringToFront = AutoOpenAgentManager.shared.bringToFront
    @State private var agentStatusError: String?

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
                        ? "Background USB watcher active (0% idle CPU)."
                        : (autoOpenEnabled
                            ? "Toggle off and back on once to activate the background USB watcher."
                            : "Background USB watcher disabled."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                LabeledContent("Engine", value: "Rust nusb (direct IOKit) + Optional ADB")
                LabeledContent("Version", value: "0.1.0")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 470)
    }
}
