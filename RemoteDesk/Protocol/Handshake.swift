import Foundation

enum HPError: Error, LocalizedError {
    case protocolViolation(String)
    case authUnsupported([UInt8])
    case authFailed
    case anotherUserLoggedIn
    case noRekey
    case noMediaAnswer
    case noVideo(String)

    var errorDescription: String? {
        switch self {
        case .protocolViolation(let s): "Unexpected reply from the Mac (\(s))."
        case .authUnsupported(let t): "This Mac doesn't offer macOS-account sign-in (security types \(t))."
        case .authFailed: "Wrong username or password."
        case .anotherUserLoggedIn: "Someone else is logged in on this Mac. Sharing their session isn't supported yet."
        case .noRekey: "The Mac didn't start an encrypted session. Wait 10–15 seconds and try again (it rate-limits reconnects)."
        case .noMediaAnswer: "The Mac didn't accept the High Performance stream. Is it an Apple-silicon Mac on a recent macOS?"
        case .noVideo(let detail): "Connected, but no video arrived. UDP ports 5900–5901 must be reachable between this device and the Mac.\n\n\(detail)"
        }
    }
}

/// Synchronous connection driver: TCP connect → type-33 auth → prelude → record layer.
/// Run it on a background thread.
struct Handshake {
    let address: in_addr
    let port: UInt16
    let label: String
    let username: String
    let password: String
    let logicalSize: (width: Int, height: Int)
    let hidpiScale: Double

    struct Result {
        let socket: TCPSocket
        let record: RecordLayer
        let serverSize: (Int, Int)
        /// Encrypted bytes that followed the rekey in the same read; feed them to the record layer first.
        let pendingCiphertext: Data
    }

    /// Screen Sharing.app opens a short "warm-up" connection first; screensharingd uses it to register
    /// the session so the real one survives login/lock transitions.
    func warmUp() throws {
        let s = try TCPSocket(address: address, port: port, label: label, timeout: 8)
        defer { s.close() }
        s.setReadTimeout(5)
        _ = try s.recvExact(12)
        try s.send(RFB.protocolVersion)
        let n = try s.recvExact(1)[0]
        _ = try s.recvExact(Int(n))
        Thread.sleep(forTimeInterval: 1.4)
    }

    func run() throws -> Result {
        let s = try TCPSocket(address: address, port: port, label: label)
        do {
            // Version + security types
            _ = try s.recvExact(12)
            try s.send(RFB.protocolVersion)
            let count = Int(try s.recvExact(1)[0])
            guard count > 0 else { throw HPError.protocolViolation("server refused the connection") }
            let types = [UInt8](try s.recvExact(count))
            guard types.contains(33) else { throw HPError.authUnsupported(types) }

            let wrapKey = try authenticate(s)

            // ClientInit (shared) → ServerInit
            try s.send(Data([0xC1]))
            let head = try s.recvExact(24)
            let nameLen = Int(head.u32(at: 20))
            if nameLen > 0 { _ = try s.recvExact(nameLen) }
            let serverSize = (Int(head.u16(at: 0)), Int(head.u16(at: 2)))

            // Cleartext prelude: ViewerInfo + follow-up, then display config and encodings.
            try s.send(RFB.viewerInfo() + RFB.encryptionFollowUp)
            Thread.sleep(forTimeInterval: 0.1)
            try s.send(RFB.setDisplayConfiguration(width: logicalSize.width, height: logicalSize.height, scale: hidpiScale))
            try s.send(RFB.setEncodings())

            let (record, tail) = try readRekey(s, wrapKey: wrapKey)
            try s.send(RFB.postEncryptionToggle)
            Thread.sleep(forTimeInterval: 0.2)
            return Result(socket: s, record: record, serverSize: serverSize, pendingCiphertext: tail)
        } catch {
            s.close()
            throw error
        }
    }

    // MARK: Type 33 (RSA1 + SRP-6a)

    private func authenticate(_ s: TCPSocket) throws -> Data {
        // Selector 0x21 + empty RSA1 key request → server's DER public key.
        try s.send(Data([0x21, 0x00, 0x00, 0x00, 0x0A, 0x01, 0x00]) + Data("RSA1".utf8) + Data([0x00, 0x00, 0x00, 0x00]))
        let keyPkt = try s.recvExact(Int(try s.recvExact(4).u32(at: 0)))
        guard keyPkt.count >= 6 else { throw HPError.protocolViolation("short RSA key packet") }
        let derLen = Int(keyPkt.u32(at: 2))
        guard keyPkt.count >= 6 + derLen else { throw HPError.protocolViolation("truncated RSA key") }
        let der = keyPkt.sub(6, derLen)

        // Packet 1: RSA-encrypted identity envelope (username), padded to 650 bytes.
        let user = Data(username.utf8)
        var inner = ByteWriter()
        inner.u32(UInt32(user.count)); inner.bytes(user); inner.bytes([0, 0, 0])
        var payload = ByteWriter()
        payload.u32(UInt32(inner.data.count)); payload.bytes(inner.data)
        let encrypted = try RSA.encryptPKCS1(der: der, plaintext: payload.data)
        guard encrypted.count == 256 else { throw HPError.protocolViolation("expected RSA-2048 server key") }
        var p1 = ByteWriter()
        p1.u32(650)
        p1.u16le(1); p1.bytes(Data("RSA1".utf8)); p1.bytes([0x00, 0x02])
        p1.u16(256); p1.bytes(encrypted); p1.zeros(384)
        try s.send(p1.data)

        // SRP challenge
        let challengeLen = Int(try s.recvExact(4).u32(at: 0))
        let challengeData = try s.recvExact(challengeLen)
        guard challengeLen >= 1000 else { throw HPError.authFailed }   // server fell back: user unknown
        let challenge = try SRPChallenge(parsing: challengeData)
        let proof = try SRP.solve(challenge, password: password)

        // Packet 2: A, M1, options echo, client random — padded to 1076 bytes.
        var sd = ByteWriter()
        sd.u16(UInt16(proof.A.count)); sd.bytes(proof.A)
        sd.u8(UInt8(proof.M1.count)); sd.bytes(proof.M1)
        sd.u16(UInt16(challenge.options.count)); sd.bytes(challenge.options)
        sd.u8(16); sd.bytes(Crypto.random(16))
        var p2 = ByteWriter()
        p2.u16le(1); p2.bytes(Data("RSA1".utf8)); p2.bytes([0x00, 0x02])
        p2.u16(UInt16(sd.data.count + 4))
        p2.u32(UInt32(sd.data.count))
        p2.bytes(sd.data)
        var pkt2 = p2.data
        if pkt2.count < 1076 { pkt2.append(Data(count: 1076 - pkt2.count)) }
        var framed = ByteWriter()
        framed.u32(UInt32(pkt2.count)); framed.bytes(pkt2)
        try s.send(framed.data)

        // Final proof (M2, not verified — the SecurityResult is authoritative) + SecurityResult.
        let m2Len = Int(try s.recvExact(4).u32(at: 0))
        _ = try s.recvExact(m2Len)
        guard try s.recvExact(4).u32(at: 0) == 0 else { throw HPError.authFailed }
        return proof.wrapKey
    }

    // MARK: Rekey (0x44f / 1103)

    /// Reads until the FramebufferUpdate carrying the 1103 rekey arrives, then builds the record layer.
    private func readRekey(_ s: TCPSocket, wrapKey: Data) throws -> (RecordLayer, Data) {
        s.setReadTimeout(1.0)
        defer { s.setReadTimeout(15) }
        var buf = Data()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let chunk = try s.recvSome() { buf.append(chunk) }
            if buf.count >= 4, buf.u32(at: 0) == 0x004A_0001 { throw HPError.anotherUserLoggedIn }
            switch parseRekey(buf) {
            case .found(let body, let consumed):
                let record = try RecordLayer(rekeyBody: body, wrapKey: wrapKey)
                return (record, buf.sub(from: consumed))
            case .needMore:
                continue
            case .notPresent:
                throw HPError.noRekey
            }
        }
        throw HPError.noRekey
    }

    private enum RekeyParse { case found(Data, Int), needMore, notPresent }

    private func parseRekey(_ d: Data) -> RekeyParse {
        var pos = 0
        while pos < d.count {
            let type = d.u8(at: pos)
            if type == 0x14 {                       // MiscStatus (8 bytes) can interleave
                guard pos + 8 <= d.count else { return .needMore }
                pos += 8
                continue
            }
            guard type == 0x00 else { return .notPresent }
            guard pos + 4 <= d.count else { return .needMore }
            let rects = Int(d.u16(at: pos + 2))
            var p = pos + 4
            var body: Data?
            for _ in 0 ..< rects {
                guard p + 12 <= d.count else { return .needMore }
                let enc = d.i32(at: p + 8)
                p += 12
                if enc == RFB.Encoding.rekey {
                    guard p + 36 <= d.count else { return .needMore }
                    body = d.sub(p, 36)
                    p += 36
                } else if enc == 1010 || enc == 1011 {
                    guard p + 2 <= d.count else { return .needMore }
                    let sz = Int(d.u16(at: p))
                    guard p + 2 + sz <= d.count else { return .needMore }
                    p += 2 + sz
                } else {
                    break
                }
            }
            if let body { return .found(body, p) }
            return .notPresent
        }
        return .needMore
    }
}
