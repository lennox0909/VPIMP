import Foundation
import Observation
import os

enum AppLogLevel: Int, CaseIterable, Identifiable, Codable, Comparable {
    case verbose = 0
    case debug = 1
    case warning = 2
    case error = 3

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .verbose: return "詳細"
        case .debug: return "除錯"
        case .warning: return "警告"
        case .error: return "錯誤"
        }
    }

    var shortTag: String {
        switch self {
        case .verbose: return "VERBOSE"
        case .debug: return "DEBUG"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }

    /// Corresponding `libmpv` `mpv_request_log_messages` minimum level.
    var mpvLogLevel: String {
        switch self {
        case .verbose: return "v"
        case .debug: return "info"
        case .warning: return "warn"
        case .error: return "error"
        }
    }

    static func < (lhs: AppLogLevel, rhs: AppLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct AppLogEntry: Identifiable, Sendable {
    let id: UInt64
    let timestamp: Date
    let level: AppLogLevel
    let category: String
    let message: String

    var formattedLine: String {
        let ts = Self.timeString(from: timestamp)
        return "[\(ts)] [\(level.shortTag)] [\(category)] \(message)"
    }

    private static let formatterLock = OSAllocatedUnfairLock(initialState: {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }())

    private static func timeString(from date: Date) -> String {
        formatterLock.withLock { $0.string(from: date) }
    }
}

/// Thread-safe, low-overhead in-app debug logger with configurable level, persistent `.log` file recording
/// in `Documents/Logs/`, and live in-app Log Viewer support.
@Observable
final class AppLogger: @unchecked Sendable {

    static let shared = AppLogger()

    private static let levelKey = "io.iina.vision.log.level.v1"
    private static let fileEnabledKey = "io.iina.vision.log.file_enabled.v1"
    private static let maxInMemoryEntries = 1500

    private struct CoreState {
        var level: AppLogLevel
        var fileLoggingEnabled: Bool
        var nextId: UInt64 = 1
        var pending: [AppLogEntry] = []
        var flushScheduled: Bool = false
    }

    private let coreLock: OSAllocatedUnfairLock<CoreState>
    private let fileQueue = DispatchQueue(label: "io.iina.vision.logger.file", qos: .utility)

    /// Main-actor observable entries displayed in `LogViewerSheet`.
    @MainActor
    private(set) var entries: [AppLogEntry] = []

    /// Callback invoked when `logLevel` changes so `MpvPlaybackEngine` updates `mpv_request_log_messages`.
    var onLogLevelChanged: ((AppLogLevel) -> Void)?

    var logLevel: AppLogLevel {
        get { coreLock.withLock { $0.level } }
        set {
            coreLock.withLock { $0.level = newValue }
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.levelKey)
            onLogLevelChanged?(newValue)
            log(.debug, category: "Logger", "Log 等級已變更為：\(newValue.displayName)")
        }
    }

    var isFileLoggingEnabled: Bool {
        get { coreLock.withLock { $0.fileLoggingEnabled } }
        set {
            coreLock.withLock { $0.fileLoggingEnabled = newValue }
            UserDefaults.standard.set(newValue, forKey: Self.fileEnabledKey)
            if newValue {
                ensureLogFileExists()
                log(.debug, category: "Logger", "已開啟檔案日誌記錄：\(currentLogFileURL.lastPathComponent)")
            }
        }
    }

    let logsDirectoryURL: URL
    let currentLogFileURL: URL

    private init() {
        let savedLevelRaw = UserDefaults.standard.object(forKey: Self.levelKey) as? Int
        let initialLevel = savedLevelRaw.flatMap(AppLogLevel.init(rawValue:)) ?? .debug
        let initialFileEnabled = UserDefaults.standard.object(forKey: Self.fileEnabledKey) as? Bool ?? true

        coreLock = OSAllocatedUnfairLock(initialState: CoreState(
            level: initialLevel,
            fileLoggingEnabled: initialFileEnabled
        ))

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logsDirectoryURL = dir

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let fileName = "IINA-Leno-\(df.string(from: Date())).log"
        self.currentLogFileURL = dir.appendingPathComponent(fileName)

        if initialFileEnabled {
            ensureLogFileExists()
        }
        log(.debug, category: "App", "IINA-Leno visionOS 日誌系統已啟動（等級：\(initialLevel.displayName)）")
    }

    func log(_ level: AppLogLevel, category: String, _ message: String) {
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        let (entry, shouldWriteFile, shouldScheduleFlush): (AppLogEntry?, Bool, Bool) = coreLock.withLock { s in
            guard level >= s.level else { return (nil, false, false) }
            let item = AppLogEntry(
                id: s.nextId,
                timestamp: Date(),
                level: level,
                category: category,
                message: clean
            )
            s.nextId &+= 1
            s.pending.append(item)
            if s.pending.count > Self.maxInMemoryEntries {
                s.pending.removeFirst(s.pending.count - Self.maxInMemoryEntries)
            }
            let schedule = !s.flushScheduled
            if schedule { s.flushScheduled = true }
            return (item, s.fileLoggingEnabled, schedule)
        }

        guard let entry else { return }

        if shouldWriteFile {
            let line = entry.formattedLine + "\n"
            let url = currentLogFileURL
            fileQueue.async {
                Self.appendLine(line, to: url)
            }
        }

        if shouldScheduleFlush {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.flushPendingToMainActor()
            }
        }
    }

    @MainActor
    private func flushPendingToMainActor() {
        let batch = coreLock.withLock { s -> [AppLogEntry] in
            s.flushScheduled = false
            let out = s.pending
            s.pending.removeAll(keepingCapacity: true)
            return out
        }
        guard !batch.isEmpty else { return }
        entries.append(contentsOf: batch)
        if entries.count > Self.maxInMemoryEntries {
            entries.removeFirst(entries.count - Self.maxInMemoryEntries)
        }
    }

    @MainActor
    func clearLogs() {
        coreLock.withLock { $0.pending.removeAll() }
        entries.removeAll()
        let url = currentLogFileURL
        fileQueue.async {
            try? Data().write(to: url, options: .atomic)
        }
        log(.debug, category: "Logger", "已清除日誌")
    }

    @MainActor
    func exportAllText() -> String {
        entries.map(\.formattedLine).joined(separator: "\n")
    }

    func logFileSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: currentLogFileURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func ensureLogFileExists() {
        let url = currentLogFileURL
        fileQueue.async {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: Data())
            }
        }
    }

    private static func appendLine(_ line: String, to url: URL) {
        guard let data = line.data(using: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: data)
            return
        }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        }
    }
}
