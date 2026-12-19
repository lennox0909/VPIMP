import CoreVideo
import Metal
import RealityKit
import SwiftUI
import os

/// Streams IOSurface CVPixelBuffers from MpvPlaybackEngine into a RealityKit LowLevelTexture
/// with frame coalescing so stale frames are dropped immediately and never build up latency.
@MainActor
final class RealityVideoTextureBridge {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?

    private var lowLevelTexture: LowLevelTexture?
    private var currentWidth: Int = 0
    private var currentHeight: Int = 0
    private var listenerId: UUID?
    private let pendingUpload = OSAllocatedUnfairLock(initialState: false)

    var onTextureResourceChanged: ((TextureResource) -> Void)?

    init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let dev {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        }
    }

    func start(engine: MpvPlaybackEngine) {
        stop(engine: engine)
        if let latest = engine.latestPixelBuffer() {
            uploadFrame(latest.buffer)
        }
        listenerId = engine.addFrameListener { [weak self, weak engine] _ in
            guard let self else { return }
            let shouldSchedule = self.pendingUpload.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldSchedule else { return }
            Task { @MainActor [weak self, weak engine] in
                guard let self else { return }
                self.pendingUpload.withLock { $0 = false }
                if let latest = engine?.latestPixelBuffer() {
                    self.uploadFrame(latest.buffer)
                }
            }
        }
    }

    func stop(engine: MpvPlaybackEngine) {
        if let id = listenerId {
            engine.removeFrameListener(id)
            listenerId = nil
        }
        pendingUpload.withLock { $0 = false }
    }

    private func uploadFrame(_ pixelBuffer: CVPixelBuffer) {
        guard let commandQueue, let textureCache else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        if lowLevelTexture == nil || currentWidth != width || currentHeight != height {
            let desc = LowLevelTexture.Descriptor(
                textureType: .type2D,
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                depth: 1,
                mipmapLevelCount: 1,
                textureUsage: [.shaderRead, .shaderWrite]
            )
            guard let llt = try? LowLevelTexture(descriptor: desc),
                  let resource = try? TextureResource(from: llt) else {
                return
            }
            self.lowLevelTexture = llt
            self.currentWidth = width
            self.currentHeight = height
            onTextureResourceChanged?(resource)
        }

        guard let llt = lowLevelTexture else { return }

        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTex
        )
        guard status == kCVReturnSuccess,
              let cvTex,
              let srcTex = CVMetalTextureGetTexture(cvTex),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            return
        }

        let dstTex = llt.replace(using: cmdBuf)
        blit.copy(
            from: srcTex,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: dstTex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        cmdBuf.commit()
    }
}

/// visionOS ImmersiveSpace hosting the live zero-allocation AI-displaced 96x54 3D stereo cinema screen.
struct ImmersiveCinemaView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @State private var screenEntity: ModelEntity?
    @State private var dynamicMesh: CinemaLowLevelMesh?
    @State private var textureBridge = RealityVideoTextureBridge()

    var body: some View {
        RealityView { content in
            if let cinemaMesh = CinemaLowLevelMesh() {
                cinemaMesh.update(
                    mode: viewModel.viewingMode,
                    aspectRatio: viewModel.videoAspectRatio,
                    depthGrid: viewModel.depthGrid,
                    settings: viewModel.aiSettings
                )
                var material = UnlitMaterial()
                material.color = .init(tint: .black)
                let entity = ModelEntity(mesh: cinemaMesh.meshResource, materials: [material])
                content.add(entity)
                self.dynamicMesh = cinemaMesh
                self.screenEntity = entity

                textureBridge.onTextureResourceChanged = { [weak entity] resource in
                    var mat = UnlitMaterial()
                    mat.color = .init(tint: .white, texture: .init(resource))
                    entity?.model?.materials = [mat]
                }
                viewModel.mpvEngine.attachRealityKitMode()
                textureBridge.start(engine: viewModel.mpvEngine)
            }
        } update: { _ in
            refreshMeshInPlace()
        }
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            textureBridge.stop(engine: viewModel.mpvEngine)
        }
        .onChange(of: viewModel.depthUpdateCounter) { _, _ in
            refreshMeshInPlace()
        }
        .onChange(of: viewModel.viewingMode) { _, _ in
            refreshMeshInPlace()
        }
        .onChange(of: viewModel.aiSettings) { _, _ in
            refreshMeshInPlace()
        }
        .onChange(of: viewModel.videoAspectRatio) { _, _ in
            refreshMeshInPlace()
        }
    }

    private func refreshMeshInPlace() {
        dynamicMesh?.update(
            mode: viewModel.viewingMode,
            aspectRatio: viewModel.videoAspectRatio,
            depthGrid: viewModel.depthGrid,
            settings: viewModel.aiSettings
        )
    }
}
