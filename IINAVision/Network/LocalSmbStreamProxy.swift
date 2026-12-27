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
    private var headCache: Data? // First 256 KB (EBML / ftyp header) served instantly from RAM
    private var tailCache: (offset: UInt64, data: Data)? // Last 512 KB (MKV Cues / MP4 moov)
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
            AppLogger.shared.log(.debug, category: "SMBProxy", "已開啟串流：\(target.fileName)（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))）")
            return (newReader, size)
        } catch {
            AppLogger.shared.log(.error, category: "SMBProxy", "SMB 開啟失敗：\(error.localizedDescription)")
            _ = try? await newClient.logoff()
            throw error
        }
    }

    func fileSize() async throws -> Int64 {
        let (_, size) = try await ensureOpened()
        return size
    }

    func read(offset: UInt64, length: UInt32, generation: UInt64?) async throws -> Data? {
        if let gen = generation, gen != activeGeneration { return nil }
        guard length > 0 else { return Data() }

        // Only serve from RAM cache when the ENTIRE requested [offset, offset+length) range is covered
        // so we NEVER return a short slice that desynchronizes `nextOffset` in pipelined streaming!
        if let head = headCache,
           offset <= UInt64(head.count),
           offset + UInt64(length) <= UInt64(head.count) {
            let start = Int(offset)
            return Data(head[start..<(start + Int(length))])
        }
        if let tail = tailCache,
           offset >= tail.offset,
           offset + UInt64(length) <= tail.offset + UInt64(tail.data.count) {
            let relStart = Int(offset - tail.offset)
            return Data(tail.data[relStart..<(relStart + Int(length))])
        }

        do {
            let (activeReader, totalSize) = try await ensureOpened()
            if let gen = generation, gen != activeGeneration { return nil }
            let chunk = try await readExact(reader: activeReader, offset: offset, length: length, totalSize: totalSize)
            cacheMetadataRegionIfApplicable(chunk: chunk, offset: offset, totalSize: totalSize)
            return chunk
        } catch {
            // Connection dropped or timed out — reset once and retry cleanly
            AppLogger.shared.log(.warning, category: "SMBProxy", "SMB 讀取逾時或中斷（offset=\(offset)），自動重連：\(error.localizedDescription)")
            await resetConnection()
            if let gen = generation, gen != activeGeneration { return nil }
            let (reopenedReader, totalSize) = try await ensureOpened()
            if let gen = generation, gen != activeGeneration { return nil }
            let chunk = try await readExact(reader: reopenedReader, offset: offset, length: length, totalSize: totalSize)
            cacheMetadataRegionIfApplicable(chunk: chunk, offset: offset, totalSize: totalSize)
            return chunk
        }
    }

    /// Reads the exact requested byte count (up to true EOF) so pipelined offsets can never skip bytes.
    private func readExact(reader: FileReader, offset: UInt64, length: UInt32, totalSize: Int64) async throws -> Data {
        guard Int64(offset) < totalSize else { return Data() }
        let expected = Int(min(Int64(length), totalSize - Int64(offset)))
        guard expected > 0 else { return Data() }

        let first = try await reader.read(offset: offset, length: UInt32(expected))
        if first.count >= expected || first.isEmpty {
            return first
        }

        var combined = Data()
        combined.reserveCapacity(expected)
        combined.append(first)
        while combined.count < expected {
            let nextOff = offset + UInt64(combined.count)
            let rem = UInt32(expected - combined.count)
            let more = try await reader.read(offset: nextOff, length: rem)
            if more.isEmpty { break }
            combined.append(more)
        }
        return combined
    }

    private func cacheMetadataRegionIfApplicable(chunk: Data, offset: UInt64, totalSize: Int64) {
        if offset == 0, headCache == nil, !chunk.isEmpty {
            let cap = min(chunk.count, 256 * 1024)
            headCache = Data(chunk.prefix(cap))
        } else if totalSize > 512 * 1024,
                  tailCache == nil,
                  Int64(offset) >= totalSize - 512 * 1024,
                  !chunk.isEmpty {
            tailCache = (offset: offset, data: chunk)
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
    private let transferredBytes = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// Atomically returns and resets the number of video bytes streamed since the last poll.
    func consumeTransferredBytes() -> UInt64 {
        transferredBytes.withLock { count in
            let v = count
            count = 0
            return v
        }
    }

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
        // Pre-warm SMB login & open FileReader immediately in parallel with window/mpv startup
        Task(priority: .userInitiated) {
            _ = try? await newHandle.fileSize()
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

        do {
            let fileSize = try await handle.fileSize()
            guard let range = parseRange(rangeHeader, totalSize: fileSize) else {
                await sendSimpleResponse(connection, status: "416 Range Not Satisfiable")
                return
            }

            let contentLength = max(0, range.end - range.start + 1)
            // Only preempt an existing open-ended playback stream for another open-ended stream/seek;
            // never kill an active stream when libmpv sends a HEAD or short bounded metadata probe.
            let isStreamingRequest = method != "HEAD" && contentLength > 2 * 1024 * 1024
            let myGen: UInt64? = isStreamingRequest ? await handle.beginNewRequest() : nil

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

            // Progressive ramp (64 KB -> 256 KB -> 1 MB) so MKV header probes never waste time reading 1 MB
            // before seeking to Cues, while steady playback still pipelines full 1 MB chunks.
            var chunkIndex = 0
            var nextOffset = UInt64(range.start)
            var remaining = contentLength

            func scheduleNextRead() -> Task<Data?, Error>? {
                guard remaining > 0 else { return nil }
                let targetSize: Int64
                if chunkIndex == 0 {
                    targetSize = 64 * 1024
                } else if chunkIndex == 1 {
                    targetSize = 256 * 1024
                } else {
                    targetSize = 1024 * 1024
                }
                chunkIndex += 1
                let len = UInt32(min(targetSize, remaining))
                let off = nextOffset
                nextOffset += UInt64(len)
                remaining -= Int64(len)
                return Task(priority: .userInitiated) {
                    try await handle.read(offset: off, length: len, generation: myGen)
                }
            }

            var inflight = scheduleNextRead()
            while let currentTask = inflight {
                guard let chunk = try await currentTask.value, !chunk.isEmpty else {
                    break
                }
                inflight = scheduleNextRead()
                if !(await sendData(connection, chunk)) {
                    inflight?.cancel()
                    break
                }
                transferredBytes.withLock { $0 &+= UInt64(chunk.count) }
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
