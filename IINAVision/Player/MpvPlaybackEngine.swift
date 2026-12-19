import AVFoundation
import CoreVideo
import Foundation
import Libmpv
import os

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

/// Thread-safe libmpv playback engine (MPVKit) for visionOS.
/// Decodes MKV, MP4, MOV, BluRay, TrueHD 7.1 Atmos, DTS, AC-3, HEVC, AV1, PGS/ASS/SRT
/// with VideoToolbox hardware decoding and renders into zero-copy IOSurface CVPixelBuffers
/// shared across 2D Metal view, RealityKit 3D LowLevelTexture, and Core ML DepthAnythingV2.
final class MpvPlaybackEngine: @unchecked Sendable {

    struct Callbacks {
        var onTimeUpdate: (@Sendable (Double) -> Void)?
        var onDurationUpdate: (@Sendable (Double) -> Void)?
        var onPauseUpdate: (@Sendable (Bool) -> Void)?
        var onVideoSizeUpdate: (@Sendable (Int, Int) -> Void)?
        var onTracksUpdate: (@Sendable ([MediaTrackInfo], [MediaTrackInfo], Int, Int) -> Void)?
        var onFileLoaded: (@Sendable () -> Void)?
        var onError: (@Sendable (String) -> Void)?
    }

    private var mpv: OpaquePointer?
    private var renderContext: OpaquePointer?

    private let mpvQueue = DispatchQueue(label: "io.iina.vision.mpv.cmd", qos: .userInitiated)
    private let eventQueue = DispatchQueue(label: "io.iina.vision.mpv.events", qos: .utility)
    private let renderQueue = DispatchQueue(label: "io.iina.vision.mpv.render", qos: .userInteractive)

    private struct FrameState: @unchecked Sendable {
        var buffers: [SendablePixelBuffer] = []
        var writeIndex: Int = 0
        var latestBuffer: SendablePixelBuffer?
        var width: Int = 0
        var height: Int = 0
        var frameSerial: UInt64 = 0
        var renderScheduled: Bool = false
        var isDestroyed: Bool = false
    }

    private let frameState = OSAllocatedUnfairLock(initialState: FrameState())
    private let callbackLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let frameListenerLock = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (SendablePixelBuffer) -> Void]())

    init() {
        configureAudioSession()
        setupMpv()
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

    func latestPixelBuffer() -> (buffer: CVPixelBuffer, serial: UInt64)? {
        let result: (SendablePixelBuffer, UInt64)? = frameState.withLock { state in
            guard let buf = state.latestBuffer else { return nil }
            return (buf, state.frameSerial)
        }
        guard let (wrapped, serial) = result else { return nil }
        return (wrapped.buffer, serial)
    }

    // MARK: - Playback Controls

    func load(urlString: String, httpHeaders: [String: String] = [:], startPositionSec: Double = 0.0) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }

            if httpHeaders.isEmpty {
                mpv_set_option_string(mpv, "http-header-fields", "")
            } else {
                let joined = httpHeaders.map { "\($0.key): \($0.value)" }.joined(separator: ",")
                mpv_set_option_string(mpv, "http-header-fields", joined)
            }

            if startPositionSec >= 5.0 {
                mpv_set_option_string(mpv, "start", String(format: "%.2f", startPositionSec))
            } else {
                mpv_set_option_string(mpv, "start", "none")
            }

            var pauseFlag: Int32 = 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            self.command(["loadfile", urlString, "replace"])
        }
    }

    func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    func seek(to seconds: Double) {
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.command(["seek", String(format: "%.3f", max(0, seconds)), "absolute"])
        }
    }

    func setRate(_ rate: Float) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var val = Double(rate)
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &val)
        }
    }

    func selectAudioTrack(_ trackId: Int) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            if trackId <= 0 {
                mpv_set_property_string(mpv, "aid", "no")
            } else {
                mpv_set_property_string(mpv, "aid", "\(trackId)")
            }
        }
    }

    func selectSubtitleTrack(_ trackId: Int) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            if trackId <= 0 {
                mpv_set_property_string(mpv, "sid", "no")
            } else {
                mpv_set_property_string(mpv, "sid", "\(trackId)")
            }
        }
    }

    func shutdown() {
        let alreadyDestroyed = frameState.withLock { state -> Bool in
            if state.isDestroyed { return true }
            state.isDestroyed = true
            return false
        }
        if alreadyDestroyed { return }

        mpvQueue.sync {
            if let rc = renderContext {
                mpv_render_context_set_update_callback(rc, nil, nil)
                mpv_render_context_free(rc)
                renderContext = nil
            }
            if let handle = mpv {
                mpv_terminate_destroy(handle)
                mpv = nil
            }
        }
    }

    // MARK: - Setup

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)
    }

    private func setupMpv() {
        guard let handle = mpv_create() else { return }
        self.mpv = handle

        mpv_set_option_string(handle, "vo", "libmpv")
        mpv_set_option_string(handle, "hwdec", "videotoolbox-copy")
        mpv_set_option_string(handle, "ao", "audiounit")
        mpv_set_option_string(handle, "audio-channels", "auto-safe")
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "cache", "yes")
        mpv_set_option_string(handle, "demuxer-max-bytes", "64MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "16MiB")
        mpv_set_option_string(handle, "network-timeout", "20")
        mpv_set_option_string(handle, "sub-auto", "fuzzy")
        mpv_set_option_string(handle, "tone-mapping", "bt.2446a")
        mpv_set_option_string(handle, "sws-scaler", "fast-bilinear")

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            self.mpv = nil
            return
        }

        // Software render context into IOSurface-backed BGRA CVPixelBuffer
        let apiTypePtr = strdup(MPV_RENDER_API_TYPE_SW)
        defer { free(apiTypePtr) }

        var params: [mpv_render_param] = [
            mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiTypePtr),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
        ]

        var rc: OpaquePointer?
        let rcStatus = mpv_render_context_create(&rc, handle, &params)
        if rcStatus >= 0, let rc {
            self.renderContext = rc
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            mpv_render_context_set_update_callback(rc, { rawCtx in
                guard let rawCtx else { return }
                let engine = Unmanaged<MpvPlaybackEngine>.fromOpaque(rawCtx).takeUnretainedValue()
                engine.scheduleFrameRender()
            }, ctx)
        }

        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 5, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 6, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 7, "sid", MPV_FORMAT_INT64)

        startEventLoop()
    }

    private func startEventLoop() {
        eventQueue.async { [weak self] in
            while let self {
                let destroyed = self.frameState.withLock { $0.isDestroyed }
                if destroyed { break }
                guard let handle = self.mpv else { break }

                guard let eventPtr = mpv_wait_event(handle, 0.25) else { continue }
                let event = eventPtr.pointee
                if event.event_id == MPV_EVENT_NONE { continue }
                if event.event_id == MPV_EVENT_SHUTDOWN { break }

                self.handleEvent(event)
            }
        }
    }

    private func handleEvent(_ event: mpv_event) {
        let cbs = callbackLock.withLock { $0 }

        switch event.event_id {
        case MPV_EVENT_FILE_LOADED:
            refreshVideoDimensions()
            refreshTrackList()
            cbs.onFileLoaded?()

        case MPV_EVENT_END_FILE:
            if let data = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                if data.reason == MPV_END_FILE_REASON_ERROR {
                    let msg = String(cString: mpv_error_string(data.error))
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
            case "video-params/w", "video-params/h":
                refreshVideoDimensions()
            case "aid", "sid":
                refreshTrackList()
            default:
                break
            }

        default:
            break
        }
    }

    private func refreshVideoDimensions() {
        guard let handle = mpv else { return }
        var w: Int64 = 0
        var h: Int64 = 0
        mpv_get_property(handle, "video-params/w", MPV_FORMAT_INT64, &w)
        mpv_get_property(handle, "video-params/h", MPV_FORMAT_INT64, &h)
        guard w > 0, h > 0 else { return }

        // Cap SW render target at 1920x1080 preserving aspect ratio for smooth 24-60fps + AI 3D
        let maxW = 1920.0
        let maxH = 1080.0
        let scale = min(1.0, min(maxW / Double(w), maxH / Double(h)))
        let targetW = max(2, (Int(Double(w) * scale) / 2) * 2)
        let targetH = max(2, (Int(Double(h) * scale) / 2) * 2)

        frameState.withLock { state in
            if state.width != targetW || state.height != targetH {
                state.width = targetW
                state.height = targetH
                state.buffers = Self.allocateDoubleBuffers(width: targetW, height: targetH)
                state.writeIndex = 0
            }
        }

        let cbs = callbackLock.withLock { $0 }
        cbs.onVideoSizeUpdate?(Int(w), Int(h))
    }

    private func refreshTrackList() {
        guard let handle = mpv else { return }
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

    // MARK: - Frame Rendering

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
        defer {
            frameState.withLock { $0.renderScheduled = false }
        }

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
                state.buffers = Self.allocateDoubleBuffers(width: w, height: h)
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
        let formatStr = strdup("bgr0")
        defer { free(formatStr) }

        size.withUnsafeMutableBufferPointer { sizePtr in
            withUnsafeMutablePointer(to: &stride) { stridePtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: sizePtr.baseAddress),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: formatStr),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: stridePtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: baseAddress),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                mpv_render_context_render(rc, &params)
            }
        }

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
            _ = mpv_command(mpv, buf.baseAddress)
        }
    }

    private static func allocateDoubleBuffers(width: Int, height: Int) -> [SendablePixelBuffer] {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var result: [SendablePixelBuffer] = []
        for _ in 0..<2 {
            var pb: CVPixelBuffer?
            if CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
               let pb {
                result.append(SendablePixelBuffer(buffer: pb))
            }
        }
        return result
    }
}
