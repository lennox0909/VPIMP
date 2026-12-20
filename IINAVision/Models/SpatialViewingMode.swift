import Foundation

enum SpatialViewingMode: String, CaseIterable, Identifiable, Codable {
    case aiStereo3D = "平面巨幕"
    case immersiveCinema = "弧形巨幕"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .aiStereo3D: return "rectangle.inset.filled"
        case .immersiveCinema: return "pano"
        }
    }

    var subtitle: String {
        switch self {
        case .aiStereo3D: return "懸浮電影院平面巨幕（支援原生月球環境與手指拖拉縮放）"
        case .immersiveCinema: return "暗房弧形 IMAX 巨幕（支援手指拖移位置與雙手縮放）"
        }
    }

    var usesImmersiveSpace: Bool { true }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "平面巨幕", "AI 3D 立體", "標準 2D 視窗":
            self = .aiStereo3D
        case "弧形巨幕", "AI 弧形巨幕", "180° 沉浸", "AI 180° 沉浸":
            self = .immersiveCinema
        default:
            self = .aiStereo3D
        }
    }
}

enum PlaybackResolutionCap: String, CaseIterable, Identifiable, Codable {
    case uhd4K = "4K 原畫"
    case qhd2K = "2K"
    case fhd1080p = "1080p"

    var id: String { rawValue }

    var maxWidth: Int {
        switch self {
        case .uhd4K: return 3840
        case .qhd2K: return 2560
        case .fhd1080p: return 1920
        }
    }

    var maxHeight: Int {
        switch self {
        case .uhd4K: return 2160
        case .qhd2K: return 1440
        case .fhd1080p: return 1080
        }
    }
}

struct AIDepthSettings: Equatable, Codable {
    var isAIEnabled: Bool = true
    var resolutionCap: PlaybackResolutionCap = .uhd4K
    var depthStrength: Float = 0.65       // 0.0 ... 1.0 (true binocular 3D relief)
    var convergence: Float = 0.42         // 0.0 ... 1.0 (zero-parallax depth plane)
    var temporalSmoothing: Float = 0.25   // 0.0 ... 0.90 (low-latency anti-flicker)
    var screenDistance: Float = 3.2       // 2.0 ... 6.0 meters
    var screenScale: Float = 1.05         // 0.6 ... 1.8x
    var screenPitchDegrees: Float = 0.0   // -30 ... +90 deg (+85~90 = ceiling lying-down mode)
    var screenYawDegrees: Float = 0.0     // -180 ... +180 deg (horizontal facing angle)
    var screenVerticalOffset: Float = 0.0 // -1.0 ... +1.5 meters
    var subtitleOffsetX: Float = 0.0      // -0.45 ... +0.45 (normalized screen width)
    var subtitleOffsetY: Float = -0.36    // -0.48 ... +0.45 (normalized screen height)
    var useSystemEnvironment: Bool = true // true = WindowGroup (keeps native Moon/Mt. Hood + Digital Crown!)
    var dimSurroundings: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isAIEnabled = try c.decodeIfPresent(Bool.self, forKey: .isAIEnabled) ?? true
        resolutionCap = try c.decodeIfPresent(PlaybackResolutionCap.self, forKey: .resolutionCap) ?? .uhd4K
        depthStrength = try c.decodeIfPresent(Float.self, forKey: .depthStrength) ?? 0.65
        convergence = try c.decodeIfPresent(Float.self, forKey: .convergence) ?? 0.42
        temporalSmoothing = try c.decodeIfPresent(Float.self, forKey: .temporalSmoothing) ?? 0.25
        screenDistance = try c.decodeIfPresent(Float.self, forKey: .screenDistance) ?? 3.2
        screenScale = try c.decodeIfPresent(Float.self, forKey: .screenScale) ?? 1.05
        screenPitchDegrees = try c.decodeIfPresent(Float.self, forKey: .screenPitchDegrees) ?? 0.0
        screenYawDegrees = try c.decodeIfPresent(Float.self, forKey: .screenYawDegrees) ?? 0.0
        screenVerticalOffset = try c.decodeIfPresent(Float.self, forKey: .screenVerticalOffset) ?? 0.0
        subtitleOffsetX = try c.decodeIfPresent(Float.self, forKey: .subtitleOffsetX) ?? 0.0
        subtitleOffsetY = try c.decodeIfPresent(Float.self, forKey: .subtitleOffsetY) ?? -0.36
        useSystemEnvironment = try c.decodeIfPresent(Bool.self, forKey: .useSystemEnvironment) ?? true
        dimSurroundings = try c.decodeIfPresent(Bool.self, forKey: .dimSurroundings) ?? true
    }
}
