import BigInt
import Foundation

/// Apple's SRP-6a profile for RFB security type 33:
/// RFC 5054 4096-bit group, g = 5, SHA-512, password stretched with PBKDF2-HMAC-SHA512 (dkLen 128).
struct SRPChallenge {
    let N: Data          // 512 bytes
    let g: Data
    let salt: Data
    let B: Data
    let iterations: UInt64
    let options: Data    // capability string, echoed verbatim

    static let modulusLength = 512

    /// Layout (fixed shape, ~1165 bytes):
    /// 12-byte header, 0x00, N[512], u16 gLen, g, u8 saltLen, salt, u16 BLen, B, u64 iterations, u16 capLen, cap.
    init(parsing d: Data) throws {
        var r = ByteReader(d)
        try r.skip(12)
        guard try r.u8() == 0 else { throw HPError.protocolViolation("SRP challenge: missing marker") }
        N = try r.bytes(Self.modulusLength)
        g = try r.bytes(Int(try r.u16()))
        salt = try r.bytes(Int(try r.u8()))
        B = try r.bytes(Int(try r.u16()))
        iterations = try r.u64()
        options = try r.bytes(Int(try r.u16()))
        guard iterations > 0, iterations <= 1_000_000 else {
            throw HPError.protocolViolation("SRP iteration count \(iterations) out of range")
        }
    }
}

struct SRPProof {
    let A: Data      // 512 bytes
    let M1: Data     // 64 bytes
    let K: Data      // 64 bytes (SHA-512(S))

    /// AES-128 wrap key for the record layer: SHA-256(K)[0..<16].
    var wrapKey: Data { Crypto.sha256(K).prefix(16) }
}

enum SRP {
    static func solve(_ c: SRPChallenge, password: String, privateKey: Data? = nil) throws -> SRPProof {
        let L = SRPChallenge.modulusLength
        let N = BigUInt(c.N)
        let g = BigUInt(c.g)
        let B = BigUInt(c.B)
        guard B % N != 0 else { throw HPError.protocolViolation("SRP: invalid server public value") }

        let gPad = pad(g, L)
        // k = H(N || PAD(g))
        let k = BigUInt(Crypto.sha512(c.N, gPad))

        // a: 64 random bytes reduced into [1, N-1]
        let aRaw = BigUInt(privateKey ?? Crypto.random(64))
        let a = aRaw % (N - 1) + 1
        let A = g.power(a, modulus: N)
        let Ab = pad(A, L)

        // u = H(A || B) — B as received
        let u = BigUInt(Crypto.sha512(Ab, c.B))

        // x = H(salt || H(":" || PBKDF2(password, salt, iterations, 128))) — empty identity
        let dk = try Crypto.pbkdf2SHA512(password: Data(password.utf8), salt: c.salt,
                                         iterations: Int(c.iterations), length: 128)
        let inner = Crypto.sha512(Data(":".utf8), dk)
        let x = BigUInt(Crypto.sha512(c.salt, inner)) % N

        // S = (B - k * g^x) ^ (a + u * x) mod N
        let kv = (k * g.power(x, modulus: N)) % N
        let base = (B % N + N - kv) % N
        let S = base.power(a + u * x, modulus: N)
        let K = Crypto.sha512(pad(S, L))

        // M1 = H(H(N) xor H(PAD(g)) || H("") || salt || A || B || K)
        let hN = Crypto.sha512(c.N)
        let hG = Crypto.sha512(gPad)
        let xorNG = Data(zip(hN, hG).map { $0 ^ $1 })
        let M1 = Crypto.sha512(xorNG, Crypto.sha512(Data()), c.salt, Ab, c.B, K)
        return SRPProof(A: Ab, M1: M1, K: K)
    }

    /// Big-endian, left-padded with zeros to `length` bytes.
    static func pad(_ v: BigUInt, _ length: Int) -> Data {
        let raw = v.serialize()
        if raw.count >= length { return Data(raw.suffix(length)) }
        return Data(count: length - raw.count) + raw
    }
}
