import Foundation

/// SRTP / SRTCP (RFC 3711) with AES-256-CM and HMAC-SHA1-80, as used by AVConference.
/// Key blobs are 46 bytes: 32-byte master key || 14-byte master salt.
enum SRTPKDF {
    /// RFC 3711 §4.3.1 key derivation (AES-CM with the label XORed into the IV).
    static func derive(masterKey: Data, masterSalt: Data, label: UInt8, length: Int) -> Data {
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0 ..< 14 { iv[i] = masterSalt[masterSalt.startIndex + i] }
        iv[7] ^= label
        var blocks = Data()
        var counter: UInt16 = 0
        while blocks.count < length {
            var b = iv
            b[14] = UInt8(counter >> 8); b[15] = UInt8(counter & 0xFF)
            blocks.append(contentsOf: b)
            counter += 1
        }
        let ks = (try? Crypto.aesECB(encrypt: true, key: masterKey, blocks)) ?? Data(count: blocks.count)
        return ks.prefix(length)
    }

    struct Keys {
        let cipher: Data   // 32
        let auth: Data     // 20
        let salt: Data     // 14
    }

    static func keys(blob: Data, rtcp: Bool) -> Keys {
        let key = blob.sub(0, 32), salt = blob.sub(32, 14)
        let base: UInt8 = rtcp ? 3 : 0
        return Keys(cipher: derive(masterKey: key, masterSalt: salt, label: base, length: 32),
                    auth: derive(masterKey: key, masterSalt: salt, label: base + 1, length: 20),
                    salt: derive(masterKey: key, masterSalt: salt, label: base + 2, length: 14))
    }
}

/// AES-CTR keystream generator built on a reusable AES-256-ECB cryptor.
final class CTRKeystream {
    private let ecb: AESStream
    private let salt: [UInt8]

    init(keys: SRTPKDF.Keys) throws {
        ecb = try AESStream(encrypt: true, key: keys.cipher, ecb: true)
        salt = [UInt8](keys.salt) + [0, 0]
    }

    /// XORs the keystream for (ssrc, packetIndex) into `buf`.
    /// IV = (salt << 16) XOR (ssrc << 64) XOR (index << 16), where `index` is 48 bits (SRTP)
    /// or the 31-bit SRTCP index (same placement).
    func apply(_ buf: UnsafeMutableRawBufferPointer, ssrc: UInt32, index: UInt64) {
        guard buf.count > 0 else { return }
        var iv = salt
        iv[4] ^= UInt8(ssrc >> 24); iv[5] ^= UInt8((ssrc >> 16) & 0xFF)
        iv[6] ^= UInt8((ssrc >> 8) & 0xFF); iv[7] ^= UInt8(ssrc & 0xFF)
        for i in 0 ..< 6 { iv[8 + i] ^= UInt8((index >> (40 - 8 * UInt64(i))) & 0xFF) }

        let nBlocks = (buf.count + 15) / 16
        var counters = [UInt8](repeating: 0, count: nBlocks * 16)
        for blk in 0 ..< nBlocks {
            // Big-endian 128-bit add of the block counter onto the IV (only the low bytes change).
            var carry = UInt32(blk)
            for i in stride(from: 15, through: 0, by: -1) {
                let s = UInt32(iv[i]) + (carry & 0xFF)
                counters[blk * 16 + i] = UInt8(s & 0xFF)
                carry = (carry >> 8) + (s >> 8)
            }
        }
        counters.withUnsafeMutableBytes { ecb.update($0) }
        let out = buf.bindMemory(to: UInt8.self)
        for i in 0 ..< buf.count { out[i] ^= counters[i] }
    }
}

/// SRTP receiver with per-SSRC rollover-counter tracking.
final class SRTPDecryptor {
    private let keys: SRTPKDF.Keys
    private let ctr: CTRKeystream
    private var state: [UInt32: (roc: UInt32, maxSeq: UInt16)] = [:]

    struct Packet {
        let ssrc: UInt32
        let seq: UInt16
        let timestamp: UInt32
        let marker: Bool
        let payloadType: UInt8
        let payload: Data
    }

    init(blob: Data) throws {
        keys = SRTPKDF.keys(blob: blob, rtcp: false)
        ctr = try CTRKeystream(keys: keys)
    }

    func stats(for ssrc: UInt32) -> (roc: UInt32, maxSeq: UInt16)? { state[ssrc] }

    func decrypt(_ pkt: Data) -> Packet? {
        let tagLen = 10
        guard pkt.count >= 12 + tagLen else { return nil }
        let bodyLen = pkt.count - tagLen
        let seq = pkt.u16(at: 2)
        let ssrc = pkt.u32(at: 8)
        let tag = pkt.sub(bodyLen, tagLen)
        let body = pkt.sub(0, bodyLen)

        var candidates: [UInt32] = []
        if let st = state[ssrc] {
            let diff = Int(seq) - Int(st.maxSeq)
            let guess: UInt32 = diff > 0x7FFF ? (st.roc > 0 ? st.roc - 1 : 0) : diff < -0x7FFF ? st.roc + 1 : st.roc
            for r in [guess, st.roc, guess + 1, guess > 0 ? guess - 1 : 0] where !candidates.contains(r) { candidates.append(r) }
        } else {
            candidates = [0, 1]
        }

        for roc in candidates {
            var rocBE = ByteWriter()
            rocBE.u32(roc)
            guard Crypto.hmacSHA1(key: keys.auth, body, rocBE.data).prefix(tagLen) == tag else { continue }

            let b0 = pkt.u8(at: 0)
            var hdrLen = 12 + Int(b0 & 0x0F) * 4
            if b0 & 0x10 != 0 {
                guard hdrLen + 4 <= bodyLen else { return nil }
                hdrLen += 4 + Int(pkt.u16(at: hdrLen + 2)) * 4
            }
            guard hdrLen <= bodyLen else { return nil }
            var payload = pkt.sub(hdrLen, bodyLen - hdrLen)
            let index = UInt64(roc) << 16 | UInt64(seq)
            payload.withUnsafeMutableBytes { ctr.apply($0, ssrc: ssrc, index: index) }
            // RTP padding (RFC 3550 §5.1): the last byte counts the padding octets. Padding-only packets
            // (bandwidth probes, common on static screens) end up with an empty payload.
            if b0 & 0x20 != 0, let padLen = payload.last {
                payload = payload.prefix(max(0, payload.count - Int(padLen)))
            }

            if let st = state[ssrc] {
                if (UInt64(roc) << 16 | UInt64(seq)) > (UInt64(st.roc) << 16 | UInt64(st.maxSeq)) {
                    state[ssrc] = (roc, seq)
                }
            } else {
                state[ssrc] = (roc, seq)
            }
            return Packet(ssrc: ssrc, seq: seq, timestamp: pkt.u32(at: 4), marker: pkt.u8(at: 1) & 0x80 != 0,
                          payloadType: pkt.u8(at: 1) & 0x7F, payload: payload)
        }
        return nil
    }

    func forget(except keep: Set<UInt32>) {
        state = state.filter { keep.contains($0.key) }
    }
}

/// SRTP sender — only used for the audio keepalive AVConference expects from the viewer.
final class SRTPEncryptor {
    private let keys: SRTPKDF.Keys
    private let ctr: CTRKeystream
    let ssrc: UInt32
    private var seq: UInt16 = 0
    private var roc: UInt32 = 0
    private var timestamp: UInt32 = 0

    init(blob: Data, ssrc: UInt32) throws {
        keys = SRTPKDF.keys(blob: blob, rtcp: false)
        ctr = try CTRKeystream(keys: keys)
        self.ssrc = ssrc
        seq = UInt16.random(in: 0 ... 0x7FFF)
    }

    func protect(payload: Data, payloadType: UInt8) -> Data {
        var h = ByteWriter()
        h.u8(0x80); h.u8(payloadType & 0x7F); h.u16(seq); h.u32(timestamp); h.u32(ssrc)
        var enc = payload
        let index = UInt64(roc) << 16 | UInt64(seq)
        enc.withUnsafeMutableBytes { ctr.apply($0, ssrc: ssrc, index: index) }
        let body = h.data + enc
        var r = ByteWriter()
        r.u32(roc)
        let tag = Crypto.hmacSHA1(key: keys.auth, body, r.data).prefix(10)
        if seq == 0xFFFF { roc &+= 1 }
        seq &+= 1
        timestamp &+= 480
        return body + tag
    }
}

/// SRTCP sender for receiver reports and keyframe requests.
final class SRTCPEncryptor {
    private let keys: SRTPKDF.Keys
    private let ctr: CTRKeystream
    private var index: UInt32 = 0

    init(blob: Data) throws {
        keys = SRTPKDF.keys(blob: blob, rtcp: true)
        ctr = try CTRKeystream(keys: keys)
    }

    func protect(_ rtcp: Data) -> Data {
        let i = index
        index = (index &+ 1) & 0x7FFF_FFFF
        let ssrc = rtcp.u32(at: 4)
        var payload = rtcp.sub(from: 8)
        payload.withUnsafeMutableBytes { ctr.apply($0, ssrc: ssrc, index: UInt64(i)) }
        var e = ByteWriter()
        e.u32(0x8000_0000 | i)
        let body = rtcp.sub(0, 8) + payload + e.data
        return body + Crypto.hmacSHA1(key: keys.auth, body).prefix(10)
    }
}
