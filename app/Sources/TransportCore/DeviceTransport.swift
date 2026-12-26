import Foundation

public final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled = false
    private var handlers: [@Sendable () -> Void] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    public func onCancel(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if _isCancelled {
            lock.unlock()
            handler()
            return
        }
        handlers.append(handler)
        lock.unlock()
    }

    public func cancel() {
        lock.lock()
        guard !_isCancelled else {
            lock.unlock()
            return
        }
        _isCancelled = true
        let toRun = handlers
        handlers.removeAll()
        lock.unlock()
        for h in toRun { h() }
    }
}

public protocol DeviceTransport: Sendable {
    var mode: TransportMode { get }
    var summary: ConnectedDeviceSummary { get }

    func listStorages() async throws -> [StorageVolume]
    func listDirectory(_ dir: DirectoryRef) async throws -> [RemoteItem]
    func listDirectory(_ dir: DirectoryRef, cancellation: TransferCancellation) async throws -> [RemoteItem]

    func fetchThumbnail(for item: RemoteItem) async throws -> Data?
    func readRange(for item: RemoteItem, offset: UInt64, length: UInt32) async throws -> Data

    func download(
        item: RemoteItem,
        to localURL: URL,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws

    func upload(
        localURL: URL,
        filename: String,
        into directory: DirectoryRef,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> RemoteItem

    func createFolder(named name: String, in directory: DirectoryRef) async throws
    func rename(item: RemoteItem, to newName: String) async throws
    func move(item: RemoteItem, into directory: DirectoryRef) async throws
    func delete(item: RemoteItem) async throws
    func replaceContents(of item: RemoteItem, with localURL: URL) async throws
    func disconnect() async
}

public extension DeviceTransport {
    func listDirectory(_ dir: DirectoryRef, cancellation: TransferCancellation) async throws -> [RemoteItem] {
        if cancellation.isCancelled { throw TransportError.cancelled }
        return try await listDirectory(dir)
    }
}
