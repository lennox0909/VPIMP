import Foundation

enum NetworkProtocol: String, Codable, CaseIterable, Identifiable {
    case smb = "SMB"
    case webdav = "WebDAV"

    var id: String { rawValue }
}

struct NetworkServer: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var `protocol`: NetworkProtocol
    var host: String
    var port: Int
    var shareName: String = ""
    var basePath: String = ""
    var useHttps: Bool = false
    var username: String = ""
    var password: String = ""

    var displayAddress: String {
        switch `protocol` {
        case .smb:
            let portPart = port != 445 ? ":\(port)" : ""
            let share = shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
            return share.isEmpty ? "smb://\(host)\(portPart)" : "smb://\(host)\(portPart)/\(share)"
        case .webdav:
            let scheme = useHttps ? "https" : "http"
            let defaultPort = useHttps ? 443 : 80
            let portPart = port != defaultPort ? ":\(port)" : ""
            let path = basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return path.isEmpty ? "\(scheme)://\(host)\(portPart)" : "\(scheme)://\(host)\(portPart)/\(path)"
        }
    }
}

struct RemoteFileItem: Identifiable, Hashable {
    let name: String
    let path: String
    let isDirectory: Bool
    let sizeBytes: Int64

    var id: String { "\(isDirectory ? "d" : "f"):\(path)" }
}

struct DiscoveredLanServer: Identifiable, Hashable {
    let name: String
    let host: String
    let port: Int
    let `protocol`: NetworkProtocol
    let useHttps: Bool
    let basePath: String
    let source: String

    var id: String { "\(`protocol`.rawValue):\(host):\(port)" }
}

enum VideoFileFilter {
    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "mts", "flv", "wmv", "mpg", "mpeg", "3gp"
    ]

    static let subtitleExtensions: Set<String> = [
        "srt", "ass", "ssa", "vtt", "sub", "sup", "idx", "smi"
    ]

    static func isVideoFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    static func isSubtitleFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return subtitleExtensions.contains(ext)
    }
}

@MainActor
enum NetworkServerStore {
    private static let key = "io.iina.vision.network_servers.v1"

    static func load() -> [NetworkServer] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([NetworkServer].self, from: data) else {
            return []
        }
        return decoded
    }

    static func save(_ servers: [NetworkServer]) {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    @discardableResult
    static func upsert(_ server: NetworkServer) -> [NetworkServer] {
        var list = load()
        if let idx = list.firstIndex(where: { $0.id == server.id }) {
            list[idx] = server
        } else {
            list.append(server)
        }
        save(list)
        return list
    }

    @discardableResult
    static func delete(id: String) -> [NetworkServer] {
        let list = load().filter { $0.id != id }
        save(list)
        return list
    }
}

// MARK: - Last Browsed Network Location Persistence

struct LastNetworkLocation: Codable, Equatable {
    let serverId: String
    let remotePath: String
}

@MainActor
enum LastNetworkLocationStore {
    private static let key = "io.iina.vision.last_network_location.v1"

    static func load() -> LastNetworkLocation? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let loc = try? JSONDecoder().decode(LastNetworkLocation.self, from: data) else {
            return nil
        }
        return loc
    }

    static func save(serverId: String, remotePath: String) {
        let loc = LastNetworkLocation(serverId: serverId, remotePath: remotePath)
        if let data = try? JSONEncoder().encode(loc) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - Favorite Network Disks & Folders

struct FavoriteFolder: Identifiable, Codable, Equatable, Hashable {
    var id: String { "\(serverId)::\(remotePath)" }
    let serverId: String
    var serverName: String
    var `protocol`: NetworkProtocol
    let remotePath: String
    var displayName: String
    var isDiskShare: Bool
    var addedAt: Date
}

@MainActor
enum FavoriteFolderStore {
    private static let key = "io.iina.vision.favorite_folders.v1"

    static func load() -> [FavoriteFolder] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([FavoriteFolder].self, from: data) else {
            return []
        }
        return items.sorted { $0.addedAt > $1.addedAt }
    }

    static func isFavorite(serverId: String, remotePath: String) -> Bool {
        let targetId = "\(serverId)::\(remotePath)"
        return load().contains { $0.id == targetId }
    }

    @discardableResult
    static func toggle(
        server: NetworkServer,
        remotePath: String,
        displayName: String,
        isDiskShare: Bool
    ) -> [FavoriteFolder] {
        let cleanPath = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetId = "\(server.id)::\(cleanPath)"
        var list = load()
        if let idx = list.firstIndex(where: { $0.id == targetId }) {
            list.remove(at: idx)
        } else {
            let item = FavoriteFolder(
                serverId: server.id,
                serverName: server.name,
                protocol: server.protocol,
                remotePath: cleanPath,
                displayName: displayName.isEmpty ? server.name : displayName,
                isDiskShare: isDiskShare,
                addedAt: Date()
            )
            list.insert(item, at: 0)
        }
        save(list)
        return list
    }

    @discardableResult
    static func remove(id: String) -> [FavoriteFolder] {
        let list = load().filter { $0.id != id }
        save(list)
        return list
    }

    private static func save(_ list: [FavoriteFolder]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
