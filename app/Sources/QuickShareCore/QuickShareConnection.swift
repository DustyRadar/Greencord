import CryptoKit
import Foundation
import Network

class QuickShareConnection: @unchecked Sendable {
    static let maxFrameLength: UInt32 = 8 * 1024 * 1024

    let id: String
    let queue: DispatchQueue
    let connection: NWConnection

    var remoteDeviceName: String = "Android Phone"
    var remoteDeviceType: QuickShareDeviceType = .phone
    var encryptionDone = false
    var connectionClosed = false
    var lastError: Error?

    // UKEY2 & session crypto
    var privateKey: P256.KeyAgreement.PrivateKey?
    var ukeyClientInitRaw: Data?
    var ukeyServerInitRaw: Data?
    var sessionKeys: QuickShareSessionKeys?

    // Sequence counters (encrypted D2DMessage)
    private var sendSeq: Int32 = 0
    private var recvSeq: Int32 = 0

    // Reassembly for multi-chunk BYTES payloads
    private var bytesBuffers: [Int64: Data] = [:]

    var isServer: Bool { false }

    init(connection: NWConnection, id: String, queue: DispatchQueue) {
        self.connection = connection
        self.id = id
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.connectionReady()
                self.receiveNextFrameLength()
            case let .failed(err):
                self.lastError = err
                self.closeInternal()
            case .cancelled:
                self.closeInternal()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func connectionReady() {}

    func handleClosed() {}

    func processReceivedFrame(_ frameData: Data) {}

    func processSharingFrame(_ frame: SharingFrame) throws {}

    func processFileChunk(_ transfer: OfflinePayloadTransfer) throws {
        throw QuickShareError.protocolError("Unexpected file chunk")
    }

    func processBytesPayload(_ data: Data, id payloadID: Int64) throws -> Bool {
        false
    }

    func fail(with error: Error) {
        lastError = error
        closeInternal()
    }

    func closeInternal() {
        guard !connectionClosed else { return }
        connectionClosed = true
        connection.cancel()
        handleClosed()
    }

    func sendDisconnectionAndClose() {
        let v1 = OfflineV1Frame(type: OfflineFrameType.disconnection.rawValue, hasDisconnection: true)
        let frame = OfflineFrame(version: 1, v1: v1).encode()
        let finishSend: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                self.closeInternal()
            })
        }
        if encryptionDone {
            do {
                try encryptAndSendOfflineFrame(frame, completion: finishSend)
            } catch {
                closeInternal()
            }
        } else {
            sendRawFrame(frame, completion: finishSend)
        }
    }

    func sendUkey2Alert(_ type: Ukey2AlertType) {
        let alert = Ukey2Alert(type: type.rawValue).encode()
        let msg = Ukey2Message(messageType: Ukey2MsgType.alert.rawValue, messageData: alert).encode()
        sendRawFrame(msg) { [weak self] in
            self?.closeInternal()
        }
    }

    func sendKeepAlive(ack: Bool) {
        let v1 = OfflineV1Frame(type: OfflineFrameType.keepAlive.rawValue, keepAlive: OfflineKeepAlive(ack: ack))
        let frame = OfflineFrame(version: 1, v1: v1).encode()
        if encryptionDone {
            try? encryptAndSendOfflineFrame(frame)
        } else {
            sendRawFrame(frame)
        }
    }

    func sendRawFrame(_ payload: Data, completion: (@Sendable () -> Void)? = nil) {
        guard !connectionClosed else { return }
        let len = UInt32(payload.count)
        var framed = Data(capacity: payload.count + 4)
        framed.append(UInt8((len >> 24) & 0xFF))
        framed.append(UInt8((len >> 16) & 0xFF))
        framed.append(UInt8((len >> 8) & 0xFF))
        framed.append(UInt8(len & 0xFF))
        framed.append(payload)
        connection.send(content: framed, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if let err {
                self.lastError = err
                self.closeInternal()
                return
            }
            completion?()
        })
    }

    func encryptAndSendOfflineFrame(_ offlineFrameData: Data, completion: (@Sendable () -> Void)? = nil) throws {
        guard let keys = sessionKeys else {
            throw QuickShareError.cryptoError("Missing session keys")
        }
        sendSeq += 1
        let d2d = D2DMessage(message: offlineFrameData, sequenceNumber: sendSeq).encode()
        let encrypted = try QuickShareCrypto.encryptSecureMessage(
            plaintext: d2d,
            encryptKey: keys.encryptKey,
            hmacKey: keys.sendHmacKey
        )
        sendRawFrame(encrypted, completion: completion)
    }

    func sendSharingFrame(_ frame: SharingFrame) throws {
        let payloadID = Int64.random(in: 1...Int64.max)
        try sendBytesPayload(frame.encode(), payloadID: payloadID)
    }

    func sendBytesPayload(_ data: Data, payloadID: Int64) throws {
        let total = Int64(data.count)
        let header = OfflinePayloadHeader(
            id: payloadID,
            type: OfflinePayloadHeader.typeBytes,
            totalSize: total,
            isSensitive: false
        )
        let dataChunk = OfflinePayloadChunk(flags: 0, offset: 0, body: data)
        let dataTransfer = OfflinePayloadTransfer(
            packetType: OfflinePayloadTransfer.packetTypeData,
            payloadHeader: header,
            payloadChunk: dataChunk
        )
        let dataFrame = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(type: OfflineFrameType.payloadTransfer.rawValue, payloadTransfer: dataTransfer)
        ).encode()
        try encryptAndSendOfflineFrame(dataFrame)

        let eofChunk = OfflinePayloadChunk(flags: 1, offset: total, body: nil)
        let eofTransfer = OfflinePayloadTransfer(
            packetType: OfflinePayloadTransfer.packetTypeData,
            payloadHeader: header,
            payloadChunk: eofChunk
        )
        let eofFrame = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(type: OfflineFrameType.payloadTransfer.rawValue, payloadTransfer: eofTransfer)
        ).encode()
        try encryptAndSendOfflineFrame(eofFrame)
    }

    func decryptAndProcessSecureMessage(_ rawData: Data) throws {
        guard let keys = sessionKeys else {
            throw QuickShareError.cryptoError("Missing session keys")
        }
        let smsg = try SMSecureMessage.decode(from: rawData)
        let plain = try QuickShareCrypto.decryptSecureMessage(
            smsg,
            decryptKey: keys.decryptKey,
            hmacKey: keys.recvHmacKey
        )
        let d2d = try D2DMessage.decode(from: plain)
        guard let innerData = d2d.message, let seq = d2d.sequenceNumber else {
            throw QuickShareError.requiredFieldMissing("d2dMessage.message|sequenceNumber")
        }
        recvSeq += 1
        guard seq == recvSeq else {
            throw QuickShareError.protocolError("Unexpected sequence number \(seq), expected \(recvSeq)")
        }

        let offlineFrame = try OfflineFrame.decode(from: innerData)
        guard let v1 = offlineFrame.v1, let frameType = v1.type else {
            return
        }

        switch frameType {
        case OfflineFrameType.payloadTransfer.rawValue:
            guard let transfer = v1.payloadTransfer,
                  let header = transfer.payloadHeader,
                  let payloadID = header.id,
                  let payloadType = header.type,
                  let chunk = transfer.payloadChunk else {
                throw QuickShareError.requiredFieldMissing("payloadTransfer fields")
            }
            if payloadType == OfflinePayloadHeader.typeBytes {
                let totalSize = header.totalSize ?? 0
                if totalSize > Int64(Self.maxFrameLength) {
                    bytesBuffers.removeValue(forKey: payloadID)
                    throw QuickShareError.protocolError("Bytes payload exceeds limit (\(totalSize))")
                }
                var buffer = bytesBuffers[payloadID] ?? Data()
                let offset = chunk.offset ?? 0
                guard offset == Int64(buffer.count) else {
                    bytesBuffers.removeValue(forKey: payloadID)
                    throw QuickShareError.protocolError("Unexpected chunk offset \(offset), expected \(buffer.count)")
                }
                if let body = chunk.body, !body.isEmpty {
                    buffer.append(body)
                }
                let isLast = ((chunk.flags ?? 0) & 1) == 1
                if isLast {
                    bytesBuffers.removeValue(forKey: payloadID)
                    if !(try processBytesPayload(buffer, id: payloadID)) {
                        let sharing = try SharingFrame.decode(from: buffer)
                        try processSharingFrame(sharing)
                    }
                } else {
                    bytesBuffers[payloadID] = buffer
                }
            } else if payloadType == OfflinePayloadHeader.typeFile {
                try processFileChunk(transfer)
            }
        case OfflineFrameType.keepAlive.rawValue:
            sendKeepAlive(ack: true)
        case OfflineFrameType.disconnection.rawValue:
            closeInternal()
        default:
            break
        }
    }

    private func receiveNextFrameLength() {
        guard !connectionClosed else { return }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] content, _, isComplete, error in
            guard let self, !self.connectionClosed else { return }
            if let error {
                self.lastError = error
                self.closeInternal()
                return
            }
            guard let content, content.count == 4 else {
                self.closeInternal()
                return
            }
            let b = [UInt8](content)
            let length = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
            guard length > 0, length <= Self.maxFrameLength else {
                self.lastError = QuickShareError.protocolError("Invalid frame length \(length)")
                self.closeInternal()
                return
            }
            if isComplete && length > 0 {
                // Continue reading the frame body before finishing.
            }
            self.receiveFrameBody(length: Int(length))
        }
    }

    private func receiveFrameBody(length: Int) {
        guard !connectionClosed else { return }
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] content, _, _, error in
            guard let self, !self.connectionClosed else { return }
            if let error {
                self.lastError = error
                self.closeInternal()
                return
            }
            guard let content, content.count == length else {
                self.closeInternal()
                return
            }
            self.processReceivedFrame(content)
            if !self.connectionClosed {
                self.receiveNextFrameLength()
            }
        }
    }
}
