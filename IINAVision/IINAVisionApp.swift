import SwiftUI

@main
struct IINAVisionApp: App {
    static let immersiveSpaceID = "SpatialCinemaSpace"

    @State private var viewModel = SpatialPlayerViewModel()
    @State private var immersionStyle: ImmersionStyle = .mixed

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
        }
        .defaultSize(width: 960, height: 740)

        ImmersiveSpace(id: Self.immersiveSpaceID) {
            ImmersiveCinemaView(viewModel: viewModel)
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive, .full)
    }
}
