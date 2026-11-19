import CoreGraphics
import Foundation

struct RemoteCursor: Equatable {
    let image: CGImage
    let hotspot: CGPoint     // canvas pixels
    let size: CGSize         // canvas pixels
    static func == (a: Self, b: Self) -> Bool { a.image === b.image }
}

struct SessionStats: Equatable {
    var framesPerSecond: Double = 0
    var megabitsPerSecond: Double = 0
    var decodeErrors = 0
    var tiles = 1
    var pixelFormat = ""
}

/// Everything below the UI: control channel, media sockets, decode, input.
/// Runs on its own threads; reports to the main actor through the callbacks.
final class HPEngine: @unchecked Sendable {
    struct Config {
        var host: String
        var port: UInt16
        var username: String
        var password: String
        var logicalSize: (width: Int, height: Int)
        var hidpiScale: Double
        var audio: Bool
        var tilesPerFrame = 4
        var warmUp = true
    }

    // Callbacks (always invoked on the main queue)
    var onCanvas: ((CGSize) -> Void)?
    var onCursor: ((RemoteCursor?) -> Void)?
    var onClipboard: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    var onDisconnect: ((Error?) -> Void)?

    let frames: FrameStore
    private let config: Config

    private var address = in_addr()
    private var tcp: TCPSocket?
    private var record: RecordLayer?
    private var udpVideo: UDPSocket?
    private var udpControl: UDPSocket?
    private var offer: MediaOffer?
    private var keys = MediaKeys()

    private var decoder: HEVCDecoder?
    private var video: VideoReceiver?
    private let mediaLock = NSLock()
    private func currentVideo() -> VideoReceiver? { mediaLock.lock(); defer { mediaLock.unlock() }; return video }
    private var audioDecryptor: SRTPDecryptor?
    private var audioEncryptor: SRTPEncryptor?
    private var rtcpEncryptor: SRTCPEncryptor?
    private let audio = AudioPlayer()

    private let sendQueue = DispatchQueue(label: "remotedesk.tcp.send", qos: .userInteractive)
    private let rtcpQueue = DispatchQueue(label: "remotedesk.rtcp", qos: .userInitiated)
    private var txTimer: DispatchSourceTimer?
    private var punchTimer: DispatchSourceTimer?
    private var rxThread: Thread?
    private var running = false
    private var stopping = false

    // Control-channel state (rx thread)
    private let answerSemaphore = DispatchSemaphore(value: 0)
    private var awaitingAnswer = false
    private var canvas = CGSize.zero
    private var tileCount = 1
    private var cursorCache: [UInt32: RemoteCursor] = [:]
    private var clipboardBuffer = Data()
    private var clipboardExpected = 0
    private var displayAsleep = false

    // Input state
    private let inputLock = NSLock()
    private var buttons: UInt8 = 0
    private var pointer = CGPoint.zero
    private var lastStallCheck = Date.distantPast
    private var stallProbeSent = false

    // Stats
    private var txTick = 0
    private var lastStatsTime = Date()
    private var lastDecoded = 0
    private var bytesSinceStats = 0
    private let statsLock = NSLock()

    init(config: Config, frames: FrameStore) {
        self.config = config
        self.frames = frames
    }

    // MARK: - Lifecycle

    /// Blocking: connects, negotiates and waits for the first video. Call off the main thread.
    func start() throws {
        running = true
        address = try Net.resolveIPv4(config.host)
        let label = "\(config.host):\(config.port)"

        // Media sockets must be bound before negotiating: the start burst lands right after the answer.
        let video = try UDPSocket(localPort: config.port + 1, remote: address, remotePort: config.port + 1)
        let control = try UDPSocket(localPort: config.port, remote: address, remotePort: config.port)
        udpVideo = video
        udpControl = control
        video.startReceiving(name: "remotedesk.udp.video") { [weak self] d in
            guard let self else { return }
            self.countBytes(d.count)
            self.currentVideo()?.ingest(d)
        }
        control.startReceiving(name: "remotedesk.udp.control") { [weak self] d in self?.handleControlDatagram(d) }
        startPunching()

        let handshake = Handshake(address: address, port: config.port, label: label,
                                  username: config.username, password: config.password,
                                  logicalSize: config.logicalSize, hidpiScale: config.hidpiScale)
        if config.warmUp { try? handshake.warmUp() }

        var lastError: Error = HPError.noVideo("")
        for attempt in 0 ..< 3 {
            do {
                try negotiate(handshake)
                if try waitForVideo() {
                    stopPunching()
                    startTxTimer()
                    NSLog("RemoteDesk: streaming — \(currentVideo()?.diagnostics() ?? "")")
                    return
                }
                lastError = HPError.noVideo(currentVideo()?.diagnostics() ?? "no receiver")
            } catch HPError.authFailed {
                stop(); throw HPError.authFailed
            } catch HPError.anotherUserLoggedIn {
                stop(); throw HPError.anotherUserLoggedIn
            } catch HPError.authUnsupported(let types) {
                stop(); throw HPError.authUnsupported(types)
            } catch {
                lastError = error
            }
            NSLog("RemoteDesk: attempt \(attempt + 1) failed: \(lastError)")
            teardownControl(abort: true)
            Thread.sleep(forTimeInterval: 0.8)
        }
        stop()
        throw lastError
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        running = false
        txTimer?.cancel(); txTimer = nil
        stopPunching()
        teardownControl()
        udpVideo?.close(); udpControl?.close()
        audio.stop()
        decoder?.invalidate()
    }

    private func teardownControl(abort: Bool = false) {
        if abort { tcp?.reset() } else { tcp?.close() }
        tcp = nil
        record = nil
        rxThread = nil
    }

    // MARK: - Negotiation

    private func negotiate(_ handshake: Handshake) throws {
        canvas = .zero
        while answerSemaphore.wait(timeout: .now()) == .success {}   // drop stale signals from a failed attempt
        let result = try handshake.run()
        tcp = result.socket
        record = result.record
        NSLog("RemoteDesk: signed in, record layer active (server \(result.serverSize.0)x\(result.serverSize.1))")

        offer = MediaOffer.make(tilesPerFrame: config.tilesPerFrame, audioEnabled: config.audio)
        keys = MediaKeys()
        guard let offer else { return }

        // Media crypto + pipeline
        let decoder = HEVCDecoder(
            output: { [weak self] buffer, tile in self?.frames.publish(buffer, tile: tile) },
            onError: { [weak self] _, tile in self?.currentVideo()?.decodeFailed(tile: tile) })
        self.decoder?.invalidate()
        self.decoder = decoder
        let videoSRTP = try SRTPDecryptor(blob: keys.videoServerToViewer)
        rtcpEncryptor = try SRTCPEncryptor(blob: keys.videoViewerToServer)
        audioDecryptor = try SRTPDecryptor(blob: keys.audioServerToViewer)
        audioEncryptor = try SRTPEncryptor(blob: keys.audioViewerToServer, ssrc: offer.audioSSRC)
        let receiver = VideoReceiver(srtp: videoSRTP, decoder: decoder, tilesPerGroup: config.tilesPerFrame) { [weak self] ssrc in
            self?.sendKeyframeRequest(target: ssrc)
        }
        mediaLock.lock(); video = receiver; mediaLock.unlock()
        if config.audio { audio.start() }

        // Control-channel receive loop (dispatches anything that arrived with the rekey first)
        startReceiveLoop(initial: result.pendingCiphertext)

        // Encrypted: SetEncodings, media offer, first FramebufferUpdateRequest
        send(RFB.setEncodings())
        let offerMsg = RFB.mediaStreamOptions(offer: offer, keys: keys)
        awaitingAnswer = true
        send(offerMsg)
        send(RFB.framebufferUpdateRequest(incremental: false))
        send(RFB.autoPasteboardOn)

        // Wait for the answer; the host may answer with a degenerate canvas while its encoder warms up.
        if answerSemaphore.wait(timeout: .now() + 5) == .success, canvas.width > 0 { answered(receiver); return }
        for i in 0 ..< 16 {
            guard running else { throw HPError.noMediaAnswer }
            NSLog("RemoteDesk: no media answer yet, re-offering (\(i + 1)/16)")
            send(offerMsg)
            if answerSemaphore.wait(timeout: .now() + 1.5) == .success, canvas.width > 0 { answered(receiver); return }
        }
        awaitingAnswer = false
        throw HPError.noMediaAnswer
    }

    private func answered(_ receiver: VideoReceiver) {
        awaitingAnswer = false
        receiver.setTileCount(tileCount)
        NSLog("RemoteDesk: media answer — canvas \(Int(canvas.width))x\(Int(canvas.height)), \(tileCount) tile(s)")
    }

    /// Waits for the in-band parameter sets; nudges with a keyframe request halfway.
    private func waitForVideo() throws -> Bool {
        let deadline = Date().addingTimeInterval(6)
        var nudged = false
        var lastLog = Date()
        while Date() < deadline {
            guard running else { return false }
            if currentVideo()?.hasParameterSets == true { return true }
            if Date().timeIntervalSince(lastLog) >= 1 {
                lastLog = Date()
                NSLog("RemoteDesk: waiting for video — \(currentVideo()?.diagnostics() ?? "")")
            }
            if !nudged, Date() > deadline.addingTimeInterval(-3) {
                nudged = true
                currentVideo()?.requestKeyframes(force: true)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return currentVideo()?.hasParameterSets == true
    }

    // MARK: - TCP send / receive

    /// Seals and sends in submission order (record-layer sequence numbers must match wire order).
    private func send(_ message: Data) {
        sendQueue.async { [weak self] in
            guard let self, let record = self.record, let tcp = self.tcp else { return }
            do {
                try tcp.send(record.seal(message))
            } catch {
                self.connectionLost(error)
            }
        }
    }

    private func startReceiveLoop(initial: Data) {
        guard let tcp, let record else { return }
        tcp.setReadTimeout(1)
        let t = Thread { [weak self] in
            if !initial.isEmpty { record.open(initial).forEach { self?.handle($0) } }
            while let self, self.running, self.tcp === tcp {
                do {
                    guard let chunk = try tcp.recvSome() else { continue }
                    for msg in record.open(chunk) { self.handle(msg) }
                } catch {
                    if self.tcp === tcp { self.connectionLost(error) }
                    return
                }
            }
        }
        t.name = "remotedesk.tcp.rx"
        t.qualityOfService = .userInteractive
        rxThread = t
        t.start()
    }

    private func connectionLost(_ error: Error) {
        guard running, !awaitingAnswer else { return }
        running = false
        DispatchQueue.main.async { self.onDisconnect?(error) }
    }

    // MARK: - Control messages (rx thread)

    private func handle(_ msg: Data) {
        guard !msg.isEmpty else { return }
        if clipboardExpected > 0 {             // continuation records of a multi-record 0x1f
            clipboardBuffer.append(msg)
            finishClipboardIfComplete()
            return
        }
        switch msg.u8(at: 0) {
        case 0x00: handleFramebufferUpdate(msg)
        case 0x14:
            if msg.count >= 8, msg.u16(at: 6) == 2 { send(RFB.clipboardFetch) }
        case 0x1F:
            guard msg.count >= 16 else { return }
            clipboardExpected = 16 + Int(msg.u32(at: 12))
            clipboardBuffer = msg
            finishClipboardIfComplete()
        default: break
        }
    }

    private func finishClipboardIfComplete() {
        guard clipboardBuffer.count >= clipboardExpected else { return }
        let full = clipboardBuffer.prefix(clipboardExpected)
        clipboardExpected = 0
        clipboardBuffer = Data()
        if let text = RFB.clipboardText(fromSend: Data(full)) {
            DispatchQueue.main.async { self.onClipboard?(text) }
        }
    }

    private func handleFramebufferUpdate(_ msg: Data) {
        // Media answers (initial and re-offers) arrive as embedded binary plists.
        if msg.firstIndex(of: Data("bplist".utf8)) != nil, let answer = RFB.canvasFromAnswer(msg) {
            applyCanvas(CGSize(width: answer.0, height: answer.1), tiles: answer.2)
            if awaitingAnswer { answerSemaphore.signal() }
        }
        guard msg.count >= 4 else { return }
        let rects = Int(msg.u16(at: 2))
        var off = 4
        var sawCursor = false
        for _ in 0 ..< rects {
            guard off + 12 <= msg.count else { return }
            let x = msg.u16(at: off), y = msg.u16(at: off + 2), w = msg.u16(at: off + 4), h = msg.u16(at: off + 6)
            let enc = msg.i32(at: off + 8)
            off += 12
            if enc == RFB.Encoding.cursor {
                sawCursor = true
                guard let used = handleCursor(msg, off, hotX: x, hotY: y, w: Int(w), h: Int(h)) else { return }
                off += used
            } else if enc == RFB.Encoding.displayLayout {
                guard off + 2 <= msg.count else { return }
                let len = Int(msg.u16(at: off))
                guard off + 2 + len <= msg.count else { return }
                handleLayout(msg.sub(off + 2, len))
                off += 2 + len
            } else if RFB.Encoding.sizedSkippable.contains(enc) {
                guard off + 2 <= msg.count else { return }
                off += 2 + Int(msg.u16(at: off))
            } else {
                break   // pixel data or an unknown pseudo-encoding: can't size it, stop walking
            }
        }
        if sawCursor { send(RFB.framebufferUpdateRequest(incremental: true, w: 1, h: 1)) }
    }

    private func applyCanvas(_ size: CGSize, tiles: Int) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = size != canvas || tiles != tileCount
        canvas = size
        tileCount = tiles
        if changed {
            frames.configure(canvas: size, tileCount: tiles)
            currentVideo()?.setTileCount(tiles)
            DispatchQueue.main.async { self.onCanvas?(size) }
        }
    }

    /// AppleDisplayLayout: u16 version, scaled w/h, backing w/h, ...
    private func handleLayout(_ p: Data) {
        // Always re-arm the server's pseudo-encoding sender (keeps cursor shapes flowing after login/lock).
        send(RFB.framebufferUpdateRequest(incremental: false))
        guard p.count >= 10 else { return }
        let bw = Int(p.u16(at: 6)), bh = Int(p.u16(at: 8))
        guard bw > 0, bh > 0 else {
            // An empty layout means the display went to sleep (e.g. on the lock screen); the encoder
            // stops and won't come back at the same size unless we re-offer.
            displayAsleep = true
            return
        }
        let new = CGSize(width: bw, height: bh)
        let hadCanvas = canvas.width > 0
        if hadCanvas, new != canvas || displayAsleep {
            // Geometry changed or the display woke: the encoder only restarts after a fresh media offer.
            reofferMedia()
        }
        displayAsleep = false
        applyCanvas(new, tiles: tileCount)
    }

    /// 0x450 cursor: u32 cache id, u32 compressed length, zlib(BGRA w*h*4 || alpha w*h).
    private func handleCursor(_ msg: Data, _ off: Int, hotX: UInt16, hotY: UInt16, w: Int, h: Int) -> Int? {
        guard off + 8 <= msg.count else { return nil }
        let cacheID = msg.u32(at: off)
        let clen = Int(msg.u32(at: off + 4))
        guard off + 8 + clen <= msg.count else { return nil }
        if clen == 0 {
            let c = cursorCache[cacheID]
            DispatchQueue.main.async { self.onCursor?(c) }
            return 8
        }
        guard w > 0, h > 0, w <= 512, h <= 512,
              let raw = Zlib.decompress(msg.sub(off + 8, clen), expectedSize: w * h * 5),
              raw.count >= w * h * 5 else { return 8 + clen }
        var bgra = [UInt8](raw.prefix(w * h * 4))
        for i in 0 ..< w * h {
            let a = raw.u8(at: w * h * 4 + i)
            bgra[i * 4 + 3] = a
            // premultiply for CoreGraphics
            if a < 255 {
                for c in 0 ..< 3 { bgra[i * 4 + c] = UInt8(Int(bgra[i * 4 + c]) * Int(a) / 255) }
            }
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bgra) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return 8 + clen }
        let cursor = RemoteCursor(image: image, hotspot: CGPoint(x: Int(hotX), y: Int(hotY)),
                                  size: CGSize(width: w, height: h))
        cursorCache[cacheID] = cursor
        if cursorCache.count > 64, let k = cursorCache.keys.min() { cursorCache.removeValue(forKey: k) }
        DispatchQueue.main.async { self.onCursor?(cursor) }
        return 8 + clen
    }

    // MARK: - UDP control port: audio (PT 101) + RTCP (PT 200–207)

    private func handleControlDatagram(_ d: Data) {
        guard d.count >= 12 else { return }
        let pt = d.u8(at: 1)
        if (200 ... 207).contains(pt) { return }          // server SR/RTCP — not needed
        guard pt & 0x7F == 101, config.audio,
              let pkt = audioDecryptor?.decrypt(d), !pkt.payload.isEmpty else { return }
        audio.enqueue(pkt.payload)
    }

    // MARK: - Periodic: keepalive, receiver reports, cursor poll, stats

    private func startTxTimer() {
        let t = DispatchSource.makeTimerSource(queue: rtcpQueue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.tick() }
        txTimer = t
        t.resume()
    }

    private func tick() {
        guard running, let offer, let udpControl else { return }
        txTick += 1
        if let audioEncryptor {
            udpControl.send(audioEncryptor.protect(payload: Data([0x00, 0x68, 0x34, 0x00]), payloadType: 101))
        }
        if let rtcpEncryptor {
            let sources = currentVideo()?.stats() ?? []
            var rr = RTCP.receiverReport(sender: offer.videoSSRC, sources: sources)
            if txTick % 10 == 0 { rr = RTCP.emptySR(sender: offer.videoSSRC) + rr }
            udpControl.send(rtcpEncryptor.protect(rr))
        }
        send(RFB.framebufferUpdateRequest(incremental: true, w: 1, h: 1))   // keeps cursor updates armed
        reportStats()
    }

    private func sendKeyframeRequest(target: UInt32) {
        rtcpQueue.async { [weak self] in
            guard let self, let offer = self.offer, let enc = self.rtcpEncryptor else { return }
            let pkt = RTCP.keyframeRequest(sender: offer.videoSSRC, target: target, seqNr: UInt8(truncatingIfNeeded: self.txTick))
            self.udpControl?.send(enc.protect(pkt))
        }
    }

    private func countBytes(_ n: Int) {
        statsLock.lock(); bytesSinceStats += n; statsLock.unlock()
    }

    private func reportStats() {
        let now = Date()
        let dt = now.timeIntervalSince(lastStatsTime)
        guard dt >= 1, let decoder else { return }
        statsLock.lock(); let bytes = bytesSinceStats; bytesSinceStats = 0; statsLock.unlock()
        let decoded = decoder.decodedFrames
        let fmt = decoder.outputFormat
        var s = SessionStats()
        s.framesPerSecond = Double(decoded - lastDecoded) / dt
        s.megabitsPerSecond = Double(bytes) * 8 / dt / 1_000_000
        s.decodeErrors = decoder.decodeErrors
        s.tiles = tileCount
        s.pixelFormat = fmt == 0 ? "" : String(bytes: [24, 16, 8, 0].map { UInt8((fmt >> $0) & 0xFF) }, encoding: .ascii) ?? ""
        lastDecoded = decoded
        lastStatsTime = now
        DispatchQueue.main.async { self.onStats?(s) }
    }

    // MARK: - Firewall / NAT punching during negotiation

    private func startPunching() {
        let t = DispatchSource.makeTimerSource(queue: rtcpQueue)
        t.schedule(deadline: .now(), repeating: 0.1)
        t.setEventHandler { [weak self] in
            self?.udpVideo?.send(Data([0]))
            self?.udpControl?.send(Data([0]))
        }
        punchTimer = t
        t.resume()
    }

    private func stopPunching() {
        punchTimer?.cancel()
        punchTimer = nil
    }

    // MARK: - Input (any thread)

    func setAudioMuted(_ muted: Bool) { audio.muted = muted }

    /// Re-sends the media offer and asks for keyframes: restarts a stalled encoder (lock screen,
    /// display sleep) as well as repairing a corrupted picture.
    func refreshVideo() { reofferMedia() }

    private func reofferMedia() {
        guard running, let offer else { return }
        send(RFB.mediaStreamOptions(offer: offer, keys: keys))
        currentVideo()?.requestKeyframes(force: true)
    }

    /// Input usually wakes the Mac's display. If video is silent when the user interacts, ask for a
    /// keyframe (a live encoder answers even on a static screen); if that got nothing back either,
    /// the encoder has stopped, so re-offer to restart it instead of staying black.
    private func recoverVideoIfStalled() {
        let now = Date()
        inputLock.lock()
        let due = now.timeIntervalSince(lastStallCheck) >= 2
        if due { lastStallCheck = now }
        let probed = stallProbeSent
        inputLock.unlock()
        guard due, let video = currentVideo() else { return }
        guard video.secondsSinceLastPacket(now: now) >= 2 else {
            inputLock.lock(); stallProbeSent = false; inputLock.unlock()
            return
        }
        if probed {
            NSLog("RemoteDesk: video stalled after input, re-offering media")
            reofferMedia()
        } else {
            video.requestKeyframes(force: true)
        }
        inputLock.lock(); stallProbeSent = !probed; inputLock.unlock()
    }

    func movePointer(to p: CGPoint) {
        recoverVideoIfStalled()
        inputLock.lock()
        pointer = clamp(p)
        let b = buttons
        inputLock.unlock()
        sendPointer(buttons: b)
    }

    func setButton(_ mask: UInt8, down: Bool) {
        recoverVideoIfStalled()
        inputLock.lock()
        if down { buttons |= mask } else { buttons &= ~mask }
        let b = buttons
        inputLock.unlock()
        sendPointer(buttons: b)
    }

    /// Each wheel "tick" is a press + release of the scroll bit at the current position.
    func scroll(ticksX: Int, ticksY: Int) {
        inputLock.lock(); let b = buttons; inputLock.unlock()
        let vBit = ticksY < 0 ? RFB.Button.scrollUp : RFB.Button.scrollDown
        for _ in 0 ..< min(abs(ticksY), 20) { sendPointer(buttons: b | vBit); sendPointer(buttons: b) }
        let hBit = ticksX < 0 ? RFB.Button.scrollLeft : RFB.Button.scrollRight
        for _ in 0 ..< min(abs(ticksX), 20) { sendPointer(buttons: b | hBit); sendPointer(buttons: b) }
    }

    func key(_ keysym: UInt32, down: Bool) {
        recoverVideoIfStalled()
        send(RFB.keyEvent(keysym: keysym, down: down))
    }

    func sendClipboard(_ text: String) { send(RFB.clipboardSend(text: text)) }

    private func sendPointer(buttons: UInt8) {
        inputLock.lock(); let p = pointer; inputLock.unlock()
        guard let key = record?.contentKey,
              let msg = RFB.encryptedPointer(contentKey: key, buttons: buttons, x: Int(p.x), y: Int(p.y)) else { return }
        send(msg)
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let c = canvas
        guard c.width > 0 else { return p }
        return CGPoint(x: min(max(0, p.x), c.width - 1), y: min(max(0, p.y), c.height - 1))
    }
}
