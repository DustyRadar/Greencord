import Foundation
import TransportCore

/// Watches files opened in external macOS apps (Preview, VS Code, Pages, etc.)
/// and notifies the UI when the user saves changes so they can be synced back to Android.
public final class EditSyncWatcher: @unchecked Sendable {
    private struct WatchEntry {
        let item: RemoteItem
        let localURL: URL
        var lastModified: Date?
        let source: DispatchSourceFileSystemObject
        let fd: Int32
    }

    private let queue = DispatchQueue(label: "io.github.greencord.edit-watcher")
    private var watches: [String: WatchEntry] = [:]
    private let onFileModified: @Sendable (RemoteItem, URL) -> Void

    public init(onFileModified: @escaping @Sendable (RemoteItem, URL) -> Void) {
        self.onFileModified = onFileModified
    }

    public func watch(item: RemoteItem, at url: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked(key: item.id)

            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { return }
            let initialMod = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .attrib],
                queue: self.queue
            )
            source.setEventHandler { [weak self] in
                guard let self, let entry = self.watches[item.id] else { return }
                let newMod = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
                if newMod != entry.lastModified {
                    self.watches[item.id]?.lastModified = newMod
                    self.onFileModified(entry.item, entry.localURL)
                }
            }
            source.setCancelHandler {
                close(fd)
            }
            watches[item.id] = WatchEntry(item: item, localURL: url, lastModified: initialMod, source: source, fd: fd)
            source.resume()
        }
    }

    public func stopAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for key in Array(self.watches.keys) {
                self.stopLocked(key: key)
            }
        }
    }

    private func stopLocked(key: String) {
        if let entry = watches.removeValue(forKey: key) {
            entry.source.cancel()
        }
    }
}
