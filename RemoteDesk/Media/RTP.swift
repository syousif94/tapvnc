import Foundation

// MARK: - RTCP feedback (receiver side only)

enum RTCP {
    static func emptyRR(sender: UInt32) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8(201); w.u16(1); w.u32(sender)
        return w.data
    }

    /// Receiver report with one block per source (extended highest sequence only).
    static func receiverReport(sender: UInt32, sources: [(ssrc: UInt32, roc: UInt32, maxSeq: UInt16)]) -> Data {
        guard !sources.isEmpty else { return emptyRR(sender: sender) }
        let blocks = Array(sources.prefix(31))
        var w = ByteWriter()
        w.u8(0x80 | UInt8(blocks.count)); w.u8(201); w.u16(UInt16(1 + blocks.count * 6)); w.u32(sender)
        for b in blocks {
            w.u32(b.ssrc)
            w.u32(0)                                              // fraction / cumulative lost
            w.u32((b.roc & 0xFFFF) << 16 | UInt32(b.maxSeq))      // extended highest seq
            w.u32(0)                                              // jitter
            w.u32(0); w.u32(0)                                    // LSR / DLSR
        }
        return w.data
    }

    /// Empty sender report so AVConference treats us as a live peer.
    static func emptySR(sender: UInt32) -> Data {
        let now = Date().timeIntervalSince1970
        let ntpSec = UInt32(truncatingIfNeeded: Int64(now) + 2_208_988_800)
        let ntpFrac = UInt32(truncatingIfNeeded: Int64((now - floor(now)) * 4_294_967_296))
        var w = ByteWriter()
        w.u8(0x80); w.u8(200); w.u16(6)
        w.u32(sender); w.u32(ntpSec); w.u32(ntpFrac)
        w.u32(UInt32(truncatingIfNeeded: Int64(now * 90000)))
        w.u32(0); w.u32(0)
        return w.data
    }

    /// RR + AVPF FIR + PLI + legacy FIR (PT 192): screensharingd answers the legacy form most reliably.
    static func keyframeRequest(sender: UInt32, target: UInt32, seqNr: UInt8) -> Data {
        var w = ByteWriter()
        // FIR (RFC 5104)
        w.u8(0x80 | 4); w.u8(206); w.u16(4); w.u32(sender); w.u32(0); w.u32(target); w.u8(seqNr); w.zeros(3)
        // PLI
        w.u8(0x80 | 1); w.u8(206); w.u16(2); w.u32(sender); w.u32(target)
        // Legacy FIR (RFC 2032)
        w.u8(0x80); w.u8(192); w.u16(1); w.u32(target)
        return emptyRR(sender: sender) + w.data
    }
}

// MARK: - HEVC RTP depacketization (Apple's RFC 7798 variant)

enum HEVC {
    static let vps: UInt8 = 32, sps: UInt8 = 33, pps: UInt8 = 34
    static let aggregation: UInt8 = 48, fragmentation: UInt8 = 49

    @inline(__always) static func type(_ nalu: Data) -> UInt8 { (nalu.u8(at: 0) >> 1) & 0x3F }
    static func isIRAP(_ t: UInt8) -> Bool { (16 ... 23).contains(t) }

    /// Reassembles one access unit (all RTP payloads sharing a timestamp, in sequence order).
    /// Apple carries a 2-byte DONL on every structure: after the header for single NALs and APs
    /// (with no per-unit DOND inside APs), and inside every FU fragment after the FU header.
    static func reassemble(_ payloads: [Data]) -> [Data] {
        var out: [Data] = []
        var fu = Data()
        var fuActive = false
        for pay in payloads {
            guard pay.count >= 2 else { continue }
            let t = (pay.u8(at: 0) >> 1) & 0x3F
            switch t {
            case aggregation:
                var pos = 4
                while pos + 2 <= pay.count {
                    let size = Int(pay.u16(at: pos))
                    pos += 2
                    guard size > 0, pos + size <= pay.count else { break }
                    out.append(pay.sub(pos, size))
                    pos += size
                }
            case fragmentation:
                guard pay.count >= 6 else { continue }
                let fuHdr = pay.u8(at: 2)
                let start = fuHdr & 0x80 != 0, end = fuHdr & 0x40 != 0
                if start {
                    let h0 = (pay.u8(at: 0) & 0x81) | ((fuHdr & 0x3F) << 1)
                    fu = Data([h0, pay.u8(at: 1)]) + pay.sub(from: 5)
                    fuActive = true
                } else if fuActive {
                    fu.append(pay.sub(from: 5))
                }
                if end && fuActive {
                    out.append(fu)
                    fuActive = false
                }
            default:
                guard pay.count >= 4 else { continue }
                out.append(pay.sub(0, 2) + pay.sub(from: 4))
            }
        }
        return out
    }

    /// pps_pic_parameter_set_id: the first ue(v) of the PPS RBSP.
    static func ppsID(_ nalu: Data) -> Int {
        var rbsp = [UInt8]()
        var zeros = 0
        for b in nalu.dropFirst(2).prefix(16) {
            if zeros >= 2 && b == 0x03 { zeros = 0; continue }
            zeros = b == 0 ? zeros + 1 : 0
            rbsp.append(b)
        }
        var bit = 0
        func read() -> Int {
            guard bit / 8 < rbsp.count else { return 0 }
            let v = Int(rbsp[bit / 8] >> (7 - UInt8(bit % 8))) & 1
            bit += 1
            return v
        }
        var leading = 0
        while read() == 0 && leading < 32 { leading += 1 }
        var value = 0
        for _ in 0 ..< leading { value = value << 1 | read() }
        return (1 << leading) - 1 + value
    }
}
