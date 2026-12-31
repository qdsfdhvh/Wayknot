import Foundation

// The DNS section handed to the core: order of the policies, what is added for
// Tailscale, and how servers are marked as direct. The cases written to the
// given file are then read by the real core (tools/test_dns_policy.py).
@main
struct DnsPolicyTests {
    static var failures = 0
    static var cases: [[String: Any]] = []

    static func check(_ condition: Bool, _ message: String) {
        if !condition { failures += 1; print("FAIL: \(message)") }
    }

    static func effective(_ profile: String, app: [String: Any]? = nil, preference: String? = "profile",
                          module: [String: Any]? = nil, overrides: [String: Any]? = nil) -> [String: Any] {
        DnsPolicy.effective(profileText: profile, appDns: app, preference: preference, moduleNetwork: module,
                            overrides: overrides, listen: "", cacheMaxSize: nil).dns
    }

    /// The keys as they stand in the JSON the core receives.
    static func writtenKeys(_ dns: [String: Any], _ field: String = "nameserver-policy") -> [String] {
        guard let policy = dns[field] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: ["value": dns[field]!],
                                                     options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return policy.keys.sorted {
            text.range(of: "\"\($0)\":")!.lowerBound < text.range(of: "\"\($1)\":")!.lowerBound
        }
    }

    static func addCase(_ name: String, _ profile: String, _ dns: [String: Any], policy: [String: Any]) {
        cases.append(["name": name, "source": profile, "expectValid": true, "expectPolicy": policy,
                      "patch": [["op": "replace", "path": "/dns", "value": dns] as [String: Any]]])
    }

    static func profile(_ dns: String) -> String {
        "mode: rule\nproxies:\n  - {name: P, type: socks5, server: 192.0.2.1, port: 1080}\ndns:\n" + dns
            + "\nrules:\n  - MATCH,DIRECT\n"
    }

    static func domain(_ name: String) -> String { "Domain(\"\(name)\")" }

    static func server(_ host: String, scheme: String = "Udp", proxy: Any = NSNull(),
                       params: [String: String] = [:]) -> [Any] { [scheme, host, proxy, params] }

    static func order() {
        // Every order of the same entries has to survive; hashing would keep some by luck.
        let names = ["z.example.test", "+.example.test", "a.example.test", "*.test", "m.test", "+.b.test"]
        for shift in 0..<names.count {
            let rotated = Array(names[shift...] + names[..<shift])
            let text = profile("  nameserver: [192.0.2.53]\n  nameserver-policy:\n"
                + rotated.map { "    '\($0)': 192.0.2.7\n" }.joined()
                + "  proxy-server-nameserver: [192.0.2.54]\n  proxy-server-nameserver-policy: {"
                + rotated.map { "'\($0)': 192.0.2.8" }.joined(separator: ", ") + "}")
            let dns = effective(text)
            check(writtenKeys(dns) == rotated, "policy order: \(writtenKeys(dns)) for \(rotated)")
            check(writtenKeys(dns, "proxy-server-nameserver-policy") == rotated, "proxy resolver policy order")
            addCase("order-\(shift)", text, dns, policy: [
                "nameserver-policy": rotated.map { [domain($0), [server("192.0.2.7")]] as [Any] },
                "proxy-server-nameserver-policy": rotated.map { [domain($0), [server("192.0.2.8")]] as [Any] },
            ])
        }
        // Entries from an anchor keep theirs too.
        let merged = effective("base: &p {}\n" + profile("""
          nameserver: [192.0.2.53]
          x: &more
            z.test: 192.0.2.7
            c.test: 192.0.2.7
          nameserver-policy:
            y.test: 192.0.2.7
            <<: *more
            a.test: 192.0.2.7
        """))
        check(writtenKeys(merged) == ["y.test", "z.test", "c.test", "a.test"], "merged order: \(writtenKeys(merged))")
        check(!"\(merged)".contains("\u{0}"), "no helper entry reaches the core")
    }

    static func edits() {
        let text = profile("""
          nameserver: [192.0.2.53]
          nameserver-policy:
            z.test: 192.0.2.7
            +.b.test: 192.0.2.7
            a.test: 192.0.2.7
        """)
        let module: [String: Any] = ["nameserver-policy": [
            ["domain": "+.b.test", "values": ["192.0.2.9"]], ["domain": "k.test", "values": ["192.0.2.9", "192.0.2.10"]],
            ["domain": "c.test", "values": ["192.0.2.9"]],
        ] as [[String: Any]]]
        let withModule = effective(text, module: module)
        check(writtenKeys(withModule) == ["z.test", "+.b.test", "a.test", "k.test", "c.test"],
              "a module changes in place and adds at the end, like the core: \(writtenKeys(withModule))")
        let both = effective(text, module: module, overrides: [
            "nameserver-policy": ["geosite:cn": "192.0.2.11", "own.test": "192.0.2.11", "a.test": "192.0.2.11"]])
        check(writtenKeys(both) == ["own.test", "geosite:cn", "z.test", "+.b.test", "a.test", "k.test", "c.test"],
              "the user's own come first: \(writtenKeys(both))")
        let policy = both["nameserver-policy"] as? [String: Any]
        check(policy?["a.test"] as? String == "192.0.2.11" && policy?["+.b.test"] as? String == "192.0.2.9",
              "values: user, then module")
        // The app's settings are a JSON object: no order to keep, but always the same one.
        var app = DnsPolicy.defaultAppDns
        app["nameserver-policy"] = ["rule-set:x": "192.0.2.1", "b.test": "192.0.2.1", "geosite:cn": "192.0.2.1", "a.test": "192.0.2.1"]
        check(writtenKeys(effective(text, app: app, preference: "app"))
              == ["a.test", "b.test", "geosite:cn", "rule-set:x"], "app policies have a fixed order")
    }

    static func tailscale() {
        func keys(_ policy: [String]) -> [String] {
            writtenKeys(effective(profile("  respect-rules: true\n  nameserver: ['https://192.0.2.53/dns-query']\n"
                + "  proxy-server-nameserver: [192.0.2.54]\n  nameserver-policy:\n"
                + policy.map { "    '\($0)': 192.0.2.7\n" }.joined())))
        }
        let auto = ["tailscale.com", "+.tailscale.com"]
        check(keys(["z.test", "a.test"]) == ["z.test", "a.test"] + auto, "added last: \(keys(["z.test", "a.test"]))")
        // Neighbouring domains are one step for the core, where an exact name
        // beats a wildcard: the added name must not be there at all.
        for own in ["+.tailscale.com", "+.com", "a.test,+.tailscale.com", "+.TAILSCALE.com"] {
            check(keys([own]) == [own], "\(own) decides both: \(keys([own]))")
        }
        check(keys(["tailscale.com"]) == auto, "only the names below are added")
        check(keys([".tailscale.com"]) == [".tailscale.com", "tailscale.com"], "only the name itself is added")
        check(keys(["*.com"]) == ["*.com", "+.tailscale.com"], "one label: \(keys(["*.com"]))")
        check(keys(["login.tailscale.com"]) == ["login.tailscale.com"] + auto, "a longer name wins by itself")
        check(keys(["+.notailscale.com"]) == ["+.notailscale.com"] + auto, "another domain")
    }

    static func servers() {
        let table: [(written: String, pinned: String, core: [Any])] = [
            ("192.0.2.1", "192.0.2.1#DIRECT", server("192.0.2.1", proxy: "DIRECT")),
            ("192.0.2.1:5353", "192.0.2.1:5353#DIRECT", server("192.0.2.1", proxy: "DIRECT")),
            ("2001:db8::53", "udp://[2001:db8::53]#DIRECT", server("2001:db8::53", proxy: "DIRECT")),
            ("[2001:db8::53]:5353", "[2001:db8::53]:5353#DIRECT", server("2001:db8::53", proxy: "DIRECT")),
            ("system", "system", server("", scheme: "System")),
            ("system://", "system://", server("", scheme: "System")),
            ("dhcp://en0", "dhcp://en0", server("", scheme: "Dhcp(\"en0\")")),
            ("dhcp://system", "dhcp://system", server("", scheme: "System")),
            ("https://dns.example.test/dns-query#h3=true", "https://dns.example.test/dns-query#h3=true&DIRECT",
             server("dns.example.test", scheme: "Https", proxy: "DIRECT", params: ["h3": "true"])),
            ("https://dns.example.test/dns-query#P&h3=true&skip-cert-verify=true",
             "https://dns.example.test/dns-query#h3=true&skip-cert-verify=true&DIRECT",
             server("dns.example.test", scheme: "Https", proxy: "DIRECT", params: ["h3": "true", "skip-cert-verify": "true"])),
            ("tls://192.0.2.1#RULES", "tls://192.0.2.1#DIRECT", server("192.0.2.1", scheme: "Tls", proxy: "DIRECT")),
        ]
        for (index, row) in table.enumerated() {
            let got = DnsPolicy.pinnedDirect([row.written])
            check(got == [row.pinned], "\(row.written): \(got)")
            let text = profile("  respect-rules: true\n  nameserver: ['https://192.0.2.53/dns-query']\n"
                + "  proxy-server-nameserver: [192.0.2.54]\n  direct-nameserver: ['\(row.written)']")
            let dns = effective(text)
            addCase("server-\(index) \(row.written)", text, dns, policy: ["nameserver-policy":
                ["tailscale.com", "+.tailscale.com"].map { [domain($0), [row.core]] as [Any] }])
        }
        check(DnsPolicy.pinnedDirect(["rcode://refused"]) == ["rcode://refused"], "rcode stays")
        // The proxy resolver taken from the main list must not follow the rules.
        let dns = effective(profile("  respect-rules: true\n  nameserver: ['https://192.0.2.53/dns-query#RULES&h3=true', 192.0.2.5]"))
        check(dns["proxy-server-nameserver"] as? [String] == ["https://192.0.2.53/dns-query#h3=true&DIRECT", "192.0.2.5"],
              "options stay when RULES is replaced: \(dns["proxy-server-nameserver"] ?? "")")
    }

    static func source() {
        var custom = DnsPolicy.defaultAppDns
        custom["ipv6"] = true
        for text in [profile("  nameserver: [192.0.2.53]"), profile("  enable: false\n  nameserver: [192.0.2.53]"), ""] {
            for app in [nil, DnsPolicy.defaultAppDns, custom] {
                for preference in [nil, "auto", "profile", "app"] {
                    let usable = DnsPolicy.profileDns(from: text)?.usable == true
                    check(DnsPolicy.source(profileUsable: usable, appDns: app, preference: preference)
                          == DnsPolicy.effective(profileText: text, appDns: app, preference: preference, moduleNetwork: nil,
                                                 overrides: nil, listen: "", cacheMaxSize: nil).source,
                          "the page shows the source the core uses")
                }
            }
        }
    }

    static func main() throws {
        order()
        edits()
        tailscale()
        servers()
        source()
        if CommandLine.arguments.count > 1 {
            // Not sorted: the order is what is tested.
            try JSONSerialization.data(withJSONObject: ["cases": cases])
                .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print(failures == 0 ? "PASS: DnsPolicy behavior tests (\(cases.count) core cases)" : "FAIL: \(failures) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
