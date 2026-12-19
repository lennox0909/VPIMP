import RealityKit
import SwiftUI
import UIKit

/// Frameless floating 3D Stereo Cinema Window (`WindowGroup` with `.windowStyle(.plain)`).
/// Supports:
/// 1. Native visionOS System Environments (Moon / Mt. Hood / Yosemite) + Digital Crown immersion control
/// 2. Native visionOS window bottom-bar drag (move anywhere, including overhead ceiling)
/// 3. Native 4-corner resize handles + two-hand MagnifyGesture pinch-to-resize + quick size presets.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var currentWindowWidth: CGFloat = 1440
    @State private var pinchStartWidth: CGFloat?

    var body: some View {
        GeometryReader3D { proxy in
            RealityView { content in
                let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                let size = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                let mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.02)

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
                entity.model?.mesh = MeshResource.generatePlane(width: size.width, height: size.height, cornerRadius: 0.02)
            }
        }
        // Subtle nearly-transparent backing ensures visionOS hit-tests all 4 corners for native resize handles
        .background(Color.black.opacity(0.001))
        .contentShape(Rectangle())
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    if pinchStartWidth == nil {
                        pinchStartWidth = currentWindowWidth
                    }
                    let base = pinchStartWidth ?? currentWindowWidth
                    let targetW = max(640, min(2880, base * value.magnification))
                    resizeStereoWindow(width: targetW)
                }
                .onEnded { _ in
                    pinchStartWidth = nil
                }
        )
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
        .onChange(of: viewModel.requestedWindowScalePreset) { _, preset in
            guard let preset else { return }
            resizeStereoWindow(width: CGFloat(preset))
            viewModel.requestedWindowScalePreset = nil
        }
    }

    private func resizeStereoWindow(width: CGFloat) {
        let clampedW = max(640, min(2880, width))
        let safeAspect = CGFloat(max(0.5, min(3.0, viewModel.videoAspectRatio)))
        let targetH = max(360, clampedW / safeAspect)
        currentWindowWidth = clampedW

        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            // Target the stereo screen scene (skip the smaller control window)
            if ws.session.configuration.name == IINAVisionApp.stereoWindowID
                || ws.windows.contains(where: { $0.bounds.width >= 1000 || $0.rootViewController?.view.backgroundColor == .clear }) {
                ws.requestGeometryUpdate(.Vision(size: CGSize(width: clampedW, height: targetH))) { _ in }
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
