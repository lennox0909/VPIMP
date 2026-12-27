import SwiftUI
import UIKit

/// Settings tab featuring App Debug Logging controls (Log Level, File Logging, Share/Export, and Live Log Viewer).
struct SettingsView: View {
    @Bindable var viewModel: SpatialPlayerViewModel
    @State private var logger = AppLogger.shared
    @State private var showLogViewer = false
    @State private var showClearConfirm = false
    @State private var logFileSizeText: String = "0 KB"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("設定")
                            .font(.title2.bold())
                        Text("管理 App 除錯日誌與系統資訊")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                // Debug Logging Group (matching native visionOS settings card style)
                VStack(alignment: .leading, spacing: 10) {
                    Text("App 除錯日誌")
                        .font(.headline)
                        .padding(.leading, 4)

                    VStack(spacing: 0) {
                        // Row 1: Log Level picker
                        HStack(spacing: 12) {
                            Image(systemName: "cylinder.split.1x2")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .frame(width: 28)
                            Text("Log 等級")
                                .font(.body)
                            Spacer()
                            Menu {
                                ForEach(AppLogLevel.allCases) { level in
                                    Button {
                                        logger.logLevel = level
                                    } label: {
                                        if logger.logLevel == level {
                                            Label(level.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(level.displayName)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(logger.logLevel.displayName)
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)

                        Divider()
                            .padding(.leading, 58)

                        // Row 2: Record Logs to File + Export/Share
                        HStack(spacing: 12) {
                            Spacer()
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("記錄日誌")
                                    .font(.body)
                                Text("\(logger.currentLogFileURL.lastPathComponent) · \(logFileSizeText)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()

                            if FileManager.default.fileExists(atPath: logger.currentLogFileURL.path) {
                                ShareLink(item: logger.currentLogFileURL) {
                                    Text("匯出日誌檔")
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }

                            Toggle("", isOn: Binding(
                                get: { logger.isFileLoggingEnabled },
                                set: {
                                    logger.isFileLoggingEnabled = $0
                                    refreshLogFileSize()
                                }
                            ))
                            .labelsHidden()
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                    }
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))

                    // Row 3: Open In-App Log Viewer
                    Button {
                        showLogViewer = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "apple.terminal")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("打開日誌查看器")
                                    .font(.body)
                                Text("即時檢視 libmpv、SMB 串流、字幕與播放事件（共 \(logger.entries.count) 筆）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.right")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(.white.opacity(0.10), in: Capsule())
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }

                // Quick Actions & App Info
                VStack(alignment: .leading, spacing: 10) {
                    Text("管理與資訊")
                        .font(.headline)
                        .padding(.leading, 4)

                    HStack(spacing: 14) {
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Label("清除目前日誌", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Text("IINA-Leno · visionOS 4K AI 3D")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            .padding(24)
        }
        .onAppear {
            refreshLogFileSize()
        }
        .sheet(isPresented: $showLogViewer) {
            LogViewerSheet(logger: logger)
        }
        .confirmationDialog("確定要清除所有記憶體與磁碟日誌嗎？", isPresented: $showClearConfirm) {
            Button("清除日誌", role: .destructive) {
                logger.clearLogs()
                refreshLogFileSize()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func refreshLogFileSize() {
        let bytes = logger.logFileSizeBytes()
        logFileSizeText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Live in-app debug log viewer with level filtering, keyword search, copy-all, and auto-scroll.
private struct LogViewerSheet: View {
    let logger: AppLogger
    @Environment(\.dismiss) private var dismiss

    @State private var filterLevel: AppLogLevel = .verbose
    @State private var searchText: String = ""
    @State private var autoScroll: Bool = true
    @State private var copiedToast: Bool = false

    private var filteredEntries: [AppLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return logger.entries.filter { entry in
            guard entry.level >= filterLevel else { return false }
            if query.isEmpty { return true }
            return entry.message.lowercased().contains(query)
                || entry.category.lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TextField("搜尋關鍵字（例如 SMB、mpv、sub、error）", text: $searchText)
                        .textFieldStyle(.roundedBorder)

                    Picker("篩選", selection: $filterLevel) {
                        ForEach(AppLogLevel.allCases) { lvl in
                            Text(lvl.displayName).tag(lvl)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)

                    Toggle("自動捲動", isOn: $autoScroll)
                        .toggleStyle(.button)
                        .controlSize(.small)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(filteredEntries) { entry in
                                Text(entry.formattedLine)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(color(for: entry.level))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(entry.id)
                            }
                        }
                        .padding(12)
                    }
                    .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
                    .onChange(of: logger.entries.last?.id) { _, lastId in
                        if autoScroll, let lastId {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }
            .padding(20)
            .navigationTitle("除錯日誌查看器（\(filteredEntries.count) 筆）")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = logger.exportAllText()
                        copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedToast = false
                        }
                    } label: {
                        Label(copiedToast ? "已複製" : "複製全部", systemImage: copiedToast ? "checkmark" : "doc.on.doc")
                    }

                    if FileManager.default.fileExists(atPath: logger.currentLogFileURL.path) {
                        ShareLink(item: logger.currentLogFileURL) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button(role: .destructive) {
                        logger.clearLogs()
                    } label: {
                        Label("清除", systemImage: "trash")
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .frame(width: 820, height: 580)
    }

    private func color(for level: AppLogLevel) -> Color {
        switch level {
        case .verbose: return .secondary
        case .debug: return .primary
        case .warning: return .orange
        case .error: return .red
        }
    }
}
