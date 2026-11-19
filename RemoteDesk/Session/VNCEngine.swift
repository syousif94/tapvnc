import BigInt
import CommonCrypto
import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import zlib

enum VNCError: Error, LocalizedError {
    case unsupportedVersion(String)
    case refused(String)
    case authUnsupported([UInt8])
    case usernameRequired
    case authFailed(String?)
    case protocolViolation(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let v): "The server speaks an unsupported protocol (\(v))."
        case .refused(let r): "The server refused the connection: \(r)"
        case .authUnsupported(let t): "The server doesn't offer a supported sign-in method (security types \(t))."
        case .usernameRequired: "This Mac needs a macOS username to sign in. Add one in the host settings."
        case .authFailed(let r): r.map { "Sign-in failed: \($0)" } ?? "Wrong username or password."
        case .protocolViolation(let s): "Unexpected reply from the server (\(s))."
        }
    }
}

/// Standard RFB 3.3–3.8 client (works with macOS Screen Sharing, RealVNC, TigerVNC, x11vnc, …).
/// Auth: None, VNC password (DES) and Apple's Diffie-Hellman macOS-account sign-in (type 30).
/// Encodings: Raw, CopyRect, ZRLE, plus Cursor and DesktopSize pseudo-encodings.
final class VNCEngine: @unchecked Sendable {
    struct Config {
        var host: String
        var port: UInt16
        var username: String
        var password: String
    }

    // Callbacks (always invoked on the main queue)
    var onCanvas: ((CGSize) -> Void)?
    var onCursor: ((RemoteCursor?) -> Void)?
    var onClipboard: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    var onDisconnect: ((Error?) -> Void)?

    let frames: FrameStore
    private let config: Config
    private var tcp: TCPSocket?
    private let sendQueue = DispatchQueue(label: "remotedesk.vnc.send", qos: .userInteractive)
    private var rxThread: Thread?
    private var running = false

    // Framebuffer (rx thread only), 32-bit BGRX little-endian.
    private var fbWidth = 0
    private var fbHeight = 0
    private var fb: [UInt8] = []
    private var pool: CVPixelBufferPool?
    private var zrle: InflateStream?
    private var zrleOut: [UInt8] = []

    // Input state
    private let inputLock = NSLock()
    private var buttons: UInt8 = 0
    private var pointer = CGPoint.zero

    // Stats (rx thread)
    private var updatesSinceStats = 0
    private var bytesSinceStats = 0
    private var lastStatsTime = Date()

    private enum Encoding {
        static let raw: Int32 = 0
        static let copyRect: Int32 = 1
        static let zrle: Int32 = 16
        static let desktopSize: Int32 = -223
        static let cursor: Int32 = -239
    }

    // Standard RFB pointer mask.
    private enum Button {
        static let left: UInt8 = 1 << 0
        static let middle: UInt8 = 1 << 1
        static let right: UInt8 = 1 << 2
        static let scrollUp: UInt8 = 1 << 3
        static let scrollDown: UInt8 = 1 << 4
        static let scrollLeft: UInt8 = 1 << 5
        static let scrollRight: UInt8 = 1 << 6
    }

    init(config: Config, frames: FrameStore) {
        self.config = config
        self.frames = frames
    }

    // MARK: - Lifecycle

    /// Blocking: connects, authenticates and requests the first frame. Call off the main thread.
    func start() throws {
        running = true
        let address = try Net.resolveIPv4(config.host)
        let socket = try TCPSocket(address: address, port: config.port, label: "\(config.host):\(config.port)")
        tcp = socket
        do {
            try handshake(socket)
        } catch {
            stop()
            throw error
        }
        let t = Thread { [weak self] in self?.receiveLoop(socket) }
        t.name = "remotedesk.vnc.rx"
        t.qualityOfService = .userInteractive
        rxThread = t
        t.start()
    }

    func stop() {
        running = false
        tcp?.close()
        tcp = nil
        rxThread = nil
    }

    // MARK: - Handshake

    private func handshake(_ s: TCPSocket) throws {
        // ProtocolVersion: "RFB xxx.yyy\n". Apple servers announce 003.889; we answer with plain 3.8.
        let banner = String(decoding: try s.recvExact(12), as: UTF8.self)
        guard banner.hasPrefix("RFB "), let major = Int(banner.dropFirst(4).prefix(3)),
              let minor = Int(banner.dropFirst(8).prefix(3)), major == 3
        else { throw VNCError.unsupportedVersion(banner.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let version = minor >= 8 ? 8 : (minor == 7 ? 7 : 3)
        try s.send(Data("RFB 003.00\(version)\n".utf8))

        // Security type
        let type: UInt8
        if version >= 7 {
            let count = Int(try s.recvExact(1).u8(at: 0))
            if count == 0 { throw VNCError.refused(try readReason(s)) }
            let offered = [UInt8](try s.recvExact(count))
            type = try chooseSecurity(offered)
            try s.send(Data([type]))
        } else {
            let t = try s.recvExact(4).u32(at: 0)
            if t == 0 { throw VNCError.refused(try readReason(s)) }
            guard t == 1 || t == 2 else { throw VNCError.authUnsupported([UInt8(clamping: t)]) }
            type = UInt8(t)
        }

        switch type {
        case 2: try vncAuth(s)
        case 30: try appleAuth(s)
        default: break
        }

        // SecurityResult (3.8 always; older versions skip it for None).
        if version >= 8 || type != 1 {
            if try s.recvExact(4).u32(at: 0) != 0 {
                throw VNCError.authFailed(version >= 8 ? try? readReason(s) : nil)
            }
        }

        // ClientInit (shared) → ServerInit
        try s.send(Data([1]))
        let si = try s.recvExact(24)
        let width = Int(si.u16(at: 0)), height = Int(si.u16(at: 2))
        _ = try s.recvExact(Int(si.u32(at: 20)))   // desktop name

        resizeFramebuffer(width: width, height: height)
        inputLock.lock(); pointer = CGPoint(x: width / 2, y: height / 2); inputLock.unlock()
        try s.send(setPixelFormat())
        try s.send(setEncodings([Encoding.zrle, Encoding.copyRect, Encoding.raw, Encoding.cursor, Encoding.desktopSize]))
        try s.send(RFB.framebufferUpdateRequest(incremental: false, w: UInt16(clamping: width), h: UInt16(clamping: height)))
    }

    private func chooseSecurity(_ offered: [UInt8]) throws -> UInt8 {
        let hasUser = !config.username.isEmpty
        if hasUser, offered.contains(30) { return 30 }
        if offered.contains(2) { return 2 }
        if offered.contains(1) { return 1 }
        if offered.contains(30) { throw VNCError.usernameRequired }
        throw VNCError.authUnsupported(offered)
    }

    private func readReason(_ s: TCPSocket) throws -> String {
        let n = Int(try s.recvExact(4).u32(at: 0))
        return String(decoding: try s.recvExact(min(n, 4096)), as: UTF8.self)
    }

    /// Type 2: DES-encrypt the 16-byte challenge with the (bit-reversed) password as key.
    private func vncAuth(_ s: TCPSocket) throws {
        let challenge = try s.recvExact(16)
        var key = [UInt8](repeating: 0, count: 8)
        for (i, b) in Array(config.password.utf8.prefix(8)).enumerated() {
            var r: UInt8 = 0
            for bit in 0 ..< 8 where b & (1 << bit) != 0 { r |= 0x80 >> bit }
            key[i] = r
        }
        try s.send(try Self.desECB(key: Data(key), challenge))
    }

    /// Type 30 (Apple Remote Desktop): Diffie-Hellman → MD5 key → AES-128-ECB(username ‖ password).
    private func appleAuth(_ s: TCPSocket) throws {
        let header = try s.recvExact(4)
        let generator = BigUInt(header.u16(at: 0))
        let keyLength = Int(header.u16(at: 2))
        guard keyLength > 0, keyLength <= 1024 else { throw VNCError.protocolViolation("DH key length \(keyLength)") }
        let prime = BigUInt(try s.recvExact(keyLength))
        let peer = BigUInt(try s.recvExact(keyLength))
        guard prime > 1 else { throw VNCError.protocolViolation("DH prime") }

        let privateKey = BigUInt(Crypto.random(keyLength)) % prime
        let publicKey = generator.power(privateKey, modulus: prime)
        let shared = peer.power(privateKey, modulus: prime)
        let aesKey = Data(Insecure.MD5.hash(data: SRP.pad(shared, keyLength)))

        // 64-byte NUL-terminated fields, padded with random bytes.
        var creds = [UInt8](Crypto.random(128))
        let user = Array(config.username.utf8.prefix(63))
        let pass = Array(config.password.utf8.prefix(63))
        creds.replaceSubrange(0 ..< user.count, with: user); creds[user.count] = 0
        creds.replaceSubrange(64 ..< 64 + pass.count, with: pass); creds[64 + pass.count] = 0

        let ciphertext = try Crypto.aesECB(encrypt: true, key: aesKey, Data(creds))
        try s.send(ciphertext + SRP.pad(publicKey, keyLength))
    }

    private static func desECB(key: Data, _ input: Data) throws -> Data {
        var out = Data(count: input.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                            k.baseAddress, kCCKeySizeDES, nil,
                            i.baseAddress, input.count, o.baseAddress, input.count, &moved)
                }
            }
        }
        guard Int(status) == kCCSuccess else { throw CryptoError.cryptor(Int32(status)) }
        return out
    }

    // MARK: - Client messages

    /// 32 bpp, depth 24, little-endian, true colour, R<<16 G<<8 B: bytes land as B,G,R,X (= BGRA).
    private func setPixelFormat() -> Data {
        var w = ByteWriter()
        w.u8(0x00); w.zeros(3)
        w.u8(32); w.u8(24); w.u8(0); w.u8(1)
        w.u16(255); w.u16(255); w.u16(255)
        w.u8(16); w.u8(8); w.u8(0)
        w.zeros(3)
        return w.data
    }

    private func setEncodings(_ list: [Int32]) -> Data { RFB.setEncodings(list) }

    private func send(_ data: Data) {
        sendQueue.async { [weak self] in
            guard let self, self.running, let tcp = self.tcp else { return }
            do { try tcp.send(data) } catch { self.fail(error) }
        }
    }

    private func fail(_ error: Error?) {
        guard running else { return }
        running = false
        DispatchQueue.main.async { self.onDisconnect?(error) }
    }

    // MARK: - Receive loop

    private func receiveLoop(_ s: TCPSocket) {
        while running {
            do {
                let type: UInt8
                do { type = try s.recvExact(1).u8(at: 0) } catch SocketError.timeout { continue }
                try handleMessage(type, s)
                reportStatsIfDue()
            } catch {
                fail(error)
                return
            }
        }
    }

    private func handleMessage(_ type: UInt8, _ s: TCPSocket) throws {
        switch type {
        case 0:
            try handleFramebufferUpdate(s)
        case 1:  // SetColourMapEntries (unused in true-colour mode)
            let h = try s.recvExact(5)
            _ = try s.recvExact(Int(h.u16(at: 3)) * 6)
        case 2:  // Bell
            break
        case 3:  // ServerCutText (Latin-1)
            let h = try s.recvExact(7)
            let text = try s.recvExact(Int(h.u32(at: 3)))
            if let str = String(data: text, encoding: .isoLatin1) {
                DispatchQueue.main.async { self.onClipboard?(str) }
            }
        default:
            throw VNCError.protocolViolation("message type \(type)")
        }
    }

    private func handleFramebufferUpdate(_ s: TCPSocket) throws {
        let count = Int(try s.recvExact(3).u16(at: 1))
        var drew = false
        var resized = false
        for _ in 0 ..< count {
            let r = try s.recvExact(12)
            let x = Int(r.u16(at: 0)), y = Int(r.u16(at: 2))
            let w = Int(r.u16(at: 4)), h = Int(r.u16(at: 6))
            let enc = r.i32(at: 8)
            switch enc {
            case Encoding.raw:
                let px = try recvCounted(s, w * h * 4)
                try checkRect(x, y, w, h)
                px.withUnsafeBytes { src in
                    for row in 0 ..< h {
                        let dst = ((y + row) * fbWidth + x) * 4
                        fb.withUnsafeMutableBytes { d in
                            (d.baseAddress! + dst).copyMemory(from: src.baseAddress! + row * w * 4, byteCount: w * 4)
                        }
                    }
                }
                drew = true
            case Encoding.copyRect:
                let src = try recvCounted(s, 4)
                let sx = Int(src.u16(at: 0)), sy = Int(src.u16(at: 2))
                try checkRect(x, y, w, h)
                try checkRect(sx, sy, w, h)
                copyRect(from: (sx, sy), to: (x, y), w: w, h: h)
                drew = true
            case Encoding.zrle:
                let len = Int(try recvCounted(s, 4).u32(at: 0))
                let data = try recvCounted(s, len)
                try checkRect(x, y, w, h)
                try decodeZRLE(data, x: x, y: y, w: w, h: h)
                drew = true
            case Encoding.cursor:
                let pixels = try recvCounted(s, w * h * 4)
                let mask = try recvCounted(s, (w + 7) / 8 * h)
                let cursor = makeCursor(pixels: pixels, mask: mask, hotX: x, hotY: y, w: w, h: h)
                DispatchQueue.main.async { self.onCursor?(cursor) }
            case Encoding.desktopSize:
                resizeFramebuffer(width: w, height: h)
                resized = true
            default:
                throw VNCError.protocolViolation("encoding \(enc)")
            }
        }
        if drew { publish() }
        updatesSinceStats += 1
        if resized {
            send(RFB.framebufferUpdateRequest(incremental: false, w: UInt16(clamping: fbWidth), h: UInt16(clamping: fbHeight)))
        } else {
            send(RFB.framebufferUpdateRequest(incremental: true, w: UInt16(clamping: fbWidth), h: UInt16(clamping: fbHeight)))
        }
    }

    private func recvCounted(_ s: TCPSocket, _ n: Int) throws -> Data {
        bytesSinceStats += n
        return n == 0 ? Data() : try s.recvExact(n)
    }

    private func checkRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        guard x + w <= fbWidth, y + h <= fbHeight else {
            throw VNCError.protocolViolation("rectangle outside framebuffer")
        }
    }

    private func copyRect(from src: (Int, Int), to dst: (Int, Int), w: Int, h: Int) {
        let rowBytes = w * 4
        let stride = fbWidth * 4
        fb.withUnsafeMutableBytes { b in
            let base = b.baseAddress!
            // Walk rows in the direction that keeps overlapping regions intact; memmove handles each row.
            let rows: [Int] = dst.1 > src.1 ? Array((0 ..< h).reversed()) : Array(0 ..< h)
            for row in rows {
                memmove(base + (dst.1 + row) * stride + dst.0 * 4,
                        base + (src.1 + row) * stride + src.0 * 4, rowBytes)
            }
        }
    }

    private func resizeFramebuffer(width: Int, height: Int) {
        fbWidth = width
        fbHeight = height
        fb = [UInt8](repeating: 0, count: width * height * 4)
        pool = nil
        let size = CGSize(width: width, height: height)
        frames.configure(canvas: size, tileCount: 1)
        DispatchQueue.main.async { self.onCanvas?(size) }
    }

    /// Copies the framebuffer into a fresh pixel buffer for the renderer.
    private func publish() {
        let w = fbWidth, h = fbHeight
        guard w > 0, h > 0 else { return }
        if pool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let buf = out else { return }
        CVPixelBufferLockBaseAddress(buf, [])
        if let dst = CVPixelBufferGetBaseAddress(buf) {
            let dstStride = CVPixelBufferGetBytesPerRow(buf)
            fb.withUnsafeBytes { src in
                for row in 0 ..< h {
                    (dst + row * dstStride).copyMemory(from: src.baseAddress! + row * w * 4, byteCount: w * 4)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        frames.publish(buf, tile: 0)
    }

    private func makeCursor(pixels: Data, mask: Data, hotX: Int, hotY: Int, w: Int, h: Int) -> RemoteCursor? {
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](pixels)
        let maskStride = (w + 7) / 8
        for py in 0 ..< h {
            for px in 0 ..< w {
                let visible = mask.u8(at: py * maskStride + px / 8) & (0x80 >> UInt8(px % 8)) != 0
                let i = (py * w + px) * 4
                if visible {
                    rgba[i + 3] = 255
                } else {
                    rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0; rgba[i + 3] = 0
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                                           | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return RemoteCursor(image: image, hotspot: CGPoint(x: hotX, y: hotY), size: CGSize(width: w, height: h))
    }

    // MARK: - ZRLE

    /// ZRLE: one zlib stream for the whole connection; each rectangle is 64×64 tiles of
    /// raw / solid / packed-palette / RLE / palette-RLE data using 3-byte CPIXELs (B, G, R).
    private func decodeZRLE(_ data: Data, x: Int, y: Int, w: Int, h: Int) throws {
        if zrle == nil { zrle = try InflateStream() }
        try zrle!.inflate(data, into: &zrleOut)
        let stride = fbWidth
        try zrleOut.withUnsafeBufferPointer { inBuf in
            try fb.withUnsafeMutableBufferPointer { fbBuf in
                let src = inBuf.baseAddress!
                let n = inBuf.count
                var pos = 0
                func byte() throws -> UInt8 {
                    guard pos < n else { throw VNCError.protocolViolation("ZRLE underrun") }
                    defer { pos += 1 }
                    return src[pos]
                }
                func cpixel() throws -> UInt32 {
                    guard pos + 3 <= n else { throw VNCError.protocolViolation("ZRLE underrun") }
                    defer { pos += 3 }
                    return UInt32(src[pos]) | UInt32(src[pos + 1]) << 8 | UInt32(src[pos + 2]) << 16 | 0xFF00_0000
                }
                let out = UnsafeMutableRawPointer(fbBuf.baseAddress!).bindMemory(to: UInt32.self, capacity: fbBuf.count / 4)

                var ty = y
                while ty < y + h {
                    let th = min(64, y + h - ty)
                    var tx = x
                    while tx < x + w {
                        let tw = min(64, x + w - tx)
                        let sub = try byte()
                        @inline(__always) func put(_ i: Int, _ c: UInt32) {
                            out[(ty + i / tw) * stride + tx + i % tw] = c
                        }
                        switch sub {
                        case 0:
                            for i in 0 ..< tw * th { put(i, try cpixel()) }
                        case 1:
                            let c = try cpixel()
                            for i in 0 ..< tw * th { put(i, c) }
                        case 2 ... 16:
                            let palette = try (0 ..< Int(sub)).map { _ in try cpixel() }
                            let bits = sub == 2 ? 1 : (sub <= 4 ? 2 : 4)
                            let mask = UInt8((1 << bits) - 1)
                            for row in 0 ..< th {
                                var cur: UInt8 = 0
                                var left = 0
                                for col in 0 ..< tw {
                                    if left == 0 { cur = try byte(); left = 8 }
                                    left -= bits
                                    let idx = Int((cur >> UInt8(left)) & mask)
                                    guard idx < palette.count else { throw VNCError.protocolViolation("ZRLE palette") }
                                    put(row * tw + col, palette[idx])
                                }
                            }
                        case 128:
                            var i = 0
                            while i < tw * th {
                                let c = try cpixel()
                                var run = 1
                                while true { let b = try byte(); run += Int(b); if b != 255 { break } }
                                for _ in 0 ..< min(run, tw * th - i) { put(i, c); i += 1 }
                            }
                        case 130 ... 255:
                            let palette = try (0 ..< Int(sub - 128)).map { _ in try cpixel() }
                            var i = 0
                            while i < tw * th {
                                let b = try byte()
                                let idx = Int(b & 0x7F)
                                guard idx < palette.count else { throw VNCError.protocolViolation("ZRLE palette") }
                                var run = 1
                                if b & 0x80 != 0 {
                                    while true { let r = try byte(); run += Int(r); if r != 255 { break } }
                                }
                                for _ in 0 ..< min(run, tw * th - i) { put(i, palette[idx]); i += 1 }
                            }
                        default:
                            throw VNCError.protocolViolation("ZRLE subencoding \(sub)")
                        }
                        tx += 64
                    }
                    ty += 64
                }
            }
        }
    }

    // MARK: - Stats

    private func reportStatsIfDue() {
        let elapsed = Date().timeIntervalSince(lastStatsTime)
        guard elapsed >= 1 else { return }
        var s = SessionStats()
        s.framesPerSecond = Double(updatesSinceStats) / elapsed
        s.megabitsPerSecond = Double(bytesSinceStats) * 8 / elapsed / 1_000_000
        s.pixelFormat = "BGRA"
        updatesSinceStats = 0
        bytesSinceStats = 0
        lastStatsTime = Date()
        DispatchQueue.main.async { self.onStats?(s) }
    }

    // MARK: - Input (any thread)

    func movePointer(to p: CGPoint) {
        inputLock.lock(); pointer = p; let b = buttons; inputLock.unlock()
        sendPointer(buttons: b)
    }

    func setButton(_ button: MouseButton, down: Bool) {
        let bit: UInt8 = switch button {
        case .left: Button.left
        case .middle: Button.middle
        case .right: Button.right
        }
        inputLock.lock()
        if down { buttons |= bit } else { buttons &= ~bit }
        let b = buttons
        inputLock.unlock()
        sendPointer(buttons: b)
    }

    func scroll(ticksX: Int, ticksY: Int) {
        inputLock.lock(); let b = buttons; inputLock.unlock()
        let vBit = ticksY < 0 ? Button.scrollUp : Button.scrollDown
        for _ in 0 ..< min(abs(ticksY), 20) { sendPointer(buttons: b | vBit); sendPointer(buttons: b) }
        let hBit = ticksX < 0 ? Button.scrollLeft : Button.scrollRight
        for _ in 0 ..< min(abs(ticksX), 20) { sendPointer(buttons: b | hBit); sendPointer(buttons: b) }
    }

    func key(_ keysym: UInt32, down: Bool) { send(RFB.keyEvent(keysym: keysym, down: down)) }

    /// ClientCutText carries Latin-1 only; other characters are dropped.
    func sendClipboard(_ text: String) {
        let bytes = text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        var w = ByteWriter()
        w.u8(0x06); w.zeros(3)
        w.u32(UInt32(bytes.count)); w.bytes(bytes)
        send(w.data)
    }

    func refreshVideo() {
        send(RFB.framebufferUpdateRequest(incremental: false, w: UInt16(clamping: fbWidth), h: UInt16(clamping: fbHeight)))
    }

    private func sendPointer(buttons: UInt8) {
        inputLock.lock(); let p = pointer; inputLock.unlock()
        var w = ByteWriter()
        w.u8(0x05); w.u8(buttons)
        w.u16(UInt16(clamping: Int(p.x))); w.u16(UInt16(clamping: Int(p.y)))
        send(w.data)
    }
}

/// A zlib inflate stream that persists across calls (ZRLE shares one stream per connection).
private final class InflateStream {
    // zlib checks that the z_stream address never changes, so it lives on the heap.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var chunk = [UInt8](repeating: 0, count: 1 << 16)

    init() throws {
        stream.initialize(to: z_stream())
        guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            stream.deallocate()
            throw VNCError.protocolViolation("zlib init")
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
    }

    func inflate(_ input: Data, into out: inout [UInt8]) throws {
        out.removeAll(keepingCapacity: true)
        try input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            guard let base = src.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: base)
            stream.pointee.avail_in = uInt(input.count)
            while true {
                let (rc, produced) = chunk.withUnsafeMutableBufferPointer { c -> (Int32, Int) in
                    stream.pointee.next_out = c.baseAddress
                    stream.pointee.avail_out = uInt(c.count)
                    let rc = zlib.inflate(stream, Z_SYNC_FLUSH)
                    return (rc, c.count - Int(stream.pointee.avail_out))
                }
                out.append(contentsOf: chunk[0 ..< produced])
                if rc == Z_BUF_ERROR || rc == Z_STREAM_END { break }
                guard rc == Z_OK else { throw VNCError.protocolViolation("zlib \(rc)") }
                if stream.pointee.avail_in == 0 && stream.pointee.avail_out > 0 { break }
            }
            stream.pointee.next_in = nil
            stream.pointee.avail_in = 0
        }
    }
}
