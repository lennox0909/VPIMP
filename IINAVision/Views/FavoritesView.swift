import SwiftUI

struct FavoritesView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    let onOpenNetworkFolder: (FavoriteFolder) -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("我的最愛")
                        .font(.title2.bold())
                    Text("在「網路串流」中點選磁碟或資料夾旁的星號，即可快速收藏並一鍵直達")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if viewModel.favoriteFolders.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "star")
                        .font(.system(size: 46))
                        .foregroundStyle(.yellow.opacity(0.8))
                    Text("尚未加入任何最愛資料夾或磁碟")
                        .font(.headline)
                    Text("前往左側「網路串流」瀏覽 NAS 資料夾或共享磁碟，點選項目右側的星號即可加入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 14)], spacing: 14) {
                        ForEach(viewModel.favoriteFolders) { item in
                            favoriteCard(item)
                        }
                    }
                }
            }
        }
        .padding(24)
    }

    private func favoriteCard(_ item: FavoriteFolder) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                onOpenNetworkFolder(item)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: item.isDiskShare ? "externaldrive.fill" : "folder.fill")
                        .font(.title)
                        .foregroundStyle(item.isDiskShare ? .cyan : .yellow)
                        .frame(width: 38)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.displayName)
                            .font(.headline)
                            .lineLimit(1)
                            .padding(.trailing, 32)

                        HStack(spacing: 6) {
                            Text("\(item.protocol.rawValue) · \(item.serverName)")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.blue.opacity(0.18), in: Capsule())
                            if item.isDiskShare {
                                Text("磁碟")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.cyan.opacity(0.18), in: Capsule())
                            }
                        }

                        Text(item.remotePath.isEmpty ? "/" : "/\(item.remotePath)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)

            Button {
                viewModel.removeFavoriteFolder(item)
            } label: {
                Image(systemName: "star.fill")
                    .font(.title3)
                    .foregroundStyle(.yellow)
                    .padding(10)
            }
            .buttonStyle(.borderless)
            .padding(4)
        }
    }
}
