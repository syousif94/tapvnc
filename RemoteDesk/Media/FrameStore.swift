import CoreVideo
import Foundation

/// Thread-safe hand-off between the decoder (writes) and the Metal renderer (reads).
///
/// The Mac may split the screen into N horizontal tiles, each decoded as its own picture;
/// tile i covers rows [i * tileHeight, (i + 1) * tileHeight) of the canvas.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var tiles: [CVPixelBuffer?] = [nil]
    private var _canvas = CGSize(width: 0, height: 0)
    private var _generation: UInt64 = 0

    struct Snapshot {
        let tiles: [CVPixelBuffer?]
        let canvas: CGSize
        let generation: UInt64
    }

    func configure(canvas: CGSize, tileCount: Int) {
        lock.lock(); defer { lock.unlock() }
        _canvas = canvas
        if tiles.count != max(1, tileCount) { tiles = Array(repeating: nil, count: max(1, tileCount)) }
        _generation &+= 1
    }

    func setCanvas(_ size: CGSize) {
        lock.lock(); defer { lock.unlock() }
        _canvas = size
        _generation &+= 1
    }

    func publish(_ buffer: CVPixelBuffer, tile: Int) {
        lock.lock(); defer { lock.unlock() }
        guard tile >= 0 else { return }
        if tile >= tiles.count { tiles += Array(repeating: nil, count: tile - tiles.count + 1) }
        tiles[tile] = buffer
        if _canvas.width == 0, tiles.count == 1 {
            _canvas = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        }
        _generation &+= 1
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(tiles: tiles, canvas: _canvas, generation: _generation)
    }

    var canvas: CGSize {
        lock.lock(); defer { lock.unlock() }
        return _canvas
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        tiles = tiles.map { _ in nil }
        _generation &+= 1
    }
}
