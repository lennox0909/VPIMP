import SwiftUI

struct WatchHistoryView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    let onSwitchToPlayerTab: () -> Void

    @State private var showClearConfirm = false
    @State private var resumeError: String?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("觀看紀錄")
                        .font(.title2.bold())
                    Text("本機、NAS 與串流影片的播放進度及 AI 3D 空間設定都會自動記憶")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !viewModel.historyItems.isEmpty {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清除全部", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let err = resumeError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if viewModel.historyItems.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 46))
                        .foregroundStyle(.secondary)
                    Text("尚無觀看紀錄")
                        .font(.headline)
                    Text("播放任一部本機或 NAS 影片後，系統會自動記錄進度與所有 AI 3D / 巨幕設定。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                        ForEach(viewModel.historyItems) { item in
                            historyCard(item)
                        }
                    }
                }
            }
        }
        .padding(24)
        .confirmationDialog("確定要清除所有觀看紀錄與記憶設定嗎？", isPresented: $showClearConfirm) {
            Button("清除全部", role: .destructive) {
                viewModel.clearAllHistory()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func historyCard(_ item: WatchHistoryItem) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                resumeError = nil
                Task {
                    do {
                        try await viewModel.resumeHistoryItem(item)
                        onSwitchToPlayerTab()
                    } catch {
                        resumeError = error.localizedDescription
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        HistoryVideoThumbnailView(item: item)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                                .padding(.trailing, 28)
                            HStack(spacing: 8) {
                                Text(item.sourceLabel)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.blue.opacity(0.18), in: Capsule())
                                Text(item.updatedAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 0)
                    }

                    if item.durationSec > 0 {
                        ProgressView(value: item.progressFraction)
                        HStack {
                            Text(
                                item.isCompleted
                                    ? "已看完 · \(SpatialPlayerViewModel.formatTime(item.durationSec))"
                                    : "已觀看 \(SpatialPlayerViewModel.formatTime(item.positionSec)) / \(SpatialPlayerViewModel.formatTime(item.durationSec))"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }

                    let s = item.settings
                    let subTag: String? = {
                        if let title = s.subtitleTrackTitle, !title.isEmpty {
                            return "字幕：\(title)"
                        }
                        if s.subtitleTrackId == 0 {
                            return "字幕：關閉"
                        }
                        return nil
                    }()
                    let tags: [String] = [
                        s.viewingMode.rawValue,
                        s.aiSettings.isAIEnabled ? "AI 景深 \(Int(s.aiSettings.depthStrength * 100))%" : "2D 模式",
                        abs(s.playbackRate - 1.0) > 0.01 ? String(format: "%.2gx", s.playbackRate) : nil,
                        subTag
                    ].compactMap { $0 }

                    Text(tags.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)

            Button {
                viewModel.deleteHistoryItem(item)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .padding(8)
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
    }
}

/// 16:9 cached static preview thumbnail for Watch History cards (Local, SMB NAS, WebDAV, URL).
private struct HistoryVideoThumbnailView: View {
    let item: WatchHistoryItem
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.35))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: item.sourceType == .network ? "server.rack" : "film")
                    .font(.title3)
                    .foregroundStyle(item.sourceType == .network ? .green : .blue)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.white.opacity(0.12), lineWidth: 0.75)
        )
        .task(id: item.mediaKey) {
            if let cached = VideoThumbnailCache.shared.cachedImage(for: item.mediaKey) {
                image = cached
                return
            }
            let fetched = await VideoThumbnailCache.shared.thumbnail(forHistoryItem: item)
            if !Task.isCancelled, let fetched {
                image = fetched
            }
        }
    }
}
