import AppKit
import AVKit
import PreviewEngine
import SwiftUI
import TransportCore

/// Pure AppKit window controller hosting `AVPlayerView` directly.
/// Avoids SwiftUI `AVKit.VideoPlayer` (`NSViewRepresentable`) subclass metadata crashes
/// observed when binaries built with `MacOSX26.sdk` run on macOS 27+.
@MainActor
final class NativeMediaWindowController: NSObject, NSWindowDelegate {
    static let shared = NativeMediaWindowController()

    private var window: NSWindow?
    private var player: AVPlayer?
    private var statusObservation: NSKeyValueObservation?

    var isVisible: Bool {
        window?.isVisible == true
    }

    func play(item: RemoteItem, url: URL, isStreamed: Bool, onStreamFailed: (@MainActor @Sendable () -> Void)? = nil) {
        close()

        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)
        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: playerItem)
        self.player = newPlayer

        if isStreamed, let onStreamFailed {
            statusObservation = playerItem.observe(\.status, options: [.new]) { item, _ in
                if item.status == .failed {
                    Task { @MainActor in
                        if NativeMediaWindowController.shared.player === newPlayer {
                            onStreamFailed()
                        }
                    }
                }
            }
        }

        let playerView = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 840, height: 500))
        playerView.player = newPlayer
        playerView.controlsStyle = .floating
        playerView.showsFullScreenToggleButton = true
        playerView.autoresizingMask = [.width, .height]

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "\(item.name)  (\(sizeStr))"
        win.contentView = playerView
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
        newPlayer.play()
    }

    func close() {
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        window?.delegate = nil
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        window = nil
    }
}

/// Pure SwiftUI prompt shown when Quick Look is invoked on containers macOS doesn't decode natively (e.g., MKV, AVI).
struct UnsupportedMediaSheet: Identifiable, Sendable {
    let id = UUID()
    let item: RemoteItem
    let streamURL: URL?
}

struct UnsupportedMediaPromptView: View {
    let request: UnsupportedMediaSheet
    let onOpenExternal: () -> Void
    let onDownloadAndOpen: () -> Void
    let onCancel: () -> Void

    private var player: (name: String, appURL: URL)? {
        MediaFormatSupport.detectExternalStreamingPlayer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "film.stack")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.greencordEmerald)
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.item.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(request.item.fileExtension.uppercased()) • \(ByteCountFormatter.string(fromByteCount: Int64(request.item.size), countStyle: .file))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("macOS Quick Look and QuickTime don't natively play .\(request.item.fileExtension) files. You can open it in a compatible player (like IINA or VLC) or open a temporary copy in your default app.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Open Temp Copy") {
                    onDownloadAndOpen()
                }
                if let player, request.streamURL != nil {
                    Button("Open in \(player.name)") {
                        onOpenExternal()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.greencordEmerald)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
