import CryptoKit
import Foundation
import Network

protocol InboundQuickShareDelegate: AnyObject {
    func inboundDidIdentifyPeer(name: String, ip: String?)
    func inboundDidRequestConsent(_ request: QuickShareIncomingRequest, connection: InboundQuickShareConnection)
    func inboundDidEmitEvent(_ event: QuickShareTransferEvent)
    func inboundDidClose(id: String)
}

private struct IncomingFileState {
    let meta: QuickShareFileMeta
    let payloadID: Int64
    let partURL: URL
    let finalURL: URL
    var bytesReceived: Int64 = 0
    var fileHandle: FileHandle?
    var created = false
    var completed = false
}

final class InboundQuickShareConnection: QuickShareConnection, @unchecked Sendable {
    private enum State {
        case initial
        case receivedConnectionRequest
        case sentUkeyServerInit
        case receivedUkeyClientFinish
        case sentConnectionResponse
        case sentPairedKeyResult
        case receivedPairedKeyResult
        case waitingForUserConsent
        case receivingFiles
        case finished
    }

    private var state: State = .initial
    private var cipherCommitment: Data?
    private var filesByPayloadID: [Int64: IncomingFileState] = [:]
    private var completedURLs: [URL] = []
    private var totalExpectedBytes: UInt64 = 0
    private var totalReceivedBytes: UInt64 = 0
    private var lastProgressEmit: CFAbsoluteTime = 0
    private var textPayloadID: Int64 = 0
    private var textIsURL = false
    private var transferLabel = "Quick Share"
    private var userAccepted = false
    private var didFinishCleanly = false

    private let saveDirectoryProvider: @Sendable () -> URL
    weak var delegate: InboundQuickShareDelegate?

    override var isServer: Bool { true }

    init(
        connection: NWConnection,
        id: String,
        queue: DispatchQueue,
        saveDirectoryProvider: @escaping @Sendable () -> URL
    ) {
        self.saveDirectoryProvider = saveDirectoryProvider
        super.init(connection: connection, id: id, queue: queue)
    }

    func submitConsent(accepted: Bool) {
        queue.async { [weak self] in
            guard let self, !self.connectionClosed, self.state == .waitingForUserConsent else { return }
            if accepted {
                self.acceptTransfer()
            } else {
                self.rejectTransfer(status: .reject)
            }
        }
    }

    func cancelTransfer() {
        queue.async { [weak self] in
            guard let self, !self.connectionClosed else { return }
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

    override func processReceivedFrame(_ frameData: Data) {
        do {
            switch state {
            case .initial:
                let frame = try OfflineFrame.decode(from: frameData)
                try handleConnectionRequest(frame)
            case .receivedConnectionRequest:
                ukeyClientInitRaw = frameData
                let msg = try Ukey2Message.decode(from: frameData)
                try handleUkey2ClientInit(msg)
            case .sentUkeyServerInit:
                let msg = try Ukey2Message.decode(from: frameData)
                try handleUkey2ClientFinish(msg, rawData: frameData)
            case .receivedUkeyClientFinish:
                let frame = try OfflineFrame.decode(from: frameData)
                try handleClientConnectionResponse(frame)
            default:
                try decryptAndProcessSecureMessage(frameData)
            }
        } catch {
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
        case .sentConnectionResponse:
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
            state = .receivedPairedKeyResult
        case .receivedPairedKeyResult:
            guard let intro = v1.introduction else {
                throw QuickShareError.requiredFieldMissing("sharing.introduction")
            }
            try handleIntroduction(intro)
        default:
            break
        }
    }

    override func processFileChunk(_ transfer: OfflinePayloadTransfer) throws {
        guard let header = transfer.payloadHeader,
              let payloadID = header.id,
              let chunk = transfer.payloadChunk else {
            throw QuickShareError.requiredFieldMissing("fileChunk")
        }
        guard var fileState = filesByPayloadID[payloadID] else {
            throw QuickShareError.protocolError("Unknown incoming file payload \(payloadID)")
        }
        let offset = chunk.offset ?? 0
        guard offset == fileState.bytesReceived else {
            throw QuickShareError.protocolError("Unexpected offset \(offset), expected \(fileState.bytesReceived)")
        }

        if let body = chunk.body, !body.isEmpty {
            guard fileState.bytesReceived + Int64(body.count) <= fileState.meta.size else {
                throw QuickShareError.protocolError("Incoming file exceeded announced size")
            }
            try fileState.fileHandle?.write(contentsOf: body)
            fileState.bytesReceived += Int64(body.count)
            totalReceivedBytes += UInt64(body.count)
            filesByPayloadID[payloadID] = fileState
            emitProgressIfNeeded(force: false)
        }

        let isLast = ((chunk.flags ?? 0) & 1) == 1
        if isLast {
            try finalizeIncomingFile(&fileState)
            filesByPayloadID[payloadID] = fileState
            if filesByPayloadID.values.allSatisfy(\.completed) {
                finishTransfer(openedURL: nil)
            }
        }
    }

    override func processBytesPayload(_ data: Data, id payloadID: Int64) throws -> Bool {
        if textPayloadID != 0 && payloadID == textPayloadID {
            let text = String(data: data, encoding: .utf8) ?? ""
            if textIsURL, let url = URL(string: text) {
                finishTransfer(openedURL: url)
            } else {
                let saveDir = resolveSaveDirectory()
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
                let dest = QuickSharePathUtils.uniqueDestinationURL(
                    in: saveDir,
                    filename: "QuickShare \(formatter.string(from: Date())).txt"
                )
                try data.write(to: dest, options: .atomic)
                completedURLs.append(dest)
                finishTransfer(openedURL: nil)
            }
            return true
        }

        if var fileState = filesByPayloadID[payloadID] {
            if !data.isEmpty {
                try fileState.fileHandle?.write(contentsOf: data)
                fileState.bytesReceived += Int64(data.count)
                totalReceivedBytes += UInt64(data.count)
            }
            try finalizeIncomingFile(&fileState)
            filesByPayloadID[payloadID] = fileState
            if filesByPayloadID.values.allSatisfy(\.completed) {
                finishTransfer(openedURL: nil)
            }
            return true
        }
        return false
    }

    override func handleClosed() {
        cleanupPartialFiles()
        if userAccepted && !didFinishCleanly {
            if let qsErr = lastError as? QuickShareError, qsErr == .cancelled {
                delegate?.inboundDidEmitEvent(.cancelled(id: id))
            } else {
                let message = lastError?.localizedDescription ?? "Connection closed before transfer completed."
                delegate?.inboundDidEmitEvent(.failed(id: id, message: message))
            }
        }
        delegate?.inboundDidClose(id: id)
    }

    private func handleConnectionRequest(_ frame: OfflineFrame) throws {
        guard let req = frame.v1?.connectionRequest,
              frame.v1?.type == OfflineFrameType.connectionRequest.rawValue,
              let endpointData = req.endpointInfo,
              let info = QuickShareEndpointInfo(data: endpointData) else {
            throw QuickShareError.requiredFieldMissing("connectionRequest.endpointInfo")
        }
        remoteDeviceName = info.name ?? req.endpointName ?? "Android Phone"
        remoteDeviceType = info.deviceType
        var senderIP: String?
        if case let .hostPort(host: host, port: _) = connection.currentPath?.remoteEndpoint {
            senderIP = QuickShareNetworkUtils.normalizeIP("\(host)")
        }
        delegate?.inboundDidIdentifyPeer(name: remoteDeviceName, ip: senderIP)
        state = .receivedConnectionRequest
    }

    private func handleUkey2ClientInit(_ msg: Ukey2Message) throws {
        guard msg.messageType == Ukey2MsgType.clientInit.rawValue, let payload = msg.messageData else {
            sendUkey2Alert(.badMessageType)
            throw QuickShareError.ukey2Failed("Expected CLIENT_INIT")
        }
        let clientInit = try Ukey2ClientInit.decode(from: payload)
        guard clientInit.version == 1 else {
            sendUkey2Alert(.badVersion)
            throw QuickShareError.ukey2Failed("Unsupported UKEY2 version \(clientInit.version)")
        }
        guard clientInit.random.count == 32 else {
            sendUkey2Alert(.badRandom)
            throw QuickShareError.ukey2Failed("Invalid random length")
        }
        guard let commitment = clientInit.cipherCommitments.first(where: { $0.handshakeCipher == Ukey2Cipher.p256Sha512.rawValue }) else {
            sendUkey2Alert(.badHandshakeCipher)
            throw QuickShareError.ukey2Failed("Missing P256_SHA512 commitment")
        }
        guard clientInit.nextProtocol == "AES_256_CBC-HMAC_SHA256" else {
            sendUkey2Alert(.badNextProtocol)
            throw QuickShareError.ukey2Failed("Unsupported next protocol \(clientInit.nextProtocol)")
        }
        cipherCommitment = commitment.commitment

        let priv = P256.KeyAgreement.PrivateKey()
        privateKey = priv
        let genericPub = QuickShareCrypto.encodeGenericPublicKey(priv.publicKey).encode()
        let serverInit = Ukey2ServerInit(
            version: 1,
            random: QuickShareCrypto.randomBytes(count: 32),
            handshakeCipher: Ukey2Cipher.p256Sha512.rawValue,
            publicKey: genericPub
        ).encode()
        let serverInitMsg = Ukey2Message(
            messageType: Ukey2MsgType.serverInit.rawValue,
            messageData: serverInit
        ).encode()
        ukeyServerInitRaw = serverInitMsg
        sendRawFrame(serverInitMsg)
        state = .sentUkeyServerInit
    }

    private func handleUkey2ClientFinish(_ msg: Ukey2Message, rawData: Data) throws {
        guard msg.messageType == Ukey2MsgType.clientFinish.rawValue, let payload = msg.messageData else {
            throw QuickShareError.ukey2Failed("Expected CLIENT_FINISH")
        }
        let digest = Data(SHA512.hash(data: rawData))
        guard digest == cipherCommitment else {
            throw QuickShareError.ukey2Failed("UKEY2 commitment mismatch")
        }
        let finish = try Ukey2ClientFinished.decode(from: payload)
        guard let pubBytes = finish.publicKey,
              let priv = privateKey,
              let clientInitRaw = ukeyClientInitRaw,
              let serverInitRaw = ukeyServerInitRaw else {
            throw QuickShareError.requiredFieldMissing("ukey2.clientFinish.publicKey")
        }
        let peerGeneric = try SMGenericPublicKey.decode(from: pubBytes)
        sessionKeys = try QuickShareCrypto.deriveSessionKeys(
            privateKey: priv,
            peerPublicKey: peerGeneric,
            clientInitRaw: clientInitRaw,
            serverInitRaw: serverInitRaw,
            isServer: true
        )
        state = .receivedUkeyClientFinish
    }

    private func handleClientConnectionResponse(_ frame: OfflineFrame) throws {
        guard frame.v1?.type == OfflineFrameType.connectionResponse.rawValue else {
            throw QuickShareError.protocolError("Expected ConnectionResponseFrame")
        }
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
        state = .sentConnectionResponse
    }

    private func handleIntroduction(_ intro: SharingIntroductionFrame) throws {
        guard let keys = sessionKeys else {
            throw QuickShareError.cryptoError("Session keys missing")
        }
        state = .waitingForUserConsent

        if !intro.fileMetadata.isEmpty && intro.textMetadata.isEmpty {
            let saveDir = resolveSaveDirectory()
            var metas: [QuickShareFileMeta] = []
            for file in intro.fileMetadata {
                let meta = QuickShareFileMeta(
                    name: QuickSharePathUtils.sanitizeFilename(file.name),
                    size: max(0, file.size),
                    mimeType: file.mimeType
                )
                let finalURL = QuickSharePathUtils.uniqueDestinationURL(in: saveDir, filename: meta.name)
                let partURL = saveDir.appendingPathComponent(".greencord-qs-\(UUID().uuidString).part")
                filesByPayloadID[file.payloadID] = IncomingFileState(
                    meta: meta,
                    payloadID: file.payloadID,
                    partURL: partURL,
                    finalURL: finalURL
                )
                metas.append(meta)
                totalExpectedBytes += UInt64(max(0, file.size))
            }
            transferLabel = metas.count == 1 ? metas[0].name : "\(metas.count) files"
            let req = QuickShareIncomingRequest(
                id: id,
                senderName: remoteDeviceName,
                senderType: remoteDeviceType,
                pinCode: keys.pinCode,
                kind: .files(metas)
            )
            delegate?.inboundDidRequestConsent(req, connection: self)
        } else if intro.textMetadata.count == 1 {
            let meta = intro.textMetadata[0]
            textPayloadID = meta.payloadID
            if meta.type == SharingTextType.url.rawValue {
                textIsURL = true
                transferLabel = meta.textTitle.isEmpty ? "Link" : meta.textTitle
                let req = QuickShareIncomingRequest(
                    id: id,
                    senderName: remoteDeviceName,
                    senderType: remoteDeviceType,
                    pinCode: keys.pinCode,
                    kind: .url(title: transferLabel)
                )
                delegate?.inboundDidRequestConsent(req, connection: self)
            } else if meta.type == SharingTextType.text.rawValue {
                textIsURL = false
                totalExpectedBytes = UInt64(max(0, meta.size))
                transferLabel = meta.textTitle.isEmpty ? "Text snippet" : meta.textTitle
                let req = QuickShareIncomingRequest(
                    id: id,
                    senderName: remoteDeviceName,
                    senderType: remoteDeviceType,
                    pinCode: keys.pinCode,
                    kind: .text(previewName: transferLabel, size: max(0, meta.size))
                )
                delegate?.inboundDidRequestConsent(req, connection: self)
            } else {
                rejectTransfer(status: .unsupportedAttachmentType)
            }
        } else {
            rejectTransfer(status: .unsupportedAttachmentType)
        }
    }

    private func resolveSaveDirectory() -> URL {
        let preferred = saveDirectoryProvider()
        do {
            try FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)
            return preferred.resolvingSymlinksInPath()
        } catch {
            let fallback = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            return fallback.resolvingSymlinksInPath()
        }
    }

    private func acceptTransfer() {
        do {
            let saveDir = resolveSaveDirectory()
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            for (payloadID, var fileState) in filesByPayloadID {
                FileManager.default.createFile(atPath: fileState.partURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: fileState.partURL)
                fileState.fileHandle = handle
                fileState.created = true
                filesByPayloadID[payloadID] = fileState
            }
            userAccepted = true
            state = .receivingFiles
            delegate?.inboundDidEmitEvent(.started(
                id: id,
                direction: .receive,
                label: transferLabel,
                peerName: remoteDeviceName,
                totalBytes: totalExpectedBytes
            ))

            let response = SharingFrame(
                version: 1,
                v1: SharingV1Frame(
                    type: SharingFrameType.response.rawValue,
                    connectionResponse: SharingConnectionResponseFrame(status: SharingResponseStatus.accept.rawValue)
                )
            )
            try sendSharingFrame(response)
        } catch {
            fail(with: QuickShareError.ioError(error.localizedDescription))
        }
    }

    private func rejectTransfer(status: SharingResponseStatus) {
        let response = SharingFrame(
            version: 1,
            v1: SharingV1Frame(
                type: SharingFrameType.response.rawValue,
                connectionResponse: SharingConnectionResponseFrame(status: status.rawValue)
            )
        )
        try? sendSharingFrame(response)
        sendDisconnectionAndClose()
    }

    private func finalizeIncomingFile(_ fileState: inout IncomingFileState) throws {
        try fileState.fileHandle?.close()
        fileState.fileHandle = nil
        let fm = FileManager.default
        let dest = QuickSharePathUtils.uniqueDestinationURL(
            in: fileState.finalURL.deletingLastPathComponent(),
            filename: fileState.finalURL.lastPathComponent
        )
        try fm.moveItem(at: fileState.partURL, to: dest)
        fileState.created = false
        fileState.completed = true
        completedURLs.append(dest)
    }

    private func finishTransfer(openedURL: URL?) {
        guard !didFinishCleanly else { return }
        didFinishCleanly = true
        state = .finished
        emitProgressIfNeeded(force: true)
        delegate?.inboundDidEmitEvent(.finished(id: id, savedURLs: completedURLs, openedURL: openedURL))
        sendDisconnectionAndClose()
    }

    private func emitProgressIfNeeded(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && now - lastProgressEmit < 0.08 {
            return
        }
        lastProgressEmit = now
        delegate?.inboundDidEmitEvent(.progress(
            id: id,
            bytesDone: totalReceivedBytes,
            totalBytes: totalExpectedBytes
        ))
    }

    private func cleanupPartialFiles() {
        for (_, var fileState) in filesByPayloadID {
            try? fileState.fileHandle?.close()
            fileState.fileHandle = nil
            if fileState.created {
                try? FileManager.default.removeItem(at: fileState.partURL)
            }
        }
    }
}
