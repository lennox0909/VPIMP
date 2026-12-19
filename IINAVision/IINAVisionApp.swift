import SwiftUI

@main
struct IINAVisionApp: App {
    static let immersiveSpaceID = "SpatialCinemaSpace"
    static let stereoWindowID = "StereoScreenWindow"

    @State private var viewModel = SpatialPlayerViewModel()
    @State private var immersionStyle: ImmersionStyle = .progressive

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
        }
        .defaultSize(width: 860, height: 540)

        WindowGroup(id: Self.stereoWindowID) {
            StereoScreenWindowView(viewModel: viewModel)
        }
        .windowStyle(.plain)
        .defaultSize(width: 1440, height: 810)

        ImmersiveSpace(id: Self.immersiveSpaceID) {
            ImmersiveCinemaView(viewModel: viewModel)
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive, .full)
    }
}
