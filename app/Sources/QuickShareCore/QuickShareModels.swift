import Foundation

public enum QuickShareDeviceType: Int, Sendable, Equatable {
    case unknown = 0
    case phone = 1
    case tablet = 2
    case computer = 3

    public static func fromRaw(_ value: Int) -> QuickShareDeviceType {
        QuickShareDeviceType(rawValue: value) ?? .unknown
    }

    public var sfSymbol: String {
        switch self {
        case .phone: return "iphone"
        case .tablet: return "ipad"
        case .computer: return "laptopcomputer"
        case .unknown: return "smartphone"
        }
    }
}

public struct QuickSharePeer: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let deviceType: QuickShareDeviceType
    public let isHiddenName: Bool
    public let ipAddress: String?
    public let hasCustomName: Bool

    public init(
        id: String,
        name: String,
        deviceType: QuickShareDeviceType,
        isHiddenName: Bool = false,
        ipAddress: String? = nil,
        hasCustomName: Bool = false
    ) {
        self.id = id
        self.name = name
        self.deviceType = deviceType
        self.isHiddenName = isHiddenName
        self.ipAddress = ipAddress
        self.hasCustomName = hasCustomName
    }
}

public struct QuickShareFileMeta: Sendable, Equatable {
    public let name: String
    public let size: Int64
    public let mimeType: String

    public init(name: String, size: Int64, mimeType: String) {
        self.name = name
        self.size = size
        self.mimeType = mimeType
    }
}

public enum QuickShareIncomingKind: Sendable, Equatable {
    case files([QuickShareFileMeta])
    case url(title: String)
    case text(previewName: String, size: Int64)
}

public struct QuickShareIncomingRequest: Identifiable, Sendable, Equatable {
    public let id: String
    public let senderName: String
    public let senderType: QuickShareDeviceType
    public let pinCode: String
    public let kind: QuickShareIncomingKind

    public var totalBytes: UInt64 {
        switch kind {
        case let .files(files):
            return files.reduce(0) { $0 + UInt64(max(0, $1.size)) }
        case let .text(_, size):
            return UInt64(max(0, size))
        case .url:
            return 0
        }
    }

    public var summaryText: String {
        switch kind {
        case let .files(files):
            if files.count == 1 {
                return files[0].name
            }
            return "\(files.count) files"
        case let .url(title):
            return title
        case let .text(previewName, _):
            return previewName
        }
    }
}

public enum QuickShareDirection: Sendable, Equatable {
    case receive
    case send
}

public enum QuickShareTransferEvent: Sendable {
    case started(id: String, direction: QuickShareDirection, label: String, peerName: String, totalBytes: UInt64)
    case awaitingConsent(id: String, peerName: String, pinCode: String)
    case accepted(id: String)
    case progress(id: String, bytesDone: UInt64, totalBytes: UInt64)
    case finished(id: String, savedURLs: [URL], openedURL: URL?)
    case failed(id: String, message: String)
    case cancelled(id: String)
}

public enum QuickShareError: LocalizedError, Sendable, Equatable {
    case protocolError(String)
    case requiredFieldMissing(String)
    case cryptoError(String)
    case ukey2Failed(String)
    case ioError(String)
    case peerNotFound
    case rejected
    case cancelled
    case notEnoughSpace
    case unsupportedType
    case timedOut
    case unavailable

    public var errorDescription: String? {
        switch self {
        case let .protocolError(msg): return "Quick Share protocol error: \(msg)"
        case let .requiredFieldMissing(field): return "Missing field in Quick Share frame: \(field)"
        case let .cryptoError(msg): return "Quick Share encryption error: \(msg)"
        case let .ukey2Failed(msg): return "Quick Share handshake failed: \(msg)"
        case let .ioError(msg): return "Quick Share file error: \(msg)"
        case .peerNotFound: return "Device is no longer visible. Keep Quick Share open on your phone."
        case .rejected: return "Transfer was declined on the other device."
        case .cancelled: return "Transfer cancelled."
        case .notEnoughSpace: return "Not enough free storage on the receiving device."
        case .unsupportedType: return "Unsupported Quick Share attachment type."
        case .timedOut: return "Quick Share request timed out."
        case .unavailable: return "Phone isn't accepting Quick Share right now. Set Quick Share to Everyone and keep it unlocked."
        }
    }
}

public struct QuickShareEndpointInfo: Sendable, Equatable {
    public var name: String?
    public var deviceType: QuickShareDeviceType

    public init(name: String?, deviceType: QuickShareDeviceType) {
        self.name = name
        self.deviceType = deviceType
    }

    public init?(data: Data) {
        guard data.count >= 17 else { return nil }
        let hasName = (data[0] & 0x10) == 0
        let decodedName: String?
        if hasName {
            guard data.count > 17 else { return nil }
            let nameLen = Int(data[17])
            guard data.count >= 18 + nameLen else { return nil }
            guard let s = String(data: data[18..<(18 + nameLen)], encoding: .utf8) else {
                return nil
            }
            decodedName = s
        } else {
            // Modern Android Quick Share omits the plaintext name in mDNS (17 bytes, bit 4 set).
            decodedName = nil
        }
        let rawType = Int(data[0] & 0x07) >> 1
        self.name = decodedName
        self.deviceType = QuickShareDeviceType.fromRaw(rawType)
    }

    public func serialize() -> Data {
        var bytes: [UInt8] = [UInt8(deviceType.rawValue << 1)]
        bytes.append(contentsOf: QuickShareCrypto.randomBytes(count: 16))
        var utf8 = Array((name ?? "Mac").utf8)
        if utf8.count > 255 {
            utf8 = Array(utf8.prefix(255))
        }
        bytes.append(UInt8(utf8.count))
        bytes.append(contentsOf: utf8)
        return Data(bytes)
    }
}

public enum QuickShareBase64 {
    public static func encodeURLSafe(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeURLSafe(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

public enum QuickSharePathUtils {
    public static func sanitizeFilename(_ raw: String) -> String {
        let trimmedInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedInput
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? ""
        let replaced = base.replacingOccurrences(
            of: #"[\\/?%*:|"<>]"#,
            with: "_",
            options: .regularExpression
        )
        let trimmed = replaced.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return "file"
        }
        return trimmed
    }

    public static func uniqueDestinationURL(in directory: URL, filename: String) -> URL {
        let safeName = sanitizeFilename(filename)
        var candidate = directory.appendingPathComponent(safeName)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let baseURL = candidate.deletingPathExtension()
        let ext = candidate.pathExtension
        var counter = 1
        repeat {
            let suffixed = ext.isEmpty
                ? "\(baseURL.lastPathComponent) (\(counter))"
                : "\(baseURL.lastPathComponent) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(suffixed)
            counter += 1
        } while FileManager.default.fileExists(atPath: candidate.path)
        return candidate
    }
}

public enum QuickShareNetworkUtils {
    /// Normalizes IPv4/IPv6 strings by stripping interface scope suffixes (`%en0`)
    /// and IPv4-mapped IPv6 prefixes (`::ffff:`).
    public static func normalizeIP(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        if s.lowercased().hasPrefix("::ffff:") {
            s = String(s.dropFirst(7))
        }
        return s.isEmpty ? nil : s
    }
}
