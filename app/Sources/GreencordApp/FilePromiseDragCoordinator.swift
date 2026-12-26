import AppKit
import Foundation
import TransportCore
import UniformTypeIdentifiers

/// Custom `NSFilePromiseProvider` subclass that simultaneously exposes:
/// 1. A real macOS File Promise (`NSFilePromiseProvider`) for Finder / Desktop / Downloads / Mail
///    (works cleanly for multi-GB files — nothing transfers until you drop, then streams directly
///    to the destination URL with live progress in the Transfers popover).
/// 2. The custom `io.github.greencord.remote-item` identifier for instant Move inside Greencord.
final class GreencordFilePromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    var internalIDsData: Data?

    override init() {
        self.internalIDsData = nil
        super.init()
    }

    convenience init(fileType: String, delegate: any NSFilePromiseProviderDelegate, internalIDsData: Data?) {
        self.init(fileType: fileType, delegate: delegate)
        self.internalIDsData = internalIDsData
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if internalIDsData != nil {
            types.append(NSPasteboard.PasteboardType(UTType.greencordRemoteItem.identifier))
        }
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type.rawValue == UTType.greencordRemoteItem.identifier, let data = internalIDsData {
            return data
        }
        return super.pasteboardPropertyList(forType: type)
    }
}

/// Retains active drag delegates until Finder completes writing the promised file.
@MainActor
final class FilePromiseDragCoordinator: NSObject, NSDraggingSource, NSFilePromiseProviderDelegate {
    static let shared = FilePromiseDragCoordinator()

    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "io.github.greencord.file-promise"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private var itemByProvider: [ObjectIdentifier: RemoteItem] = [:]
    private weak var activeModel: AppModel?

    func beginDrag(items: [RemoteItem], event: NSEvent, model: AppModel) {
        guard let view = event.window?.contentView, !items.isEmpty else { return }
        self.activeModel = model

        let allIDs = items.map(\.id)
        let idsPayload = try? JSONEncoder().encode(allIDs)
        var draggingItems: [NSDraggingItem] = []

        let origin = view.convert(event.locationInWindow, from: nil)
        let badgeSize = NSSize(width: 240, height: 30)
        let dragImage = makeDragBadgeImage(items: items, size: badgeSize)

        for (index, item) in items.enumerated() {
            let writer: any NSPasteboardWriting
            if item.isDirectory {
                // Folders only move internally inside the phone for now.
                let pbItem = NSPasteboardItem()
                if index == 0, let idsPayload {
                    pbItem.setData(idsPayload, forType: NSPasteboard.PasteboardType(UTType.greencordRemoteItem.identifier))
                }
                writer = pbItem
            } else {
                let uti = UTType(filenameExtension: item.fileExtension) ?? .data
                let promise = GreencordFilePromiseProvider(
                    fileType: uti.identifier,
                    delegate: self,
                    internalIDsData: index == 0 ? idsPayload : nil
                )
                itemByProvider[ObjectIdentifier(promise)] = item
                writer = promise
            }
            let dragItem = NSDraggingItem(pasteboardWriter: writer)
            let frame = NSRect(
                x: origin.x - 16 + CGFloat(index * 4),
                y: origin.y - badgeSize.height / 2 - CGFloat(index * 4),
                width: badgeSize.width,
                height: badgeSize.height
            )
            dragItem.setDraggingFrame(frame, contents: index == 0 ? dragImage : nil)
            draggingItems.append(dragItem)
        }

        view.beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    private func makeDragBadgeImage(items: [RemoteItem], size: NSSize) -> NSImage {
        let img = NSImage(size: size)
        img.lockFocus()
        let bg = NSBezierPath(roundedRect: NSRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.withAlphaComponent(0.92).setFill()
        bg.fill()
        NSColor(calibratedRed: 0.16, green: 0.72, blue: 0.45, alpha: 0.85).setStroke()
        bg.lineWidth = 1.25
        bg.stroke()

        let title = items.count == 1 ? items[0].name : "\(items.count) items"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        let str = NSAttributedString(string: title, attributes: attrs)
        let rect = NSRect(x: 12, y: (size.height - str.size().height) / 2, width: size.width - 24, height: str.size().height)
        str.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        img.unlockFocus()
        return img
    }

    // MARK: - NSDraggingSource

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : .copy
    }

    // MARK: - NSFilePromiseProviderDelegate

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let key = ObjectIdentifier(filePromiseProvider)
        return MainActor.assumeIsolated {
            itemByProvider[key]?.name ?? "file"
        }
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        MainActor.assumeIsolated { workQueue }
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        final class ErrCompletionBox: @unchecked Sendable {
            let call: (Error?) -> Void
            init(_ call: @escaping (Error?) -> Void) { self.call = call }
        }
        let box = ErrCompletionBox(completionHandler)
        let key = ObjectIdentifier(filePromiseProvider)

        Task { @MainActor in
            guard let model = FilePromiseDragCoordinator.shared.activeModel,
                  let item = FilePromiseDragCoordinator.shared.itemByProvider.removeValue(forKey: key) else {
                box.call(TransportError.disconnected)
                return
            }
            do {
                try await model.downloadPromisedFile(item: item, to: url)
                box.call(nil)
            } catch {
                box.call(error)
            }
        }
    }
}
