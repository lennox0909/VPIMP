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
        setupTimeObserver()
    }

    func loadVideo(url: URL, isSecurityScoped: Bool = false) {
        if let prev = securityScopedURL {
            prev.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }
        if isSecurityScoped, url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }

        currentURL = url
        videoTitle = url.lastPathComponent
        depthEstimator.resetSmoothing()

        let item = AVPlayerItem(url: url)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        videoOutput = output

        player.replaceCurrentItem(with: item)
        player.play()
        player.rate = playbackRate
        isPlaying = true

        Task {
            if let tracks = try? await item.asset.loadTracks(withMediaType: .video),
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
            if let dur = try? await item.asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 {
                self.durationSec = dur.seconds
            }
        }

        startDepthSamplingLoop()
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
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
    }

    func seekRelative(_ delta: Double) {
        seek(to: currentTimeSec + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player.rate = rate
        }
    }

    func reloadCoreMLModel() {
        depthEstimator.loadCoreMLModelIfAvailable()
        depthEngineLabel = depthEstimator.engineMode.rawValue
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
            }
        }
    }

    private func startDepthSamplingLoop() {
        depthTimer?.invalidate()
        // Sample frames at ~20 Hz for smooth real-time AI depth updates without taxing GPU/ANE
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
}
