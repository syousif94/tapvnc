import XCTest
@testable import TapVNC

/// Byte-exact checks of the wire code against vectors from tools/gen_vectors.py.
/// Run these before pointing the app at a real Mac: every layer the stream depends on is covered.
final class ProtocolTests: XCTestCase {
    private func d(_ hex: String) -> Data { Data(hex: hex)! }

    private func tapVNCVector(_ vector: String) -> String {
        vector
            .replacingOccurrences(
                of: "52656d6f74654465736b205669727475616c20446973706c6179",
                with: "546170564e43205669727475616c20446973706c617900000000"
            )
            .replacingOccurrences(
                of: "320e52656d6f74654465736b20312e30",
                with: "320a546170564e4320312e30"
            )
    }

    // MARK: SRTP / SRTCP

    func testSRTPKeyDerivation() {
        let blob = d(ReferenceVectors.srtpBlob)
        let k = SRTPKDF.keys(blob: blob, rtcp: false)
        XCTAssertEqual(k.cipher.hex, ReferenceVectors.srtpCipherKey)
        XCTAssertEqual(k.auth.hex, ReferenceVectors.srtpAuthKey)
        XCTAssertEqual(k.salt.hex, ReferenceVectors.srtpSalt)
    }

    func testSRTPDecryptAcrossRollover() throws {
        let dec = try SRTPDecryptor(blob: d(ReferenceVectors.srtpBlob))
        for hex in ReferenceVectors.srtpPackets {
            let pkt = try XCTUnwrap(dec.decrypt(d(hex)))
            XCTAssertEqual(pkt.payload.hex, ReferenceVectors.srtpPayload)
            XCTAssertEqual(pkt.ssrc, 0x1122_3344)
            XCTAssertEqual(pkt.payloadType, 100)
            XCTAssertTrue(pkt.marker)
        }
        XCTAssertEqual(dec.stats(for: 0x1122_3344)?.roc, 1)
        // Tampering must fail authentication.
        var bad = d(ReferenceVectors.srtpPackets[0])
        bad[20] ^= 0x01
        XCTAssertNil(dec.decrypt(bad))
    }

    func testSRTPEncryptorRoundTrip() throws {
        let blob = d(ReferenceVectors.srtpBlob)
        let enc = try SRTPEncryptor(blob: blob, ssrc: 0xCAFE_BABE)
        let dec = try SRTPDecryptor(blob: blob)
        let payload = Data([0x00, 0x68, 0x34, 0x00])
        for _ in 0 ..< 5 {
            let pkt = try XCTUnwrap(dec.decrypt(enc.protect(payload: payload, payloadType: 101)))
            XCTAssertEqual(pkt.payload, payload)
            XCTAssertEqual(pkt.payloadType, 101)
        }
    }

    func testSRTCPProtect() throws {
        let enc = try SRTCPEncryptor(blob: d(ReferenceVectors.srtpBlob))
        XCTAssertEqual(RTCP.emptyRR(sender: 0xAABB_CCDD).hex, ReferenceVectors.rtcpEmptyRR)
        let kf = RTCP.keyframeRequest(sender: 0xAABB_CCDD, target: 0x0102_0304, seqNr: 7)
        XCTAssertEqual(kf.hex, ReferenceVectors.rtcpKeyframe)
        XCTAssertEqual(enc.protect(RTCP.emptyRR(sender: 0xAABB_CCDD)).hex, ReferenceVectors.srtcpProtected0)
        XCTAssertEqual(enc.protect(kf).hex, ReferenceVectors.srtcpProtected1)
    }

    // MARK: Record layer

    func testRecordLayerSealMatchesReference() throws {
        let rl = try RecordLayer(rekeyBody: d(ReferenceVectors.rekeyBody), wrapKey: d(ReferenceVectors.wrapKey))
        for (plain, sealed) in zip(ReferenceVectors.recordPlain, ReferenceVectors.recordSealed) {
            XCTAssertEqual(rl.seal(d(plain)).hex, sealed)
        }
    }

    func testRecordLayerOpenStreamInPieces() throws {
        let rl = try RecordLayer(rekeyBody: d(ReferenceVectors.rekeyBody), wrapKey: d(ReferenceVectors.wrapKey))
        let stream = d(ReferenceVectors.recordServerStream)
        // Feed in awkward chunk sizes to exercise buffering.
        var out: [Data] = []
        var i = 0
        for size in [1, 7, 33, 2, 500] where i < stream.count {
            let n = min(size, stream.count - i)
            out += rl.open(stream.sub(i, n))
            i += n
        }
        if i < stream.count { out += rl.open(stream.sub(from: i)) }
        XCTAssertEqual(out.map(\.hex), ReferenceVectors.recordPlain)
    }

    func testEncryptedPointerEvent() throws {
        let rl = try RecordLayer(rekeyBody: d(ReferenceVectors.rekeyBody), wrapKey: d(ReferenceVectors.wrapKey))
        let msg = try XCTUnwrap(RFB.encryptedPointer(contentKey: rl.contentKey, buttons: 1, x: 1234, y: 567))
        XCTAssertEqual(msg.hex, ReferenceVectors.pointerEvent)
    }

    // MARK: Messages

    func testPreludeMessages() {
        XCTAssertEqual(RFB.viewerInfo().hex, ReferenceVectors.viewerInfo)
        XCTAssertEqual(RFB.encryptionFollowUp.hex, ReferenceVectors.followUp)
        XCTAssertEqual(RFB.setEncodings().hex, ReferenceVectors.setEncodings)
    }

    func testDisplayConfiguration() {
        let a = RFB.setDisplayConfiguration(width: 1920, height: 1080, scale: 2)
        XCTAssertEqual(a.count, 308)
        XCTAssertEqual(a.u16(at: 2), 304)
        XCTAssertEqual(a.hex, tapVNCVector(ReferenceVectors.displayConfig1920x2))
        XCTAssertEqual(RFB.setDisplayConfiguration(width: 1366, height: 1024, scale: 1).hex,
                   tapVNCVector(ReferenceVectors.displayConfig1366x1))
    }

    func testMediaBlobs() {
        let ts: UInt64 = 1_700_000_000_123_456_789
        XCTAssertEqual(MediaOffer.mediaBlob(mode: 7, sessionID: 0xDEAD_BEEF, tiles: 4, audioOn: true, timestampNs: ts).hex,
                       tapVNCVector(ReferenceVectors.videoBlob))
        XCTAssertEqual(MediaOffer.mediaBlob(mode: 8, sessionID: 0x0123_4567, tiles: 4, audioOn: true, timestampNs: ts).hex,
                       tapVNCVector(ReferenceVectors.audioBlob))
    }

    func testMediaStreamOptionsLayout() {
        let offer = MediaOffer.make(tilesPerFrame: 4, audioEnabled: true)
        let keys = MediaKeys()
        let m = RFB.mediaStreamOptions(offer: offer, keys: keys)
        let a = offer.audioPlist.count, v = offer.videoPlist.count
        XCTAssertEqual(m.count, a + v + 0xDC)
        XCTAssertEqual(Int(m.u16(at: 2)), a + v + 0xD8)
        XCTAssertEqual(m.u32(at: 6), 7)
        XCTAssertEqual(m.sub(0x24, 46), keys.audioViewerToServer)
        XCTAssertEqual(m.sub(0x52, 46), keys.audioServerToViewer)
        XCTAssertEqual(m.sub(0x80 + a + 0x2E, 46), keys.videoServerToViewer)
        // The offer plists must parse and carry our SSRC as the session id.
        let plist = try? PropertyListSerialization.propertyList(from: offer.videoPlist, format: nil) as? [String: Any]
        XCTAssertEqual(plist?["avcMediaStreamNegotiatorMode"] as? Int, 7)
        let blob = (plist?["avcMediaStreamNegotiatorMediaBlob"] as? Data).flatMap { Zlib.decompress($0) }
        XCTAssertNotNil(blob)
    }

    func testAnswerCanvasParsing() throws {
        let ans = try XCTUnwrap(RFB.canvasFromAnswer(d(ReferenceVectors.answerFBU)))
        XCTAssertEqual(ans.0, 3024)
        XCTAssertEqual(ans.1, 1964)
        XCTAssertEqual(ans.2, 1)
    }

    // MARK: SRP

    func testSRPAgainstReference() throws {
        let challenge = try SRPChallenge(parsing: d(ReferenceVectors.srpChallenge))
        XCTAssertEqual(challenge.iterations, 1000)
        let proof = try SRP.solve(challenge, password: ReferenceVectors.srpPassword,
                                  privateKey: d(ReferenceVectors.srpPrivate))
        XCTAssertEqual(proof.A.hex, ReferenceVectors.srpA)
        XCTAssertEqual(proof.K.hex, ReferenceVectors.srpK)
        XCTAssertEqual(proof.M1.hex, ReferenceVectors.srpM1)
        XCTAssertEqual(proof.wrapKey.hex, ReferenceVectors.srpWrapKey)
    }

    // MARK: Depacketization, zlib, DER

    func testHEVCReassembly() {
        let nalus = HEVC.reassemble(ReferenceVectors.hevcPayloads.map(d))
        XCTAssertEqual(nalus.map(\.hex), ReferenceVectors.hevcNalus)
        XCTAssertEqual(HEVC.ppsID(d(ReferenceVectors.hevcNalus[2])), 0)
    }

    func testZlibRoundTripAndSyncFlush() {
        let text = Data(String(repeating: "screen sharing ", count: 200).utf8)
        let z = Zlib.compress(text)
        XCTAssertEqual(z.u8(at: 0), 0x78)
        XCTAssertEqual(Zlib.decompress(z), text)
        // Without the Adler trailer (as Apple's Z_SYNC_FLUSH streams arrive) it must still inflate.
        XCTAssertEqual(Zlib.decompress(z.prefix(z.count - 4)), text)
    }

    func testClipboardRoundTrip() {
        let msg = RFB.clipboardSend(text: "héllo ⌘")
        XCTAssertEqual(RFB.clipboardText(fromSend: msg), "héllo ⌘")
    }

    func testDERSubjectPublicKeyInfo() throws {
        // A real RSA-2048 key round-trip: export PKCS#1, wrap in SPKI, unwrap.
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        var err: Unmanaged<CFError>?
        let priv = try XCTUnwrap(SecKeyCreateRandomKey(attrs as CFDictionary, &err))
        let pub = try XCTUnwrap(SecKeyCopyPublicKey(priv))
        let pkcs1 = try XCTUnwrap(SecKeyCopyExternalRepresentation(pub, &err) as Data?)
        let algID = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        func len(_ n: Int) -> Data { n < 128 ? Data([UInt8(n)]) : Data([0x82, UInt8(n >> 8), UInt8(n & 0xFF)]) }
        let bitString = Data([0x03]) + len(pkcs1.count + 1) + Data([0x00]) + pkcs1
        let spki = Data([0x30]) + len(algID.count + bitString.count) + algID + bitString
        XCTAssertEqual(try DER.rsaPublicKeyFromSPKI(spki), pkcs1)
        let ct = try RSA.encryptPKCS1(der: spki, plaintext: Data("user".utf8))
        XCTAssertEqual(ct.count, 256)
    }
}
