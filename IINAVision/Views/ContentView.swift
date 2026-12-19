import SwiftUI
import UniformTypeIdentifiers

private enum VisionMainTab: Hashable {
    case player
    case network
    case history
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
    @State private var showURLSheet = false
    @State private var urlInputText = ""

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

            WatchHistoryView(viewModel: viewModel) {
                selectedTab = .player
            }
            .tabItem {
                Label("觀看紀錄", systemImage: "clock.arrow.circlepath")
            }
            .tag(VisionMainTab.history)
        }
        .onChange(of: viewModel.requestedImmersiveSync) { _, _ in
            Task { await syncDisplaySurface() }
        }
        .onChange(of: viewModel.aiSettings.useSystemEnvironment) { _, _ in
            Task { await syncDisplaySurface() }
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
        .sheet(isPresented: $showURLSheet) {
            VStack(spacing: 16) {
                Text("開啟網路串流（HTTP / WebDAV / HLS）")
                    .font(.headline)
                TextField("https://... 或 http://192.168.x.x/movie.mp4", text: $urlInputText)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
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
            .frame(width: 480)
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

            // Adaptive toggle row: only shows toggles relevant to the active screen mode
            HStack(spacing: 18) {
                Toggle("AI 2D → 3D", isOn: $viewModel.aiSettings.isAIEnabled.animation(.easeInOut(duration: 0.2)))
                if viewModel.viewingMode == .aiStereo3D {
                    Toggle("原生環境（月球／旋鈕）", isOn: $viewModel.aiSettings.useSystemEnvironment)
                }
                Toggle("暗房調光", isOn: $viewModel.aiSettings.dimSurroundings)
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

            Divider()

            // Quick screen size bar (works alongside native corner drag & two-hand pinch-to-zoom)
            HStack(spacing: 10) {
                Label("銀幕大小（也可用雙手捏合或拉動角落）", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                ForEach(
                    [("小", Float(960), Float(0.75)),
                     ("中", Float(1440), Float(1.05)),
                     ("大", Float(1920), Float(1.40)),
                     ("巨幕", Float(2560), Float(1.80))],
                    id: \.0
                ) { label, winWidth, curveScale in
                    Button(label) {
                        if viewModel.viewingMode == .aiStereo3D && viewModel.aiSettings.useSystemEnvironment {
                            viewModel.requestedWindowScalePreset = winWidth
                        } else {
                            viewModel.aiSettings.screenScale = curveScale
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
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

                if !viewModel.subtitleTracks.isEmpty {
                    Menu {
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
        // Curved IMAX & 180° Dome require ImmersiveSpace; Planar cinema can use Native Environment (Moon + Crown)
        if mode != .aiStereo3D {
            viewModel.aiSettings.useSystemEnvironment = false
        }
        viewModel.persistCurrentState()
        await syncDisplaySurface()
    }

    private func syncDisplaySurface() async {
        guard viewModel.currentURL != nil else { return }
        let wantNativeWindow = viewModel.aiSettings.useSystemEnvironment && viewModel.viewingMode == .aiStereo3D

        viewModel.isSwitchingDisplaySurface = true
        defer {
            Task { @MainActor in
                // Keep flag briefly so SwiftUI's async onDisappear of the old surface doesn't stop playback
                try? await Task.sleep(nanoseconds: 400_000_000)
                viewModel.isSwitchingDisplaySurface = false
            }
        }

        if wantNativeWindow {
            if viewModel.isImmersiveSpaceOpen {
                await dismissImmersiveSpace()
                viewModel.isImmersiveSpaceOpen = false
            }
            if !viewModel.isStereoWindowOpen {
                openWindow(id: IINAVisionApp.stereoWindowID)
            }
        } else {
            if viewModel.isStereoWindowOpen {
                dismissWindow(id: IINAVisionApp.stereoWindowID)
                viewModel.isStereoWindowOpen = false
            }
            if !viewModel.isImmersiveSpaceOpen {
                let result = await openImmersiveSpace(id: IINAVisionApp.immersiveSpaceID)
                if case .opened = result {
                    viewModel.isImmersiveSpaceOpen = true
                }
            }
        }
    }
}

/// Isolated timeline view so periodic playback time updates only re-render the slider,
/// never invalidating the parent ContentView or flickering open Audio/Subtitle/Speed menus.
private struct PlaybackTimelineBar: View {
    @Bindable var viewModel: SpatialPlayerViewModel

    var body: some View {
        HStack(spacing: 12) {
            Text(SpatialPlayerViewModel.formatTime(viewModel.currentTimeSec))
                .font(.caption.monospacedDigit())
            Slider(
                value: Binding(
                    get: { viewModel.currentTimeSec },
                    set: { viewModel.seek(to: $0) }
                ),
                in: 0...max(1.0, viewModel.durationSec)
            )
            Text(SpatialPlayerViewModel.formatTime(viewModel.durationSec))
                .font(.caption.monospacedDigit())
        }
    }
}
