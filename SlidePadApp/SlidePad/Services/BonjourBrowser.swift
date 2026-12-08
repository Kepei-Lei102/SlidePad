import Darwin
import Foundation

struct DiscoveredMac: Identifiable, Hashable {
    var id: String { "\(name)@\(host):\(port)" }
    let name: String
    let host: String
    let port: Int

    var baseURL: URL? {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = port
        return comps.url
    }
}

/// Discovers running Mac SlidePad instances on the LAN via Bonjour (`_slidepad._tcp.`).
@MainActor
final class BonjourBrowser: NSObject, ObservableObject {
    @Published private(set) var discoveredMacs: [DiscoveredMac] = []
    @Published private(set) var isSearching: Bool = false

    private let browser = NetServiceBrowser()
    private var resolvingServices: [NetService] = []

    override init() {
        super.init()
        browser.delegate = self
    }

    func start() {
        stop()
        isSearching = true
        browser.searchForServices(ofType: "_slidepad._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        resolvingServices.forEach { $0.stop() }
        resolvingServices.removeAll()
        isSearching = false
    }

    private func isFilteredIPv4(_ ip: String) -> Bool {
        if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") {
            return true
        }
        // Filter CGNAT / Tailscale 100.64.0.0/10 (100.64.x.x .. 100.127.x.x)
        let parts = ip.split(separator: ".")
        if parts.count == 4, parts[0] == "100", let second = Int(parts[1]), (64...127).contains(second) {
            return true
        }
        return false
    }

    private func extractIPv4(from addresses: [Data]) -> String? {
        for data in addresses {
            let ip: String? = data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                guard sa.pointee.sa_family == UInt8(AF_INET) else { return nil }
                var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                let str = String(cString: buffer)
                return isFilteredIPv4(str) ? nil : str
            }
            if let ip { return ip }
        }
        return nil
    }
}

extension BonjourBrowser: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        Task { @MainActor in
            service.delegate = self
            self.resolvingServices.append(service)
            service.resolve(withTimeout: 5.0)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let name = service.name
        Task { @MainActor in
            self.resolvingServices.removeAll { $0 === service || $0.name == name }
            self.discoveredMacs.removeAll { $0.name == name }
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let port = sender.port
        let addresses = sender.addresses ?? []
        let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        Task { @MainActor in
            sender.delegate = nil
            sender.stop()
            self.resolvingServices.removeAll { $0 === sender }

            let ipv4 = self.extractIPv4(from: addresses)
            let host = ipv4 ?? hostName
            guard !host.isEmpty, port > 0 else { return }
            let item = DiscoveredMac(name: name, host: host, port: port)
            guard item.baseURL != nil else { return }

            // Deduplicate by service name or host:port, upgrading hostname -> IPv4 when resolved
            if let existingIdx = self.discoveredMacs.firstIndex(where: { $0.name == name || ($0.host == host && $0.port == port) }) {
                if ipv4 != nil || self.discoveredMacs[existingIdx].port != port {
                    self.discoveredMacs[existingIdx] = item
                }
            } else {
                self.discoveredMacs.append(item)
            }
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor in
            sender.delegate = nil
            sender.stop()
            self.resolvingServices.removeAll { $0 === sender }
        }
    }
}
