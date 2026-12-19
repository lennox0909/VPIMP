import RealityKit
import SwiftUI

/// Native visionOS 3D Stereo Cinema Window (`WindowGroup`).
/// Resizes the 3D stereo video plane live as the user drags any of the 4 native window corners,
/// while keeping Apple's native System Environments (Moon) and Digital Crown immersion active.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var lastProxySize: Size3D = .zero

    var body: some View {
        GeometryReader3D { proxy in
            RealityView { content in
                // Unit 1x1 plane scaled live to match the window's exact physical bounds
                let mesh = MeshResource.generatePlane(width: 1.0, height: 1.0, cornerRadius: 0.015)

                let loadedGraph = await ImmersiveCinemaView.loadCompiledStereoMaterial()
                pipeline.stereoMaterial = loadedGraph

                if loadedGraph != nil {
                    viewModel.statusBanner = "原生環境 3D 模式（支援月球／旋鈕／角落縮放）"
                } else {
                    viewModel.statusBanner = "警告：立體著色器未載入，已退回單眼模式"
                }

                let initialMat: any RealityKit.Material = loadedGraph ?? UnlitMaterial(color: .black)
                let entity = ModelEntity(mesh: mesh, materials: [initialMat])
                let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)

                content.add(entity)
                self.screenEntity = entity
                self.lastProxySize = proxy.size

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

                viewModel.isStereoWindowOpen = true
                pipeline.start(viewModel: viewModel)
            } update: { content in
                // Explicitly read lastProxySize & videoAspectRatio so SwiftUI always invokes update on resize
                _ = lastProxySize
                guard let entity = screenEntity else { return }
                let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)
            }
            .onChange(of: proxy.size) { _, newSize in
                lastProxySize = newSize
            }
            .onChange(of: viewModel.videoAspectRatio) { _, _ in
                // Trigger RealityView update when a new video reports a different aspect ratio
                lastProxySize = proxy.size
            }
        }
        .ignoresSafeArea()
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            pipeline.stop(viewModel: viewModel)
            viewModel.isStereoWindowOpen = false
            // Only stop playback if the user closed this window directly (NOT when switching to Curved IMAX)
            let stillWantsNativeWindow = viewModel.aiSettings.useSystemEnvironment && viewModel.viewingMode == .aiStereo3D
            if stillWantsNativeWindow && !viewModel.isSwitchingDisplaySurface {
                viewModel.stopPlaybackAndSave()
            }
        }
        .onChange(of: viewModel.isControlWindowOpen) { _, isOpen in
            if !isOpen {
                pipeline.stop(viewModel: viewModel)
                viewModel.isStereoWindowOpen = false
                dismissWindow(id: IINAVisionApp.stereoWindowID)
            }
        }
        .onChange(of: viewModel.aiSettings.useSystemEnvironment) { _, useNative in
            if !useNative {
                pipeline.stop(viewModel: viewModel)
                viewModel.isStereoWindowOpen = false
                dismissWindow(id: IINAVisionApp.stereoWindowID)
            }
        }
    }

    private static func fitSize(container: SIMD3<Float>, aspect: Float) -> (width: Float, height: Float) {
        let maxW = max(0.25, container.x)
        let maxH = max(0.15, container.y)
        let safeAspect = max(0.5, min(3.0, aspect))
        if maxW / maxH > safeAspect {
            return (maxH * safeAspect, maxH)
        } else {
            return (maxW, maxW / safeAspect)
        }
    }
}
