import Foundation
import RealityKit
import simd

/// Builds clean static RealityKit cinema screen geometry (flat 3D screen, curved IMAX screen,
/// or 180° surround dome). Stereo 3D depth is now rendered per-pixel on the GPU via
/// StereoDIBRSynthesizer + CameraIndexSwitch ShaderGraphMaterial (zero per-frame CPU mesh work).
enum SpatialCinemaMeshBuilder {

    static func buildScreenMesh(
        mode: SpatialViewingMode,
        aspectRatio: Float,
        settings: AIDepthSettings
    ) -> MeshResource? {
        let gw = 48
        let gh = 28
        let safeAspect = max(0.5, min(3.0, aspectRatio))
        let baseHeight: Float = 1.95 * settings.screenScale
        let baseWidth: Float = baseHeight * safeAspect
        let distance = max(2.0, settings.screenDistance)
        // Mesh is centered around origin so the parent eye-pivot Entity can freely tilt up to the ceiling (+90°)
        let eyeHeight: Float = 0.0

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(gw * gh)
        var uvs = [SIMD2<Float>]()
        uvs.reserveCapacity(gw * gh)

        for gy in 0..<gh {
            let v = Float(gy) / Float(gh - 1)
            let texV = 1.0 - v

            for gx in 0..<gw {
                let u = Float(gx) / Float(gw - 1)
                let pos: SIMD3<Float>

                switch mode {
                case .window2D, .aiStereo3D:
                    let x = (u - 0.5) * baseWidth
                    let y = (0.5 - v) * baseHeight + eyeHeight
                    pos = SIMD3<Float>(x, y, -distance)

                case .immersiveCinema:
                    let radius = max(2.2, distance)
                    let maxAngle: Float = 0.74 * min(1.35, max(0.7, settings.screenScale))
                    let theta = (u - 0.5) * 2.0 * maxAngle
                    let x = sin(theta) * radius
                    let z = -cos(theta) * radius
                    let y = (0.5 - v) * (baseHeight * 1.25) + eyeHeight
                    pos = SIMD3<Float>(x, y, z)

                case .immersive180Dome:
                    let radius = max(2.4, distance)
                    let yaw = (u - 0.5) * Float.pi * 0.92
                    let pitch = (0.5 - v) * (Float.pi * 0.58)
                    let cosPitch = cos(pitch)
                    let x = sin(yaw) * cosPitch * radius
                    let y = sin(pitch) * radius + eyeHeight
                    let z = -cos(yaw) * cosPitch * radius
                    pos = SIMD3<Float>(x, y, z)
                }

                positions.append(pos)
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

        var descriptor = MeshDescriptor(name: "IINACinemaScreen")
        descriptor.positions = MeshBuffer(positions)
        descriptor.textureCoordinates = MeshBuffer(uvs)
        descriptor.primitives = .triangles(indices)
        return try? MeshResource.generate(from: [descriptor])
    }
}
