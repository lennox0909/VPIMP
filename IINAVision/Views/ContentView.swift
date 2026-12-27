import SwiftUI
import UniformTypeIdentifiers

private enum VisionMainTab: CaseIterable, Identifiable, Hashable {
    case player
    case network
    case favorites
    case history
    case settings

    var id: Self { self }

    var title: String {
        switch self {
        case .player: return "播放器"
        case .network: return "網路串流"
        case .favorites: return "我的最愛"
        case .history: return "觀看紀錄"
        case .settings: return "設定"
        }
    }

    var systemImage: String {
        switch self {
        case .player: return "play.rectangle.fill"
        case .network: return "externaldrive.connected.to.line.below"
        case .favorites: return "star.fill"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape.fill"
        }
    }
}

private enum ControlWindowStyle: String, CaseIterable, Identifiable {
    case dark = "暗色系"
    case glass = "標準玻璃"

    var id: String { rawValue }
}

struct ContentView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: VisionMainTab = .player
    @State private var showFileImporter = false
    @State private var showSubtitleImporter = false
    @State private var showAppearancePopover = false

    @AppStorage("io.iina.vision.control_window_style") private var windowStyleRaw: String = ControlWindowStyle.dark.rawValue
    @AppStorage("io.iina.vision.control_window_opacity") private var playbackWindowOpacity: Double = 0.85
    @AppStorage("io.iina.vision.keep_control_behind_video") private var keepControlBehindVideo: Bool = false

    private var controlWindowStyle: ControlWindowStyle {
        ControlWindowStyle(rawValue: windowStyleRaw) ?? .dark
    }

    private var isPlayingNow: Bool {
        viewModel.currentURL != nil
    }

    private var effectiveOpacity: Double {
        isPlayingNow ? max(0.20, min(1.0, playbackWindowOpacity)) : 1.0
    }

    var body: some View {
        Group {
            switch selectedTab {
            case .player:
                playerTab
            case .network:
                NetworkBrowserView(viewModel: viewModel) {
                    selectedTab = .player
                }
            case .favorites:
                FavoritesView(viewModel: viewModel) { favorite in
                    viewModel.pendingFavoriteNavigation = favorite
                    selectedTab = .network
                }
            case .history:
                WatchHistoryView(viewModel: viewModel) {
                    selectedTab = .player
                }
            case .settings:
                SettingsView(viewModel: viewModel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if controlWindowStyle == .dark {
                RoundedRectangle(cornerRadius: 34, style: .continuous)
                    .fill(Color(white: 0.05).opacity(isPlayingNow ? max(0.18, playbackWindowOpacity * 0.92) : 0.88))
                    .overlay(
                        RoundedRectangle(cornerRadius: 34, style: .continuous)
                            .stroke(Color.white.opacity(isPlayingNow ? 0.08 * effectiveOpacity : 0.14), lineWidth: 1)
                    )
            } else {
                Color.clear
                    .glassBackgroundEffect(in: .rect(cornerRadius: 34))
                    .opacity(effectiveOpacity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .opacity(isPlayingNow ? max(0.25, effectiveOpacity) : 1.0)
        .ornament(
            visibility: .visible,
            attachmentAnchor: .scene(.leading),
            contentAlignment: .trailing
        ) {
            sidebarOrnament
                .padding(.trailing, 18)
        }
        .preferredColorScheme(controlWindowStyle == .dark ? .dark : nil)
        .animation(.easeInOut(duration: 0.2), value: windowStyleRaw)
        .animation(.easeInOut(duration: 0.15), value: playbackWindowOpacity)
        .animation(.easeInOut(duration: 0.25), value: isPlayingNow)
        .onChange(of: keepControlBehindVideo) { _, enabled in
            if enabled, isPlayingNow {
                viewModel.bringVideoWindowToFront()
            }
        }
        .onChange(of: viewModel.isStereoWindowOpen) { _, isOpen in
            if isOpen, keepControlBehindVideo {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    viewModel.bringVideoWindowToFront()
                }
            }
        }
        .onChange(of: viewModel.isPlaying) { _, playing in
            if playing, keepControlBehindVideo {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    viewModel.bringVideoWindowToFront()
                }
            }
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
    }

    private var playerTab: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(viewModel.currentURL == nil ? "IINA-Leno" : viewModel.videoTitle)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if viewModel.renderPixelWidth >= 3000 {
                            Text("4K")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.purple.opacity(0.28), in: Capsule())
                                .foregroundStyle(.purple)
                                .fixedSize()
                        }
                        if viewModel.videoColorProfile.transfer != .sdr {
                            Text(viewModel.videoColorProfile.displayLabel)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.orange.opacity(0.28), in: Capsule())
                                .foregroundStyle(.orange)
                                .fixedSize()
                        }
                    }
                    if let banner = viewModel.statusBanner {
                        Text(banner)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    showAppearancePopover.toggle()
                } label: {
                    Image(systemName: controlWindowStyle == .dark ? "moon.fill" : "circle.lefthalf.filled")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("調整視窗暗色系與透明度")
                .popover(isPresented: $showAppearancePopover, arrowEdge: .top) {
                    windowAppearancePopover
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("開啟影片", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
            }

            if viewModel.currentURL == nil {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                compactSettingsPanel
                playbackControlBar
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var cardBackgroundStyle: AnyShapeStyle {
        controlWindowStyle == .dark
            ? AnyShapeStyle(Color.white.opacity(0.07))
            : AnyShapeStyle(.ultraThinMaterial)
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "view.3d")
                .font(.system(size: 40))
                .foregroundStyle(.blue)
            Text("AI 3D 平面巨幕播放器")
                .font(.headline)
            Text("開啟本機影片或切到左側「網路串流」連線區網 NAS，即可於平面巨幕享受原生 4K 與 AI 3D 觀影。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 180)
        .background(cardBackgroundStyle, in: RoundedRectangle(cornerRadius: 16))
    }

    private var compactSettingsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Toggle("AI 3D", isOn: $viewModel.aiSettings.isAIEnabled.animation(.easeInOut(duration: 0.2)))
                    .fixedSize()
                Toggle("暗房", isOn: $viewModel.aiSettings.dimSurroundings)
                    .fixedSize()

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    Text("畫質")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Picker("畫質", selection: Binding(
                        get: { viewModel.aiSettings.resolutionCap },
                        set: { viewModel.setResolutionCap($0) }
                    )) {
                        ForEach(PlaybackResolutionCap.allCases) { cap in
                            Text(cap.shortLabel).tag(cap)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 228)
                }
            }
            .toggleStyle(.switch)

            // Adaptive AI 3D sliders: automatically hidden when in pure 2D mode
            if viewModel.aiSettings.isAIEnabled {
                Divider()
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("景深 \(Int(viewModel.aiSettings.depthStrength * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.depthStrength, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("焦點 \(Int(viewModel.aiSettings.convergence * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.convergence, in: 0...1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("平滑 \(Int(viewModel.aiSettings.temporalSmoothing * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $viewModel.aiSettings.temporalSmoothing, in: 0.1...0.9)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(cardBackgroundStyle, in: RoundedRectangle(cornerRadius: 16))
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

                if !viewModel.audioTracks.isEmpty {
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
                        viewModel.selectSubtitleTrack(0)
                    } label: {
                        if viewModel.selectedSubtitleTrackId == 0 {
                            Label("關閉字幕", systemImage: "checkmark")
                        } else {
                            Text("關閉字幕")
                        }
                    }
                    ForEach(viewModel.subtitleTracks) { track in
                        Button {
                            viewModel.selectSubtitleTrack(track.id)
                        } label: {
                            if track.id == viewModel.selectedSubtitleTrackId {
                                Label(track.displayName, systemImage: "checkmark")
                            } else {
                                Text(track.displayName)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBackgroundStyle, in: RoundedRectangle(cornerRadius: 16))
    }

    private var sidebarOrnament: some View {
        VStack(spacing: 10) {
            ForEach(VisionMainTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    Image(systemName: tab.systemImage)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .frame(width: 44, height: 44)
                        .background(
                            isSelected ? Color.white.opacity(controlWindowStyle == .dark ? 0.18 : 0.24) : Color.clear,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help(tab.title)
                .accessibilityLabel(tab.title)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .background {
            if controlWindowStyle == .dark {
                Capsule()
                    .fill(Color(white: 0.05).opacity(isPlayingNow ? max(0.18, playbackWindowOpacity * 0.92) : 0.88))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(isPlayingNow ? 0.08 * effectiveOpacity : 0.14), lineWidth: 1)
                    )
            } else {
                Color.clear
                    .glassBackgroundEffect(in: .capsule)
                    .opacity(effectiveOpacity)
            }
        }
        .clipShape(Capsule())
        .opacity(isPlayingNow ? max(0.25, effectiveOpacity) : 1.0)
        .preferredColorScheme(controlWindowStyle == .dark ? .dark : nil)
        .animation(.easeInOut(duration: 0.2), value: windowStyleRaw)
        .animation(.easeInOut(duration: 0.15), value: playbackWindowOpacity)
    }

    private var windowAppearancePopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("控制視窗外觀")
                .font(.headline)

            Picker("外觀風格", selection: $windowStyleRaw) {
                ForEach(ControlWindowStyle.allCases) { style in
                    Text(style.rawValue).tag(style.rawValue)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("播放時透明度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(playbackWindowOpacity * 100))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
                Slider(value: $playbackWindowOpacity, in: 0.20...1.0, step: 0.05)
                HStack(spacing: 8) {
                    ForEach([(label: "低調 30%", val: 0.30), (label: "柔和 60%", val: 0.60), (label: "標準 100%", val: 1.0)], id: \.label) { preset in
                        Button(preset.label) {
                            playbackWindowOpacity = preset.val
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            Divider()

            Toggle(isOn: $keepControlBehindVideo) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("播放時保持在影片後方")
                        .font(.subheadline)
                    Text("播放介面與側邊選單會退至影片畫面後方，避免遮擋視線")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
        }
        .padding(18)
        .frame(width: 310)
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
