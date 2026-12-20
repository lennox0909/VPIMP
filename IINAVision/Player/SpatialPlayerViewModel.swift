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
    var floatingSubtitleText: String = ""

    var activeSubtitleIsBitmap: Bool {
        guard selectedSubtitleTrackId > 0,
              let track = subtitleTracks.first(where: { $0.id == selectedSubtitleTrackId }) else {
            return false
        }
        let c = track.codec.lowercased()
        return c.contains("pgs") || c.contains("dvd") || c.contains("dvb") || c.contains("xsub")
    }

    /// Always render text subtitles on the dedicated foreground layer in front of the video screen
    /// (both 2D & 3D) so subtitles float in front and can be freely repositioned with hand drag.
    var shouldUseFloating3DSubtitle: Bool {
        selectedSubtitleTrackId > 0 && !activeSubtitleIsBitmap
    }

    var currentURL: URL?
    var videoTitle: String = "尚未載入影片"
    var videoAspectRatio: Float = 16.0 / 9.0
    var videoColorProfile = VideoColorProfile()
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
    var isStereoWindowOpen: Bool = false
    var isControlWindowOpen: Bool = true
    var isSwitchingDisplaySurface: Bool = false
    var requestedWindowScalePreset: Float? = nil
    var aiSettings = AIDepthSettings()

    // Watch history, favorites & active media metadata
    var historyItems: [WatchHistoryItem] = []
    var favoriteFolders: [FavoriteFolder] = []
    var pendingFavoriteNavigation: FavoriteFolder?
    var statusBanner: String?
    var requestedImmersiveSync: Int = 0

    private var activeMediaKey: String = ""
    private var activeSourceType: WatchSourceType = .local
    private var activeSourceLabel: String = "本機"
    private var activeBookmarkData: Data?
    private var activeDirectURLString: String?
    private var activeServerId: String?
    private var activeRemotePath: String?
    private var activeNetworkServer: NetworkServer?
    private var activeLocalVideoURL: URL?
    private var subtitleAutoLoadTask: Task<Void, Never>?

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
        favoriteFolders = FavoriteFolderStore.load()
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
            onColorProfileUpdate: { [weak self] profile in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.videoColorProfile = profile
                }
            },
            onTracksUpdate: { [weak self] audio, subs, aid, sid in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.audioTracks = audio
                    self.subtitleTracks = subs
                    self.selectedAudioTrackId = aid
                    self.selectedSubtitleTrackId = sid
                    self.syncSubtitleRenderMode()
                }
            },
            onSubtitleTextUpdate: { [weak self] text in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if self.floatingSubtitleText != cleaned {
                        self.floatingSubtitleText = cleaned
                    }
                }
            },
            onFileLoaded: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.usingHardware4KEngine else { return }
                    self.mpvEngine.setRate(self.playbackRate)
                    let hadSavedSub = self.pendingSubtitleTrackId != nil
                    if let pendingAid = self.pendingAudioTrackId {
                        self.mpvEngine.selectAudioTrack(pendingAid)
                        self.pendingAudioTrackId = nil
                    }
                    if let pendingSid = self.pendingSubtitleTrackId {
                        self.mpvEngine.selectSubtitleTrack(pendingSid)
                        self.pendingSubtitleTrackId = nil
                    }
                    self.syncSubtitleRenderMode()
                    self.autoLoadMatchingSubtitles(autoSelectFirst: !hadSavedSub)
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
        // Save previous video's progress BEFORE switching activeMediaKey
        persistCurrentState()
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
        activeNetworkServer = nil
        activeLocalVideoURL = url

        startPlayback(targetString: url.path, displayURL: url, title: url.lastPathComponent)
    }

    func loadDirectURL(url: URL) {
        persistCurrentState()
        releaseSecurityScope()
        activeMediaKey = "url:\(url.absoluteString)"
        activeSourceType = .url
        activeSourceLabel = "網路串流"
        activeBookmarkData = nil
        activeDirectURLString = url.absoluteString
        activeServerId = nil
        activeRemotePath = nil
        activeNetworkServer = nil
        activeLocalVideoURL = nil

        let title = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
        startPlayback(targetString: url.absoluteString, displayURL: url, title: title)
    }

    func loadNetworkFile(server: NetworkServer, remotePath: String, fileName: String) async throws {
        persistCurrentState()
        releaseSecurityScope()
        activeMediaKey = "net:\(server.id):\(remotePath)"
        activeSourceType = .network
        activeSourceLabel = "\(server.protocol.rawValue) · \(server.name)"
        activeBookmarkData = nil
        activeDirectURLString = nil
        activeServerId = server.id
        activeRemotePath = remotePath
        activeNetworkServer = server
        activeLocalVideoURL = nil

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

    func isFavoriteFolder(serverId: String, remotePath: String) -> Bool {
        let clean = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetId = "\(serverId)::\(clean)"
        return favoriteFolders.contains { $0.id == targetId }
    }

    func toggleFavoriteFolder(
        server: NetworkServer,
        remotePath: String,
        displayName: String,
        isDiskShare: Bool
    ) {
        favoriteFolders = FavoriteFolderStore.toggle(
            server: server,
            remotePath: remotePath,
            displayName: displayName,
            isDiskShare: isDiskShare
        )
    }

    func removeFavoriteFolder(_ item: FavoriteFolder) {
        favoriteFolders = FavoriteFolderStore.remove(id: item.id)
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
        videoColorProfile = VideoColorProfile()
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
        // Use battle-tested libmpv (MPVKit) for 100% reliable TrueHD/DTS/AC3 audio, PGS/ASS subtitles, and SMB streaming
        usingHardware4KEngine = false
        requestedImmersiveSync &+= 1

        mpvEngine.attachRealityKitMode()
        mpvEngine.load(urlString: targetString, httpHeaders: httpHeaders, startPositionSec: resumeSec)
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
        if id <= 0 {
            floatingSubtitleText = ""
        }
        if usingHardware4KEngine {
            hw4kEngine.selectSubtitleTrack(id)
        } else {
            mpvEngine.selectSubtitleTrack(id)
        }
        syncSubtitleRenderMode()
        persistCurrentState()
    }

    /// Ensures text subtitles are NEVER burned into 2D pixels during 3D mode (instead rendered floating in front).
    func syncSubtitleRenderMode() {
        let hideBurnIn = shouldUseFloating3DSubtitle
        mpvEngine.setBurnInSubtitlesVisible(!hideBurnIn)
        if !hideBurnIn {
            floatingSubtitleText = ""
        }
    }

    /// Manually loads a user-selected external subtitle file (.srt / .ass / .ssa / .vtt / .sub).
    func loadExternalSubtitleFile(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let cacheDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dest = cacheDir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
            mpvEngine.addExternalSubtitle(path: dest.path, select: true)
            showBanner("已載入外掛字幕：\(url.lastPathComponent)")
        } else {
            mpvEngine.addExternalSubtitle(path: url.path, select: true)
            showBanner("已載入外掛字幕：\(url.lastPathComponent)")
        }
    }

    private func autoLoadMatchingSubtitles(autoSelectFirst: Bool) {
        subtitleAutoLoadTask?.cancel()
        let localURL = activeLocalVideoURL
        let netServer = activeNetworkServer
        let netPath = activeRemotePath
        let fileName = videoTitle

        subtitleAutoLoadTask = Task { [weak self] in
            var matchedURLs: [URL] = []
            if let localURL {
                matchedURLs = SubtitleAutoLoader.findLocalSubtitles(for: localURL)
            } else if let netServer, let netPath {
                matchedURLs = await SubtitleAutoLoader.findAndDownloadNetworkSubtitles(
                    server: netServer,
                    remotePath: netPath,
                    videoFileName: fileName
                )
            }
            guard !Task.isCancelled, !matchedURLs.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (index, subURL) in matchedURLs.enumerated() {
                    let shouldSelect = autoSelectFirst && index == 0
                    self.mpvEngine.addExternalSubtitle(path: subURL.path, select: shouldSelect)
                }
                self.syncSubtitleRenderMode()
                self.showBanner("已自動載入 \(matchedURLs.count) 個同資料夾字幕檔")
            }
        }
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
        guard (isImmersiveSpaceOpen || isStereoWindowOpen),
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
