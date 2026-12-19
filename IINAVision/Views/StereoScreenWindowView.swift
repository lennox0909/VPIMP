import RealityKit
import SwiftUI
import simd

/// Native visionOS 3D Stereo Cinema Window (`WindowGroup`).
/// Hosts BOTH Planar Cinema (`平面巨幕`) and Curved IMAX (`弧形巨幕`) right inside the native window so:
/// 1. Apple's native System Environments (Moon / Mt. Hood / Yosemite) & Digital Crown immersion are ALWAYS built-in.
/// 2. Switching between Planar and Curved is instantaneous (never turns black).
/// 3. Native 4-corner resize handles & bottom drag bar work out of the box with edge-to-edge zero-gap framing.
struct StereoScreenWindowView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var screenEntity: ModelEntity?
    @State private var pipeline = StereoFramePipeline()
    @State private var lastProxySize: Size3D = .zero
    @State private var builtMode: SpatialViewingMode = .aiStereo3D

    var body: some View {
        ZStack {
            // Pure black cinema backing eliminates the grey translucent glass margin around the video
            Color.black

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
                .onChange(of: viewModel.videoAspectRatio) { _, _ in
                    lastProxySize = proxy.size
                }
                .onChange(of: viewModel.viewingMode) { _, _ in
                    lastProxySize = proxy.size
                }
            }
        }
        .ignoresSafeArea()
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onDisappear {
            pipeline.stop(viewModel: viewModel)
            viewModel.isStereoWindowOpen = false
            viewModel.stopPlaybackAndSave()
        }
        .onChange(of: viewModel.isControlWindowOpen) { _, isOpen in
            if !isOpen {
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

    /// Builds a unit-normalized (-0.5...0.5 in X & Y) mesh for either Planar Cinema or Curved IMAX.
    private static func buildUnitScreenMesh(mode: SpatialViewingMode) -> MeshResource {
        if mode == .aiStereo3D {
            return MeshResource.generatePlane(width: 1.0, height: 1.0)
        }

        // Gentle concave curved IMAX arc normalized to width = 1.0, height = 1.0
        let gw = 40
        let gh = 20
        let arcDepth: Float = 0.085 // Subtle theater curve that wraps cleanly toward the viewer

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
                let nx = (u - 0.5) * 2.0 // -1 ... +1
                let x = u - 0.5
                // Concave curve: edges come forward (+Z) toward viewer, center recedes slightly
                let z = (nx * nx - 0.5) * arcDepth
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
