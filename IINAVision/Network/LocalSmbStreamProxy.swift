import Foundation
import Network
@preconcurrency import SMBClient
import os

/// Persistent, actor-isolated SMB file handle for a single streaming video.
/// Keeps ONE TCP + SMB2/3 + NTLM + open FileReader alive across all HTTP Range 206 requests and seeks,
/// turning 10-minute seeks from ~3s (full re-login) into ~15ms (a single SMB READ packet).
private actor PersistentSmbFileHandle {
    let target: LocalSmbStreamProxy.Target
    private var client: SMBClient?
    private var reader: FileReader?
    private var cachedFileSize: Int64?
    private var activeGeneration: UInt64 = 0

    init(target: LocalSmbStreamProxy.Target) {
        self.target = target
    }

    func beginNewRequest() -> UInt64 {
        activeGeneration &+= 1
        return activeGeneration
    }

    func isCurrent(_ gen: UInt64) -> Bool {
        gen == activeGeneration
    }

    private func ensureOpened() async throws -> (FileReader, Int64) {
        if let reader, let size = cachedFileSize {
            return (reader, size)
        }
        let (shareName, innerPath) = SmbService.resolveShareAndInnerPath(
            server: target.server,
            remotePath: target.remotePath
        )
        guard !shareName.isEmpty, !innerPath.isEmpty else {
            throw URLError(.badURL)
        }

        await resetConnection()

        let newClient = SMBClient(host: target.server.host, port: target.server.port)
        do {
            try await newClient.login(username: target.server.username, password: target.server.password)
            try await newClient.connectShare(shareName)
            let newReader = newClient.fileReader(path: innerPath)
            let size = Int64(try await newReader.fileSize)
            self.client = newClient
            self.reader = newReader
            self.cachedFileSize = size
            return (newReader, size)
        } catch {
            _ = try? await newClient.logoff()
            throw error
        }
    }

    func fileSize() async throws -> Int64 {
        let (_, size) = try await ensureOpened()
        return size
    }

    func read(offset: UInt64, length: UInt32, generation: UInt64) async throws -> Data? {
        guard generation == activeGeneration else { return nil }
        do {
            let (activeReader, _) = try await ensureOpened()
            guard generation == activeGeneration else { return nil }
            return try await activeReader.read(offset: offset, length: length)
        } catch {
            // Connection dropped or timed out — reset once and retry cleanly
            await resetConnection()
            guard generation == activeGeneration else { return nil }
            let (reopenedReader, _) = try await ensureOpened()
            guard generation == activeGeneration else { return nil }
            return try await reopenedReader.read(offset: offset, length: length)
        }
    }

    func resetConnection() async {
        if let r = reader {
            reader = nil
            _ = try? await r.close()
        }
        if let c = client {
            client = nil
            _ = try? await c.logoff()
        }
    }
}

/// High-speed 127.0.0.1 HTTP/1.1 206 Partial Content proxy for streaming SMB2/SMB3 files into libmpv.
/// Reuses a persistent open SMB file handle per video with TCP_NODELAY and instant generation-based seek preemption.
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
        var handles: [String: PersistentSmbFileHandle] = [:]
    }

    private let queue = DispatchQueue(label: "io.iina.vision.smb-proxy", qos: .userInitiated, attributes: .concurrent)
    private let state = OSAllocatedUnfairLock(initialState: ProxyState())

    private init() {}

    func registerStream(server: NetworkServer, remotePath: String, fileName: String) async throws -> URL {
        let listenPort = try await ensureStarted()
        let token = UUID().uuidString
        let target = Target(server: server, remotePath: remotePath, fileName: fileName)
        let newHandle = PersistentSmbFileHandle(target: target)

        let evicted: [PersistentSmbFileHandle] = state.withLock { s in
            var toClose: [PersistentSmbFileHandle] = []
            if s.handles.count >= 4 {
                toClose = Array(s.handles.values)
                s.handles.removeAll()
            }
            s.handles[token] = newHandle
            return toClose
        }
        for old in evicted {
            Task { await old.resetConnection() }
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
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true // Eliminate 40–200ms Nagle/Delayed-ACK stalls on loopback HTTP 206 seeks
                let params = NWParameters(tls: nil, tcp: tcpOptions)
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
            Task(priority: .userInitiated) {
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
        guard let handle = state.withLock({ $0.handles[token] }) else {
            await sendSimpleResponse(connection, status: "404 Not Found")
            return
        }

        // Preempt any stale previous HTTP stream immediately so seeks never wait behind old reads
        let myGen = await handle.beginNewRequest()

        do {
            let fileSize = try await handle.fileSize()
            guard await handle.isCurrent(myGen) else {
                connection.cancel()
                return
            }
            guard let range = parseRange(rangeHeader, totalSize: fileSize) else {
                await sendSimpleResponse(connection, status: "416 Range Not Satisfiable")
                return
            }

            let contentLength = max(0, range.end - range.start + 1)
            let statusLine = range.isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
            let mime = mimeType(for: handle.target.fileName)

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
                return
            }

            if method == "HEAD" || contentLength == 0 {
                connection.cancel()
                return
            }

            // Fast first-byte ramp (128 KB -> 512 KB) over the already-open persistent SMB FileReader
            let initialChunkSize: Int64 = 128 * 1024
            let steadyChunkSize: Int64 = 512 * 1024
            var isFirstChunk = true
            var offset = UInt64(range.start)
            var remaining = contentLength

            while remaining > 0 {
                let targetSize = isFirstChunk ? initialChunkSize : steadyChunkSize
                isFirstChunk = false
                let len = UInt32(min(targetSize, remaining))

                guard let chunk = try await handle.read(offset: offset, length: len, generation: myGen),
                      !chunk.isEmpty else {
                    break
                }
                offset += UInt64(chunk.count)
                remaining -= Int64(chunk.count)

                if !(await sendData(connection, chunk)) {
                    break
                }
            }
            connection.cancel()
        } catch {
            await sendSimpleResponse(connection, status: "502 Bad Gateway")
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
            let suffixLen = Int64(parts[1]) ?? 0
            start = max(0, totalSize - suffixLen)
            end = totalSize - 1
        } else {
            guard let s = Int64(parts[0]), s >= 0, s < totalSize else { return nil }
            start = s
            if parts[1].isEmpty {
                end = totalSize - 1
            } else {
                end = min(totalSize - 1, Int64(parts[1]) ?? (totalSize - 1))
            }
        }
        guard start <= end else { return nil }
        return ByteRange(start: start, end: end, isPartial: true)
    }

    private func mimeType(for fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        case "wmv": return "video/x-ms-wmv"
        default: return "application/octet-stream"
        }
    }
}
