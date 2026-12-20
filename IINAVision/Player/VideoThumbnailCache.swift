import CoreGraphics
import CoreImage
import CoreVideo
import CryptoKit
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswscale
@preconcurrency import SMBClient
import UIKit
import os

/// Reuses a single serialized SMBClient session per worker for fast head-reads without connection storms.
private actor SmbThumbnailWorker {
    private var client: SMBClient?
    private var connectedKey: String?
    private var lastUsedAt: Date = .distantPast

    func readBytes(server: NetworkServer, remotePath: String, offset: UInt64 = 0, maxBytes: Int) async -> Data? {
        let (shareName, innerPath) = SmbService.resolveShareAndInnerPath(server: server, remotePath: remotePath)
        guard !shareName.isEmpty, !innerPath.isEmpty else { return nil }

        let sessionKey = "\(server.host):\(server.port)|\(server.username)|\(shareName)"

        if client == nil || connectedKey != sessionKey || Date().timeIntervalSince(lastUsedAt) > 45 {
            await disconnect()
            let newClient = SMBClient(host: server.host, port: server.port)
            do {
                try await newClient.login(username: server.username, password: server.password)
                try await newClient.connectShare(shareName)
                self.client = newClient
                self.connectedKey = sessionKey
            } catch {
                _ = try? await newClient.logoff()
                return nil
            }
        }

        guard let activeClient = self.client else { return nil }
        lastUsedAt = Date()

        do {
            let reader = activeClient.fileReader(path: innerPath)
            var buffer = Data()
            buffer.reserveCapacity(maxBytes)

            // Read in 512 KB chunks (most videos need only 1 single SMB read!)
            let chunkSize: UInt32 = 512 * 1024
            var curOffset = offset

            while buffer.count < maxBytes {
                let remaining = UInt32(min(Int(chunkSize), maxBytes - buffer.count))
                let chunk = try await reader.read(offset: curOffset, length: remaining)
                if chunk.isEmpty { break }
                buffer.append(chunk)
                curOffset += UInt64(chunk.count)
                if chunk.count < Int(remaining) { break }
            }

            _ = try? await reader.close()
            lastUsedAt = Date()
            return buffer.isEmpty ? nil : buffer
        } catch {
            await disconnect()
            return nil
        }
    }

    func disconnect() async {
        if let c = client {
            client = nil
            connectedKey = nil
            _ = try? await c.logoff()
        }
    }
}

/// Persistent on-disk + in-memory video thumbnail generator & cache for Local, SMB NAS, and WebDAV files.
/// Uses a 2-worker reused SMB pool + fast 512 KB first-pass read + parallel FFmpeg decode so thumbnails pop in rapidly.
final class VideoThumbnailCache: @unchecked Sendable {

    static let shared = VideoThumbnailCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let cacheDir: URL
    private let extractQueue = DispatchQueue(label: "io.iina.vision.thumb.extract", qos: .userInitiated, attributes: .concurrent)
    private let decodeSemaphore = DispatchSemaphore(value: 2)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    // 2 persistent reused SMB workers (2 total connections max -> fast parallel loading, zero connection storm)
    private let smbWorkers = [SmbThumbnailWorker(), SmbThumbnailWorker()]
    private let workerCounter = OSAllocatedUnfairLock(initialState: 0)
    private let inflightLock = OSAllocatedUnfairLock(initialState: [String: Task<UIImage?, Never>]())
    private let failedLock = OSAllocatedUnfairLock(initialState: Set<String>())
    private let preloadLock = OSAllocatedUnfairLock(initialState: Task<Void, Never>?.none)
    private let pauseUntilLock = OSAllocatedUnfairLock(initialState: Date.distantPast)

    /// Temporarily yields NAS & CPU bandwidth to active video loading / seeking for `seconds`.
    func yieldForPlayback(seconds: TimeInterval = 3.5) {
        let target = Date().addingTimeInterval(seconds)
        pauseUntilLock.withLock { current in
            if target > current { current = target }
        }
    }

    private init() {
        memoryCache.countLimit = 400
        memoryCache.totalCostLimit = 80 * 1024 * 1024

        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        cacheDir = cachesRoot.appendingPathComponent("vpimp_thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    static func mediaKey(serverId: String, remotePath: String) -> String {
        "net:\(serverId):\(remotePath)"
    }

    private func nextSmbWorker() -> SmbThumbnailWorker {
        let idx = workerCounter.withLock { c -> Int in
            let current = c
            c &+= 1
            return current % 2
        }
        return smbWorkers[idx]
    }

    /// Synchronously returns a cached thumbnail from RAM or disk (0 network I/O).
    func cachedImage(for mediaKey: String) -> UIImage? {
        let nsKey = mediaKey as NSString
        if let mem = memoryCache.object(forKey: nsKey) {
            return mem
        }
        let fileURL = diskURL(for: mediaKey)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let img = UIImage(data: data) else {
            return nil
        }
        memoryCache.setObject(img, forKey: nsKey)
        return img
    }

    /// Quietly preloads & caches thumbnails for all uncached videos in a folder in the background,
    /// continuing even after the user starts playing a video and switches to the Player tab.
    func preloadFolder(server: NetworkServer, entries: [RemoteFileItem]) {
        let videoItems = entries.filter { !$0.isDirectory }
        guard !videoItems.isEmpty else { return }

        let newTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for item in videoItems {
                if Task.isCancelled { break }
                // Wait while active video load or seek has priority
                while true {
                    let waitSec = self.pauseUntilLock.withLock { $0.timeIntervalSinceNow }
                    if waitSec <= 0 || Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: UInt64(min(waitSec, 0.5) * 1_000_000_000))
                }
                if Task.isCancelled { break }
                let key = Self.mediaKey(serverId: server.id, remotePath: item.path)
                if self.cachedImage(for: key) != nil { continue }
                if self.failedLock.withLock({ $0.contains(key) }) { continue }

                _ = await self.thumbnail(
                    forNetworkServer: server,
                    remotePath: item.path,
                    fileName: item.name
                )
                // Gentle yield between files so active 3D video playback keeps 100% network & CPU priority
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        preloadLock.withLock { prev in
            prev?.cancel()
            prev = newTask
        }
    }

    /// Saves a snapshot directly from an active playback `CVPixelBuffer` (zero extra network I/O).
    func saveSnapshot(from pixelBuffer: CVPixelBuffer, mediaKey: String) {
        guard !mediaKey.isEmpty, cachedImage(for: mediaKey) == nil else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return }

        let targetW: CGFloat = 320
        let scale = min(1.0, targetW / extent.width)
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return }
        let uiImage = UIImage(cgImage: cgImage)
        failedLock.withLock { _ = $0.remove(mediaKey) }
        store(uiImage, for: mediaKey)
    }

    /// Returns a cached thumbnail immediately, or extracts & caches one in the background for SMB / WebDAV files.
    func thumbnail(
        forNetworkServer server: NetworkServer,
        remotePath: String,
        fileName: String
    ) async -> UIImage? {
        let key = Self.mediaKey(serverId: server.id, remotePath: remotePath)
        if let existing = cachedImage(for: key) {
            return existing
        }
        if failedLock.withLock({ $0.contains(key) }) {
            return nil
        }

        let task = inflightLock.withLock { map -> Task<UIImage?, Never> in
            if let existingTask = map[key] {
                return existingTask
            }
            let newTask = Task<UIImage?, Never> { [weak self] in
                guard let self else { return nil }
                defer {
                    self.inflightLock.withLock { _ = $0.removeValue(forKey: key) }
                }

                let result: UIImage?
                switch server.protocol {
                case .smb:
                    result = await self.extractSmbThumbnailFast(
                        server: server,
                        remotePath: remotePath,
                        fileName: fileName,
                        mediaKey: key
                    )

                case .webdav:
                    guard let url = WebDavService.buildURL(server: server, remotePath: remotePath, trailingSlash: false) else {
                        return nil
                    }
                    let headers = WebDavService.authHeaders(for: server)
                    result = await self.runLocalFFmpegExtraction(urlString: url.absoluteString, headers: headers, mediaKey: key, allowSeek: true)
                }

                if result == nil {
                    self.failedLock.withLock { _ = $0.insert(key) }
                }
                return result
            }
            map[key] = newTask
            return newTask
        }

        return await task.value
    }

    /// Fast 2-pass SMB head-read: tries a single 512 KB read first (succeeds in ~40ms for most videos),
    /// only escalating to 2 MB if the container has large leading attachments/headers.
    private func extractSmbThumbnailFast(
        server: NetworkServer,
        remotePath: String,
        fileName: String,
        mediaKey: String
    ) async -> UIImage? {
        let worker = nextSmbWorker()
        let ext = (fileName as NSString).pathExtension.lowercased()
        let safeExt = ext.isEmpty ? "mkv" : ext

        // Pass 1: 512 KB single SMB read
        guard var headData = await worker.readBytes(
            server: server,
            remotePath: remotePath,
            offset: 0,
            maxBytes: 512 * 1024
        ) else {
            return nil
        }

        if let img = await decodeFromData(headData, ext: safeExt, mediaKey: mediaKey) {
            return img
        }

        // For non-faststart MP4/MOV without a leading `moov` atom, skip Pass 2 immediately (avoid wasting 1.5 MB)
        if (safeExt == "mp4" || safeExt == "mov" || safeExt == "m4v"),
           headData.range(of: Data("moov".utf8)) == nil {
            return nil
        }

        // Pass 2 (only if 512 KB wasn't enough, e.g. BluRay MKV with big embedded fonts): read next 1.5 MB
        if let extra = await worker.readBytes(
            server: server,
            remotePath: remotePath,
            offset: UInt64(headData.count),
            maxBytes: 1536 * 1024
        ) {
            headData.append(extra)
            return await decodeFromData(headData, ext: safeExt, mediaKey: mediaKey)
        }
        return nil
    }

    private func decodeFromData(_ data: Data, ext: String, mediaKey: String) async -> UIImage? {
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_thumb_\(UUID().uuidString).\(ext)")
        do {
            try data.write(to: tmpURL, options: .atomic)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        return await runLocalFFmpegExtraction(urlString: tmpURL.path, headers: [:], mediaKey: mediaKey, allowSeek: false)
    }

    /// Returns a cached thumbnail or extracts one on demand for any Watch History item (Local, SMB, WebDAV, URL).
    func thumbnail(forHistoryItem item: WatchHistoryItem) async -> UIImage? {
        if let existing = cachedImage(for: item.mediaKey) {
            return existing
        }

        switch item.sourceType {
        case .network:
            guard let serverId = item.serverId,
                  let remotePath = item.remotePath,
                  let server = await MainActor.run(body: {
                      NetworkServerStore.load().first(where: { $0.id == serverId })
                  }) else {
                return nil
            }
            return await thumbnail(forNetworkServer: server, remotePath: remotePath, fileName: item.title)

        case .local:
            var targetURL: URL? = nil
            var scoped = false
            if let bookmark = item.localBookmarkData {
                var stale = false
                if let resolved = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) {
                    scoped = resolved.startAccessingSecurityScopedResource()
                    targetURL = resolved
                }
            }
            if targetURL == nil, let str = item.directURLString, let url = URL(string: str) {
                scoped = url.startAccessingSecurityScopedResource()
                targetURL = url
            }
            guard let localURL = targetURL else { return nil }
            defer {
                if scoped { localURL.stopAccessingSecurityScopedResource() }
            }
            return await runLocalFFmpegExtraction(urlString: localURL.path, headers: [:], mediaKey: item.mediaKey, allowSeek: true)

        case .url:
            guard let str = item.directURLString else { return nil }
            return await runLocalFFmpegExtraction(urlString: str, headers: [:], mediaKey: item.mediaKey, allowSeek: true)
        }
    }

    private func runLocalFFmpegExtraction(
        urlString: String,
        headers: [String: String],
        mediaKey: String,
        allowSeek: Bool
    ) async -> UIImage? {
        await withCheckedContinuation { continuation in
            extractQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.decodeSemaphore.wait()
                defer { self.decodeSemaphore.signal() }

                if let already = self.cachedImage(for: mediaKey) {
                    continuation.resume(returning: already)
                    return
                }
                let img = Self.extractKeyframeWithFFmpeg(
                    urlString: urlString,
                    headers: headers,
                    allowSeek: allowSeek
                )
                if let img {
                    self.store(img, for: mediaKey)
                }
                continuation.resume(returning: img)
            }
        }
    }

    private func store(_ image: UIImage, for mediaKey: String) {
        memoryCache.setObject(image, forKey: mediaKey as NSString)
        let url = diskURL(for: mediaKey)
        if let jpeg = image.jpegData(compressionQuality: 0.78) {
            try? jpeg.write(to: url, options: .atomic)
        }
    }

    private func diskURL(for mediaKey: String) -> URL {
        let digest = SHA256.hash(data: Data(mediaKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(hex).jpg")
    }

    // MARK: - Fast FFmpeg Keyframe Extractor

    private static func extractKeyframeWithFFmpeg(
        urlString: String,
        headers: [String: String],
        allowSeek: Bool
    ) -> UIImage? {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = nil
        var opts: OpaquePointer? = nil
        defer {
            if opts != nil { av_dict_free(&opts) }
            if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        }

        av_dict_set(&opts, "probesize", "524288", 0)
        av_dict_set(&opts, "analyzeduration", "500000", 0)
        av_dict_set(&opts, "rw_timeout", "5000000", 0)
        if !headers.isEmpty {
            let headerStr = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&opts, "headers", headerStr, 0)
        }

        guard avformat_open_input(&fmtCtx, urlString, nil, &opts) >= 0, let fmt = fmtCtx else {
            return nil
        }

        // Fast stream discovery without spending hundreds of ms analyzing TrueHD/DTS audio tracks
        fmt.pointee.max_analyze_duration = 300_000
        _ = avformat_find_stream_info(fmt, nil)

        var videoStreamIdx: Int32 = -1
        for i in 0..<Int(fmt.pointee.nb_streams) {
            if let stream = fmt.pointee.streams[i],
               let par = stream.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                let isAttachedPic = (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0
                if !isAttachedPic {
                    videoStreamIdx = Int32(i)
                    break
                } else if videoStreamIdx < 0 {
                    videoStreamIdx = Int32(i)
                }
            }
        }
        guard videoStreamIdx >= 0,
              let stream = fmt.pointee.streams[Int(videoStreamIdx)],
              let codecPar = stream.pointee.codecpar,
              let decoder = avcodec_find_decoder(codecPar.pointee.codec_id) else {
            return nil
        }

        var codecCtx = avcodec_alloc_context3(decoder)
        guard let ctx = codecCtx else { return nil }
        defer { avcodec_free_context(&codecCtx) }

        guard avcodec_parameters_to_context(ctx, codecPar) >= 0 else { return nil }
        ctx.pointee.thread_count = 2
        ctx.pointee.flags2 |= AV_CODEC_FLAG2_FAST
        ctx.pointee.skip_loop_filter = AVDISCARD_ALL
        guard avcodec_open2(ctx, decoder, nil) >= 0 else { return nil }

        var didSeek = false
        if allowSeek, fmt.pointee.duration > 0 {
            let durSec = Double(fmt.pointee.duration) / Double(AV_TIME_BASE)
            if durSec > 12.0 {
                let seekSec = min(30.0, max(5.0, durSec * 0.10))
                let targetTS = Int64(seekSec * Double(AV_TIME_BASE))
                if av_seek_frame(fmt, -1, targetTS, AVSEEK_FLAG_BACKWARD) >= 0 {
                    avcodec_flush_buffers(ctx)
                    didSeek = true
                }
            }
        }

        if let img = decodeBestFrame(fmt: fmt, ctx: ctx, videoStreamIdx: videoStreamIdx) {
            return img
        }

        if didSeek {
            av_seek_frame(fmt, -1, 0, AVSEEK_FLAG_BACKWARD)
            avcodec_flush_buffers(ctx)
            return decodeBestFrame(fmt: fmt, ctx: ctx, videoStreamIdx: videoStreamIdx)
        }
        return nil
    }

    private static func decodeBestFrame(
        fmt: UnsafeMutablePointer<AVFormatContext>,
        ctx: UnsafeMutablePointer<AVCodecContext>,
        videoStreamIdx: Int32
    ) -> UIImage? {
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        guard let pkt = packet, let frm = frame else {
            if packet != nil { av_packet_free(&packet) }
            if frame != nil { av_frame_free(&frame) }
            return nil
        }
        defer {
            av_packet_free(&packet)
            av_frame_free(&frame)
        }

        var videoPackets = 0
        var totalPackets = 0
        let maxVideoPackets = 160
        let maxTotalPackets = 1200

        while videoPackets < maxVideoPackets, totalPackets < maxTotalPackets, av_read_frame(fmt, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            totalPackets += 1
            if pkt.pointee.stream_index != videoStreamIdx { continue }
            videoPackets += 1

            if avcodec_send_packet(ctx, pkt) >= 0 {
                while avcodec_receive_frame(ctx, frm) == 0 {
                    if let img = convertFrameToUIImage(frm) {
                        return img
                    }
                }
            }
        }

        if avcodec_send_packet(ctx, nil) >= 0 {
            while avcodec_receive_frame(ctx, frm) == 0 {
                if let img = convertFrameToUIImage(frm) {
                    return img
                }
            }
        }
        return nil
    }

    private static func convertFrameToUIImage(_ frame: UnsafeMutablePointer<AVFrame>) -> UIImage? {
        let srcW = frame.pointee.width
        let srcH = frame.pointee.height
        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)
        guard srcW > 0, srcH > 0, srcFmt != AV_PIX_FMT_NONE else { return nil }

        let targetW: Int32 = 320
        let targetH: Int32 = max(2, (Int32(Double(srcH) * Double(targetW) / Double(srcW)) / 2) * 2)

        guard let swsCtx = sws_getContext(
            srcW, srcH, srcFmt,
            targetW, targetH, AV_PIX_FMT_RGBA,
            Int32(SWS_FAST_BILINEAR.rawValue), nil, nil, nil
        ) else {
            return nil
        }
        defer { sws_freeContext(swsCtx) }

        let dstStride = Int(targetW) * 4
        let byteCount = dstStride * Int(targetH)
        var rgba = Data(count: byteCount)

        let scaleOk = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            var dstData: [UnsafeMutablePointer<UInt8>?] = [base, nil, nil, nil]
            var dstLinesize: [Int32] = [Int32(dstStride), 0, 0, 0]

            let srcDataTuple = frame.pointee.data
            let srcLineTuple = frame.pointee.linesize
            var srcData: [UnsafePointer<UInt8>?] = [
                UnsafePointer(srcDataTuple.0),
                UnsafePointer(srcDataTuple.1),
                UnsafePointer(srcDataTuple.2),
                UnsafePointer(srcDataTuple.3)
            ]
            var srcLinesize: [Int32] = [
                srcLineTuple.0,
                srcLineTuple.1,
                srcLineTuple.2,
                srcLineTuple.3
            ]

            let outH = sws_scale(swsCtx, &srcData, &srcLinesize, 0, srcH, &dstData, &dstLinesize)
            return outH > 0
        }

        guard scaleOk else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: rgba as CFData),
              let cgImage = CGImage(
                width: Int(targetW),
                height: Int(targetH),
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: dstStride,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
