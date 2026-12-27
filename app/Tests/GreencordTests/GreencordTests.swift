import CryptoKit
import Foundation
import PreviewEngine
@testable import QuickShareCore
import Testing
import TransportCore

@Test func byteRangeParsingHandlesStandardAndSuffixRanges() {
    let total: UInt64 = 10_000
    let r1 = ByteRange.parse(header: "bytes=0-1023", totalSize: total)
    #expect(r1 == ByteRange(start: 0, end: 1023))
    #expect(r1?.length == 1024)

    let r2 = ByteRange.parse(header: "bytes=5000-", totalSize: total)
    #expect(r2 == ByteRange(start: 5000, end: 9999))

    let r3 = ByteRange.parse(header: "bytes=-512", totalSize: total)
    #expect(r3 == ByteRange(start: 9488, end: 9999))

    #expect(ByteRange.parse(header: "bytes=20000-20010", totalSize: total) == nil)
    #expect(ByteRange.parse(header: "items=0-5", totalSize: total) == nil)
}

@Test func previewCacheSanitizesAndEvictsLRU() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gc-cache-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let cache = PreviewCache(rootDirectory: tmp, maxBytes: 150)
    let a = RemoteItem(objectHandle: 1, storageId: 1, parentHandle: 0, name: "a:b/c.jpg", isDirectory: false, size: 100)
    let b = RemoteItem(objectHandle: 2, storageId: 1, parentHandle: 0, name: "second.jpg", isDirectory: false, size: 100)

    let urlA = await cache.localURL(for: a, deviceSerial: "PIXEL")
    #expect(urlA.lastPathComponent == "a_b_c.jpg")

    try FileManager.default.createDirectory(at: urlA.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: 100).write(to: urlA)
    await cache.registerCachedFile(at: urlA, for: a, deviceSerial: "PIXEL")

    let urlB = await cache.localURL(for: b, deviceSerial: "PIXEL")
    try FileManager.default.createDirectory(at: urlB.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 2, count: 100).write(to: urlB)
    await cache.registerCachedFile(at: urlB, for: b, deviceSerial: "PIXEL")

    // Exceeds 150-byte cap, so older item 'a' must have been evicted.
    #expect(await cache.existingCachedFile(for: a, deviceSerial: "PIXEL") == nil)
    #expect(await cache.existingCachedFile(for: b, deviceSerial: "PIXEL") != nil)
    #expect(await cache.totalSizeBytes() == 100)
}

@Test func adbParsersHandleAndroidOutputAndSpaces() {
    let devicesText = """
    List of devices attached
    * daemon started successfully
    2B011FDH3000AB         device usb:1-1 product:cheetah model:Pixel_7_Pro device:cheetah transport_id:1
    99999999               unauthorized usb:1-2
    """
    let devices = ADBLocator.parseDevicesOutput(devicesText)
    #expect(devices.count == 2)
    #expect(devices[0].model == "Pixel 7 Pro")
    #expect(devices[0].isAuthorized == true)
    #expect(devices[1].isAuthorized == false)

    let lsText = """
    total 128
    drwxrwx--- 2 root everybody 4096 2026-12-25 18:30 Camera
    -rw-rw---- 1 root everybody 5128340000 2026-12-24 21:15 Vacation Clip 4K.mp4
    """
    let items = ADBTransport.parseLsOutput(lsText, parentPath: "/sdcard/DCIM")
    #expect(items.count == 2)
    #expect(items[0].isDirectory == true)
    #expect(items[0].name == "Camera")
    #expect(items[1].size == 5_128_340_000)
    #expect(items[1].name == "Vacation Clip 4K.mp4")
}

@Test func mediaFormatSupportSeparatesNativeAndMKVContainers() {
    let mp4 = RemoteItem(objectHandle: 1, storageId: 1, parentHandle: 0, name: "clip.mp4", isDirectory: false, size: 1000, mimeType: "video/mp4")
    let mkv = RemoteItem(objectHandle: 2, storageId: 1, parentHandle: 0, name: "movie.mkv", isDirectory: false, size: 2_000_000_000, mimeType: "video/x-matroska")
    #expect(MediaFormatSupport.isNativelyPlayable(mp4) == true)
    #expect(MediaFormatSupport.requiresExternalPlayer(mp4) == false)
    #expect(MediaFormatSupport.requiresExternalPlayer(mkv) == true)
    #expect(MediaFormatSupport.isNativelyPlayable(mkv) == false)
}

@Test func quickShareBase64AndEndpointInfoRoundTrip() {
    let raw = Data([0x23, 0x61, 0x62, 0x63, 0x64, 0xFC, 0x9F, 0x5E, 0x00, 0x00, 0xFB, 0xFF])
    let encoded = QuickShareBase64.encodeURLSafe(raw)
    #expect(!encoded.contains("+"))
    #expect(!encoded.contains("/"))
    #expect(!encoded.contains("="))
    #expect(QuickShareBase64.decodeURLSafe(encoded) == raw)

    let info = QuickShareEndpointInfo(name: "Pixel 7 Pro", deviceType: .phone)
    let decoded = QuickShareEndpointInfo(data: info.serialize())
    #expect(decoded?.name == "Pixel 7 Pro")
    #expect(decoded?.deviceType == .phone)

    // Real 17-byte hidden-name TXT record advertised by modern Android Quick Share (0x32, no name field).
    let hiddenData = QuickShareBase64.decodeURLSafe("MpBh8RikB_2hi0UogDV_eDU")
    #expect(hiddenData?.count == 17)
    let decodedHidden = hiddenData.flatMap(QuickShareEndpointInfo.init(data:))
    #expect(decodedHidden?.name == nil)
    #expect(decodedHidden?.deviceType == .phone)

    #expect(QuickShareNetworkUtils.normalizeIP("::ffff:192.168.31.122%en0") == "192.168.31.122")
    #expect(QuickShareNetworkUtils.normalizeIP("192.168.31.122") == "192.168.31.122")
    #expect(QuickShareNetworkUtils.normalizeIP("   ") == nil)
}

@Test func quickShareFilenameSanitizationAndUniqueURL() throws {
    #expect(QuickSharePathUtils.sanitizeFilename("../../secret:file?.jpg") == "secret_file_.jpg")
    #expect(QuickSharePathUtils.sanitizeFilename("..") == "file")

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gc-qs-name-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let first = QuickSharePathUtils.uniqueDestinationURL(in: tmp, filename: "photo.jpg")
    #expect(first.lastPathComponent == "photo.jpg")
    try Data("1".utf8).write(to: first)

    let second = QuickSharePathUtils.uniqueDestinationURL(in: tmp, filename: "photo.jpg")
    #expect(second.lastPathComponent == "photo (1).jpg")
}

@Test func quickShareProtobufRoundTrips() throws {
    let req = OfflineFrame(
        version: 1,
        v1: OfflineV1Frame(
            type: OfflineFrameType.connectionRequest.rawValue,
            connectionRequest: OfflineConnectionRequest(
                endpointID: "Ab12",
                endpointName: "MacBook Air",
                mediums: [OfflineMedium.wifiLan.rawValue],
                endpointInfo: QuickShareEndpointInfo(name: "MacBook Air", deviceType: .computer).serialize()
            )
        )
    )
    let decodedReq = try OfflineFrame.decode(from: req.encode())
    #expect(decodedReq.v1?.type == OfflineFrameType.connectionRequest.rawValue)
    #expect(decodedReq.v1?.connectionRequest?.endpointID == "Ab12")
    #expect(decodedReq.v1?.connectionRequest?.mediums == [OfflineMedium.wifiLan.rawValue])

    let intro = SharingFrame(
        version: 1,
        v1: SharingV1Frame(
            type: SharingFrameType.introduction.rawValue,
            introduction: SharingIntroductionFrame(
                fileMetadata: [
                    SharingFileMetadata(name: "clip.mp4", type: SharingFileType.video.rawValue, payloadID: 42, size: 99_999, mimeType: "video/mp4")
                ]
            )
        )
    )
    let decodedIntro = try SharingFrame.decode(from: intro.encode())
    #expect(decodedIntro.v1?.introduction?.fileMetadata.count == 1)
    #expect(decodedIntro.v1?.introduction?.fileMetadata[0].name == "clip.mp4")
    #expect(decodedIntro.v1?.introduction?.fileMetadata[0].payloadID == 42)
    #expect(decodedIntro.v1?.introduction?.fileMetadata[0].size == 99_999)
}

@Test func quickShareUkey2AndSecureMessageRoundTrip() throws {
    let clientPriv = P256.KeyAgreement.PrivateKey()
    let serverPriv = P256.KeyAgreement.PrivateKey()

    let clientPubProto = QuickShareCrypto.encodeGenericPublicKey(clientPriv.publicKey)
    let serverPubProto = QuickShareCrypto.encodeGenericPublicKey(serverPriv.publicKey)

    let clientFinish = Ukey2Message(
        messageType: Ukey2MsgType.clientFinish.rawValue,
        messageData: Ukey2ClientFinished(publicKey: clientPubProto.encode()).encode()
    ).encode()
    let commitment = Data(SHA512.hash(data: clientFinish))

    let clientInitRaw = Ukey2Message(
        messageType: Ukey2MsgType.clientInit.rawValue,
        messageData: Ukey2ClientInit(
            version: 1,
            random: QuickShareCrypto.randomBytes(count: 32),
            cipherCommitments: [Ukey2CipherCommitment(handshakeCipher: Ukey2Cipher.p256Sha512.rawValue, commitment: commitment)],
            nextProtocol: "AES_256_CBC-HMAC_SHA256"
        ).encode()
    ).encode()

    let serverInitRaw = Ukey2Message(
        messageType: Ukey2MsgType.serverInit.rawValue,
        messageData: Ukey2ServerInit(
            version: 1,
            random: QuickShareCrypto.randomBytes(count: 32),
            handshakeCipher: Ukey2Cipher.p256Sha512.rawValue,
            publicKey: serverPubProto.encode()
        ).encode()
    ).encode()

    let serverKeys = try QuickShareCrypto.deriveSessionKeys(
        privateKey: serverPriv,
        peerPublicKey: clientPubProto,
        clientInitRaw: clientInitRaw,
        serverInitRaw: serverInitRaw,
        isServer: true
    )
    let clientKeys = try QuickShareCrypto.deriveSessionKeys(
        privateKey: clientPriv,
        peerPublicKey: serverPubProto,
        clientInitRaw: clientInitRaw,
        serverInitRaw: serverInitRaw,
        isServer: false
    )

    #expect(serverKeys.pinCode == clientKeys.pinCode)
    #expect(serverKeys.pinCode.count == 4)
    #expect(serverKeys.encryptKey == clientKeys.decryptKey)
    #expect(clientKeys.encryptKey == serverKeys.decryptKey)

    let payload = Data("hello quick share payload".utf8)
    let encrypted = try QuickShareCrypto.encryptSecureMessage(
        plaintext: payload,
        encryptKey: clientKeys.encryptKey,
        hmacKey: clientKeys.sendHmacKey
    )
    let smsg = try SMSecureMessage.decode(from: encrypted)
    let decrypted = try QuickShareCrypto.decryptSecureMessage(
        smsg,
        decryptKey: serverKeys.decryptKey,
        hmacKey: serverKeys.recvHmacKey
    )
    #expect(decrypted == payload)

    // Tampered signature must fail HMAC check.
    var tampered = smsg
    var badSig = tampered.signature ?? Data()
    badSig[0] ^= 0xFF
    tampered.signature = badSig
    #expect(throws: QuickShareError.self) {
        _ = try QuickShareCrypto.decryptSecureMessage(
            tampered,
            decryptKey: serverKeys.decryptKey,
            hmacKey: serverKeys.recvHmacKey
        )
    }
}
