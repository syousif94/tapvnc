import CoreGraphics
import CoreVideo
import Foundation
import Observation
import QuartzCore
import UIKit
import rootshellVNC

struct RemoteCursor: Equatable {
    let image: CGImage
    let hotspot: CGPoint     // canvas pixels
    let size: CGSize         // canvas pixels
    static func == (a: Self, b: Self) -> Bool { a.image === b.image }
}

struct SessionStats: Equatable {
    var framesPerSecond: Double = 0
    var megabitsPerSecond: Double = 0
    var pixelFormat = ""
}

/// Runs TapVNC's UI on the rootshellVNC engine: frames go into the `FrameStore` the Metal view
/// draws, the cursor is drawn by `RemoteCanvas`, and input is sent as RFB pointer/key events.
@MainActor
@Observable
final class RootshellSession: RemoteSession {
    private(set) var state: SessionState = .idle
    private(set) var canvasSize: CGSize = .zero
    private(set) var cursorPosition: CGPoint = .zero
    private(set) var cursor: RemoteCursor?
    private(set) var stats = SessionStats()
    /// The engine lost the connection and is retrying, or is restarting the stream.
    private(set) var isReconnecting = false
    let pip = PiPController()
    var audioMuted = false {
        didSet {
            guard audioMuted != oldValue else { return }
            // The engine has no live volume control; audio is negotiated at connect time.
            var config = vnc.configuration
            config.enableRemoteAudio = host.audio && !audioMuted
            if !vnc.reconnect(with: config) { vnc.configuration = config }
        }
    }

    let frameStore: FrameStore
    /// A picture is on screen: one arrived on this connection, or one was carried over from the
    /// previous attempt. The UI keeps showing it through drops, failures and retries.
    private(set) var hasPicture = false

    private let host: Host
    @ObservationIgnored private let vnc: VNCSession
    @ObservationIgnored private var buttons: UInt8 = 0
    @ObservationIgnored private var pump: FramePump?
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var hasConnected = false
    @ObservationIgnored private var lockObservers: [NSObjectProtocol] = []

    /// Which network this connection uses.
    let endpoint: Endpoint

    /// `previous` hands over the last picture, cursor and pointer position from an earlier attempt.
    init(host: Host, endpoint: Endpoint, trust: CertificateTrust, previous: (any RemoteSession)? = nil) {
        self.host = host
        self.endpoint = endpoint
        frameStore = previous?.frameStore ?? FrameStore()
        if let previous, previous.hasPicture {
            hasPicture = true
            canvasSize = previous.canvasSize
            cursor = previous.cursor
            cursorPosition = previous.cursorPosition
        }
        var config = host.configuration
        config.certificateValidationHandler = trust.handler()
        vnc = VNCSession(configuration: config)
        vnc.onServerClipboardText = { text in UIPasteboard.general.string = text }
        // Layer commits while the device is locked get the process killed; decoding carries on.
        let center = NotificationCenter.default
        lockObservers = [
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.vnc.suspendsDisplayPresentation = true }
            },
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.vnc.reconcileDisplayPresentation() }
            },
        ]
    }

    func connect(password: String) async {
        state = .connecting
        if let size = host.remoteViewSize(for: Self.screenSize()) {
            vnc.updateRemoteDisplaySize(viewSize: size, displayScale: 2)
        }
        observe()
        do {
            try await vnc.connect(credentials: host.credentials(password: password, address: endpoint.address))
        } catch {
            if case .failed = state {} else { state = .failed(error.localizedDescription) }
        }
        syncState()
    }

    func disconnect() {
        saveThumbnail()
        lockObservers.forEach(NotificationCenter.default.removeObserver)
        lockObservers = []
        pip.stop()
        pump?.stop()
        pump = nil
        statsTask?.cancel()
        vnc.disconnect()
        state = .disconnected
    }

    // MARK: Input

    func movePointer(to point: CGPoint) {
        let c = canvasSize
        cursorPosition = CGPoint(x: min(max(0, point.x), max(0, c.width - 1)),
                                 y: min(max(0, point.y), max(0, c.height - 1)))
        sendPointer(buttons)
    }

    func press(_ button: MouseButton) {
        buttons |= button.mask
        sendPointer(buttons)
    }

    func release(_ button: MouseButton) {
        buttons &= ~button.mask
        sendPointer(buttons)
    }

    func scroll(ticksX: Int, ticksY: Int) {
        func ticks(_ n: Int, _ bit: UInt8) {
            for _ in 0..<min(abs(n), 20) {
                sendPointer(buttons | bit)
                sendPointer(buttons)
            }
        }
        ticks(ticksY, ticksY < 0 ? Wheel.up : Wheel.down)
        ticks(ticksX, ticksX < 0 ? Wheel.left : Wheel.right)
    }

    func key(_ keysym: UInt32, down: Bool) {
        vnc.sendKeyEvent(downFlag: down, key: mapModifier(keysym))
    }

    func sendClipboard(_ text: String) { vnc.sendClipboardText(text) }

    /// ⌘Space (Spotlight) on a Mac; a tap of Super (Activities / app launcher) on Linux.
    func spotlight() {
        if host.kind == .linux {
            vnc.sendKeyEvent(downFlag: true, key: Keysym.superL)
            vnc.sendKeyEvent(downFlag: false, key: Keysym.superL)
        } else {
            key(Keysym.superL, down: true)
            key(Keysym.space, down: true)
            key(Keysym.space, down: false)
            key(Keysym.superL, down: false)
        }
    }

    /// Saves the current picture as this host's thumbnail in the list.
    func saveThumbnail() {
        guard let buffer = lastPublished else { return }
        Thumbnails.shared.save(buffer, for: host.id)
        lastThumbnail = .now
    }
    @ObservationIgnored private var lastPublished: CVPixelBuffer?
    @ObservationIgnored private var lastThumbnail: Date?
    @ObservationIgnored private var firstFrameAt: Date?

    var fileTransfers: VNCFileTransferController { vnc.fileTransfers }

    func upload(_ urls: [URL]) {
        let x = UInt16(clamping: Int(cursorPosition.x.rounded()))
        let y = UInt16(clamping: Int(cursorPosition.y.rounded()))
        Task { await vnc.fileTransfers.dropFiles(urls, x: x, y: y) }
    }

    /// Where Mac files are dropped to download them: a band across the top middle of the screen.
    static func downloadTarget(in canvas: CGSize) -> CGRect {
        CGRect(x: canvas.width * 0.3, y: 0, width: canvas.width * 0.4, height: max(80, canvas.height * 0.12))
    }

    func refreshVideo() { _ = vnc.reconnect(with: vnc.configuration) }

    private enum Wheel {
        static let up: UInt8 = 1 << 3, down: UInt8 = 1 << 4, left: UInt8 = 1 << 5, right: UInt8 = 1 << 6
    }

    private func sendPointer(_ mask: UInt8) {
        vnc.sendPointerEvent(buttonMask: mask,
                             x: UInt16(clamping: Int(cursorPosition.x.rounded())),
                             y: UInt16(clamping: Int(cursorPosition.y.rounded())))
    }

    /// TapVNC sends X11 modifiers (Super = Command, Alt = Option). Apple servers expect
    /// Alt = Command and Meta = Option.
    private func mapModifier(_ keysym: UInt32) -> UInt32 {
        if host.kind == .linux {
            guard host.commandAsControl else { return keysym }
            switch keysym {
            case Keysym.superL: return Keysym.ctrlL
            case Keysym.superR: return Keysym.ctrlR
            default: return keysym
            }
        }
        guard vnc.serverUsesAppleModifierConvention else { return keysym }
        switch keysym {
        case Keysym.superL: return Keysym.altL
        case Keysym.superR: return Keysym.altR
        case Keysym.altL: return 0xFFE7   // Meta_L
        case Keysym.altR: return 0xFFE8   // Meta_R
        default: return keysym
        }
    }

    // MARK: Engine state

    /// Re-registers on every change, the usual pattern for observing outside SwiftUI.
    private func observe() {
        withObservationTracking {
            _ = vnc.connectionState
            _ = vnc.framebufferWidth
            _ = vnc.framebufferHeight
            _ = vnc.remoteCursor
            _ = vnc.isHighPerformanceMode
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.state != .disconnected else { return }
                self.syncState()
                self.observe()
            }
        }
    }

    private func syncState() {
        let w = vnc.framebufferWidth, h = vnc.framebufferHeight
        if w > 0, h > 0, CGSize(width: w, height: h) != canvasSize {
            let first = canvasSize == .zero
            canvasSize = CGSize(width: w, height: h)
            frameStore.setCanvas(canvasSize)
            vnc.fileTransfers.dragOutTarget = Self.downloadTarget(in: canvasSize)
            if first { cursorPosition = CGPoint(x: w / 2, y: h / 2) }
        }
        if let c = vnc.remoteCursor.map({
            RemoteCursor(image: $0.image,
                         hotspot: CGPoint(x: $0.hotspotX, y: $0.hotspotY),
                         size: CGSize(width: $0.width, height: $0.height))
        }) { cursor = c }

        switch vnc.connectionState {
        case .reconnecting: isReconnecting = true
        // A restart (mute, refresh) can pass through `.connecting`; keep the picture up for it.
        case .connecting: isReconnecting = hasConnected
        default: isReconnecting = false
        }

        switch vnc.connectionState {
        case .connecting where hasConnected:
            break
        case .idle, .connecting:
            if state != .disconnected { state = .authenticating }
        case .connected, .reconnecting:
            if canvasSize != .zero {
                state = .connected(width: Int(canvasSize.width), height: Int(canvasSize.height))
                hasConnected = true
                startPump()
            } else {
                state = .authenticating
            }
        case .failed(let reason):
            state = .failed(reason)
        case .disconnecting, .disconnected:
            if case .failed = state {} else { state = .disconnected }
        }
    }

    private func startPump() {
        guard pump == nil else { return }
        vnc.fileTransfers.dragOutTarget = Self.downloadTarget(in: canvasSize)
        pump = FramePump { [weak self] in self?.pullFrame() }
        statsTask = Task { [weak self] in await self?.pollStats() }
    }

    @ObservationIgnored private var lastImage: CGImage?
    @ObservationIgnored private var lastBuffer: CVPixelBuffer?
    @ObservationIgnored private var converter = ImageConverter()
    @ObservationIgnored private var framesSinceStats = 0

    /// Called every display refresh: hands the engine's newest picture to the Metal view.
    private func pullFrame() {
        guard let frame = vnc.presentedFrame else { return }
        switch frame {
        case .surfaces(let surfaces):
            guard let buffer = surfaces.first?.pixelBuffer, buffer !== lastBuffer else { return }
            lastBuffer = buffer
            frameStore.publish(buffer, tile: 0)
            pip.enqueue(buffer)
            published(buffer)
        case .image(let image):
            guard image !== lastImage, let buffer = converter.buffer(from: image) else { return }
            lastImage = image
            frameStore.publish(buffer, tile: 0)
            pip.enqueue(buffer)
            published(buffer)
        }
        framesSinceStats += 1
    }

    private func published(_ buffer: CVPixelBuffer) {
        if !hasPicture { hasPicture = true }
        lastPublished = buffer
        let now = Date.now
        if firstFrameAt == nil { firstFrameAt = now }
        // A thumbnail shortly after connecting (once the screen has settled), then every minute.
        if let first = firstFrameAt, now.timeIntervalSince(first) > 2,
           lastThumbnail.map({ now.timeIntervalSince($0) > 60 }) ?? true {
            saveThumbnail()
        }
    }

    private func pollStats() async {
        var lastBytes: UInt64 = 0
        var lastDate = Date()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard let s = await vnc.currentStatistics() else { continue }
            let bytes = s.transport.mediaBytesReceived + s.transport.framebufferBytesReceived
            let dt = max(0.001, s.capturedAt.timeIntervalSince(lastDate))
            let mbps = lastBytes == 0 ? 0 : Double(bytes &- lastBytes) * 8 / dt / 1_000_000
            let format = lastBuffer.map { Self.fourCC(CVPixelBufferGetPixelFormatType($0)) }
                ?? (vnc.isHighPerformanceMode ? "" : "RFB")
            stats = SessionStats(framesPerSecond: Double(framesSinceStats) / dt,
                                 megabitsPerSecond: mbps, pixelFormat: format)
            framesSinceStats = 0
            lastBytes = bytes
            lastDate = s.capturedAt
        }
    }

    private static func fourCC(_ v: OSType) -> String {
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((v >> $0) & 0xFF))) }
        return String(chars).trimmingCharacters(in: .whitespaces)
    }

    private static func screenSize() -> CGSize {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        return screen?.bounds.size ?? CGSize(width: 1366, height: 1024)
    }
}

/// A display-synced callback on the main thread. Display links don't fire in the background,
/// so a 30 Hz timer takes over there to keep Picture in Picture moving.
@MainActor
private final class FramePump: NSObject {
    private var link: CADisplayLink?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private let tick: @MainActor () -> Void

    init(tick: @escaping @MainActor () -> Void) {
        self.tick = tick
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.startTimer() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopTimer() }
            },
        ]
        if UIApplication.shared.applicationState == .background { startTimer() }
    }

    @objc private func step() { tick() }

    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func stop() {
        link?.invalidate()
        link = nil
        stopTimer()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}

/// Copies Standard-mode framebuffer images into Metal-compatible BGRA pixel buffers.
private struct ImageConverter {
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    mutating func buffer(from image: CGImage) -> CVPixelBuffer? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        if pool == nil || poolSize != (w, h) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: w,
                kCVPixelBufferHeightKey: h,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(out), width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(out), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return out
    }
}
