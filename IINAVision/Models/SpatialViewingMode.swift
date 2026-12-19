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
    var screenPitchDegrees: Float = 0.0   // -30 ... +90 deg (+85~90 = ceiling lying-down mode)
    var screenYawDegrees: Float = 0.0     // -180 ... +180 deg (horizontal facing angle)
    var screenVerticalOffset: Float = 0.0 // -1.0 ... +1.5 meters
    var dimSurroundings: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isAIEnabled = try c.decodeIfPresent(Bool.self, forKey: .isAIEnabled) ?? true
        depthStrength = try c.decodeIfPresent(Float.self, forKey: .depthStrength) ?? 0.65
        convergence = try c.decodeIfPresent(Float.self, forKey: .convergence) ?? 0.42
        temporalSmoothing = try c.decodeIfPresent(Float.self, forKey: .temporalSmoothing) ?? 0.25
        screenDistance = try c.decodeIfPresent(Float.self, forKey: .screenDistance) ?? 3.2
        screenScale = try c.decodeIfPresent(Float.self, forKey: .screenScale) ?? 1.05
        screenPitchDegrees = try c.decodeIfPresent(Float.self, forKey: .screenPitchDegrees) ?? 0.0
        screenYawDegrees = try c.decodeIfPresent(Float.self, forKey: .screenYawDegrees) ?? 0.0
        screenVerticalOffset = try c.decodeIfPresent(Float.self, forKey: .screenVerticalOffset) ?? 0.0
        dimSurroundings = try c.decodeIfPresent(Bool.self, forKey: .dimSurroundings) ?? true
    }
}
