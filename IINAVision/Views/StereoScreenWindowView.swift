import RealityKit
import SwiftUI

/// Native visionOS 3D Stereo Cinema Window (`WindowGroup`).
/// Uses standard visionOS window chrome so all 4 native corner resize handles and the bottom
/// drag/close bar work out of the box, while keeping Apple's native System Environments (Moon)
/// and top-right Digital Crown immersion control 100% active.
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
                let mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.015)

                let loadedGraph = await ImmersiveCinemaView.loadCompiledStereoMaterial()
                pipeline.stereoMaterial = loadedGraph

                if loadedGraph != nil {
                    viewModel.statusBanner = "原生環境 3D 模式（支援月球／旋鈕／角落縮放）"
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
                entity.model?.mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.015)
            }
        }
        .ignoresSafeArea()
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
