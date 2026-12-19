import RealityKit
import SwiftUI

/// Frameless floating 3D Stereo Cinema Window (`WindowGroup` with `.windowStyle(.plain)`).
/// Because it runs as a visionOS Window rather than an ImmersiveSpace:
/// 1. Apple's native System Environments (Moon / Mt. Hood / Yosemite / Bora Bora) stay 100% active!
/// 2. Rotating the Vision Pro's top-right Digital Crown natively adjusts Environment immersion (0%–100%)!
/// 3. Users can freely drag the 3D screen anywhere (including overhead onto the ceiling) and resize it.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()

    var body: some View {
        GeometryReader3D { proxy in
            RealityView { content in
                let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                let size = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                let mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.025)

                let loadedGraph = await ImmersiveCinemaView.loadCompiledStereoMaterial()
                pipeline.stereoMaterial = loadedGraph

                if loadedGraph != nil {
                    viewModel.statusBanner = "原生環境 3D 模式（支援月球／旋鈕調整沉浸度）"
                } else {
                    viewModel.statusBanner = "警告：立體著色器未載入，已退回單眼模式"
                }

                let initialMat: any RealityKit.Material = loadedGraph ?? UnlitMaterial(color: .black)
                let entity = ModelEntity(mesh: mesh, materials: [initialMat])
                content.add(entity)
                self.screenEntity = entity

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
                guard let entity = screenEntity else { return }
                let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                let size = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                entity.model?.mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.025)
            }
        }
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 270, maxHeight: .infinity)
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            pipeline.stop(viewModel: viewModel)
            viewModel.isStereoWindowOpen = false
            if !viewModel.isSwitchingDisplaySurface {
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
        let maxW = max(0.3, container.x)
        let maxH = max(0.2, container.y)
        let safeAspect = max(0.5, min(3.0, aspect))
        if maxW / maxH > safeAspect {
            return (maxH * safeAspect, maxH)
        } else {
            return (maxW, maxW / safeAspect)
        }
    }
}
