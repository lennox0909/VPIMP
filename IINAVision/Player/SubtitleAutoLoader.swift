import Foundation

/// Automatically discovers & stages external subtitle files in the same folder as the playing video
/// whenever their filename overlaps with the video's filename (works for Local, SMB NAS, and WebDAV NAS).
enum SubtitleAutoLoader {

    private static let noiseTokens: Set<String> = [
        "1080p", "2160p", "720p", "480p", "4k", "uhd", "bluray", "bdrip", "webrip", "web", "dl", "remux",
        "x264", "x265", "h264", "h265", "hevc", "avc", "aac", "ac3", "eac3", "dts", "truehd", "atmos",
        "hdr", "hdr10", "dv", "10bit", "8bit", "5", "1", "7", "2", "0",
        "cht", "chs", "zh", "hant", "hans", "tc", "sc", "tw", "hk", "cn", "en", "eng", "jp", "jpn",
        "forced", "sdh", "cc", "bilingual", "sub", "subs", "subtitle", "default", "hi"
    ]

    /// Returns true if `subtitleName` is a subtitle file whose name overlaps with `videoName`.
    static func matches(videoName: String, subtitleName: String) -> Bool {
        guard VideoFileFilter.isSubtitleFile(subtitleName) else { return false }

        let vStem = stripExtension(videoName).lowercased()
        let sStem = stripExtension(subtitleName).lowercased()
        guard !vStem.isEmpty, !sStem.isEmpty else { return false }

        let vCompact = compactAlnum(vStem)
        let sCompact = compactAlnum(sStem)
        if vCompact.count >= 3, sCompact.count >= 3 {
            if sCompact.contains(vCompact) || vCompact.contains(sCompact) {
                return true
            }
        }

        // Token overlap check (handles different release tags or language suffixes like "Movie.2026.cht.srt")
        let vTokens = meaningfulTokens(vStem)
        let sTokens = meaningfulTokens(sStem)
        guard !vTokens.isEmpty, !sTokens.isEmpty else { return false }

        let shared = vTokens.intersection(sTokens)
        if shared.isEmpty { return false }

        // Episode marker check (e.g. s01e02) — if both have episode markers, they must match
        if let vEp = extractEpisodeTag(vStem), let sEp = extractEpisodeTag(sStem), vEp != sEp {
            return false
        }

        let minCount = min(vTokens.count, sTokens.count)
        let ratio = Double(shared.count) / Double(max(1, minCount))
        return shared.count >= 2 || ratio >= 0.5 || shared.contains(where: { $0.count >= 4 })
    }

    /// Priority score for sorting auto-loaded subtitles (Traditional Chinese & bilingual preferred first).
    static func priorityScore(for subtitleName: String) -> Int {
        let lower = subtitleName.lowercased()
        var score = 0
        if lower.contains("cht") || lower.contains("zh-hant") || lower.contains("hant")
            || lower.contains(".tc.") || lower.contains(".tw.") || lower.contains("繁體") || lower.contains("繁中") {
            score += 30
        } else if lower.contains("bilingual") || lower.contains("雙語") || lower.contains("中英") {
            score += 25
        } else if lower.contains("zh") || lower.contains("chi") || lower.contains("chs") || lower.contains("中文") {
            score += 15
        }
        let ext = (subtitleName as NSString).pathExtension.lowercased()
        if ext == "ass" || ext == "ssa" { score += 5 }
        else if ext == "srt" { score += 4 }
        return score
    }

    /// Scans the local folder containing `videoURL` for matching subtitle files and normalizes
    /// legacy Big5 / GB18030 / GBK / UTF-16 text subtitles to clean UTF-8 so libass never renders tofu boxes.
    static func findLocalSubtitles(for videoURL: URL) -> [URL] {
        let dir = videoURL.deletingLastPathComponent()
        let videoName = videoURL.lastPathComponent
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let matched = contents
            .filter { matches(videoName: videoName, subtitleName: $0.lastPathComponent) }
            .sorted { priorityScore(for: $0.lastPathComponent) > priorityScore(for: $1.lastPathComponent) }

        return matched.map { stageNormalizedSubtitle(from: $0) }
    }

    /// Ensures a local text subtitle file is UTF-8 encoded (transcoding Big5/GB18030/UTF-16 if needed)
    /// and staged in the temporary cache folder for `libmpv`.
    static func stageNormalizedSubtitle(from sourceURL: URL) -> URL {
        let ext = sourceURL.pathExtension.lowercased()
        // Only transcode text-based subtitle formats; leave binary formats (.sup/.idx/.sub) untouched
        let textExts: Set<String> = ["srt", "ass", "ssa", "vtt", "lrc", "smi", "txt"]
        guard textExts.contains(ext),
              let rawData = try? Data(contentsOf: sourceURL),
              !rawData.isEmpty else {
            return sourceURL
        }
        let utf8Data = normalizeToUTF8(data: rawData)
        let cacheDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dest = cacheDir.appendingPathComponent(sourceURL.lastPathComponent)
        if (try? utf8Data.write(to: dest, options: .atomic)) != nil {
            return dest
        }
        return sourceURL
    }

    /// Auto-detects UTF-8 / UTF-16 / Big5-HKSCS / GB18030 / Shift-JIS / EUC-KR and transcodes to clean UTF-8.
    static func normalizeToUTF8(data: Data) -> Data {
        // 1. UTF-8 BOM or valid UTF-8
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return data
        }
        if String(data: data, encoding: .utf8) != nil {
            return data
        }
        // 2. UTF-16 with BOM (LE / BE)
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let str = String(data: data, encoding: .utf16), let out = str.data(using: .utf8) {
                return out
            }
        }
        // 3. Common CJK legacy encodings (Traditional Chinese Big5-HKSCS/Big5, Simplified Chinese GB18030/GBK, Shift-JIS, EUC-KR)
        let cfEncodings: [CFStringEncodings] = [
            .big5_HKSCS_1999,
            .big5,
            .GB_18030_2000,
            .dosChineseTrad,
            .dosChineseSimplif,
            .shiftJIS,
            .EUC_KR
        ]
        for cfEnc in cfEncodings {
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue))
            let strEnc = String.Encoding(rawValue: nsEnc)
            if let decoded = String(data: data, encoding: strEnc),
               let utf8 = decoded.data(using: .utf8) {
                return utf8
            }
        }
        // 4. Only treat as BOM-less UTF-16LE if ASCII null-byte pattern is clearly present (>25% zero bytes)
        let sampleCount = min(data.count, 512)
        if sampleCount >= 8 {
            let zeroBytes = data.prefix(sampleCount).filter { $0 == 0 }.count
            if zeroBytes * 4 > sampleCount,
               let str = String(data: data, encoding: .utf16LittleEndian),
               let out = str.data(using: .utf8) {
                return out
            }
        }
        return data
    }

    /// Scans the same SMB or WebDAV folder as `remotePath`, downloads matching subtitle files to a temp cache,
    /// and returns their local file URLs ready for `libmpv` `sub-add`.
    static func findAndDownloadNetworkSubtitles(
        server: NetworkServer,
        remotePath: String,
        videoFileName: String
    ) async -> [URL] {
        let parentPath = parentDirectory(of: remotePath)
        let candidates: [RemoteFileItem]
        do {
            switch server.protocol {
            case .smb:
                candidates = try await SmbService.listSubtitleFiles(server: server, parentPath: parentPath)
            case .webdav:
                candidates = try await WebDavService.listSubtitleFiles(server: server, parentPath: parentPath)
            }
        } catch {
            return []
        }

        let matched = candidates
            .filter { matches(videoName: videoFileName, subtitleName: $0.name) }
            .sorted { priorityScore(for: $0.name) > priorityScore(for: $1.name) }

        guard !matched.isEmpty else { return [] }

        let cacheDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("vpimp_subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        var staged: [URL] = []
        for item in matched.prefix(8) {
            do {
                let data: Data
                switch server.protocol {
                case .smb:
                    data = try await SmbService.downloadSmallFile(server: server, remotePath: item.path)
                case .webdav:
                    data = try await WebDavService.downloadSmallFile(server: server, remotePath: item.path)
                }
                guard !data.isEmpty else { continue }
                let ext = (item.name as NSString).pathExtension.lowercased()
                let textExts: Set<String> = ["srt", "ass", "ssa", "vtt", "lrc", "smi", "txt"]
                let finalData = textExts.contains(ext) ? normalizeToUTF8(data: data) : data
                let localURL = cacheDir.appendingPathComponent(item.name)
                try finalData.write(to: localURL, options: .atomic)
                staged.append(localURL)
            } catch {
                continue
            }
        }
        return staged
    }

    private static func parentDirectory(of remotePath: String) -> String {
        let trimmed = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[..<slash])
    }

    private static func stripExtension(_ name: String) -> String {
        (name as NSString).deletingPathExtension
    }

    private static func compactAlnum(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func meaningfulTokens(_ s: String) -> Set<String> {
        let separators = CharacterSet.alphanumerics.inverted
        let raw = s.components(separatedBy: separators)
        var out = Set<String>()
        for tok in raw {
            let t = tok.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || noiseTokens.contains(t) { continue }
            // Keep CJK tokens >= 2 chars or Latin/digit tokens >= 2 chars
            if t.count >= 2 {
                out.insert(t)
            }
        }
        return out
    }

    private static func extractEpisodeTag(_ s: String) -> String? {
        let pattern = #"s\d{1,2}e\d{1,3}|ep?\d{1,3}"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let match = regex.firstMatch(in: s, options: [], range: range),
              let swiftRange = Range(match.range, in: s) else { return nil }
        return String(s[swiftRange]).lowercased()
    }
}
