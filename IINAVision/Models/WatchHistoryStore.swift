import Foundation

enum WatchSourceType: String, Codable {
    case local
    case network
    case url
}

struct PerVideoPlaybackSettings: Codable, Equatable {
    var playbackRate: Float = 1.0
    var viewingMode: SpatialViewingMode = .aiStereo3D
    var aiSettings: AIDepthSettings = AIDepthSettings()
    var audioTrackId: Int? = nil
    /// `nil` = never saved yet; `0` = explicitly turned OFF; `> 0` = selected track ID.
    var subtitleTrackId: Int? = nil
    /// Title or filename of the selected subtitle track (for reliably restoring auto-loaded external subtitles).
    var subtitleTrackTitle: String? = nil
    /// Local path of a manually loaded external subtitle file (if any).
    var externalSubtitlePath: String? = nil
}

struct WatchHistoryItem: Identifiable, Codable, Equatable {
    var id: String { mediaKey }
    let mediaKey: String
    var title: String
    var sourceType: WatchSourceType
    var sourceLabel: String
    var localBookmarkData: Data?
    var directURLString: String?
    var serverId: String?
    var remotePath: String?
    var positionSec: Double
    var durationSec: Double
    var updatedAt: Date
    var settings: PerVideoPlaybackSettings

    var progressFraction: Double {
        guard durationSec > 0 else { return 0 }
        return max(0, min(1, positionSec / durationSec))
    }

    var isCompleted: Bool {
        durationSec > 10 && (positionSec / durationSec) >= 0.95
    }
}

@MainActor
enum WatchHistoryStore {
    private static let key = "io.iina.vision.watch_history.v1"
    private static let maxItems = 100

    static func loadAll() -> [WatchHistoryItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([WatchHistoryItem].self, from: data) else {
            return []
        }
        return items.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func entry(for mediaKey: String) -> WatchHistoryItem? {
        loadAll().first { $0.mediaKey == mediaKey }
    }

    static func resumePosition(for mediaKey: String) -> Double {
        guard let item = entry(for: mediaKey), item.positionSec >= 5.0, !item.isCompleted else {
            return 0.0
        }
        return item.positionSec
    }

    @discardableResult
    static func upsert(_ item: WatchHistoryItem) -> [WatchHistoryItem] {
        var list = loadAll().filter { $0.mediaKey != item.mediaKey }
        list.insert(item, at: 0)
        if list.count > maxItems {
            list = Array(list.prefix(maxItems))
        }
        save(list)
        return list
    }

    @discardableResult
    static func remove(mediaKey: String) -> [WatchHistoryItem] {
        let list = loadAll().filter { $0.mediaKey != mediaKey }
        save(list)
        return list
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    private static func save(_ list: [WatchHistoryItem]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
