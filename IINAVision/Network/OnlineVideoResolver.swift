import Foundation

/// Resolved playable media stream extracted from a YouTube, Vimeo, or general webpage URL.
struct ResolvedOnlineVideo: Sendable {
    let videoURL: URL
    let audioURL: URL?
    let title: String
    let httpHeaders: [String: String]
}

enum OnlineVideoResolveError: LocalizedError {
    case unsupportedOrUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedOrUnavailable(let msg): return msg
        }
    }
}

/// Native visionOS online video URL resolver (no Python/yt-dlp dependency required).
/// Supports:
/// - YouTube (`youtube.com/watch?v=`, `youtu.be/`, `youtube.com/shorts/`, `youtube.com/live/`) via InnerTube multi-client API (up to 4K HLS / adaptive video+audio)
/// - Vimeo (`vimeo.com/<id>`) via player config API
/// - Direct media links (`.mp4`, `.mkv`, `.m3u8`, `.mpd`, `.mov`, `.webm`, `.ts`, etc.)
/// - Generic video webpages (`og:video`, `<video>`, embedded `.m3u8`/`.mp4`)
enum OnlineVideoResolver {

    private static let directMediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "ts", "m2ts", "avi", "wmv", "asf", "flv", "m3u8", "mpd", "ogg", "mp3", "flac", "aac"
    ]

    static func isYouTubeURL(_ url: URL) -> Bool {
        extractYouTubeVideoID(from: url) != nil
    }

    static func resolve(url: URL, maxHeight: Int = 2160) async throws -> ResolvedOnlineVideo {
        let ext = url.pathExtension.lowercased()
        if directMediaExtensions.contains(ext) {
            return ResolvedOnlineVideo(
                videoURL: url,
                audioURL: nil,
                title: url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent,
                httpHeaders: [:]
            )
        }

        if let videoID = extractYouTubeVideoID(from: url) {
            AppLogger.shared.log(.debug, category: "YouTube", "開始解析 YouTube 影片 ID：\(videoID)")
            return try await resolveYouTube(videoID: videoID, maxHeight: maxHeight)
        }

        if let vimeoID = extractVimeoID(from: url) {
            AppLogger.shared.log(.debug, category: "OnlineVideo", "開始解析 Vimeo 影片 ID：\(vimeoID)")
            return try await resolveVimeo(videoID: vimeoID)
        }

        // Try lightweight webpage HTML media extraction; if none found, fall back to direct URL for libmpv
        if let extracted = await resolveGenericWebpage(url: url) {
            return extracted
        }

        return ResolvedOnlineVideo(
            videoURL: url,
            audioURL: nil,
            title: url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent,
            httpHeaders: [:]
        )
    }

    // MARK: - YouTube InnerTube Multi-Client Resolver

    static func extractYouTubeVideoID(from url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)

        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            let id = url.pathComponents.dropFirst().first ?? ""
            return isValidYouTubeID(id) ? id : nil
        }

        guard host.contains("youtube.com") || host.contains("youtube-nocookie.com") else {
            return nil
        }

        if let v = comps?.queryItems?.first(where: { $0.name == "v" })?.value, isValidYouTubeID(v) {
            return v
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count >= 2 {
            let first = parts[0].lowercased()
            if (first == "shorts" || first == "embed" || first == "live" || first == "v"),
               isValidYouTubeID(parts[1]) {
                return parts[1]
            }
        }
        return nil
    }

    private static func isValidYouTubeID(_ s: String) -> Bool {
        s.count == 11 && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private struct InnerTubeClientSpec {
        let name: String
        let clientName: String
        let clientVersion: String
        let userAgent: String
        let deviceMake: String?
        let deviceModel: String?
        let osName: String?
        let osVersion: String?
        let androidSdkVersion: Int?
    }

    private static let youtubeClients: [InnerTubeClientSpec] = [
        // 1. iOS client: returns native HLS manifest (up to 4K HDR with audio) + direct MP4
        InnerTubeClientSpec(
            name: "IOS",
            clientName: "IOS",
            clientVersion: "20.10.4",
            userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
            deviceMake: "Apple",
            deviceModel: "iPhone16,2",
            osName: "iOS",
            osVersion: "18.3.2.22D82",
            androidSdkVersion: nil
        ),
        // 2. Android VR client: returns direct high-res adaptive 4K/1080p video + audio URLs without PO token
        InnerTubeClientSpec(
            name: "ANDROID_VR",
            clientName: "ANDROID_VR",
            clientVersion: "1.61.48",
            userAgent: "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
            deviceMake: "Oculus",
            deviceModel: "Quest 3",
            osName: "Android",
            osVersion: "12L",
            androidSdkVersion: 32
        ),
        // 3. Android mobile fallback
        InnerTubeClientSpec(
            name: "ANDROID",
            clientName: "ANDROID",
            clientVersion: "20.10.38",
            userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
            deviceMake: nil,
            deviceModel: nil,
            osName: "Android",
            osVersion: "14",
            androidSdkVersion: 34
        ),
        // 4. TV Embedded fallback
        InnerTubeClientSpec(
            name: "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
            clientName: "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
            clientVersion: "2.0",
            userAgent: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
            deviceMake: nil,
            deviceModel: nil,
            osName: nil,
            osVersion: nil,
            androidSdkVersion: nil
        )
    ]

    private static func resolveYouTube(videoID: String, maxHeight: Int) async throws -> ResolvedOnlineVideo {
        var lastReason = "無法取得 YouTube 串流網址"

        for spec in youtubeClients {
            do {
                if let resolved = try await queryInnerTube(videoID: videoID, client: spec, maxHeight: maxHeight) {
                    AppLogger.shared.log(.debug, category: "YouTube", "成功透過 \(spec.name) 解析：\(resolved.title)")
                    return resolved
                }
            } catch {
                lastReason = error.localizedDescription
                AppLogger.shared.log(.warning, category: "YouTube", "\(spec.name) 解析失敗：\(lastReason)")
            }
        }

        throw OnlineVideoResolveError.unsupportedOrUnavailable("YouTube 解析失敗：\(lastReason)")
    }

    private static func queryInnerTube(
        videoID: String,
        client: InnerTubeClientSpec,
        maxHeight: Int
    ) async throws -> ResolvedOnlineVideo? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }

        var clientDict: [String: Any] = [
            "clientName": client.clientName,
            "clientVersion": client.clientVersion,
            "hl": "zh-TW",
            "gl": "TW"
        ]
        if let make = client.deviceMake { clientDict["deviceMake"] = make }
        if let model = client.deviceModel { clientDict["deviceModel"] = model }
        if let osName = client.osName { clientDict["osName"] = osName }
        if let osVer = client.osVersion { clientDict["osVersion"] = osVer }
        if let sdk = client.androidSdkVersion { clientDict["androidSdkVersion"] = sdk }

        let bodyDict: [String: Any] = [
            "videoId": videoID,
            "context": [
                "client": clientDict
            ],
            "contentCheckOk": true,
            "racyCheckOk": true
        ]

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyDict)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OnlineVideoResolveError.unsupportedOrUnavailable("HTTP \(http.statusCode)")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let playability = root["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String ?? ""
        if status != "OK" {
            let reason = playability?["reason"] as? String ?? "影片受限或需登入（\(status)）"
            throw OnlineVideoResolveError.unsupportedOrUnavailable(reason)
        }

        let details = root["videoDetails"] as? [String: Any]
        let title = (details?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = (title?.isEmpty == false) ? title! : "YouTube (\(videoID))"

        guard let streamingData = root["streamingData"] as? [String: Any] else {
            return nil
        }

        let headers = ["User-Agent": client.userAgent]

        // Prefer adaptive high-resolution video + separate best audio (gives true 4K / 1440p / 1080p!)
        let adaptiveFormats = streamingData["adaptiveFormats"] as? [[String: Any]] ?? []
        let bestVideo = pickBestAdaptiveVideo(from: adaptiveFormats, maxHeight: maxHeight)
        let bestAudio = pickBestAdaptiveAudio(from: adaptiveFormats)

        if let vURL = bestVideo?.url, let aURL = bestAudio?.url {
            AppLogger.shared.log(.debug, category: "YouTube", "選取自適應串流：\(bestVideo?.height ?? 0)p + 獨立音軌")
            return ResolvedOnlineVideo(videoURL: vURL, audioURL: aURL, title: displayTitle, httpHeaders: headers)
        }

        // Next: Native HLS manifest (contains full audio + adaptive video up to 4K HDR, ideal for live & iOS client)
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            AppLogger.shared.log(.debug, category: "YouTube", "選取 HLS 串流清單")
            return ResolvedOnlineVideo(videoURL: hlsURL, audioURL: nil, title: displayTitle, httpHeaders: headers)
        }

        // Fallback: Progressive muxed MP4 stream (usually 720p/360p)
        let progressiveFormats = streamingData["formats"] as? [[String: Any]] ?? []
        if let prog = pickBestProgressive(from: progressiveFormats) {
            AppLogger.shared.log(.debug, category: "YouTube", "選取合併串流：\(prog.height)p")
            return ResolvedOnlineVideo(videoURL: prog.url, audioURL: nil, title: displayTitle, httpHeaders: headers)
        }

        return nil
    }

    private static func pickBestAdaptiveVideo(
        from formats: [[String: Any]],
        maxHeight: Int
    ) -> (url: URL, height: Int)? {
        var candidates: [(url: URL, height: Int, bitrate: Int, isPreferredCodec: Bool)] = []
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr),
                  let mime = (f["mimeType"] as? String)?.lowercased(),
                  mime.hasPrefix("video/") else { continue }
            let height = f["height"] as? Int ?? 0
            guard height > 0 else { continue }
            let bitrate = f["bitrate"] as? Int ?? 0
            // Prefer H.264 / VP9 / AV1 MP4/WebM streams supported cleanly by VideoToolbox & dav1d
            let preferred = mime.contains("mp4") || mime.contains("avc1") || mime.contains("vp9")
            candidates.append((url, height, bitrate, preferred))
        }
        guard !candidates.isEmpty else { return nil }

        let withinCap = candidates.filter { $0.height <= maxHeight }
        let pool = withinCap.isEmpty ? candidates : withinCap
        let sorted = pool.sorted { a, b in
            if a.height != b.height { return a.height > b.height }
            if a.isPreferredCodec != b.isPreferredCodec { return a.isPreferredCodec && !b.isPreferredCodec }
            return a.bitrate > b.bitrate
        }
        return sorted.first.map { ($0.url, $0.height) }
    }

    private static func pickBestAdaptiveAudio(from formats: [[String: Any]]) -> (url: URL, bitrate: Int)? {
        var candidates: [(url: URL, bitrate: Int, isM4A: Bool)] = []
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr),
                  let mime = (f["mimeType"] as? String)?.lowercased(),
                  mime.hasPrefix("audio/") else { continue }
            let bitrate = f["bitrate"] as? Int ?? 0
            let isM4A = mime.contains("mp4") || mime.contains("mp4a")
            candidates.append((url, bitrate, isM4A))
        }
        let sorted = candidates.sorted { a, b in
            if a.isM4A != b.isM4A { return a.isM4A && !b.isM4A }
            return a.bitrate > b.bitrate
        }
        return sorted.first.map { ($0.url, $0.bitrate) }
    }

    private static func pickBestProgressive(from formats: [[String: Any]]) -> (url: URL, height: Int)? {
        var candidates: [(url: URL, height: Int, bitrate: Int)] = []
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr) else { continue }
            let height = f["height"] as? Int ?? 0
            let bitrate = f["bitrate"] as? Int ?? 0
            candidates.append((url, height, bitrate))
        }
        return candidates.sorted { a, b in
            if a.height != b.height { return a.height > b.height }
            return a.bitrate > b.bitrate
        }.first.map { ($0.url, $0.height) }
    }

    // MARK: - Vimeo Resolver

    private static func extractVimeoID(from url: URL) -> String? {
        guard let host = url.host?.lowercased(), host.contains("vimeo.com") else { return nil }
        let numeric = url.pathComponents.reversed().first { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        return numeric
    }

    private static func resolveVimeo(videoID: String) async throws -> ResolvedOnlineVideo {
        guard let configURL = URL(string: "https://player.vimeo.com/video/\(videoID)/config") else {
            throw OnlineVideoResolveError.unsupportedOrUnavailable("無效的 Vimeo 網址")
        }
        var req = URLRequest(url: configURL)
        req.timeoutInterval = 10
        req.setValue("https://vimeo.com/", forHTTPHeaderField: "Referer")
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OnlineVideoResolveError.unsupportedOrUnavailable("無法解析 Vimeo 設定")
        }
        let video = root["video"] as? [String: Any]
        let title = (video?["title"] as? String) ?? "Vimeo (\(videoID))"
        let request = root["request"] as? [String: Any]
        let files = request?["files"] as? [String: Any]

        // Prefer HLS CDN
        if let hls = files?["hls"] as? [String: Any],
           let cdns = hls["cdns"] as? [String: [String: Any]],
           let firstCDN = cdns.values.first,
           let urlStr = firstCDN["url"] as? String,
           let streamURL = URL(string: urlStr) {
            return ResolvedOnlineVideo(videoURL: streamURL, audioURL: nil, title: title, httpHeaders: [:])
        }

        // Fallback progressive MP4
        if let prog = files?["progressive"] as? [[String: Any]] {
            let best = prog.sorted { ($0["height"] as? Int ?? 0) > ($1["height"] as? Int ?? 0) }.first
            if let urlStr = best?["url"] as? String, let mp4URL = URL(string: urlStr) {
                return ResolvedOnlineVideo(videoURL: mp4URL, audioURL: nil, title: title, httpHeaders: [:])
            }
        }
        throw OnlineVideoResolveError.unsupportedOrUnavailable("找不到可播放的 Vimeo 串流")
    }

    // MARK: - Generic HTML5 / OpenGraph Video Page Resolver

    private static func resolveGenericWebpage(url: URL) async -> ResolvedOnlineVideo? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              http.statusCode < 400 else {
            return nil
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        // If the server already returned a direct video/audio/playlist MIME type, play directly
        if contentType.hasPrefix("video/") || contentType.hasPrefix("audio/") || contentType.contains("mpegurl") || contentType.contains("dash+xml") {
            return nil
        }
        guard contentType.contains("html"),
              let html = String(data: data.prefix(512 * 1024), encoding: .utf8) else {
            return nil
        }

        let pageTitle = firstRegexMatch(in: html, pattern: #"<title[^>]*>([^<]+)</title>"#)
            ?? url.host ?? url.absoluteString

        let patterns = [
            #"<meta[^>]+property=["']og:video:secure_url["'][^>]+content=["'](https?://[^"']+)["']"#,
            #"<meta[^>]+property=["']og:video["'][^>]+content=["'](https?://[^"']+)["']"#,
            #"https?://[^\s"'<>\\]+\.m3u8(?:\?[^\s"'<>\\]*)?"#,
            #"https?://[^\s"'<>\\]+\.mp4(?:\?[^\s"'<>\\]*)?"#
        ]

        for pattern in patterns {
            if let raw = firstRegexMatch(in: html, pattern: pattern)?
                .replacingOccurrences(of: "&amp;", with: "&"),
               let resolvedURL = URL(string: raw) {
                return ResolvedOnlineVideo(
                    videoURL: resolvedURL,
                    audioURL: nil,
                    title: pageTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                    httpHeaders: ["Referer": url.absoluteString]
                )
            }
        }
        return nil
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        let targetIdx = match.numberOfRanges > 1 ? 1 : 0
        guard let swiftRange = Range(match.range(at: targetIdx), in: text) else { return nil }
        return String(text[swiftRange])
    }
}
