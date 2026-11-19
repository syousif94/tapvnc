import Foundation

/// Apple's post-auth control-channel record layer ("enc1103", encoding 0x44f).
///
/// Wire:      u16 ciphertext_len || ciphertext (multiple of 16)
/// Plaintext: u16 body_len || body || filler || SHA1(u32_be(seq) || everything-before-trailer)
///
/// AES-128-CBC with one persistent context per direction (the last ciphertext block of record N
/// is the IV of record N+1) and per-direction sequence counters that never reset.
final class RecordLayer: @unchecked Sendable {
    /// The unwrapped content key. Also used (AES-ECB) to wrap 0x10 encrypted input events.
    let contentKey: Data

    private let enc: AESStream
    private let dec: AESStream
    private var sendSeq: UInt32 = 0
    private var recvSeq: UInt32 = 0
    private let lock = NSLock()
    private var rxBuffer = Data()

    private static let macLength = 20
    private static let block = 16
    private static let recvWindow = 6

    /// - Parameters:
    ///   - rekeyBody: the 36-byte 0x44f payload: u32 generation || enc_key[16] || enc_iv[16]
    ///   - wrapKey: SHA-256(K)[0..<16] from SRP
    init(rekeyBody: Data, wrapKey: Data) throws {
        guard rekeyBody.count == 36 else { throw HPError.protocolViolation("rekey body must be 36 bytes") }
        let key = try Crypto.aesECB(encrypt: false, key: wrapKey, rekeyBody.sub(4, 16))
        let iv = try Crypto.aesECB(encrypt: false, key: wrapKey, rekeyBody.sub(20, 16))
        contentKey = key
        enc = try AESStream(encrypt: true, key: key, iv: iv)
        dec = try AESStream(encrypt: false, key: key, iv: iv)
    }

    // MARK: Send

    /// Frames, MACs and encrypts one control message. Caller must write the result to the socket
    /// in the same order records were sealed — use `seal` under the sender's serial queue.
    func seal(_ message: Data) -> Data {
        lock.lock(); defer { lock.unlock() }
        let pad = (Self.block - (2 + message.count + Self.macLength) % Self.block) % Self.block
        var w = ByteWriter(capacity: message.count + 48)
        w.u16(UInt16(message.count))
        w.bytes(message)
        w.zeros(pad)
        var seq = ByteWriter()
        seq.u32(sendSeq)
        let mac = Crypto.sha1(seq.data, w.data)
        w.bytes(mac)
        let ct = enc.update(w.data)
        sendSeq &+= 1
        var out = ByteWriter(capacity: ct.count + 2)
        out.u16(UInt16(ct.count))
        out.bytes(ct)
        return out.data
    }

    // MARK: Receive

    /// Appends raw socket bytes and returns every complete, authenticated message body.
    /// Records failing authentication are dropped (CBC state still advances).
    func open(_ bytes: Data) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        rxBuffer.append(bytes)
        var out: [Data] = []
        var pos = 0
        while rxBuffer.count - pos >= 2 {
            let len = Int(rxBuffer.u16(at: pos))
            guard len > 0, len % Self.block == 0 else {
                // Framing is lost; nothing sane can follow. Drop the buffer.
                rxBuffer.removeAll()
                return out
            }
            guard rxBuffer.count - pos - 2 >= len else { break }
            let ct = rxBuffer.sub(pos + 2, len)
            pos += 2 + len
            if let body = decryptRecord(ct) { out.append(body) }
        }
        if pos > 0 { rxBuffer = rxBuffer.sub(from: pos) }
        return out
    }

    private func decryptRecord(_ ct: Data) -> Data? {
        let pt = dec.update(ct)
        let start = recvSeq
        recvSeq &+= 1
        guard pt.count > Self.macLength + 2 else { return nil }
        let body = pt.prefix(pt.count - Self.macLength)
        let mac = pt.suffix(Self.macLength)
        // Tolerate a small window (the server occasionally pipelines a record past our counter).
        let lo = start > 0 ? start - 1 : 0
        for c in lo ..< start &+ UInt32(Self.recvWindow) {
            var s = ByteWriter()
            s.u32(c)
            if Crypto.sha1(s.data, Data(body)) == Data(mac) {
                recvSeq = c &+ 1
                let inner = Int(Data(body).u16(at: 0))
                guard inner + 2 <= body.count else { return nil }
                return Data(body).sub(2, inner)
            }
        }
        return nil
    }
}
