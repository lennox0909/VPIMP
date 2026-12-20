import Foundation

/// Native URLSession WebDAV (HTTP / HTTPS) directory browser and AVPlayer header builder.
enum WebDavService {

    static func buildURL(server: NetworkServer, remotePath: String, trailingSlash: Bool) -> URL? {
        let scheme = server.useHttps ? "https" : "http"
        let defaultPort = server.useHttps ? 443 : 80
        let portSuffix = server.port != defaultPort ? ":\(server.port)" : ""

        var segments: [String] = []
        server.basePath.split(separator: "/").forEach { segments.append(String($0)) }
        remotePath.split(separator: "/").forEach { segments.append(String($0)) }

        let encoded = segments.map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0
        }.joined(separator: "/")

        let pathPart = encoded.isEmpty ? "/" : "/\(encoded)" + (trailingSlash ? "/" : "")
        return URL(string: "\(scheme)://\(server.host)\(portSuffix)\(pathPart)")
    }

    static func authHeaders(for server: NetworkServer) -> [String: String] {
        guard !server.username.isEmpty else { return [:] }
        let raw = "\(server.username):\(server.password)"
        let encoded = Data(raw.utf8).base64EncodedString()
        return ["Authorization": "Basic \(encoded)"]
    }

    static func listDirectory(server: NetworkServer, remotePath: String) async throws -> [RemoteFileItem] {
        guard let url = buildURL(server: server, remotePath: remotePath, trailingSlash: true) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (k, v) in authHeaders(for: server) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:displayname/>
                <D:resourcetype/>
                <D:getcontentlength/>
            </D:prop>
        </D:propfind>
        """.utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode), http.statusCode != 207 {
            throw NSError(
                domain: "IINA.WebDAV",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "WebDAV 連線失敗 (HTTP \(http.statusCode))"]
            )
        }
        let parser = WebDavXMLParser(requestedPath: url.path, currentRelPath: remotePath, includeSubtitlesOnly: false)
        return parser.parse(data: data)
    }

    static func listSubtitleFiles(server: NetworkServer, parentPath: String) async throws -> [RemoteFileItem] {
        guard let url = buildURL(server: server, remotePath: parentPath, trailingSlash: true) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (k, v) in authHeaders(for: server) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:displayname/>
                <D:resourcetype/>
                <D:getcontentlength/>
            </D:prop>
        </D:propfind>
        """.utf8)
        let (data, _) = try await URLSession.shared.data(for: req)
        let parser = WebDavXMLParser(requestedPath: url.path, currentRelPath: parentPath, includeSubtitlesOnly: true)
        return parser.parse(data: data)
    }

    static func downloadSmallFile(server: NetworkServer, remotePath: String) async throws -> Data {
        guard let url = buildURL(server: server, remotePath: remotePath, trailingSlash: false) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        for (k, v) in authHeaders(for: server) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }
}

private final class WebDavXMLParser: NSObject, XMLParserDelegate {
    private let requestedPath: String
    private let currentRelPath: String
    private let includeSubtitlesOnly: Bool

    private var entries: [RemoteFileItem] = []
    private var inResponse = false
    private var currentTag = ""
    private var href = ""
    private var isCollection = false
    private var contentLength: Int64 = 0
    private var textBuffer = ""

    init(requestedPath: String, currentRelPath: String, includeSubtitlesOnly: Bool = false) {
        self.requestedPath = requestedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.currentRelPath = currentRelPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.includeSubtitlesOnly = includeSubtitlesOnly
    }

    func parse(data: Data) -> [RemoteFileItem] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        parser.parse()
        return entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let tag = elementName.lowercased()
        currentTag = tag
        textBuffer = ""
        if tag == "response" {
            inResponse = true
            href = ""
            isCollection = false
            contentLength = 0
        } else if tag == "collection", inResponse {
            isCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let tag = elementName.lowercased()
        guard inResponse else { return }

        if tag == "href" {
            href = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if tag == "getcontentlength" {
            contentLength = Int64(textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        } else if tag == "response" {
            inResponse = false
            let rawPath = (URL(string: href)?.path ?? href).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if rawPath == requestedPath || rawPath.isEmpty { return }
            let rawName = rawPath.components(separatedBy: "/").last ?? ""
            let decodedName = rawName.removingPercentEncoding ?? rawName
            guard !decodedName.isEmpty, !decodedName.hasPrefix(".") else { return }
            if includeSubtitlesOnly {
                guard !isCollection && VideoFileFilter.isSubtitleFile(decodedName) else { return }
            } else {
                guard isCollection || VideoFileFilter.isVideoFile(decodedName) else { return }
            }

            let childRel = currentRelPath.isEmpty ? decodedName : "\(currentRelPath)/\(decodedName)"
            entries.append(
                RemoteFileItem(
                    name: decodedName,
                    path: childRel,
                    isDirectory: isCollection,
                    sizeBytes: contentLength
                )
            )
        }
    }
}
