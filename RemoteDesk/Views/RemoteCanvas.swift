import SwiftUI
import UIKit

/// Shows the remote canvas (Metal) with zoom/pan and the remote cursor, and maps gestures to input.
///
/// Trackpad mode: one-finger drag moves the cursor relatively, tap = click, long-press then drag =
///   click-and-drag.
/// Touch mode: the cursor jumps to the touch; drag = click-and-drag; long-press = right click.
/// Both: two-finger tap = right click, two-finger pan = scroll, pinch = zoom (view follows the cursor).
/// iPad pointer: hover moves the cursor, click / secondary click work directly.
struct RemoteCanvas: View {
    let session: any RemoteSession
    let inputMode: InputMode
    /// Space to fit the picture into, unaffected by the software keyboard. When the keyboard
    /// covers part of it, the view gets shorter but the scale holds and the picture follows the cursor.
    var layoutSize: CGSize = .zero

    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    /// User-adjustable cursor size multiplier, set from the session controls panel.
    @AppStorage("cursorScale") private var cursorScale: Double = 1

    private let trackpadSpeed: CGFloat = 1.6

    var body: some View {
        GeometryReader { geo in
            let remote = remoteSize
            let basis = CGSize(width: geo.size.width, height: max(geo.size.height, layoutSize.height))
            let fit = min(basis.width / remote.width, basis.height / remote.height)
            let scale = fit * zoom
            let drawn = CGSize(width: remote.width * scale, height: remote.height * scale)
            let offset = followOffset(container: geo.size, insets: geo.safeAreaInsets, drawn: drawn, scale: scale)
            let canvasRect = CGRect(origin: CGPoint(x: offset.width, y: offset.height), size: drawn)
            let map = { (p: CGPoint) in CGPoint(x: (p.x - offset.width) / scale, y: (p.y - offset.height) / scale) }

            ZStack(alignment: .topLeading) {
                // Picture in Picture's source layer, under the Metal view, where the picture is.
                PiPLayerView(pip: session.pip)
                    .frame(width: drawn.width, height: drawn.height)
                    .offset(x: offset.width, y: offset.height)
                    .allowsHitTesting(false)

                MetalFrameView(store: session.frameStore, canvasRect: canvasRect)

                // Mac files dragged and released here are downloaded to this device.
                if session.fileTransfers.showsDragOutTarget {
                    let t = RootshellSession.downloadTarget(in: remote)
                    DownloadTarget(isOver: session.fileTransfers.remoteDragOverTarget)
                        .frame(width: t.width * scale, height: t.height * scale)
                        .offset(x: offset.width + t.minX * scale, y: offset.height + t.minY * scale)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                cursorView(scale: scale)
                    .offset(x: offset.width, y: offset.height)
                    .allowsHitTesting(false)

                InputSurface(handler: InputSurface.Handler(
                    tap: { p in
                        if inputMode == .touch { session.movePointer(to: map(p)) }
                        session.click(.left)
                    },
                    secondaryTap: { p in
                        session.movePointer(to: map(p))
                        session.click(.right)
                    },
                    twoFingerTap: { session.click(.right) },
                    pan: { phase, p, delta in
                        switch inputMode {
                        case .trackpad:
                            let c = session.cursorPosition
                            let s = max(scale, 0.0001)
                            session.movePointer(to: CGPoint(x: c.x + delta.x * trackpadSpeed / s,
                                                            y: c.y + delta.y * trackpadSpeed / s))
                        case .touch:
                            session.movePointer(to: map(p))
                            if phase == .began { session.press(.left) }
                            if phase == .ended { session.release(.left) }
                        }
                    },
                    longPress: { phase, p, delta in
                        switch inputMode {
                        case .trackpad:
                            if phase == .began {
                                session.press(.left)
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            } else if phase == .changed {
                                let c = session.cursorPosition
                                let s = max(scale, 0.0001)
                                session.movePointer(to: CGPoint(x: c.x + delta.x * trackpadSpeed / s,
                                                                y: c.y + delta.y * trackpadSpeed / s))
                            } else {
                                session.release(.left)
                            }
                        case .touch:
                            if phase == .began {
                                session.movePointer(to: map(p))
                                session.click(.right)
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                        }
                    },
                    hover: { p in session.movePointer(to: map(p)) },
                    scroll: { dx, dy in session.scroll(ticksX: dx, ticksY: dy) },
                    pinch: { factor, ended in
                        zoom = min(max(baseZoom * factor, 1), 6)
                        if ended { baseZoom = zoom }
                    }))
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        // Fill the whole screen (e.g. under the Duo's side bar) but still make room for the keyboard.
        .ignoresSafeArea(.container)
    }

    @ViewBuilder
    private func cursorView(scale: CGFloat) -> some View {
        let p = session.cursorPosition
        let cs = CGFloat(cursorScale)
        if let c = session.cursor {
            // Scale around the hotspot so the click point stays put as the cursor grows.
            Image(decorative: c.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: c.size.width * scale * cs, height: c.size.height * scale * cs)
                .offset(x: p.x * scale - c.hotspot.x * scale * cs, y: p.y * scale - c.hotspot.y * scale * cs)
        } else {
            Image(systemName: "cursorarrow")
                .font(.system(size: 18 * cs, weight: .bold))
                .foregroundStyle(.white)
                .shadow(radius: 1)
                .offset(x: p.x * scale - 3 * cs, y: p.y * scale - 2 * cs)
        }
    }

    private var remoteSize: CGSize {
        let c = session.canvasSize
        return c.width > 0 && c.height > 0 ? c : CGSize(width: 16, height: 10)
    }

    /// When it fits, centre in the safe area, sliding under the insets only as far as needed;
    /// otherwise keep the cursor in view.
    private func followOffset(container: CGSize, insets: EdgeInsets, drawn: CGSize, scale: CGFloat) -> CGSize {
        func axis(_ c: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ d: CGFloat, _ cursor: CGFloat) -> CGFloat {
            if d <= c { return min(c - d, max(0, lo + (c - lo - hi - d) / 2)) }
            return min(0, max(c - d, c / 2 - cursor * scale))
        }
        return CGSize(width: axis(container.width, insets.leading, insets.trailing, drawn.width, session.cursorPosition.x),
                      height: axis(container.height, insets.top, insets.bottom, drawn.height, session.cursorPosition.y))
    }
}

/// All touch, pointer and scroll input, handled with UIKit recognizers on one full-size view.
struct InputSurface: UIViewRepresentable {
    enum Phase { case began, changed, ended }

    struct Handler {
        var tap: (CGPoint) -> Void
        var secondaryTap: (CGPoint) -> Void
        var twoFingerTap: () -> Void
        var pan: (Phase, CGPoint, CGPoint) -> Void        // location, delta since last event
        var longPress: (Phase, CGPoint, CGPoint) -> Void
        var hover: (CGPoint) -> Void
        var scroll: (Int, Int) -> Void
        var pinch: (CGFloat, Bool) -> Void
    }

    let handler: Handler

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let c = context.coordinator

        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
        tap.buttonMaskRequired = .primary
        let secondary = UITapGestureRecognizer(target: c, action: #selector(Coordinator.secondaryTap(_:)))
        secondary.buttonMaskRequired = .secondary
        // The button mask is ignored for finger touches, so without this every tap was a right click.
        secondary.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let twoTap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.twoFingerTap))
        twoTap.numberOfTouchesRequired = 2

        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        let long = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.longPress(_:)))
        long.minimumPressDuration = 0.45

        let scroll = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.scroll(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        let hover = UIHoverGestureRecognizer(target: c, action: #selector(Coordinator.hover(_:)))

        tap.require(toFail: twoTap)
        [tap, secondary, twoTap, pan, long, scroll, pinch, hover].forEach(v.addGestureRecognizer)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.handler = handler }

    func makeCoordinator() -> Coordinator { Coordinator(handler: handler) }

    final class Coordinator: NSObject {
        var handler: Handler
        private var lastPan = CGPoint.zero
        private var lastLong = CGPoint.zero
        private var scrollAccum = CGPoint.zero
        private let pointsPerTick: CGFloat = 4

        init(handler: Handler) { self.handler = handler }

        @objc func tap(_ g: UITapGestureRecognizer) { handler.tap(g.location(in: g.view)) }
        @objc func secondaryTap(_ g: UITapGestureRecognizer) { handler.secondaryTap(g.location(in: g.view)) }
        @objc func twoFingerTap() { handler.twoFingerTap() }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            let p = g.location(in: g.view)
            switch g.state {
            case .began:
                lastPan = t
                handler.pan(.began, p, .zero)
            case .changed:
                handler.pan(.changed, p, CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y))
                lastPan = t
            default:
                handler.pan(.ended, p, .zero)
            }
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            let p = g.location(in: g.view)
            switch g.state {
            case .began:
                lastLong = p
                handler.longPress(.began, p, .zero)
            case .changed:
                handler.longPress(.changed, p, CGPoint(x: p.x - lastLong.x, y: p.y - lastLong.y))
                lastLong = p
            default:
                handler.longPress(.ended, p, .zero)
            }
        }

        @objc func scroll(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            g.setTranslation(.zero, in: g.view)
            // Natural scrolling: content follows the fingers (fingers up = wheel down).
            scrollAccum.x -= t.x
            scrollAccum.y -= t.y
            let tx = Int(scrollAccum.x / pointsPerTick), ty = Int(scrollAccum.y / pointsPerTick)
            if tx != 0 || ty != 0 {
                scrollAccum.x -= CGFloat(tx) * pointsPerTick
                scrollAccum.y -= CGFloat(ty) * pointsPerTick
                handler.scroll(tx, ty)
            }
            if g.state == .ended || g.state == .cancelled { scrollAccum = .zero }
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            handler.pinch(g.scale, g.state == .ended || g.state == .cancelled)
        }

        @objc func hover(_ g: UIHoverGestureRecognizer) {
            if g.state == .began || g.state == .changed { handler.hover(g.location(in: g.view)) }
        }
    }
}
