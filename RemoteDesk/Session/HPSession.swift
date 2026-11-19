import Foundation
import Observation
import UIKit

/// A live connection to macOS Screen Sharing in High Performance mode.
@MainActor
@Observable
final class HPSession: RemoteSession {
    private(set) var state: SessionState = .idle
    private(set) var canvasSize: CGSize = .zero
    private(set) var cursorPosition: CGPoint = .zero
    private(set) var cursor: RemoteCursor?
    private(set) var stats = SessionStats()
    var audioMuted = false { didSet { engine?.setAudioMuted(audioMuted) } }

    private let host: Host
    @ObservationIgnored private var engine: HPEngine?
    let frameStore: FrameStore

    init(host: Host) {
        self.host = host
        frameStore = FrameStore()
    }

    func connect(password: String) async {
        state = .connecting
        let logical = host.display.logicalSize(for: Self.screenSize())
        let config = HPEngine.Config(
            host: host.address, port: UInt16(clamping: host.port),
            username: host.username, password: password,
            logicalSize: logical, hidpiScale: host.hidpi ? 2 : 1,
            audio: host.audio)
        frameStore.clear()
        let engine = HPEngine(config: config, frames: frameStore)
        self.engine = engine
        engine.onCanvas = { [weak self] size in
            guard let self else { return }
            self.canvasSize = size
            if self.cursorPosition == .zero { self.cursorPosition = CGPoint(x: size.width / 2, y: size.height / 2) }
            if case .connected = self.state { self.state = .connected(width: Int(size.width), height: Int(size.height)) }
        }
        engine.onCursor = { [weak self] c in if let c { self?.cursor = c } }
        engine.onClipboard = { text in UIPasteboard.general.string = text }
        engine.onStats = { [weak self] s in self?.stats = s }
        engine.onDisconnect = { [weak self] error in
            self?.state = .failed(error?.localizedDescription ?? "Disconnected.")
            self?.engine?.stop()
        }

        state = .authenticating
        do {
            try await Task.detached(priority: .userInitiated) { try engine.start() }.value
            guard self.engine === engine else { return }
            let size = frameStore.canvas
            canvasSize = size
            cursorPosition = CGPoint(x: size.width / 2, y: size.height / 2)
            state = .connected(width: Int(size.width), height: Int(size.height))
        } catch {
            guard self.engine === engine else { return }
            state = .failed(error.localizedDescription)
        }
    }

    func disconnect() {
        let e = engine
        engine = nil
        Task.detached { e?.stop() }
        state = .disconnected
    }

    func movePointer(to point: CGPoint) {
        let c = canvasSize
        cursorPosition = CGPoint(x: min(max(0, point.x), max(0, c.width - 1)),
                                 y: min(max(0, point.y), max(0, c.height - 1)))
        engine?.movePointer(to: cursorPosition)
    }

    func press(_ button: MouseButton) { engine?.setButton(button.mask, down: true) }
    func release(_ button: MouseButton) { engine?.setButton(button.mask, down: false) }
    func scroll(ticksX: Int, ticksY: Int) { engine?.scroll(ticksX: ticksX, ticksY: ticksY) }
    func key(_ keysym: UInt32, down: Bool) { engine?.key(keysym, down: down) }
    func sendClipboard(_ text: String) { engine?.sendClipboard(text) }
    func refreshVideo() { engine?.refreshVideo() }

    private static func screenSize() -> CGSize {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        return screen?.bounds.size ?? CGSize(width: 1366, height: 1024)
    }
}
