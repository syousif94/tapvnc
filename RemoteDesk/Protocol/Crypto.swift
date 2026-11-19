import CommonCrypto
import Foundation
import Security

enum CryptoError: Error, LocalizedError {
    case cryptor(Int32)
    case rsa(String)
    case random

    var errorDescription: String? {
        switch self {
        case .cryptor(let s): "CommonCrypto error \(s)"
        case .rsa(let s): "RSA: \(s)"
        case .random: "Secure random generation failed"
        }
    }
}

enum Crypto {
    // MARK: Random

    static func random(_ n: Int) -> Data {
        var d = Data(count: n)
        let status = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return d
    }

    static func randomU32() -> UInt32 { random(4).u32(at: 0) }

    // MARK: Hashes

    static func sha1(_ parts: Data...) -> Data {
        var ctx = CC_SHA1_CTX()
        CC_SHA1_Init(&ctx)
        for p in parts { p.withUnsafeBytes { _ = CC_SHA1_Update(&ctx, $0.baseAddress, CC_LONG(p.count)) } }
        var out = Data(count: Int(CC_SHA1_DIGEST_LENGTH))
        out.withUnsafeMutableBytes { _ = CC_SHA1_Final($0.bindMemory(to: UInt8.self).baseAddress, &ctx) }
        return out
    }

    static func sha256(_ d: Data) -> Data {
        var out = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        out.withUnsafeMutableBytes { o in
            d.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(d.count), o.bindMemory(to: UInt8.self).baseAddress) }
        }
        return out
    }

    static func sha512(_ parts: Data...) -> Data {
        var ctx = CC_SHA512_CTX()
        CC_SHA512_Init(&ctx)
        for p in parts { p.withUnsafeBytes { _ = CC_SHA512_Update(&ctx, $0.baseAddress, CC_LONG(p.count)) } }
        var out = Data(count: Int(CC_SHA512_DIGEST_LENGTH))
        out.withUnsafeMutableBytes { _ = CC_SHA512_Final($0.bindMemory(to: UInt8.self).baseAddress, &ctx) }
        return out
    }

    /// HMAC-SHA1 over the concatenation of `parts`.
    static func hmacSHA1(key: Data, _ parts: Data...) -> Data {
        var ctx = CCHmacContext()
        key.withUnsafeBytes { CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA1), $0.baseAddress, key.count) }
        for p in parts { p.withUnsafeBytes { CCHmacUpdate(&ctx, $0.baseAddress, p.count) } }
        var out = Data(count: Int(CC_SHA1_DIGEST_LENGTH))
        out.withUnsafeMutableBytes { CCHmacFinal(&ctx, $0.baseAddress) }
        return out
    }

    static func pbkdf2SHA512(password: Data, salt: Data, iterations: Int, length: Int) throws -> Data {
        var out = Data(count: length)
        let status = out.withUnsafeMutableBytes { o in
            salt.withUnsafeBytes { s in
                password.withUnsafeBytes { p in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        p.bindMemory(to: CChar.self).baseAddress, password.count,
                        s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), UInt32(iterations),
                        o.bindMemory(to: UInt8.self).baseAddress, length)
                }
            }
        }
        guard Int(status) == kCCSuccess else { throw CryptoError.cryptor(Int32(status)) }
        return out
    }

    // MARK: AES one-shot ECB

    static func aesECB(encrypt: Bool, key: Data, _ input: Data) throws -> Data {
        precondition(input.count % kCCBlockSizeAES128 == 0)
        var out = Data(count: input.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            k.baseAddress, key.count, nil,
                            i.baseAddress, input.count, o.baseAddress, input.count, &moved)
                }
            }
        }
        guard Int(status) == kCCSuccess else { throw CryptoError.cryptor(Int32(status)) }
        return out
    }
}

/// A persistent AES cryptor (CBC chaining state or ECB) used across many calls.
final class AESStream {
    private var ref: CCCryptorRef?

    /// - Parameters:
    ///   - ecb: ECB mode (no IV). Otherwise CBC with `iv`, chaining across `update` calls.
    init(encrypt: Bool, key: Data, iv: Data? = nil, ecb: Bool = false) throws {
        var r: CCCryptorRef?
        let status = key.withUnsafeBytes { (k) -> CCCryptorStatus in
            if let iv {
                return iv.withUnsafeBytes { v in
                    CCCryptorCreate(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                    CCOptions(ecb ? kCCOptionECBMode : 0), k.baseAddress, key.count, v.baseAddress, &r)
                }
            }
            return CCCryptorCreate(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                   CCOptions(ecb ? kCCOptionECBMode : 0), k.baseAddress, key.count, nil, &r)
        }
        guard Int(status) == kCCSuccess, let r else { throw CryptoError.cryptor(Int32(status)) }
        ref = r
    }

    deinit { if let ref { CCCryptorRelease(ref) } }

    /// Processes a whole number of blocks.
    func update(_ input: Data) -> Data {
        var out = Data(count: input.count)
        var moved = 0
        out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                _ = CCCryptorUpdate(ref, i.baseAddress, input.count, o.baseAddress, input.count, &moved)
            }
        }
        return out
    }

    /// In-place processing on a raw buffer (hot path).
    func update(_ buf: UnsafeMutableRawBufferPointer) {
        var moved = 0
        _ = CCCryptorUpdate(ref, buf.baseAddress, buf.count, buf.baseAddress, buf.count, &moved)
    }
}

// MARK: - RSA (server public key arrives as DER SubjectPublicKeyInfo)

enum RSA {
    /// PKCS#1 v1.5 encryption with a DER SubjectPublicKeyInfo (or bare PKCS#1 RSAPublicKey).
    static func encryptPKCS1(der: Data, plaintext: Data) throws -> Data {
        let pkcs1 = (try? DER.rsaPublicKeyFromSPKI(der)) ?? der
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, &err) else {
            throw CryptoError.rsa("bad server key: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        guard let ct = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, plaintext as CFData, &err) else {
            throw CryptoError.rsa("encrypt failed: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return ct as Data
    }
}

enum DER {
    enum DERError: Error { case malformed }

    /// SEQUENCE { SEQUENCE { algorithm }, BIT STRING { RSAPublicKey } } → RSAPublicKey bytes.
    static func rsaPublicKeyFromSPKI(_ der: Data) throws -> Data {
        var r = ByteReader(der)
        guard try r.u8() == 0x30 else { throw DERError.malformed }
        _ = try length(&r)
        guard try r.u8() == 0x30 else { throw DERError.malformed }   // AlgorithmIdentifier
        let algLen = try length(&r)
        try r.skip(algLen)
        guard try r.u8() == 0x03 else { throw DERError.malformed }   // BIT STRING
        let bitLen = try length(&r)
        guard try r.u8() == 0x00 else { throw DERError.malformed }   // unused bits
        return try r.bytes(bitLen - 1)
    }

    private static func length(_ r: inout ByteReader) throws -> Int {
        let first = try r.u8()
        if first & 0x80 == 0 { return Int(first) }
        let n = Int(first & 0x7F)
        guard n > 0, n <= 4 else { throw DERError.malformed }
        var len = 0
        for _ in 0 ..< n { len = len << 8 | Int(try r.u8()) }
        return len
    }
}
