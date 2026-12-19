import Foundation

enum SpatialViewingMode: String, CaseIterable, Identifiable, Codable {
    case aiStereo3D = "平面巨幕"
    case immersiveCinema = "弧形巨幕"
    case immersive180Dome = "180° 沉浸"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .aiStereo3D: return "rectangle.inset.filled"
        case .immersiveCinema: return "pano"
        case .immersive180Dome: return "globe"
        }
    }

    var subtitle: String {
        switch self {
        case .aiStereo3D: return "懸浮電影院平面巨幕（可自由切換 2D / AI 3D 立體）"
        case .immersiveCinema: return "暗房弧形 IMAX 巨幕（可自由切換 2D / AI 3D 立體）"
        case .immersive180Dome: return "180° 環繞球面沉浸投影（可自由切換 2D / AI 3D 立體）"
        }
    }

    var usesImmersiveSpace: Bool { true }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "平面巨幕", "AI 3D 立體", "標準 2D 視窗":
            self = .aiStereo3D
        case "弧形巨幕", "AI 弧形巨幕":
            self = .immersiveCinema
        case "180° 沉浸", "AI 180° 沉浸":
            self = .immersive180Dome
        default:
            self = .aiStereo3D
        }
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
    var useSystemEnvironment: Bool = true // true = WindowGroup (keeps native Moon/Mt. Hood + Digital Crown!)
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
        useSystemEnvironment = try c.decodeIfPresent(Bool.self, forKey: .useSystemEnvironment) ?? true
        dimSurroundings = try c.decodeIfPresent(Bool.self, forKey: .dimSurroundings) ?? true
    }
}
