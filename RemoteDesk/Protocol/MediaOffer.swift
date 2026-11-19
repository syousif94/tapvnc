import Foundation
import UIKit

/// AVConference media-stream offer (inside the 0x1c MediaStreamOptions message).
struct MediaOffer {
    let videoPlist: Data
    let audioPlist: Data
    let videoSSRC: UInt32       // our RTCP sender SSRC (= video session id)
    let audioSSRC: UInt32       // our audio keepalive SSRC (= audio session id)

    /// Mirrors Screen Sharing.app's default offer: both codec banks, LTRP advertised,
    /// four tiles per frame. The Mac picks HEVC RExt 4:4:4 from this.
    static func make(tilesPerFrame: Int = 4, audioEnabled: Bool) -> MediaOffer {
        let vID = Crypto.randomU32(), aID = Crypto.randomU32()
        return MediaOffer(
            videoPlist: plist(mode: 7, blob: mediaBlob(mode: 7, sessionID: vID, tiles: tilesPerFrame, audioOn: audioEnabled)),
            audioPlist: plist(mode: 8, blob: mediaBlob(mode: 8, sessionID: aID, tiles: tilesPerFrame, audioOn: audioEnabled)),
            videoSSRC: vID, audioSSRC: aID)
    }

    // MARK: Protobuf MediaBlob

    static func mediaBlob(mode: Int, sessionID: UInt32, tiles: Int, audioOn: Bool, ltrp: Bool = true,
                          timestampNs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000_000_000),
                          clientName: String = "TapVNC 1.0") -> Data {
        typealias P = Proto
        let desc: Data
        if mode == 7 {
            let res1 = P.fieldVarint(1, 1) + P.fieldVarint(2, 1) + P.fieldVarint(3, 50115) + P.fieldVarint(4, 0)
            let res2 = P.fieldVarint(1, 1) + P.fieldVarint(2, 2) + P.fieldVarint(3, 50115) + P.fieldVarint(4, 0)
            let hevcParams = ltrp
                ? "FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:16/9,5/8;XR:16/9,5/8;"
                : "FLS;MS:-1;LF:-1;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:16/9,5/8;XR:16/9,5/8;"
            let avcParams = "FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:16/9,5/8;XR:16/9,5/8;"
            // Note: the server's mapping is inverted from the labels — bank 123 yields H.264,
            // bank 100 yields HEVC 4:4:4. Native order is 123 then 100; the Mac prefers HEVC.
            let bank123 = P.fieldVarint(1, 123)
                + P.fieldBytes(2, res1) + P.fieldBytes(2, res2) + P.fieldBytes(2, res1) + P.fieldBytes(2, res2)
                + P.fieldBytes(3, Data(hevcParams.utf8))
                + P.fieldVarint(4, 1)
            let bank100 = P.fieldVarint(1, 100)
                + P.fieldBytes(2, res1) + P.fieldBytes(2, res2)
                + P.fieldBytes(3, Data(avcParams.utf8))
                + P.fieldVarint(4, 14)
            let settings = P.fieldVarint(1, UInt64(sessionID)) + P.fieldVarint(2, ltrp ? 1 : 0)
                + P.fieldBytes(3, bank123) + P.fieldBytes(3, bank100)
                + P.fieldVarint(6, UInt64(max(1, tiles)))                              // tilesPerFrame
                + P.fieldVarint(7, ltrp ? 1 : 0)                                       // ltrpEnabled
                + P.fieldVarint(8, 63)
                + P.fieldVarint(9, 1) + P.fieldVarint(12, 1)
            desc = P.fieldBytes(5, settings)
        } else {
            // Field 4 = preferred audio bitrate; below the ~5 kbps tier floor the Mac sends no audio.
            let settings = P.fieldVarint(1, UInt64(sessionID)) + P.fieldVarint(2, 0)
                + P.fieldVarint(3, 0) + P.fieldVarint(4, audioOn ? 24191 : 1000)
                + P.fieldVarint(5, 0) + P.fieldVarint(6, 0)
            desc = P.fieldBytes(3, settings)
        }
        return P.fieldVarint(1, 1) + P.fieldVarint(2, 1)
            + desc
            + P.fieldBytes(6, Data(clientName.utf8))
            + P.fieldVarint(8, 0)
            + audioTiers
            + P.fieldVarint(13, timestampNs)
            + P.fieldVarint(14, 2) + P.fieldVarint(16, 0) + P.fieldVarint(18, 1)
    }

    /// Apple's audio tier list (field 9 entries), including the HP 75M/100M tiers.
    static let audioTiers: Data = {
        let tiers: [(UInt64, UInt64, UInt64?)] = [
            (0, 40_000_000, 12288), (0, 6_000_000, 131072), (4074, 0, 16384), (16, 4100, nil),
            (0, 75_000_000, 524288), (0, 20_000_000, 98304), (4, 6500, nil), (0, 60_000_000, 262144),
            (1, 299, nil), (0, 100_000_000, 1_048_576),
        ]
        var out = Data()
        for (f1, f2, f3) in tiers {
            var body = Data([0x08]) + Proto.varint(f1) + Data([0x10]) + Proto.varint(f2)
            if let f3 { body += Data([0x18]) + Proto.varint(f3) }
            out += Data([0x4A]) + Proto.varint(UInt64(body.count)) + body
        }
        return out
    }()

    static func remoteEndpointInfo() -> Data {
        var sys = utsname()
        uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        func str(_ tag: UInt8, _ s: String) -> Data {
            let b = Data(s.utf8.prefix(127))
            return Data([tag, UInt8(b.count)]) + b
        }
        return Data([0x08, 0x00, 0x10, 0x01])
            + str(0x1A, model.isEmpty ? "iPad" : model)
            + str(0x22, "1.0.0")
            + str(0x2A, UIDevice.current.systemVersion)
    }

    static func plist(mode: Int, blob: Data) -> Data {
        let dict: [String: Any] = [
            "avcMediaStreamOptionRemoteEndpointInfo": remoteEndpointInfo(),
            "avcMediaStreamNegotiatorMode": mode,
            "avcMediaStreamNegotiatorMediaBlob": Zlib.compress(blob),
            "avcMediaStreamOptionCallID": UUID().uuidString.uppercased(),
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)) ?? Data()
    }
}

/// 46-byte SRTP key blobs (32-byte master key || 14-byte salt) for each direction.
struct MediaKeys {
    var audioViewerToServer = Crypto.random(46)
    var audioServerToViewer = Crypto.random(46)
    var videoViewerToServer = Crypto.random(46)
    var videoServerToViewer = Crypto.random(46)
}

extension RFB {
    /// 0x1c MediaStreamOptions offer.
    static func mediaStreamOptions(offer: MediaOffer, keys: MediaKeys, includeCursorInVideo: Bool = false) -> Data {
        let a = offer.audioPlist, v = offer.videoPlist
        let size = a.count + v.count + 0xD8
        var w = ByteWriter(capacity: size + 4)
        w.u8(0x1C); w.u8(0)
        w.u16(UInt16(size))
        w.u16(3)                                  // message version
        // Flags: bit0 60 fps stream 1, bit1 60 fps stream 2, bit2 don't bake the cursor into the video.
        // Written big-endian: that's what makes the host honour bit 2 in practice.
        w.u32(includeCursorInVideo ? 3 : 7)
        w.u16(UInt16(a.count))
        w.u16(UInt16(v.count))
        w.u16(0)                                  // second video stream offer length
        w.u32(0)                                  // reserved
        w.bytes(withUnsafeBytes(of: UUID().uuid) { Data($0) })   // session / CallID
        w.bytes(keys.audioViewerToServer)
        w.bytes(keys.audioServerToViewer)
        w.bytes(a)
        w.bytes(keys.videoViewerToServer)
        w.bytes(keys.videoServerToViewer)
        w.bytes(v)
        return w.data
    }

    /// The 0x1c answer arrives inside a FramebufferUpdate as an embedded binary plist.
    /// Returns (canvasWidth, canvasHeight, tiles) or nil when absent / degenerate.
    static func canvasFromAnswer(_ msg: Data) -> (Int, Int, Int)? {
        let marker = Data("bplist".utf8)
        var from = 0
        while let idx = msg.firstIndex(of: marker, from: from) {
            from = idx + 6
            guard let dict = parseEmbeddedPlist(msg, at: idx),
                  let blob = dict["avcMediaStreamNegotiatorMediaBlob"] as? Data,
                  let dec = Zlib.decompress(blob) else { continue }
            var cw = 0, ch = 0, ct = 0
            Proto.walk(dec) { field, wt, _, bytes in
                guard field == 5, wt == 2, let bytes else { return }
                Proto.walk(bytes) { f, swt, v, _ in
                    guard swt == 0 else { return }
                    if f == 4 { cw = Int(v) } else if f == 5 { ch = Int(v) } else if f == 6 { ct = Int(v) }
                }
            }
            if cw > 0, ch > 0 { return (cw, ch, max(ct, 1)) }
        }
        return nil
    }

    /// A binary plist ends with a 32-byte trailer whose position we don't know up front,
    /// so try successive end offsets (answers are a few KB).
    private static func parseEmbeddedPlist(_ msg: Data, at idx: Int) -> [String: Any]? {
        let maxEnd = msg.count
        var end = idx + 40
        while end <= maxEnd {
            // The trailer starts with 6 unused zero bytes — a cheap filter before a real parse.
            var trailerOK = true
            for i in (end - 32) ..< (end - 26) where msg.u8(at: i) != 0 { trailerOK = false; break }
            if trailerOK, let obj = try? PropertyListSerialization.propertyList(from: msg.sub(idx, end - idx), options: [], format: nil),
               let dict = obj as? [String: Any] {
                return dict
            }
            end += 1
        }
        return nil
    }
}
