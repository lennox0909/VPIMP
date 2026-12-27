import SwiftUI
import UniformTypeIdentifiers

private enum VisionMainTab: Hashable {
    case player
    case network
    case favorites
    case history
    case settings
}

struct ContentView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: VisionMainTab = .player
    @State private var showFileImporter = false
    @State private var showSubtitleImporter = false
    @State private var showURLSheet = false
    @State private var urlInputText = ""
    @State private var showDebugTelemetry = true

    var body: some View {
        TabView(selection: $selectedTab) {
            playerTab
                .tabItem {
                    Label("播放器", systemImage: "play.rectangle.fill")
                }
                .tag(VisionMainTab.player)

            NetworkBrowserView(viewModel: viewModel) {
                selectedTab = .player
            }
            .tabItem {
                Label("網路串流", systemImage: "externaldrive.connected.to.line.below")
            }
            .tag(VisionMainTab.network)

            FavoritesView(viewModel: viewModel) { favorite in
                viewModel.pendingFavoriteNavigation = favorite
                selectedTab = .network
            }
            .tabItem {
                Label("我的最愛", systemImage: "star.fill")
            }
            .tag(VisionMainTab.favorites)

            WatchHistoryView(viewModel: viewModel) {
                selectedTab = .player
            }
            .tabItem {
                Label("觀看紀錄", systemImage: "clock.arrow.circlepath")
            }
            .tag(VisionMainTab.history)

            SettingsView(viewModel: viewModel)
                .tabItem {
                    Label("設定", systemImage: "gearshape.fill")
                }
                .tag(VisionMainTab.settings)
        }
        .onChange(of: viewModel.requestedImmersiveSync) { _, _ in
            syncDisplaySurface()
        }
        .onChange(of: viewModel.aiSettings.isAIEnabled) { _, _ in
            viewModel.syncSubtitleRenderMode()
        }
        .onChange(of: viewModel.aiSettings) { _, _ in
            viewModel.persistCurrentState()
        }
        .onAppear {
            viewModel.isControlWindowOpen = true
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                viewModel.isControlWindowOpen = false
                viewModel.stopPlaybackAndSave()
                dismissWindow(id: IINAVisionApp.stereoWindowID)
            } else if newPhase == .active {
                viewModel.isControlWindowOpen = true
            }
        }
        .onDisappear {
            viewModel.isControlWindowOpen = false
            viewModel.stopPlaybackAndSave()
            dismissWindow(id: IINAVisionApp.stereoWindowID)
            Task {
                if viewModel.isImmersiveSpaceOpen {
                    await dismissImmersiveSpace()
                    viewModel.isImmersiveSpaceOpen = false
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie, .video],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadLocalFile(url: url, isSecurityScoped: true)
            }
        }
        .fileImporter(
            isPresented: $showSubtitleImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                viewModel.loadExternalSubtitleFile(url: url)
            }
        }
        .sheet(isPresented: $showURLSheet) {
            VStack(spacing: 16) {
                Text("開啟網路串流（YouTube / Vimeo / HTTP / HLS）")
                    .font(.headline)
                HStack(spacing: 8) {
                    TextField("https://youtu.be/... 或 YouTube / 影片直連網址", text: $urlInputText)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                    Button("貼上") {
                        if let str = UIPasteboard.general.string {
                            urlInputText = str.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    .buttonStyle(.bordered)
                }
                Text("支援 YouTube（含 Shorts／直播／4K）、Vimeo、HLS (.m3u8) 及一般影片網址")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button("取消") { showURLSheet = false }
                    Spacer()
                    Button("開始播放") {
                        if let url = URL(string: urlInputText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            viewModel.loadDirectURL(url: url)
                            showURLSheet = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(URL(string: urlInputText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                }
            }
            .padding(28)
            .frame(width: 540)
        }
    }

    private var playerTab: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("IINA-Leno")
                            .font(.title2.bold())
                        Text("visionOS AI 3D")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.blue.opacity(0.22), in: Capsule())
                        if let banner = viewModel.statusBanner {
                            Text(banner)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(.blue.opacity(0.22), in: Capsule())
                                .lineLimit(1)
                        }
                    }
                    Text(viewModel.videoTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    showFileImporter = true
                } label: {
                    Label("開啟影片檔", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    showDebugTelemetry.toggle()
                } label: {
                    Label("除錯", systemImage: "gauge.with.dots.needle.bottom.50percent")
                }
                .buttonStyle(.bordered)
                .tint(showDebugTelemetry ? .green : .secondary)
                .controlSize(.small)

                Button {
                    showURLSheet = true
                } label: {
                    Label("串流網址", systemImage: "network")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .fixedSize(horizontal: false, vertical: true)

            // 4-mode Spatial & AI 3D Mode Switcher (always pinned & fully clickable)
            HStack(spacing: 10) {
                ForEach(SpatialViewingMode.allCases) { mode in
                    let selected = viewModel.viewingMode == mode
                    Button {
                        Task { await switchViewingMode(to: mode) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: mode.systemImage)
                                .font(.callout)
                            Text(mode.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 8)
                        .background(
                            selected ? Color.blue.opacity(0.30) : Color.white.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(selected ? Color.blue : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if viewModel.currentURL == nil {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    immersiveStatusPanel
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 18))
            }

            if showDebugTelemetry {
                DebugTelemetryStrip(viewModel: viewModel)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if viewModel.currentURL != nil {
                playbackControlBar
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "view.3d")
                .font(.system(size: 54))
                .foregroundStyle(.blue)
            Text("將普通 2D 影片即時轉為 AI 3D 與沉浸式巨幕")
                .font(.title3.bold())
            Text("開啟本機影片或切到左側「網路串流」連線區網 NAS，即可一鍵切換 AI 3D 立體、弧形巨幕或 180° 沉浸模式。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
            Text("AI 深度引擎：\(viewModel.depthEngineLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private var immersiveStatusPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(viewModel.viewingMode.rawValue, systemImage: viewModel.viewingMode.systemImage)
                    .font(.headline)
                if viewModel.renderPixelWidth >= 3000 {
                    Text("4K UHD")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.purple.opacity(0.28), in: Capsule())
                        .foregroundStyle(.purple)
                }
                if viewModel.videoColorProfile.transfer != .sdr {
                    Text(viewModel.videoColorProfile.displayLabel)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.orange.opacity(0.28), in: Capsule())
                        .foregroundStyle(.orange)
                }
                Spacer()
                if viewModel.aiSettings.isAIEnabled {
                    Text(viewModel.depthEngineLabel)
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.blue.opacity(0.18), in: Capsule())
                        .lineLimit(1)
                } else {
                    Text("2D 原畫質模式")
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.white.opacity(0.12), in: Capsule())
                }
            }

            // Native visionOS Environment (Moon / Digital Crown) is always built-in
            HStack(spacing: 20) {
                Toggle("AI 2D → 3D", isOn: $viewModel.aiSettings.isAIEnabled.animation(.easeInOut(duration: 0.2)))
                Toggle("暗房調光", isOn: $viewModel.aiSettings.dimSurroundings)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Text("畫質上限")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("畫質上限", selection: Binding(
                        get: { viewModel.aiSettings.resolutionCap },
                        set: { viewModel.setResolutionCap($0) }
                    )) {
                        ForEach(PlaybackResolutionCap.allCases) { cap in
                            Text(cap.rawValue).tag(cap)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }
            .toggleStyle(.switch)

            // Adaptive AI 3D sliders: automatically hidden when in pure 2D mode
            if viewModel.aiSettings.isAIEnabled {
                Divider()
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("3D 景深強度：\(Int(viewModel.aiSettings.depthStrength * 100))%")
                            .font(.caption)
                        Slider(value: $viewModel.aiSettings.depthStrength, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("焦點平面：\(Int(viewModel.aiSettings.convergence * 100))%")
                            .font(.caption)
                        Slider(value: $viewModel.aiSettings.convergence, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("防閃爍平滑：\(Int(viewModel.aiSettings.temporalSmoothing * 100))%")
                            .font(.caption)
                        Slider(value: $viewModel.aiSettings.temporalSmoothing, in: 0.1...0.9)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var playbackControlBar: some View {
        VStack(spacing: 8) {
            PlaybackTimelineBar(viewModel: viewModel)

            HStack(spacing: 16) {
                Button { viewModel.seekRelative(-10) } label: {
                    Image(systemName: "gobackward.10")
                }
                Button { viewModel.togglePlayPause() } label: {
                    Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                }
                Button { viewModel.seekRelative(10) } label: {
                    Image(systemName: "goforward.10")
                }

                Spacer()

                if !viewModel.onlineVideoQualities.isEmpty {
                    let activeQualityLabel = viewModel.onlineVideoQualities
                        .first(where: { $0.id == viewModel.selectedOnlineQualityId })?.label ?? "畫質"
                    Menu {
                        ForEach(viewModel.onlineVideoQualities) { quality in
                            Button {
                                viewModel.selectOnlineQuality(quality)
                            } label: {
                                if quality.id == viewModel.selectedOnlineQualityId {
                                    Label(quality.label, systemImage: "checkmark")
                                } else {
                                    Text(quality.label)
                                }
                            }
                        }
                    } label: {
                        Label(activeQualityLabel, systemImage: "4k.tv")
                            .font(.subheadline)
                    }
                }

                if !viewModel.onlineAudioTracks.isEmpty {
                    Menu {
                        ForEach(viewModel.onlineAudioTracks) { track in
                            Button {
                                viewModel.selectOnlineAudioTrack(track)
                            } label: {
                                if track.id == viewModel.selectedOnlineAudioId {
                                    Label(track.label, systemImage: "checkmark")
                                } else {
                                    Text(track.label)
                                }
                            }
                        }
                    } label: {
                        Label("語音", systemImage: "waveform")
                            .font(.subheadline)
                    }
                } else if !viewModel.audioTracks.isEmpty {
                    Menu {
                        ForEach(viewModel.audioTracks) { track in
                            Button {
                                viewModel.selectAudioTrack(track.id)
                            } label: {
                                if track.id == viewModel.selectedAudioTrackId {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    } label: {
                        Label("音軌", systemImage: "waveform")
                            .font(.subheadline)
                    }
                }

                Menu {
                    Button {
                        showSubtitleImporter = true
                    } label: {
                        Label("載入外掛字幕檔...", systemImage: "doc.badge.plus")
                    }
                    Divider()
                    Button {
                        viewModel.selectOnlineCaptionTrack(nil)
                    } label: {
                        if viewModel.selectedSubtitleTrackId == 0 && viewModel.selectedOnlineCaptionId == nil {
                            Label("關閉字幕", systemImage: "checkmark")
                        } else {
                            Text("關閉字幕")
                        }
                    }
                    if !viewModel.onlineCaptionTracks.isEmpty {
                        Section("線上字幕") {
                            ForEach(viewModel.onlineCaptionTracks) { cap in
                                Button {
                                    viewModel.selectOnlineCaptionTrack(cap)
                                } label: {
                                    if cap.id == viewModel.selectedOnlineCaptionId {
                                        Label(cap.label, systemImage: "checkmark")
                                    } else {
                                        Text(cap.label)
                                    }
                                }
                            }
                        }
                    }
                    if !viewModel.subtitleTracks.isEmpty {
                        Section("已載入字幕軌") {
                            ForEach(viewModel.subtitleTracks) { track in
                                Button {
                                    viewModel.selectedOnlineCaptionId = nil
                                    viewModel.selectSubtitleTrack(track.id)
                                } label: {
                                    if track.id == viewModel.selectedSubtitleTrackId {
                                        Label(track.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(track.displayName)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label("字幕", systemImage: "captions.bubble")
                        .font(.subheadline)
                }

                Menu {
                    ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button("\(String(format: "%.2gx", rate))") {
                            viewModel.setPlaybackRate(rate)
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", viewModel.playbackRate))
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func switchViewingMode(to mode: SpatialViewingMode) async {
        viewModel.viewingMode = mode
        viewModel.persistCurrentState()
        syncDisplaySurface()
    }

    private func syncDisplaySurface() {
        guard viewModel.currentURL != nil else { return }
        if !viewModel.isStereoWindowOpen {
            openWindow(id: IINAVisionApp.stereoWindowID)
        }
    }
}

/// Isolated timeline view so periodic playback time updates only re-render the slider,
/// never invalidating the parent ContentView or flickering open Audio/Subtitle/Speed menus.
/// Only commits a single seek when the user finishes dragging so SMB/libmpv never queues dozens of seeks.
private struct PlaybackTimelineBar: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @State private var isScrubbing = false
    @State private var scrubTimeSec: Double = 0

    var body: some View {
        let displayedTime = isScrubbing ? scrubTimeSec : viewModel.currentTimeSec
        HStack(spacing: 12) {
            Text(SpatialPlayerViewModel.formatTime(displayedTime))
                .font(.caption.monospacedDigit())
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubTimeSec : viewModel.currentTimeSec },
                    set: { newVal in
                        scrubTimeSec = newVal
                        if !isScrubbing {
                            // Direct tap on track (not a drag) commits immediately
                            viewModel.seek(to: newVal)
                        }
                    }
                ),
                in: 0...max(1.0, viewModel.durationSec),
                onEditingChanged: { editing in
                    if editing {
                        scrubTimeSec = viewModel.currentTimeSec
                        isScrubbing = true
                    } else {
                        isScrubbing = false
                        viewModel.seek(to: scrubTimeSec)
                    }
                }
            )
            Text(SpatialPlayerViewModel.formatTime(viewModel.durationSec))
                .font(.caption.monospacedDigit())
        }
    }
}

/// Isolated 1 Hz live debug telemetry strip showing Network throughput, Cache buffer, CPU, GPU, Memory & FPS.
private struct DebugTelemetryStrip: View {
    let viewModel: SpatialPlayerViewModel
    @State private var monitor = PerformanceMonitor()

    var body: some View {
        let colorTag: String = {
            let tf: String
            switch viewModel.videoColorProfile.transfer {
            case .sdr: tf = "SDR"
            case .pq: tf = "HDR10"
            case .hlg: tf = "HLG"
            }
            return viewModel.videoColorProfile.isBT2020 ? "\(tf)·2020" : tf
        }()

        HStack(spacing: 10) {
            metricPill(
                icon: "arrow.down.circle",
                tint: .cyan,
                label: "網路",
                value: String(format: "%.1f MB/s · 緩衝 %.1fs", monitor.networkMBps, monitor.cacheDurationSec)
            )
            metricPill(
                icon: "cpu",
                tint: monitor.cpuPercent > 250 ? .orange : .green,
                label: "CPU",
                value: String(format: "%.0f%%", monitor.cpuPercent)
            )
            metricPill(
                icon: "gpu",
                tint: .purple,
                label: "GPU",
                value: String(format: "%.0f MB · %.1f fps", monitor.gpuMemoryMB, monitor.videoFPS)
            )
            metricPill(
                icon: "memorychip",
                tint: .blue,
                label: "記憶體",
                value: String(format: "%.0f MB", monitor.memoryMB)
            )
            if monitor.videoWidth > 0, monitor.videoHeight > 0 {
                Text("\(monitor.engineStateLabel) · \(monitor.videoWidth)×\(monitor.videoHeight) · \(colorTag)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(monitor.engineStateLabel == "緩衝中" ? .orange : .secondary)
                    .lineLimit(1)
            } else {
                Text(monitor.engineStateLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .onAppear {
            monitor.start(viewModel: viewModel)
        }
        .onDisappear {
            monitor.stop()
        }
    }

    private func metricPill(icon: String, tint: Color, label: String, value: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2.monospacedDigit().weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
    }
}
