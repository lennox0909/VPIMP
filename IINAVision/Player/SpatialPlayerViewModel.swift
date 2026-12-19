import CoreVideo
import Foundation
import Observation

@Observable
@MainActor
final class SpatialPlayerViewModel {

    let hw4kEngine = Native4KHardwareEngine()
    let mpvEngine = MpvPlaybackEngine()
    private let depthEstimator = AIDepthEstimator()

    var usingHardware4KEngine: Bool = true
    var activeSubtitle: ActiveSubtitleOverlay?

    var currentURL: URL?
    var videoTitle: String = "尚未載入影片"
    var videoAspectRatio: Float = 16.0 / 9.0
    var isPlaying: Bool = false
    var currentTimeSec: Double = 0.0
    var durationSec: Double = 0.0
    var playbackRate: Float = 1.0

    // Audio & Subtitle tracks
    var audioTracks: [MediaTrackInfo] = []
    var subtitleTracks: [MediaTrackInfo] = []
    var selectedAudioTrackId: Int = 0
    var selectedSubtitleTrackId: Int = 0

    var viewingMode: SpatialViewingMode = .aiStereo3D
    var isImmersiveSpaceOpen: Bool = false
    var isControlWindowOpen: Bool = true
    var aiSettings = AIDepthSettings()

    // Watch history & active media metadata
    var historyItems: [WatchHistoryItem] = []
    var statusBanner: String?
    var requestedImmersiveSync: Int = 0

    private var activeMediaKey: String = ""
    private var activeSourceType: WatchSourceType = .local
    private var activeSourceLabel: String = "本機"
    private var activeBookmarkData: Data?
    private var activeDirectURLString: String?
    private var activeServerId: String?
    private var activeRemotePath: String?

    private var pendingAudioTrackId: Int?
    private var pendingSubtitleTrackId: Int?
    private var lastSavedSec: Double = -10.0
    private var lastDepthFrameSerial: UInt64 = 0

    // Latest full-resolution AI depth map (518x392) for GPU Metal Stereo DIBR
    var latestDepthFrame: DepthMapFrame?
    var depthEngineLabel: String = ""

    private var depthTimer: Timer?
    private var securityScopedURL: URL?

    init() {
        depthEngineLabel = depthEstimator.engineMode.rawValue
        historyItems = WatchHistoryStore.loadAll()
        bindEngineCallbacks()
        startDepthSamplingLoop()
    }

    func activeLatestPixelBuffer() -> (buffer: CVPixelBuffer, serial: UInt64)? {
        usingHardware4KEngine ? hw4kEngine.latestPixelBuffer() : mpvEngine.latestPixelBuffer()
    }

    private func bindEngineCallbacks() {
        hw4kEngine.setCallbacks(Native4KHardwareEngine.Callbacks(
            onTimeUpdate: { [weak self] sec in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine else { return }
                    if abs(sec - self.currentTimeSec) >= 0.5 || sec < self.currentTimeSec {
                        self.currentTimeSec = sec
                    }
                    if self.durationSec > 0, abs(sec - self.lastSavedSec) >= 5.0 {
                        self.lastSavedSec = sec
                        self.persistCurrentState()
                    }
                }
            },
            onDurationUpdate: { [weak self] dur in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine, dur > 0 else { return }
                    self.durationSec = dur
                }
            },
            onPauseUpdate: { [weak self] paused in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine else { return }
                    self.isPlaying = !paused
                }
            },
            onVideoSizeUpdate: { [weak self] w, h in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine, w > 0, h > 0 else { return }
                    self.videoAspectRatio = Float(w) / Float(h)
                    self.showBanner("4K 原生硬解管線（\(w)×\(h) · GPU 零拷貝）")
                }
            },
            onTracksUpdate: { [weak self] audio, subs, aid, sid in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine else { return }
                    self.audioTracks = audio
                    self.subtitleTracks = subs
                    self.selectedAudioTrackId = aid
                    self.selectedSubtitleTrackId = sid
                }
            },
            onSubtitleUpdate: { [weak self] overlay in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine else { return }
                    self.activeSubtitle = overlay
                }
            },
            onFileLoaded: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.usingHardware4KEngine else { return }
                    self.persistCurrentState()
                }
            },
            onError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.showBanner(msg)
                }
            }
        ))

        mpvEngine.setCallbacks(MpvPlaybackEngine.Callbacks(
            onTimeUpdate: { [weak self] sec in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    if abs(sec - self.currentTimeSec) >= 0.5 || sec < self.currentTimeSec {
                        self.currentTimeSec = sec
                    }
                    if self.durationSec > 0, abs(sec - self.lastSavedSec) >= 5.0 {
                        self.lastSavedSec = sec
                        self.persistCurrentState()
                    }
                }
            },
            onDurationUpdate: { [weak self] dur in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine, dur > 0 else { return }
                    self.durationSec = dur
                }
            },
            onPauseUpdate: { [weak self] paused in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.isPlaying = !paused
                }
            },
            onVideoSizeUpdate: { [weak self] w, h in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine, w > 0, h > 0 else { return }
                    self.videoAspectRatio = Float(w) / Float(h)
                }
            },
            onTracksUpdate: { [weak self] audio, subs, aid, sid in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.audioTracks = audio
                    self.subtitleTracks = subs
                    self.selectedAudioTrackId = aid
                    self.selectedSubtitleTrackId = sid
                }
            },
            onFileLoaded: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.mpvEngine.setRate(self.playbackRate)
                    if let pendingAid = self.pendingAudioTrackId {
                        self.mpvEngine.selectAudioTrack(pendingAid)
                        self.pendingAudioTrackId = nil
                    }
                    if let pendingSid = self.pendingSubtitleTrackId {
                        self.mpvEngine.selectSubtitleTrack(pendingSid)
                        self.pendingSubtitleTrackId = nil
                    }
                    self.persistCurrentState()
                }
            },
            onError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.showBanner(msg)
                }
            }
        ))
    }

    func loadLocalFile(url: URL, isSecurityScoped: Bool = true) {
        releaseSecurityScope()
        if isSecurityScoped, url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }

        let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        activeMediaKey = "local:\(url.path)"
        activeSourceType = .local
        activeSourceLabel = "本機檔案"
        activeBookmarkData = bookmark
        activeDirectURLString = url.absoluteString
        activeServerId = nil
        activeRemotePath = nil

        startPlayback(targetString: url.path, displayURL: url, title: url.lastPathComponent)
    }

    func loadDirectURL(url: URL) {
        releaseSecurityScope()
        activeMediaKey = "url:\(url.absoluteString)"
        activeSourceType = .url
        activeSourceLabel = "網路串流"
        activeBookmarkData = nil
        activeDirectURLString = url.absoluteString
        activeServerId = nil
        activeRemotePath = nil

        let title = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
        startPlayback(targetString: url.absoluteString, displayURL: url, title: title)
    }

    func loadNetworkFile(server: NetworkServer, remotePath: String, fileName: String) async throws {
        releaseSecurityScope()
        activeMediaKey = "net:\(server.id):\(remotePath)"
        activeSourceType = .network
        activeSourceLabel = "\(server.protocol.rawValue) · \(server.name)"
        activeBookmarkData = nil
        activeDirectURLString = nil
        activeServerId = server.id
        activeRemotePath = remotePath

        switch server.protocol {
        case .smb:
            let proxyURL = try await LocalSmbStreamProxy.shared.registerStream(
                server: server,
                remotePath: remotePath,
                fileName: fileName
            )
            startPlayback(targetString: proxyURL.absoluteString, displayURL: proxyURL, title: fileName)

        case .webdav:
            guard let url = WebDavService.buildURL(server: server, remotePath: remotePath, trailingSlash: false) else {
                throw URLError(.badURL)
            }
            let headers = WebDavService.authHeaders(for: server)
            startPlayback(targetString: url.absoluteString, httpHeaders: headers, displayURL: url, title: fileName)
        }
    }

    func resumeHistoryItem(_ item: WatchHistoryItem) async throws {
        switch item.sourceType {
        case .local:
            if let data = item.localBookmarkData {
                var stale = false
                if let resolved = try? URL(
                    resolvingBookmarkData: data,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) {
                    loadLocalFile(url: resolved, isSecurityScoped: true)
                    return
                }
            }
            if let str = item.directURLString, let url = URL(string: str) {
                loadLocalFile(url: url, isSecurityScoped: true)
                return
            }
            throw NSError(
                domain: "IINA.History",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "找不到本機檔案，請重新透過「開啟影片檔」選取。"]
            )

        case .url:
            guard let str = item.directURLString, let url = URL(string: str) else {
                throw URLError(.badURL)
            }
            loadDirectURL(url: url)

        case .network:
            guard let serverId = item.serverId,
                  let remotePath = item.remotePath,
                  let server = NetworkServerStore.load().first(where: { $0.id == serverId }) else {
                throw NSError(
                    domain: "IINA.History",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "找不到對應的 NAS 伺服器（可能已被刪除）。"]
                )
            }
            try await loadNetworkFile(server: server, remotePath: remotePath, fileName: item.title)
        }
    }

    func deleteHistoryItem(_ item: WatchHistoryItem) {
        historyItems = WatchHistoryStore.remove(mediaKey: item.mediaKey)
    }

    func clearAllHistory() {
        WatchHistoryStore.clearAll()
        historyItems = []
    }

    func persistCurrentState() {
        guard !activeMediaKey.isEmpty, currentURL != nil else { return }
        let entry = WatchHistoryItem(
            mediaKey: activeMediaKey,
            title: videoTitle,
            sourceType: activeSourceType,
            sourceLabel: activeSourceLabel,
            localBookmarkData: activeBookmarkData,
            directURLString: activeDirectURLString,
            serverId: activeServerId,
            remotePath: activeRemotePath,
            positionSec: currentTimeSec,
            durationSec: durationSec,
            updatedAt: Date(),
            settings: PerVideoPlaybackSettings(
                playbackRate: playbackRate,
                viewingMode: viewingMode,
                aiSettings: aiSettings,
                audioTrackId: selectedAudioTrackId > 0 ? selectedAudioTrackId : nil,
                subtitleTrackId: selectedSubtitleTrackId > 0 ? selectedSubtitleTrackId : nil
            )
        )
        historyItems = WatchHistoryStore.upsert(entry)
    }

    private func startPlayback(
        targetString: String,
        httpHeaders: [String: String] = [:],
        displayURL: URL,
        title: String
    ) {
        persistCurrentState()
        hw4kEngine.stop()
        mpvEngine.stop()

        currentURL = displayURL
        videoTitle = title
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackId = 0
        selectedSubtitleTrackId = 0
        activeSubtitle = nil
        durationSec = 0
        lastSavedSec = -10.0
        latestDepthFrame = nil
        depthEstimator.resetSmoothing()

        let savedEntry = WatchHistoryStore.entry(for: activeMediaKey)
        let resumeSec = WatchHistoryStore.resumePosition(for: activeMediaKey)
        if let saved = savedEntry {
            playbackRate = saved.settings.playbackRate
            aiSettings = saved.settings.aiSettings
            pendingAudioTrackId = saved.settings.audioTrackId
            pendingSubtitleTrackId = saved.settings.subtitleTrackId
            if viewingMode != saved.settings.viewingMode {
                viewingMode = saved.settings.viewingMode
            }
            if resumeSec >= 5.0 {
                showBanner("已從 \(Self.formatTime(resumeSec)) 繼續播放 · \(saved.settings.viewingMode.rawValue)")
            }
        } else {
            pendingAudioTrackId = nil
            pendingSubtitleTrackId = nil
        }

        currentTimeSec = resumeSec
        isPlaying = true
        usingHardware4KEngine = true
        requestedImmersiveSync &+= 1

        let rate = playbackRate
        let initAid = pendingAudioTrackId
        let initSid = pendingSubtitleTrackId

        // Primary: Native 4K lossless GPU hardware pipeline (AVSampleBufferVideoRenderer + FFmpeg)
        hw4kEngine.load(
            urlString: targetString,
            httpHeaders: httpHeaders,
            startPositionSec: resumeSec,
            rate: rate,
            initialAudioTrackId: initAid,
            initialSubtitleTrackId: initSid
        ) { [weak self] in
            // Automatic fallback to libmpv for codecs unsupported by VideoToolbox (e.g. AV1/VP9/Annex-B)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.usingHardware4KEngine = false
                self.mpvEngine.attachRealityKitMode()
                self.mpvEngine.load(urlString: targetString, httpHeaders: httpHeaders, startPositionSec: resumeSec)
            }
        }
    }

    func stopPlaybackAndSave() {
        persistCurrentState()
        hw4kEngine.stop()
        mpvEngine.stop()
        isPlaying = false
        currentURL = nil
        latestDepthFrame = nil
        activeSubtitle = nil
    }

    func togglePlayPause() {
        let nextPaused = isPlaying
        if usingHardware4KEngine {
            hw4kEngine.setPaused(nextPaused)
        } else {
            mpvEngine.setPaused(nextPaused)
        }
        isPlaying = !nextPaused
        if nextPaused {
            persistCurrentState()
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0.0, min(durationSec > 0 ? durationSec : seconds, seconds))
        if usingHardware4KEngine {
            hw4kEngine.seek(to: clamped)
        } else {
            mpvEngine.seek(to: clamped)
        }
        currentTimeSec = clamped
        persistCurrentState()
    }

    func seekRelative(_ delta: Double) {
        seek(to: currentTimeSec + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if usingHardware4KEngine {
            hw4kEngine.setRate(rate)
        } else {
            mpvEngine.setRate(rate)
        }
        persistCurrentState()
    }

    func selectAudioTrack(_ id: Int) {
        selectedAudioTrackId = id
        if usingHardware4KEngine {
            hw4kEngine.selectAudioTrack(id)
        } else {
            mpvEngine.selectAudioTrack(id)
        }
        persistCurrentState()
    }

    func selectSubtitleTrack(_ id: Int) {
        selectedSubtitleTrackId = id
        if usingHardware4KEngine {
            hw4kEngine.selectSubtitleTrack(id)
        } else {
            mpvEngine.selectSubtitleTrack(id)
        }
        persistCurrentState()
    }

    func reloadCoreMLModel() {
        depthEstimator.loadCoreMLModelIfAvailable()
        depthEngineLabel = depthEstimator.engineMode.rawValue
    }

    private func releaseSecurityScope() {
        if let prev = securityScopedURL {
            prev.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
    }

    private func showBanner(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if statusBanner == text {
                statusBanner = nil
            }
        }
    }

    private func startDepthSamplingLoop() {
        depthTimer?.invalidate()
        depthTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleCurrentFrameForDepth()
            }
        }
    }

    private func sampleCurrentFrameForDepth() {
        guard isImmersiveSpaceOpen,
              aiSettings.isAIEnabled,
              let latest = activeLatestPixelBuffer(),
              latest.serial != lastDepthFrameSerial else {
            return
        }
        lastDepthFrameSerial = latest.serial

        depthEstimator.estimateDepthFrame(from: latest.buffer) { [weak self] depthFrame in
            Task { @MainActor [weak self] in
                self?.latestDepthFrame = depthFrame
            }
        }
    }

    static func formatTime(_ sec: Double) -> String {
        let total = max(0, Int(sec))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
