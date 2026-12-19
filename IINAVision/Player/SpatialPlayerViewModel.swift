import AVFoundation
import CoreVideo
import Foundation
import Observation

@Observable
@MainActor
final class SpatialPlayerViewModel {

    let player = AVPlayer()
    private let depthEstimator = AIDepthEstimator()

    var currentURL: URL?
    var videoTitle: String = "尚未載入影片"
    var videoAspectRatio: Float = 16.0 / 9.0
    var isPlaying: Bool = false
    var currentTimeSec: Double = 0.0
    var durationSec: Double = 0.0
    var playbackRate: Float = 1.0

    var viewingMode: SpatialViewingMode = .window2D
    var isImmersiveSpaceOpen: Bool = false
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
    private var lastSavedTick: Int = 0

    // Latest AI depth map grid (40 x 24 normalized 0...1)
    var depthGrid: [Float] = [Float](
        repeating: 0.35,
        count: AIDepthEstimator.gridWidth * AIDepthEstimator.gridHeight
    )
    var depthUpdateCounter: Int = 0
    var depthEngineLabel: String = ""

    private var videoOutput: AVPlayerItemVideoOutput?
    private var timeObserver: Any?
    private var depthTimer: Timer?
    private var securityScopedURL: URL?

    init() {
        depthEngineLabel = depthEstimator.engineMode.rawValue
        historyItems = WatchHistoryStore.loadAll()
        setupTimeObserver()
    }

    func loadLocalFile(url: URL, isSecurityScoped: Bool = true) {
        if let prev = securityScopedURL {
            prev.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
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

        let asset = AVURLAsset(url: url)
        startPlayback(asset: asset, displayURL: url, title: url.lastPathComponent)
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

        let asset = AVURLAsset(url: url)
        startPlayback(asset: asset, displayURL: url, title: url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent)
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
            let asset = AVURLAsset(url: proxyURL)
            startPlayback(asset: asset, displayURL: proxyURL, title: fileName)

        case .webdav:
            guard let url = WebDavService.buildURL(server: server, remotePath: remotePath, trailingSlash: false) else {
                throw URLError(.badURL)
            }
            let headers = WebDavService.authHeaders(for: server)
            let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            let asset = AVURLAsset(url: url, options: options)
            startPlayback(asset: asset, displayURL: url, title: fileName)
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
                aiSettings: aiSettings
            )
        )
        historyItems = WatchHistoryStore.upsert(entry)
    }

    private func startPlayback(asset: AVURLAsset, displayURL: URL, title: String) {
        // Save previous video state before switching
        persistCurrentState()

        currentURL = displayURL
        videoTitle = title
        depthEstimator.resetSmoothing()

        // Restore per-video saved settings & resume point
        let savedEntry = WatchHistoryStore.entry(for: activeMediaKey)
        let resumeSec = WatchHistoryStore.resumePosition(for: activeMediaKey)
        if let saved = savedEntry {
            playbackRate = saved.settings.playbackRate
            aiSettings = saved.settings.aiSettings
            if viewingMode != saved.settings.viewingMode {
                viewingMode = saved.settings.viewingMode
                requestedImmersiveSync &+= 1
            }
            if resumeSec >= 5.0 {
                showBanner("已從 \(Self.formatTime(resumeSec)) 繼續播放 · \(saved.settings.viewingMode.rawValue)")
            }
        }

        let item = AVPlayerItem(asset: asset)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        videoOutput = output

        player.replaceCurrentItem(with: item)
        if resumeSec >= 5.0 {
            let cm = CMTime(seconds: resumeSec, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
            currentTimeSec = resumeSec
        } else {
            currentTimeSec = 0.0
        }
        player.play()
        player.rate = playbackRate
        isPlaying = true

        Task {
            if let tracks = try? await asset.loadTracks(withMediaType: .video),
               let track = tracks.first,
               let size = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = size.applying(transform)
                let w = abs(transformed.width)
                let h = abs(transformed.height)
                if w > 0, h > 0 {
                    self.videoAspectRatio = Float(w / h)
                }
            }
            if let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 {
                self.durationSec = dur.seconds
            }
            self.persistCurrentState()
        }

        startDepthSamplingLoop()
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
            persistCurrentState()
        } else {
            player.play()
            player.rate = playbackRate
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0.0, min(durationSec > 0 ? durationSec : seconds, seconds))
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTimeSec = clamped
        persistCurrentState()
    }

    func seekRelative(_ delta: Double) {
        seek(to: currentTimeSec + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player.rate = rate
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
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if statusBanner == text {
                statusBanner = nil
            }
        }
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if time.seconds.isFinite {
                    self.currentTimeSec = time.seconds
                }
                if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    self.durationSec = dur
                }
                self.isPlaying = self.player.timeControlStatus == .playing
                self.lastSavedTick += 1
                // Auto-save watch progress & settings every ~5 seconds
                if self.lastSavedTick % 20 == 0, self.durationSec > 0 {
                    self.persistCurrentState()
                }
            }
        }
    }

    private func startDepthSamplingLoop() {
        depthTimer?.invalidate()
        depthTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleCurrentFrameForDepth()
            }
        }
    }

    private func sampleCurrentFrameForDepth() {
        guard isImmersiveSpaceOpen,
              aiSettings.isAIEnabled,
              let output = videoOutput else { return }

        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return
        }

        let smoothing = aiSettings.temporalSmoothing
        depthEstimator.estimateDepth(from: pixelBuffer, smoothing: smoothing) { [weak self] grid in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.depthGrid = grid
                self.depthUpdateCounter &+= 1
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
