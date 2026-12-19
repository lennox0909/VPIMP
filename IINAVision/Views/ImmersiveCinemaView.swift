import CoreVideo
import RealityKit
import SwiftUI
import os

/// Coordinates real-time frames from MpvPlaybackEngine + AI DepthMapFrame into StereoDIBRSynthesizer
/// with frame coalescing so stale frames are dropped and latency stays near zero.
@MainActor
final class StereoFramePipeline {
    let synthesizer = StereoDIBRSynthesizer()
    var stereoMaterial: ShaderGraphMaterial?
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
/// powered by RealityKit's compiled CameraIndexSwitch ShaderGraphMaterial (separate Left & Right eye textures).
struct ImmersiveCinemaView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var pivotEntity: Entity?
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()

    var body: some View {
        RealityView { content in
            guard let mesh = SpatialCinemaMeshBuilder.buildScreenMesh(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                settings: viewModel.aiSettings
            ) else { return }

            let loadedGraph = await Self.loadCompiledStereoMaterial()
            pipeline.stereoMaterial = loadedGraph

            if loadedGraph != nil {
                viewModel.statusBanner = "雙眼立體著色器已啟用（左／右眼獨立渲染）"
            } else {
                viewModel.statusBanner = "警告：立體著色器未載入，已退回單眼模式"
            }

            let initialMat: any RealityKit.Material = loadedGraph ?? UnlitMaterial(color: .black)
            let pivot = Entity()
            let entity = ModelEntity(mesh: mesh, materials: [initialMat])
            pivot.addChild(entity)
            content.add(pivot)
            self.pivotEntity = pivot
            self.screenEntity = entity
            Self.applyTransform(to: pivot, settings: viewModel.aiSettings)

            let pipe = pipeline
            pipe.synthesizer.onStereoTexturesCreated = { [weak entity, weak pipe] leftRes, rightRes in
                guard let pipe else { return }
                if var sgm = pipe.stereoMaterial {
                    do {
                        try sgm.setParameter(name: "LeftTexture", value: .textureResource(leftRes))
                        try sgm.setParameter(name: "RightTexture", value: .textureResource(rightRes))
                        pipe.stereoMaterial = sgm
                        entity?.model?.materials = [sgm]
                        return
                    } catch {
                        // Fall through to fallback if parameter binding fails
                    }
                }
                var fallback = UnlitMaterial()
                fallback.color = .init(tint: .white, texture: .init(leftRes))
                entity?.model?.materials = [fallback]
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
            viewModel.isImmersiveSpaceOpen = false
        }
        .onChange(of: viewModel.isControlWindowOpen) { _, isOpen in
            if !isOpen {
                pipeline.stop(engine: viewModel.mpvEngine)
                Task {
                    await dismissImmersiveSpace()
                    viewModel.isImmersiveSpaceOpen = false
                }
            }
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
        .onChange(of: viewModel.aiSettings.screenPitchDegrees) { _, _ in
            updatePivotTransform()
        }
        .onChange(of: viewModel.aiSettings.screenYawDegrees) { _, _ in
            updatePivotTransform()
        }
        .onChange(of: viewModel.aiSettings.screenVerticalOffset) { _, _ in
            updatePivotTransform()
        }
        .onChange(of: viewModel.videoAspectRatio) { _, _ in
            rebuildScreenGeometryIfNeeded()
        }
    }

    private func updatePivotTransform() {
        guard let pivot = pivotEntity else { return }
        Self.applyTransform(to: pivot, settings: viewModel.aiSettings)
    }

    private static func applyTransform(to pivot: Entity, settings: AIDepthSettings) {
        let baseEyeY: Float = 1.45 + settings.screenVerticalOffset
        pivot.position = SIMD3<Float>(0, baseEyeY, 0)
        let pitchRad = settings.screenPitchDegrees * .pi / 180.0
        let yawRad = settings.screenYawDegrees * .pi / 180.0
        let yawQuat = simd_quatf(angle: yawRad, axis: SIMD3<Float>(0, 1, 0))
        let pitchQuat = simd_quatf(angle: pitchRad, axis: SIMD3<Float>(1, 0, 0))
        pivot.orientation = yawQuat * pitchQuat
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

    /// Loads the realitytool-compiled StereoCinemaMaterial.reality archive and extracts its
    /// CameraIndexSwitch ShaderGraphMaterial from the MaterialCarrier entity.
    private static func loadCompiledStereoMaterial() async -> ShaderGraphMaterial? {
        if let url = Bundle.main.url(forResource: "StereoCinemaMaterial", withExtension: "reality"),
           let root = try? await Entity(contentsOf: url) {
            if let mat = findShaderGraphMaterial(in: root) {
                return mat
            }
        }
        if let sgm = try? await ShaderGraphMaterial(
            named: "/Root/StereoCinemaMaterial",
            from: "StereoCinemaMaterial.usda",
            in: .main
        ) {
            return sgm
        }
        return nil
    }

    private static func findShaderGraphMaterial(in entity: Entity) -> ShaderGraphMaterial? {
        if let model = entity as? ModelEntity,
           let mat = model.model?.materials.compactMap({ $0 as? ShaderGraphMaterial }).first {
            return mat
        }
        for child in entity.children {
            if let found = findShaderGraphMaterial(in: child) {
                return found
            }
        }
        return nil
    }
}
