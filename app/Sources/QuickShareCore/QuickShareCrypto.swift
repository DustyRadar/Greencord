import CommonCrypto
import CryptoKit
import Foundation
import Security

struct QuickShareSessionKeys: Sendable {
    let encryptKey: [UInt8]
    let decryptKey: [UInt8]
    let sendHmacKey: SymmetricKey
    let recvHmacKey: SymmetricKey
    let authKey: Data
    let pinCode: String
}

enum QuickShareCrypto {
    private static let d2dSalt = Data([
        0x82, 0xAA, 0x55, 0xA0, 0xD3, 0x97, 0xF8, 0x83,
        0x46, 0xCA, 0x1C, 0xEE, 0x8D, 0x39, 0x09, 0xB9,
        0x5F, 0x13, 0xFA, 0x7D, 0xEB, 0x1D, 0x4A, 0xB3,
        0x83, 0x76, 0xB8, 0x25, 0x6D, 0xA8, 0x55, 0x10,
    ])

    static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    static func encodeGenericPublicKey(_ pubKey: P256.KeyAgreement.PublicKey) -> SMGenericPublicKey {
        let x963 = pubKey.x963Representation // 0x04 || x(32) || y(32)
        let x = unsignedToTwosComplement(Data(x963[1..<33]))
        let y = unsignedToTwosComplement(Data(x963[33..<65]))
        return SMGenericPublicKey(
            type: SMPublicKeyType.ecP256.rawValue,
            ecP256PublicKey: SMEcP256PublicKey(x: x, y: y)
        )
    }

    static func decodePeerPublicKey(_ generic: SMGenericPublicKey) throws -> P256.KeyAgreement.PublicKey {
        guard let ec = generic.ecP256PublicKey else {
            throw QuickShareError.requiredFieldMissing("peerKey.ecP256PublicKey")
        }
        let x = twosComplementToFixed32(ec.x)
        let y = twosComplementToFixed32(ec.y)
        var raw = Data([0x04])
        raw.append(x)
        raw.append(y)
        do {
            return try P256.KeyAgreement.PublicKey(x963Representation: raw)
        } catch {
            throw QuickShareError.ukey2Failed("Invalid P-256 public key: \(error.localizedDescription)")
        }
    }

    static func unsignedToTwosComplement(_ bytes: Data) -> Data {
        var trimmed = [UInt8](bytes)
        while trimmed.count > 1 && trimmed[0] == 0 {
            trimmed.removeFirst()
        }
        if let first = trimmed.first, (first & 0x80) != 0 {
            trimmed.insert(0x00, at: 0)
        }
        return Data(trimmed)
    }

    static func twosComplementToFixed32(_ bytes: Data) -> Data {
        var arr = [UInt8](bytes)
        while arr.count > 32 && arr[0] == 0 {
            arr.removeFirst()
        }
        if arr.count > 32 {
            arr = Array(arr.suffix(32))
        }
        while arr.count < 32 {
            arr.insert(0x00, at: 0)
        }
        return Data(arr)
    }

    static func deriveSessionKeys(
        privateKey: P256.KeyAgreement.PrivateKey,
        peerPublicKey: SMGenericPublicKey,
        clientInitRaw: Data,
        serverInitRaw: Data,
        isServer: Bool
    ) throws -> QuickShareSessionKeys {
        let peerPub = try decodePeerPublicKey(peerPublicKey)
        let sharedSecret: SharedSecret
        do {
            sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: peerPub)
        } catch {
            throw QuickShareError.ukey2Failed("ECDH failed: \(error.localizedDescription)")
        }

        let dhs = sharedSecret.withUnsafeBytes { Data($0) }
        let derivedSecretKey = Data(SHA256.hash(data: dhs))
        let ikm = SymmetricKey(data: derivedSecretKey)

        var ukeyInfo = Data()
        ukeyInfo.append(clientInitRaw)
        ukeyInfo.append(serverInitRaw)

        let authKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("UKEY2 v1 auth".utf8),
            info: ukeyInfo,
            outputByteCount: 32
        )
        let nextSecret = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("UKEY2 v1 next".utf8),
            info: ukeyInfo,
            outputByteCount: 32
        )

        let authBytes = authKey.withUnsafeBytes { Data($0) }
        let pin = pinCodeFromAuthKey(authBytes)

        let d2dClientKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: nextSecret,
            salt: d2dSalt,
            info: Data("client".utf8),
            outputByteCount: 32
        )
        let d2dServerKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: nextSecret,
            salt: d2dSalt,
            info: Data("server".utf8),
            outputByteCount: 32
        )

        let smsgSalt = Data(SHA256.hash(data: Data("SecureMessage".utf8)))
        let clientEncKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dClientKey,
            salt: smsgSalt,
            info: Data("ENC:2".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { [UInt8]($0) }
        let clientHmacKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dClientKey,
            salt: smsgSalt,
            info: Data("SIG:1".utf8),
            outputByteCount: 32
        )
        let serverEncKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dServerKey,
            salt: smsgSalt,
            info: Data("ENC:2".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { [UInt8]($0) }
        let serverHmacKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dServerKey,
            salt: smsgSalt,
            info: Data("SIG:1".utf8),
            outputByteCount: 32
        )

        if isServer {
            return QuickShareSessionKeys(
                encryptKey: serverEncKey,
                decryptKey: clientEncKey,
                sendHmacKey: serverHmacKey,
                recvHmacKey: clientHmacKey,
                authKey: authBytes,
                pinCode: pin
            )
        } else {
            return QuickShareSessionKeys(
                encryptKey: clientEncKey,
                decryptKey: serverEncKey,
                sendHmacKey: clientHmacKey,
                recvHmacKey: serverHmacKey,
                authKey: authBytes,
                pinCode: pin
            )
        }
    }

    static func pinCodeFromAuthKey(_ keyBytes: Data) -> String {
        var hash = 0
        var multiplier = 1
        for b in keyBytes {
            let signed = Int(Int8(bitPattern: b))
            hash = (hash + signed * multiplier) % 9973
            multiplier = (multiplier * 31) % 9973
        }
        return String(format: "%04d", abs(hash))
    }

    static func encryptSecureMessage(
        plaintext: Data,
        encryptKey: [UInt8],
        hmacKey: SymmetricKey
    ) throws -> Data {
        let iv = randomBytes(count: 16)
        let plainBytes = [UInt8](plaintext)
        let ivBytes = [UInt8](iv)
        var out = Data(count: plainBytes.count + kCCBlockSizeAES128)
        var outLength = 0

        let status = out.withUnsafeMutableBytes { outPtr in
            CCCrypt(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmAES128),
                CCOptions(kCCOptionPKCS7Padding),
                encryptKey,
                kCCKeySizeAES256,
                ivBytes,
                plainBytes,
                plainBytes.count,
                outPtr.baseAddress,
                outPtr.count,
                &outLength
            )
        }
        guard status == kCCSuccess else {
            throw QuickShareError.cryptoError("AES-256-CBC encrypt failed (\(status))")
        }

        let header = SMHeader(
            signatureScheme: SMSigScheme.hmacSha256.rawValue,
            encryptionScheme: SMEncScheme.aes256Cbc.rawValue,
            iv: iv,
            publicMetadata: GcmMetadata().encode()
        )
        let headerAndBody = SMHeaderAndBody(header: header, body: out.prefix(outLength)).encode()
        let sig = Data(HMAC<SHA256>.authenticationCode(for: headerAndBody, using: hmacKey))
        return SMSecureMessage(headerAndBody: headerAndBody, signature: sig).encode()
    }

    static func decryptSecureMessage(
        _ smsg: SMSecureMessage,
        decryptKey: [UInt8],
        hmacKey: SymmetricKey
    ) throws -> Data {
        guard let headerAndBodyBytes = smsg.headerAndBody, let signature = smsg.signature else {
            throw QuickShareError.requiredFieldMissing("secureMessage.headerAndBody|signature")
        }
        let expected = Data(HMAC<SHA256>.authenticationCode(for: headerAndBodyBytes, using: hmacKey))
        guard expected == signature else {
            throw QuickShareError.cryptoError("HMAC verification failed")
        }
        let hb = try SMHeaderAndBody.decode(from: headerAndBodyBytes)
        guard let iv = hb.header.iv, iv.count == 16 else {
            throw QuickShareError.requiredFieldMissing("secureMessage.header.iv")
        }
        let cipherBytes = [UInt8](hb.body)
        let ivBytes = [UInt8](iv)
        var out = Data(count: cipherBytes.count + kCCBlockSizeAES128)
        var outLength = 0

        let status = out.withUnsafeMutableBytes { outPtr in
            CCCrypt(
                CCOperation(kCCDecrypt),
                CCAlgorithm(kCCAlgorithmAES128),
                CCOptions(kCCOptionPKCS7Padding),
                decryptKey,
                kCCKeySizeAES256,
                ivBytes,
                cipherBytes,
                cipherBytes.count,
                outPtr.baseAddress,
                outPtr.count,
                &outLength
            )
        }
        guard status == kCCSuccess else {
            throw QuickShareError.cryptoError("AES-256-CBC decrypt failed (\(status))")
        }
        return out.prefix(outLength)
    }
}
