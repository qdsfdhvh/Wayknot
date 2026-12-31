import Foundation
import Network

/// Some routers drop UDP. Nodes that only speak UDP then all time out while the others work,
/// and "timeout" alone does not tell the user why. Only decides whether to say so: nothing here
/// picks a node or marks one as unusable.
enum UdpTimeoutHint {
    /// One real node with its latest result: nil = no result, -1 = timeout, other negative = failed.
    struct Node: Equatable {
        let type: String
        let latencyMs: Int32?
    }

    /// The core's type names and the ones used in config files, lowercased. Types that can use
    /// either (Mieru, Tailscale, OpenVPN …) are in no list: they prove nothing.
    static let quicTypes: Set<String> = ["hysteria", "hysteria2", "tuic", "masque", "shadowquic"]
    /// UDP as well, but a timeout is as likely a wrong key: it only counts when it works.
    static let otherUdpTypes: Set<String> = ["wireguard"]
    static let tcpTypes: Set<String> = [
        "ss", "shadowsocks", "ssr", "shadowsocksr", "snell", "socks5", "http", "vmess", "vless",
        "trojan", "ssh", "anytls", "naive",
    ]

    static func shows(for nodes: [Node]) -> Bool {
        var timeouts = 0, tcpWorks = false
        for node in nodes {
            guard let ms = node.latencyMs else { continue }
            let type = node.type.lowercased()
            if quicTypes.contains(type) {
                guard ms == -1 else { return false }
                timeouts += 1
            } else if ms > 0 {
                if otherUdpTypes.contains(type) { return false }
                if tcpTypes.contains(type) { tcpWorks = true }
            }
        }
        return timeouts >= 2 && tcpWorks
    }
}

/// Reports when the phone moves to another network. The VPN's own interface is left out:
/// connecting it does not change what the network lets through.
final class NetworkChangeMonitor {
    private let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
    private var last: [String]?

    func start(_ changed: @escaping @MainActor () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Only the IPv4 gateway: IPv6 ones can appear later on the same network.
            let gateways = path.gateways.compactMap { gateway -> String? in
                guard case .hostPort(.ipv4(let address), _) = gateway else { return nil }
                return "\(address)"
            }
            let network = path.status == .satisfied
                ? [path.availableInterfaces.first?.name ?? ""] + gateways.sorted() : []
            defer { self.last = network }
            guard let last = self.last, last != network else { return }
            Task { @MainActor in changed() }
        }
        monitor.start(queue: DispatchQueue(label: "network-change"))
    }

    deinit { monitor.cancel() }
}
