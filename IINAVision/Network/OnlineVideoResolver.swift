import Foundation

struct OnlineVideoQuality: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let height: Int
    let fps: Int
    let url: URL
    let needsExternalAudio: Bool
}

struct OnlineAudioTrack: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let languageCode: String
    let isDefault: Bool
    let url: URL
}

struct OnlineCaptionTrack: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let languageCode: String
    let vttURL: URL
}

/// Resolved playable media stream extracted from a YouTube, Vimeo, or general webpage URL,
/// including all available resolutions, multi-language audio tracks, and closed captions.
struct ResolvedOnlineVideo: Sendable {
    let videoURL: URL
    let audioURL: URL?
    let title: String
    let httpHeaders: [String: String]
    let qualities: [OnlineVideoQuality]
    let selectedQualityId: String?
    let audioTracks: [OnlineAudioTrack]
    let selectedAudioId: String?
    let captionTracks: [OnlineCaptionTrack]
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
/// Supports YouTube (up to 4K adaptive video+audio, multi-language audio, WebVTT captions, HLS),
/// Vimeo, direct media links, and generic HTML5 video webpages.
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
                httpHeaders: [:],
                qualities: [],
                selectedQualityId: nil,
                audioTracks: [],
                selectedAudioId: nil,
                captionTracks: []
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

        if let extracted = await resolveGenericWebpage(url: url) {
            return extracted
        }

        return ResolvedOnlineVideo(
            videoURL: url,
            audioURL: nil,
            title: url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent,
            httpHeaders: [:],
            qualities: [],
            selectedQualityId: nil,
            audioTracks: [],
            selectedAudioId: nil,
            captionTracks: []
        )
    }

    /// Downloads a WebVTT caption track to local temp cache for `libmpv` `sub-add`.
    static func downloadCaptionToTemp(track: OnlineCaptionTrack, headers: [String: String]) async throws -> URL {
        var req = URLRequest(url: track.vttURL)
        req.timeoutInterval = 12
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OnlineVideoResolveError.unsupportedOrUnavailable("字幕下載失敗（HTTP \(http.statusCode)）")
        }
        guard !data.isEmpty else {
            throw OnlineVideoResolveError.unsupportedOrUnavailable("字幕內容為空")
        }
        let cacheDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let safeLang = track.languageCode.replacingOccurrences(of: "/", with: "_")
        let dest = cacheDir.appendingPathComponent("online_\(safeLang)_\(abs(track.id.hashValue)).vtt")
        let utf8Data = SubtitleAutoLoader.normalizeToUTF8(data: data)
        try utf8Data.write(to: dest, options: .atomic)
        return dest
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
        let clientNameId: String
        let clientVersion: String
        let userAgent: String
        let deviceMake: String?
        let deviceModel: String?
        let osName: String?
        let osVersion: String?
        let androidSdkVersion: Int?
    }

    private static let youtubeClients: [InnerTubeClientSpec] = [
        // 1. iOS iPhone client: verified 2160p 60fps adaptive video + audio with HTTP 206 OK
        InnerTubeClientSpec(
            name: "IOS",
            clientName: "IOS",
            clientNameId: "5",
            clientVersion: "20.10.4",
            userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
            deviceMake: "Apple",
            deviceModel: "iPhone16,2",
            osName: "iOS",
            osVersion: "18.3.2.22D82",
            androidSdkVersion: nil
        ),
        // 2. visionOS client fallback: verified 206 OK direct MP4 + M4A
        InnerTubeClientSpec(
            name: "VISIONOS",
            clientName: "IOS",
            clientNameId: "5",
            clientVersion: "20.10.4",
            userAgent: "com.google.ios.youtube/20.10.4 (RealityDevice14,1; U; CPU iOS 18_0 like Mac OS X;)",
            deviceMake: "Apple",
            deviceModel: "RealityDevice14,1",
            osName: "visionOS",
            osVersion: "2.0",
            androidSdkVersion: nil
        ),
        // 3. Android mobile fallback
        InnerTubeClientSpec(
            name: "ANDROID",
            clientName: "ANDROID",
            clientNameId: "3",
            clientVersion: "20.10.38",
            userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
            deviceMake: nil,
            deviceModel: nil,
            osName: "Android",
            osVersion: "14",
            androidSdkVersion: 34
        ),
        // 4. Android VR fallback
        InnerTubeClientSpec(
            name: "ANDROID_VR",
            clientName: "ANDROID_VR",
            clientNameId: "28",
            clientVersion: "1.61.48",
            userAgent: "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
            deviceMake: "Oculus",
            deviceModel: "Quest 3",
            osName: "Android",
            osVersion: "12L",
            androidSdkVersion: 32
        )
    ]

    private static func resolveYouTube(videoID: String, maxHeight: Int) async throws -> ResolvedOnlineVideo {
        var lastReason = "無法取得 YouTube 串流網址"

        for spec in youtubeClients {
            do {
                if let resolved = try await queryInnerTube(videoID: videoID, client: spec, maxHeight: maxHeight) {
                    AppLogger.shared.log(
                        .debug,
                        category: "YouTube",
                        "成功透過 \(spec.name) 解析：\(resolved.title)（\(resolved.qualities.count) 種畫質、\(resolved.audioTracks.count) 條語音、\(resolved.captionTracks.count) 條字幕）"
                    )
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
        req.setValue(client.clientNameId, forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(client.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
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

        let captions = extractYouTubeCaptions(from: root)

        guard let streamingData = root["streamingData"] as? [String: Any] else {
            return nil
        }

        let headers = ["User-Agent": client.userAgent]
        let adaptiveFormats = streamingData["adaptiveFormats"] as? [[String: Any]] ?? []
        let progressiveFormats = streamingData["formats"] as? [[String: Any]] ?? []

        let adaptiveQualities = extractAdaptiveVideoQualities(from: adaptiveFormats)
        let audioTracks = extractAdaptiveAudioTracks(from: adaptiveFormats)

        var allQualities = adaptiveQualities
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            allQualities.append(OnlineVideoQuality(
                id: "hls-auto",
                label: "自動（HLS 自適應）",
                height: 0,
                fps: 0,
                url: hlsURL,
                needsExternalAudio: false
            ))
        }

        // Prefer adaptive high-res video + separate audio tracks
        if !adaptiveQualities.isEmpty, let defaultAudio = audioTracks.first(where: \.isDefault) ?? audioTracks.first {
            let chosenVideo = adaptiveQualities.first(where: { $0.height <= maxHeight }) ?? adaptiveQualities[0]
            return ResolvedOnlineVideo(
                videoURL: chosenVideo.url,
                audioURL: defaultAudio.url,
                title: displayTitle,
                httpHeaders: headers,
                qualities: allQualities,
                selectedQualityId: chosenVideo.id,
                audioTracks: audioTracks,
                selectedAudioId: defaultAudio.id,
                captionTracks: captions
            )
        }

        // Next: Native HLS manifest (live streams or iOS-only HLS responses)
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            return ResolvedOnlineVideo(
                videoURL: hlsURL,
                audioURL: nil,
                title: displayTitle,
                httpHeaders: headers,
                qualities: allQualities,
                selectedQualityId: "hls-auto",
                audioTracks: [],
                selectedAudioId: nil,
                captionTracks: captions
            )
        }

        // Fallback: Progressive muxed MP4 streams
        let progQualities = extractProgressiveQualities(from: progressiveFormats)
        if let bestProg = progQualities.first(where: { $0.height <= maxHeight }) ?? progQualities.first {
            return ResolvedOnlineVideo(
                videoURL: bestProg.url,
                audioURL: nil,
                title: displayTitle,
                httpHeaders: headers,
                qualities: progQualities,
                selectedQualityId: bestProg.id,
                audioTracks: [],
                selectedAudioId: nil,
                captionTracks: captions
            )
        }

        return nil
    }

    private static func extractAdaptiveVideoQualities(from formats: [[String: Any]]) -> [OnlineVideoQuality] {
        // Group by height and keep the best codec/bitrate per resolution
        var bestByHeight: [Int: (url: URL, fps: Int, bitrate: Int, preferred: Bool)] = [:]
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr),
                  let mime = (f["mimeType"] as? String)?.lowercased(),
                  mime.hasPrefix("video/") else { continue }
            let height = f["height"] as? Int ?? 0
            guard height >= 144 else { continue }
            let fps = f["fps"] as? Int ?? 30
            let bitrate = f["bitrate"] as? Int ?? 0
            let preferred = mime.contains("mp4") || mime.contains("avc1") || mime.contains("vp9")

            if let cur = bestByHeight[height] {
                let isBetter = (preferred && !cur.preferred)
                    || (preferred == cur.preferred && (fps > cur.fps || (fps == cur.fps && bitrate > cur.bitrate)))
                if isBetter {
                    bestByHeight[height] = (url, fps, bitrate, preferred)
                }
            } else {
                bestByHeight[height] = (url, fps, bitrate, preferred)
            }
        }

        return bestByHeight.keys.sorted(by: >).compactMap { h in
            guard let item = bestByHeight[h] else { return nil }
            let tag: String
            switch h {
            case 2160...: tag = "\(h)p 4K"
            case 1440..<2160: tag = "\(h)p 2K"
            default: tag = "\(h)p"
            }
            let fpsSuffix = item.fps >= 48 ? " · \(item.fps)fps" : ""
            return OnlineVideoQuality(
                id: "adaptive-\(h)",
                label: "\(tag)\(fpsSuffix)",
                height: h,
                fps: item.fps,
                url: item.url,
                needsExternalAudio: true
            )
        }
    }

    private static func extractAdaptiveAudioTracks(from formats: [[String: Any]]) -> [OnlineAudioTrack] {
        var bestByTrackKey: [String: (track: OnlineAudioTrack, bitrate: Int, isM4A: Bool)] = [:]
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr),
                  let mime = (f["mimeType"] as? String)?.lowercased(),
                  mime.hasPrefix("audio/") else { continue }
            let bitrate = f["bitrate"] as? Int ?? 0
            let isM4A = mime.contains("mp4") || mime.contains("mp4a")

            let audioTrackObj = f["audioTrack"] as? [String: Any]
            let trackId = (audioTrackObj?["id"] as? String) ?? "default"
            let displayName = (audioTrackObj?["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDefault = (audioTrackObj?["audioIsDefault"] as? Bool) ?? (trackId == "default")
            let langCode = trackId.split(separator: ".").first.map(String.init) ?? "und"
            let label = (displayName?.isEmpty == false) ? displayName! : "預設語音"

            let candidate = OnlineAudioTrack(
                id: trackId,
                label: label,
                languageCode: langCode,
                isDefault: isDefault,
                url: url
            )

            if let cur = bestByTrackKey[trackId] {
                let isBetter = (isM4A && !cur.isM4A) || (isM4A == cur.isM4A && bitrate > cur.bitrate)
                if isBetter {
                    bestByTrackKey[trackId] = (candidate, bitrate, isM4A)
                }
            } else {
                bestByTrackKey[trackId] = (candidate, bitrate, isM4A)
            }
        }

        return bestByTrackKey.values
            .map(\.track)
            .sorted { a, b in
                if a.isDefault != b.isDefault { return a.isDefault && !b.isDefault }
                return a.label < b.label
            }
    }

    private static func extractProgressiveQualities(from formats: [[String: Any]]) -> [OnlineVideoQuality] {
        var list: [OnlineVideoQuality] = []
        for f in formats {
            guard let urlStr = f["url"] as? String, let url = URL(string: urlStr) else { continue }
            let height = f["height"] as? Int ?? 360
            let fps = f["fps"] as? Int ?? 30
            list.append(OnlineVideoQuality(
                id: "prog-\(height)-\(list.count)",
                label: "\(height)p",
                height: height,
                fps: fps,
                url: url,
                needsExternalAudio: false
            ))
        }
        return list.sorted { $0.height > $1.height }
    }

    private static func extractYouTubeCaptions(from root: [String: Any]) -> [OnlineCaptionTrack] {
        guard let captions = root["captions"] as? [String: Any],
              let renderer = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
              let tracks = renderer["captionTracks"] as? [[String: Any]] else {
            return []
        }

        var result: [OnlineCaptionTrack] = []
        for (idx, t) in tracks.enumerated() {
            guard let baseStr = t["baseUrl"] as? String else { continue }
            let vttStr = baseStr.contains("fmt=") ? baseStr : (baseStr + "&fmt=vtt")
            guard let vttURL = URL(string: vttStr) else { continue }
            let lang = (t["languageCode"] as? String) ?? "und"
            let nameObj = t["name"] as? [String: Any]
            let simpleName = nameObj?["simpleText"] as? String
            let runsName = (nameObj?["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
            let label = (simpleName?.isEmpty == false ? simpleName : runsName) ?? lang.uppercased()
            let vssId = (t["vssId"] as? String) ?? "cap-\(idx)-\(lang)"
            result.append(OnlineCaptionTrack(
                id: vssId,
                label: label,
                languageCode: lang,
                vttURL: vttURL
            ))
        }
        return result
    }

    // MARK: - Vimeo Resolver

    private static func extractVimeoID(from url: URL) -> String? {
        guard let host = url.host?.lowercased(), host.contains("vimeo.com") else { return nil }
        return url.pathComponents.reversed().first { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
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

        var qualities: [OnlineVideoQuality] = []
        if let prog = files?["progressive"] as? [[String: Any]] {
            for (idx, p) in prog.enumerated() {
                if let urlStr = p["url"] as? String, let u = URL(string: urlStr) {
                    let h = p["height"] as? Int ?? 720
                    let fps = p["fps"] as? Int ?? 30
                    qualities.append(OnlineVideoQuality(
                        id: "vimeo-\(h)-\(idx)",
                        label: "\(h)p",
                        height: h,
                        fps: fps,
                        url: u,
                        needsExternalAudio: false
                    ))
                }
            }
            qualities.sort { $0.height > $1.height }
        }

        if let hls = files?["hls"] as? [String: Any],
           let cdns = hls["cdns"] as? [String: [String: Any]],
           let firstCDN = cdns.values.first,
           let urlStr = firstCDN["url"] as? String,
           let streamURL = URL(string: urlStr) {
            qualities.insert(OnlineVideoQuality(
                id: "vimeo-hls",
                label: "自動（HLS）",
                height: 0,
                fps: 0,
                url: streamURL,
                needsExternalAudio: false
            ), at: 0)
            return ResolvedOnlineVideo(
                videoURL: streamURL,
                audioURL: nil,
                title: title,
                httpHeaders: [:],
                qualities: qualities,
                selectedQualityId: "vimeo-hls",
                audioTracks: [],
                selectedAudioId: nil,
                captionTracks: []
            )
        }

        if let best = qualities.first {
            return ResolvedOnlineVideo(
                videoURL: best.url,
                audioURL: nil,
                title: title,
                httpHeaders: [:],
                qualities: qualities,
                selectedQualityId: best.id,
                audioTracks: [],
                selectedAudioId: nil,
                captionTracks: []
            )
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
                    httpHeaders: ["Referer": url.absoluteString],
                    qualities: [],
                    selectedQualityId: nil,
                    audioTracks: [],
                    selectedAudioId: nil,
                    captionTracks: []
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
