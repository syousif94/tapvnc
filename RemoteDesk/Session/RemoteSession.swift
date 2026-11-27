import CoreGraphics
import Foundation
import rootshellVNC

enum SessionState: Equatable {
    case idle
    case connecting
    case authenticating
    case connected(width: Int, height: Int)
    case failed(String)
    case disconnected
}

enum MouseButton {
    case left, middle, right

    var mask: UInt8 {
        switch self {
        // Standard RFB mask; rootshellVNC converts it for Apple servers.
        case .left: 1 << 0
        case .middle: 1 << 1
        case .right: 1 << 2
        }
    }
}

struct Modifiers: OptionSet, Hashable {
    let rawValue: Int
    static let shift   = Modifiers(rawValue: 1 << 0)
    static let control = Modifiers(rawValue: 1 << 1)
    static let option  = Modifiers(rawValue: 1 << 2)
    static let command = Modifiers(rawValue: 1 << 3)

    var keysyms: [UInt32] {
        var out: [UInt32] = []
        if contains(.control) { out.append(Keysym.ctrlL) }
        if contains(.option) { out.append(Keysym.altL) }
        if contains(.shift) { out.append(Keysym.shiftL) }
        if contains(.command) { out.append(Keysym.superL) }
        return out
    }
}

/// Everything the UI needs from a backend. `RootshellSession` implements it on rootshellVNC.
@MainActor
protocol RemoteSession: AnyObject, Observable {
    var state: SessionState { get }
    /// Decoded video, consumed by the Metal view.
    var frameStore: FrameStore { get }
    /// Canvas size in pixels (the coordinate space for pointer events).
    var canvasSize: CGSize { get }
    var cursorPosition: CGPoint { get }
    var cursor: RemoteCursor? { get }
    var stats: SessionStats { get }
    var isReconnecting: Bool { get }
    var hasPicture: Bool { get }
    /// Drag-and-drop file transfer with a Mac, and the transfers in progress.
    var fileTransfers: VNCFileTransferController { get }
    var pip: PiPController { get }
    var audioMuted: Bool { get set }

    func connect(password: String) async
    func disconnect()

    func movePointer(to point: CGPoint)
    func press(_ button: MouseButton)
    func release(_ button: MouseButton)
    func click(_ button: MouseButton)
    /// Scroll by wheel ticks (positive y = content moves up / scroll down).
    func scroll(ticksX: Int, ticksY: Int)

    func key(_ keysym: UInt32, down: Bool)
    func type(_ text: String, modifiers: Modifiers)
    func sendClipboard(_ text: String)
    /// Uploads files to the Finder folder or desktop under the pointer.
    func upload(_ urls: [URL])
    func refreshVideo()
}

extension RemoteSession {
    /// ⌘Space: Spotlight on the Mac.
    func spotlight() {
        key(Keysym.superL, down: true)
        key(Keysym.space, down: true)
        key(Keysym.space, down: false)
        key(Keysym.superL, down: false)
    }

    func click(_ button: MouseButton) {
        press(button)
        release(button)
    }

    /// Types text by sending keysyms, wrapping with the latched modifiers (and Shift where the
    /// character needs it).
    func type(_ text: String, modifiers: Modifiers) {
        for m in modifiers.keysyms { key(m, down: true) }
        for scalar in text.unicodeScalars {
            let sym = Keysym.forScalar(scalar)
            let needsShift = !modifiers.contains(.shift) && Keysym.needsShift(scalar)
            if needsShift { key(Keysym.shiftL, down: true) }
            key(sym, down: true)
            key(sym, down: false)
            if needsShift { key(Keysym.shiftL, down: false) }
        }
        for m in modifiers.keysyms.reversed() { key(m, down: false) }
    }
}

enum SessionFactory {
    @MainActor
    static func make(for host: Host, previous: (any RemoteSession)? = nil) -> any RemoteSession {
        RootshellSession(host: host, previous: previous)
    }
}
