import Foundation
import RealityKit
import simd

/// Builds and dynamically updates 3D RealityKit cinema meshes driven by the AI depth grid.
/// Because vertices are displaced in true 3D space along each surface normal, Apple Vision Pro's
/// dual stereo cameras naturally render genuine binocular 3D parallax and head-tracking parallax
/// with zero DIBR occlusion holes.
enum SpatialCinemaMeshBuilder {

    static func buildDescriptor(
        mode: SpatialViewingMode,
        aspectRatio: Float,
        depthGrid: [Float],
        settings: AIDepthSettings
    ) -> MeshDescriptor {
        let gw = AIDepthEstimator.gridWidth
        let gh = AIDepthEstimator.gridHeight
        let safeAspect = max(0.5, min(3.0, aspectRatio))
        let useDepth = settings.isAIEnabled && depthGrid.count == gw * gh
        let reliefMeters = useDepth ? settings.depthStrength * 0.65 : 0.0
        let convergence = settings.convergence

        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(gw * gh)
        var uvs = [SIMD2<Float>]()
        uvs.reserveCapacity(gw * gh)

        let baseHeight: Float = 1.85 * settings.screenScale
        let baseWidth: Float = baseHeight * safeAspect
        let distance = settings.screenDistance

        for gy in 0..<gh {
            // v = 0 at top of video, 1 at bottom of video
            let v = Float(gy) / Float(gh - 1)
            // RealityKit texture coordinate V=1 is top, V=0 is bottom
            let texV = 1.0 - v

            for gx in 0..<gw {
                let u = Float(gx) / Float(gw - 1)
                let rawDepth = useDepth ? depthGrid[gy * gw + gx] : convergence
                // Positive offset pops foreground toward the viewer; negative recedes background
                let depthOffset = (rawDepth - convergence) * reliefMeters

                let pos: SIMD3<Float>
                switch mode {
                case .window2D, .aiStereo3D:
                    // Flat theater screen centered at (0, 1.45, -distance), displaced along +Z
                    let x = (u - 0.5) * baseWidth
                    let y = (0.5 - v) * baseHeight + 1.45
                    let z = -distance + depthOffset
                    pos = SIMD3<Float>(x, y, z)

                case .immersiveCinema:
                    // Wide curved IMAX theater arc (~82° horizontal FOV) with normal-aligned 3D depth
                    let radius = max(2.2, distance)
                    let maxAngle: Float = 0.72 * min(1.35, max(0.7, settings.screenScale)) // ~82° total
                    let theta = (u - 0.5) * 2.0 * maxAngle
                    let effectiveR = max(1.2, radius - depthOffset)
                    let x = sin(theta) * effectiveR
                    let z = -cos(theta) * effectiveR
                    let y = (0.5 - v) * (baseHeight * 1.25) + 1.45
                    pos = SIMD3<Float>(x, y, z)

                case .immersive180Dome:
                    // 180° hemisphere dome surrounding the viewer with radial AI 3D depth relief
                    let radius = max(2.4, distance)
                    let yaw = (u - 0.5) * Float.pi * 0.92          // ~165° horizontal wrap
                    let pitch = (0.5 - v) * (Float.pi * 0.58)      // ~105° vertical wrap
                    let effectiveR = max(1.3, radius - depthOffset * 1.15)
                    let cosPitch = cos(pitch)
                    let x = sin(yaw) * cosPitch * effectiveR
                    let y = sin(pitch) * effectiveR + 1.45
                    let z = -cos(yaw) * cosPitch * effectiveR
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
                let topLeft = UInt32(gy * gw + gx)
                let topRight = topLeft + 1
                let bottomLeft = UInt32((gy + 1) * gw + gx)
                let bottomRight = bottomLeft + 1

                // Front-facing winding toward viewer at +Z looking toward -Z
                indices.append(topLeft)
                indices.append(bottomLeft)
                indices.append(topRight)

                indices.append(topRight)
                indices.append(bottomLeft)
                indices.append(bottomRight)
            }
        }

        var descriptor = MeshDescriptor(name: "IINASpatialCinemaMesh")
        descriptor.positions = MeshBuffer(positions)
        descriptor.textureCoordinates = MeshBuffer(uvs)
        descriptor.primitives = .triangles(indices)
        return descriptor
    }
}
