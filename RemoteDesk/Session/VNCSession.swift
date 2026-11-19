import Foundation
import Observation
import UIKit

/// A standard VNC (RFB 3.8) connection: macOS Screen Sharing or any VNC server.
@MainActor
@Observable
final class VNCSession: RemoteSession {
    private(set) var state: SessionState = .idle
    private(set) var canvasSize: CGSize = .zero
    private(set) var cursorPosition: CGPoint = .zero
    private(set) var cursor: RemoteCursor?
    private(set) var stats = SessionStats()
    /// Standard VNC carries no audio.
    var audioMuted = false

    private let host: Host
    @ObservationIgnored private var engine: VNCEngine?
    let frameStore: FrameStore

    init(host: Host) {
        self.host = host
        frameStore = FrameStore()
    }

    func connect(password: String) async {
        state = .connecting
        let config = VNCEngine.Config(
            host: host.address, port: UInt16(clamping: host.port),
            username: host.username, password: password)
        frameStore.clear()
        let engine = VNCEngine(config: config, frames: frameStore)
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

    func press(_ button: MouseButton) { engine?.setButton(button, down: true) }
    func release(_ button: MouseButton) { engine?.setButton(button, down: false) }
    func scroll(ticksX: Int, ticksY: Int) { engine?.scroll(ticksX: ticksX, ticksY: ticksY) }
    func key(_ keysym: UInt32, down: Bool) { engine?.key(keysym, down: down) }
    func sendClipboard(_ text: String) { engine?.sendClipboard(text) }
    func refreshVideo() { engine?.refreshVideo() }
}
