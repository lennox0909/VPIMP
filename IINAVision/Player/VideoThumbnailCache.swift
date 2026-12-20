import CoreGraphics
import CoreImage
import CoreVideo
import CryptoKit
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswscale
import UIKit
import os

/// Persistent on-disk + in-memory video thumbnail generator & cache for Local, SMB NAS, and WebDAV files.
/// Uses FFmpeg (`Libavformat` + `Libavcodec` + `Libswscale`) with 2-stage seek fallback so EVERY video format
/// (MKV, WMV, ASF, MP4, MOV, AVI, TS, WebM) reliably produces a cached 320×180 JPEG preview.
final class VideoThumbnailCache: @unchecked Sendable {

    static let shared = VideoThumbnailCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let cacheDir: URL
    private let extractQueue = DispatchQueue(label: "io.iina.vision.thumb.extract", qos: .utility, attributes: .concurrent)
    private let concurrencySemaphore = DispatchSemaphore(value: 2)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let inflightLock = OSAllocatedUnfairLock(initialState: [String: Task<UIImage?, Never>]())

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

        // Coalesce duplicate requests so all callers await the SAME in-flight extraction task
        let task = inflightLock.withLock { map -> Task<UIImage?, Never> in
            if let existingTask = map[key] {
                return existingTask
            }
            let newTask = Task<UIImage?, Never> { [weak self] in
                guard let self else { return nil }
                defer {
                    self.inflightLock.withLock { _ = $0.removeValue(forKey: key) }
                }

                let targetURLString: String
                var headers: [String: String] = [:]

                switch server.protocol {
                case .smb:
                    guard let proxyURL = try? await LocalSmbStreamProxy.shared.registerStream(
                        server: server,
                        remotePath: remotePath,
                        fileName: fileName
                    ) else {
                        return nil
                    }
                    targetURLString = proxyURL.absoluteString

                case .webdav:
                    guard let url = WebDavService.buildURL(server: server, remotePath: remotePath, trailingSlash: false) else {
                        return nil
                    }
                    targetURLString = url.absoluteString
                    headers = WebDavService.authHeaders(for: server)
                }

                return await self.runExtraction(urlString: targetURLString, headers: headers, mediaKey: key)
            }
            map[key] = newTask
            return newTask
        }

        return await task.value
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
            return await runExtraction(urlString: localURL.path, headers: [:], mediaKey: item.mediaKey)

        case .url:
            guard let str = item.directURLString else { return nil }
            return await runExtraction(urlString: str, headers: [:], mediaKey: item.mediaKey)
        }
    }

    private func runExtraction(urlString: String, headers: [String: String], mediaKey: String) async -> UIImage? {
        await withCheckedContinuation { continuation in
            extractQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.concurrencySemaphore.wait()
                defer { self.concurrencySemaphore.signal() }

                if let already = self.cachedImage(for: mediaKey) {
                    continuation.resume(returning: already)
                    return
                }

                let img = Self.extractKeyframeWithFFmpeg(urlString: urlString, headers: headers)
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

    // MARK: - Universal FFmpeg Keyframe Extractor (2-Stage Seek Fallback)

    private static func extractKeyframeWithFFmpeg(
        urlString: String,
        headers: [String: String]
    ) -> UIImage? {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = nil
        var opts: OpaquePointer? = nil
        defer {
            if opts != nil { av_dict_free(&opts) }
            if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        }

        // Generous probe budget so MKVs with embedded fonts/covers, WMV/ASF, and MP4s with trailing moov all open cleanly
        av_dict_set(&opts, "probesize", "4194304", 0)       // 4 MB
        av_dict_set(&opts, "analyzeduration", "3000000", 0) // 3 seconds
        av_dict_set(&opts, "rw_timeout", "8000000", 0)      // 8 seconds
        if !headers.isEmpty {
            let headerStr = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&opts, "headers", headerStr, 0)
        }

        guard avformat_open_input(&fmtCtx, urlString, nil, &opts) >= 0, let fmt = fmtCtx else {
            return nil
        }
        guard avformat_find_stream_info(fmt, nil) >= 0 else {
            return nil
        }

        var videoStreamIdx: Int32 = -1
        for i in 0..<Int(fmt.pointee.nb_streams) {
            if let stream = fmt.pointee.streams[i],
               let par = stream.pointee.codecpar,
               par.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                // Skip attached JPEG cover art streams if a real video stream exists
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
        guard avcodec_open2(ctx, decoder, nil) >= 0 else { return nil }

        // Stage 1: Try seeking to ~10% (5s–45s) to skip black intros
        var didSeek = false
        if fmt.pointee.duration > 0 {
            let durSec = Double(fmt.pointee.duration) / Double(AV_TIME_BASE)
            if durSec > 12.0 {
                let seekSec = min(45.0, max(5.0, durSec * 0.10))
                let targetTS = Int64(seekSec * Double(AV_TIME_BASE))
                if av_seek_frame(fmt, -1, targetTS, AVSEEK_FLAG_BACKWARD) >= 0 {
                    avcodec_flush_buffers(ctx)
                    didSeek = true
                }
            }
        }

        if let img = decodeFirstFrame(fmt: fmt, ctx: ctx, videoStreamIdx: videoStreamIdx) {
            return img
        }

        // Stage 2 Fallback: If seeking failed or landed in an unindexed region (common in WMV/ASF/AVI),
        // rewind to 0s and grab the very first decodable frame.
        if didSeek {
            av_seek_frame(fmt, -1, 0, AVSEEK_FLAG_BACKWARD)
            avcodec_flush_buffers(ctx)
            return decodeFirstFrame(fmt: fmt, ctx: ctx, videoStreamIdx: videoStreamIdx)
        }
        return nil
    }

    private static func decodeFirstFrame(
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
        let maxVideoPackets = 400
        let maxTotalPackets = 3500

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

        // Flush decoder for very short clips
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
