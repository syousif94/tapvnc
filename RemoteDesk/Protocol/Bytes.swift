import Foundation

// Big-endian byte helpers used throughout the wire code.

struct ByteWriter {
    private(set) var data = Data()

    init(capacity: Int = 64) { data.reserveCapacity(capacity) }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
    mutating func u16le(_ v: UInt16) { data.append(UInt8(v & 0xFF)); data.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) {
        data.append(UInt8((v >> 24) & 0xFF)); data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF)); data.append(UInt8(v & 0xFF))
    }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(v & 0xFFFF_FFFF)) }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func f64(_ v: Double) { u64(v.bitPattern) }
    mutating func bytes(_ d: Data) { data.append(d) }
    mutating func bytes(_ a: [UInt8]) { data.append(contentsOf: a) }
    mutating func zeros(_ n: Int) { if n > 0 { data.append(Data(count: n)) } }
}

extension Data {
    /// Zero-based subscript helpers. Always call on data whose startIndex may not be 0 via `base`.
    @inline(__always) func u8(at i: Int) -> UInt8 { self[startIndex + i] }

    func u16(at i: Int) -> UInt16 {
        let b = startIndex + i
        return UInt16(self[b]) << 8 | UInt16(self[b + 1])
    }

    func u32(at i: Int) -> UInt32 {
        let b = startIndex + i
        return UInt32(self[b]) << 24 | UInt32(self[b + 1]) << 16 | UInt32(self[b + 2]) << 8 | UInt32(self[b + 3])
    }

    func i32(at i: Int) -> Int32 { Int32(bitPattern: u32(at: i)) }

    func u64(at i: Int) -> UInt64 { UInt64(u32(at: i)) << 32 | UInt64(u32(at: i + 4)) }

    /// Zero-based slice that is re-based to start at index 0.
    func sub(_ from: Int, _ length: Int) -> Data {
        let s = startIndex + from
        return Data(self[s ..< s + length])
    }

    func sub(from: Int) -> Data { Data(self[(startIndex + from)...]) }

    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        var out = Data(capacity: hex.count / 2)
        var it = hex.makeIterator()
        while let a = it.next() {
            guard let b = it.next(), let v = UInt8(String([a, b]), radix: 16) else { return nil }
            out.append(v)
        }
        self = out
    }

    /// Index of `needle` at or after zero-based `from`, as a zero-based offset.
    func firstIndex(of needle: Data, from: Int = 0) -> Int? {
        guard !needle.isEmpty, count >= needle.count else { return nil }
        let r = self.range(of: needle, options: [], in: (startIndex + from) ..< endIndex)
        return r.map { $0.lowerBound - startIndex }
    }
}

/// Sequential big-endian reader over a zero-based copy of the data.
struct ByteReader {
    let data: Data
    private(set) var pos = 0

    init(_ d: Data) { data = Data(d) }

    var remaining: Int { data.count - pos }

    enum ReadError: Error { case short }

    mutating func u8() throws -> UInt8 { try need(1); defer { pos += 1 }; return data.u8(at: pos) }
    mutating func u16() throws -> UInt16 { try need(2); defer { pos += 2 }; return data.u16(at: pos) }
    mutating func u32() throws -> UInt32 { try need(4); defer { pos += 4 }; return data.u32(at: pos) }
    mutating func u64() throws -> UInt64 { try need(8); defer { pos += 8 }; return data.u64(at: pos) }
    mutating func bytes(_ n: Int) throws -> Data { try need(n); defer { pos += n }; return data.sub(pos, n) }
    mutating func skip(_ n: Int) throws { try need(n); pos += n }

    private func need(_ n: Int) throws { if n < 0 || pos + n > data.count { throw ReadError.short } }
}

/// Minimal protobuf (wire format) helpers for the AVConference offer blobs.
enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v > 0x7F {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    static func fieldVarint(_ field: UInt64, _ value: UInt64) -> Data {
        varint(field << 3) + varint(value)
    }

    static func fieldBytes(_ field: UInt64, _ value: Data) -> Data {
        varint(field << 3 | 2) + varint(UInt64(value.count)) + value
    }

    /// Returns (value, newPos) or nil if truncated.
    static func readVarint(_ d: Data, _ pos: Int) -> (UInt64, Int)? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var p = pos
        while p < d.count {
            let b = d.u8(at: p)
            p += 1
            if shift < 64 { value |= UInt64(b & 0x7F) << shift }
            shift += 7
            if b & 0x80 == 0 { return (value, p) }
        }
        return nil
    }

    /// Walks top-level fields, calling `visit(fieldNumber, wireType, varintValue, lengthDelimitedBytes)`.
    static func walk(_ d: Data, _ visit: (UInt64, UInt64, UInt64, Data?) -> Void) {
        var pos = 0
        while pos < d.count {
            guard let (tag, p1) = readVarint(d, pos) else { return }
            pos = p1
            let field = tag >> 3, wt = tag & 7
            switch wt {
            case 0:
                guard let (v, p2) = readVarint(d, pos) else { return }
                pos = p2
                visit(field, wt, v, nil)
            case 2:
                guard let (len, p2) = readVarint(d, pos), p2 + Int(len) <= d.count else { return }
                visit(field, wt, 0, d.sub(p2, Int(len)))
                pos = p2 + Int(len)
            case 1: pos += 8
            case 5: pos += 4
            default: return
            }
        }
    }
}
