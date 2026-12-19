import Foundation

enum SpatialViewingMode: String, CaseIterable, Identifiable, Codable {
    case window2D = "標準 2D 視窗"
    case aiStereo3D = "AI 3D 立體"
    case immersiveCinema = "AI 弧形巨幕"
    case immersive180Dome = "AI 180° 沉浸"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .window2D: return "macwindow"
        case .aiStereo3D: return "view.3d"
        case .immersiveCinema: return "pano"
        case .immersive180Dome: return "globe"
        }
    }

    var subtitle: String {
        switch self {
        case .window2D: return "一般懸浮玻璃視窗播放"
        case .aiStereo3D: return "AI 即時深度估計，將 2D 影片轉為雙眼立體 3D"
        case .immersiveCinema: return "暗房弧形 IMAX 巨幕 + AI 3D 景深"
        case .immersive180Dome: return "180° 環繞球面沉浸投影 + AI 立體景深"
        }
    }

    var usesImmersiveSpace: Bool {
        self != .window2D
    }
}

struct AIDepthSettings: Equatable, Codable {
    var isAIEnabled: Bool = true
    var depthStrength: Float = 0.65       // 0.0 ... 1.0 (true binocular 3D relief)
    var convergence: Float = 0.42         // 0.0 ... 1.0 (zero-parallax depth plane)
    var temporalSmoothing: Float = 0.25   // 0.0 ... 0.90 (low-latency anti-flicker)
    var screenDistance: Float = 3.2       // 2.0 ... 6.0 meters
    var screenScale: Float = 1.05         // 0.6 ... 1.8x
    var dimSurroundings: Bool = true
}
