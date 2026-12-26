import Foundation
import GreencordFFI

private struct FFIErrorPayload: Decodable {
    let kind: String
    let message: String
    let code: UInt16?
}

private final class ProgressBox: @unchecked Sendable {
    let callback: @Sendable (UInt64, UInt64) -> Void
    init(_ callback: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.callback = callback
    }
}

private func ffiProgressTrampoline(done: UInt64, total: UInt64, ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
    box.callback(done, total)
}

private func decodeFFIError(_ ptr: UnsafeMutablePointer<CChar>?) -> TransportError {
    guard let ptr else { return .remote(code: nil, message: "Unknown USB error") }
    let raw = String(cString: ptr)
    gc_free_string(ptr)
    if let data = raw.data(using: .utf8),
       let payload = try? JSONDecoder().decode(FFIErrorPayload.self, from: data) {
        switch payload.kind {
        case "not_found": return .notFound
        case "interface_busy": return .interfaceBusy(payload.message)
        case "permission_denied": return .permissionDenied(payload.message)
        case "disconnected": return .disconnected
        case "timeout": return .timeout
        case "cancelled": return .cancelled
        case "unsupported": return .unsupported(payload.message)
        default: return .remote(code: payload.code, message: payload.message)
        }
    }
    return .remote(code: nil, message: raw)
}

public enum RustMTPEngine {
    public static func diagnose() -> DiagnosticsReport {
        guard let ptr = gc_diagnose_json() else { return .empty }
        let json = String(cString: ptr)
        gc_free_string(ptr)
        guard let data = json.data(using: .utf8),
              let report = try? JSONDecoder().decode(DiagnosticsReport.self, from: data) else {
            return .empty
        }
        return report
    }
}

/// Thread-safe Swift wrapper around the Rust `nusb` MTP session.
/// Every blocking USB call executes on a dedicated serial DispatchQueue so Swift's
/// cooperative thread pool stays completely unblocked.
public final class RustMTPTransport: DeviceTransport, @unchecked Sendable {
    public let mode: TransportMode = .mtp
    public let summary: ConnectedDeviceSummary

    private let queue = DispatchQueue(label: "io.github.greencord.mtp-session", qos: .userInitiated)
    private var sessionPtr: OpaquePointer?

    private init(sessionPtr: OpaquePointer, summary: ConnectedDeviceSummary) {
        self.sessionPtr = sessionPtr
        self.summary = summary
    }

    public static func connect(serial: String? = nil) async throws -> RustMTPTransport {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var errPtr: UnsafeMutablePointer<CChar>?
                let ptr: OpaquePointer?
                if let serial, !serial.isEmpty {
                    ptr = serial.withCString { cStr in
                        gc_session_connect(cStr, &errPtr)
                    }
                } else {
                    ptr = gc_session_connect(nil, &errPtr)
                }
                guard let session = ptr else {
                    cont.resume(throwing: decodeFFIError(errPtr))
                    return
                }

                var summary = ConnectedDeviceSummary(
                    name: "Android Phone",
                    manufacturer: "",
                    serial: serial ?? "",
                    speed: .unknown,
                    mode: .mtp,
                    supportsPartial64: false,
                    supportsAndroidEdit: false
                )
                if let infoPtr = gc_session_info_json(session) {
                    let infoStr = String(cString: infoPtr)
                    gc_free_string(infoPtr)
                    if let data = infoStr.data(using: .utf8),
                       let caps = try? JSONDecoder().decode(SessionCapabilities.self, from: data) {
                        let modelName = caps.mtp?.model.isEmpty == false ? caps.mtp!.model : caps.usb.product
                        let mfr = caps.mtp?.manufacturer.isEmpty == false ? caps.mtp!.manufacturer : caps.usb.manufacturer
                        summary = ConnectedDeviceSummary(
                            name: modelName.isEmpty ? "Android Phone" : modelName,
                            manufacturer: mfr,
                            serial: caps.usb.serialNumber,
                            speed: caps.usb.speed,
                            mode: .mtp,
                            supportsPartial64: caps.supportsPartial64,
                            supportsAndroidEdit: caps.supportsAndroidEdit
                        )
                    }
                }
                cont.resume(returning: RustMTPTransport(sessionPtr: session, summary: summary))
            }
        }
    }

    deinit {
        if let ptr = sessionPtr {
            gc_session_close(ptr)
        }
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [weak self] in
                guard let self, let ptr = self.sessionPtr else {
                    cont.resume(throwing: TransportError.disconnected)
                    return
                }
                do {
                    cont.resume(returning: try work(ptr))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func listStorages() async throws -> [StorageVolume] {
        try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            guard let jsonPtr = gc_session_storages_json(ptr, &errPtr) else {
                throw decodeFFIError(errPtr)
            }
            let raw = String(cString: jsonPtr)
            gc_free_string(jsonPtr)
            guard let data = raw.data(using: .utf8) else { return [] }
            return try JSONDecoder().decode([StorageVolume].self, from: data)
        }
    }

    public func listDirectory(_ dir: DirectoryRef) async throws -> [RemoteItem] {
        try await listDirectory(dir, cancellation: TransferCancellation())
    }

    public func listDirectory(_ dir: DirectoryRef, cancellation: TransferCancellation) async throws -> [RemoteItem] {
        guard case let .mtp(storageId, handle) = dir else {
            throw TransportError.unsupported("Invalid directory reference for MTP")
        }
        let token = gc_cancel_token_new()
        let tokenAddr = Int(bitPattern: token)
        cancellation.onCancel {
            if let tok = OpaquePointer(bitPattern: tokenAddr) {
                gc_cancel_token_cancel(tok)
            }
        }
        defer { gc_cancel_token_free(token) }

        return try await run { ptr in
            if cancellation.isCancelled {
                throw TransportError.cancelled
            }
            var errPtr: UnsafeMutablePointer<CChar>?
            let tokPtr = OpaquePointer(bitPattern: tokenAddr)
            guard let jsonPtr = gc_list_directory_json(ptr, storageId, handle, tokPtr, &errPtr) else {
                throw decodeFFIError(errPtr)
            }
            let raw = String(cString: jsonPtr)
            gc_free_string(jsonPtr)
            guard let data = raw.data(using: .utf8) else { return [] }
            return try JSONDecoder().decode([RemoteItem].self, from: data)
        }
    }

    public func fetchThumbnail(for item: RemoteItem) async throws -> Data? {
        try await run { ptr in
            var len: Int = 0
            var errPtr: UnsafeMutablePointer<CChar>?
            guard let bytesPtr = gc_get_thumbnail(ptr, item.objectHandle, &len, &errPtr) else {
                if let errPtr { gc_free_string(errPtr) }
                return nil
            }
            let data = Data(bytes: bytesPtr, count: len)
            gc_free_bytes(bytesPtr, len)
            return data.isEmpty ? nil : data
        }
    }

    public func readRange(for item: RemoteItem, offset: UInt64, length: UInt32) async throws -> Data {
        try await run { ptr in
            var len: Int = 0
            var errPtr: UnsafeMutablePointer<CChar>?
            guard let bytesPtr = gc_read_range(ptr, item.objectHandle, offset, length, &len, &errPtr) else {
                throw decodeFFIError(errPtr)
            }
            let data = Data(bytes: bytesPtr, count: len)
            gc_free_bytes(bytesPtr, len)
            return data
        }
    }

    public func download(
        item: RemoteItem,
        to localURL: URL,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        let token = gc_cancel_token_new()
        let tokenAddr = Int(bitPattern: token)
        cancellation.onCancel {
            if let tok = OpaquePointer(bitPattern: tokenAddr) {
                gc_cancel_token_cancel(tok)
            }
        }
        defer { gc_cancel_token_free(token) }

        try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            let box = ProgressBox(onProgress)
            let unmanaged = Unmanaged.passUnretained(box)
            let tokPtr = OpaquePointer(bitPattern: tokenAddr)
            let rc = localURL.path.withCString { cDest in
                gc_download_file(
                    ptr,
                    item.objectHandle,
                    item.size,
                    cDest,
                    tokPtr,
                    ffiProgressTrampoline,
                    unmanaged.toOpaque(),
                    &errPtr
                )
            }
            if rc != 0 {
                throw decodeFFIError(errPtr)
            }
        }
    }

    public func upload(
        localURL: URL,
        filename: String,
        into directory: DirectoryRef,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> RemoteItem {
        guard case let .mtp(storageId, parentHandle) = directory else {
            throw TransportError.unsupported("Invalid upload target for MTP")
        }
        let token = gc_cancel_token_new()
        let tokenAddr = Int(bitPattern: token)
        cancellation.onCancel {
            if let tok = OpaquePointer(bitPattern: tokenAddr) {
                gc_cancel_token_cancel(tok)
            }
        }
        defer { gc_cancel_token_free(token) }

        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? UInt64) ?? 0
        let newHandle = try await run { ptr -> UInt32 in
            var errPtr: UnsafeMutablePointer<CChar>?
            let box = ProgressBox(onProgress)
            let unmanaged = Unmanaged.passUnretained(box)
            let tokPtr = OpaquePointer(bitPattern: tokenAddr)
            let handle = filename.withCString { cName in
                localURL.path.withCString { cSrc in
                    gc_upload_file(
                        ptr,
                        storageId,
                        parentHandle,
                        cName,
                        cSrc,
                        tokPtr,
                        ffiProgressTrampoline,
                        unmanaged.toOpaque(),
                        &errPtr
                    )
                }
            }
            if handle == 0, errPtr != nil {
                throw decodeFFIError(errPtr)
            }
            return handle
        }

        return RemoteItem(
            objectHandle: newHandle,
            storageId: storageId,
            parentHandle: parentHandle,
            name: filename,
            isDirectory: false,
            size: size,
            modifiedAt: Int64(Date().timeIntervalSince1970)
        )
    }

    public func createFolder(named name: String, in directory: DirectoryRef) async throws {
        guard case let .mtp(storageId, parentHandle) = directory else {
            throw TransportError.unsupported("Invalid directory reference for MTP")
        }
        _ = try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            let handle = name.withCString { cName in
                gc_create_folder(ptr, storageId, parentHandle, cName, &errPtr)
            }
            if handle == 0, errPtr != nil {
                throw decodeFFIError(errPtr)
            }
        }
    }

    public func rename(item: RemoteItem, to newName: String) async throws {
        try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = newName.withCString { cName in
                gc_rename_object(ptr, item.objectHandle, cName, &errPtr)
            }
            if rc != 0 {
                throw decodeFFIError(errPtr)
            }
        }
    }

    public func move(item: RemoteItem, into directory: DirectoryRef) async throws {
        guard case let .mtp(storageId, destHandle) = directory else {
            throw TransportError.unsupported("Invalid destination folder for MTP move")
        }
        try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = gc_move_object(ptr, item.objectHandle, storageId, destHandle, &errPtr)
            if rc != 0 {
                throw decodeFFIError(errPtr)
            }
        }
    }

    public func delete(item: RemoteItem) async throws {
        try await run { ptr in
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = gc_delete_object(ptr, item.objectHandle, &errPtr)
            if rc != 0 {
                throw decodeFFIError(errPtr)
            }
        }
    }

    public func replaceContents(of item: RemoteItem, with localURL: URL) async throws {
        // Attempt Android's native in-place MTP edit extensions first; fallback to delete + upload.
        do {
            try await run { ptr in
                var errPtr: UnsafeMutablePointer<CChar>?
                let rc = localURL.path.withCString { cSrc in
                    gc_edit_object_inplace(ptr, item.objectHandle, cSrc, &errPtr)
                }
                if rc != 0 {
                    throw decodeFFIError(errPtr)
                }
            }
        } catch TransportError.unsupported {
            try await delete(item: item)
            _ = try await upload(
                localURL: localURL,
                filename: item.name,
                into: .mtp(storageId: item.storageId, handle: item.parentHandle),
                cancellation: TransferCancellation(),
                onProgress: { _, _ in }
            )
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self else { cont.resume(); return }
                if let ptr = self.sessionPtr {
                    gc_session_close(ptr)
                    self.sessionPtr = nil
                }
                cont.resume()
            }
        }
    }
}
