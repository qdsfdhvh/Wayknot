import Foundation

/// The home-subnet API, with the behaviour of build 10 when it is missing
/// (tools/wireguard_home.py leaves out WG_HOME), so the same cases show what
/// the change fixes.
enum HomeAPI {
#if WG_HOME
    static func asks(_ proxy: CustomProxy) -> Bool { WireGuardHomeNode(proxy).needsQuestion }
    static func suggestion(_ proxy: CustomProxy) -> String? { WireGuardHomeNode(proxy).suggestion }

    /// The user adds subnets; nil when the app would refuse and ask for the peer.
    static func add(_ claims: [String], peer: Int?, to proxy: CustomProxy) -> CustomProxy? {
        var added: [String: Int?] = [:]
        for claim in claims { added[claim] = .some(peer) }
        guard let peers = WireGuardHomeSubnet.assigning(added, peers: WireGuardHomeNode(proxy).peers) else { return nil }
        var out = proxy
        WireGuardHomeSubnet.setPeers(peers, on: &out)
        return out
    }

    static func exclusions(user: [String], wg: [String], ts: [String], rest: RestRoute, bypass: Bool = true) -> [String] {
        NetworkRouting.effectiveRouteExclusions(bypassPrivateRoute: bypass, userExcluded: user,
                                                wireGuardCIDRs: wg, tailscaleCIDRs: ts, rest: rest).cidrs
    }

    static func dismiss(_ proxy: CustomProxy) -> CustomProxy {
        var out = proxy
        out.wgHomeSubnetDismissed = true
        return out
    }
#else
    static func asks(_ proxy: CustomProxy) -> Bool { false }
    static func suggestion(_ proxy: CustomProxy) -> String? { nil }
    static func add(_ claims: [String], peer: Int?, to proxy: CustomProxy) -> CustomProxy? { proxy }
    static func exclusions(user: [String], wg: [String], ts: [String], rest: RestRoute, bypass: Bool = true) -> [String] {
        NetworkRouting.effectiveRouteExclusions(bypassPrivateRoute: bypass, userExcluded: user,
                                                wireGuardCIDRs: wg, tailscaleCIDRs: ts).cidrs
    }
    static func dismiss(_ proxy: CustomProxy) -> CustomProxy { proxy }
#endif

    static func record(_ proxy: CustomProxy) -> WireGuardProxyRecord {
        try! JSONDecoder().decode(WireGuardProxyRecord.self, from: JSONEncoder().encode(proxy))
    }

    static func enters(_ address: String, exclusions: [String]) -> Bool {
        !exclusions.contains { NetworkRouting.subtractCIDRs(["\(address)/32"], removing: [$0]).isEmpty }
    }

    static func save(_ draft: WireGuardImport.Draft, claims: [String]) throws -> CustomProxy {
        try CustomProxyStore.wireGuardProxyForSaving(draft, name: "wg-home", claims: claims, existingNames: [])
    }

    static func route(_ proxy: CustomProxy) -> WireGuardRoute {
        WireGuardRoute(name: proxy.name, allowedIPs: proxy.wgAllowedIps + proxy.wireGuardExtraPeers.flatMap(\.allowedIps),
                       claims: proxy.effectiveWireGuardClaims)
    }
}
