import RealityKit
import SwiftUI
import UIKit
import simd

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

/// Native visionOS 3D Stereo Cinema Window (`WindowGroup` with `.windowStyle(.plain)`).
/// - Completely transparent background (zero grey glass, zero black borders)
/// - Automatically locks & updates the window's aspect ratio to match every video (`resizingRestrictions: .uniform`)
/// - Hosts BOTH Planar Cinema (`平面巨幕`) and Curved IMAX (`弧形巨幕`) with native Moon Environment & Digital Crown built-in.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var lastProxySize: Size3D = .zero
    @State private var builtMode: SpatialViewingMode = .aiStereo3D
    @State private var playbackWindowScene: UIWindowScene?

    var body: some View {
        ZStack {
            // Completely transparent background that still accepts native corner resize hit-testing
            Color.clear
                .contentShape(Rectangle())

            WindowSceneAccessor { ws in
                if playbackWindowScene !== ws {
                    playbackWindowScene = ws
                    syncWindowAspectRatio(to: viewModel.videoAspectRatio, on: ws)
                }
            }
            .frame(width: 1, height: 1)

            GeometryReader3D { proxy in
                RealityView { content in
                    let initialMode = viewModel.viewingMode
                    let mesh = Self.buildUnitScreenMesh(mode: initialMode)
                    self.builtMode = initialMode

                    let loadedGraph = await ImmersiveCinemaView.loadCompiledStereoMaterial()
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
                    entity.scale = SIMD3<Float>(fit.width, fit.height, fit.width)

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
                    let currentMode = viewModel.viewingMode
                    guard let entity = screenEntity else { return }

                    if builtMode != currentMode {
                        entity.model?.mesh = Self.buildUnitScreenMesh(mode: currentMode)
                        DispatchQueue.main.async {
                            builtMode = currentMode
                        }
                    }

                    let bounds = content.convert(proxy.frame(in: .local), from: .local, to: .scene)
                    let fit = Self.fitSize(container: bounds.extents, aspect: viewModel.videoAspectRatio)
                    entity.scale = SIMD3<Float>(fit.width, fit.height, fit.width)
                }
                .onChange(of: proxy.size) { _, newSize in
                    lastProxySize = newSize
                }
                .onChange(of: viewModel.videoAspectRatio) { _, newAspect in
                    lastProxySize = proxy.size
                    if let ws = playbackWindowScene {
                        syncWindowAspectRatio(to: newAspect, on: ws)
                    }
                }
                .onChange(of: viewModel.viewingMode) { _, _ in
                    lastProxySize = proxy.size
                }
            }

            // Isolated foreground 3D subtitle layer: completely decoupled from StereoScreenWindowView.body
            // so subtitle text changes & finger dragging NEVER re-evaluate RealityView or cause frame drops.
            FloatingSubtitleOverlay(viewModel: viewModel)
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

    /// Builds a unit-normalized (-0.5...0.5 in X & Y) mesh for either Planar Cinema or Curved IMAX.
    private static func buildUnitScreenMesh(mode: SpatialViewingMode) -> MeshResource {
        if mode == .aiStereo3D {
            return MeshResource.generatePlane(width: 1.0, height: 1.0)
        }

        let gw = 40
        let gh = 20
        let arcDepth: Float = 0.05

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(gw * gh)
        var uvs = [SIMD2<Float>]()
        uvs.reserveCapacity(gw * gh)

        for gy in 0..<gh {
            let v = Float(gy) / Float(gh - 1)
            let y = 0.5 - v
            let texV = 1.0 - v
            for gx in 0..<gw {
                let u = Float(gx) / Float(gw - 1)
                let nx = (u - 0.5) * 2.0
                let x = u - 0.5
                // Edges sit flush at z=0 while center curves gently back, never protruding over corner handles
                let z = -(1.0 - nx * nx) * arcDepth
                positions.append(SIMD3<Float>(x, y, z))
                uvs.append(SIMD2<Float>(u, texV))
            }
        }

        var indices = [UInt32]()
        indices.reserveCapacity((gw - 1) * (gh - 1) * 6)
        for gy in 0..<(gh - 1) {
            for gx in 0..<(gw - 1) {
                let tl = UInt32(gy * gw + gx)
                let tr = tl + 1
                let bl = UInt32((gy + 1) * gw + gx)
                let br = bl + 1
                indices.append(tl)
                indices.append(bl)
                indices.append(tr)
                indices.append(tr)
                indices.append(bl)
                indices.append(br)
            }
        }

        var descriptor = MeshDescriptor(name: "IINACurvedWindowScreen")
        descriptor.positions = MeshBuffer(positions)
        descriptor.textureCoordinates = MeshBuffer(uvs)
        descriptor.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [descriptor])) ?? MeshResource.generatePlane(width: 1.0, height: 1.0)
    }
}

/// Isolated subtitle overlay container so observing `floatingSubtitleText` never invalidates `RealityView`.
/// Keeps the full-window GeometryReader flat at z=0 (zero full-screen 3D overdraw) and elevates ONLY
/// the compact subtitle pill itself to z=+40pt without mounting/unmounting the layer between lines.
private struct FloatingSubtitleOverlay: View {
    let viewModel: SpatialPlayerViewModel

    var body: some View {
        let isVisible = viewModel.shouldUseFloating3DSubtitle && !viewModel.floatingSubtitleText.isEmpty
        GeometryReader { geo in
            Floating3DSubtitleView(
                text: viewModel.floatingSubtitleText,
                isVisible: isVisible,
                containerSize: geo.size,
                savedOffsetX: viewModel.aiSettings.subtitleOffsetX,
                savedOffsetY: viewModel.aiSettings.subtitleOffsetY,
                onCommitOffset: { newX, newY in
                    viewModel.aiSettings.subtitleOffsetX = newX
                    viewModel.aiSettings.subtitleOffsetY = newY
                    viewModel.persistCurrentState()
                }
            )
        }
    }
}

/// Crisp floating 3D foreground subtitle pill positioned +40pt in front (+Z) of the stereo screen.
/// Uses local `@State` during dragging so RealityView is never invalidated mid-gesture.
private struct Floating3DSubtitleView: View {
    let text: String
    let isVisible: Bool
    let containerSize: CGSize
    let savedOffsetX: Float
    let savedOffsetY: Float
    let onCommitOffset: (Float, Float) -> Void

    @State private var activeOffsetX: Float?
    @State private var activeOffsetY: Float?
    @State private var dragStartX: Float?
    @State private var dragStartY: Float?
    @State private var isDragging = false

    private var currentX: Float { activeOffsetX ?? savedOffsetX }
    private var currentY: Float { activeOffsetY ?? savedOffsetY }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if dragStartX == nil {
                    dragStartX = currentX
                    dragStartY = currentY
                    isDragging = true
                }
                let baseX = dragStartX ?? savedOffsetX
                let baseY = dragStartY ?? savedOffsetY
                let w = max(200.0, Float(containerSize.width))
                let h = max(120.0, Float(containerSize.height))
                let dx = Float(value.translation.width) / w
                let dy = Float(-value.translation.height) / h
                activeOffsetX = max(-0.42, min(0.42, baseX + dx))
                activeOffsetY = max(-0.42, min(0.42, baseY + dy))
            }
            .onEnded { _ in
                let finalX = activeOffsetX ?? savedOffsetX
                let finalY = activeOffsetY ?? savedOffsetY
                dragStartX = nil
                dragStartY = nil
                isDragging = false
                activeOffsetX = nil
                activeOffsetY = nil
                onCommitOffset(finalX, finalY)
            }
    }

    var body: some View {
        let bgColor: Color = isDragging ? Color.blue.opacity(0.55) : Color.black.opacity(0.68)
        let borderColor: Color = isDragging ? Color.white.opacity(0.85) : Color.clear
        let fontSize = max(18, min(42, containerSize.width * 0.028))

        Text(text.isEmpty ? " " : text)
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(bgColor, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(borderColor, lineWidth: 1.5)
            )
            .frame(maxWidth: containerSize.width * 0.85)
            .hoverEffect(.highlight)
            .gesture(dragGesture)
            .onTapGesture(count: 2) {
                activeOffsetX = nil
                activeOffsetY = nil
                onCommitOffset(0.0, -0.36)
            }
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .offset(z: 40)
            .position(
                x: containerSize.width * (0.5 + CGFloat(currentX)),
                y: containerSize.height * (0.5 - CGFloat(currentY))
            )
    }
}
