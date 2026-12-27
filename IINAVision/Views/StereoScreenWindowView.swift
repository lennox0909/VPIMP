import CoreVideo
import RealityKit
import SwiftUI
import UIKit
import os
import simd

/// Coordinates real-time frames from Native4KHardwareEngine (and libmpv fallback) + AI DepthMapFrame
/// into StereoDIBRSynthesizer with frame coalescing so stale frames are dropped immediately.
@MainActor
final class StereoFramePipeline {
    let synthesizer = StereoDIBRSynthesizer()
    var stereoMaterial: ShaderGraphMaterial?
    private var hwListenerId: UUID?
    private var mpvListenerId: UUID?
    private let pendingFlag = OSAllocatedUnfairLock(initialState: false)

    func start(viewModel: SpatialPlayerViewModel) {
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

/// Captures the exact `UIWindowScene` owning `StereoScreenWindowView` so geometry & aspect-ratio updates
/// target ONLY the playback window (never the Control UI window).
private struct WindowSceneAccessor: UIViewRepresentable {
    let onSceneResolved: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = SceneProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onSceneResolved = onSceneResolved
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let probe = uiView as? SceneProbeView {
            probe.onSceneResolved = onSceneResolved
            if let ws = probe.window?.windowScene {
                onSceneResolved(ws)
            }
        }
    }

    private final class SceneProbeView: UIView {
        var onSceneResolved: ((UIWindowScene) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let ws = window?.windowScene {
                onSceneResolved?(ws)
            }
        }
    }
}

/// Native visionOS 3D Stereo Planar Cinema Window (`WindowGroup` with `.windowStyle(.plain)`).
/// - Completely transparent background (zero grey glass, zero black borders)
/// - Automatically locks & updates the window's aspect ratio to match every video (`resizingRestrictions: .uniform`)
/// - Hosts Planar Cinema (`平面巨幕`) with native Moon Environment & Digital Crown built-in.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var lastProxySize: Size3D = .zero
    @State private var playbackWindowScene: UIWindowScene?

    var body: some View {
        ZStack {
            // Completely transparent background that still accepts native corner resize hit-testing
            Color.clear
                .contentShape(Rectangle())

            WindowSceneAccessor { ws in
                if playbackWindowScene !== ws {
                    playbackWindowScene = ws
                    viewModel.playbackWindowScene = ws
                    syncWindowAspectRatio(to: viewModel.videoAspectRatio, on: ws)
                }
            }
            .frame(width: 1, height: 1)

            GeometryReader3D { proxy in
                RealityView { content in
                    let mesh = MeshResource.generatePlane(width: 1.0, height: 1.0)
                    let loadedGraph = await Self.loadCompiledStereoMaterial()
                    pipeline.stereoMaterial = loadedGraph

                    if loadedGraph != nil {
                        viewModel.statusBanner = "雙眼立體著色器已啟用（原生環境＋旋鈕沉浸）"
                    } else {
                        viewModel.statusBanner = "警告：立體著色器未載入，已退回單眼模式"
                    }

                    let initialMat: any RealityKit.Material = loadedGraph ?? UnlitMaterial(color: .black)
                    let entity = ModelEntity(mesh: mesh, materials: [initialMat])
                    let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                    let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                    let forwardZ: Float = viewModel.keepControlBehindVideo ? 0.14 : 0.0
                    entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)
                    entity.position = SIMD3<Float>(0, 0, forwardZ)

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
                    viewModel.syncSubtitleRenderMode()
                    pipeline.start(viewModel: viewModel)
                } update: { content in
                    _ = lastProxySize
                    let keepBehind = viewModel.keepControlBehindVideo
                    guard let entity = screenEntity else { return }

                    let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                    let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                    let forwardZ: Float = keepBehind ? 0.14 : 0.0
                    entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)
                    entity.position = SIMD3<Float>(0, 0, forwardZ)
                }
                .frame(depth: 0)
                .onChange(of: proxy.size) { _, newSize in
                    lastProxySize = newSize
                }
                .onChange(of: viewModel.videoAspectRatio) { _, newAspect in
                    lastProxySize = proxy.size
                    if let ws = playbackWindowScene {
                        syncWindowAspectRatio(to: newAspect, on: ws)
                    }
                }
            }
            .frame(depth: 0)
        }
        .ignoresSafeArea()
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            closePlaybackSurface()
        }
        .onChange(of: scenePhase) { _, phase in
            // visionOS keeps a closed window's scene alive briefly; scenePhase is the reliable close signal
            if phase == .background {
                closePlaybackSurface()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { note in
            if let ws = note.object as? UIWindowScene, ws === playbackWindowScene {
                closePlaybackSurface()
            }
        }
        .onChange(of: viewModel.isControlWindowOpen) { _, isOpen in
            if !isOpen {
                pipeline.stop(viewModel: viewModel)
                viewModel.isStereoWindowOpen = false
                dismissWindow(id: IINAVisionApp.stereoWindowID)
            }
        }
    }

    private func closePlaybackSurface() {
        pipeline.stop(viewModel: viewModel)
        viewModel.isStereoWindowOpen = false
        viewModel.playbackWindowScene = nil
        if viewModel.currentURL != nil || viewModel.isPlaying {
            viewModel.stopPlaybackAndSave()
        }
    }

    private func syncWindowAspectRatio(to aspect: Float, on ws: UIWindowScene) {
        let safeAspect = CGFloat(max(0.4, min(3.5, aspect)))
        let existingW = ws.windows.first?.bounds.width ?? 1440
        let currentW = max(720, existingW)
        let targetH = max(300, currentW / safeAspect)
        ws.requestGeometryUpdate(
            .Vision(
                size: CGSize(width: currentW, height: targetH),
                resizingRestrictions: .uniform
            )
        ) { _ in }
    }

    /// Video plane is inset inside the window so native move bar & corner resize handles are never covered.
    private static let chromeInsetFactor: Float = 0.90

    private static func fitSize(container: SIMD3<Float>, aspect: Float) -> (width: Float, height: Float) {
        let maxW = max(0.25, container.x * chromeInsetFactor)
        let maxH = max(0.15, container.y * chromeInsetFactor)
        let safeAspect = max(0.4, min(3.5, aspect))
        if maxW / maxH > safeAspect {
            return (maxH * safeAspect, maxH)
        } else {
            return (maxW, maxW / safeAspect)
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
