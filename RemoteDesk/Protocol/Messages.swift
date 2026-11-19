import Foundation

/// Client→server message builders for Apple's RFB 003.889 dialect.
enum RFB {
    static let protocolVersion = Data("RFB 003.889\n".utf8)

    /// Encodings advertised by Screen Sharing.app in High Performance mode.
    static let hpEncodings: [Int32] = [
        1010, 1011, 1002, 6, 16, 1104, 1100, -223, 1101, 1105, 1107, 1109, 1110,
    ]

    // Server→client encodings we handle on the control channel.
    enum Encoding {
        static let mediaBlob: Int32 = 1010        // 0x3f2
        static let mvs: Int32 = 1011              // 0x3f3
        static let rekey: Int32 = 1103            // 0x44f
        static let cursor: Int32 = 1104           // 0x450
        static let displayLayout: Int32 = 1105    // 0x451
        static let sizedSkippable: Set<Int32> = [1010, 1011, 1002, 1107, 1109, 1110, 0x3F2, 0x3F3, 0x3EA, 0x453, 0x455, 0x456]
    }

    // Apple's pointer mask: bit0 = left, bit1 = right, bit2 = middle, bits 3/4 = wheel.
    enum Button {
        static let left: UInt8 = 1 << 0
        static let right: UInt8 = 1 << 1
        static let middle: UInt8 = 1 << 2
        static let scrollUp: UInt8 = 1 << 3
        static let scrollDown: UInt8 = 1 << 4
        static let scrollLeft: UInt8 = 1 << 5
        static let scrollRight: UInt8 = 1 << 6
    }

    // MARK: Cleartext prelude

    /// 0x21 ViewerInfo with Screen Sharing.app's command mask.
    static func viewerInfo() -> Data {
        var mask = [UInt8](repeating: 0, count: 32)
        mask[0] = 0xB0; mask[2] = 0x0C; mask[3] = 0x03; mask[4] = 0x90; mask[10] = 0x40
        var w = ByteWriter()
        w.u8(0x21); w.u8(0)
        w.u16(0x3E)                 // bytes after this field
        w.u16(1)                    // message version
        w.u32(2)                    // viewer app id
        w.u32(6); w.u32(1); w.u32(0)    // viewer app version
        w.u32(15); w.u32(3); w.u32(0)   // advertised macOS version (widest host compatibility)
        w.bytes(mask)
        return w.data
    }

    /// 12-byte 0x12 follow-up Screen Sharing.app sends right after ViewerInfo.
    static let encryptionFollowUp = Data([0x12, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01])

    /// 0x12 SetEncryption(command = 2) — sent cleartext once the rekey has been processed.
    static let postEncryptionToggle = Data([0x12, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00])

    static func setEncodings(_ list: [Int32] = hpEncodings) -> Data {
        var w = ByteWriter()
        w.u8(0x02); w.u8(0); w.u16(UInt16(list.count))
        for e in list { w.i32(e) }
        return w.data
    }

    /// 0x1d SetDisplayConfiguration: one virtual display, dynamic-resolution descriptor.
    /// `width`/`height` are logical points; `scale` is the backing:point ratio (2 = Retina).
    static func setDisplayConfiguration(width: Int, height: Int, scale: Double,
                                        name: String = "TapVNC Virtual Display",
                                        modeCount: Int = 5) -> Data {
        let diSize = 0x9C + 28 * modeCount
        var di = [UInt8](repeating: 0, count: diSize)
        func put16(_ off: Int, _ v: UInt16) { di[off] = UInt8(v >> 8); di[off + 1] = UInt8(v & 0xFF) }
        func put32(_ off: Int, _ v: UInt32) { for i in 0 ..< 4 { di[off + i] = UInt8((v >> (24 - 8 * UInt32(i))) & 0xFF) } }
        func put64(_ off: Int, _ v: UInt64) { put32(off, UInt32(v >> 32)); put32(off + 4, UInt32(v & 0xFFFF_FFFF)) }

        put16(0x00, UInt16(diSize))
        let nameBytes = Array(name.utf8.prefix(119))
        for (i, b) in nameBytes.enumerated() { di[0x02 + i] = b }
        put32(0x7A, 1)                                   // display_flags: dynamic resolution
        put32(0x7E, 4)                                   // display_type: virtual display
        put32(0x82, Float(369.4545593261719).bitPattern) // physical mm (from native capture)
        put32(0x86, Float(207.81817626953125).bitPattern)
        put32(0x8A, 3840)                                // max backing width
        put32(0x8E, 2160)                                // max backing height
        put16(0x92, 0)                                   // current mode index
        put16(0x94, 0)                                   // preferred mode index
        put32(0x96, 7)                                   // rotations/reserved — native sends 7
        put16(0x9A, UInt16(modeCount))

        // Native template (backing w, h, scaled w, h), scaled to the requested logical size.
        let template: [(Double, Double)] = [(1920, 1080), (1440, 900), (1920, 1080), (1440, 810), (1312, 848)]
        let sx = Double(width) / 1920.0, sy = Double(height) / 1080.0
        for i in 0 ..< modeCount {
            let t = template[i % template.count]
            let msw = Int(t.0 * sx + 0.5), msh = Int(t.1 * sy + 0.5)
            let mw = Int(Double(msw) * scale + 0.5), mh = Int(Double(msh) * scale + 0.5)
            let m = 0x9C + 28 * i
            put32(m + 0x00, UInt32(mw)); put32(m + 0x04, UInt32(mh))
            put32(m + 0x08, UInt32(msw)); put32(m + 0x0C, UInt32(msh))
            put64(m + 0x10, Double(60).bitPattern)
            put32(m + 0x18, 0)
        }

        var w = ByteWriter(capacity: diSize + 12)
        w.u8(0x1D); w.u8(0)
        w.u16(UInt16(8 + diSize))   // bytes after this field
        w.u16(1)                    // version
        w.u16(1)                    // display count
        w.u32(0)                    // flags
        w.bytes(di)
        return w.data
    }

    // MARK: Steady state

    static func framebufferUpdateRequest(incremental: Bool, x: UInt16 = 0, y: UInt16 = 0,
                                         w: UInt16 = 0xFFFF, h: UInt16 = 0xFFFF) -> Data {
        var b = ByteWriter()
        b.u8(0x03); b.u8(incremental ? 1 : 0)
        b.u16(x); b.u16(y); b.u16(w); b.u16(h)
        return b.data
    }

    static func keyEvent(keysym: UInt32, down: Bool) -> Data {
        var w = ByteWriter()
        w.u8(0x04); w.u8(down ? 1 : 0); w.u16(0); w.u32(keysym)
        return w.data
    }

    /// 0x10 EncryptedInputEvent wrapping a pointer event, AES-ECB under the record-layer content key.
    /// Plaintext: 10 zero bytes, 0xFF sentinel, button mask, u16 x, u16 y (canvas pixels).
    static func encryptedPointer(contentKey: Data, buttons: UInt8, x: Int, y: Int) -> Data? {
        var p = ByteWriter()
        p.zeros(10); p.u8(0xFF); p.u8(buttons)
        p.u16(UInt16(clamping: x)); p.u16(UInt16(clamping: y))
        guard let ct = try? Crypto.aesECB(encrypt: true, key: contentKey, p.data) else { return nil }
        return Data([0x10, 0x00]) + ct
    }

    /// 0x15 AutoPasteboard: mode 1 = start monitoring the Mac's pasteboard.
    static let autoPasteboardOn = Data([0x15, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])

    /// 0x0b clipboard fetch (full data).
    static let clipboardFetch = Data([0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

    /// 0x1f rich clipboard send carrying one UTF-8 text item (lands as public.utf8-plain-text).
    static func clipboardSend(text: String) -> Data {
        let textBytes = Data(text.utf8)
        let uti = Data("public.utf8-plain-text".utf8)
        var inner = ByteWriter()
        inner.u32(1)
        inner.u32(UInt32(uti.count)); inner.bytes(uti)
        inner.u32(0)    // reserved
        inner.u32(0)    // alias count
        inner.u32(UInt32(textBytes.count)); inner.bytes(textBytes)
        let compressed = Zlib.compress(inner.data)
        var w = ByteWriter()
        w.u8(0x1F); w.u8(0); w.u8(0); w.u8(0)
        w.u32(0)
        w.u32(UInt32(inner.data.count))
        w.u32(UInt32(compressed.count))
        w.bytes(compressed)
        return w.data
    }

    /// Parses an inbound 0x1f archive and returns the first text flavor.
    static func clipboardText(fromSend msg: Data) -> String? {
        guard msg.count >= 16, msg.u8(at: 0) == 0x1F else { return nil }
        let uncompressed = Int(msg.u32(at: 8))
        let compressedSize = Int(msg.u32(at: 12))
        guard msg.count >= 16 + compressedSize, uncompressed > 0,
              let inner = Zlib.decompress(msg.sub(16, compressedSize), expectedSize: uncompressed)
        else { return nil }
        var r = ByteReader(inner)
        guard let count = try? r.u32() else { return nil }
        var fallback: String?
        for _ in 0 ..< count {
            guard let utiLen = try? r.u32(), let utiData = try? r.bytes(Int(utiLen)),
                  (try? r.u32()) != nil, let aliasCount = try? r.u32() else { return fallback }
            for _ in 0 ..< aliasCount {
                guard let n = try? r.u32(), (try? r.skip(Int(n))) != nil,
                      let v = try? r.u32(), (try? r.skip(Int(v))) != nil else { return fallback }
            }
            guard let dataLen = try? r.u32(), let data = try? r.bytes(Int(dataLen)) else { return fallback }
            let uti = String(decoding: utiData, as: UTF8.self)
            if uti == "public.utf8-plain-text" { return String(decoding: data, as: UTF8.self) }
            if fallback == nil, uti.hasPrefix("public."), uti.contains("text") {
                fallback = uti.contains("utf16")
                    ? String(data: data, encoding: uti.contains("external") ? .utf16BigEndian : .utf16LittleEndian)
                    : String(decoding: data, as: UTF8.self)
            }
        }
        return fallback
    }
}
