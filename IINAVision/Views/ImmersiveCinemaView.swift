import CoreVideo
import RealityKit
import SwiftUI
import os

/// Coordinates real-time frames from Native4KHardwareEngine (and libmpv fallback) + AI DepthMapFrame
/// into StereoDIBRSynthesizer with frame coalescing so stale frames are dropped immediately.
@MainActor
final class StereoFramePipeline {
    let synthesizer = StereoDIBRSynthesizer()
    var stereoMaterial: ShaderGraphMaterial?
    private var hwListenerId: UUID?
    private var mpvListenerId: UUID?
    private let pendingFlag = OSAllocatedUnfairLock(initialState: false)

    func start(
        viewModel: SpatialPlayerViewModel
    ) {
        stop(viewModel: viewModel)
        synthesizer.resetDepthHistory()

        if let latest = viewModel.activeLatestPixelBuffer() {
            synthesizer.processFrame(
                videoPixelBuffer: latest.buffer,
                depthFrame: viewModel.latestDepthFrame,
                settings: viewModel.aiSettings,
                colorProfile: viewModel.videoColorProfile
            )
        }

        let scheduleUpload: @Sendable (SendablePixelBuffer) -> Void = { [weak self, weak viewModel] _ in
            guard let self else { return }
            let shouldRun = self.pendingFlag.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldRun else { return }

            Task { @MainActor [weak self, weak viewModel] in
                guard let self, let viewModel else { return }
                self.pendingFlag.withLock { $0 = false }
                if let latest = viewModel.activeLatestPixelBuffer() {
                    self.synthesizer.processFrame(
                        videoPixelBuffer: latest.buffer,
                        depthFrame: viewModel.latestDepthFrame,
                        settings: viewModel.aiSettings,
                        colorProfile: viewModel.videoColorProfile
                    )
                }
            }
        }

        hwListenerId = viewModel.hw4kEngine.addFrameListener(scheduleUpload)
        mpvListenerId = viewModel.mpvEngine.addFrameListener(scheduleUpload)
    }

    func stop(viewModel: SpatialPlayerViewModel) {
        if let id = hwListenerId {
            viewModel.hw4kEngine.removeFrameListener(id)
            hwListenerId = nil
        }
        if let id = mpvListenerId {
            viewModel.mpvEngine.removeFrameListener(id)
            mpvListenerId = nil
        }
        pendingFlag.withLock { $0 = false }
    }
}

/// visionOS ImmersiveSpace hosting the native 4K lossless GPU Stereo DIBR cinema screen
/// powered by AVSampleBufferVideoRenderer + Metal GPU YCbCr/Stereo Shader + CameraIndexSwitch.
struct ImmersiveCinemaView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var pivotEntity: Entity?
    @State private var screenEntity: ModelEntity?
    @State private var subtitleEntity: ViewAttachmentEntity?
    @State private var pipeline = StereoFramePipeline()

    // Direct hand-gesture state for moving (yaw/pitch) & resizing (scale) the curved IMAX screen
    @State private var dragStartYaw: Float?
    @State private var dragStartPitch: Float?
    @State private var magnifyStartScale: Float?

    var body: some View {
        RealityView { content, attachments in
            guard let mesh = SpatialCinemaMeshBuilder.buildScreenMesh(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                settings: viewModel.aiSettings
            ) else { return }

            let loadedGraph = await Self.loadCompiledStereoMaterial()
            pipeline.stereoMaterial = loadedGraph

            if loadedGraph != nil {
                viewModel.statusBanner = "雙眼立體著色器已啟用（1080p libmpv + GPU 立體渲染）"
            } else {
                viewModel.statusBanner = "警告：立體著色器未載入，已退回單眼模式"
            }

            let initialMat: any RealityKit.Material = loadedGraph ?? UnlitMaterial(color: .black)
            let pivot = Entity()
            let entity = ModelEntity(mesh: mesh, materials: [initialMat])
            entity.components.set(InputTargetComponent())
            entity.generateCollisionShapes(recursive: false)
            pivot.addChild(entity)

            if let subAttachment = attachments.entity(for: "subtitleOverlay") {
                pivot.addChild(subAttachment)
                self.subtitleEntity = subAttachment
                Self.positionSubtitle(subAttachment, settings: viewModel.aiSettings)
            }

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
                        // Fall through
                    }
                }
                var fallback = UnlitMaterial()
                fallback.color = .init(tint: .white, texture: .init(leftRes))
                entity?.model?.materials = [fallback]
            }

            if !viewModel.usingHardware4KEngine {
                viewModel.mpvEngine.attachRealityKitMode()
            }
            pipeline.start(viewModel: viewModel)
        } update: { _, _ in
            rebuildScreenGeometryIfNeeded()
        } attachments: {
            Attachment(id: "subtitleOverlay") {
                SubtitleAttachmentView(overlay: viewModel.activeSubtitle)
            }
        }
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .gesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if dragStartYaw == nil {
                        dragStartYaw = viewModel.aiSettings.screenYawDegrees
                        dragStartPitch = viewModel.aiSettings.screenPitchDegrees
                    }
                    let baseYaw = dragStartYaw ?? 0
                    let basePitch = dragStartPitch ?? 0
                    // Pinch-and-drag to move the curved screen anywhere around you (including overhead ceiling)
                    let deltaYaw = Float(-value.translation.width) * 0.12
                    let deltaPitch = Float(-value.translation.height) * 0.12
                    viewModel.aiSettings.screenYawDegrees = max(-180, min(180, baseYaw + deltaYaw))
                    viewModel.aiSettings.screenPitchDegrees = max(-30, min(90, basePitch + deltaPitch))
                }
                .onEnded { _ in
                    dragStartYaw = nil
                    dragStartPitch = nil
                    viewModel.persistCurrentState()
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if magnifyStartScale == nil {
                        magnifyStartScale = viewModel.aiSettings.screenScale
                    }
                    let baseScale = magnifyStartScale ?? 1.0
                    let nextScale = baseScale * Float(value.magnification)
                    viewModel.aiSettings.screenScale = max(0.55, min(2.0, nextScale))
                }
                .onEnded { _ in
                    magnifyStartScale = nil
                    viewModel.persistCurrentState()
                }
        )
        .onDisappear {
            pipeline.stop(viewModel: viewModel)
            viewModel.isImmersiveSpaceOpen = false
            // Only stop playback if the user exited the immersive space directly (NOT when switching to Planar Window)
            let stillWantsImmersive = !(viewModel.aiSettings.useSystemEnvironment && viewModel.viewingMode == .aiStereo3D)
            if stillWantsImmersive && !viewModel.isSwitchingDisplaySurface {
                viewModel.stopPlaybackAndSave()
            }
        }
        .onChange(of: viewModel.isControlWindowOpen) { _, isOpen in
            if !isOpen {
                pipeline.stop(viewModel: viewModel)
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

    private static func positionSubtitle(_ sub: Entity, settings: AIDepthSettings) {
        let dist = max(2.0, settings.screenDistance)
        let baseHeight: Float = 1.95 * settings.screenScale
        sub.position = SIMD3<Float>(0, -baseHeight * 0.38, -dist + 0.08)
        let scale = max(0.7, dist / 3.2) * settings.screenScale
        sub.scale = SIMD3<Float>(repeating: scale)
    }

    private func rebuildScreenGeometryIfNeeded() {
        guard let entity = screenEntity,
              let mesh = SpatialCinemaMeshBuilder.buildScreenMesh(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                settings: viewModel.aiSettings
              ) else { return }
        entity.model?.mesh = mesh
        entity.generateCollisionShapes(recursive: false)
        if let sub = subtitleEntity {
            Self.positionSubtitle(sub, settings: viewModel.aiSettings)
        }
    }

    static func loadCompiledStereoMaterial() async -> ShaderGraphMaterial? {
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

/// Crisp floating 3D subtitle view rendering ASS/SRT text and BluRay PGS bitmaps in front of the cinema screen.
private struct SubtitleAttachmentView: View {
    let overlay: ActiveSubtitleOverlay?

    var body: some View {
        Group {
            if let img = overlay?.image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 920, maxHeight: 180)
                    .shadow(color: .black.opacity(0.85), radius: 6, y: 2)
            } else if let text = overlay?.text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black, radius: 4, y: 1)
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .frame(width: 960, height: 180)
    }
}
