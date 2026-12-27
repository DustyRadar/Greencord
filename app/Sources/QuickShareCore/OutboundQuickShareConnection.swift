import CryptoKit
import Foundation
import Network
import UniformTypeIdentifiers

protocol OutboundQuickShareDelegate: AnyObject {
    func outboundDidEmitEvent(_ event: QuickShareTransferEvent)
    func outboundDidClose(id: String)
}

private struct OutgoingFileState {
    let url: URL
    let payloadID: Int64
    var handle: FileHandle?
    let totalBytes: Int64
    var currentOffset: Int64 = 0
}

final class OutboundQuickShareConnection: QuickShareConnection, @unchecked Sendable {
    private enum State {
        case initial
        case sentUkeyClientInit
        case sentUkeyClientFinish
        case sentPairedKeyEncryption
        case sentPairedKeyResult
        case sentIntroduction
        case sendingFiles
        case finished
    }

    private static let chunkSize = 512 * 1024

    private let localEndpointID: String
    private let localDeviceName: String
    private let peerName: String
    private let urlsToSend: [URL]
    private var state: State = .initial
    private var ukeyClientFinishRaw: Data?
    private var fileQueue: [OutgoingFileState] = []
    private var currentFile: OutgoingFileState?
    private var totalBytesToSend: UInt64 = 0
    private var totalBytesSent: UInt64 = 0
    private var lastProgressEmit: CFAbsoluteTime = 0
    private var transferLabel: String
    private var cancelled = false
    private var didFinishCleanly = false
    private var handshakeTimeoutWork: DispatchWorkItem?
    private let probeOnly: Bool
    private var onProbeResult: (@Sendable (Bool) -> Void)?
    private var probeReported = false

    weak var delegate: OutboundQuickShareDelegate?

    override var isServer: Bool { false }

    init(
        connection: NWConnection,
        id: String,
        queue: DispatchQueue,
        localEndpointID: String,
        localDeviceName: String,
        peerName: String,
        urlsToSend: [URL],
        probeOnly: Bool = false,
        onProbeResult: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.localEndpointID = localEndpointID
        self.localDeviceName = localDeviceName
        self.peerName = peerName
        self.urlsToSend = urlsToSend
        self.probeOnly = probeOnly
        self.onProbeResult = onProbeResult
        self.transferLabel = urlsToSend.count == 1
            ? urlsToSend[0].lastPathComponent
            : "\(urlsToSend.count) files"
        super.init(connection: connection, id: id, queue: queue)
    }

    func cancelTransfer() {
        queue.async { [weak self] in
            guard let self, !self.connectionClosed else { return }
            self.cancelled = true
            if self.encryptionDone {
                let frame = SharingFrame(
                    version: 1,
                    v1: SharingV1Frame(type: SharingFrameType.cancel.rawValue)
                )
                try? self.sendSharingFrame(frame)
            }
            self.lastError = QuickShareError.cancelled
            self.sendDisconnectionAndClose()
        }
    }

    override func start() {
        scheduleHandshakeTimeout()
        super.start()
    }

    private func scheduleHandshakeTimeout() {
        handshakeTimeoutWork?.cancel()
        let timeout: TimeInterval = probeOnly ? 4.0 : 8.0
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.connectionClosed else { return }
            if self.state != .sentIntroduction && self.state != .sendingFiles && self.state != .finished {
                self.fail(with: QuickShareError.unavailable)
            }
        }
        handshakeTimeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeoutWork?.cancel()
        handshakeTimeoutWork = nil
    }

    override func connectionReady() {
        do {
            try sendConnectionRequest()
            try sendUkey2ClientInit()
        } catch {
            fail(with: error)
        }
    }

    override func processReceivedFrame(_ frameData: Data) {
        do {
            switch state {
            case .initial:
                throw QuickShareError.protocolError("Unexpected frame in initial state")
            case .sentUkeyClientInit:
                let msg = try Ukey2Message.decode(from: frameData)
                try handleUkey2ServerInit(msg, rawData: frameData)
            case .sentUkeyClientFinish:
                let frame = try OfflineFrame.decode(from: frameData)
                try handleServerConnectionResponse(frame)
            default:
                try decryptAndProcessSecureMessage(frameData)
            }
        } catch {
            if state == .sentUkeyClientInit {
                sendUkey2Alert(.badMessage)
            }
            fail(with: error)
        }
    }

    override func processSharingFrame(_ frame: SharingFrame) throws {
        guard let v1 = frame.v1, let type = v1.type else { return }
        if type == SharingFrameType.cancel.rawValue {
            lastError = QuickShareError.cancelled
            sendDisconnectionAndClose()
            return
        }
        switch state {
        case .sentPairedKeyEncryption:
            guard type == SharingFrameType.pairedKeyEncryption.rawValue else { return }
            let result = SharingFrame(
                version: 1,
                v1: SharingV1Frame(
                    type: SharingFrameType.pairedKeyResult.rawValue,
                    pairedKeyResult: SharingPairedKeyResultFrame(status: SharingPairedKeyStatus.unable.rawValue)
                )
            )
            try sendSharingFrame(result)
            state = .sentPairedKeyResult
        case .sentPairedKeyResult:
            guard type == SharingFrameType.pairedKeyResult.rawValue else { return }
            if probeOnly {
                // Wait briefly without sending IntroductionFrame so Contacts Only peers finish tearing down.
                cancelHandshakeTimeout()
                queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, !self.connectionClosed else { return }
                    self.reportProbe(true)
                    self.didFinishCleanly = true
                    self.sendDisconnectionAndClose()
                }
                return
            }
            try sendIntroduction()
        case .sentIntroduction:
            guard type == SharingFrameType.response.rawValue,
                  let status = v1.connectionResponse?.status else {
                throw QuickShareError.requiredFieldMissing("connectionResponse.status")
            }
            try handleConsentResponse(status)
        default:
            break
        }
    }

    private func reportProbe(_ accepted: Bool) {
        guard probeOnly, !probeReported else { return }
        probeReported = true
        onProbeResult?(accepted)
        onProbeResult = nil
    }

    override func handleClosed() {
        cancelHandshakeTimeout()
        try? currentFile?.handle?.close()
        currentFile?.handle = nil
        for i in fileQueue.indices {
            try? fileQueue[i].handle?.close()
            fileQueue[i].handle = nil
        }
        fileQueue.removeAll()

        if probeOnly {
            reportProbe(false)
            delegate?.outboundDidClose(id: id)
            return
        }

        if !didFinishCleanly {
            if cancelled || (lastError as? QuickShareError) == .cancelled {
                delegate?.outboundDidEmitEvent(.cancelled(id: id))
            } else if state != .sentIntroduction && state != .sendingFiles {
                let msg = (lastError as? QuickShareError)?.localizedDescription
                    ?? QuickShareError.unavailable.localizedDescription
                delegate?.outboundDidEmitEvent(.failed(id: id, message: msg))
            } else {
                let message = lastError?.localizedDescription ?? "Connection closed before transfer completed."
                delegate?.outboundDidEmitEvent(.failed(id: id, message: message))
            }
        }
        delegate?.outboundDidClose(id: id)
    }

    private func sendConnectionRequest() throws {
        let info = QuickShareEndpointInfo(name: localDeviceName, deviceType: .computer)
        let req = OfflineConnectionRequest(
            endpointID: localEndpointID,
            endpointName: localDeviceName,
            mediums: [OfflineMedium.wifiLan.rawValue],
            endpointInfo: info.serialize()
        )
        let frame = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(type: OfflineFrameType.connectionRequest.rawValue, connectionRequest: req)
        ).encode()
        sendRawFrame(frame)
    }

    private func sendUkey2ClientInit() throws {
        let priv = P256.KeyAgreement.PrivateKey()
        privateKey = priv
        let genericPub = QuickShareCrypto.encodeGenericPublicKey(priv.publicKey).encode()
        let finishBody = Ukey2ClientFinished(publicKey: genericPub).encode()
        let finishMsg = Ukey2Message(
            messageType: Ukey2MsgType.clientFinish.rawValue,
            messageData: finishBody
        ).encode()
        ukeyClientFinishRaw = finishMsg

        let commitment = Data(SHA512.hash(data: finishMsg))
        let clientInitBody = Ukey2ClientInit(
            version: 1,
            random: QuickShareCrypto.randomBytes(count: 32),
            cipherCommitments: [
                Ukey2CipherCommitment(
                    handshakeCipher: Ukey2Cipher.p256Sha512.rawValue,
                    commitment: commitment
                ),
            ],
            nextProtocol: "AES_256_CBC-HMAC_SHA256"
        ).encode()
        let clientInitMsg = Ukey2Message(
            messageType: Ukey2MsgType.clientInit.rawValue,
            messageData: clientInitBody
        ).encode()
        ukeyClientInitRaw = clientInitMsg
        sendRawFrame(clientInitMsg)
        state = .sentUkeyClientInit
    }

    private func handleUkey2ServerInit(_ msg: Ukey2Message, rawData: Data) throws {
        ukeyServerInitRaw = rawData
        guard msg.messageType == Ukey2MsgType.serverInit.rawValue, let payload = msg.messageData else {
            sendUkey2Alert(.badMessageType)
            throw QuickShareError.ukey2Failed("Expected SERVER_INIT")
        }
        let serverInit = try Ukey2ServerInit.decode(from: payload)
        guard serverInit.version == 1 else {
            sendUkey2Alert(.badVersion)
            throw QuickShareError.ukey2Failed("Unsupported UKEY2 version")
        }
        guard serverInit.random.count == 32 else {
            sendUkey2Alert(.badRandom)
            throw QuickShareError.ukey2Failed("Invalid random length")
        }
        guard serverInit.handshakeCipher == Ukey2Cipher.p256Sha512.rawValue else {
            sendUkey2Alert(.badHandshakeCipher)
            throw QuickShareError.ukey2Failed("Unexpected cipher")
        }
        guard let priv = privateKey,
              let clientInitRaw = ukeyClientInitRaw,
              let finishRaw = ukeyClientFinishRaw else {
            throw QuickShareError.ukey2Failed("Missing handshake state")
        }
        let serverPub = try SMGenericPublicKey.decode(from: serverInit.publicKey)
        let keys = try QuickShareCrypto.deriveSessionKeys(
            privateKey: priv,
            peerPublicKey: serverPub,
            clientInitRaw: clientInitRaw,
            serverInitRaw: rawData,
            isServer: false
        )
        sessionKeys = keys

        sendRawFrame(finishRaw)
        state = .sentUkeyClientFinish

        let resp = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(
                type: OfflineFrameType.connectionResponse.rawValue,
                connectionResponse: OfflineConnectionResponse(
                    status: 0,
                    response: OfflineConnectionResponse.responseAccept,
                    osInfo: OfflineOsInfo(type: OfflineOsType.apple.rawValue)
                )
            )
        ).encode()
        sendRawFrame(resp)
        encryptionDone = true

        if !probeOnly {
            delegate?.outboundDidEmitEvent(.awaitingConsent(
                id: id,
                peerName: peerName,
                pinCode: keys.pinCode
            ))
        }
    }

    private func handleServerConnectionResponse(_ frame: OfflineFrame) throws {
        guard frame.v1?.type == OfflineFrameType.connectionResponse.rawValue,
              frame.v1?.connectionResponse?.response == OfflineConnectionResponse.responseAccept else {
            throw QuickShareError.rejected
        }
        let paired = SharingFrame(
            version: 1,
            v1: SharingV1Frame(
                type: SharingFrameType.pairedKeyEncryption.rawValue,
                pairedKeyEncryption: SharingPairedKeyEncryptionFrame(
                    signedData: QuickShareCrypto.randomBytes(count: 72),
                    secretIDHash: QuickShareCrypto.randomBytes(count: 6)
                )
            )
        )
        try sendSharingFrame(paired)
        state = .sentPairedKeyEncryption
    }

    private func sendIntroduction() throws {
        var metas: [SharingFileMetadata] = []
        totalBytesToSend = 0
        for url in urlsToSend where url.isFileURL {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let ext = url.pathExtension
            let utType = UTType(filenameExtension: ext)
            let mime = utType?.preferredMIMEType ?? "application/octet-stream"
            let fileType: Int32
            if mime.hasPrefix("image/") {
                fileType = SharingFileType.image.rawValue
            } else if mime.hasPrefix("video/") {
                fileType = SharingFileType.video.rawValue
            } else if mime.hasPrefix("audio/") {
                fileType = SharingFileType.audio.rawValue
            } else if ext.lowercased() == "apk" {
                fileType = SharingFileType.androidApp.rawValue
            } else {
                fileType = SharingFileType.unknown.rawValue
            }

            let payloadID = Int64.random(in: 1...Int64.max)
            let handle = try FileHandle(forReadingFrom: url)
            fileQueue.append(OutgoingFileState(url: url, payloadID: payloadID, handle: handle, totalBytes: size))
            metas.append(SharingFileMetadata(
                name: QuickSharePathUtils.sanitizeFilename(url.lastPathComponent),
                type: fileType,
                payloadID: payloadID,
                size: size,
                mimeType: mime
            ))
            totalBytesToSend += UInt64(max(0, size))
        }

        guard !metas.isEmpty else {
            throw QuickShareError.ioError("No readable files selected.")
        }
        transferLabel = metas.count == 1 ? metas[0].name : "\(metas.count) files"
        let intro = SharingFrame(
            version: 1,
            v1: SharingV1Frame(
                type: SharingFrameType.introduction.rawValue,
                introduction: SharingIntroductionFrame(fileMetadata: metas)
            )
        )
        try sendSharingFrame(intro)
        cancelHandshakeTimeout()
        state = .sentIntroduction
    }

    private func handleConsentResponse(_ status: Int32) throws {
        switch status {
        case SharingResponseStatus.accept.rawValue:
            state = .sendingFiles
            delegate?.outboundDidEmitEvent(.accepted(id: id))
            delegate?.outboundDidEmitEvent(.started(
                id: id,
                direction: .send,
                label: transferLabel,
                peerName: peerName,
                totalBytes: totalBytesToSend
            ))
            try sendNextChunk()
        case SharingResponseStatus.notEnoughSpace.rawValue:
            lastError = QuickShareError.notEnoughSpace
            sendDisconnectionAndClose()
        case SharingResponseStatus.timedOut.rawValue:
            lastError = QuickShareError.timedOut
            sendDisconnectionAndClose()
        case SharingResponseStatus.unsupportedAttachmentType.rawValue:
            lastError = QuickShareError.unsupportedType
            sendDisconnectionAndClose()
        default:
            lastError = QuickShareError.rejected
            sendDisconnectionAndClose()
        }
    }

    private func sendNextChunk() throws {
        guard !cancelled, !connectionClosed else { return }

        if currentFile == nil || currentFile!.currentOffset >= currentFile!.totalBytes {
            if let done = currentFile {
                try? done.handle?.close()
                currentFile = nil
            }
            guard !fileQueue.isEmpty else {
                didFinishCleanly = true
                state = .finished
                emitProgressIfNeeded(force: true)
                delegate?.outboundDidEmitEvent(.finished(id: id, savedURLs: [], openedURL: nil))
                sendDisconnectionAndClose()
                return
            }
            currentFile = fileQueue.removeFirst()
        }

        guard var active = currentFile, let handle = active.handle else {
            throw QuickShareError.ioError("Missing file handle during Quick Share upload.")
        }

        if active.totalBytes == 0 {
            try sendEOF(for: active) { [weak self] in
                do {
                    try self?.sendNextChunk()
                } catch {
                    self?.fail(with: error)
                }
            }
            return
        }

        let chunkData = try handle.read(upToCount: Self.chunkSize) ?? Data()
        if chunkData.isEmpty {
            active.currentOffset = active.totalBytes
            currentFile = active
            try sendEOF(for: active) { [weak self] in
                do {
                    try self?.sendNextChunk()
                } catch {
                    self?.fail(with: error)
                }
            }
            return
        }

        let header = OfflinePayloadHeader(
            id: active.payloadID,
            type: OfflinePayloadHeader.typeFile,
            totalSize: active.totalBytes,
            isSensitive: false
        )
        let isEOF = (active.currentOffset + Int64(chunkData.count)) >= active.totalBytes
        let payloadTransfer = OfflinePayloadTransfer(
            packetType: OfflinePayloadTransfer.packetTypeData,
            payloadHeader: header,
            payloadChunk: OfflinePayloadChunk(flags: 0, offset: active.currentOffset, body: chunkData)
        )
        let frame = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(type: OfflineFrameType.payloadTransfer.rawValue, payloadTransfer: payloadTransfer)
        ).encode()

        active.currentOffset += Int64(chunkData.count)
        totalBytesSent += UInt64(chunkData.count)
        currentFile = active
        emitProgressIfNeeded(force: false)

        if isEOF {
            try encryptAndSendOfflineFrame(frame)
            try sendEOF(for: active) { [weak self] in
                do {
                    try self?.sendNextChunk()
                } catch {
                    self?.fail(with: error)
                }
            }
        } else {
            try encryptAndSendOfflineFrame(frame) { [weak self] in
                do {
                    try self?.sendNextChunk()
                } catch {
                    self?.fail(with: error)
                }
            }
        }
    }

    private func sendEOF(for file: OutgoingFileState, completion: @escaping @Sendable () -> Void) throws {
        let header = OfflinePayloadHeader(
            id: file.payloadID,
            type: OfflinePayloadHeader.typeFile,
            totalSize: file.totalBytes,
            isSensitive: false
        )
        let eofTransfer = OfflinePayloadTransfer(
            packetType: OfflinePayloadTransfer.packetTypeData,
            payloadHeader: header,
            payloadChunk: OfflinePayloadChunk(flags: 1, offset: file.totalBytes, body: nil)
        )
        let eofFrame = OfflineFrame(
            version: 1,
            v1: OfflineV1Frame(type: OfflineFrameType.payloadTransfer.rawValue, payloadTransfer: eofTransfer)
        ).encode()
        try encryptAndSendOfflineFrame(eofFrame, completion: completion)
    }

    private func emitProgressIfNeeded(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && now - lastProgressEmit < 0.08 {
            return
        }
        lastProgressEmit = now
        delegate?.outboundDidEmitEvent(.progress(
            id: id,
            bytesDone: totalBytesSent,
            totalBytes: totalBytesToSend
        ))
    }
}
