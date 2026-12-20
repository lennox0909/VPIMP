import Foundation
@preconcurrency import SMBClient

/// Pure Swift SMB2/SMB3 client wrapper (via kishikawakatsumi/SMBClient) supporting
/// automatic share enumeration, directory browsing, and byte-range streaming.
enum SmbService {

    static func resolveShareAndInnerPath(server: NetworkServer, remotePath: String) -> (share: String, inner: String) {
        let configuredShare = server.shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let cleanRemote = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        if !configuredShare.isEmpty {
            return (configuredShare, cleanRemote)
        }
        if cleanRemote.isEmpty {
            return ("", "")
        }
        let comps = cleanRemote.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        let share = comps.first.map(String.init) ?? ""
        let inner = comps.count > 1 ? String(comps[1]) : ""
        return (share, inner)
    }

    static func listDirectory(server: NetworkServer, remotePath: String) async throws -> [RemoteFileItem] {
        let (shareName, innerPath) = resolveShareAndInnerPath(server: server, remotePath: remotePath)
        let client = SMBClient(host: server.host, port: server.port)
        try await client.login(username: server.username, password: server.password)
        defer {
            Task { _ = try? await client.logoff() }
        }

        if shareName.isEmpty {
            let shares = try await client.listShares()
            return shares
                .map { $0.name }
                .filter { !$0.isEmpty && !$0.hasSuffix("$") }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .map { RemoteFileItem(name: $0, path: $0, isDirectory: true, sizeBytes: 0) }
        }

        try await client.connectShare(shareName)
        let files = try await client.listDirectory(path: innerPath)
        let cleanPrefix = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        return files
            .filter { file in
                let n = file.name
                if n == "." || n == ".." || n.hasPrefix(".") { return false }
                return file.isDirectory || VideoFileFilter.isVideoFile(n)
            }
            .map { file in
                let childPath = cleanPrefix.isEmpty ? file.name : "\(cleanPrefix)/\(file.name)"
                return RemoteFileItem(
                    name: file.name,
                    path: childPath,
                    isDirectory: file.isDirectory,
                    sizeBytes: Int64(file.size)
                )
            }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    static func fileSize(server: NetworkServer, remotePath: String) async throws -> Int64 {
        let (shareName, innerPath) = resolveShareAndInnerPath(server: server, remotePath: remotePath)
        let client = SMBClient(host: server.host, port: server.port)
        try await client.login(username: server.username, password: server.password)
        defer { Task { _ = try? await client.logoff() } }
        try await client.connectShare(shareName)
        let info = try await client.fileInfo(path: innerPath)
        return Int64(info.standardInformation.endOfFile)
    }

    static func readChunk(
        server: NetworkServer,
        remotePath: String,
        offset: UInt64,
        length: Int
    ) async throws -> Data {
        let (shareName, innerPath) = resolveShareAndInnerPath(server: server, remotePath: remotePath)
        let client = SMBClient(host: server.host, port: server.port)
        try await client.login(username: server.username, password: server.password)
        defer { Task { _ = try? await client.logoff() } }
        try await client.connectShare(shareName)
        let reader = client.fileReader(path: innerPath)
        defer { Task { _ = try? await reader.close() } }
        return try await reader.read(offset: offset, length: UInt32(length))
    }

    static func listSubtitleFiles(server: NetworkServer, parentPath: String) async throws -> [RemoteFileItem] {
        let (shareName, innerPath) = resolveShareAndInnerPath(server: server, remotePath: parentPath)
        guard !shareName.isEmpty else { return [] }
        let client = SMBClient(host: server.host, port: server.port)
        try await client.login(username: server.username, password: server.password)
        defer { Task { _ = try? await client.logoff() } }
        try await client.connectShare(shareName)

        let files = try await client.listDirectory(path: innerPath)
        let cleanPrefix = parentPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return files
            .filter { !$0.isDirectory && !$0.name.hasPrefix(".") && VideoFileFilter.isSubtitleFile($0.name) }
            .map { file in
                let childPath = cleanPrefix.isEmpty ? file.name : "\(cleanPrefix)/\(file.name)"
                return RemoteFileItem(name: file.name, path: childPath, isDirectory: false, sizeBytes: Int64(file.size))
            }
    }

    static func downloadSmallFile(server: NetworkServer, remotePath: String, maxBytes: Int64 = 25 * 1024 * 1024) async throws -> Data {
        let (shareName, innerPath) = resolveShareAndInnerPath(server: server, remotePath: remotePath)
        guard !shareName.isEmpty else { throw URLError(.badURL) }
        let client = SMBClient(host: server.host, port: server.port)
        try await client.login(username: server.username, password: server.password)
        defer { Task { _ = try? await client.logoff() } }
        try await client.connectShare(shareName)

        let info = try await client.fileInfo(path: innerPath)
        let total = Int64(info.standardInformation.endOfFile)
        guard total > 0, total <= maxBytes else { return Data() }

        let reader = client.fileReader(path: innerPath)
        defer { Task { _ = try? await reader.close() } }

        var result = Data()
        result.reserveCapacity(Int(total))
        var offset: UInt64 = 0
        while Int64(offset) < total {
            let len = UInt32(min(512 * 1024, total - Int64(offset)))
            let chunk = try await reader.read(offset: offset, length: len)
            if chunk.isEmpty { break }
            result.append(chunk)
            offset += UInt64(chunk.count)
        }
        return result
    }
}
