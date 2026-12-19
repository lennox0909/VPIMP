import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample
import QuartzCore
import UIKit
import os

struct ActiveSubtitleOverlay: Equatable, @unchecked Sendable {
    let text: String?
    let image: UIImage?
    let endTimeSec: Double
}

/// Native 4K lossless GPU hardware playback engine for Apple Vision Pro:
/// - Demuxes MKV / MP4 / MOV / TS / M2TS via FFmpeg `Libavformat`
/// - Feeds H.264 / HEVC (8-bit SDR & 10-bit HDR10) directly to Apple `AVSampleBufferVideoRenderer`
///   for 0% CPU hardware VideoToolbox decoding into GPU-resident IOSurface CVPixelBuffers (NV12 / P010)
/// - Decodes TrueHD 7.1 Atmos / DTS / AC-3 / EAC-3 / FLAC / AAC via `Libavcodec` + `Libswresample`
///   into `AVSampleBufferAudioRenderer`, hardware-synced via `AVSampleBufferRenderSynchronizer`
/// - Decodes embedded ASS / SRT text and BluRay HDMV PGS bitmap subtitles via `Libavcodec`.
final class Native4KHardwareEngine: @unchecked Sendable {

    struct Callbacks {
        var onTimeUpdate: (@Sendable (Double) -> Void)?
        var onDurationUpdate: (@Sendable (Double) -> Void)?
        var onPauseUpdate: (@Sendable (Bool) -> Void)?
        var onVideoSizeUpdate: (@Sendable (Int, Int) -> Void)?
        var onTracksUpdate: (@Sendable ([MediaTrackInfo], [MediaTrackInfo], Int, Int) -> Void)?
        var onSubtitleUpdate: (@Sendable (ActiveSubtitleOverlay?) -> Void)?
        var onFileLoaded: (@Sendable () -> Void)?
        var onError: (@Sendable (String) -> Void)?
    }

    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let videoRenderer = AVSampleBufferVideoRenderer()
    private let audioRenderer = AVSampleBufferAudioRenderer()

    private let demuxQueue = DispatchQueue(label: "io.iina.vision.hw4k.demux", qos: .userInitiated)
    private let callbackLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let frameListenerLock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (SendablePixelBuffer) -> Void]())

    private struct RuntimeState: @unchecked Sendable {
        var isRunning: Bool = false
        var generation: UInt64 = 0
        var isPaused: Bool = false
        var desiredRate: Float = 1.0
        var pendingSeekSec: Double?
        var pendingAudioStreamIndex: Int32?
        var pendingSubtitleStreamIndex: Int32?
        var latestBuffer: SendablePixelBuffer?
        var latestSurfaceID: UInt32 = 0
        var frameSerial: UInt64 = 0
        var durationSec: Double = 0
        var currentSubtitle: ActiveSubtitleOverlay?
    }

    private let state = OSAllocatedUnfairLock(initialState: RuntimeState())
    private var displayTimer: DispatchSourceTimer?

    // Map 1-based track IDs (matching MediaTrackInfo) to FFmpeg stream indices
    private let streamMapLock = OSAllocatedUnfairLock(initialState: (audio: [Int: Int32](), sub: [Int: Int32]()))

    init() {
        configureAudioSession()
        synchronizer.addRenderer(videoRenderer)
        synchronizer.addRenderer(audioRenderer)
        startDisplayPollLoop()
    }

    deinit {
        stop()
        displayTimer?.cancel()
    }

    func setCallbacks(_ callbacks: Callbacks) {
        callbackLock.withLock { $0 = callbacks }
    }

    @discardableResult
    func addFrameListener(_ listener: @escaping @Sendable (SendablePixelBuffer) -> Void) -> UUID {
        let id = UUID()
        frameListenerLock.withLock { $0[id] = listener }
        return id
    }

    func removeFrameListener(_ id: UUID) {
        _ = frameListenerLock.withLock { $0.removeValue(forKey: id) }
    }

    func latestPixelBuffer() -> (buffer: CVPixelBuffer, serial: UInt64)? {
        let res: (SendablePixelBuffer, UInt64)? = state.withLock { s in
            guard let buf = s.latestBuffer else { return nil }
            return (buf, s.frameSerial)
        }
        guard let (wrapped, serial) = res else { return nil }
        return (wrapped.buffer, serial)
    }

    /// Probes & starts hardware 4K playback. Calls `onFallbackNeeded` if the codec is unsupported by VideoToolbox.
    func load(
        urlString: String,
        httpHeaders: [String: String] = [:],
        startPositionSec: Double = 0.0,
        rate: Float = 1.0,
        initialAudioTrackId: Int? = nil,
        initialSubtitleTrackId: Int? = nil,
        onFallbackNeeded: @escaping @Sendable () -> Void
    ) {
        let myGen = state.withLock { s -> UInt64 in
            s.generation &+= 1
            s.isRunning = true
            s.isPaused = false
            s.desiredRate = rate
            s.pendingSeekSec = nil
            s.pendingAudioStreamIndex = nil
            s.pendingSubtitleStreamIndex = nil
            s.latestBuffer = nil
            s.latestSurfaceID = 0
            s.currentSubtitle = nil
            return s.generation
        }

        flushRenderers(to: startPositionSec, rate: 0.0)

        demuxQueue.async { [weak self] in
            self?.runDemuxSession(
                urlString: urlString,
                httpHeaders: httpHeaders,
                startSec: startPositionSec,
                generation: myGen,
                initialAudioTrackId: initialAudioTrackId,
                initialSubtitleTrackId: initialSubtitleTrackId,
                onFallbackNeeded: onFallbackNeeded
            )
        }
    }

    func setPaused(_ paused: Bool) {
        let rate = state.withLock { s -> Float in
            s.isPaused = paused
            return paused ? 0.0 : s.desiredRate
        }
        synchronizer.rate = rate
        let cbs = callbackLock.withLock { $0 }
        cbs.onPauseUpdate?(paused)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        state.withLock { s in
            s.pendingSeekSec = clamped
            s.currentSubtitle = nil
        }
        callbackLock.withLock { $0 }.onSubtitleUpdate?(nil)
    }

    func setRate(_ rate: Float) {
        let effectiveRate = state.withLock { s -> Float in
            s.desiredRate = rate
            return s.isPaused ? 0.0 : rate
        }
        synchronizer.rate = effectiveRate
    }

    func selectAudioTrack(_ trackId: Int) {
        let streamIdx = streamMapLock.withLock { $0.audio[trackId] }
        state.withLock { s in
            s.pendingAudioStreamIndex = streamIdx ?? -1
        }
    }

    func selectSubtitleTrack(_ trackId: Int) {
        let streamIdx: Int32 = trackId <= 0 ? -1 : (streamMapLock.withLock { $0.sub[trackId] } ?? -1)
        state.withLock { s in
            s.pendingSubtitleStreamIndex = streamIdx
            s.currentSubtitle = nil
        }
        callbackLock.withLock { $0 }.onSubtitleUpdate?(nil)
    }

    func stop() {
        state.withLock { s in
            s.generation &+= 1
            s.isRunning = false
            s.isPaused = true
            s.latestBuffer = nil
            s.currentSubtitle = nil
        }
        synchronizer.rate = 0.0
        videoRenderer.flush(removingDisplayedImage: true)
        audioRenderer.flush()
        callbackLock.withLock { $0 }.onSubtitleUpdate?(nil)
    }

    // MARK: - Private Setup & 60Hz Display Poll

    private func configureAudioSession() {
        demuxQueue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback, options: [])
            try? session.setActive(true)
        }
    }

    private func flushRenderers(to seconds: Double, rate: Float) {
        videoRenderer.flush(removingDisplayedImage: false)
        audioRenderer.flush()
        let cm = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        synchronizer.setRate(rate, time: cm)
    }

    private func startDisplayPollLoop() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "io.iina.vision.hw4k.poll", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        var tickCount = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let running = self.state.withLock { $0.isRunning }
            guard running else { return }

            if let pb = self.videoRenderer.displayedPixelBuffer() {
                let surfaceID: UInt32
                if let ioSurf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
                    surfaceID = IOSurfaceGetID(ioSurf)
                } else {
                    surfaceID = 0
                }

                let wrapped = SendablePixelBuffer(buffer: pb)
                let isNew = self.state.withLock { s -> Bool in
                    if surfaceID != 0 && surfaceID == s.latestSurfaceID {
                        return false
                    }
                    s.latestSurfaceID = surfaceID
                    s.latestBuffer = wrapped
                    s.frameSerial &+= 1
                    return true
                }

                if isNew {
                    let listeners = self.frameListenerLock.withLock { Array($0.values) }
                    for listener in listeners {
                        listener(wrapped)
                    }
                }
            }

            tickCount += 1
            if tickCount % 15 == 0 {
                let nowSec = self.synchronizer.currentTime().seconds
                if nowSec.isFinite, nowSec >= 0 {
                    let cbs = self.callbackLock.withLock { $0 }
                    cbs.onTimeUpdate?(nowSec)

                    // Expire subtitle when past its end time
                    let expired = self.state.withLock { s -> Bool in
                        guard let sub = s.currentSubtitle, sub.endTimeSec > 0, nowSec > sub.endTimeSec else {
                            return false
                        }
                        s.currentSubtitle = nil
                        return true
                    }
                    if expired {
                        cbs.onSubtitleUpdate?(nil)
                    }
                }
            }
        }
        timer.resume()
        self.displayTimer = timer
    }

    // MARK: - FFmpeg Demux + Hardware Video + Audio/Subtitle Decode Loop

    private func runDemuxSession(
        urlString: String,
        httpHeaders: [String: String],
        startSec: Double,
        generation myGen: UInt64,
        initialAudioTrackId: Int?,
        initialSubtitleTrackId: Int?,
        onFallbackNeeded: @escaping @Sendable () -> Void
    ) {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = nil
        var opts: OpaquePointer? = nil
        av_dict_set(&opts, "reconnect", "1", 0)
        av_dict_set(&opts, "reconnect_streamed", "1", 0)
        av_dict_set(&opts, "reconnect_delay_max", "5", 0)
        if !httpHeaders.isEmpty {
            let headerStr = httpHeaders.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&opts, "headers", headerStr, 0)
        }

        let openRet = avformat_open_input(&fmtCtx, urlString, nil, &opts)
        av_dict_free(&opts)
        guard openRet >= 0, let ctx = fmtCtx else {
            if isCurrentGeneration(myGen) { onFallbackNeeded() }
            return
        }
        defer { avformat_close_input(&fmtCtx) }

        guard avformat_find_stream_info(ctx, nil) >= 0 else {
            if isCurrentGeneration(myGen) { onFallbackNeeded() }
            return
        }

        // Find primary video stream and verify H.264 / HEVC with valid avcC / hvcC extradata
        let videoStreamIdx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard videoStreamIdx >= 0,
              let streams = ctx.pointee.streams,
              let vStream = streams[Int(videoStreamIdx)],
              let vCodecPar = vStream.pointee.codecpar,
              let videoFormatDesc = Self.makeVideoFormatDescription(from: vCodecPar) else {
            if isCurrentGeneration(myGen) { onFallbackNeeded() }
            return
        }

        let videoWidth = Int(vCodecPar.pointee.width)
        let videoHeight = Int(vCodecPar.pointee.height)
        let durationSec: Double = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(AV_TIME_BASE) : 0.0

        // Discover audio & subtitle tracks
        var audioTracks: [MediaTrackInfo] = []
        var subTracks: [MediaTrackInfo] = []
        var audioMap: [Int: Int32] = [:]
        var subMap: [Int: Int32] = [:]
        var activeAudioIdx: Int32 = -1
        var activeSubIdx: Int32 = -1
        var activeAid = 0
        var activeSid = 0

        let nbStreams = Int(ctx.pointee.nb_streams)
        for i in 0..<nbStreams {
            guard let st = streams[i], let par = st.pointee.codecpar else { continue }
            let type = par.pointee.codec_type
            let title = Self.metadataValue(st.pointee.metadata, key: "title")
            let lang = Self.metadataValue(st.pointee.metadata, key: "language")
            let codecName = avcodec_get_name(par.pointee.codec_id).map { String(cString: $0) } ?? ""

            if type == AVMEDIA_TYPE_AUDIO {
                let tid = audioTracks.count + 1
                audioTracks.append(MediaTrackInfo(id: tid, title: title, language: lang, codec: codecName))
                audioMap[tid] = Int32(i)
                if activeAudioIdx < 0 {
                    activeAudioIdx = Int32(i)
                    activeAid = tid
                }
            } else if type == AVMEDIA_TYPE_SUBTITLE {
                let tid = subTracks.count + 1
                subTracks.append(MediaTrackInfo(id: tid, title: title, language: lang, codec: codecName))
                subMap[tid] = Int32(i)
                if activeSubIdx < 0, lang.lowercased().hasPrefix("zh") || lang.lowercased().hasPrefix("chi") {
                    activeSubIdx = Int32(i)
                    activeSid = tid
                }
            }
        }

        if let reqAid = initialAudioTrackId, let mapped = audioMap[reqAid] {
            activeAudioIdx = mapped
            activeAid = reqAid
        }
        if let reqSid = initialSubtitleTrackId {
            if reqSid <= 0 {
                activeSubIdx = -1
                activeSid = 0
            } else if let mapped = subMap[reqSid] {
                activeSubIdx = mapped
                activeSid = reqSid
            }
        }

        let finalAudioMap = audioMap
        let finalSubMap = subMap
        streamMapLock.withLock { m in
            m.audio = finalAudioMap
            m.sub = finalSubMap
        }

        state.withLock { $0.durationSec = durationSec }
        let cbs = callbackLock.withLock { $0 }
        cbs.onVideoSizeUpdate?(videoWidth, videoHeight)
        cbs.onDurationUpdate?(durationSec)
        cbs.onTracksUpdate?(audioTracks, subTracks, activeAid, activeSid)
        cbs.onFileLoaded?()

        // Open audio & subtitle decoders
        var audioDecoder = AudioDecoderBox(stream: activeAudioIdx >= 0 ? streams[Int(activeAudioIdx)] : nil)
        var subDecoder = SubtitleDecoderBox(stream: activeSubIdx >= 0 ? streams[Int(activeSubIdx)] : nil)
        defer {
            audioDecoder.close()
            subDecoder.close()
        }

        // Initial seek if resuming
        if startSec >= 2.0 {
            let targetTs = Int64(startSec * Double(AV_TIME_BASE))
            av_seek_frame(ctx, -1, targetTs, AVSEEK_FLAG_BACKWARD)
            audioDecoder.flush()
            subDecoder.flush()
        }

        var hasStartedClock = false
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let pkt = packet else { return }

        while isCurrentGeneration(myGen) {
            // Handle pending seek
            if let seekTarget = state.withLock({ s -> Double? in
                let t = s.pendingSeekSec
                s.pendingSeekSec = nil
                return t
            }) {
                let targetTs = Int64(seekTarget * Double(AV_TIME_BASE))
                av_seek_frame(ctx, -1, targetTs, AVSEEK_FLAG_BACKWARD)
                audioDecoder.flush()
                subDecoder.flush()
                let rate = state.withLock { $0.isPaused ? Float(0.0) : $0.desiredRate }
                flushRenderers(to: seekTarget, rate: rate)
                hasStartedClock = true
            }

            // Handle audio track switch
            if let newAudioIdx = state.withLock({ s -> Int32? in
                let idx = s.pendingAudioStreamIndex
                s.pendingAudioStreamIndex = nil
                return idx
            }) {
                if newAudioIdx != activeAudioIdx {
                    activeAudioIdx = newAudioIdx
                    audioDecoder.close()
                    audioDecoder = AudioDecoderBox(stream: activeAudioIdx >= 0 ? streams[Int(activeAudioIdx)] : nil)
                    audioRenderer.flush()
                }
            }

            // Handle subtitle track switch
            if let newSubIdx = state.withLock({ s -> Int32? in
                let idx = s.pendingSubtitleStreamIndex
                s.pendingSubtitleStreamIndex = nil
                return idx
            }) {
                if newSubIdx != activeSubIdx {
                    activeSubIdx = newSubIdx
                    subDecoder.close()
                    subDecoder = SubtitleDecoderBox(stream: activeSubIdx >= 0 ? streams[Int(activeSubIdx)] : nil)
                }
            }

            // Pace demuxing so we don't overflow video/audio renderer queues (~1.5s ahead)
            if hasStartedClock && !videoRenderer.isReadyForMoreMediaData && !audioRenderer.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }

            let readRet = av_read_frame(ctx, pkt)
            if readRet < 0 {
                // End of file or transient read end: wait briefly for seeks or stop
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            defer { av_packet_unref(pkt) }

            let streamIdx = pkt.pointee.stream_index

            if streamIdx == videoStreamIdx {
                guard let vStream = streams[Int(streamIdx)] else { continue }
                let tb = vStream.pointee.time_base
                let ptsVal = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
                let ptsSec = ptsVal != Int64.min ? Double(ptsVal) * Double(tb.num) / Double(tb.den) : 0.0

                if !hasStartedClock {
                    let rate = state.withLock { $0.isPaused ? Float(0.0) : $0.desiredRate }
                    flushRenderers(to: max(0, ptsSec), rate: rate)
                    hasStartedClock = true
                }

                // Wait briefly if video renderer queue is full
                while isCurrentGeneration(myGen) && !videoRenderer.isReadyForMoreMediaData {
                    if state.withLock({ $0.pendingSeekSec != nil }) { break }
                    Thread.sleep(forTimeInterval: 0.005)
                }

                if let sb = Self.makeVideoSampleBuffer(packet: pkt, timeBase: tb, formatDesc: videoFormatDesc) {
                    if videoRenderer.status == .failed {
                        videoRenderer.flush(removingDisplayedImage: false)
                    }
                    videoRenderer.enqueue(sb)
                }
            } else if streamIdx == activeAudioIdx {
                guard let aStream = streams[Int(streamIdx)] else { continue }
                let tb = aStream.pointee.time_base
                let pcmBuffers = audioDecoder.decode(packet: pkt, timeBase: tb)
                for sb in pcmBuffers {
                    while isCurrentGeneration(myGen) && !audioRenderer.isReadyForMoreMediaData {
                        if state.withLock({ $0.pendingSeekSec != nil }) { break }
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    if audioRenderer.status == .failed {
                        audioRenderer.flush()
                    }
                    audioRenderer.enqueue(sb)
                }
            } else if streamIdx == activeSubIdx {
                guard let sStream = streams[Int(streamIdx)] else { continue }
                let tb = sStream.pointee.time_base
                if let overlay = subDecoder.decode(packet: pkt, timeBase: tb) {
                    state.withLock { $0.currentSubtitle = overlay }
                    callbackLock.withLock { $0 }.onSubtitleUpdate?(overlay)
                }
            }
        }
    }

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        state.withLock { $0.isRunning && $0.generation == gen }
    }

    // MARK: - CMVideoFormatDescription & CMSampleBuffer Builders

    private static func makeVideoFormatDescription(from par: UnsafePointer<AVCodecParameters>) -> CMVideoFormatDescription? {
        let codecId = par.pointee.codec_id
        let width = par.pointee.width
        let height = par.pointee.height
        guard width > 0, height > 0,
              let extra = par.pointee.extradata,
              par.pointee.extradata_size > 4 else {
            return nil
        }

        let extraData = Data(bytes: extra, count: Int(par.pointee.extradata_size))
        let codecType: CMVideoCodecType
        let atomKey: String

        if codecId == AV_CODEC_ID_H264 {
            // Must be AVCC format (starts with version byte 0x01, not Annex-B 0x00 0x00 0x00 0x01)
            guard extraData[0] == 1 else { return nil }
            codecType = kCMVideoCodecType_H264
            atomKey = "avcC"
        } else if codecId == AV_CODEC_ID_HEVC {
            guard extraData[0] == 1 else { return nil }
            codecType = kCMVideoCodecType_HEVC
            atomKey = "hvcC"
        } else {
            return nil
        }

        let atoms: [String: Any] = [atomKey: extraData]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms,
            kCMFormatDescriptionExtension_FullRangeVideo: par.pointee.color_range == AVCOL_RANGE_JPEG
        ]

        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDesc
        )
        return status == noErr ? formatDesc : nil
    }

    private static func makeVideoSampleBuffer(
        packet: UnsafeMutablePointer<AVPacket>,
        timeBase: AVRational,
        formatDesc: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let size = Int(packet.pointee.size)
        guard size > 0, let data = packet.pointee.data else { return nil }

        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: size,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: size,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status1 == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }
        guard CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == kCMBlockBufferNoErr else {
            return nil
        }

        let scale = Double(timeBase.num) / Double(max(1, timeBase.den))
        let pts = packet.pointee.pts != Int64.min
            ? CMTime(seconds: Double(packet.pointee.pts) * scale, preferredTimescale: 90000)
            : .invalid
        let dts = packet.pointee.dts != Int64.min
            ? CMTime(seconds: Double(packet.pointee.dts) * scale, preferredTimescale: 90000)
            : .invalid
        let dur = packet.pointee.duration > 0
            ? CMTime(seconds: Double(packet.pointee.duration) * scale, preferredTimescale: 90000)
            : .invalid

        var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var sampleSize = size
        var sampleBuffer: CMSampleBuffer?
        let status2 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status2 == noErr, let sb = sampleBuffer else { return nil }

        let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        if !isKey, let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }

    private static func metadataValue(_ dict: OpaquePointer?, key: String) -> String {
        guard let dict, let entry = av_dict_get(dict, key, nil, 0), let val = entry.pointee.value else {
            return ""
        }
        return String(cString: val)
    }
}

// MARK: - FFmpeg Audio Decoder (TrueHD / DTS / AC-3 / EAC-3 / FLAC / AAC -> Float32 48kHz Stereo PCM)

private final class AudioDecoderBox {
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var swrCtx: OpaquePointer?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private var audioFormatDesc: CMAudioFormatDescription?
    private let outSampleRate: Int32 = 48000
    private let outChannels: UInt32 = 2

    init(stream: UnsafeMutablePointer<AVStream>?) {
        guard let stream, let par = stream.pointee.codecpar,
              let codec = avcodec_find_decoder(par.pointee.codec_id),
              let ctx = avcodec_alloc_context3(codec) else { return }

        guard avcodec_parameters_to_context(ctx, par) >= 0,
              avcodec_open2(ctx, codec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&tmp)
            return
        }

        self.codecCtx = ctx
        self.frame = av_frame_alloc()

        var outLayout = AVChannelLayout()
        av_channel_layout_default(&outLayout, Int32(outChannels))
        var inLayout = ctx.pointee.ch_layout
        if inLayout.nb_channels <= 0 {
            av_channel_layout_default(&inLayout, 2)
        }

        var swr: OpaquePointer?
        if swr_alloc_set_opts2(
            &swr,
            &outLayout,
            AV_SAMPLE_FMT_FLT,
            outSampleRate,
            &inLayout,
            ctx.pointee.sample_fmt,
            max(8000, ctx.pointee.sample_rate),
            0,
            nil
        ) >= 0, let swr, swr_init(swr) >= 0 {
            self.swrCtx = swr
        }
        av_channel_layout_uninit(&outLayout)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(outSampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: outChannels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: outChannels * 4,
            mChannelsPerFrame: outChannels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        self.audioFormatDesc = desc
    }

    func flush() {
        if let ctx = codecCtx {
            avcodec_flush_buffers(ctx)
        }
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) -> [CMSampleBuffer] {
        guard let ctx = codecCtx, let swr = swrCtx, let frame, let formatDesc = audioFormatDesc else {
            return []
        }
        guard avcodec_send_packet(ctx, packet) >= 0 else { return [] }

        var results: [CMSampleBuffer] = []
        let scale = Double(timeBase.num) / Double(max(1, timeBase.den))

        while avcodec_receive_frame(ctx, frame) == 0 {
            defer { av_frame_unref(frame) }
            let inSamples = frame.pointee.nb_samples
            guard inSamples > 0 else { continue }

            let maxOutSamples = Int(av_rescale_rnd(
                swr_get_delay(swr, Int64(max(8000, ctx.pointee.sample_rate))) + Int64(inSamples),
                Int64(outSampleRate),
                Int64(max(8000, ctx.pointee.sample_rate)),
                AV_ROUND_UP
            ))
            guard maxOutSamples > 0 else { continue }

            let byteCapacity = maxOutSamples * Int(outChannels) * 4
            var pcmData = Data(count: byteCapacity)
            let convertedSamples: Int32 = pcmData.withUnsafeMutableBytes { outRaw in
                var outPtr = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return withUnsafePointer(to: frame.pointee.extended_data) { inDataPtr in
                    var srcPtr = UnsafePointer<UnsafePointer<UInt8>?>(OpaquePointer(inDataPtr.pointee))
                    return swr_convert(swr, &outPtr, Int32(maxOutSamples), srcPtr, inSamples)
                }
            }
            guard convertedSamples > 0 else { continue }

            let actualBytes = Int(convertedSamples) * Int(outChannels) * 4
            let ptsVal = frame.pointee.best_effort_timestamp != Int64.min ? frame.pointee.best_effort_timestamp : frame.pointee.pts
            let ptsSec = ptsVal != Int64.min ? Double(ptsVal) * scale : 0.0
            let pts = CMTime(seconds: max(0, ptsSec), preferredTimescale: outSampleRate)

            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: actualBytes,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: actualBytes,
                flags: 0,
                blockBufferOut: &blockBuffer
            ) == kCMBlockBufferNoErr, let block = blockBuffer else { continue }

            let copyStatus = pcmData.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: actualBytes)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            var sb: CMSampleBuffer?
            let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: formatDesc,
                sampleCount: Int(convertedSamples),
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            )
            if sbStatus == noErr, let sb {
                results.append(sb)
            }
        }
        return results
    }

    func close() {
        if let f = frame {
            var tmp: UnsafeMutablePointer<AVFrame>? = f
            av_frame_free(&tmp)
            frame = nil
        }
        if let s = swrCtx {
            var tmp: OpaquePointer? = s
            swr_free(&tmp)
            swrCtx = nil
        }
        if let ctx = codecCtx {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&tmp)
            codecCtx = nil
        }
    }
}

// MARK: - FFmpeg Subtitle Decoder (ASS / SRT text + BluRay HDMV PGS bitmaps)

private final class SubtitleDecoderBox {
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?

    init(stream: UnsafeMutablePointer<AVStream>?) {
        guard let stream, let par = stream.pointee.codecpar,
              let codec = avcodec_find_decoder(par.pointee.codec_id),
              let ctx = avcodec_alloc_context3(codec) else { return }

        guard avcodec_parameters_to_context(ctx, par) >= 0,
              avcodec_open2(ctx, codec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&tmp)
            return
        }
        self.codecCtx = ctx
    }

    func flush() {
        if let ctx = codecCtx {
            avcodec_flush_buffers(ctx)
        }
    }

    func decode(packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) -> ActiveSubtitleOverlay? {
        guard let ctx = codecCtx else { return nil }
        var sub = AVSubtitle()
        var gotSub: Int32 = 0
        let ret = avcodec_decode_subtitle2(ctx, &sub, &gotSub, packet)
        guard ret >= 0, gotSub != 0 else { return nil }
        defer { avsubtitle_free(&sub) }

        let scale = Double(timeBase.num) / Double(max(1, timeBase.den))
        let basePts = packet.pointee.pts != Int64.min ? Double(packet.pointee.pts) * scale : 0.0
        let durSec = sub.end_display_time > 0
            ? Double(sub.end_display_time) / 1000.0
            : (packet.pointee.duration > 0 ? Double(packet.pointee.duration) * scale : 4.0)
        let endSec = basePts + max(0.5, min(15.0, durSec))

        if sub.num_rects == 0 {
            return ActiveSubtitleOverlay(text: nil, image: nil, endTimeSec: 0)
        }

        var lines: [String] = []
        var bitmapImage: UIImage?

        for i in 0..<Int(sub.num_rects) {
            guard let rectPtr = sub.rects?[i] else { continue }
            let rect = rectPtr.pointee
            if rect.type == SUBTITLE_ASS, let assPtr = rect.ass {
                let cleaned = Self.stripASSTags(String(cString: assPtr))
                if !cleaned.isEmpty { lines.append(cleaned) }
            } else if rect.type == SUBTITLE_TEXT, let txtPtr = rect.text {
                let t = String(cString: txtPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { lines.append(t) }
            } else if rect.type == SUBTITLE_BITMAP, bitmapImage == nil {
                bitmapImage = Self.renderBitmapRect(rect)
            }
        }

        let text = lines.isEmpty ? nil : lines.joined(separator: "\n")
        return ActiveSubtitleOverlay(text: text, image: bitmapImage, endTimeSec: endSec)
    }

    private static func stripASSTags(_ raw: String) -> String {
        // ASS dialogue format: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text"
        var body = raw
        let parts = raw.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        if parts.count == 9 {
            body = String(parts[8])
        }
        // Remove {...} override tags and convert \N / \n to newline
        var out = ""
        var inBrace = false
        for ch in body {
            if ch == "{" { inBrace = true; continue }
            if ch == "}" { inBrace = false; continue }
            if !inBrace { out.append(ch) }
        }
        return out
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func renderBitmapRect(_ rect: AVSubtitleRect) -> UIImage? {
        let w = Int(rect.w)
        let h = Int(rect.h)
        guard w > 0, h > 0,
              let indices = rect.data.0,
              let paletteRaw = rect.data.1 else { return nil }

        let stride = Int(rect.linesize.0)
        let palette = UnsafeRawPointer(paletteRaw).assumingMemoryBound(to: UInt32.self)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)

        for y in 0..<h {
            let row = indices.advanced(by: y * stride)
            for x in 0..<w {
                let idx = Int(row[x])
                let argb = palette[idx]
                let a = UInt8((argb >> 24) & 0xFF)
                let r = UInt8((argb >> 16) & 0xFF)
                let g = UInt8((argb >> 8) & 0xFF)
                let b = UInt8(argb & 0xFF)
                let outIdx = (y * w + x) * 4
                rgba[outIdx] = r
                rgba[outIdx + 1] = g
                rgba[outIdx + 2] = b
                rgba[outIdx + 3] = a
            }
        }

        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImg = CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cgImg)
    }

    func close() {
        if let ctx = codecCtx {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = ctx
            avcodec_free_context(&tmp)
            codecCtx = nil
        }
    }
}
