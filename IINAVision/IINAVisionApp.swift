import SwiftUI

@main
struct IINAVisionApp: App {
    static let stereoWindowID = "StereoScreenWindow"

    @State private var viewModel = SpatialPlayerViewModel()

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
    }
}
