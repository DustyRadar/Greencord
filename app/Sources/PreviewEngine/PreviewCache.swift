import Foundation
import TransportCore

/// Actor-based ephemeral LRU disk cache for in-place Quick Look previews and thumbnails.
public actor PreviewCache {
    public let rootDirectory: URL
    public var maxBytes: UInt64

    private struct CacheEntry: Codable {
        let key: String
        let relativePath: String
        var size: UInt64
        var lastAccess: Date
    }

    private var entries: [String: CacheEntry] = [:]

    public init(rootDirectory: URL? = nil, maxBytes: UInt64 = 2 * 1024 * 1024 * 1024) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            self.rootDirectory = caches.appendingPathComponent("Greencord/previews", isDirectory: true)
        }
        self.maxBytes = maxBytes
        try? FileManager.default.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
    }

    public func setMaxBytes(_ bytes: UInt64) {
        maxBytes = bytes
        evictIfNeeded()
    }

    public static func cacheKey(deviceSerial: String, item: RemoteItem) -> String {
        let raw = "\(deviceSerial)|\(item.id)|\(item.size)|\(item.modifiedAt ?? 0)"
        var hash: UInt64 = 14695981039346656037 // FNV-1a 64-bit
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    public static func sanitizedFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        return cleaned.isEmpty ? "file" : cleaned
    }

    public func localURL(for item: RemoteItem, deviceSerial: String) -> URL {
        let key = Self.cacheKey(deviceSerial: deviceSerial, item: item)
        let dir = rootDirectory.appendingPathComponent(key, isDirectory: true)
        return dir.appendingPathComponent(Self.sanitizedFilename(item.name))
    }

    public func existingCachedFile(for item: RemoteItem, deviceSerial: String) -> URL? {
        let key = Self.cacheKey(deviceSerial: deviceSerial, item: item)
        let url = localURL(for: item, deviceSerial: deviceSerial)
        guard FileManager.default.fileExists(atPath: url.path) else {
            entries.removeValue(forKey: key)
            return nil
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? UInt64) ?? 0
        if item.size > 0 && size != item.size {
            return nil
        }
        entries[key] = CacheEntry(
            key: key,
            relativePath: "\(key)/\(Self.sanitizedFilename(item.name))",
            size: size,
            lastAccess: Date()
        )
        return url
    }

    public func registerCachedFile(at url: URL, for item: RemoteItem, deviceSerial: String) {
        let key = Self.cacheKey(deviceSerial: deviceSerial, item: item)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? item.size
        entries[key] = CacheEntry(
            key: key,
            relativePath: "\(key)/\(url.lastPathComponent)",
            size: size,
            lastAccess: Date()
        )
        evictIfNeeded()
    }

    public func totalSizeBytes() -> UInt64 {
        entries.values.reduce(0) { $0 + $1.size }
    }

    public func clearAll() {
        entries.removeAll()
        try? FileManager.default.removeItem(at: rootDirectory)
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    private func evictIfNeeded() {
        var current = totalSizeBytes()
        guard current > maxBytes else { return }
        let sorted = entries.values.sorted { $0.lastAccess < $1.lastAccess }
        for entry in sorted where current > maxBytes {
            let folder = rootDirectory.appendingPathComponent(entry.key, isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            entries.removeValue(forKey: entry.key)
            current = current >= entry.size ? current - entry.size : 0
        }
    }
}
