import Foundation
import Network
import TransportCore

public struct ByteRange: Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64 // inclusive

    public init(start: UInt64, end: UInt64) {
        self.start = start
        self.end = end
    }

    public var length: UInt64 { end >= start ? (end - start + 1) : 0 }

    public static func parse(header: String, totalSize: UInt64) -> ByteRange? {
        guard totalSize > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty, let suffix = UInt64(parts[1]), suffix > 0 {
            let len = min(suffix, totalSize)
            return ByteRange(start: totalSize - len, end: totalSize - 1)
        }
        guard let start = UInt64(parts[0]), start < totalSize else { return nil }
        if parts[1].isEmpty {
            return ByteRange(start: start, end: totalSize - 1)
        }
        guard let end = UInt64(parts[1]), end >= start else { return nil }
        return ByteRange(start: start, end: min(end, totalSize - 1))
    }
}

public enum MediaFormatSupport {
    /// Formats macOS AVFoundation / AVPlayerView decode natively.
    public static let nativeAVKitExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mp3", "m4a", "wav", "aac", "aiff", "flac", "caf",
    ]

    /// Video/audio container formats that require an external player like IINA, VLC, or mpv.
    public static let externalOnlyExtensions: Set<String> = [
        "mkv", "avi", "webm", "wmv", "flv", "ts", "m2ts", "ogv", "ogg", "opus", "rmvb",
    ]

    public static func isNativelyPlayable(_ item: RemoteItem) -> Bool {
        nativeAVKitExtensions.contains(item.fileExtension)
    }

    public static func requiresExternalPlayer(_ item: RemoteItem) -> Bool {
        externalOnlyExtensions.contains(item.fileExtension)
    }

    /// Returns a URL to an installed player that supports streaming HTTP range URLs (MKV, AVI, etc.).
    public static func detectExternalStreamingPlayer() -> (name: String, appURL: URL)? {
        let candidates: [(String, String)] = [
            ("IINA", "/Applications/IINA.app"),
            ("VLC", "/Applications/VLC.app"),
            ("mpv", "/Applications/mpv.app"),
            ("Elmedia Video Player", "/Applications/Elmedia Video Player.app"),
            ("Infuse", "/Applications/Infuse.app"),
        ]
        for (name, path) in candidates where FileManager.default.fileExists(atPath: path) {
            return (name, URL(fileURLWithPath: path))
        }
        return nil
    }
}

/// Loopback-only HTTP/1.1 range server (`127.0.0.1:<ephemeral-port>`) protected by a random
/// per-session token. Allows `AVPlayerView` or external players (IINA/VLC) to stream & scrub
/// large videos directly over USB without copying the entire file first.
public actor RangeStreamServer {
    private struct StreamRegistration: Sendable {
        let item: RemoteItem
        let transport: any DeviceTransport
    }

    private var listener: NWListener?
    private var port: UInt16 = 0
    private let sessionToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var registrations: [String: StreamRegistration] = [:]
    private let queue = DispatchQueue(label: "io.github.greencord.range-server", qos: .userInitiated)

    public init() {}

    public func start() async throws {
        if listener != nil && port != 0 { return }
        stop()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            final class OnceFlag: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if done { return false }
                    done = true
                    return true
                }
            }
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() {
                        if let p = listener.port?.rawValue, p != 0 {
                            cont.resume(returning: p)
                        } else {
                            cont.resume(throwing: TransportError.unsupported("Local stream server failed to bind a port"))
                        }
                    }
                case .failed(let err):
                    if once.claim() {
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if once.claim() {
                        cont.resume(throwing: TransportError.cancelled)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                Task { await self?.handleConnection(conn) }
            }
            listener.start(queue: queue)
        }
        self.port = readyPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        registrations.removeAll()
        port = 0
    }

    public func register(item: RemoteItem, transport: any DeviceTransport) async throws -> URL {
        if listener == nil || port == 0 {
            try await start()
        }
        guard port != 0 else {
            throw TransportError.unsupported("Local stream server port unavailable")
        }
        let streamId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        registrations[streamId] = StreamRegistration(item: item, transport: transport)
        let safeName = PreviewCache.sanitizedFilename(item.name)
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "media"
        let urlString = "http://127.0.0.1:\(port)/\(sessionToken)/\(streamId)/\(safeName)"
        guard let url = URL(string: urlString) else {
            throw TransportError.unsupported("Failed to construct local stream URL")
        }
        return url
    }

    public func unregisterAll() {
        registrations.removeAll()
    }

    private func lookup(token: String, streamId: String) -> StreamRegistration? {
        guard token == sessionToken else { return nil }
        return registrations[streamId]
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, err in
            guard let self, err == nil, let data, let requestText = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            Task {
                await self.serve(requestText: requestText, on: conn)
            }
        }
    }

    private func serve(requestText: String, on conn: NWConnection) async {
        let lines = requestText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimple(conn, status: "400 Bad Request", body: "Invalid request")
            return
        }
        let tokens = requestLine.split(separator: " ").map(String.init)
        guard tokens.count >= 2 else {
            sendSimple(conn, status: "400 Bad Request", body: "Invalid request line")
            return
        }
        let method = tokens[0].uppercased()
        let pathParts = tokens[1].split(separator: "/").map(String.init)
        guard pathParts.count >= 2, let reg = lookup(token: pathParts[0], streamId: pathParts[1]) else {
            sendSimple(conn, status: "403 Forbidden", body: "Forbidden")
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            }
        }

        let total = reg.item.size
        let mime = reg.item.mimeType.isEmpty ? "application/octet-stream" : reg.item.mimeType

        if method == "HEAD" {
            let hdr = """
            HTTP/1.1 200 OK\r
            Content-Type: \(mime)\r
            Content-Length: \(total)\r
            Accept-Ranges: bytes\r
            Connection: close\r
            \r\n
            """
            conn.send(content: Data(hdr.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        // Keep USB slice modest (1 MiB) so scrubbing stays responsive even over USB 2.0.
        let maxSliceBytes: UInt64 = 1024 * 1024
        let requestedRange: ByteRange
        let statusLine: String
        if let rangeHeader, let parsed = ByteRange.parse(header: rangeHeader, totalSize: total) {
            let cappedEnd = min(parsed.end, parsed.start + maxSliceBytes - 1)
            requestedRange = ByteRange(start: parsed.start, end: cappedEnd)
            statusLine = "206 Partial Content"
        } else {
            let initialEnd = total == 0 ? 0 : min(total - 1, maxSliceBytes - 1)
            requestedRange = ByteRange(start: 0, end: initialEnd)
            statusLine = total > 0 ? "206 Partial Content" : "200 OK"
        }

        do {
            let payload: Data
            if total == 0 {
                payload = Data()
            } else {
                payload = try await reg.transport.readRange(
                    for: reg.item,
                    offset: requestedRange.start,
                    length: UInt32(requestedRange.length)
                )
            }
            var headers = "HTTP/1.1 \(statusLine)\r\n"
            headers += "Content-Type: \(mime)\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Length: \(payload.count)\r\n"
            if total > 0 && !payload.isEmpty {
                let actualEnd = requestedRange.start + UInt64(payload.count) - 1
                headers += "Content-Range: bytes \(requestedRange.start)-\(actualEnd)/\(total)\r\n"
            }
            headers += "Connection: close\r\n\r\n"

            var full = Data(headers.utf8)
            full.append(payload)
            conn.send(content: full, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
        } catch {
            sendSimple(conn, status: "502 Bad Gateway", body: error.localizedDescription)
        }
    }

    private func sendSimple(_ conn: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let hdr = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var full = Data(hdr.utf8)
        full.append(bodyData)
        conn.send(content: full, completion: .contentProcessed { _ in conn.cancel() })
    }
}
