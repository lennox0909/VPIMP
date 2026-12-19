import CoreVideo
import RealityKit
import SwiftUI
import os

/// Coordinates real-time frames from MpvPlaybackEngine + AI DepthMapFrame into StereoDIBRSynthesizer
/// with frame coalescing so stale frames are dropped and latency stays near zero.
@MainActor
final class StereoFramePipeline {
    let synthesizer = StereoDIBRSynthesizer()
    private var listenerId: UUID?
    private let pendingFlag = OSAllocatedUnfairLock(initialState: false)

    func start(
        engine: MpvPlaybackEngine,
        depthProvider: @escaping @MainActor () -> DepthMapFrame?,
        settingsProvider: @escaping @MainActor () -> AIDepthSettings
    ) {
        stop(engine: engine)
        synthesizer.resetDepthHistory()

        if let latest = engine.latestPixelBuffer() {
            synthesizer.processFrame(
                videoPixelBuffer: latest.buffer,
                depthFrame: depthProvider(),
                settings: settingsProvider()
            )
        }

        listenerId = engine.addFrameListener { [weak self, weak engine] _ in
            guard let self else { return }
            let shouldRun = self.pendingFlag.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldRun else { return }

            Task { @MainActor [weak self, weak engine] in
                guard let self else { return }
                self.pendingFlag.withLock { $0 = false }
                if let latest = engine?.latestPixelBuffer() {
                    self.synthesizer.processFrame(
                        videoPixelBuffer: latest.buffer,
                        depthFrame: depthProvider(),
                        settings: settingsProvider()
                    )
                }
            }
        }
    }

    func stop(engine: MpvPlaybackEngine) {
        if let id = listenerId {
            engine.removeFrameListener(id)
            listenerId = nil
        }
        pendingFlag.withLock { $0 = false }
    }
}

/// visionOS ImmersiveSpace hosting the CineUltra-style per-pixel GPU Stereo DIBR cinema screen
/// powered by RealityKit's CameraIndexSwitch ShaderGraphMaterial (separate Left & Right eye textures).
struct ImmersiveCinemaView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @State private var screenEntity: ModelEntity?
    @State private var stereoMaterial: ShaderGraphMaterial?
    @State private var pipeline = StereoFramePipeline()

    var body: some View {
        RealityView { content in
            guard let mesh = SpatialCinemaMeshBuilder.buildScreenMesh(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                settings: viewModel.aiSettings
            ) else { return }

            var initialMat: any RealityKit.Material = UnlitMaterial(color: .black)
            var loadedGraph: ShaderGraphMaterial?
            do {
                let sgm = try await ShaderGraphMaterial(
                    named: "/Root/StereoCinemaMaterial",
                    from: "StereoCinemaMaterial.reality",
                    in: .main
                )
                loadedGraph = sgm
                initialMat = sgm
                viewModel.statusBanner = "雙眼立體著色器已啟用（左／右眼獨立渲染）"
            } catch {
                viewModel.statusBanner = "立體材質載入失敗：\(error.localizedDescription)"
            }

            let entity = ModelEntity(mesh: mesh, materials: [initialMat])
            content.add(entity)
            self.screenEntity = entity
            self.stereoMaterial = loadedGraph

            pipeline.synthesizer.onStereoTexturesCreated = { [weak entity] leftRes, rightRes in
                if var sgm = self.stereoMaterial {
                    try? sgm.setParameter(name: "LeftTexture", value: .textureResource(leftRes))
                    try? sgm.setParameter(name: "RightTexture", value: .textureResource(rightRes))
                    self.stereoMaterial = sgm
                    entity?.model?.materials = [sgm]
                } else {
                    var fallback = UnlitMaterial()
                    fallback.color = .init(tint: .white, texture: .init(leftRes))
                    entity?.model?.materials = [fallback]
                }
            }

            viewModel.mpvEngine.attachRealityKitMode()
            pipeline.start(
                engine: viewModel.mpvEngine,
                depthProvider: { viewModel.latestDepthFrame },
                settingsProvider: { viewModel.aiSettings }
            )
        } update: { _ in
            rebuildScreenGeometryIfNeeded()
        }
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            pipeline.stop(engine: viewModel.mpvEngine)
        }
        .onChange(of: viewModel.viewingMode) { _, _ in
            rebuildScreenGeometryIfNeeded()
        }
        .onChange(of: viewModel.aiSettings.screenDistance) { _, _ in
            rebuildScreenGeometryIfNeeded()
        }
        .onChange(of: viewModel.aiSettings.screenScale) { _, _ in
            rebuildScreenGeometryIfNeeded()
        }
        .onChange(of: viewModel.videoAspectRatio) { _, _ in
            rebuildScreenGeometryIfNeeded()
        }
    }

    private func rebuildScreenGeometryIfNeeded() {
        guard let entity = screenEntity,
              let mesh = SpatialCinemaMeshBuilder.buildScreenMesh(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                settings: viewModel.aiSettings
              ) else { return }
        entity.model?.mesh = mesh
    }
}
