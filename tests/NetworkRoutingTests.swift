import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func route(_ name: String, _ allowedIPs: [String], claims: [String]? = nil) -> WireGuardRoute {
    WireGuardRoute(name: name, allowedIPs: allowedIPs, claims: claims)
}

func plan(proxy: Bool = true, proxyConfigured: Bool = true, wireguard: Bool = false,
          routes: [WireGuardRoute] = [], tailscale: Bool = false, exitNode: String = "",
          rest: RestRoute = .network(.proxy), restNode: String? = nil, mode: String = "rule",
          base: [String] = []) -> NetworkRoutingPlan {
    NetworkRouting.plan(NetworkRoutingInput(
        proxyEnabled: proxy, proxyConfigured: proxyConfigured, wireguardEnabled: wireguard,
        wireguardRoutes: routes, tailscaleEnabled: tailscale, tailscaleExitNode: exitNode,
        rest: rest, restNode: restNode, proxyMode: mode, baseRules: base))
}

func switchesJSON(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

@main
struct NetworkRoutingTests {
    static func main() {
        testMigration()
        testRestMatrix()
        testProxyModes()
        testTailscaleLoginDirect()
        testChosenMode()
        testClaims()
        testOrderingAndDuplicates()
        testBadInput()
        testLegacyProxyOnlyPath()
        testRuleOrderingForNoResolve()
        testCaptureIPv6WhenDisabled()
        testAttribution()
        testRates()
        testAppliedTunnelSettings()
        testTailnetExitFallback()
        testExclusionNormalization()
        print("PASS: network routing migration, rest matrix, proxy modes, Tailscale login, claims, ordering, invalid input, attribution, rates, applied tunnel settings, tailnet exit fallback and exclusion normalization")
    }

    static func testMigration() {
        // Legacy file with wireguard disabled -> proxy.
        let disabled = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": true, "wireguard": false,
            "wireguardRoutes": [["name": "home", "allowedIPs": ["0.0.0.0/0", "::/0"]]],
        ]))
        expect(disabled.rest == .network(.proxy) && disabled.restNode == nil, "disabled wg migrates to proxy")

        // WireGuard on + IPv4 default only -> wireguard + that node (correction: ::/0 not required).
        let v4Only = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": true, "wireguard": true,
            "wireguardRoutes": [["name": "home", "allowedIPs": ["0.0.0.0/0"]]],
        ]))
        expect(v4Only.rest == .network(.wireguard) && v4Only.restNode == "home", "v4 default migrates to wireguard+node")

        // Both defaults -> same node.
        let both = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": true, "wireguard": true,
            "wireguardRoutes": [["name": "home", "allowedIPs": ["0.0.0.0/0", "::/0"]]],
        ]))
        expect(both.rest == .network(.wireguard) && both.restNode == "home", "both defaults migrate to wireguard+node")

        // Only ::/0 -> proxy.
        let v6Only = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": true, "wireguard": true,
            "wireguardRoutes": [["name": "v6", "allowedIPs": ["::/0"]]],
        ]))
        expect(v6Only.rest == .network(.proxy) && v6Only.restNode == nil, "v6-only default migrates to proxy")

        // First node with 0.0.0.0/0 wins even if an earlier node has ::/0 or a specific range.
        let firstV4 = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": true, "wireguard": true,
            "wireguardRoutes": [
                ["name": "office", "allowedIPs": ["10.0.0.0/8"]],
                ["name": "v6", "allowedIPs": ["::/0"]],
                ["name": "full", "allowedIPs": ["0.0.0.0/0"]],
                ["name": "later", "allowedIPs": ["0.0.0.0/0"]],
            ],
        ]))
        expect(firstV4.rest == .network(.wireguard) && firstV4.restNode == "full", "first v4-default node wins")

        // No default routes -> proxy.
        let none = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": false, "wireguard": true,
            "wireguardRoutes": [["name": "office", "allowedIPs": ["10.0.0.0/8"]]],
        ]))
        expect(none.rest == .network(.proxy) && none.restNode == nil, "no default migrates to proxy")

        // New file rest/restNode and claims survive; allowedIPs stay untouched.
        let modern = NetworkRouting.decodeSwitches(from: switchesJSON([
            "proxy": false, "wireguard": true,
            "wireguardRoutes": [["name": "home", "allowedIPs": ["0.0.0.0/0", "::/0"], "claims": ["10.9.0.0/24"]]],
            "rest": "direct", "restNode": "home",
        ]))
        expect(modern.rest == .direct, "explicit rest preserved")
        expect(modern.wireguardRoutes.first?.allowedIPs == ["0.0.0.0/0", "::/0"], "allowedIPs kept verbatim")
        expect(modern.wireguardRoutes.first?.claims == ["10.9.0.0/24"], "claims parsed")
        let encoded = NetworkRouting.encodeSwitches(modern)!
        let round = NetworkRouting.decodeSwitches(from: encoded)
        expect(round == modern, "switches encode/decode roundtrip")

        // Missing keys fall back to old defaults.
        let empty = NetworkRouting.decodeSwitches(from: nil)
        expect(empty.proxyEnabled && !empty.wireguardEnabled && empty.rest == .network(.proxy), "missing file defaults")
    }

    static func testRestMatrix() {
        let routes = [route("home", ["0.0.0.0/0", "::/0"], claims: ["10.8.0.0/24"])]
        let rests: [RestRoute] = [.direct, .network(.proxy), .network(.tailscale), .network(.wireguard)]

        // 4 rests × all 8 switch combinations.
        for proxy in [false, true] {
            for wireguard in [false, true] {
                for tailscale in [false, true] {
                    for rest in rests {
                        let result = plan(proxy: proxy, wireguard: wireguard, routes: routes,
                                          tailscale: tailscale, exitNode: tailscale ? "mac-mini" : "",
                                          rest: rest, restNode: "home", base: ["DOMAIN,example.com,DIRECT"])
                        let expected: RestRoute
                        switch rest {
                        case .direct: expected = .direct
                        case .network(.proxy): expected = proxy ? .network(.proxy) : .direct
                        case .network(.tailscale): expected = tailscale ? .network(.tailscale) : .direct
                        case .network(.wireguard): expected = wireguard ? .network(.wireguard) : .direct
                        }
                        expect(result.effectiveRest == expected, "effectiveRest \(rest) p=\(proxy) w=\(wireguard) t=\(tailscale): \(result.effectiveRest)")
                        switch result.effectiveRest {
                        case .network(.tailscale):
                            expect(result.rules.last == "MATCH,TAILSCALE" && result.mode == "rule", "tailscale final rule")
                        case .network(.wireguard):
                            expect(result.rules.last == "MATCH,home" && result.mode == "rule", "wireguard final rule")
                        case .network(.proxy):
                            let login = tailscale ? ["DOMAIN-SUFFIX,tailscale.com,DIRECT"] : []
                            if wireguard {
                                expect(result.mode == "rule"
                                       && result.rules == ["IP-CIDR,10.8.0.0/24,home,no-resolve"] + login + ["DOMAIN,example.com,DIRECT", "IP-CIDR,10.8.0.0/24,home"],
                                       "proxy rest with WG claims: \(result.rules)")
                            } else {
                                expect(result.mode == nil && result.rules == login + ["DOMAIN,example.com,DIRECT"], "proxy-only legacy path")
                            }
                        case .direct:
                            expect(result.rules.last == "MATCH,DIRECT" && result.mode == "rule", "direct final rule")
                        }
                    }
                }
            }
        }

        // Selected network configured but disabled -> direct (UI must show direct).
        expect(plan(proxy: false, rest: .network(.proxy)).effectiveRest == .direct, "disabled proxy -> direct")
        expect(plan(proxy: true, wireguard: false, routes: routes, rest: .network(.wireguard), restNode: "home").effectiveRest == .direct, "disabled wg -> direct")

        // Tailscale needs an exit node.
        let noExit = plan(tailscale: true, exitNode: "", rest: .network(.tailscale))
        expect(noExit.effectiveRest == .direct && noExit.rules == ["MATCH,DIRECT"], "tailscale without exit node -> direct")
        let exit = plan(tailscale: true, exitNode: "mac-mini", rest: .network(.tailscale))
        expect(exit.effectiveRest == .network(.tailscale) && exit.rules == ["MATCH,TAILSCALE"], "tailscale with exit node")

        // WireGuard rest needs an existing node; IPv4-only node still gets MATCH (catches IPv6 too).
        let v4Only = [route("v4", ["0.0.0.0/0"])]
        let wg = plan(wireguard: true, routes: v4Only, rest: .network(.wireguard), restNode: "v4")
        expect(wg.effectiveRest == .network(.wireguard) && wg.rules == ["MATCH,v4"], "v4-only WG rest uses MATCH: \(wg.rules)")
        let missingNode = plan(wireguard: true, routes: routes, rest: .network(.wireguard), restNode: "gone")
        expect(missingNode.effectiveRest == .direct && missingNode.rules == ["IP-CIDR,10.8.0.0/24,home,no-resolve", "IP-CIDR,10.8.0.0/24,home", "MATCH,DIRECT"], "missing WG rest node -> direct (specific claims stay)")
        let nilNode = plan(wireguard: true, routes: routes, rest: .network(.wireguard), restNode: nil)
        expect(nilNode.effectiveRest == .network(.wireguard) && nilNode.rules.last == "MATCH,home", "nil rest node defaults to first node")

        // Proxy configured false -> direct even if switch on.
        let unconfigured = plan(proxy: true, proxyConfigured: false, rest: .network(.proxy))
        expect(unconfigured.effectiveRest == .direct && unconfigured.rules == ["MATCH,DIRECT"], "unconfigured proxy -> direct")
    }

    static func testProxyModes() {
        let routes = [route("home", ["0.0.0.0/0"], claims: ["10.8.0.0/24"])]
        let base = ["DOMAIN,a.test,PROXY"]
        let rule = plan(wireguard: true, routes: routes, rest: .network(.proxy), mode: "rule", base: base)
        expect(rule.mode == "rule" && rule.rules == ["IP-CIDR,10.8.0.0/24,home,no-resolve"] + base + ["IP-CIDR,10.8.0.0/24,home"], "rule mode keeps base rules after no-resolve claims and resolves before match")
        let global = plan(wireguard: true, routes: routes, rest: .network(.proxy), mode: "global", base: base)
        expect(global.mode == "rule" && global.rules == ["IP-CIDR,10.8.0.0/24,home,no-resolve", "IP-CIDR,10.8.0.0/24,home", "MATCH,GLOBAL"], "global mode")
        let direct = plan(wireguard: true, routes: routes, rest: .network(.proxy), mode: "direct", base: base)
        expect(direct.mode == "rule" && direct.rules == ["IP-CIDR,10.8.0.0/24,home,no-resolve", "IP-CIDR,10.8.0.0/24,home", "MATCH,DIRECT"], "direct mode")

        // Proxy-only path is identical to before in every mode: mode nil, base rules untouched.
        for mode in ["rule", "global", "direct"] {
            let legacy = plan(wireguard: false, rest: .network(.proxy), mode: mode, base: base)
            expect(legacy.mode == nil && legacy.rules == base && legacy.effectiveRest == .network(.proxy), "legacy proxy path mode \(mode)")
        }
    }

    /// Tailscale's sign-in and admin pages must not depend on the proxy.
    static func testTailscaleLoginDirect() {
        let login = "DOMAIN-SUFFIX,tailscale.com,DIRECT"
        let base = ["DOMAIN,a.test,PROXY", "MATCH,PROXY"]
        let wgRoute: [String: Any] = ["name": "home", "allowedIPs": ["10.8.0.0/24"], "claims": ["10.8.0.0/24"]]
        let wgLiteral = "IP-CIDR,10.8.0.0/24,home,no-resolve", wgResolved = "IP-CIDR,10.8.0.0/24,home"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Same entry point as the extension: switches + mesh.json + profile file.
        func apply(proxy: Bool = true, wg: Bool = false, ts: Bool = true, control: String = "",
                   mode: String = "rule", base: [String] = base, profile: String? = nil) -> NetworkRoutingPlan {
            var path: String?
            if let profile {
                let file = directory.appendingPathComponent(UUID().uuidString)
                try! profile.write(to: file, atomically: true, encoding: .utf8)
                path = file.path
            }
            return NetworkRouting.applyPlan(
                switches: NetworkRouting.decodeSwitches(json: [
                    "proxy": proxy, "wireguard": wg, "wireguardRoutes": [wgRoute], "rest": "proxy"]),
                mesh: ["tailscale": ["enable": ts, "control-url": control]],
                proxyMode: mode, baseRules: base, injectableNodeNames: ["home"], profilePath: path)
        }

        // Rule mode: first in line, everything else as before; the mode is not taken over.
        let rule = apply()
        expect(rule.mode == nil && rule.rules == [login] + base, "tailscale login direct in rule mode: \(rule)")
        // Global mode ignores rules, so it becomes rule mode + MATCH,GLOBAL.
        let global = apply(mode: "global")
        expect(global.mode == "rule" && global.rules == [login, "MATCH,GLOBAL"], "tailscale login direct in global mode: \(global)")
        // Direct mode is untouched.
        let direct = apply(mode: "direct")
        expect(direct.mode == nil && direct.rules == base, "direct mode untouched: \(direct)")

        // All three networks on. Addresses inside a WireGuard network stay there.
        let all = apply(wg: true)
        expect(all.mode == "rule" && all.rules == [wgLiteral, login, "DOMAIN,a.test,PROXY", wgResolved, "MATCH,PROXY"], "all three, rule: \(all)")
        let allGlobal = apply(wg: true, mode: "global")
        expect(allGlobal.mode == "rule" && allGlobal.rules == [wgLiteral, login, wgResolved, "MATCH,GLOBAL"], "all three, global: \(allGlobal)")
        let allDirect = apply(wg: true, mode: "direct")
        expect(allDirect.rules == [wgLiteral, wgResolved, "MATCH,DIRECT"], "all three, direct: \(allDirect)")

        // Tailscale off, or the rest already direct: exactly the old output.
        for mode in ["rule", "global", "direct"] {
            let off = apply(ts: false, control: "https://hs.example.test", mode: mode)
            expect(off.mode == nil && off.rules == base, "tailscale off, \(mode): \(off)")
            let only = apply(proxy: false, mode: mode)
            expect(only.mode == "rule" && only.rules == ["MATCH,DIRECT"], "tailscale only, \(mode): \(only)")
        }
        expect(apply(wg: true, ts: false).rules == [wgLiteral, "DOMAIN,a.test,PROXY", wgResolved, "MATCH,PROXY"], "tailscale off with WireGuard")

        // Self-hosted control server.
        for (url, extra) in [
            ("https://hs.example.test", ["DOMAIN,hs.example.test,DIRECT"]),
            (" HTTPS://HS.Example.test:8443/path ", ["DOMAIN,hs.example.test,DIRECT"]),
            ("hs.example.test:8080", ["DOMAIN,hs.example.test,DIRECT"]),
            ("http://203.0.113.7:8080", ["IP-CIDR,203.0.113.7/32,DIRECT,no-resolve"]),
            ("http://[2001:db8::7]:8080", ["IP-CIDR6,2001:db8::7/128,DIRECT,no-resolve"]),
            ("https://controlplane.tailscale.com", []),
            ("", []), ("http://", []), ("https://a,b.test", []),
        ] as [(String, [String])] {
            let own = apply(control: url)
            // A name goes behind the user's added rules, an address stays in front.
            let isName = extra.first?.hasPrefix("DOMAIN") == true
            expect(own.rules == (isName ? [login, base[0]] + extra + [base[1]] : [login] + extra + base), "control server \(url): \(own.rules)")
            let ownGlobal = apply(control: url, mode: "global")
            expect(ownGlobal.rules == [login] + extra + ["MATCH,GLOBAL"], "control server \(url), global: \(ownGlobal.rules)")
        }

        // The user's own rules for these hosts win, wherever they are written.
        let control = "https://hs.example.test"
        let ownRule = "DOMAIN,hs.example.test,DIRECT"
        for line in ["DOMAIN-SUFFIX,tailscale.com,PROXY", "domain-suffix , Tailscale.com , PROXY",
                     "DOMAIN,login.tailscale.com,PROXY", "DOMAIN-WILDCARD,*.tailscale.com,PROXY",
                     "DOMAIN-SUFFIX,.tailscale.com,PROXY", "DOMAIN-KEYWORD,tailscale.com,PROXY",
                     "DOMAIN-REGEX,^login\\.tailscale\\.com$,PROXY",
                     "AND,((DOMAIN-SUFFIX,tailscale.com),(NETWORK,UDP)),REJECT"] {
            let added = apply(control: control, base: [line] + base)
            expect(added.rules == [line, base[0], ownRule, base[1]], "added rule kept: \(line): \(added.rules)")
            for profile in ["mode: rule\nrules:\n  - \(line)\n  - MATCH,PROXY\n",
                            "rules:\r\n- '\(line)' # note\r\n- MATCH,PROXY\r\n",
                            "rules: ['DOMAIN,b.test,DIRECT', '\(line)', 'MATCH,PROXY']\nmode: rule\n"] {
                let own = apply(control: control, profile: profile)
                expect(own.rules == [base[0], ownRule, base[1]], "profile rule kept: \(profile): \(own.rules)")
            }
        }
        let ownControl = apply(control: control, profile: "rules:\n  - DOMAIN,hs.example.test,PROXY\n")
        expect(ownControl.rules == [login] + base, "profile rule for the control server kept: \(ownControl.rules)")
        let ownIP = apply(control: "http://203.0.113.7", profile: "rules:\n  - IP-CIDR,203.0.113.7/32,PROXY,no-resolve\n")
        expect(ownIP.rules == [login] + base, "profile rule for the control address kept: \(ownIP.rules)")

        // Nothing else counts as the user's rule for these hosts.
        for line in ["MATCH,PROXY", "GEOSITE,tailscale,PROXY", "RULE-SET,tailscale.com,PROXY", "DOMAIN-SUFFIX,com,PROXY",
                     "DOMAIN-SUFFIX,nottailscale.com,PROXY", "DOMAIN-SUFFIX,tailscale.com.example.test,PROXY",
                     "DOMAIN-KEYWORD,tail,PROXY", "DOMAIN,a.test,tailscale.com", "PROCESS-NAME,tailscale.com,PROXY",
                     "DOMAIN-SUFFIX,ample.test,PROXY", "DOMAIN,example.test,PROXY", "IP-CIDR,203.0.113.0/24,PROXY",
                     "SRC-IP-CIDR,203.0.113.7/32,PROXY", "DOMAIN,b.test,DIRECT # DOMAIN,login.tailscale.com,PROXY"] {
            let other = apply(control: control, profile: "rules:\n  - \(line)\n")
            expect(other.rules == [login, base[0], ownRule, base[1]], "not a rule for these hosts: \(line): \(other.rules)")
            let address = apply(control: "http://203.0.113.7", profile: "rules:\n  - \(line)\n")
            expect(address.rules.count == 2 + base.count, "not a rule for this address: \(line): \(address.rules)")
        }
        // A self-hosted server shares its domain with the user's other hosts: a rule for the
        // domain holds it too, and so does a WireGuard network its name resolves into.
        for line in ["DOMAIN-SUFFIX,example.test,home", "domain-suffix , .Example.test , home", "DOMAIN-SUFFIX,+.example.test,home",
                     "DOMAIN-WILDCARD,*.example.test,home"] {
            for wg in [false, true] {
                let wide = apply(wg: wg, control: control, profile: "rules:\n  - \(line)\n")
                expect(!wide.rules.contains(ownRule) && wide.rules.contains(login), "domain rule holds the control server: \(line): \(wide.rules)")
            }
        }
        let deep = apply(control: "https://vpn.hs.example.test", profile: "rules:\n  - DOMAIN-SUFFIX,example.test,home\n")
        expect(deep.rules == [login] + base, "a grandparent domain counts: \(deep.rules)")
        let addedWide = apply(control: control, base: ["DOMAIN-SUFFIX,example.test,home"] + base)
        expect(addedWide.rules == [login, "DOMAIN-SUFFIX,example.test,home"] + base, "added domain rule wins: \(addedWide.rules)")
        let allOwn = apply(wg: true, control: control)
        expect(allOwn.rules == [wgLiteral, login, base[0], wgResolved, ownRule, base[1]], "all three, control server after WireGuard: \(allOwn.rules)")
        let allIP = apply(wg: true, control: "http://203.0.113.7")
        expect(allIP.rules == [wgLiteral, login, "IP-CIDR,203.0.113.7/32,DIRECT,no-resolve", base[0], wgResolved, base[1]],
               "all three, control address before anything is looked up: \(allIP.rules)")
        let allOwnGlobal = apply(wg: true, control: control, mode: "global")
        expect(allOwnGlobal.rules == [wgLiteral, login, wgResolved, ownRule, "MATCH,GLOBAL"], "all three, global, control server: \(allOwnGlobal.rules)")

        let elsewhere = apply(profile: """
            dns:
              nameserver-policy:
                "DOMAIN,login.tailscale.com,PROXY": 192.0.2.1
            rules:
              # - DOMAIN,login.tailscale.com,PROXY
              - MATCH,PROXY
            """)
        expect(elsewhere.rules == [login] + base, "comments and other sections are not rules: \(elsewhere.rules)")

        // Global mode never reads the user's rules. The mode must not depend on them
        // (the app asks for it without the profile); a rule to DIRECT agrees with ours.
        let globalProxy = apply(mode: "global", profile: "rules:\n  - DOMAIN-SUFFIX,tailscale.com,PROXY\n")
        expect(globalProxy.mode == "rule" && globalProxy.rules == ["MATCH,GLOBAL"], "global keeps a proxied login: \(globalProxy)")
        let globalDirect = apply(mode: "global", profile: "rules:\n  - DOMAIN-SUFFIX,tailscale.com,DIRECT\n")
        expect(globalDirect.rules == [login, "MATCH,GLOBAL"], "global honours a direct login: \(globalDirect)")
    }

    /// Which mode goes into every config.apply.
    static func testChosenMode() {
        for mode in ["rule", "global", "direct"] {
            expect(NetworkRouting.chosenMode(general: ["mode": mode, "modeChosen": true]) == mode, "picked \(mode)")
            expect(NetworkRouting.chosenMode(general: ["mode": mode, "modeChosen": false]) == nil, "\(mode) taken from the profile")
            expect(NetworkRouting.applyMode(plan: "rule", general: ["mode": mode, "modeChosen": true]) == "rule", "the routing plan wins over \(mode)")
        }
        // Files of build 10 and earlier: "rule" is also the default, so it says nothing.
        expect(NetworkRouting.chosenMode(general: ["mode": "rule", "mixedPort": 7890]) == nil, "old rule: as before")
        expect(NetworkRouting.chosenMode(general: ["mode": "global"]) == "global", "old global stays")
        expect(NetworkRouting.chosenMode(general: ["mode": "direct"]) == "direct", "old direct stays")
        for general in [nil, [:], ["mode": "", "modeChosen": true], ["mode": "script", "modeChosen": true]] as [[String: Any]?] {
            expect(NetworkRouting.applyMode(plan: nil, general: general) == nil, "no usable mode: the profile's own")
        }
    }

    static func testClaims() {
        let base = ["DOMAIN,a.test,PROXY"]
        let withClaims = plan(wireguard: true, routes: [
            route("corp", ["0.0.0.0/0", "::/0"], claims: ["10.20.0.0/16"]),
        ], rest: .network(.proxy), base: base)
        expect(withClaims.rules == ["IP-CIDR,10.20.0.0/16,corp,no-resolve"] + base + ["IP-CIDR,10.20.0.0/16,corp"], "explicit claims emit rules")

        let withoutClaims = plan(wireguard: true, routes: [
            route("full", ["0.0.0.0/0", "::/0"]),
        ], rest: .network(.proxy), base: base)
        expect(withoutClaims.mode == nil && withoutClaims.rules == base, "defaults-only route has no claims -> legacy path")

        let cutDefaults = plan(wireguard: true, routes: [
            route("home", ["0.0.0.0/0", "::/0"], claims: []),
        ], rest: .network(.proxy), base: base)
        expect(cutDefaults.mode == nil && cutDefaults.rules == base, "explicit empty claims disables default claims")

        let derived = plan(wireguard: true, routes: [
            route("office", ["0.0.0.0/0", "10.1.0.0/16", "fd00::/64"]),
        ], rest: .network(.proxy), base: [])
        expect(derived.rules == ["IP-CIDR6,fd00::/64,office,no-resolve", "IP-CIDR,10.1.0.0/16,office,no-resolve", "IP-CIDR6,fd00::/64,office", "IP-CIDR,10.1.0.0/16,office"], "claims derived from non-zero prefixes: \(derived.rules)")

        // Rest wireguard still uses MATCH even with claims present.
        let wgRest = plan(wireguard: true, routes: [
            route("office", ["10.1.0.0/16"], claims: ["10.1.0.0/16"]),
        ], rest: .network(.wireguard), restNode: "office")
        expect(wgRest.rules == ["IP-CIDR,10.1.0.0/16,office,no-resolve", "IP-CIDR,10.1.0.0/16,office", "MATCH,office"], "claims then MATCH node")
    }

    static func testOrderingAndDuplicates() {
        let routes = [
            route("a", ["10.0.0.0/8", "10.1.0.0/16", "172.16.0.0/12"]),
            route("b", ["192.168.0.0/16", "10.1.0.0/16", "fd00::/64", "10.1.2.3/16"]),
        ]
        let result = plan(wireguard: true, routes: routes, rest: .network(.proxy))
        expect(result.rules == [
            "IP-CIDR6,fd00::/64,b,no-resolve",
            "IP-CIDR,10.1.0.0/16,a,no-resolve",
            "IP-CIDR,192.168.0.0/16,b,no-resolve",
            "IP-CIDR,172.16.0.0/12,a,no-resolve",
            "IP-CIDR,10.0.0.0/8,a,no-resolve",
            "IP-CIDR6,fd00::/64,b",
            "IP-CIDR,10.1.0.0/16,a",
            "IP-CIDR,192.168.0.0/16,b",
            "IP-CIDR,172.16.0.0/12,a",
            "IP-CIDR,10.0.0.0/8,a",
        ], "prefix order desc, ties list order, duplicates removed: \(result.rules)")
    }

    static func testBadInput() {
        let routes = [
            route("", ["10.0.0.0/8"]),
            route("bad,name", ["10.1.0.0/16"]),
            route("multi\nline", ["10.2.0.0/16"]),
            route("ok", ["not-a-cidr", "10.0.0.0/33", "10.0.0.0/8", "::/129", "::/-1", "10.3.0.0/16", "10.3.0.0/16", "example.com/24"]),
        ]
        let result = plan(wireguard: true, routes: routes, rest: .network(.proxy))
        expect(result.rules == ["IP-CIDR,10.3.0.0/16,ok,no-resolve", "IP-CIDR,10.0.0.0/8,ok,no-resolve", "IP-CIDR,10.3.0.0/16,ok", "IP-CIDR,10.0.0.0/8,ok"], "invalid names/cidrs skipped and duplicates removed: \(result.rules)")
        for line in result.rules {
            expect(!line.contains("\n") && line.split(separator: ",").count >= 3, "well-formed rule: \(line)")
        }

        // Bad rest node cannot be chosen; comma node is never usable.
        let badNode = plan(wireguard: true, routes: [route("bad,name", ["0.0.0.0/0"])], rest: .network(.wireguard), restNode: "bad,name")
        expect(badNode.effectiveRest == .direct && badNode.rules == ["MATCH,DIRECT"], "comma node cannot take rest")

        // Invalid explicit claims are dropped.
        let badClaims = plan(wireguard: true, routes: [
            route("ok", ["0.0.0.0/0"], claims: ["bad", "10.5.0.0/16", "10.5.0.0/16", "0.0.0.0/0"]),
        ], rest: .network(.proxy))
        expect(badClaims.rules == ["IP-CIDR,10.5.0.0/16,ok,no-resolve", "IP-CIDR,10.5.0.0/16,ok"], "bad claims dropped, default skipped, duplicate removed: \(badClaims.rules)")

        let names = NetworkRouting.usableWireGuardNodeNames(in: routes)
        expect(names == ["ok"], "usable node names excludes invalid names")
    }

    static func testLegacyProxyOnlyPath() {
        let base = ["IP-CIDR,192.168.1.0/24,DIRECT", "MATCH,PROXY"]
        let p = plan(proxy: true, wireguard: false, rest: .network(.proxy), base: base)
        expect(p.mode == nil && p.rules == base, "exact legacy output")
        let empty = plan(proxy: true, rest: .network(.proxy), base: [])
        expect(empty.mode == nil && empty.rules.isEmpty, "empty baseRules stays empty")
    }

    static func testRuleOrderingForNoResolve() {
        let routes = [route("home", ["0.0.0.0/0"], claims: ["10.8.0.0/24"])]
        let base = ["DOMAIN,a.test,PROXY", "MATCH,PROXY"]
        let p = plan(wireguard: true, routes: routes, rest: .network(.proxy), base: base)
        expect(p.rules == [
            "IP-CIDR,10.8.0.0/24,home,no-resolve",
            "DOMAIN,a.test,PROXY",
            "IP-CIDR,10.8.0.0/24,home",
            "MATCH,PROXY",
        ], "no-resolve first, resolving copy directly before final MATCH: \(p.rules)")
        let noResolve = p.rules.firstIndex(of: "IP-CIDR,10.8.0.0/24,home,no-resolve")!
        let domain = p.rules.firstIndex(of: "DOMAIN,a.test,PROXY")!
        let resolving = p.rules.firstIndex(of: "IP-CIDR,10.8.0.0/24,home")!
        let match = p.rules.firstIndex(of: "MATCH,PROXY")!
        expect(noResolve < domain && domain < resolving && resolving + 1 == match, "rule ordering indexes")
    }

    static func testCaptureIPv6WhenDisabled() {
        expect(NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.wireguard)), "wireguard captures IPv6")
        expect(NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.tailscale)), "tailscale captures IPv6")
        expect(!NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.proxy)), "proxy unchanged")
        expect(!NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .direct), "direct unchanged")
    }

    static func testAttribution() {
        let wg: Set<String> = ["home", "公司"]
        expect(NetworkAttribution.classify(proxy: "TAILSCALE", chains: [], wireGuardNodes: wg) == .network(.tailscale), "TAILSCALE")
        expect(NetworkAttribution.classify(proxy: "PROXY", chains: ["TAILSCALE", "PROXY"], wireGuardNodes: wg) == .network(.tailscale), "TAILSCALE leaf")
        expect(NetworkAttribution.classify(proxy: "PROXY", chains: ["公司", "PROXY"], wireGuardNodes: wg) == .network(.wireguard), "WG node inside proxy group")
        expect(NetworkAttribution.classify(proxy: "DIRECT", chains: [], wireGuardNodes: wg) == .direct, "DIRECT")
        expect(NetworkAttribution.classify(proxy: "REJECT", chains: [], wireGuardNodes: wg) == .reject, "REJECT")
        for reject in ["REJECT-DROP", "REJECT-TINYGIF", "REJECT-VIDEO", "reject"] {
            expect(NetworkAttribution.classify(proxy: reject, chains: [], wireGuardNodes: wg) == .reject, "REJECT class \(reject)")
        }
        expect(NetworkAttribution.classify(proxy: "HK 01", chains: [], wireGuardNodes: wg) == .network(.proxy), "other -> proxy")
        expect(NetworkAttribution.classify(proxy: nil, chains: [], wireGuardNodes: wg) == .network(.proxy), "empty -> proxy")
        expect(NetworkAttribution.classify(proxy: "DIRECT", chains: ["公司"], wireGuardNodes: wg) == .network(.wireguard), "chains leaf wins over proxy")

        expect(NetworkAttribution.classifyUsage(node: "home", direct: false, wireGuardNodes: wg) == .network(.wireguard), "usage WG")
        expect(NetworkAttribution.classifyUsage(node: "anything", direct: true, wireGuardNodes: wg) == .direct, "usage direct flag")
        expect(NetworkAttribution.classifyUsage(node: "TAILSCALE", direct: false, wireGuardNodes: wg) == .network(.tailscale), "usage TS")
        expect(NetworkAttribution.classifyUsage(node: "REJECT-DROP", direct: false, wireGuardNodes: wg) == .reject, "usage reject")
        expect(NetworkAttribution.classifyUsage(node: "HK 01", direct: false, wireGuardNodes: wg) == .network(.proxy), "usage proxy")
    }

    static func testTailnetExitFallback() {
        let cleared = plan(proxy: true, proxyConfigured: true, tailscale: true,
                           exitNode: "", rest: .network(.tailscale))
        expect(cleared.effectiveRest == .direct, "cleared tailscale exit falls back to direct per effectiveRest")
        expect(NetworkRouting.tailnetExitClearedFallback(selected: .network(.tailscale),
                                                         effective: cleared.effectiveRest) == .direct,
               "fallback helper returns effective rest")
        let direct = plan(proxy: false, proxyConfigured: false, tailscale: true,
                          exitNode: "", rest: .network(.tailscale))
        expect(direct.effectiveRest == .direct, "no other network falls back direct")
        let active = plan(proxy: true, proxyConfigured: true, tailscale: true,
                          exitNode: "peer", rest: .network(.tailscale))
        expect(active.effectiveRest == .network(.tailscale), "exit node keeps tailscale rest")
        expect(NetworkRouting.tailnetExitClearedFallback(selected: .network(.tailscale),
                                                         effective: active.effectiveRest) == nil,
               "no fallback while exit node selected")
    }

    static func testRates() {
        let sample = NetworkAttribution.ConnectionSample.init(id:up:down:kind:)
        let first = [sample(1, 100, 1000, .network(.proxy))]
        // First sample -> all zero.
        let zero = NetworkAttribution.rates(previous: nil, current: first, interval: 1)
        for kind in NetworkAttribution.Kind.allKinds {
            expect(zero[kind]?.up == 0 && zero[kind]?.down == 0, "first sample zero for \(kind)")
        }

        // Normal deltas across two interval samples, per kind.
        let prev = [
            sample(1, 100, 1000, .network(.proxy)),
            sample(2, 10, 20, .network(.tailscale)),
            sample(3, 50, 50, .network(.wireguard)),
        ]
        let cur = [
            sample(1, 300, 3000, .network(.proxy)),
            sample(2, 20, 40, .network(.tailscale)),
            sample(3, 50, 50, .network(.wireguard)),
            sample(4, 0, 500, .direct), // new connection after first sample
        ]
        let r = NetworkAttribution.rates(previous: prev, current: cur, interval: 2)
        expect(r[.network(.proxy)] == NetworkAttribution.Rate(up: 100, down: 1000), "proxy rate")
        expect(r[.network(.tailscale)] == NetworkAttribution.Rate(up: 5, down: 10), "ts rate")
        expect(r[.network(.wireguard)] == NetworkAttribution.Rate(up: 0, down: 0), "wg unchanged")
        expect(r[.direct] == NetworkAttribution.Rate(up: 0, down: 250), "new connection counted")

        // Closed connection: absent from current, no negative, others still counted.
        let closed = NetworkAttribution.rates(previous: prev, current: [sample(1, 300, 3000, .network(.proxy))], interval: 1)
        expect(closed[.network(.tailscale)] == NetworkAttribution.Rate(up: 0, down: 0), "closed connection dropped")
        expect(closed[.network(.proxy)] == NetworkAttribution.Rate(up: 200, down: 2000), "open connection counted with closed one absent")

        // Counter rollback -> 0, not negative or huge.
        let rollback = NetworkAttribution.rates(previous: [
            sample(1, 500, 5000, .network(.proxy)),
            sample(2, 100, 200, .network(.proxy)),
        ], current: [
            sample(1, 100, 1000, .network(.proxy)),
            sample(2, 150, 250, .network(.proxy)),
        ], interval: 1)
        expect(rollback[.network(.proxy)] == NetworkAttribution.Rate(up: 50, down: 50), "rollback clamped to zero")

        // Invalid intervals -> zero, no divide-by-zero.
        for interval in [0.0, -1.0, .nan, .infinity] {
            let z = NetworkAttribution.rates(previous: prev, current: cur, interval: interval)
            for kind in NetworkAttribution.Kind.allKinds {
                expect(z[kind]?.up == 0 && z[kind]?.down == 0, "invalid interval \(interval) zero")
            }
        }

        // Negative counters clamped; duplicate ids not double-counted.
        let dup = NetworkAttribution.rates(previous: [sample(1, -10, -20, .network(.proxy))], current: [
            sample(1, 90, 80, .network(.proxy)),
            sample(1, 90, 80, .network(.proxy)),
        ], interval: 1)
        expect(dup[.network(.proxy)] == NetworkAttribution.Rate(up: 90, down: 80), "negative previous clamped and duplicate id once")
    }


    static func testExclusionNormalization() {
        let result = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: false,
            userExcluded: ["abc:/64", " 192.168.1.5 ", "2001:db8::1", "10.0.0.9/24", "192.168.1.5/32", "   "],
            wireGuardCIDRs: [], tailscaleCIDRs: [])
        expect(result.cidrs == ["192.168.1.5/32", "2001:db8::1/128", "10.0.0.0/24"],
               "bare IPs and invalid exclusions normalized: \(result.cidrs)")
        expect(result.warnings.contains(where: { $0 == "network.route.invalid" || ($0.contains("abc:/64") && $0.contains("无效")) }),
               "invalid exclusion warning: \(result.warnings)")
        expect(NetworkRouting.normalizedUserExclusionCIDR("abc:/64") == nil,
               "invalid CIDR rejected by shared parser")
        expect(NetworkRouting.normalizedUserExclusionCIDR("192.168.1.5") == "192.168.1.5/32",
               "bare IPv4 becomes /32")
        expect(NetworkRouting.normalizedUserExclusionCIDR("fd00::1") == "fd00::1/128",
               "bare IPv6 becomes /128")

        // Generated exclusions and the decoded file must compare equal, so a
        // malformed legacy entry can no longer trigger a reconnect loop.
        let encoded = NetworkRouting.encodeCIDRList(result.cidrs + ["abc:/64", "192.168.1.5"])!
        let decoded = NetworkRouting.decodeCIDRList(from: encoded)
        expect(decoded == result.cidrs, "decode normalizes/drops exactly like generation: \(decoded)")

        let legacy = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: false, userExcluded: ["abc:/64", "192.168.1.5"],
            wireGuardCIDRs: [], tailscaleCIDRs: [])
        let roundTrip = NetworkRouting.AppliedTunnelSettings(exclusions: legacy.cidrs, captureIPv6: false)
        guard let data = roundTrip.encode(),
              let back = NetworkRouting.AppliedTunnelSettings.decode(data) else {
            expect(false, "applied settings round-trip decode")
            return
        }
        expect(legacy.cidrs == back.exclusions && !roundTrip.differs(fromApplied: back),
               "normalized exclusions round-trip equal (no reconnect loop): \(legacy.cidrs) vs \(back.exclusions)")
    }

    static func testAppliedTunnelSettings() {
        let desired = NetworkRouting.AppliedTunnelSettings(exclusions: ["10.0.0.0/8"], captureIPv6: true)
        guard let encoded = desired.encode(),
              let decoded = NetworkRouting.AppliedTunnelSettings.decode(encoded) else {
            expect(false, "new applied record encodes and decodes")
            return
        }
        expect(decoded == desired, "new record round-trips exclusions + IPv6 flag")
        expect(decoded.differs(fromApplied: NetworkRouting.AppliedTunnelSettings(exclusions: ["10.0.0.0/8"], captureIPv6: false)),
               "IPv6 capture flip is a network-settings difference")
        // Old record: array of CIDRs, no IPv6 field -> unknown. Changing only
        // IPv6 must NOT trigger a reconnect loop against an old record.
        guard let legacy = NetworkRouting.AppliedTunnelSettings.decode(Data("[\"10.0.0.0/8\"]".utf8)) else {
            expect(false, "legacy exclusion record still decodes")
            return
        }
        expect(legacy.captureIPv6 == nil && legacy.exclusions == ["10.0.0.0/8"],
               "legacy record keeps exclusions and marks IPv6 unknown")
        expect(!desired.differs(fromApplied: legacy),
               "unknown IPv6 in legacy record does not count as a difference")
        expect(NetworkRouting.AppliedTunnelSettings(exclusions: ["10.1.0.0/16"], captureIPv6: true).differs(fromApplied: legacy),
               "exclusion change still differs against legacy record")
        expect(NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.wireguard))
               && !NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.proxy)),
               "rest route controls IPv6 capture when disabled")
    }
}
