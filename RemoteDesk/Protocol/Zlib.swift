import Compression
import Foundation

/// zlib-framed deflate on top of Apple's Compression framework (which speaks raw deflate).
enum Zlib {
    /// Full zlib stream: 2-byte header + raw deflate + Adler-32.
    static func compress(_ input: Data) -> Data {
        let cap = input.count + input.count / 10 + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        var result = Data([0x78, 0x9C])
        result.append(out.prefix(n))
        var w = ByteWriter()
        w.u32(adler32(input))
        result.append(w.data)
        return result
    }

    /// Inflates a zlib stream. Tolerates Apple's Z_SYNC_FLUSH framing (no final block / no Adler trailer).
    static func decompress(_ input: Data, expectedSize: Int? = nil) -> Data? {
        guard input.count >= 2 else { return input.isEmpty ? Data() : nil }
        // Skip the zlib header if present (CMF 0x78 is the only value Apple emits).
        let raw = (input.u8(at: 0) & 0x0F) == 8 && (UInt16(input.u8(at: 0)) << 8 | UInt16(input.u8(at: 1))) % 31 == 0
            ? input.sub(from: 2) : input
        return inflateRaw(raw, sizeHint: expectedSize ?? max(4096, raw.count * 4))
    }

    private static func inflateRaw(_ src: Data, sizeHint: Int) -> Data? {
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(streamPtr) }

        let chunk = max(4096, min(sizeHint, 1 << 22))
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { dst.deallocate() }
        var output = Data()

        return src.withUnsafeBytes { (srcBuf: UnsafeRawBufferPointer) -> Data? in
            guard let base = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return Data() }
            streamPtr.pointee.src_ptr = base
            streamPtr.pointee.src_size = src.count
            // First pass without FINALIZE (sync-flushed streams have no final block),
            // then one FINALIZE pass to flush anything the decoder held back.
            for finalize in [false, true] {
                while true {
                    streamPtr.pointee.dst_ptr = dst
                    streamPtr.pointee.dst_size = chunk
                    let flags = finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    let status = compression_stream_process(streamPtr, flags)
                    let produced = chunk - streamPtr.pointee.dst_size
                    if produced > 0 { output.append(dst, count: produced) }
                    if status == COMPRESSION_STATUS_ERROR { return output.isEmpty ? nil : output }
                    if status == COMPRESSION_STATUS_END { return output }
                    if produced == 0 { break }   // no progress: input exhausted for this pass
                }
            }
            return output
        }
    }

    static func adler32(_ d: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        let mod: UInt32 = 65521
        d.withUnsafeBytes { buf in
            var i = 0
            let n = buf.count
            while i < n {
                let end = min(i + 5552, n)
                while i < end {
                    a += UInt32(buf[i])
                    b += a
                    i += 1
                }
                a %= mod
                b %= mod
            }
        }
        return b << 16 | a
    }
}
