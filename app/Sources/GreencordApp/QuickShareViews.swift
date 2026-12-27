import AppKit
import QuickShareCore
import SwiftUI
import UniformTypeIdentifiers

struct QuickShareCardView: View {
    @Bindable var model: AppModel
    @State private var isDropTargeted = false
    @State private var hoveredPeerID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.headline)
                    .foregroundStyle(model.quickShareEnabled && model.quickShareReady ? Color.greencordEmerald : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Quick Share (Wi-Fi)")
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(model.quickShareError != nil ? .orange : .secondary)
                }
                Spacer()
                if model.quickShareEnabled {
                    Button {
                        model.refreshQuickSharePeers()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Re-check nearby Quick Share devices")
                }
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .help(model.quickShareReady ? "Mac is listening for Quick Share on Wi-Fi" : "Quick Share not ready")
            }

            if model.quickShareEnabled {
                if let err = model.quickShareError {
                    HStack(spacing: 8) {
                        if err.contains("Local Network") {
                            Button("Open Local Network Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.greencordEmerald)
                            .controlSize(.small)
                        }
                        Button("Retry") {
                            model.restartQuickShare()
                        }
                        .controlSize(.small)
                        Spacer()
                    }
                }

                if !model.quickSharePeers.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(model.quickSharePeers) { peer in
                            HStack(spacing: 10) {
                                Image(systemName: peer.deviceType.sfSymbol)
                                    .font(.title3)
                                    .foregroundStyle(Color.greencordEmerald)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(peer.name)
                                        .font(.callout.weight(.medium))
                                    if peer.isHiddenName {
                                        Text("Hidden name • right-click to nickname")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("Send Files…") {
                                    model.promptQuickShareSend(to: peer)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .contextMenu {
                                Button("Send Files…") {
                                    model.promptQuickShareSend(to: peer)
                                }
                                if peer.ipAddress != nil {
                                    Divider()
                                    Button("Rename Device…") {
                                        model.quickShareRenameText = peer.isHiddenName ? "" : peer.name
                                        model.quickShareRenameTarget = peer
                                    }
                                    if peer.hasCustomName {
                                        Button("Reset Name") {
                                            model.resetQuickSharePeerName(for: peer)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(hoveredPeerID == peer.id ? Color.greencordEmerald.opacity(0.16) : Color.primary.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(hoveredPeerID == peer.id ? Color.greencordEmerald : .clear, lineWidth: 1.5)
                            )
                            .onDrop(
                                of: [.fileURL],
                                isTargeted: Binding(
                                    get: { hoveredPeerID == peer.id },
                                    set: { targeted in
                                        if targeted { hoveredPeerID = peer.id }
                                        else if hoveredPeerID == peer.id { hoveredPeerID = nil }
                                    }
                                )
                            ) { providers in
                                handleDrop(providers: providers) { urls in
                                    model.sendFilesViaQuickShare(urls, to: peer)
                                }
                            }
                        }
                    }
                }

                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.up.on.square")
                        .font(.title3)
                        .foregroundStyle(isDropTargeted ? Color.greencordEmerald : .secondary)
                    Text(dropPromptText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        Button("Send via Quick Share…") {
                            model.promptQuickShareSend(to: nil)
                        }
                        .controlSize(.small)

                        if !model.quickSharePendingFiles.isEmpty {
                            Button("Clear Queued (\(model.quickSharePendingFiles.count))") {
                                model.quickSharePendingFiles.removeAll()
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.greencordEmerald : Color.primary.opacity(0.16),
                            style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6, 4])
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isDropTargeted ? Color.greencordEmerald.opacity(0.08) : Color.primary.opacity(0.02))
                        )
                )
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers: providers) { urls in
                        model.queueOrSendViaQuickShare(urls)
                    }
                }

                HStack {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Saving received files to \(model.quickShareSaveFolder.lastPathComponent)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Change…") {
                        model.chooseQuickShareSaveFolder()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            } else {
                HStack {
                    Text("Enable Quick Share in Settings to send and receive files wirelessly over Wi-Fi.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Enable") {
                        model.updateQuickShareEnabled(true)
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 560, alignment: .leading)
        .adaptiveGlassCard(cornerRadius: 16)
    }

    private var statusSubtitle: String {
        if !model.quickShareEnabled { return "Disabled" }
        if let err = model.quickShareError { return err }
        if !model.quickShareReady { return "Starting on local Wi-Fi…" }
        if model.quickSharePeers.isEmpty { return "Listening as \"\(model.quickShareDeviceName)\"" }
        return "\(model.quickSharePeers.count) device\(model.quickSharePeers.count == 1 ? "" : "s") reachable on Wi-Fi"
    }

    private var statusDotColor: Color {
        if !model.quickShareEnabled { return .secondary }
        if model.quickShareError != nil { return .orange }
        return model.quickShareReady ? .greencordEmerald : .yellow
    }

    private var dropPromptText: String {
        if !model.quickSharePendingFiles.isEmpty && model.quickSharePeers.isEmpty {
            return "\(model.quickSharePendingFiles.count) file(s) ready — open Quick Share (Everyone) on your phone to send."
        }
        if model.quickSharePeers.isEmpty {
            return "Drop files here to send wirelessly. Open Quick Share (Everyone) on your phone on the same Wi-Fi."
        }
        return "Drop files here or directly onto a device above."
    }

    private func handleDrop(providers: [NSItemProvider], onURLs: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        let group = DispatchGroup()
        let box = DroppedURLBox()
        for provider in matching {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    box.append(url)
                } else if let url = item as? URL {
                    box.append(url)
                }
            }
        }
        group.notify(queue: .main) {
            let urls = box.all()
            if !urls.isEmpty {
                MainActor.assumeIsolated {
                    onURLs(urls)
                }
            }
        }
        return true
    }
}

private final class DroppedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func all() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

struct QuickShareIncomingSheet: View {
    let request: QuickShareIncomingRequest
    let saveFolderName: String
    let onRespond: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.greencordEmerald.opacity(0.15))
                        .frame(width: 44, height: 44)
                    Image(systemName: request.senderType.sfSymbol)
                        .font(.title2)
                        .foregroundStyle(Color.greencordEmerald)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(request.senderName) wants to share")
                        .font(.headline)
                    Text(detailText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }

            if case let .files(files) = request.kind, files.count > 1 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(files.prefix(8).enumerated()), id: \.offset) { _, file in
                            HStack {
                                Text(file.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if files.count > 8 {
                            Text("and \(files.count - 8) more…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 120)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }

            HStack {
                Text("PIN Code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(request.pinCode)
                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Color.greencordEmerald)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.greencordEmerald.opacity(0.08))
            )

            if case .url = request.kind {
                Text("The link will open in your default browser after you accept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Saving to \(saveFolderName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Decline") { onRespond(false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(acceptLabel) { onRespond(true) }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.greencordEmerald)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 410)
    }

    private var detailText: String {
        switch request.kind {
        case let .files(files):
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(request.totalBytes), countStyle: .file)
            if files.count == 1 {
                return "\(files[0].name) • \(sizeStr)"
            }
            return "\(files.count) files • \(sizeStr)"
        case let .url(title):
            return "Link: \(title)"
        case let .text(previewName, size):
            return "\(previewName) • \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
        }
    }

    private var acceptLabel: String {
        if case .url = request.kind { return "Open Link" }
        return "Accept"
    }
}

struct QuickSharePeerPickerSheet: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send via Quick Share")
                .font(.headline)
            Text(model.quickSharePendingFiles.count == 1
                ? "Choose a device for \"\(model.quickSharePendingFiles[0].lastPathComponent)\"."
                : "Choose a device for \(model.quickSharePendingFiles.count) files.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if model.quickSharePeers.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Waiting for a phone with Quick Share (Everyone) open on the same Wi-Fi…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 84)
            } else {
                VStack(spacing: 6) {
                    ForEach(model.quickSharePeers) { peer in
                        Button {
                            let files = model.quickSharePendingFiles
                            model.quickSharePendingFiles.removeAll()
                            model.showQuickSharePeerPicker = false
                            model.sendFilesViaQuickShare(files, to: peer)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: peer.deviceType.sfSymbol)
                                    .foregroundStyle(Color.greencordEmerald)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(peer.name)
                                        .font(.callout.weight(.medium))
                                    if peer.isHiddenName {
                                        Text("Hidden name (share once from phone to auto-name)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "arrow.up.circle.fill")
                                    .foregroundStyle(Color.greencordEmerald)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.05))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Button("Cancel") {
                    model.showQuickSharePeerPicker = false
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
