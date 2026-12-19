import CoreVideo
import Metal
import MetalKit
import SwiftUI

/// GPU-accelerated 2D video surface displaying IOSurface CVPixelBuffers from MpvPlaybackEngine.
struct MpvVideoSurfaceView: UIViewRepresentable {
    let engine: MpvPlaybackEngine

    func makeCoordinator() -> Coordinator {
        Coordinator(engine: engine)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.framebufferOnly = true
        view.delegate = context.coordinator
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        uiView.setNeedsDisplay()
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let engine: MpvPlaybackEngine
        private weak var mtkView: MTKView?
        private var listenerId: UUID?

        private var device: MTLDevice?
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var textureCache: CVMetalTextureCache?

        init(engine: MpvPlaybackEngine) {
            self.engine = engine
            super.init()
        }

        func attach(to view: MTKView) {
            self.mtkView = view
            guard let dev = view.device else { return }
            self.device = dev
            self.commandQueue = dev.makeCommandQueue()
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
            self.pipelineState = Self.buildPipeline(device: dev, pixelFormat: view.colorPixelFormat)

            listenerId = engine.addFrameListener { [weak view] _ in
                DispatchQueue.main.async {
                    view?.setNeedsDisplay()
                }
            }
            view.setNeedsDisplay()
        }

        func detach() {
            if let id = listenerId {
                engine.removeFrameListener(id)
                listenerId = nil
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()
        }

        func draw(in view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let renderPass = view.currentRenderPassDescriptor,
                  let commandQueue,
                  let pipelineState,
                  let textureCache,
                  let (pixelBuffer, _) = engine.latestPixelBuffer() else {
                return
            }

            let texW = CVPixelBufferGetWidth(pixelBuffer)
            let texH = CVPixelBufferGetHeight(pixelBuffer)
            guard texW > 0, texH > 0 else { return }

            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                textureCache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                texW,
                texH,
                0,
                &cvTex
            )
            guard status == kCVReturnSuccess,
                  let cvTex,
                  let videoTexture = CVMetalTextureGetTexture(cvTex) else {
                return
            }

            // Aspect-fit scaling into current drawable
            let viewW = Float(max(1, view.drawableSize.width))
            let viewH = Float(max(1, view.drawableSize.height))
            let videoAspect = Float(texW) / Float(texH)
            let viewAspect = viewW / viewH

            var scale = SIMD2<Float>(1.0, 1.0)
            if videoAspect > viewAspect {
                scale.y = viewAspect / videoAspect
            } else {
                scale.x = videoAspect / viewAspect
            }

            guard let cmdBuf = commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: renderPass) else {
                return
            }

            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
            encoder.setFragmentTexture(videoTexture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            cmdBuf.present(drawable)
            cmdBuf.commit()
        }

        private static func buildPipeline(device: MTLDevice, pixelFormat: MTLPixelFormat) -> MTLRenderPipelineState? {
            let source = """
            #include <metal_stdlib>
            using namespace metal;

            struct VertexOut {
                float4 position [[position]];
                float2 texCoord;
            };

            vertex VertexOut mpvQuadVertex(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
                const float2 positions[4] = {
                    float2(-1.0, -1.0),
                    float2( 1.0, -1.0),
                    float2(-1.0,  1.0),
                    float2( 1.0,  1.0)
                };
                const float2 uvs[4] = {
                    float2(0.0, 1.0),
                    float2(1.0, 1.0),
                    float2(0.0, 0.0),
                    float2(1.0, 0.0)
                };
                VertexOut out;
                out.position = float4(positions[vid] * scale, 0.0, 1.0);
                out.texCoord = uvs[vid];
                return out;
            }

            fragment float4 mpvQuadFragment(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
                constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
                float4 c = tex.sample(s, in.texCoord);
                return float4(c.rgb, 1.0);
            }
            """
            guard let library = try? device.makeLibrary(source: source, options: nil),
                  let vfn = library.makeFunction(name: "mpvQuadVertex"),
                  let ffn = library.makeFunction(name: "mpvQuadFragment") else {
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.colorAttachments[0].pixelFormat = pixelFormat
            return try? device.makeRenderPipelineState(descriptor: desc)
        }
    }
}
