import Darwin
import Foundation
import Network
import Observation

/// Auto-discovers LAN SMB & WebDAV servers using Apple's native Bonjour (`NWBrowser`)
/// plus a fast parallel `/24` subnet TCP probe for Windows/Alist/NAS servers without mDNS.
@Observable
@MainActor
final class LanServerDiscovery {

    private(set) var discovered: [DiscoveredLanServer] = []
    private(set) var isScanning: Bool = false

    private var browsers: [NWBrowser] = []
    private var scanTask: Task<Void, Never>?
    private var foundMap: [String: DiscoveredLanServer] = [:]

    private struct ServiceSpec {
        let type: String
        let proto: NetworkProtocol
        let useHttps: Bool
        let defaultPort: Int
    }

    private let bonjourSpecs: [ServiceSpec] = [
        ServiceSpec(type: "_smb._tcp", proto: .smb, useHttps: false, defaultPort: 445),
        ServiceSpec(type: "_webdav._tcp", proto: .webdav, useHttps: false, defaultPort: 80),
        ServiceSpec(type: "_webdavs._tcp", proto: .webdav, useHttps: true, defaultPort: 443)
    ]

    func startScan(durationSeconds: Double = 6.0) {
        stopScan()
        foundMap.removeAll()
        discovered = []
        isScanning = true

        // 1. Native Bonjour / mDNS discovery
        let queue = DispatchQueue(label: "io.iina.vision.bonjour", qos: .userInitiated)
        for spec in bonjourSpecs {
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: spec.type, domain: "local."), using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                for result in results {
                    if case let .service(name, type, domain, _) = result.endpoint {
                        self?.resolveBonjourService(
                            name: name,
                            type: type,
                            domain: domain,
                            spec: spec,
                            queue: queue
                        )
                    }
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }

        // 2. Fast parallel /24 subnet port probe + auto-stop timer
        scanTask = Task { [weak self] in
            async let subnetProbe: Void = self?.probeLocalSubnet() ?? ()
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            _ = await subnetProbe
            await MainActor.run {
                self?.stopScan()
            }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        isScanning = false
    }

    private nonisolated func resolveBonjourService(
        name: String,
        type: String,
        domain: String,
        spec: ServiceSpec,
        queue: DispatchQueue
    ) {
        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = connection.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let hostStr = Self.cleanHostString(host)
                    let portInt = Int(port.rawValue)
                    let server = DiscoveredLanServer(
                        name: name,
                        host: hostStr,
                        port: portInt > 0 ? portInt : spec.defaultPort,
                        protocol: spec.proto,
                        useHttps: spec.useHttps,
                        basePath: "",
                        source: "Bonjour"
                    )
                    Task { @MainActor [weak self] in
                        self?.publish(server)
                    }
                }
                connection.cancel()
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2.5) {
            connection.cancel()
        }
    }

    private func publish(_ server: DiscoveredLanServer) {
        let existing = foundMap[server.id]
        if existing == nil || (existing?.source != "Bonjour" && server.source == "Bonjour") {
            foundMap[server.id] = server
            discovered = foundMap.values.sorted { a, b in
                if a.protocol.rawValue != b.protocol.rawValue {
                    return a.protocol.rawValue < b.protocol.rawValue
                }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    private nonisolated func probeLocalSubnet() async {
        guard let localIP = Self.localIPv4Address() else { return }
        let parts = localIP.split(separator: ".")
        guard parts.count == 4 else { return }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"

        struct ProbeSpec: Sendable {
            let port: UInt16
            let proto: NetworkProtocol
            let useHttps: Bool
            let label: String
            let basePath: String
        }

        let probes: [ProbeSpec] = [
            ProbeSpec(port: 445, proto: .smb, useHttps: false, label: "SMB 伺服器", basePath: ""),
            ProbeSpec(port: 5005, proto: .webdav, useHttps: false, label: "WebDAV (5005)", basePath: ""),
            ProbeSpec(port: 5006, proto: .webdav, useHttps: true, label: "WebDAV HTTPS (5006)", basePath: ""),
            ProbeSpec(port: 5244, proto: .webdav, useHttps: false, label: "Alist / WebDAV (5244)", basePath: "/dav")
        ]

        await withTaskGroup(of: Void.self) { group in
            let batchSize = 32
            for start in stride(from: 1, through: 254, by: batchSize) {
                if Task.isCancelled { break }
                let end = min(254, start + batchSize - 1)
                for octet in start...end {
                    let ip = "\(prefix).\(octet)"
                    if ip == localIP { continue }
                    group.addTask { [weak self] in
                        for p in probes {
                            if Task.isCancelled { return }
                            if Self.isTCPPortOpen(host: ip, port: p.port, timeoutMs: 180) {
                                let found = DiscoveredLanServer(
                                    name: "\(p.label) (\(ip))",
                                    host: ip,
                                    port: Int(p.port),
                                    protocol: p.proto,
                                    useHttps: p.useHttps,
                                    basePath: p.basePath,
                                    source: "區網掃描"
                                )
                                await MainActor.run {
                                    self?.publish(found)
                                }
                            }
                        }
                    }
                }
                await group.waitForAll()
            }
        }
    }

    private nonisolated static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .ipv6(let addr):
            return "\(addr)".components(separatedBy: "%").first ?? "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    private nonisolated static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: hostname)
                    if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") {
                        return ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return nil
    }

    private nonisolated static func isTCPPortOpen(host: String, port: UInt16, timeoutMs: Int32) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &sin.sin_addr) == 1 else { return false }

        let res = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        if errno != EINPROGRESS { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = poll(&pfd, 1, timeoutMs)
        guard pollRes > 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }
}
