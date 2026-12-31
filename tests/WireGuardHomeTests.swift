import Foundation

// Home subnet behind WireGuard: what is asked, what enters the system tunnel,
// and what reaches the core. All addresses and keys are made up.

private var failures: [String] = []
private var checks = 0
private func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if !ok { failures.append(name + (detail().isEmpty ? "" : " — " + detail())) }
}

private func key(_ letter: Character) -> String { String(repeating: letter, count: 42) + "A=" }
private let nas = "192.168.77.10"
private let home = "192.168.77.0/24"

private func conf(allowed: [String], dns: String = "192.168.77.1", endpoint: String = "198.51.100.7:51820",
                  address: String = "Address = 10.8.0.2/32", more: String = "") -> String {
    """
    [Interface]
    PrivateKey = \(key("P"))
    \(address)
    DNS = \(dns)
    [Peer]
    PublicKey = \(key("Q"))
    \(allowed.map { "AllowedIPs = \($0)" }.joined(separator: "\n"))
    Endpoint = \(endpoint)
    \(more)
    """
}

private func draft(_ text: String) -> WireGuardImport.Draft { try! WireGuardImport.parseDraft(text, suggestedName: "wg-home") }
private func saved(_ text: String) -> CustomProxy { let d = draft(text); return try! HomeAPI.save(d, claims: d.suggestedClaims) }

/// Name, proxy switch, rest of the traffic.
private let modes: [(String, Bool, RestRoute)] = [
    ("only WG", false, .direct),
    ("WG + proxy", true, .network(.proxy)),
    ("rest through WG", false, .network(.wireguard)),
]

@main
struct WireGuardHomeTests {
    static func main() {
        matrix()
        dns()
        repeatedLines()
        fields()
        peers()
        exclusions()
        rules()
        refresh()
        upgrade()
        rawPeerEmptied()
        endpointHint()
        if failures.isEmpty {
            print("PASS: WireGuard home subnet, \(checks) checks")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("\(failures.count) of \(checks) checks failed")
            exit(1)
        }
    }

    static func matrix() {
        for (name, allowed) in [("default route", ["0.0.0.0/0, ::/0"]), ("tunnel only", ["10.8.0.0/24"]),
                                ("tunnel + home", ["10.8.0.0/24, \(home)"])] {
            let d = draft(conf(allowed: allowed))
            let plain = try! HomeAPI.save(d, claims: d.suggestedClaims)
            let hasHome = name == "tunnel + home"
            check(HomeAPI.asks(plain) == !hasHome, "\(name): the page asks for the home subnet")
            for (mode, proxy, rest) in modes {
                func enters(_ node: CustomProxy) -> Bool {
                    let switches = RoutingSwitches(proxyEnabled: proxy, wireguardEnabled: true,
                                                   wireguardRoutes: [HomeAPI.route(node)], rest: rest, restNode: "wg-home")
                    let plan = NetworkRouting.applyPlan(switches: switches, mesh: nil, proxyMode: "rule",
                                                        baseRules: [], injectableNodeNames: ["wg-home"])
                    let wg = NetworkRouting.activeWireGuardCIDRs(switches: switches, injectableNodeNames: ["wg-home"])
                    return HomeAPI.enters(nas, exclusions: HomeAPI.exclusions(user: [], wg: wg, ts: [], rest: plan.effectiveRest))
                }
                let expected = hasHome || rest == .network(.wireguard)
                check(enters(plain) == expected, "\(name), \(mode): NAS enters the tunnel = \(expected)")
                // The user confirms the prefilled subnet.
                let subnet = HomeAPI.suggestion(plain).map { [$0] } ?? []
                let answered = HomeAPI.add(subnet, peer: nil, to: d.proxy).map { proxy -> CustomProxy in
                    var copy = d
                    copy.proxy = proxy
                    return try! HomeAPI.save(copy, claims: subnet + d.suggestedClaims)
                }
                check(answered.map(enters) == true, "\(name), \(mode): NAS enters the tunnel after the answer")
                check(answered.map(HomeAPI.asks) == false, "\(name), \(mode): not asked again after the answer")
            }
        }
        for allowed in ["0.0.0.0/1, 128.0.0.0/1", "10.0.0.0/8", "10.8.0.1/32, \(nas)/32"] {
            check(!HomeAPI.asks(saved(conf(allowed: [allowed]))), "\(allowed) already reaches home")
        }
        for allowed in ["10.8.0.0/16", "10.8.0.1/32", "8.0.0.0/7, 11.0.0.0/8"] {
            check(HomeAPI.asks(saved(conf(allowed: [allowed]))), "\(allowed) does not reach home")
        }
    }

    static func dns() {
        for (dns, expected) in [("192.168.77.1", home), ("172.20.5.1", "172.20.5.0/24"), ("10.20.30.40", "10.20.30.0/24"),
                                ("1.1.1.1, 192.168.77.1", home), ("tcp://192.168.77.1", home), ("192.168.77.1:53", home),
                                ("1.1.1.1", nil), ("2606:4700:4700::1111", nil), ("172.32.0.1", nil),
                                // The tunnel's own DNS server says nothing about the home network.
                                ("10.8.0.1", nil)] as [(String, String?)] {
            let proxy = draft(conf(allowed: ["0.0.0.0/0"], dns: dns)).proxy
            check(HomeAPI.suggestion(proxy) == expected, "DNS \(dns) prefills \(expected ?? "nothing")", "\(HomeAPI.suggestion(proxy) ?? "nil")")
            check(HomeAPI.asks(proxy), "DNS \(dns): still asked")
        }
    }

    static func repeatedLines() {
        let first = draft(conf(allowed: [home, "10.8.0.0/24"]))
        check(first.proxy.wgAllowedIps == [home, "10.8.0.0/24"], "two AllowedIPs lines are merged", "\(first.proxy.wgAllowedIps)")
        check(first.suggestedClaims == [home, "10.8.0.0/24"], "both lines become subnets", "\(first.suggestedClaims)")
        let text = conf(allowed: ["10.8.0.0/24"], dns: "192.168.77.1\nDNS = 1.1.1.1, 192.168.77.1",
                        address: "Address = 10.8.0.2/32\nAddress = fd00:8::2/128")
        let proxy = draft(text).proxy
        check(proxy.wgIp == "10.8.0.2/32" && proxy.wgIpv6 == "fd00:8::2/128", "two Address lines are merged", "\(proxy.wgIp) \(proxy.wgIpv6)")
        check(proxy.wgDns == ["192.168.77.1", "1.1.1.1"], "two DNS lines are merged without repeats", "\(proxy.wgDns)")
        check(draft(text).warnings.isEmpty, "merged lines need no warning", "\(draft(text).warnings)")
        let peers = draft(conf(allowed: ["10.8.0.0/24", home], more: """
        [Peer]
        PublicKey = \(key("R"))
        AllowedIPs = 10.77.0.0/24
        Endpoint = 198.51.100.9:51820
        AllowedIPs = 10.78.0.0/24
        """)).proxy
        check(peers.wgAllowedIps == ["10.8.0.0/24", home] && peers.wgExtraPeers?.first?.allowedIps == ["10.77.0.0/24", "10.78.0.0/24"],
              "merged lines stay with their own peer", "\(peers.wgAllowedIps) \(peers.wgExtraPeers ?? [])")
        let twice = draft(conf(allowed: ["10.8.0.0/24"], more: "PersistentKeepalive = 10\nPersistentKeepalive = 20"))
        check(twice.proxy.wgPersistentKeepalive == 20 && twice.warnings.count == 1, "a repeated single value still uses the last, with a note")
    }

    /// Every field of a two-peer config, from the QR text to the core definition.
    static func fields() {
        let text = """
        [Interface]
        PrivateKey = \(key("P"))
        Address = 10.8.0.2/24, fd00:8::2/64
        DNS = 192.168.77.1, 1.1.1.1
        MTU = 1380
        [Peer]
        PublicKey = \(key("Q"))
        PresharedKey = \(key("S"))
        AllowedIPs = 10.8.0.0/24, \(home)
        Endpoint = [2001:db8::7]:51820
        PersistentKeepalive = 0
        [Peer]
        PublicKey = \(key("R"))
        PresharedKey = \(key("T"))
        AllowedIPs = 10.77.0.0/24
        Endpoint = 198.51.100.9:51999
        PersistentKeepalive = 25
        """
        let core = HomeAPI.record(saved(text)).coreDefinition() ?? [:]
        let expected: [String: Any] = [
            "name": "wg-home", "type": "wireguard", "udp": true, "server": "2001:db8::7", "port": 51820,
            "private-key": key("P"), "ip": "10.8.0.2/24", "ipv6": "fd00:8::2/64", "mtu": 1380,
            "dns": ["192.168.77.1", "1.1.1.1"], "remote-dns-resolve": true, "persistent-keepalive": 25,
            "peers": [
                ["server": "2001:db8::7", "port": 51820, "public-key": key("Q"), "pre-shared-key": key("S"),
                 "allowed-ips": ["10.8.0.0/24", home]] as [String: Any],
                ["server": "198.51.100.9", "port": 51999, "public-key": key("R"), "pre-shared-key": key("T"),
                 "allowed-ips": ["10.77.0.0/24"]],
            ],
        ]
        for name in Set(core.keys).union(expected.keys).sorted() {
            check((core[name] as? NSObject) == (expected[name] as? NSObject), "core field \(name)",
                  "\(core[name] ?? "missing"), want \(expected[name] ?? "none")")
        }
        // The core refuses the whole config over a peer without AllowedIPs.
        let empty = saved(conf(allowed: ["10.8.0.0/24"], more: "[Peer]\nPublicKey = \(key("R"))\nEndpoint = 198.51.100.9:51820"))
        let sent = HomeAPI.record(empty).coreDefinition()?["peers"] as? [[String: Any]] ?? []
        check(sent.count == 1 && sent[0]["public-key"] as? String == key("Q"), "a peer without AllowedIPs is not sent to the core", "\(sent.count)")
        check(!empty.yamlLines().joined(separator: "\n").contains(key("R")), "nor written to YAML")
        check(empty.wireGuardExtraPeers.count == 1, "it stays in the saved node")
    }

    static func peers() {
        let two = draft(conf(allowed: ["10.8.0.0/24"], more: """
        [Peer]
        PublicKey = \(key("R"))
        AllowedIPs = 10.77.0.0/24
        Endpoint = 198.51.100.9:51820
        """)).proxy
        func lists(_ proxy: CustomProxy?) -> [[String]] { proxy.map { [$0.wgAllowedIps] + $0.wireGuardExtraPeers.map(\.allowedIps) } ?? [] }
        check(HomeAPI.add([home], peer: nil, to: two) == nil, "two peers: a subnet without a peer is refused")
        check(lists(HomeAPI.add([home], peer: 0, to: two)) == [["10.8.0.0/24", home], ["10.77.0.0/24"]], "two peers: written to the first")
        let second = HomeAPI.add([home], peer: 1, to: two)
        check(lists(second) == [["10.8.0.0/24"], ["10.77.0.0/24", home]], "two peers: written to the second")
        check(lists(second.flatMap { HomeAPI.add([home], peer: 0, to: $0) }) == [["10.8.0.0/24", home], ["10.77.0.0/24"]],
              "two peers: choosing again moves it")
        let one = draft(conf(allowed: ["10.8.0.0/24"])).proxy
        check(lists(HomeAPI.add([home], peer: nil, to: one)) == [["10.8.0.0/24", home]], "one peer: it owns the subnet")
        let full = draft(conf(allowed: ["0.0.0.0/0, ::/0"])).proxy
        check(lists(HomeAPI.add([home], peer: nil, to: full)) == [["0.0.0.0/0", "::/0"]], "a default route already covers it")
        var gateway = two
        gateway.wgExtraPeers?[0].allowedIps = ["0.0.0.0/0"]
        check(lists(HomeAPI.add([home], peer: nil, to: gateway)) == [["10.8.0.0/24"], ["0.0.0.0/0"]], "the peer with the default route takes it")
        check(lists(HomeAPI.add([home], peer: 0, to: gateway)) == [["10.8.0.0/24", home], ["0.0.0.0/0"]], "an explicit choice wins over the default route")
#if WG_HOME
        // Scanning the same config again keeps the peer the user picked.
        let again = WireGuardHomeSubnet.keepingOwners(of: [home, "10.8.0.0/24"], from: second!, in: two)
        check(lists(again) == [["10.8.0.0/24"], ["10.77.0.0/24", home]], "a second scan keeps the chosen peer", "\(lists(again))")
        let raw: [String: JSONValue] = [
            "type": .string("wireguard"), "ip": .string("10.8.0.2/32"),
            "peers": .array([.object(["server": .string("a.example"), "port": .int(1), "allowed-ips": .array([.string("10.8.0.0/24")])]),
                             .object(["server": .string("b.example"), "port": .int(2), "allowed-ips": .array([.string("203.0.113.0/24")])])]),
        ]
        var changed = raw
        let node = WireGuardHomeNode(raw: raw)
        check(node.needsQuestion && node.servers == ["a.example:1", "b.example:2"], "raw definitions are asked about too")
        WireGuardHomeSubnet.setPeers(WireGuardHomeSubnet.assigning([home: 1], peers: node.peers)!, onRaw: &changed)
        check(WireGuardHomeNode(raw: changed).peers == [["10.8.0.0/24"], ["203.0.113.0/24", home]], "raw definitions: written to the chosen peer")
#else
        check(false, "a second scan keeps the chosen peer")
#endif
    }

    static func exclusions() {
        let wgRest = RestRoute.network(.wireguard)
        let rest = HomeAPI.exclusions(user: [], wg: ["10.8.0.0/24"], ts: [], rest: wgRest)
        check(rest == ["169.254.0.0/16"], "rest through WG: only link-local stays out", "\(rest)")
        for user in [["192.168.77.0/24"], ["192.168.0.0/16"], ["10.0.0.0/8", "203.0.113.9"]] {
            let list = HomeAPI.exclusions(user: user, wg: [home], ts: [], rest: wgRest)
            check(Set(user.map { $0.contains("/") ? $0 : $0 + "/32" }).isSubset(of: list), "user exclusion \(user) wins", "\(list)")
        }
        check(HomeAPI.exclusions(user: ["10.9.0.0/16"], wg: [], ts: [], rest: wgRest, bypass: false) == ["10.9.0.0/16"],
              "bypass switched off: only the user's list")
        // Tailscale and the other destinations keep the list they had.
        let all = ["10.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]
        for other in [RestRoute.direct, .network(.proxy), .network(.tailscale)] {
            check(HomeAPI.exclusions(user: [], wg: [], ts: [], rest: other) == all, "rest \(other.storageValue): private ranges stay out")
            let accepted = HomeAPI.exclusions(user: [], wg: [], ts: ["192.168.5.0/24"], rest: other)
            check(HomeAPI.enters("192.168.5.9", exclusions: accepted) && !HomeAPI.enters("192.168.6.9", exclusions: accepted),
                  "rest \(other.storageValue): a Tailscale subnet is taken over, its neighbours are not")
        }
    }

    static func rules() {
        let lan = ["IP-CIDR,10.0.0.0/8,DIRECT", "IP-CIDR,172.16.0.0/12,DIRECT", "IP-CIDR,192.168.0.0/16,DIRECT", "MATCH,PROXY"]
        let node = WireGuardRoute(name: "wg-home", allowedIPs: ["0.0.0.0/0"], claims: ["10.8.0.0/24"])
        func plan(_ rest: RestRoute, claims: [String]) -> NetworkRoutingPlan {
            var route = node
            route.claims = claims
            return NetworkRouting.plan(NetworkRoutingInput(wireguardEnabled: true, wireguardRoutes: [route], rest: rest, baseRules: lan))
        }
        let all = plan(.network(.wireguard), claims: ["10.8.0.0/24"])
        check(all.mode == "rule" && all.rules.last == "MATCH,wg-home" && !all.rules.contains { $0.contains("DIRECT") },
              "rest through WG: the user's LAN rules cannot take traffic away", "\(all.rules)")
        let one = plan(.network(.proxy), claims: [home])
        check(one.rules.first == "IP-CIDR,\(home),wg-home,no-resolve", "the home subnet comes before the user's LAN rules", "\(one.rules)")
    }

    static func refresh() {
        func interval(_ proxy: CustomProxy) -> Int? { HomeAPI.record(proxy).coreDefinition()?["refresh-server-ip-interval"] as? Int }
        let named = saved(conf(allowed: ["0.0.0.0/0"], endpoint: "home.example.com:51820"))
        check(interval(named) == 60, "an endpoint name is looked up every 60 s", "\(String(describing: interval(named)))")
        check(named.yamlLines().contains("    refresh-server-ip-interval: 60"), "also in YAML")
        for endpoint in ["198.51.100.7:51820", "[2001:db8::7]:51820"] {
            check(interval(saved(conf(allowed: ["0.0.0.0/0"], endpoint: endpoint))) == nil, "\(endpoint) needs no lookup")
        }
        for own in [0, 15, 600] {
            var proxy = named
            proxy.wgRefreshServerIpInterval = own
            check(interval(proxy) == own, "the user's own \(own) wins")
        }
        let mixed = saved(conf(allowed: ["10.8.0.0/24"], more: "[Peer]\nPublicKey = \(key("R"))\nAllowedIPs = 10.77.0.0/24\nEndpoint = b.example.com:1"))
        check(interval(mixed) == 60, "a name on the second peer counts")
    }

    /// Files written by build 10 (the phone has one): nothing is lost and the hint shows.
    static func upgrade() {
        var old = saved(conf(allowed: ["0.0.0.0/0, ::/0"], endpoint: "home.example.com:51820"))
        old.name = "old node"
        var object = try! JSONSerialization.jsonObject(with: JSONEncoder().encode([old])) as! [[String: Any]]
        object[0].removeValue(forKey: "wgHomeSubnetDismissed")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wg-home-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(WireGuardInjection.customProxiesFileName)
        try! JSONSerialization.data(withJSONObject: object).write(to: file)
        let nodes = try! JSONDecoder().decode([CustomProxy].self, from: Data(contentsOf: file))
        check(nodes == [old], "the old file reads back unchanged")
        check(nodes.first.map(HomeAPI.asks) == true, "the old node shows the hint")
        check(nodes.first.flatMap(HomeAPI.suggestion) == home, "with the subnet filled in")
        let stored = WireGuardInjection.loadStoredDefinitions(container: folder)
        check(stored.map(\.name) == ["old node"], "the old node still reaches the core")
        check(stored.first?.definition["refresh-server-ip-interval"] as? Int == 60, "the old node follows a new home address too")

        // Skipping is remembered in the file and never reaches the core.
        let skipped = try! JSONDecoder().decode([CustomProxy].self, from: JSONEncoder().encode(nodes.map(HomeAPI.dismiss)))
        check(skipped.first.map { !HomeAPI.asks($0) && $0.wgHomeSubnetDismissedForTest } == true, "skipped: not asked again after a restart")
        check(skipped.first.map { !HomeAPI.asks($0.withType("wireguard")) } == true, "skipped: survives the node form")
        let raw: [[String: Any]] = [["type": "wireguard", "name": "raw", "private-key": key("P"), "public-key": key("Q"),
                                     "server": "home.example.com", "port": 51820, "ip": "10.8.0.2/32", "home-subnet-dismissed": true]]
        try! JSONSerialization.data(withJSONObject: raw).write(to: folder.appendingPathComponent(WireGuardInjection.rawProxiesFileName))
        let core = WireGuardInjection.loadStoredDefinitions(container: folder).first { $0.name == "raw" }?.definition
        check(core != nil && core?["home-subnet-dismissed"] == nil, "the mark on a raw node stays in the app")
        check(core?["refresh-server-ip-interval"] as? Int == 60, "raw nodes follow a new home address too")
    }

    /// Moving the only subnet of a peer must not take the whole raw node out of the core.
    static func rawPeerEmptied() {
#if WG_HOME
        func peer(_ server: String, _ allowed: [String]) -> JSONValue {
            .object(["server": .string(server), "port": .int(51820), "public-key": .string(key("Q")), "allowed-ips": .array(allowed.map(JSONValue.string))])
        }
        let raw: [String: JSONValue] = ["type": .string("wireguard"), "name": .string("raw"), "private-key": .string(key("P")),
                                        "ip": .string("10.8.0.2/32"), "peers": .array([peer("a.example", [home]), peer("b.example", ["10.8.0.0/24"])])]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wg-raw-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func core(_ dict: [String: JSONValue]) -> [[String: Any]]? {
            try! JSONEncoder().encode([JSONValue.object(dict)]).write(to: folder.appendingPathComponent(WireGuardInjection.rawProxiesFileName))
            return WireGuardInjection.loadStoredDefinitions(container: folder).first?.definition["peers"] as? [[String: Any]]
        }
        check(core(raw)?.count == 2, "raw, two peers: both reach the core")
        var moved = raw
        WireGuardHomeSubnet.setPeers(WireGuardHomeSubnet.assigning([home: 1], peers: WireGuardHomeNode(raw: raw).peers)!, onRaw: &moved)
        check(WireGuardHomeNode(raw: moved).peers == [[], ["10.8.0.0/24", home]], "raw: the first peer has nothing left")
        let left = core(moved)
        check(left?.count == 1 && left?.first?["server"] as? String == "b.example"
              && left?.first?["allowed-ips"] as? [String] == ["10.8.0.0/24", home], "raw: the node stays, without the empty peer", "\(left ?? [])")
        // The empty peer is kept in the app, so the subnet can go back.
        var back = moved
        WireGuardHomeSubnet.setPeers(WireGuardHomeSubnet.assigning([home: 0], peers: WireGuardHomeNode(raw: moved).peers)!, onRaw: &back)
        check(core(back)?.count == 2, "raw: moving it back brings both peers back")
        var none = raw
        WireGuardHomeSubnet.setPeers([[], []], onRaw: &none)
        check(core(none) == nil, "raw: no peer with a subnet is still incomplete")
        #if WG_RAW_CHECK
        check(CustomProxyStore.rawWireGuardProblem(.object(moved), replacing: .object(raw)) == nil, "raw: the move can be saved")
        check(CustomProxyStore.rawWireGuardProblem(.object(none), replacing: .object(raw)) != nil, "raw: losing the node is refused")
        check(CustomProxyStore.rawWireGuardProblem(.object(none), replacing: .object(none)) == nil, "raw: an incomplete node can still be edited")
        #else
        check(false, "raw: checked before saving")
        #endif
#endif
    }

    static func endpointHint() {
#if WG_HOME
        check(WireGuardUILogic.endpointNeedsIPv6(ipv6Enabled: false, rcode: 0, answerTypes: []), "no A record, IPv6 off: told")
        check(WireGuardUILogic.endpointNeedsIPv6(ipv6Enabled: false, rcode: 0, answerTypes: [5]), "only an alias, IPv6 off: told")
        check(!WireGuardUILogic.endpointNeedsIPv6(ipv6Enabled: false, rcode: 0, answerTypes: [5, 1]), "an A record: fine")
        check(!WireGuardUILogic.endpointNeedsIPv6(ipv6Enabled: true, rcode: 0, answerTypes: []), "IPv6 on: fine")
        check(!WireGuardUILogic.endpointNeedsIPv6(ipv6Enabled: false, rcode: 3, answerTypes: []), "unknown name: says nothing")
        check(WireGuardUILogic.endpointName("home.example.com") == "home.example.com" && WireGuardUILogic.endpointName("2001:db8::7") == nil
              && WireGuardUILogic.endpointName("198.51.100.7") == nil, "only names are looked up")
#else
        check(false, "an endpoint without IPv4 is explained")
#endif
    }
}

private extension CustomProxy {
#if WG_HOME
    var wgHomeSubnetDismissedForTest: Bool { wgHomeSubnetDismissed == true }
#else
    var wgHomeSubnetDismissedForTest: Bool { false }
#endif
}
