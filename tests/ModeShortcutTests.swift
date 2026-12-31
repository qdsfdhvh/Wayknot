import AppIntents
import Foundation

// Runs the production "switch outbound mode" shortcut against a stand-in for the
// extension and its core. The test script adds the shortcut, OutboundMode and the
// general.json writer verbatim from the app's sources.

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

/// What PacketTunnelProvider and the core do with the two requests. The real core is
/// asked the same in tools/test_three_networks.py (mode_*).
enum FakeTunnel {
    static var profileMode = "rule"
    static var mode = "rule"
    static var rules: [String] = []
    static var methods: [String] = []
    static var refuse: String?

    static func json(_ name: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: ConfigStore.sharedFileURL(name: name)!) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func apply() {
        let plan = NetworkRouting.applyPlan(
            switches: NetworkRouting.decodeSwitches(json: json("routing-switches.json")), mesh: json("mesh.json"),
            proxyMode: json("general.json")?["mode"] as? String ?? "rule", baseRules: [],
            injectableNodeNames: ["home"], profilePath: nil)
        // Without a mode in the overlay the profile's own counts.
        mode = NetworkRouting.applyMode(plan: plan.mode, general: json("general.json")) ?? profileMode
        rules = plan.rules + ["MATCH,PROXY"]
    }

    static func receive(_ data: Data) -> Data {
        let request = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        let method = request["method"] as! String
        methods.append(method)
        if refuse == method { return Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":1,"message":"no"}}"#.utf8) }
        if method == "config.apply" { apply() } else { mode = (request["params"] as! [String: Any])["mode"] as! String }
        return Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
    }

    /// Where a website goes, in the words of the shortcut.
    static var effective: String {
        guard mode == "rule" else { return mode }
        switch rules.first(where: { $0.hasPrefix("MATCH,") }) {
        case "MATCH,GLOBAL": return "global"
        case "MATCH,DIRECT": return "direct"
        default: return "rule"
        }
    }
}

extension TunnelManager {
    func prepare() async throws {}
    func sendProviderMessage(_ data: Data) async throws -> Data { FakeTunnel.receive(data) }
}

@main
struct ModeShortcutTests {
    @MainActor
    static func main() async throws {
        ConfigStore.home = FileManager.default.temporaryDirectory.appendingPathComponent("mode-shortcut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ConfigStore.home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ConfigStore.home) }
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "home", type: "wireguard", server: "vpn.example", port: 51820, wgAllowedIps: ["10.8.0.0/24"])]
        var runs = 0
        for (wireGuard, tailscale) in [(false, false), (false, true), (true, false), (true, true)] {
            for profileMode in ["rule", "global", "direct"] {
                let route: [String: Any] = ["name": "home", "allowedIPs": ["10.8.0.0/24"], "claims": ["10.8.0.0/24"]]
                try write("routing-switches.json", ["proxy": true, "wireguard": wireGuard, "wireguardRoutes": [route], "rest": "proxy"])
                var tailnet = TailnetSettings()
                tailnet.enable = tailscale
                try tailnet.save()
                try write("general.json", ["mode": "rule", "mixedPort": 7890])
                NetworkStore.shared.refresh()
                FakeTunnel.profileMode = profileMode
                FakeTunnel.apply()
                FakeTunnel.mode = NetworkStore.shared.effectiveCoreMode(desired: "rule")
                TunnelManager.shared.isRunning = true
                // Every change between two modes, and back to rule from both others.
                for choice in [ConcordModeChoice.global, .rule, .direct, .rule, .global, .direct, .global, .rule] {
                    let place = "WireGuard \(wireGuard), Tailscale \(tailscale), profile \(profileMode), to \(choice.rawValue)"
                    FakeTunnel.methods = []
                    try await run(choice)
                    expect(FakeTunnel.effective == choice.rawValue, "\(place): traffic goes \(FakeTunnel.effective) after \(FakeTunnel.methods)")
                    expect(FakeTunnel.methods.contains("config.apply") == (wireGuard || tailscale), "\(place): rules sent again: \(FakeTunnel.methods)")
                    let general = FakeTunnel.json("general.json")
                    expect(NetworkRouting.chosenMode(general: general) == choice.rawValue && general?["mixedPort"] as? Int == 7890, "\(place): saved for the next start")
                    // Any later config.apply (a setting, another profile, the next start) keeps it.
                    let live = FakeTunnel.rules
                    FakeTunnel.apply()
                    expect(FakeTunnel.effective == choice.rawValue, "\(place): config sent again, traffic goes \(FakeTunnel.effective)")
                    if wireGuard || tailscale { expect(FakeTunnel.rules == live, "\(place): config sent again, same rules") }
                    runs += 1
                }
            }
        }
        // A refused request or a stopped VPN still saves the choice.
        for refused in ["config.apply", "config.patch"] {
            FakeTunnel.refuse = refused
            try await run(.direct)
            expect(FakeTunnel.json("general.json")?["mode"] as? String == "direct", "refused \(refused): choice saved")
            FakeTunnel.refuse = nil
            try await run(.rule)
            expect(FakeTunnel.effective == "rule", "back to rule after a refused \(refused)")
        }
        TunnelManager.shared.isRunning = false
        FakeTunnel.methods = []
        try await run(.global)
        expect(FakeTunnel.methods.isEmpty && FakeTunnel.json("general.json")?["mode"] as? String == "global", "VPN off: only saved")
        print("PASS: mode shortcut, \(runs) switches across networks and profile modes")
        try testAppMatchesExtension()
    }

    /// Both fixes at once: the app and the extension build the same rules, mode and system routes.
    @MainActor
    static func testAppMatchesExtension() throws {
        let home = "192.168.77.0/24"
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "home", type: "wireguard", server: "vpn.example", port: 51820, wgAllowedIps: ["0.0.0.0/0", home])]
        let route: [String: Any] = ["name": "home", "allowedIPs": ["0.0.0.0/0", home], "claims": [home]]
        try write("tunnel.json", ["ipv6": false, "bypass-private-route": true])
        var cases = 0
        for rest in ["proxy", "wireguard", "direct"] {
            for (wireGuard, tailscale) in [(false, true), (true, false), (true, true)] {
                for subnets in [[], [home], ["10.20.0.0/16"]] {
                    for mode in ["rule", "global", "direct"] {
                        try write("routing-switches.json", ["proxy": true, "wireguard": wireGuard, "wireguardRoutes": [route],
                                                            "rest": rest, "restNode": "home"])
                        var tailnet = TailnetSettings()
                        tailnet.enable = tailscale
                        tailnet.acceptRoutes = true
                        tailnet.controlURL = "https://hs.example.test"
                        try tailnet.save()
                        try JSONEncoder().encode(subnets).write(to: ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName)!)
                        try write("general.json", ["mode": mode])
                        let store = NetworkStore.shared
                        store.refresh()
                        let place = "rest \(rest), WireGuard \(wireGuard), Tailscale \(tailscale) \(subnets), \(mode)"

                        let switches = NetworkRouting.decodeSwitches(json: FakeTunnel.json("routing-switches.json"))
                        let plan = NetworkRouting.applyPlan(
                            switches: switches, mesh: FakeTunnel.json("mesh.json"), proxyMode: mode,
                            baseRules: ["MATCH,PROXY"], injectableNodeNames: ["home"])
                        let app = store.routingPlan(baseRules: ["MATCH,PROXY"], injectableNodeNames: ["home"])
                        expect(app == plan, "\(place): plans differ: \(app) vs \(plan)")
                        expect(store.effectiveCoreMode(desired: mode) == plan.mode ?? mode, "\(place): core mode")

                        let excluded = NetworkRouting.effectiveRouteExclusions(
                            bypassPrivateRoute: true, userExcluded: [],
                            wireGuardCIDRs: NetworkRouting.activeWireGuardCIDRs(switches: switches, injectableNodeNames: ["home"]),
                            tailscaleCIDRs: tailscale ? subnets : [], rest: plan.effectiveRest).cidrs
                        expect(store.desiredRouteExclusions() == excluded,
                               "\(place): routes differ: \(store.desiredRouteExclusions()) vs \(excluded)")
                        // Neither network may lose its addresses to the "keep private ranges out" list.
                        let inside = (wireGuard ? [home] : []) + (tailscale ? subnets + ["100.64.0.0/10"] : [])
                        for cidr in inside {
                            expect(!excluded.contains { NetworkRouting.covers($0, cidr) || NetworkRouting.covers(cidr, $0) },
                                   "\(place): \(cidr) must enter the tunnel: \(excluded)")
                        }
                        // Sign-in pages go direct only while the rest is on the proxy.
                        expect(plan.rules.contains("DOMAIN-SUFFIX,tailscale.com,DIRECT") == (tailscale && rest == "proxy" && mode != "direct"),
                               "\(place): sign-in rule: \(plan.rules)")
                        cases += 1
                    }
                }
            }
        }
        print("PASS: app and extension agree in \(cases) combinations")
    }

    static func run(_ choice: ConcordModeChoice) async throws {
        let intent = SetOutboundModeIntent()
        intent.mode = choice
        _ = try await intent.perform()
    }

    static func write(_ name: String, _ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: ConfigStore.sharedFileURL(name: name)!)
    }
}
