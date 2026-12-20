import SwiftUI

struct NetworkBrowserView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    let onSwitchToPlayerTab: () -> Void

    @State private var discovery = LanServerDiscovery()
    @State private var servers: [NetworkServer] = NetworkServerStore.load()
    @State private var activeServer: NetworkServer?
    @State private var currentPath: String = ""
    @State private var entries: [RemoteFileItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasRestoredLastLocation = false

    @State private var showServerSheet = false
    @State private var editingServer: NetworkServer?
    @State private var isNewServer = true

    var body: some View {
        VStack(spacing: 16) {
            // Top bar
            HStack(spacing: 12) {
                if activeServer != nil {
                    Button {
                        if currentPath.isEmpty {
                            activeServer = nil
                            entries = []
                            errorMessage = nil
                            LastNetworkLocationStore.clear()
                        } else {
                            let comps = currentPath.split(separator: "/").dropLast()
                            currentPath = comps.joined(separator: "/")
                            if let srv = activeServer {
                                LastNetworkLocationStore.save(serverId: srv.id, remotePath: currentPath)
                            }
                            Task { await loadCurrentDirectory() }
                        }
                    } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(activeServer?.name ?? "區域網路串流（SMB / WebDAV）")
                        .font(.title2.bold())
                        .lineLimit(1)
                    if let srv = activeServer {
                        Text(currentPath.isEmpty ? srv.displayAddress : "/\(currentPath)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if activeServer == nil {
                    Button {
                        discovery.startScan()
                    } label: {
                        if discovery.isScanning {
                            Label("搜尋中…", systemImage: "dot.radiowaves.left.and.right")
                        } else {
                            Label("搜尋區網", systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(discovery.isScanning)

                    Button {
                        editingServer = nil
                        isNewServer = true
                        showServerSheet = true
                    } label: {
                        Label("新增伺服器", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                } else if let srv = activeServer {
                    // Star button for the currently opened folder / disk
                    if !currentPath.isEmpty {
                        let isStarred = viewModel.isFavoriteFolder(serverId: srv.id, remotePath: currentPath)
                        let folderName = currentPath.split(separator: "/").last.map(String.init) ?? srv.name
                        let isDisk = srv.protocol == .smb && srv.shareName.isEmpty && !currentPath.contains("/")
                        Button {
                            viewModel.toggleFavoriteFolder(
                                server: srv,
                                remotePath: currentPath,
                                displayName: folderName,
                                isDiskShare: isDisk
                            )
                        } label: {
                            Label(isStarred ? "已收藏" : "加入最愛", systemImage: isStarred ? "star.fill" : "star")
                                .foregroundStyle(isStarred ? .yellow : .primary)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button {
                        Task { await loadCurrentDirectory() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let srv = activeServer {
                remoteDirectoryContent(server: srv)
            } else {
                serverListContent
            }
        }
        .padding(24)
        .onAppear {
            servers = NetworkServerStore.load()
            if handlePendingFavoriteIfNeeded() {
                return
            }
            if !hasRestoredLastLocation, activeServer == nil {
                hasRestoredLastLocation = true
                if let last = LastNetworkLocationStore.load(),
                   let srv = servers.first(where: { $0.id == last.serverId }) {
                    discovery.stopScan()
                    activeServer = srv
                    currentPath = last.remotePath
                    Task { await loadCurrentDirectory() }
                    return
                }
            }
            if activeServer == nil && discovery.discovered.isEmpty {
                discovery.startScan()
            }
        }
        .onChange(of: viewModel.pendingFavoriteNavigation) { _, _ in
            _ = handlePendingFavoriteIfNeeded()
        }
        .onDisappear {
            discovery.stopScan()
        }
        .sheet(isPresented: $showServerSheet) {
            ServerEditorSheet(
                initial: editingServer,
                isNew: isNewServer,
                onSave: { saved in
                    servers = NetworkServerStore.upsert(saved)
                    showServerSheet = false
                },
                onCancel: { showServerSheet = false }
            )
        }
    }

    private var serverListContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Auto-discovered LAN devices
                if discovery.isScanning || !discovery.discovered.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("區網自動探索（點選快速新增）")
                                .font(.headline)
                                .foregroundStyle(.blue)
                            if discovery.isScanning {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.leading, 4)
                            } else {
                                Text("找到 \(discovery.discovered.count) 台裝置")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !discovery.discovered.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(discovery.discovered) { found in
                                        Button {
                                            editingServer = NetworkServer(
                                                name: found.name,
                                                protocol: found.protocol,
                                                host: found.host,
                                                port: found.port,
                                                basePath: found.basePath,
                                                useHttps: found.useHttps
                                            )
                                            isNewServer = true
                                            showServerSheet = true
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: found.protocol == .smb ? "server.rack" : "cloud")
                                                    .foregroundStyle(.blue)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(found.name)
                                                        .font(.subheadline.weight(.semibold))
                                                        .lineLimit(1)
                                                    Text("\(found.protocol.rawValue) · \(found.host):\(found.port)")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                Image(systemName: "plus.circle.fill")
                                                    .foregroundStyle(.blue)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }

                // Saved servers
                Text("已儲存的伺服器")
                    .font(.headline)

                if servers.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("尚未儲存任何伺服器")
                            .font(.headline)
                        Text("點選上方自動探索到的區網 NAS／電腦，或按右上角「新增伺服器」。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14)], spacing: 14) {
                        ForEach(servers) { server in
                            HStack(spacing: 12) {
                                Image(systemName: server.protocol == .smb ? "server.rack" : "cloud")
                                    .font(.title2)
                                    .foregroundStyle(.blue)
                                    .frame(width: 40)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(server.name)
                                            .font(.headline)
                                            .lineLimit(1)
                                        Text(server.protocol.rawValue)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.blue.opacity(0.2), in: Capsule())
                                    }
                                    Text(server.displayAddress)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()

                                Button {
                                    editingServer = server
                                    isNewServer = false
                                    showServerSheet = true
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.borderless)

                                Button(role: .destructive) {
                                    servers = NetworkServerStore.delete(id: server.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(16)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                            .contentShape(RoundedRectangle(cornerRadius: 16))
                            .onTapGesture {
                                discovery.stopScan()
                                activeServer = server
                                currentPath = server.protocol == .smb
                                    ? server.basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                    : ""
                                LastNetworkLocationStore.save(serverId: server.id, remotePath: currentPath)
                                Task { await loadCurrentDirectory() }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func remoteDirectoryContent(server: NetworkServer) -> some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在連線至 \(server.name)…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = errorMessage {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("連線失敗")
                    .font(.headline)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重試") {
                    Task { await loadCurrentDirectory() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty {
            Text("此資料夾內沒有子目錄或影片檔案")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                    ForEach(entries) { entry in
                        let isDiskShare = entry.isDirectory && server.protocol == .smb && server.shareName.isEmpty && currentPath.isEmpty
                        let isStarred = entry.isDirectory && viewModel.isFavoriteFolder(serverId: server.id, remotePath: entry.path)

                        ZStack(alignment: .trailing) {
                            Button {
                                if entry.isDirectory {
                                    currentPath = entry.path
                                    LastNetworkLocationStore.save(serverId: server.id, remotePath: currentPath)
                                    Task { await loadCurrentDirectory() }
                                } else {
                                    Task {
                                        isLoading = true
                                        do {
                                            try await viewModel.loadNetworkFile(
                                                server: server,
                                                remotePath: entry.path,
                                                fileName: entry.name
                                            )
                                            onSwitchToPlayerTab()
                                        } catch {
                                            errorMessage = error.localizedDescription
                                        }
                                        isLoading = false
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    if entry.isDirectory {
                                        Image(systemName: isDiskShare ? "externaldrive.fill" : "folder.fill")
                                            .font(.title2)
                                            .foregroundStyle(isDiskShare ? .cyan : .yellow)
                                            .frame(width: 34)
                                    } else {
                                        RemoteVideoThumbnailView(
                                            server: server,
                                            remotePath: entry.path,
                                            fileName: entry.name
                                        )
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.name)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if !entry.isDirectory, entry.sizeBytes > 0 {
                                            Text(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        } else if isDiskShare {
                                            Text("共享磁碟")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: entry.isDirectory ? 38 : 0)
                                }
                                .padding(entry.isDirectory ? 14 : 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)

                            if entry.isDirectory {
                                Button {
                                    viewModel.toggleFavoriteFolder(
                                        server: server,
                                        remotePath: entry.path,
                                        displayName: entry.name,
                                        isDiskShare: isDiskShare
                                    )
                                } label: {
                                    Image(systemName: isStarred ? "star.fill" : "star")
                                        .font(.title3)
                                        .foregroundStyle(isStarred ? .yellow : .secondary)
                                        .padding(10)
                                }
                                .buttonStyle(.borderless)
                                .padding(.trailing, 4)
                            }
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private func handlePendingFavoriteIfNeeded() -> Bool {
        guard let fav = viewModel.pendingFavoriteNavigation else { return false }
        viewModel.pendingFavoriteNavigation = nil
        servers = NetworkServerStore.load()
        guard let srv = servers.first(where: { $0.id == fav.serverId }) else {
            errorMessage = "找不到此最愛對應的伺服器「\(fav.serverName)」（可能已被刪除）。"
            return false
        }
        discovery.stopScan()
        hasRestoredLastLocation = true
        activeServer = srv
        currentPath = fav.remotePath
        LastNetworkLocationStore.save(serverId: srv.id, remotePath: currentPath)
        Task { await loadCurrentDirectory() }
        return true
    }

    private func loadCurrentDirectory() async {
        guard let srv = activeServer else { return }
        isLoading = true
        errorMessage = nil
        do {
            switch srv.protocol {
            case .smb:
                entries = try await SmbService.listDirectory(server: srv, remotePath: currentPath)
            case .webdav:
                entries = try await WebDavService.listDirectory(server: srv, remotePath: currentPath)
            }
            // Start detached background thumbnail caching so uncached videos keep loading even while playing a movie
            VideoThumbnailCache.shared.preloadFolder(server: srv, entries: entries)
        } catch {
            entries = []
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private struct ServerEditorSheet: View {
    let initial: NetworkServer?
    let isNew: Bool
    let onSave: (NetworkServer) -> Void
    let onCancel: () -> Void

    @State private var proto: NetworkProtocol
    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var shareName: String
    @State private var basePath: String
    @State private var useHttps: Bool
    @State private var username: String
    @State private var password: String

    init(
        initial: NetworkServer?,
        isNew: Bool,
        onSave: @escaping (NetworkServer) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initial = initial
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
        let p = initial?.protocol ?? .smb
        _proto = State(initialValue: p)
        _name = State(initialValue: initial?.name ?? "")
        _host = State(initialValue: initial?.host ?? "")
        _portText = State(initialValue: String(initial?.port ?? (p == .smb ? 445 : 80)))
        _shareName = State(initialValue: initial?.shareName ?? "")
        _basePath = State(initialValue: initial?.basePath ?? "")
        _useHttps = State(initialValue: initial?.useHttps ?? false)
        _username = State(initialValue: initial?.username ?? "")
        _password = State(initialValue: initial?.password ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("協定", selection: $proto) {
                    ForEach(NetworkProtocol.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: proto) { _, newVal in
                    if isNew {
                        portText = newVal == .smb ? "445" : (useHttps ? "443" : "80")
                    }
                }

                TextField("顯示名稱（選填）", text: $name)
                TextField("主機 IP 或網域（例如 192.168.1.100）", text: $host)
                    .autocorrectionDisabled()
                TextField("連接埠", text: $portText)

                if proto == .smb {
                    TextField("共用資料夾名稱（留空將自動列出全部）", text: $shareName)
                        .autocorrectionDisabled()
                    TextField("子路徑（選填）", text: $basePath)
                        .autocorrectionDisabled()
                } else {
                    Toggle("使用 HTTPS 加密連線", isOn: $useHttps)
                        .onChange(of: useHttps) { _, checked in
                            if portText == "80" && checked { portText = "443" }
                            if portText == "443" && !checked { portText = "80" }
                        }
                    TextField("WebDAV 路徑（例如 /dav）", text: $basePath)
                        .autocorrectionDisabled()
                }

                TextField("帳號（訪客可留空）", text: $username)
                    .autocorrectionDisabled()
                SecureField("密碼", text: $password)
            }
            .navigationTitle(isNew ? "新增網路伺服器" : "編輯伺服器")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                        let defaultPort = proto == .smb ? 445 : (useHttps ? 443 : 80)
                        let server = NetworkServer(
                            id: isNew ? UUID().uuidString : (initial?.id ?? UUID().uuidString),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanHost : name.trimmingCharacters(in: .whitespacesAndNewlines),
                            protocol: proto,
                            host: cleanHost,
                            port: Int(portText) ?? defaultPort,
                            shareName: shareName.trimmingCharacters(in: .whitespacesAndNewlines),
                            basePath: basePath.trimmingCharacters(in: .whitespacesAndNewlines),
                            useHttps: useHttps,
                            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                            password: password
                        )
                        onSave(server)
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(width: 520, height: 560)
    }
}

/// 16:9 cached static preview thumbnail for remote SMB / WebDAV video files.
/// Immediately displays from RAM/disk cache if available, otherwise extracts a single keyframe in the background.
private struct RemoteVideoThumbnailView: View {
    let server: NetworkServer
    let remotePath: String
    let fileName: String

    @State private var image: UIImage?
    @State private var isLoading = false

    private var cacheKey: String {
        VideoThumbnailCache.mediaKey(serverId: server.id, remotePath: remotePath)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.black.opacity(0.35))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if isLoading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.blue.opacity(0.85))
            }
        }
        .frame(width: 112, height: 63)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(.white.opacity(0.12), lineWidth: 0.75)
        )
        .task(id: cacheKey) {
            if let cached = VideoThumbnailCache.shared.cachedImage(for: cacheKey) {
                image = cached
                return
            }
            isLoading = true
            let fetched = await VideoThumbnailCache.shared.thumbnail(
                forNetworkServer: server,
                remotePath: remotePath,
                fileName: fileName
            )
            isLoading = false
            if !Task.isCancelled, let fetched {
                image = fetched
            }
        }
    }
}
