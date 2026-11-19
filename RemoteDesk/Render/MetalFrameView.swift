import CoreVideo
import Metal
import MetalKit
import SwiftUI

/// Draws the remote canvas from a FrameStore. The view fills the screen; `canvasRect`
/// (in view points) says where the canvas lands, so zoom/pan never inflates the drawable.
struct MetalFrameView: UIViewRepresentable {
    let store: FrameStore
    let canvasRect: CGRect

    func makeCoordinator() -> Renderer { Renderer(store: store) }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: context.coordinator.device)
        v.colorPixelFormat = .bgra8Unorm
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        v.framebufferOnly = true
        v.preferredFramesPerSecond = 120
        v.isUserInteractionEnabled = false
        v.delegate = context.coordinator
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ v: MTKView, context: Context) {
        context.coordinator.store = store
        context.coordinator.canvasRect = canvasRect
    }

    final class Renderer: NSObject, MTKViewDelegate {
        let device: MTLDevice?
        var store: FrameStore
        var canvasRect: CGRect = .zero
        private let queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var cache: CVMetalTextureCache?

        struct Uniforms {
            var dstRect: SIMD4<Float>
            var uvMax: SIMD2<Float>
            var mode: Int32
            var pad: Int32 = 0
        }

        init(store: FrameStore) {
            self.store = store
            device = MTLCreateSystemDefaultDevice()
            queue = device?.makeCommandQueue()
            super.init()
            guard let device, let lib = device.makeDefaultLibrary() else { return }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "tileVertex")
            d.fragmentFunction = lib.makeFunction(name: "tileFragment")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? device.makeRenderPipelineState(descriptor: d)
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let queue, let pipeline, let cache,
                  let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }

            let snap = store.snapshot()
            let bounds = view.bounds.size
            var textures: [CVMetalTexture] = []   // keep alive until the command buffer completes

            if bounds.width > 0, bounds.height > 0, snap.canvas.width > 0, snap.canvas.height > 0 {
                enc.setRenderPipelineState(pipeline)
                let n = snap.tiles.count
                // The Mac stacks tiles at their coded (block-aligned) picture height, not canvas/n, so the
                // last tile is short and its padding holds stale rows. Use the decoded height as the stride.
                let decodedH = snap.tiles.lazy.compactMap { $0 }.first.map { CGFloat(CVPixelBufferGetHeight($0)) }
                let evenH = (snap.canvas.height / CGFloat(n)).rounded(.up)
                let tileH = n > 1 ? max(evenH, decodedH ?? evenH) : snap.canvas.height
                for (i, buffer) in snap.tiles.enumerated() {
                    guard let buffer else { continue }
                    let y0 = CGFloat(i) * tileH
                    let y1 = min(snap.canvas.height, y0 + tileH)
                    guard y1 > y0 else { continue }

                    // Canvas rows → view points → NDC
                    let sy = canvasRect.height / snap.canvas.height
                    let top = canvasRect.minY + y0 * sy, bottom = canvasRect.minY + y1 * sy
                    func ndcX(_ x: CGFloat) -> Float { Float(x / bounds.width * 2 - 1) }
                    func ndcY(_ y: CGFloat) -> Float { Float(1 - y / bounds.height * 2) }

                    let bufH = CGFloat(CVPixelBufferGetHeight(buffer))
                    let bufW = CGFloat(CVPixelBufferGetWidth(buffer))
                    var u = Uniforms(
                        dstRect: SIMD4(ndcX(canvasRect.minX), ndcY(top), ndcX(canvasRect.maxX), ndcY(bottom)),
                        uvMax: SIMD2(Float(min(1, snap.canvas.width / bufW)), Float(min(1, (y1 - y0) / bufH))),
                        mode: 0)

                    let fmt = CVPixelBufferGetPixelFormatType(buffer)
                    if fmt == kCVPixelFormatType_32BGRA {
                        guard let t = texture(cache, buffer, plane: 0, .bgra8Unorm) else { continue }
                        textures.append(t)
                        u.mode = 2
                        enc.setFragmentTexture(CVMetalTextureGetTexture(t), index: 0)
                        enc.setFragmentTexture(CVMetalTextureGetTexture(t), index: 1)
                    } else {
                        guard CVPixelBufferGetPlaneCount(buffer) >= 2,
                              let y = texture(cache, buffer, plane: 0, .r8Unorm),
                              let c = texture(cache, buffer, plane: 1, .rg8Unorm) else { continue }
                        textures += [y, c]
                        u.mode = Self.isVideoRange(fmt) ? 1 : 0
                        enc.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0)
                        enc.setFragmentTexture(CVMetalTextureGetTexture(c), index: 1)
                    }
                    enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
            enc.endEncoding()
            cmd.addCompletedHandler { _ in _ = textures }
            cmd.present(drawable)
            cmd.commit()
        }

        private func texture(_ cache: CVMetalTextureCache, _ buf: CVPixelBuffer, plane: Int,
                             _ format: MTLPixelFormat) -> CVMetalTexture? {
            let planar = CVPixelBufferIsPlanar(buf)
            let w = planar ? CVPixelBufferGetWidthOfPlane(buf, plane) : CVPixelBufferGetWidth(buf)
            let h = planar ? CVPixelBufferGetHeightOfPlane(buf, plane) : CVPixelBufferGetHeight(buf)
            var tex: CVMetalTexture?
            let st = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buf, nil, format, w, h, plane, &tex)
            return st == kCVReturnSuccess ? tex : nil
        }

        private static func isVideoRange(_ f: OSType) -> Bool {
            f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || f == kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
                || f == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        }
    }
}
