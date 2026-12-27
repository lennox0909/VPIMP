import AVFoundation
import CoreText
import CoreVideo
import Foundation
import Libmpv
import QuartzCore
import os

enum VideoTransferFunction: UInt32, Sendable, Equatable {
    case sdr = 0      // BT.709 / BT.1886 / sRGB
    case pq = 1       // HDR10 / Dolby Vision (SMPTE ST 2084 PQ)
    case hlg = 2      // Hybrid Log-Gamma (ARIB STD-B67)
}

struct VideoColorProfile: Sendable, Equatable {
    var transfer: VideoTransferFunction = .sdr
    var isBT2020: Bool = false

    var displayLabel: String {
        switch transfer {
        case .sdr: return "SDR"
        case .pq: return isBT2020 ? "HDR10 (PQ · BT.2020)" : "HDR (PQ)"
        case .hlg: return isBT2020 ? "HDR (HLG · BT.2020)" : "HDR (HLG)"
        }
    }
}

struct SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

struct MediaTrackInfo: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let language: String
    let codec: String

    var displayName: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !language.isEmpty { parts.append(language.uppercased()) }
        if !codec.isEmpty { parts.append(codec.uppercased()) }
        return parts.isEmpty ? "軌道 #\(id)" : parts.joined(separator: " · ")
    }
}

/// High-performance dual-backend libmpv playback engine for Apple Vision Pro:
/// - 2D Window mode: 100% GPU-accelerated (`vo=gpu-next` + `gpu-context=moltenvk` + `hwdec=videotoolbox`) into CAMetalLayer
/// - 3D Immersive mode: Fast triple-buffered IOSurface render (`vo=libmpv` + `sws-fast=yes` + `report_swap`)
///   feeding RealityKit LowLevelTexture & Core ML DepthAnythingV2SmallF16.
final class MpvPlaybackEngine: @unchecked Sendable {

    enum BackendMode: Equatable {
        case none
        case gpuMetalLayer(ObjectIdentifier)
        case realityKitTexture
    }

    struct Callbacks {
        var onTimeUpdate: (@Sendable (Double) -> Void)?
        var onDurationUpdate: (@Sendable (Double) -> Void)?
        var onPauseUpdate: (@Sendable (Bool) -> Void)?
        var onVideoSizeUpdate: (@Sendable (Int, Int) -> Void)?
        var onColorProfileUpdate: (@Sendable (VideoColorProfile) -> Void)?
        var onTracksUpdate: (@Sendable ([MediaTrackInfo], [MediaTrackInfo], Int, Int) -> Void)?
        var onSubtitleTextUpdate: (@Sendable (String) -> Void)?
        var onFileLoaded: (@Sendable () -> Void)?
        var onError: (@Sendable (String) -> Void)?
    }

    private var mpv: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var backendMode: BackendMode = .none
    private weak var attachedMetalLayer: CAMetalLayer?
    private var generation: UInt64 = 0

    // Remember active media & user selections so switching 2D GPU <-> 3D RealityKit resumes seamlessly
    private var currentTargetURL: String?
    private var currentHttpHeaders: [String: String] = [:]
    private var currentExternalAudioURL: String?
    private var pendingExternalAudioToAttach: String?
    private var lastKnownTimeSec: Double = 0.0
    private var desiredRate: Float = 1.0
    private var desiredPaused: Bool = false
    private var desiredAudioTrackId: Int?
    private var desiredSubtitleTrackId: Int?
    private var lastBurnInVisible: Bool?
    private var maxRenderWidth: Double = 3840.0
    private var maxRenderHeight: Double = 2160.0

    private let mpvQueue = DispatchQueue(label: "io.iina.vision.mpv.cmd", qos: .userInitiated)
    private let renderQueue = DispatchQueue(label: "io.iina.vision.mpv.render", qos: .userInteractive)

    private struct FrameState: @unchecked Sendable {
        var buffers: [SendablePixelBuffer] = []
        var writeIndex: Int = 0
        var latestBuffer: SendablePixelBuffer?
        var width: Int = 0
        var height: Int = 0
        var frameSerial: UInt64 = 0
        var renderScheduled: Bool = false
        var activeGeneration: UInt64 = 0
        var isDestroyed: Bool = false
    }

    private let frameState = OSAllocatedUnfairLock(initialState: FrameState())
    private let streamMetricsLock = OSAllocatedUnfairLock(
        initialState: (cacheDurationSec: 0.0, cacheSpeedBps: 0.0, stateLabel: "待機")
    )
    private let callbackLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let frameListenerLock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (SendablePixelBuffer) -> Void]())

    init() {
        configureAudioSession()
        AppLogger.shared.onLogLevelChanged = { [weak self] newLevel in
            self?.mpvQueue.async { [weak self] in
                guard let mpv = self?.mpv else { return }
                mpv_request_log_messages(mpv, newLevel.mpvLogLevel)
            }
        }
    }

    deinit {
        shutdown()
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

    func currentFrameSerial() -> UInt64 {
        frameState.withLock { $0.frameSerial }
    }

    func snapshotMetrics() -> (frameSerial: UInt64, width: Int, height: Int, cacheDurationSec: Double, cacheSpeedBytesPerSec: Double, stateLabel: String) {
        let (serial, w, h) = frameState.withLock { ($0.frameSerial, $0.width, $0.height) }
        let (dur, spd, lbl) = streamMetricsLock.withLock { ($0.cacheDurationSec, $0.cacheSpeedBps, $0.stateLabel) }
        return (serial, w, h, dur, spd, lbl)
    }

    func refreshStreamMetricsAsync() {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var dur: Double = 0
            var spd: Int64 = 0
            var pausedForCache: Int32 = 0
            var paused: Int32 = 0
            var coreIdle: Int32 = 0
            var eofReached: Int32 = 0
            mpv_get_property(mpv, "demuxer-cache-duration", MPV_FORMAT_DOUBLE, &dur)
            mpv_get_property(mpv, "cache-speed", MPV_FORMAT_INT64, &spd)
            mpv_get_property(mpv, "paused-for-cache", MPV_FORMAT_FLAG, &pausedForCache)
            mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &paused)
            mpv_get_property(mpv, "core-idle", MPV_FORMAT_FLAG, &coreIdle)
            mpv_get_property(mpv, "eof-reached", MPV_FORMAT_FLAG, &eofReached)

            let finalDur = dur.isFinite && dur >= 0 ? dur : 0
            let finalSpd = spd > 0 ? Double(spd) : 0
            let label: String
            if eofReached != 0 {
                label = "已播畢"
            } else if pausedForCache != 0 {
                label = "緩衝中"
            } else if paused != 0 {
                label = "已暫停"
            } else if coreIdle != 0 {
                label = "待機"
            } else {
                label = "播放中"
                // Watchdog nudge: ensure renderQueue never stays asleep if mpv has a pending frame
                self.scheduleFrameRender()
            }
            self.streamMetricsLock.withLock { m in
                m.cacheDurationSec = finalDur
                m.cacheSpeedBps = finalSpd
                m.stateLabel = label
            }
        }
    }

    func latestPixelBuffer() -> (buffer: CVPixelBuffer, serial: UInt64)? {
        let result: (SendablePixelBuffer, UInt64)? = frameState.withLock { state in
            guard let buf = state.latestBuffer else { return nil }
            return (buf, state.frameSerial)
        }
        guard let (wrapped, serial) = result else { return nil }
        return (wrapped.buffer, serial)
    }

    // MARK: - Backend Switching (2D MoltenVK GPU vs 3D RealityKit Texture)

    func attachMetalLayer(_ layer: CAMetalLayer) {
        let layerID = ObjectIdentifier(layer)
        mpvQueue.async { [weak self] in
            guard let self else { return }
            if self.backendMode == .gpuMetalLayer(layerID), self.mpv != nil {
                return
            }
            self.attachedMetalLayer = layer
            self.recreateMpv(mode: .gpuMetalLayer(layerID), metalLayer: layer)
        }
    }

    func attachRealityKitMode() {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            if self.backendMode == .realityKitTexture, self.mpv != nil {
                return
            }
            self.attachedMetalLayer = nil
            self.recreateMpv(mode: .realityKitTexture, metalLayer: nil)
        }
    }

    // MARK: - Playback Controls

    func load(
        urlString: String,
        httpHeaders: [String: String] = [:],
        externalAudioURL: String? = nil,
        startPositionSec: Double = 0.0
    ) {
        // Clear previous video's pixel buffer dimensions so the new video never inherits the old aspect ratio
        frameState.withLock { state in
            state.width = 0
            state.height = 0
            state.buffers.removeAll()
            state.latestBuffer = nil
            state.writeIndex = 0
        }

        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.currentTargetURL = urlString
            self.currentHttpHeaders = httpHeaders
            self.currentExternalAudioURL = externalAudioURL
            self.lastKnownTimeSec = startPositionSec
            self.desiredPaused = false
            self.desiredAudioTrackId = nil
            self.desiredSubtitleTrackId = nil

            if self.mpv == nil {
                if let layer = self.attachedMetalLayer {
                    self.recreateMpv(mode: .gpuMetalLayer(ObjectIdentifier(layer)), metalLayer: layer)
                    return
                } else {
                    self.recreateMpv(mode: .realityKitTexture, metalLayer: nil)
                    return
                }
            }

            self.issueLoadLocked(
                urlString: urlString,
                httpHeaders: httpHeaders,
                externalAudioURL: externalAudioURL,
                startSec: startPositionSec
            )
        }
    }

    func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.desiredPaused = paused
            guard let mpv = self.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    func seek(to seconds: Double) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            let clamped = max(0, seconds)
            self.lastKnownTimeSec = clamped
            guard self.mpv != nil else { return }
            // Keyframe seek jumps instantly to the nearest I-frame without decoding hundreds of intermediate frames
            self.command(["seek", String(format: "%.3f", clamped), "absolute+keyframes"])
        }
    }

    func setRate(_ rate: Float) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRate = rate
            guard let mpv = self.mpv else { return }
            var val = Double(rate)
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &val)
        }
    }

    /// Updates the maximum render resolution cap (e.g. 3840×2160 for native 4K UHD) live without restarting playback.
    func setMaxRenderResolution(width: Int, height: Int) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            let w = Double(max(640, width))
            let h = Double(max(360, height))
            if self.maxRenderWidth == w && self.maxRenderHeight == h { return }
            self.maxRenderWidth = w
            self.maxRenderHeight = h
            if let mpv = self.mpv {
                self.refreshVideoDimensions(handle: mpv)
            }
        }
    }

    func selectAudioTrack(_ trackId: Int) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.desiredAudioTrackId = trackId
            guard let mpv = self.mpv else { return }
            mpv_set_property_string(mpv, "aid", trackId <= 0 ? "no" : "\(trackId)")
        }
    }

    func selectSubtitleTrack(_ trackId: Int) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.desiredSubtitleTrackId = trackId
            guard let mpv = self.mpv else { return }
            mpv_set_property_string(mpv, "sid", trackId <= 0 ? "no" : "\(trackId)")
        }
    }

    func addExternalAudio(urlString: String, select: Bool = true) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            self.currentExternalAudioURL = urlString
            self.command(["audio-add", urlString, select ? "select" : "auto"])
            self.refreshTrackList(handle: mpv)
        }
    }

    func addExternalSubtitle(path: String, select: Bool = false) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            self.command(["sub-add", path, select ? "select" : "auto"])
            self.refreshTrackList(handle: mpv)
        }
    }

    /// Controls whether libmpv burns text subtitles into the 2D video pixels.
    /// IMPORTANT: We keep `sub-visibility = yes` so libmpv STILL decodes and emits `sub-text` events!
    /// When `visible == false`, we move burn-in off-screen (`sub-pos = 150`) and make it transparent
    /// so libmpv skips OSD pixel blending with zero CPU overhead while our native 3D foreground layer renders.
    func setBurnInSubtitlesVisible(_ visible: Bool) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            if self.lastBurnInVisible == visible { return }
            self.lastBurnInVisible = visible

            var vis: Int32 = 1
            mpv_set_property(mpv, "sub-visibility", MPV_FORMAT_FLAG, &vis)
            if visible {
                mpv_set_property_string(mpv, "sub-ass-override", "no")
                mpv_set_property_string(mpv, "sub-pos", "100")
                mpv_set_property_string(mpv, "sub-color", "#FFFFFFFF")
                mpv_set_property_string(mpv, "sub-border-color", "#FF000000")
                mpv_set_property_string(mpv, "sub-shadow-color", "#80000000")
                mpv_set_property_string(mpv, "sub-back-color", "#00000000")
            } else {
                mpv_set_property_string(mpv, "sub-ass-override", "strip")
                mpv_set_property_string(mpv, "sub-pos", "150")
                mpv_set_property_string(mpv, "sub-color", "#00000000")
                mpv_set_property_string(mpv, "sub-border-color", "#00000000")
                mpv_set_property_string(mpv, "sub-shadow-color", "#00000000")
                mpv_set_property_string(mpv, "sub-back-color", "#00000000")
            }
        }
    }

    func stop() {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.desiredPaused = true
            self.currentTargetURL = nil
            if let mpv = self.mpv {
                var flag: Int32 = 1
                mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
                self.command(["stop"])
            }
        }
    }

    func shutdown() {
        let alreadyDestroyed = frameState.withLock { state -> Bool in
            if state.isDestroyed { return true }
            state.isDestroyed = true
            state.activeGeneration &+= 1
            return false
        }
        if alreadyDestroyed { return }

        mpvQueue.sync {
            self.destroyCurrentMpvLocked()
        }
    }

    // MARK: - Internal Lifecycle (called on mpvQueue)

    private func configureAudioSession() {
        mpvQueue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback, options: [])
            try? session.setActive(true)
        }
    }

    private func destroyCurrentMpvLocked() {
        generation &+= 1
        let gen = generation
        frameState.withLock { state in
            state.activeGeneration = gen
            state.renderScheduled = false
        }

        if let rc = renderContext {
            mpv_render_context_set_update_callback(rc, nil, nil)
            renderContext = nil
            // Wait for any in-flight renderNextFrame() on renderQueue to finish before freeing rc
            renderQueue.sync {}
            mpv_render_context_free(rc)
        }
        if let handle = mpv {
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
            mpv = nil
        }
        backendMode = .none
        lastBurnInVisible = nil
    }

    private func recreateMpv(mode: BackendMode, metalLayer: CAMetalLayer?) {
        destroyCurrentMpvLocked()

        guard let handle = mpv_create() else { return }
        self.mpv = handle
        self.backendMode = mode

        // Common high-throughput playback options
        mpv_set_option_string(handle, "ao", "audiounit")
        mpv_set_option_string(handle, "audio-channels", "auto-safe")
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "cache-on-disk", "no")
        mpv_set_option_string(handle, "cache-secs", "20")
        mpv_set_option_string(handle, "cache-pause-initial", "no")
        mpv_set_option_string(handle, "cache-pause-wait", "0.25")
        mpv_set_option_string(handle, "demuxer-readahead-secs", "20")
        mpv_set_option_string(handle, "demuxer-max-bytes", "160MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "32MiB")
        // MKV fast-open options: skip end-of-file duration probes, ordered chapters, subtitle preroll,
        // and heavy embedded font attachment extraction (we already bundle Noto Sans CJK TC).
        mpv_set_option_string(handle, "ordered-chapters", "no")
        mpv_set_option_string(handle, "demuxer-mkv-probe-video-duration", "no")
        mpv_set_option_string(handle, "demuxer-mkv-probe-start-time", "no")
        mpv_set_option_string(handle, "demuxer-mkv-subtitle-preroll", "no")
        mpv_set_option_string(handle, "demuxer-lavf-buffersize", "2097152")
        mpv_set_option_string(handle, "demuxer-lavf-probesize", "2097152")
        mpv_set_option_string(handle, "demuxer-lavf-analyzeduration", "1.5")
        mpv_set_option_string(handle, "network-timeout", "20")
        mpv_set_option_string(handle, "hr-seek", "no")
        mpv_set_option_string(handle, "sub-auto", "fuzzy")
        mpv_set_option_string(handle, "subs-match-os-language", "yes")
        mpv_set_option_string(handle, "subs-fallback", "yes")
        mpv_set_option_string(handle, "sub-codepage", "auto")
        mpv_set_option_string(handle, "embeddedfonts", "no")
        if let fontsDir = Self.prepareBundledSubtitleFontsDir() {
            // Register NotoSansTC-Medium.otf directly into CoreText (.process scope) AND expose it via
            // sub-fonts-dir so libass's ass_coretext provider resolves "Noto Sans CJK TC" on the first
            // lookup in <0.1ms (zero tofu boxes, zero slow fallback scanning).
            mpv_set_option_string(handle, "sub-fonts-dir", fontsDir)
            mpv_set_option_string(handle, "sub-font", "Noto Sans CJK TC")
            mpv_set_option_string(handle, "sub-font-provider", "auto")
        } else {
            mpv_set_option_string(handle, "sub-font", "PingFang TC")
        }
        mpv_set_option_string(handle, "profile", "fast")
        mpv_set_option_string(handle, "vd-lavc-threads", "0")
        mpv_set_option_string(handle, "vd-lavc-fast", "yes")
        mpv_set_option_string(handle, "vd-lavc-skiploopfilter", "nonref")

        switch mode {
        case .gpuMetalLayer:
            // 100% GPU-accelerated rendering via MoltenVK + VideoToolbox into CAMetalLayer
            if var layerRef = metalLayer {
                mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerRef)
            }
            mpv_set_option_string(handle, "vo", "gpu-next")
            mpv_set_option_string(handle, "gpu-api", "vulkan")
            mpv_set_option_string(handle, "gpu-context", "moltenvk")
            mpv_set_option_string(handle, "hwdec", "videotoolbox")
            mpv_set_option_string(handle, "target-colorspace-hint", "no")

        case .realityKitTexture:
            // Fast non-blocking IOSurface render for RealityKit 3D LowLevelTexture + Core ML depth
            // Disable slow single-threaded zimg on 10-bit HDR/BT.2020 so ARM NEON libswscale stays locked at 60fps
            mpv_set_option_string(handle, "vo", "libmpv")
            mpv_set_option_string(handle, "hwdec", "videotoolbox-copy")
            mpv_set_option_string(handle, "sws-allow-zimg", "no")
            mpv_set_option_string(handle, "sws-scaler", "fast-bilinear")
            mpv_set_option_string(handle, "sws-fast", "yes")
            mpv_set_option_string(handle, "framedrop", "vo")
            mpv_set_option_string(handle, "video-sync", "audio")

        case .none:
            break
        }

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            self.mpv = nil
            self.backendMode = .none
            return
        }

        if mode == .realityKitTexture {
            let apiTypePtr = strdup(MPV_RENDER_API_TYPE_SW)
            defer { free(apiTypePtr) }

            var params: [mpv_render_param] = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiTypePtr),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
            ]

            var rc: OpaquePointer?
            if mpv_render_context_create(&rc, handle, &params) >= 0, let rc {
                self.renderContext = rc
                let ctx = Unmanaged.passUnretained(self).toOpaque()
                mpv_render_context_set_update_callback(rc, { rawCtx in
                    guard let rawCtx else { return }
                    let engine = Unmanaged<MpvPlaybackEngine>.fromOpaque(rawCtx).takeUnretainedValue()
                    engine.scheduleFrameRender()
                }, ctx)
            }
        }

        mpv_request_log_messages(handle, AppLogger.shared.logLevel.mpvLogLevel)
        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "video-params/dw", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 5, "video-params/dh", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 6, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 7, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "video-params/aspect", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 10, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 11, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, 12, "video-params/primaries", MPV_FORMAT_STRING)

        let wakeupCtx = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { rawCtx in
            guard let rawCtx else { return }
            let engine = Unmanaged<MpvPlaybackEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.scheduleEventDrain()
        }, wakeupCtx)

        if let url = currentTargetURL {
            issueLoadLocked(
                urlString: url,
                httpHeaders: currentHttpHeaders,
                externalAudioURL: currentExternalAudioURL,
                startSec: lastKnownTimeSec
            )
        }
    }

    private func scheduleEventDrain() {
        mpvQueue.async { [weak self] in
            self?.drainEventsLocked()
        }
    }

    private func drainEventsLocked() {
        while let handle = self.mpv {
            guard let eventPtr = mpv_wait_event(handle, 0) else { break }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE { break }
            if event.event_id == MPV_EVENT_SHUTDOWN { break }
            handleEvent(event, handle: handle)
        }
    }

    private func issueLoadLocked(
        urlString: String,
        httpHeaders: [String: String],
        externalAudioURL: String? = nil,
        startSec: Double
    ) {
        guard let mpv else { return }
        // Set User-Agent via dedicated `user-agent` option so commas inside UA strings (e.g. "iPhone16,2")
        // are NEVER split by libmpv's comma-delimited `http-header-fields` parser!
        var otherHeaders: [String: String] = [:]
        var customUA: String? = nil
        for (k, v) in httpHeaders {
            if k.lowercased() == "user-agent" {
                customUA = v
            } else {
                otherHeaders[k] = v
            }
        }
        mpv_set_option_string(mpv, "user-agent", customUA ?? "libmpv")
        if otherHeaders.isEmpty {
            mpv_set_option_string(mpv, "http-header-fields", "")
        } else {
            let joined = otherHeaders.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            mpv_set_option_string(mpv, "http-header-fields", joined)
        }
        // Always clear `audio-files` here; external HTTPS audio tracks are attached via `audio-add`
        // in MPV_EVENT_FILE_LOADED because `audio-files` splits POSIX paths on `:` (breaking "https://")!
        mpv_set_option_string(mpv, "audio-files", "")
        self.pendingExternalAudioToAttach = externalAudioURL

        // Dedicated smoothness profile for WMV / ASF (VC-1 / WMV3 software-decoded streams)
        let cleanPath = urlString.components(separatedBy: "?").first?.lowercased() ?? urlString.lowercased()
        let isWMV = cleanPath.hasSuffix(".wmv") || cleanPath.hasSuffix(".asf")
        if isWMV {
            mpv_set_option_string(mpv, "hwdec", "no")
            mpv_set_option_string(mpv, "vd-lavc-skiploopfilter", "all")
            mpv_set_option_string(mpv, "vd-lavc-skipidct", "nonref")
            mpv_set_option_string(mpv, "framedrop", "decoder+vo")
            mpv_set_option_string(mpv, "demuxer-lavf-o", "fflags=+genpts+igndts")
            mpv_set_option_string(mpv, "deinterlace", "no")
        } else {
            let isGpuLayer: Bool = {
                if case .gpuMetalLayer = backendMode { return true }
                return false
            }()
            mpv_set_option_string(mpv, "hwdec", isGpuLayer ? "videotoolbox" : "videotoolbox-copy")
            mpv_set_option_string(mpv, "vd-lavc-skiploopfilter", "nonref")
            mpv_set_option_string(mpv, "vd-lavc-skipidct", "default")
            mpv_set_option_string(mpv, "framedrop", "vo")
            mpv_set_option_string(mpv, "demuxer-lavf-o", "")
        }

        if startSec >= 2.0 {
            mpv_set_option_string(mpv, "start", String(format: "%.2f", startSec))
        } else {
            mpv_set_option_string(mpv, "start", "none")
        }

        var speedVal = Double(desiredRate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speedVal)
        var pauseFlag: Int32 = desiredPaused ? 1 : 0
        mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)
        command(["loadfile", urlString, "replace"])
    }

    private func handleEvent(_ event: mpv_event, handle: OpaquePointer) {
        let cbs = callbackLock.withLock { $0 }

        switch event.event_id {
        case MPV_EVENT_FILE_LOADED:
            // Attach separate HTTPS audio track (e.g. YouTube 4K adaptive audio) via `audio-add`
            if let extAudio = pendingExternalAudioToAttach, !extAudio.isEmpty {
                pendingExternalAudioToAttach = nil
                command(["audio-add", extAudio, "select"])
            }
            // Re-apply user-selected audio/subtitle tracks & speed after 2D <-> 3D backend switch
            if let aid = desiredAudioTrackId {
                mpv_set_property_string(handle, "aid", aid <= 0 ? "no" : "\(aid)")
            }
            if let sid = desiredSubtitleTrackId {
                mpv_set_property_string(handle, "sid", sid <= 0 ? "no" : "\(sid)")
            }
            var speedVal = Double(desiredRate)
            mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speedVal)
            var pauseFlag: Int32 = desiredPaused ? 1 : 0
            mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &pauseFlag)

            refreshVideoDimensions(handle: handle)
            refreshColorProfile(handle: handle)
            refreshTrackList(handle: handle)
            cbs.onFileLoaded?()

        case MPV_EVENT_LOG_MESSAGE:
            if let logPtr = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee {
                let prefix = logPtr.prefix.map { String(cString: $0) } ?? "mpv"
                let text = logPtr.text.map { String(cString: $0) } ?? ""
                let mappedLevel: AppLogLevel
                switch logPtr.log_level {
                case MPV_LOG_LEVEL_FATAL, MPV_LOG_LEVEL_ERROR:
                    mappedLevel = .error
                case MPV_LOG_LEVEL_WARN:
                    mappedLevel = .warning
                case MPV_LOG_LEVEL_INFO:
                    mappedLevel = .debug
                default:
                    mappedLevel = .verbose
                }
                AppLogger.shared.log(mappedLevel, category: "mpv/\(prefix)", text)
            }

        case MPV_EVENT_END_FILE:
            if let data = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                if data.reason == MPV_END_FILE_REASON_ERROR {
                    let msg = String(cString: mpv_error_string(data.error))
                    AppLogger.shared.log(.error, category: "MPV", "播放失敗：\(msg)")
                    cbs.onError?("無法播放影片：\(msg)")
                }
            }

        case MPV_EVENT_PROPERTY_CHANGE:
            guard let prop = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                  let namePtr = prop.name else { return }
            let name = String(cString: namePtr)

            switch name {
            case "time-pos":
                if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                    self.lastKnownTimeSec = val
                    cbs.onTimeUpdate?(val)
                }
            case "duration":
                if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                    cbs.onDurationUpdate?(val)
                }
            case "pause":
                if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                    cbs.onPauseUpdate?(val != 0)
                }
            case "video-params/dw", "video-params/dh", "video-params/aspect":
                refreshVideoDimensions(handle: handle)
            case "video-params/gamma", "video-params/primaries":
                refreshColorProfile(handle: handle)
            case "aid", "sid", "track-list/count":
                refreshTrackList(handle: handle)
            case "sub-text":
                if prop.format == MPV_FORMAT_STRING,
                   let cStrPtr = prop.data?.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self).pointee {
                    cbs.onSubtitleTextUpdate?(String(cString: cStrPtr))
                } else {
                    cbs.onSubtitleTextUpdate?("")
                }
            default:
                break
            }

        default:
            break
        }
    }

    private func refreshVideoDimensions(handle: OpaquePointer) {
        var dw: Int64 = 0
        var dh: Int64 = 0
        mpv_get_property(handle, "video-params/dw", MPV_FORMAT_INT64, &dw)
        mpv_get_property(handle, "video-params/dh", MPV_FORMAT_INT64, &dh)
        if dw <= 0 || dh <= 0 {
            mpv_get_property(handle, "video-params/w", MPV_FORMAT_INT64, &dw)
            mpv_get_property(handle, "video-params/h", MPV_FORMAT_INT64, &dh)
        }
        guard dw > 0, dh > 0 else { return }

        var displayAspect: Double = Double(dw) / Double(dh)
        var mpvAspect: Double = 0
        if mpv_get_property(handle, "video-params/aspect", MPV_FORMAT_DOUBLE, &mpvAspect) >= 0,
           mpvAspect.isFinite, mpvAspect > 0.2, mpvAspect < 5.0 {
            displayAspect = mpvAspect
        }

        // Native up-to-4K UHD render target matching the exact display aspect ratio (1:1 for 4K sources)
        let maxW = maxRenderWidth
        let maxH = maxRenderHeight
        let baseH = Double(dh)
        let baseW = baseH * displayAspect
        let scale = min(1.0, min(maxW / baseW, maxH / baseH))
        let targetW = max(2, (Int(baseW * scale) / 2) * 2)
        let targetH = max(2, (Int(baseH * scale) / 2) * 2)

        frameState.withLock { state in
            if state.width != targetW || state.height != targetH {
                state.width = targetW
                state.height = targetH
                state.buffers = Self.allocateTripleBuffers(width: targetW, height: targetH)
                state.writeIndex = 0
            }
        }

        let cbs = callbackLock.withLock { $0 }
        cbs.onVideoSizeUpdate?(targetW, targetH)
    }

    private func refreshColorProfile(handle: OpaquePointer) {
        let gamma = (getStringProperty(handle, "video-params/gamma") ?? "").lowercased()
        let primaries = (getStringProperty(handle, "video-params/primaries") ?? "").lowercased()

        let transfer: VideoTransferFunction
        if gamma.contains("pq") || gamma.contains("st2084") || gamma.contains("2084") {
            transfer = .pq
        } else if gamma.contains("hlg") {
            transfer = .hlg
        } else {
            transfer = .sdr
        }
        let isBT2020 = primaries.contains("2020") || primaries.contains("2100")

        let profile = VideoColorProfile(transfer: transfer, isBT2020: isBT2020)
        callbackLock.withLock { $0 }.onColorProfileUpdate?(profile)
    }

    private func refreshTrackList(handle: OpaquePointer) {
        var count: Int64 = 0
        guard mpv_get_property(handle, "track-list/count", MPV_FORMAT_INT64, &count) >= 0, count > 0 else {
            return
        }

        var audio: [MediaTrackInfo] = []
        var subs: [MediaTrackInfo] = []
        var activeAid = 0
        var activeSid = 0

        for i in 0..<Int(count) {
            guard let type = getStringProperty(handle, "track-list/\(i)/type") else { continue }
            var idVal: Int64 = 0
            mpv_get_property(handle, "track-list/\(i)/id", MPV_FORMAT_INT64, &idVal)
            var selected: Int32 = 0
            mpv_get_property(handle, "track-list/\(i)/selected", MPV_FORMAT_FLAG, &selected)

            let title = getStringProperty(handle, "track-list/\(i)/title") ?? ""
            let lang = getStringProperty(handle, "track-list/\(i)/lang") ?? ""
            let codec = getStringProperty(handle, "track-list/\(i)/codec") ?? ""
            let info = MediaTrackInfo(id: Int(idVal), title: title, language: lang, codec: codec)

            if type == "audio" {
                audio.append(info)
                if selected != 0 { activeAid = Int(idVal) }
            } else if type == "sub" {
                subs.append(info)
                if selected != 0 { activeSid = Int(idVal) }
            }
        }

        let cbs = callbackLock.withLock { $0 }
        cbs.onTracksUpdate?(audio, subs, activeAid, activeSid)
    }

    private func getStringProperty(_ handle: OpaquePointer, _ name: String) -> String? {
        guard let ptr = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(ptr) }
        return String(cString: ptr)
    }

    // MARK: - RealityKit 3D Software Frame Rendering (Triple-Buffered + report_swap)

    private func scheduleFrameRender() {
        let shouldEnqueue = frameState.withLock { state -> Bool in
            if state.isDestroyed || state.renderScheduled { return false }
            state.renderScheduled = true
            return true
        }
        guard shouldEnqueue else { return }

        renderQueue.async { [weak self] in
            self?.renderNextFrame()
        }
    }

    private func renderNextFrame() {
        // Clear `renderScheduled` BEFORE calling `mpv_render_context_update` so any wakeup arriving
        // during `mpv_render_context_render` is NEVER dropped (prevents permanent 0 fps freeze).
        frameState.withLock { $0.renderScheduled = false }

        guard let rc = renderContext else { return }
        let flags = mpv_render_context_update(rc)
        guard (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) != 0 else { return }

        let target: (SendablePixelBuffer, Int, Int)? = frameState.withLock { state in
            if state.isDestroyed { return nil }
            if state.buffers.isEmpty {
                let w = state.width > 0 ? state.width : 1280
                let h = state.height > 0 ? state.height : 720
                state.width = w
                state.height = h
                state.buffers = Self.allocateTripleBuffers(width: w, height: h)
                state.writeIndex = 0
            }
            guard !state.buffers.isEmpty else { return nil }
            let buf = state.buffers[state.writeIndex]
            state.writeIndex = (state.writeIndex + 1) % state.buffers.count
            return (buf, state.width, state.height)
        }

        guard let (wrappedBuffer, width, height) = target else { return }
        let pixelBuffer = wrappedBuffer.buffer

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        var size: [Int32] = [Int32(width), Int32(height)]
        var stride: Int = CVPixelBufferGetBytesPerRow(pixelBuffer)
        var blockForTargetTime: Int32 = 0
        let formatStr = strdup("bgr0")
        defer { free(formatStr) }

        size.withUnsafeMutableBufferPointer { sizePtr in
            withUnsafeMutablePointer(to: &stride) { stridePtr in
                withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: sizePtr.baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: formatStr),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: stridePtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: blockPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    mpv_render_context_render(rc, &params)
                }
            }
        }
        mpv_render_context_report_swap(rc)

        frameState.withLock { state in
            state.latestBuffer = wrappedBuffer
            state.frameSerial &+= 1
        }

        let listeners = frameListenerLock.withLock { Array($0.values) }
        for listener in listeners {
            listener(wrappedBuffer)
        }
    }

    private func command(_ args: [String]) {
        guard let mpv else { return }
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings {
                if let ptr { free(ptr) }
            }
        }
        var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
        constPtrs.withUnsafeMutableBufferPointer { buf in
            // Non-blocking async command so loadfile / seek never stalls mpvQueue or event draining
            _ = mpv_command_async(mpv, 0, buf.baseAddress)
        }
    }

    /// Registers our bundled CJK font with CoreText (.process scope) and stages it into a dedicated
    /// single-file directory so libass resolves "Noto Sans CJK TC" immediately with zero fallback lag.
    private static func prepareBundledSubtitleFontsDir() -> String? {
        guard let fontURL = Bundle.main.url(forResource: "NotoSansTC-Medium", withExtension: "otf") else {
            return nil
        }
        CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("NotoSansTC-Medium.otf")
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.copyItem(at: fontURL, to: dest)
        }
        return dir.path
    }

    private static func allocateTripleBuffers(width: Int, height: Int) -> [SendablePixelBuffer] {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var result: [SendablePixelBuffer] = []
        // 3 buffers for 4K UHD (~99 MB) to keep RAM lean, 5 buffers for <= 2K to avoid lock contention
        let ringCount = width > 2560 ? 3 : 5
        for _ in 0..<ringCount {
            var pb: CVPixelBuffer?
            if CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
               let pb {
                result.append(SendablePixelBuffer(buffer: pb))
            }
        }
        return result
    }
}
