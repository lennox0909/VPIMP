import RealityKit
import SwiftUI

/// visionOS ImmersiveSpace hosting the live AI-displaced 3D stereo / curved IMAX / 180° dome screen.
struct ImmersiveCinemaView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @State private var screenEntity: ModelEntity?

    var body: some View {
        RealityView { content in
            let descriptor = SpatialCinemaMeshBuilder.buildDescriptor(
                mode: viewModel.viewingMode,
                aspectRatio: viewModel.videoAspectRatio,
                depthGrid: viewModel.depthGrid,
                settings: viewModel.aiSettings
            )
            if let mesh = try? MeshResource.generate(from: [descriptor]) {
                let material = VideoMaterial(avPlayer: viewModel.player)
                let entity = ModelEntity(mesh: mesh, materials: [material])
                content.add(entity)
                self.screenEntity = entity
            }
        } update: { _ in
            refreshMesh()
        }
        .preferredSurroundingsEffect(viewModel.aiSettings.dimSurroundings ? .systemDark : nil)
        .onChange(of: viewModel.depthUpdateCounter) { _, _ in
            refreshMesh()
        }
        .onChange(of: viewModel.viewingMode) { _, _ in
            refreshMesh()
        }
        .onChange(of: viewModel.aiSettings) { _, _ in
            refreshMesh()
        }
        .onChange(of: viewModel.videoAspectRatio) { _, _ in
            refreshMesh()
        }
    }

    private func refreshMesh() {
        guard let entity = screenEntity else { return }
        let descriptor = SpatialCinemaMeshBuilder.buildDescriptor(
            mode: viewModel.viewingMode,
            aspectRatio: viewModel.videoAspectRatio,
            depthGrid: viewModel.depthGrid,
            settings: viewModel.aiSettings
        )
        if let updatedMesh = try? MeshResource.generate(from: [descriptor]) {
            entity.model?.mesh = updatedMesh
        }
    }
}
