import SwiftUI

@main
struct IINAVisionApp: App {
    static let mainWindowID = "MainControlWindow"
    static let stereoWindowID = "StereoScreenWindow"

    @State private var viewModel = SpatialPlayerViewModel()

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            ContentView(viewModel: viewModel)
        }
        .windowStyle(.plain)
        .defaultSize(width: 720, height: 340)

        WindowGroup(id: Self.stereoWindowID) {
            StereoScreenWindowView(viewModel: viewModel)
        }
        .windowStyle(.plain)
        .defaultSize(width: 1440, height: 810)
    }
}
