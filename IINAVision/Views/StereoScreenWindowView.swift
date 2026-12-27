import CoreVideo
import RealityKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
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
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var lastProxySize: Size3D = .zero
    @State private var playbackWindowScene: UIWindowScene?
    @State private var showBottomControls: Bool = true
    @State private var show3DPopover: Bool = false
    @State private var showSubtitleImporter: Bool = false

    @AppStorage("io.iina.vision.control_window_style") private var windowStyleRaw: String = "暗色系"
    @AppStorage("io.iina.vision.control_window_opacity") private var playbackWindowOpacity: Double = 0.85

    private var isDarkStyle: Bool { windowStyleRaw != "標準玻璃" }
    private var effectiveOrnamentOpacity: Double { max(0.25, min(1.0, playbackWindowOpacity)) }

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
                    entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)
                    entity.position = .zero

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
                    guard let entity = screenEntity else { return }

                    let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                    let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                    entity.scale = SIMD3<Float>(fit.width, fit.height, 1.0)
                    entity.position = .zero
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
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) {
                showBottomControls.toggle()
            }
        }
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .ornament(
            visibility: showBottomControls ? .visible : .hidden,
            attachmentAnchor: .scene(.bottom),
            contentAlignment: .top
        ) {
            bottomPlaybackOrnament
                .padding(.top, 18)
        }
        .fileImporter(
            isPresented: $showSubtitleImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadExternalSubtitleFile(url: url)
            }
        }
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
            if !isOpen, !viewModel.isMainWindowMinimizedForCinema {
                pipeline.stop(viewModel: viewModel)
                viewModel.isStereoWindowOpen = false
                dismissWindow(id: IINAVisionApp.stereoWindowID)
            }
        }
    }

    private var bottomPlaybackOrnament: some View {
        VStack(spacing: 8) {
            PlaybackTimelineBar(viewModel: viewModel)

            HStack(spacing: 12) {
                Button { viewModel.seekRelative(-10) } label: {
                    Image(systemName: "gobackward.10")
                }
                Button { viewModel.togglePlayPause() } label: {
                    Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                }
                Button { viewModel.seekRelative(10) } label: {
                    Image(systemName: "goforward.10")
                }

                Divider()
                    .frame(height: 18)

                Button {
                    show3DPopover.toggle()
                } label: {
                    Label(viewModel.aiSettings.isAIEnabled ? "AI 3D" : "2D", systemImage: "view.3d")
                        .font(.subheadline.weight(.medium))
                }
                .tint(viewModel.aiSettings.isAIEnabled ? .blue : .secondary)
                .popover(isPresented: $show3DPopover, arrowEdge: .bottom) {
                    quick3DSettingsPopover
                }

                Spacer(minLength: 8)

                if !viewModel.audioTracks.isEmpty {
                    Menu {
                        ForEach(viewModel.audioTracks) { track in
                            Button {
                                viewModel.selectAudioTrack(track.id)
                            } label: {
                                if track.id == viewModel.selectedAudioTrackId {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    } label: {
                        Label("音軌", systemImage: "waveform")
                            .font(.subheadline)
                    }
                }

                Menu {
                    Button {
                        showSubtitleImporter = true
                    } label: {
                        Label("載入外掛字幕檔...", systemImage: "doc.badge.plus")
                    }
                    Divider()
                    Button {
                        viewModel.selectSubtitleTrack(0)
                    } label: {
                        if viewModel.selectedSubtitleTrackId == 0 {
                            Label("關閉字幕", systemImage: "checkmark")
                        } else {
                            Text("關閉字幕")
                        }
                    }
                    ForEach(viewModel.subtitleTracks) { track in
                        Button {
                            viewModel.selectSubtitleTrack(track.id)
                        } label: {
                            if track.id == viewModel.selectedSubtitleTrackId {
                                Label(track.displayName, systemImage: "checkmark")
                            } else {
                                Text(track.displayName)
                            }
                        }
                    }
                } label: {
                    Label("字幕", systemImage: "captions.bubble")
                        .font(.subheadline)
                }

                Menu {
                    ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button("\(String(format: "%.2gx", rate))") {
                            viewModel.setPlaybackRate(rate)
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", viewModel.playbackRate))
                        .font(.subheadline.weight(.semibold))
                }

                Divider()
                    .frame(height: 18)

                Button {
                    if viewModel.isControlWindowOpen {
                        viewModel.isMainWindowMinimizedForCinema = true
                        dismissWindow(id: IINAVisionApp.mainWindowID)
                    } else {
                        viewModel.isMainWindowMinimizedForCinema = false
                        openWindow(id: IINAVisionApp.mainWindowID)
                    }
                } label: {
                    Label(
                        viewModel.isControlWindowOpen ? "隱藏主選單" : "主選單",
                        systemImage: viewModel.isControlWindowOpen ? "rectangle.compress.vertical" : "sidebar.left"
                    )
                    .font(.subheadline)
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showBottomControls = false
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .help("隱藏控制列（點擊影片畫面可再次顯示）")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(width: 720)
        .background {
            if isDarkStyle {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(white: 0.05).opacity(max(0.18, playbackWindowOpacity * 0.92)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(Color.white.opacity(0.10 * effectiveOrnamentOpacity), lineWidth: 1)
                    )
            } else {
                Color.clear
                    .glassBackgroundEffect(in: .rect(cornerRadius: 24))
                    .opacity(effectiveOrnamentOpacity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .opacity(effectiveOrnamentOpacity)
        .preferredColorScheme(isDarkStyle ? .dark : nil)
    }

    private var quick3DSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Toggle("AI 3D", isOn: $viewModel.aiSettings.isAIEnabled.animation(.easeInOut(duration: 0.2)))
                    .fixedSize()
                Toggle("暗房", isOn: $viewModel.aiSettings.dimSurroundings)
                    .fixedSize()
            }
            .toggleStyle(.switch)

            Picker("畫質", selection: Binding(
                get: { viewModel.aiSettings.resolutionCap },
                set: { viewModel.setResolutionCap($0) }
            )) {
                ForEach(PlaybackResolutionCap.allCases) { cap in
                    Text(cap.shortLabel).tag(cap)
                }
            }
            .pickerStyle(.segmented)

            if viewModel.aiSettings.isAIEnabled {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("景深 \(Int(viewModel.aiSettings.depthStrength * 100))%")
                            .font(.caption2).foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.depthStrength, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("焦點 \(Int(viewModel.aiSettings.convergence * 100))%")
                            .font(.caption2).foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.convergence, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("平滑 \(Int(viewModel.aiSettings.temporalSmoothing * 100))%")
                            .font(.caption2).foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.temporalSmoothing, in: 0.1...0.9)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private func closePlaybackSurface() {
        pipeline.stop(viewModel: viewModel)
        viewModel.isStereoWindowOpen = false
        viewModel.playbackWindowScene = nil
        if viewModel.currentURL != nil || viewModel.isPlaying {
            viewModel.stopPlaybackAndSave()
        }
        if !viewModel.isControlWindowOpen {
            viewModel.isMainWindowMinimizedForCinema = false
            openWindow(id: IINAVisionApp.mainWindowID)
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
