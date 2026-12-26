import Foundation

// Minimal, zero-dependency Protobuf wire codec covering the exact subset of fields
// required by Google's Quick Share / Nearby Connections Wi-Fi LAN protocol.

struct ProtoWriter {
    private(set) var data = Data()

    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    mutating func writeTag(field: Int, wireType: UInt64) {
        writeVarint((UInt64(field) << 3) | wireType)
    }

    mutating func writeVarintField(field: Int, value: UInt64) {
        writeTag(field: field, wireType: 0)
        writeVarint(value)
    }

    mutating func writeInt32Field(field: Int, value: Int32) {
        writeVarintField(field: field, value: UInt64(bitPattern: Int64(value)))
    }

    mutating func writeInt64Field(field: Int, value: Int64) {
        writeVarintField(field: field, value: UInt64(bitPattern: value))
    }

    mutating func writeBoolField(field: Int, value: Bool) {
        writeVarintField(field: field, value: value ? 1 : 0)
    }

    mutating func writeBytesField(field: Int, value: Data) {
        writeTag(field: field, wireType: 2)
        writeVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func writeStringField(field: Int, value: String) {
        writeBytesField(field: field, value: Data(value.utf8))
    }

    mutating func writeMessageField(field: Int, value: Data) {
        writeBytesField(field: field, value: value)
    }
}

struct ProtoReader {
    private let bytes: [UInt8]
    private(set) var index: Int = 0

    init(data: Data) {
        self.bytes = [UInt8](data)
    }

    var hasMore: Bool {
        index < bytes.count
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count {
            let b = bytes[index]
            index += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 70 {
                throw QuickShareError.protocolError("Protobuf varint overflow")
            }
        }
        throw QuickShareError.protocolError("Truncated protobuf varint")
    }

    mutating func readTag() throws -> (field: Int, wireType: Int) {
        let raw = try readVarint()
        return (field: Int(raw >> 3), wireType: Int(raw & 0x07))
    }

    mutating func readBytes() throws -> Data {
        let len = try Int(readVarint())
        guard len >= 0, index + len <= bytes.count else {
            throw QuickShareError.protocolError("Truncated protobuf length-delimited field")
        }
        let slice = Data(bytes[index..<(index + len)])
        index += len
        return slice
    }

    mutating func readString() throws -> String {
        let d = try readBytes()
        guard let s = String(data: d, encoding: .utf8) else {
            throw QuickShareError.protocolError("Invalid UTF-8 in protobuf string")
        }
        return s
    }

    mutating func skip(wireType: Int) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            guard index + 8 <= bytes.count else { throw QuickShareError.protocolError("Truncated fixed64") }
            index += 8
        case 2:
            _ = try readBytes()
        case 5:
            guard index + 4 <= bytes.count else { throw QuickShareError.protocolError("Truncated fixed32") }
            index += 4
        default:
            throw QuickShareError.protocolError("Unsupported protobuf wire type \(wireType)")
        }
    }
}

// MARK: - securemessage.proto

enum SMSigScheme: Int {
    case hmacSha256 = 1
    case ecdsaP256Sha256 = 2
}

enum SMEncScheme: Int {
    case none = 1
    case aes256Cbc = 2
}

enum SMPublicKeyType: Int {
    case ecP256 = 1
}

struct SMEcP256PublicKey {
    var x: Data = Data()
    var y: Data = Data()

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeBytesField(field: 1, value: x)
        w.writeBytesField(field: 2, value: y)
        return w.data
    }

    static func decode(from data: Data) throws -> SMEcP256PublicKey {
        var r = ProtoReader(data: data)
        var msg = SMEcP256PublicKey()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.x = try r.readBytes()
            case (2, 2): msg.y = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SMGenericPublicKey {
    var type: Int = SMPublicKeyType.ecP256.rawValue
    var ecP256PublicKey: SMEcP256PublicKey?

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: Int32(type))
        if let ec = ecP256PublicKey {
            w.writeMessageField(field: 2, value: ec.encode())
        }
        return w.data
    }

    static func decode(from data: Data) throws -> SMGenericPublicKey {
        var r = ProtoReader(data: data)
        var msg = SMGenericPublicKey()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.type = Int(Int32(truncatingIfNeeded: try r.readVarint()))
            case (2, 2): msg.ecP256PublicKey = try SMEcP256PublicKey.decode(from: try r.readBytes())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SMHeader {
    var signatureScheme: Int = SMSigScheme.hmacSha256.rawValue
    var encryptionScheme: Int = SMEncScheme.aes256Cbc.rawValue
    var iv: Data?
    var publicMetadata: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: Int32(signatureScheme))
        w.writeInt32Field(field: 2, value: Int32(encryptionScheme))
        if let iv { w.writeBytesField(field: 5, value: iv) }
        if let publicMetadata { w.writeBytesField(field: 6, value: publicMetadata) }
        return w.data
    }

    static func decode(from data: Data) throws -> SMHeader {
        var r = ProtoReader(data: data)
        var msg = SMHeader()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.signatureScheme = Int(Int32(truncatingIfNeeded: try r.readVarint()))
            case (2, 0): msg.encryptionScheme = Int(Int32(truncatingIfNeeded: try r.readVarint()))
            case (5, 2): msg.iv = try r.readBytes()
            case (6, 2): msg.publicMetadata = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SMHeaderAndBody {
    var header: SMHeader = SMHeader()
    var body: Data = Data()

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(field: 1, value: header.encode())
        w.writeBytesField(field: 2, value: body)
        return w.data
    }

    static func decode(from data: Data) throws -> SMHeaderAndBody {
        var r = ProtoReader(data: data)
        var msg = SMHeaderAndBody()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.header = try SMHeader.decode(from: try r.readBytes())
            case (2, 2): msg.body = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SMSecureMessage {
    var headerAndBody: Data?
    var signature: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        if let headerAndBody { w.writeBytesField(field: 1, value: headerAndBody) }
        if let signature { w.writeBytesField(field: 2, value: signature) }
        return w.data
    }

    static func decode(from data: Data) throws -> SMSecureMessage {
        var r = ProtoReader(data: data)
        var msg = SMSecureMessage()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.headerAndBody = try r.readBytes()
            case (2, 2): msg.signature = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

// MARK: - securegcm.proto & device_to_device_messages.proto

struct GcmMetadata {
    static let deviceToDeviceMessageType: Int32 = 13

    var type: Int32 = deviceToDeviceMessageType
    var version: Int32 = 1

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: type)
        w.writeInt32Field(field: 2, value: version)
        return w.data
    }
}

struct D2DMessage {
    var message: Data?
    var sequenceNumber: Int32?

    func encode() -> Data {
        var w = ProtoWriter()
        if let message { w.writeBytesField(field: 1, value: message) }
        if let sequenceNumber { w.writeInt32Field(field: 2, value: sequenceNumber) }
        return w.data
    }

    static func decode(from data: Data) throws -> D2DMessage {
        var r = ProtoReader(data: data)
        var msg = D2DMessage()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.message = try r.readBytes()
            case (2, 0): msg.sequenceNumber = Int32(truncatingIfNeeded: try r.readVarint())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

// MARK: - ukey.proto

enum Ukey2MsgType: Int32 {
    case unknown = 0
    case alert = 1
    case clientInit = 2
    case serverInit = 3
    case clientFinish = 4
}

enum Ukey2Cipher: Int32 {
    case reserved = 0
    case p256Sha512 = 100
    case curve25519Sha512 = 200
}

enum Ukey2AlertType: Int32 {
    case badMessage = 1
    case badMessageType = 2
    case incorrectMessage = 3
    case badMessageData = 4
    case badVersion = 100
    case badRandom = 101
    case badHandshakeCipher = 102
    case badNextProtocol = 103
    case badPublicKey = 104
    case internalError = 200
}

struct Ukey2Message {
    var messageType: Int32?
    var messageData: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        if let messageType { w.writeInt32Field(field: 1, value: messageType) }
        if let messageData { w.writeBytesField(field: 2, value: messageData) }
        return w.data
    }

    static func decode(from data: Data) throws -> Ukey2Message {
        var r = ProtoReader(data: data)
        var msg = Ukey2Message()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.messageType = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.messageData = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct Ukey2Alert {
    var type: Int32

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: type)
        return w.data
    }
}

struct Ukey2CipherCommitment {
    var handshakeCipher: Int32 = 0
    var commitment: Data = Data()

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: handshakeCipher)
        w.writeBytesField(field: 2, value: commitment)
        return w.data
    }

    static func decode(from data: Data) throws -> Ukey2CipherCommitment {
        var r = ProtoReader(data: data)
        var msg = Ukey2CipherCommitment()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.handshakeCipher = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.commitment = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct Ukey2ClientInit {
    var version: Int32 = 0
    var random: Data = Data()
    var cipherCommitments: [Ukey2CipherCommitment] = []
    var nextProtocol: String = ""

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: version)
        w.writeBytesField(field: 2, value: random)
        for c in cipherCommitments {
            w.writeMessageField(field: 3, value: c.encode())
        }
        w.writeStringField(field: 4, value: nextProtocol)
        return w.data
    }

    static func decode(from data: Data) throws -> Ukey2ClientInit {
        var r = ProtoReader(data: data)
        var msg = Ukey2ClientInit()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.version = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.random = try r.readBytes()
            case (3, 2): msg.cipherCommitments.append(try Ukey2CipherCommitment.decode(from: try r.readBytes()))
            case (4, 2): msg.nextProtocol = try r.readString()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct Ukey2ServerInit {
    var version: Int32 = 0
    var random: Data = Data()
    var handshakeCipher: Int32 = 0
    var publicKey: Data = Data()

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: version)
        w.writeBytesField(field: 2, value: random)
        w.writeInt32Field(field: 3, value: handshakeCipher)
        w.writeBytesField(field: 4, value: publicKey)
        return w.data
    }

    static func decode(from data: Data) throws -> Ukey2ServerInit {
        var r = ProtoReader(data: data)
        var msg = Ukey2ServerInit()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.version = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.random = try r.readBytes()
            case (3, 0): msg.handshakeCipher = Int32(truncatingIfNeeded: try r.readVarint())
            case (4, 2): msg.publicKey = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct Ukey2ClientFinished {
    var publicKey: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        if let publicKey { w.writeBytesField(field: 1, value: publicKey) }
        return w.data
    }

    static func decode(from data: Data) throws -> Ukey2ClientFinished {
        var r = ProtoReader(data: data)
        var msg = Ukey2ClientFinished()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.publicKey = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

// MARK: - offline_wire_formats.proto

enum OfflineFrameType: Int32 {
    case unknown = 0
    case connectionRequest = 1
    case connectionResponse = 2
    case payloadTransfer = 3
    case bandwidthUpgradeNegotiation = 4
    case keepAlive = 5
    case disconnection = 6
}

enum OfflineMedium: Int32 {
    case wifiLan = 5
}

enum OfflineOsType: Int32 {
    case unknown = 0
    case android = 1
    case chromeOS = 2
    case windows = 3
    case apple = 4
}

struct OfflineConnectionRequest {
    var endpointID: String?
    var endpointName: String?
    var mediums: [Int32] = []
    var endpointInfo: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        if let endpointID { w.writeStringField(field: 1, value: endpointID) }
        if let endpointName { w.writeStringField(field: 2, value: endpointName) }
        for m in mediums {
            w.writeInt32Field(field: 5, value: m)
        }
        if let endpointInfo { w.writeBytesField(field: 6, value: endpointInfo) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflineConnectionRequest {
        var r = ProtoReader(data: data)
        var msg = OfflineConnectionRequest()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.endpointID = try r.readString()
            case (2, 2): msg.endpointName = try r.readString()
            case (5, 0): msg.mediums.append(Int32(truncatingIfNeeded: try r.readVarint()))
            case (5, 2):
                var sub = ProtoReader(data: try r.readBytes())
                while sub.hasMore { msg.mediums.append(Int32(truncatingIfNeeded: try sub.readVarint())) }
            case (6, 2): msg.endpointInfo = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflineOsInfo {
    var type: Int32 = OfflineOsType.apple.rawValue

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: type)
        return w.data
    }
}

struct OfflineConnectionResponse {
    static let responseAccept: Int32 = 1
    static let responseReject: Int32 = 2

    var status: Int32?
    var response: Int32?
    var osInfo: OfflineOsInfo?

    func encode() -> Data {
        var w = ProtoWriter()
        if let status { w.writeInt32Field(field: 1, value: status) }
        if let response { w.writeInt32Field(field: 3, value: response) }
        if let osInfo { w.writeMessageField(field: 4, value: osInfo.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflineConnectionResponse {
        var r = ProtoReader(data: data)
        var msg = OfflineConnectionResponse()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.status = Int32(truncatingIfNeeded: try r.readVarint())
            case (3, 0): msg.response = Int32(truncatingIfNeeded: try r.readVarint())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflinePayloadHeader {
    static let typeBytes: Int32 = 1
    static let typeFile: Int32 = 2

    var id: Int64?
    var type: Int32?
    var totalSize: Int64?
    var isSensitive: Bool?

    func encode() -> Data {
        var w = ProtoWriter()
        if let id { w.writeInt64Field(field: 1, value: id) }
        if let type { w.writeInt32Field(field: 2, value: type) }
        if let totalSize { w.writeInt64Field(field: 3, value: totalSize) }
        if let isSensitive { w.writeBoolField(field: 4, value: isSensitive) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflinePayloadHeader {
        var r = ProtoReader(data: data)
        var msg = OfflinePayloadHeader()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.id = Int64(bitPattern: try r.readVarint())
            case (2, 0): msg.type = Int32(truncatingIfNeeded: try r.readVarint())
            case (3, 0): msg.totalSize = Int64(bitPattern: try r.readVarint())
            case (4, 0): msg.isSensitive = (try r.readVarint()) != 0
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflinePayloadChunk {
    var flags: Int32?
    var offset: Int64?
    var body: Data?

    func encode() -> Data {
        var w = ProtoWriter()
        if let flags { w.writeInt32Field(field: 1, value: flags) }
        if let offset { w.writeInt64Field(field: 2, value: offset) }
        if let body { w.writeBytesField(field: 3, value: body) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflinePayloadChunk {
        var r = ProtoReader(data: data)
        var msg = OfflinePayloadChunk()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.flags = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 0): msg.offset = Int64(bitPattern: try r.readVarint())
            case (3, 2): msg.body = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflinePayloadTransfer {
    static let packetTypeData: Int32 = 1

    var packetType: Int32?
    var payloadHeader: OfflinePayloadHeader?
    var payloadChunk: OfflinePayloadChunk?

    func encode() -> Data {
        var w = ProtoWriter()
        if let packetType { w.writeInt32Field(field: 1, value: packetType) }
        if let payloadHeader { w.writeMessageField(field: 2, value: payloadHeader.encode()) }
        if let payloadChunk { w.writeMessageField(field: 3, value: payloadChunk.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflinePayloadTransfer {
        var r = ProtoReader(data: data)
        var msg = OfflinePayloadTransfer()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.packetType = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.payloadHeader = try OfflinePayloadHeader.decode(from: try r.readBytes())
            case (3, 2): msg.payloadChunk = try OfflinePayloadChunk.decode(from: try r.readBytes())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflineKeepAlive {
    var ack: Bool = false

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeBoolField(field: 1, value: ack)
        return w.data
    }
}

struct OfflineV1Frame {
    var type: Int32?
    var connectionRequest: OfflineConnectionRequest?
    var connectionResponse: OfflineConnectionResponse?
    var payloadTransfer: OfflinePayloadTransfer?
    var keepAlive: OfflineKeepAlive?
    var hasDisconnection: Bool = false

    func encode() -> Data {
        var w = ProtoWriter()
        if let type { w.writeInt32Field(field: 1, value: type) }
        if let connectionRequest { w.writeMessageField(field: 2, value: connectionRequest.encode()) }
        if let connectionResponse { w.writeMessageField(field: 3, value: connectionResponse.encode()) }
        if let payloadTransfer { w.writeMessageField(field: 4, value: payloadTransfer.encode()) }
        if let keepAlive { w.writeMessageField(field: 6, value: keepAlive.encode()) }
        if hasDisconnection { w.writeMessageField(field: 7, value: Data()) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflineV1Frame {
        var r = ProtoReader(data: data)
        var msg = OfflineV1Frame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.type = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.connectionRequest = try OfflineConnectionRequest.decode(from: try r.readBytes())
            case (3, 2): msg.connectionResponse = try OfflineConnectionResponse.decode(from: try r.readBytes())
            case (4, 2): msg.payloadTransfer = try OfflinePayloadTransfer.decode(from: try r.readBytes())
            case (6, 2):
                _ = try r.readBytes()
                msg.keepAlive = OfflineKeepAlive()
            case (7, 2):
                _ = try r.readBytes()
                msg.hasDisconnection = true
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct OfflineFrame {
    var version: Int32 = 1
    var v1: OfflineV1Frame?

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: version)
        if let v1 { w.writeMessageField(field: 2, value: v1.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> OfflineFrame {
        var r = ProtoReader(data: data)
        var msg = OfflineFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.version = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.v1 = try OfflineV1Frame.decode(from: try r.readBytes())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

// MARK: - wire_format.proto (sharing.nearby)

enum SharingFrameType: Int32 {
    case unknown = 0
    case introduction = 1
    case response = 2
    case pairedKeyEncryption = 3
    case pairedKeyResult = 4
    case cancel = 6
}

enum SharingFileType: Int32 {
    case unknown = 0
    case image = 1
    case video = 2
    case androidApp = 3
    case audio = 4
    case document = 5
}

enum SharingTextType: Int32 {
    case unknown = 0
    case text = 1
    case url = 2
}

enum SharingResponseStatus: Int32 {
    case unknown = 0
    case accept = 1
    case reject = 2
    case notEnoughSpace = 3
    case unsupportedAttachmentType = 4
    case timedOut = 5
}

enum SharingPairedKeyStatus: Int32 {
    case unknown = 0
    case success = 1
    case fail = 2
    case unable = 3
}

struct SharingFileMetadata {
    var name: String = ""
    var type: Int32 = 0
    var payloadID: Int64 = 0
    var size: Int64 = 0
    var mimeType: String = "application/octet-stream"

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeStringField(field: 1, value: name)
        w.writeInt32Field(field: 2, value: type)
        w.writeInt64Field(field: 3, value: payloadID)
        w.writeInt64Field(field: 4, value: size)
        w.writeStringField(field: 5, value: mimeType)
        return w.data
    }

    static func decode(from data: Data) throws -> SharingFileMetadata {
        var r = ProtoReader(data: data)
        var msg = SharingFileMetadata()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.name = try r.readString()
            case (2, 0): msg.type = Int32(truncatingIfNeeded: try r.readVarint())
            case (3, 0): msg.payloadID = Int64(bitPattern: try r.readVarint())
            case (4, 0): msg.size = Int64(bitPattern: try r.readVarint())
            case (5, 2): msg.mimeType = try r.readString()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingTextMetadata {
    var textTitle: String = ""
    var type: Int32 = 0
    var payloadID: Int64 = 0
    var size: Int64 = 0

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeStringField(field: 2, value: textTitle)
        w.writeInt32Field(field: 3, value: type)
        w.writeInt64Field(field: 4, value: payloadID)
        w.writeInt64Field(field: 5, value: size)
        return w.data
    }

    static func decode(from data: Data) throws -> SharingTextMetadata {
        var r = ProtoReader(data: data)
        var msg = SharingTextMetadata()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (2, 2): msg.textTitle = try r.readString()
            case (3, 0): msg.type = Int32(truncatingIfNeeded: try r.readVarint())
            case (4, 0): msg.payloadID = Int64(bitPattern: try r.readVarint())
            case (5, 0): msg.size = Int64(bitPattern: try r.readVarint())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingIntroductionFrame {
    var fileMetadata: [SharingFileMetadata] = []
    var textMetadata: [SharingTextMetadata] = []

    func encode() -> Data {
        var w = ProtoWriter()
        for f in fileMetadata { w.writeMessageField(field: 1, value: f.encode()) }
        for t in textMetadata { w.writeMessageField(field: 2, value: t.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> SharingIntroductionFrame {
        var r = ProtoReader(data: data)
        var msg = SharingIntroductionFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.fileMetadata.append(try SharingFileMetadata.decode(from: try r.readBytes()))
            case (2, 2): msg.textMetadata.append(try SharingTextMetadata.decode(from: try r.readBytes()))
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingConnectionResponseFrame {
    var status: Int32 = 0

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: status)
        return w.data
    }

    static func decode(from data: Data) throws -> SharingConnectionResponseFrame {
        var r = ProtoReader(data: data)
        var msg = SharingConnectionResponseFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.status = Int32(truncatingIfNeeded: try r.readVarint())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingPairedKeyEncryptionFrame {
    var signedData: Data = Data()
    var secretIDHash: Data = Data()

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeBytesField(field: 1, value: signedData)
        w.writeBytesField(field: 2, value: secretIDHash)
        return w.data
    }

    static func decode(from data: Data) throws -> SharingPairedKeyEncryptionFrame {
        var r = ProtoReader(data: data)
        var msg = SharingPairedKeyEncryptionFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 2): msg.signedData = try r.readBytes()
            case (2, 2): msg.secretIDHash = try r.readBytes()
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingPairedKeyResultFrame {
    var status: Int32 = SharingPairedKeyStatus.unable.rawValue

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: status)
        return w.data
    }

    static func decode(from data: Data) throws -> SharingPairedKeyResultFrame {
        var r = ProtoReader(data: data)
        var msg = SharingPairedKeyResultFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.status = Int32(truncatingIfNeeded: try r.readVarint())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingV1Frame {
    var type: Int32?
    var introduction: SharingIntroductionFrame?
    var connectionResponse: SharingConnectionResponseFrame?
    var pairedKeyEncryption: SharingPairedKeyEncryptionFrame?
    var pairedKeyResult: SharingPairedKeyResultFrame?

    func encode() -> Data {
        var w = ProtoWriter()
        if let type { w.writeInt32Field(field: 1, value: type) }
        if let introduction { w.writeMessageField(field: 2, value: introduction.encode()) }
        if let connectionResponse { w.writeMessageField(field: 3, value: connectionResponse.encode()) }
        if let pairedKeyEncryption { w.writeMessageField(field: 4, value: pairedKeyEncryption.encode()) }
        if let pairedKeyResult { w.writeMessageField(field: 5, value: pairedKeyResult.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> SharingV1Frame {
        var r = ProtoReader(data: data)
        var msg = SharingV1Frame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.type = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.introduction = try SharingIntroductionFrame.decode(from: try r.readBytes())
            case (3, 2): msg.connectionResponse = try SharingConnectionResponseFrame.decode(from: try r.readBytes())
            case (4, 2): msg.pairedKeyEncryption = try SharingPairedKeyEncryptionFrame.decode(from: try r.readBytes())
            case (5, 2): msg.pairedKeyResult = try SharingPairedKeyResultFrame.decode(from: try r.readBytes())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}

struct SharingFrame {
    var version: Int32 = 1
    var v1: SharingV1Frame?

    func encode() -> Data {
        var w = ProtoWriter()
        w.writeInt32Field(field: 1, value: version)
        if let v1 { w.writeMessageField(field: 2, value: v1.encode()) }
        return w.data
    }

    static func decode(from data: Data) throws -> SharingFrame {
        var r = ProtoReader(data: data)
        var msg = SharingFrame()
        while r.hasMore {
            let (field, wt) = try r.readTag()
            switch (field, wt) {
            case (1, 0): msg.version = Int32(truncatingIfNeeded: try r.readVarint())
            case (2, 2): msg.v1 = try SharingV1Frame.decode(from: try r.readBytes())
            default: try r.skip(wireType: wt)
            }
        }
        return msg
    }
}
