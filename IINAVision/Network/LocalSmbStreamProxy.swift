import Foundation
import Network
import os
@preconcurrency import SMBClient

/// Lightweight 127.0.0.1 HTTP/1.1 206 Partial Content proxy for streaming SMB2/SMB3 files into AVPlayer.
final class LocalSmbStreamProxy: @unchecked Sendable {

    static let shared = LocalSmbStreamProxy()

    struct Target: Sendable {
        let server: NetworkServer
        let remotePath: String
        let fileName: String
    }

    private struct ProxyState {
        var listener: NWListener?
        var port: UInt16 = 0
        var targets: [String: Target] = [:]
        var fileSizes: [String: Int64] = [:]
    }

    private let queue = DispatchQueue(label: "io.iina.vision.smb-proxy", attributes: .concurrent)
    private let state = OSAllocatedUnfairLock(initialState: ProxyState())

    private init() {}

    func registerStream(server: NetworkServer, remotePath: String, fileName: String) async throws -> URL {
        let listenPort = try await ensureStarted()
        let token = UUID().uuidString
        state.withLock { s in
            if s.targets.count > 32 {
                s.targets.removeAll()
                s.fileSizes.removeAll()
            }
            s.targets[token] = Target(server: server, remotePath: remotePath, fileName: fileName)
        }

        let encodedName = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video.mp4"
        guard let url = URL(string: "http://127.0.0.1:\(listenPort)/stream/\(token)/\(encodedName)") else {
            throw URLError(.badURL)
        }
        return url
    }

    private func ensureStarted() async throws -> UInt16 {
        if let existingPort = state.withLock({ s -> UInt16? in
            (s.listener != nil && s.port > 0) ? s.port : nil
        }) {
            return existingPort
        }

        return try await withCheckedThrowingContinuation { continuation in
            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
                let newListener = try NWListener(using: params)
                let resumed = OSAllocatedUnfairLock(initialState: false)

                newListener.stateUpdateHandler = { [weak self] listenerState in
                    guard let self else { return }
                    switch listenerState {
                    case .ready:
                        if let boundPort = newListener.port?.rawValue {
                            self.state.withLock { s in
                                s.listener = newListener
                                s.port = boundPort
                            }
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume {
                                continuation.resume(returning: boundPort)
                            }
                        }
                    case .failed(let err):
                        let shouldResume = resumed.withLock { flag -> Bool in
                            guard !flag else { return false }
                            flag = true
                            return true
                        }
                        if shouldResume {
                            continuation.resume(throwing: err)
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                newListener.start(queue: queue)
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self, let data, error == nil,
                  let requestText = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            Task {
                await self.processHTTPRequest(requestText, connection: conn)
            }
        }
    }

    private func processHTTPRequest(_ raw: String, connection: NWConnection) async {
        let lines = raw.components(separatedBy: "\r\n")
        guard let first = lines.first else {
            connection.cancel()
            return
        }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            connection.cancel()
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).components(separatedBy: "?").first ?? ""

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if k == "range" { rangeHeader = v }
            }
        }

        let pathParts = rawPath.split(separator: "/")
        guard pathParts.count >= 2, pathParts[0] == "stream" else {
            await sendSimpleResponse(connection, status: "404 Not Found")
            return
        }
        let token = String(pathParts[1])
        let target = state.withLock { $0.targets[token] }

        guard let target else {
            await sendSimpleResponse(connection, status: "404 Not Found")
            return
        }

        let (shareName, innerPath) = SmbService.resolveShareAndInnerPath(
            server: target.server,
            remotePath: target.remotePath
        )
        guard !shareName.isEmpty else {
            await sendSimpleResponse(connection, status: "400 Bad Request")
            return
        }

        let client = SMBClient(host: target.server.host, port: target.server.port)
        var openedReader: FileReader? = nil
        do {
            try await client.login(username: target.server.username, password: target.server.password)
            try await client.connectShare(shareName)

            let fileSize: Int64
            if let cachedSize = state.withLock({ $0.fileSizes[token] }) {
                fileSize = cachedSize
            } else {
                let info = try await client.fileInfo(path: innerPath)
                fileSize = Int64(info.standardInformation.endOfFile)
                state.withLock { $0.fileSizes[token] = fileSize }
            }
            guard let range = parseRange(rangeHeader, totalSize: fileSize) else {
                await sendSimpleResponse(connection, status: "416 Range Not Satisfiable")
                _ = try? await client.logoff()
                return
            }

            let contentLength = max(0, range.end - range.start + 1)
            let statusLine = range.isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
            let mime = mimeType(for: target.fileName)

            var headers = "\(statusLine)\r\n"
            headers += "Content-Type: \(mime)\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Length: \(contentLength)\r\n"
            if range.isPartial {
                headers += "Content-Range: bytes \(range.start)-\(range.end)/\(fileSize)\r\n"
            }
            headers += "Connection: close\r\n\r\n"

            guard await sendData(connection, Data(headers.utf8)) else {
                connection.cancel()
                _ = try? await client.logoff()
                return
            }

            if method == "HEAD" || contentLength == 0 {
                connection.cancel()
                _ = try? await client.logoff()
                return
            }

            let reader = client.fileReader(path: innerPath)
            openedReader = reader

            // Fast first-byte ramp: fetch 128 KB first so seek resumes immediately, then pipeline 1 MB chunks
            let initialChunkSize: Int64 = 128 * 1024
            let steadyChunkSize: Int64 = 1024 * 1024
            var isFirstChunk = true
            var nextReadOffset = UInt64(range.start)
            var remainingToRead = contentLength

            func scheduleNextChunk() -> Task<Data, Error>? {
                guard remainingToRead > 0 else { return nil }
                let targetChunk = isFirstChunk ? initialChunkSize : steadyChunkSize
                isFirstChunk = false
                let len = UInt32(min(targetChunk, remainingToRead))
                let off = nextReadOffset
                nextReadOffset += UInt64(len)
                remainingToRead -= Int64(len)
                return Task {
                    try await reader.read(offset: off, length: len)
                }
            }

            var inflight = scheduleNextChunk()
            while let currentTask = inflight {
                let chunk = try await currentTask.value
                if chunk.isEmpty { break }
                inflight = scheduleNextChunk()
                if !(await sendData(connection, chunk)) {
                    // Wait for the single in-flight SMB read to finish BEFORE calling close()/logoff()
                    // so SMBClient's Connection.receive never races two packets on the same socket.
                    _ = try? await inflight?.value
                    inflight = nil
                    break
                }
            }
            connection.cancel()
            _ = try? await reader.close()
            _ = try? await client.logoff()
        } catch {
            await sendSimpleResponse(connection, status: "502 Bad Gateway")
            if let r = openedReader {
                _ = try? await r.close()
            }
            _ = try? await client.logoff()
        }
    }

    private func sendSimpleResponse(_ conn: NWConnection, status: String) async {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        _ = await sendData(conn, Data(resp.utf8))
        conn.cancel()
    }

    private func sendData(_ conn: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            conn.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private struct ByteRange {
        let start: Int64
        let end: Int64
        let isPartial: Bool
    }

    private func parseRange(_ header: String?, totalSize: Int64) -> ByteRange? {
        guard totalSize > 0 else { return ByteRange(start: 0, end: -1, isPartial: false) }
        guard let header, header.hasPrefix("bytes=") else {
            return ByteRange(start: 0, end: totalSize - 1, isPartial: false)
        }
        let spec = header.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }

        let start: Int64
        let end: Int64
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]) else { return nil }
            start = max(0, totalSize - suffix)
            end = totalSize - 1
        } else {
            guard let s = Int64(parts[0]) else { return nil }
            start = s
            if parts[1].isEmpty {
                end = totalSize - 1
            } else {
                guard let e = Int64(parts[1]) else { return nil }
                end = min(totalSize - 1, e)
            }
        }
        guard start >= 0, start < totalSize, end >= start else { return nil }
        return ByteRange(start: start, end: end, isPartial: true)
    }

    private func mimeType(for fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts", "mts": return "video/mp2t"
        default: return "application/octet-stream"
        }
    }
}
