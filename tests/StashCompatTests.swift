import Foundation

func require(_ condition: Bool, _ message: String = "") {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct StashCompatTests {
    static let hexA = String(repeating: "ab", count: 32)
    static let hexB = String(repeating: "CD", count: 32)
    static let colonHex = stride(from: 0, to: 64, by: 2).map { _ in "aB" }.joined(separator: ":")
    static let normalizedA = hexA.lowercased()

    static func object(_ value: JSONValue?) -> [String: JSONValue] {
        if case .object(let dict)? = value { return dict }
        return [:]
    }

    static func array(_ value: JSONValue?) -> [JSONValue] {
        if case .array(let items)? = value { return items }
        return []
    }

    static func string(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    static func parse(_ text: String) -> [String: JSONValue] {
        guard let root = try? YamlParser.parse(text) else {
            require(false, "transformed text must parse as YAML")
            return [:]
        }
        return object(root)
    }

    static func proxies(_ root: [String: JSONValue]) -> [[String: JSONValue]] {
        array(root["proxies"]).map { object($0) }
    }

    static func main() {
        var fixtures: [[String: Any]] = []

        // 1. hysteria2 auth/mport/fingerprint conversion + colon hex normalization.
        let hy2Source = """
        mode: rule
        proxies:
          - name: hy2-a
            type: hysteria2
            server: 203.0.113.10
            port: 443
            auth: secret-auth-a
            mport: 20000-30000
            server-cert-fingerprint: \(colonHex)
            skip-cert-verify: false
            sni: hy2.example.test
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [hy2-a]
        rules:
          - MATCH,PROXY
        """
        let hy2 = StashCompat.transform(hy2Source)
        require(hy2.changed && hy2.warnings.isEmpty, "hy2 converts cleanly")
        let hy2Doc = parse(hy2.text)
        let hy2Node = proxies(hy2Doc)[0]
        require(string(hy2Node["password"]) == "secret-auth-a", "auth -> password")
        require(hy2Node["auth"] == nil, "auth removed after conversion")
        require(string(hy2Node["ports"]) == "20000-30000", "mport -> ports")
        require(hy2Node["mport"] == nil, "mport removed after conversion")
        require(string(hy2Node["fingerprint"]) == normalizedA, "fingerprint normalized")
        require(hy2Node["server-cert-fingerprint"] == nil, "server-cert-fingerprint removed")
        require(hy2Doc["rules"] == parse(hy2Source)["rules"], "rules unchanged")
        require(string(hy2Doc["mode"]) == "rule", "top-level preserved")
        fixtures.append([
            "name": "hysteria2_fields",
            "source": hy2.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectCounts": ["proxies": 1, "groups": 1, "rules": 1],
            "expectHysteria2": [[
                "name": "hy2-a",
                "password": "secret-auth-a",
                "ports": "20000-30000",
                "fingerprint": normalizedA,
                "skipCertVerify": false,
            ]],
        ])

        // Idempotence.
        let again = StashCompat.transform(hy2.text)
        require(!again.changed && again.text == hy2.text, "transform is idempotent")

        // 2. Standard fields win; nothing is overwritten.
        let standardSource = """
        proxies:
          - name: standard
            type: hysteria2
            server: 203.0.113.11
            port: 443
            password: standard-pass
            ports: 10000-20000
            fingerprint: "\(String(repeating: "00", count: 32))"
            auth: legacy-auth
            mport: 30000-40000
            server-cert-fingerprint: \(hexA)
        rules:
          - MATCH,DIRECT
        """
        let standard = StashCompat.transform(standardSource)
        require(!standard.changed && standard.text == standardSource, "standard fields win unchanged")
        let standardNode = proxies(parse(standard.text))[0]
        require(string(standardNode["password"]) == "standard-pass", "password kept")
        require(string(standardNode["ports"]) == "10000-20000", "ports kept")
        require(string(standardNode["fingerprint"]) == String(repeating: "00", count: 32), "fingerprint kept")
        fixtures.append([
            "name": "standard_wins",
            "source": standard.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectHysteria2": [[
                "name": "standard",
                "password": "standard-pass",
                "ports": "10000-20000",
                "fingerprint": String(repeating: "00", count: 32),
            ]],
        ])

        // 3. Empty standard fields convert, including flow style.
        let emptySource = """
        proxies: [{name: flow-empty, type: hysteria2, server: 203.0.113.12, port: 443, password: "", ports: "", fingerprint: "", auth: flow-pass, mport: "31000-32000", server-cert-fingerprint: "\(hexB)", skip-cert-verify: false}]
        rules: ["MATCH,DIRECT"]
        """
        let empty = StashCompat.transform(emptySource)
        require(empty.changed, "flow style converts")
        let flowNode = proxies(parse(empty.text))[0]
        require(string(flowNode["password"]) == "flow-pass", "empty password filled from flow")
        require(string(flowNode["ports"]) == "31000-32000", "empty ports filled from flow")
        require(string(flowNode["fingerprint"]) == hexB.lowercased(), "empty fingerprint filled from flow")
        fixtures.append([
            "name": "flow_empty",
            "source": empty.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectHysteria2": [[
                "name": "flow-empty",
                "password": "flow-pass",
                "ports": "31000-32000",
                "fingerprint": hexB.lowercased(),
                "skipCertVerify": false,
            ]],
        ])

        // 4. hy2 type alias -> hysteria2.
        let aliasSource = """
        proxies:
          - name: alias-node
            type: hy2
            server: 203.0.113.13
            port: 443
            auth: alias-pass
            mport: 23000-24000
            server-cert-fingerprint: \(hexA)
        rules:
          - MATCH,DIRECT
        """
        let alias = StashCompat.transform(aliasSource)
        require(alias.changed && alias.warnings.isEmpty, "hy2 alias converts")
        let aliasNode = proxies(parse(alias.text))[0]
        require(string(aliasNode["type"]) == "hysteria2", "hy2 type normalized")
        require(string(aliasNode["password"]) == "alias-pass", "hy2 auth -> password")
        require(string(aliasNode["ports"]) == "23000-24000", "hy2 mport -> ports")
        fixtures.append([
            "name": "hy2_alias",
            "source": alias.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectHysteria2": [[
                "name": "alias-node",
                "password": "alias-pass",
                "ports": "23000-24000",
                "fingerprint": normalizedA,
            ]],
        ])

        // 5. hysteria (v1) auth and openvpn auth untouched.
        let otherSource = """
        proxies:
          - name: hy1
            type: hysteria
            server: 203.0.113.14
            port: 443
            auth: hy1-auth
          - name: ovpn
            type: openvpn
            server: 203.0.113.15
            port: 1194
            auth: ovpn-auth
        rules:
          - MATCH,DIRECT
        """
        let other = StashCompat.transform(otherSource)
        require(!other.changed && other.text == otherSource, "hysteria v1 / openvpn untouched")
        let otherNodes = proxies(parse(other.text))
        require(string(otherNodes[0]["auth"]) == "hy1-auth", "hysteria auth kept")
        require(otherNodes[0]["password"] == nil, "hysteria auth not copied to password")
        require(string(otherNodes[1]["auth"]) == "ovpn-auth", "openvpn auth kept")

        // 6. Invalid fingerprint warns, does not set fingerprint, does not change skip-cert-verify.
        let badFpSource = """
        proxies:
          - name: bad-fp
            type: hysteria2
            server: 203.0.113.16
            port: 443
            auth: bad-fp-pass
            server-cert-fingerprint: not-a-fingerprint
            skip-cert-verify: false
        rules:
          - MATCH,DIRECT
        """
        let badFp = StashCompat.transform(badFpSource)
        require(badFp.changed, "other fields still convert")
        require(badFp.warnings.contains(where: { $0.contains("server-cert-fingerprint") }), "invalid fingerprint warns")
        require(!badFp.warnings.contains(where: { $0.contains("not-a-fingerprint") }), "warning never echoes value")
        let badNode = proxies(parse(badFp.text))[0]
        require(string(badNode["password"]) == "bad-fp-pass", "password still converted")
        require(badNode["fingerprint"] == nil, "invalid fingerprint not written")
        require(string(badNode["server-cert-fingerprint"]) == "not-a-fingerprint", "invalid source kept")
        require(badNode["skip-cert-verify"] == .bool(false), "skip-cert-verify untouched false")
        fixtures.append([
            "name": "invalid_fingerprint",
            "source": badFp.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectHysteria2": [[
                "name": "bad-fp",
                "password": "bad-fp-pass",
                "fingerprint": "",
                "skipCertVerify": false,
            ]],
        ])

        // 7. Anchors + merge keys + quoted field names + quoted top-level key.
        let anchorSource = """
        x-base: &base
          type: hysteria2
          server: 203.0.113.20
          port: 443
          "auth": anchor-pass
          "mport": 24000-25000
          "server-cert-fingerprint": "\(hexA)"
          skip-cert-verify: false
        "proxies":
          - <<: *base
            name: anchored
          - name: quoted
            "type": "hysteria2"
            "server": "203.0.113.21"
            "port": 443
            "auth": "quoted-pass"
            "mport": "25000-26000"
            "server-cert-fingerprint": "\(hexB)"
            "skip-cert-verify": false
        rules:
          - MATCH,DIRECT
        """
        let anchored = StashCompat.transform(anchorSource)
        require(anchored.changed, "anchor/quoted transform")
        let anchoredNodes = proxies(parse(anchored.text))
        require(anchoredNodes.count == 2, "anchor nodes preserved")
        require(string(anchoredNodes[0]["password"]) == "anchor-pass", "anchor merge auth converted")
        require(string(anchoredNodes[0]["ports"]) == "24000-25000", "anchor merge mport converted")
        require(string(anchoredNodes[0]["fingerprint"]) == normalizedA, "anchor merge fingerprint converted")
        require(string(anchoredNodes[1]["password"]) == "quoted-pass", "quoted keys converted")
        require(string(anchoredNodes[1]["ports"]) == "25000-26000", "quoted mport converted")
        fixtures.append([
            "name": "anchor_flow_quoted",
            "source": anchored.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectHysteria2": [
                ["name": "anchored", "password": "anchor-pass", "ports": "24000-25000", "fingerprint": normalizedA],
                ["name": "quoted", "password": "quoted-pass", "ports": "25000-26000", "fingerprint": hexB.lowercased()],
            ],
        ])

        // 8. vless legacy ws-path / ws-headers; ws-opts wins when present.
        let vlessSource = """
        proxies:
          - name: vless-legacy
            type: vless
            server: 203.0.113.30
            port: 443
            uuid: 11111111-1111-1111-1111-111111111111
            tls: true
            servername: ws.example.test
            network: ws
            ws-path: /legacy-path
            ws-headers:
              Host: legacy.example.test
          - name: vless-standard
            type: vless
            server: 203.0.113.31
            port: 443
            uuid: 11111111-1111-1111-1111-111111111112
            tls: true
            servername: ws2.example.test
            network: ws
            ws-opts:
              path: /standard-path
              headers:
                Host: standard.example.test
            ws-path: /ignored-path
            ws-headers:
              Host: ignored.example.test
        rules:
          - MATCH,DIRECT
        """
        let vless = StashCompat.transform(vlessSource)
        require(vless.changed, "vless ws legacy converts")
        let vlessNodes = proxies(parse(vless.text))
        let legacyOpts = object(vlessNodes[0]["ws-opts"])
        require(string(legacyOpts["path"]) == "/legacy-path", "ws-path -> ws-opts.path")
        require(string(object(legacyOpts["headers"])["Host"]) == "legacy.example.test", "ws-headers -> ws-opts.headers")
        for line in vlessSource.components(separatedBy: "\n") {
            require(vless.text.components(separatedBy: "\n").contains(line), "every original line stays: \(line)")
        }
        let standardOpts = object(vlessNodes[1]["ws-opts"])
        require(string(standardOpts["path"]) == "/standard-path", "ws-opts path wins")
        require(string(object(standardOpts["headers"])["Host"]) == "standard.example.test", "ws-opts headers wins")
        fixtures.append([
            "name": "vless_ws_legacy",
            "source": vless.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectVlessWs": [
                ["name": "vless-legacy", "path": "/legacy-path", "headerHost": "legacy.example.test"],
                ["name": "vless-standard", "path": "/standard-path", "headerHost": "standard.example.test"],
            ],
        ])

        // 9. dns.follow-rules -> respect-rules only with non-empty proxy-server-nameserver.
        let dnsOKSource = """
        dns:
          enable: true
          follow-rules: true
          nameserver:
          - 1.1.1.1
          proxy-server-nameserver:
          - 8.8.8.8
        proxies:
          - {name: direct, type: direct}
        rules:
          - MATCH,DIRECT
        """
        let dnsOK = StashCompat.transform(dnsOKSource)
        require(dnsOK.changed && dnsOK.warnings.isEmpty, "follow-rules converts with nameserver")
        let dnsOKNode = object(parse(dnsOK.text)["dns"])
        require(dnsOKNode["respect-rules"] == .bool(true), "follow-rules -> respect-rules")
        require(dnsOKNode["follow-rules"] == nil, "follow-rules removed")
        fixtures.append([
            "name": "dns_follow_rules_ok",
            "source": dnsOK.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectDnsRespectRules": true,
        ])

        let dnsBlockedSource = """
        dns:
          enable: true
          follow-rules: true
          nameserver: [1.1.1.1]
          proxy-server-nameserver: []
        proxies:
          - {name: direct, type: direct}
        rules:
          - MATCH,DIRECT
        """
        let dnsBlocked = StashCompat.transform(dnsBlockedSource)
        require(!dnsBlocked.changed && dnsBlocked.text == dnsBlockedSource, "blocked follow-rules stays as-is")
        require(dnsBlocked.warnings.contains(where: { $0.contains("proxy-server-nameserver") }), "blocked conversion warns")
        let blockedDns = object(parse(dnsBlocked.text)["dns"])
        require(blockedDns["respect-rules"] == nil, "no respect-rules added when nameserver empty")
        fixtures.append([
            "name": "dns_follow_rules_blocked",
            "source": dnsBlocked.text,
            "patch": [],
            "expectValid": true,
            "expectErrorContains": "",
            "expectDnsRespectRules": false,
        ])

        let dnsMissingSource = "dns:\n  enable: true\n  follow-rules: true\n  nameserver: [1.1.1.1]\nrules: [\"MATCH,DIRECT\"]\n"
        let dnsMissing = StashCompat.transform(dnsMissingSource)
        require(!dnsMissing.changed && dnsMissing.warnings.contains(where: { $0.contains("proxy-server-nameserver") }), "missing nameserver warns and stays")

        let dnsStandardSource = """
        dns:
          enable: true
          follow-rules: true
          respect-rules: false
          nameserver: [1.1.1.1]
          proxy-server-nameserver: [8.8.8.8]
        rules: ["MATCH,DIRECT"]
        """
        let dnsStandard = StashCompat.transform(dnsStandardSource)
        require(!dnsStandard.changed && dnsStandard.text == dnsStandardSource, "existing respect-rules wins")

        // 10. Malformed target section leaves it untouched and warns.
        let malformed = "dns:\n  follow-rules: true\n  bad: [unclosed\n"
        let malformedOut = StashCompat.transform(malformed)
        require(!malformedOut.changed && malformedOut.warnings.contains(where: { $0.contains("解析失败") }), "malformed section warns safely")

        fixtures += regressions()
        fixtures += randomProfiles()

        // Write fake fixtures for the Rust core verifier if requested.
        if CommandLine.arguments.count > 1 {
            let data = try! JSONSerialization.data(
                withJSONObject: ["cases": fixtures], options: [.prettyPrinted, .sortedKeys])
            try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print("PASS: StashCompat behavior tests (\(fixtures.count) core fixtures)")
    }

    /// The core must read `stash` after the conversion exactly as it reads
    /// `standard`, the same profile written with the core's own field names.
    static func same(_ name: String, stash: String, standard: String) -> [String: Any] {
        let output = StashCompat.transform(stash)
        require(output.changed && output.notices.isEmpty, "\(name): converts without notice: \(output.warnings)\n\(output.text)")
        require(!StashCompat.transform(output.text).changed, "\(name): converting again changes nothing")
        return ["name": name, "source": output.text, "patch": [], "expectValid": true,
                "expectErrorContains": "", "sameAs": standard]
    }

    static func regressions() -> [[String: Any]] {
        let other = """
          - {name: s1, type: ss, server: 192.0.2.1, port: 8388, cipher: aes-128-gcm, password: 0123456}
          - name: s2
            type: ss
            server: 192.0.2.2
            port: 8388
            cipher: aes-128-gcm
            password: 0x1F   # keep me
          - name: s3
            type: trojan
            server: 192.0.2.3
            port: 443
            password: 1e5
          - {name: s4, type: vless, server: 192.0.2.4, port: 443, uuid: 11111111-1111-1111-1111-111111111111, tls: true, servername: a.example, reality-opts: {public-key: "\(String(repeating: "A", count: 43))", short-id: 12e45678}}
        """
        func profile(_ top: String, _ node: String, tail: String = "rules:\n  - MATCH,DIRECT\n") -> String {
            "\(top)proxies:\n\(other)\n\(node)\n\(tail)"
        }
        let stashNode = "  - name: h\n    type: hysteria2\n    server: 192.0.2.9\n    port: 443\n    auth: 0123456 # mine\n    mport: 20000-30000"
        let standardNode = "  - name: h\n    type: hysteria2\n    server: 192.0.2.9\n    port: 443\n    password: \"0123456\"\n    ports: \"20000-30000\""

        // Only the two target lines change, byte for byte.
        let source = profile("", stashNode)
        let output = StashCompat.transform(source)
        let before = source.components(separatedBy: "\n"), after = output.text.components(separatedBy: "\n")
        require(before.count == after.count, "no line added")
        let changed = zip(before, after).filter { $0 != $1 }.map(\.1)
        require(changed == ["    password: \"0123456\" # mine", "    ports: \"20000-30000\""], "only the target lines change: \(changed)")

        var cases = [same("other_nodes_untouched", stash: source, standard: profile("", standardNode))]
        // Text in front of proxies that used to hide the section.
        for (index, top) in ["secret: \"ab#123\"\n", "external-ui-url: 'http://192.0.2.7/#/ui'\n", "global-ua: it's\n",
                             "global-ua: it's # a comment's\n", "\u{FEFF}mode: rule\n", "\u{FEFF}",
                             "hosts: {'a#b.example': 192.0.2.8, \"c.example\": 192.0.2.8} # it's\n"].enumerated() {
            cases.append(same("top_level_\(index)", stash: profile(top, stashNode), standard: profile(top, standardNode)))
        }
        // The dns section after such a line is found too.
        for top in ["secret: \"ab#123\"\n", "global-ua: it's\n", "\u{FEFF}"] {
            let dns = StashCompat.sectionValue("dns", in: top + "dns:\n  nameserver: [192.0.2.53]\nrules: []\n")
            require(object(dns)["nameserver"] == .array([.string("192.0.2.53")]), "dns found after \(top.debugDescription)")
        }

        // The field stands only in an anchor of another section: converted or
        // reported, never skipped in silence.
        for (source, field) in [("""
        x-base: &base
          type: hysteria2
          auth: secret
        proxies:
          - <<: *base
            name: outside
            server: h.example
            port: 443
        """, "password"), ("""
        x-dns: &d
          follow-rules: true
          proxy-server-nameserver: [1.1.1.1]
        dns:
          <<: *d
          enable: true
        """, "respect-rules"), ("""
        x-dns: &d
          follow-rules: true
        dns:
          <<: *d
          enable: true
        """, "respect-rules")] {
            let result = StashCompat.transform(source)
            require(!result.notices.isEmpty || result.text.contains(field), "\(field) from an outside anchor is not silent")
            require(result.changed || result.text == source, "\(field): the original stays when nothing is converted")
        }
        let harmless = StashCompat.transform("x-a: &a\n  auth: x\nproxies:\n  - {name: n, type: ss, server: s, port: 1, tfo: *t}\n")
        require(!harmless.changed, "an unrelated anchor converts nothing")

        // An anchor inside a converted section keeps its definition.
        let anchored = """
        dns: &shared
          enable: true
          follow-rules: true # note
          nameserver: &servers [192.0.2.53]
          proxy-server-nameserver: *servers
        x-more: *servers
        proxies:
          - &first
            name: a
            type: hysteria2
            server: 192.0.2.9
            port: 443
            auth: &secret p1
          - {<<: *first, name: b}
          - name: c
            type: hy2
            server: 192.0.2.10
            port: 443
            auth: *secret
        rules:
          - MATCH,DIRECT

        """
        let kept = StashCompat.transform(anchored)
        for anchor in ["&shared", "&servers", "*servers", "&first", "&secret"] {
            require(kept.text.contains(anchor), "\(anchor) is kept")
        }
        require(kept.text.contains("  respect-rules: true # note\n"), "follow-rules converted in place")
        require(kept.notices.contains(.nodesNotConverted(1)), "the node whose value is an anchor is reported: \(kept.notices)")
        cases.append(["name": "anchors_kept", "source": kept.text, "patch": [], "expectValid": true,
                      "expectErrorContains": "", "expectDnsRespectRules": true])

        // Not safely convertible: left alone, byte for byte, and reported.
        // An apostrophe in plain text does not open a quote, also when the
        // comment after it is cut or the key ends after it.
        let plain = parse("a: it's fine # note\nb: 6\" pipe # note\nit's: 'x # y' # note\n")
        require(string(plain["a"]) == "it's fine" && string(plain["b"]) == "6\" pipe" && string(plain["it's"]) == "x # y",
                "quotes inside plain text: \(plain)")
        require(string(parse("\u{FEFF}a: x\nb: y\n")["a"]) == "x", "a byte order mark is not part of the first key")
        // Another node takes its fields from this one and would change with it.
        let shared = "proxies:\n  - &base\n    name: a\n    type: hysteria2\n    server: 192.0.2.9\n    port: 443\n    auth: p1\n"
            + "  - <<: *base\n    name: b\n    type: trojan\n"
        let untouched = StashCompat.transform(shared)
        require(untouched.text == shared && untouched.notices == [.nodesNotConverted(1)],
                "a node others are built from is left alone and reported: \(untouched.notices)\n\(untouched.text)")
        for node in ["  - name: h\n    type: hysteria2\n    server: 192.0.2.9\n    port: 443\n    auth: >-\n      folded\n      text",
                     "  - name: h\n    type: hysteria2\n    server: 192.0.2.9\n    port: 443\n    auth: two\n      lines"] {
            let text = profile("", node)
            let result = StashCompat.transform(text)
            require(result.text == text && !result.changed, "left alone")
            require(result.notices == [.nodesNotConverted(1)], "reported: \(result.notices)")
        }
        return cases
    }

    // MARK: Random profiles

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) ^ (state << 31) ^ state
        }
    }

    /// Scalars whose spelling matters, all fake.
    static let spellings = ["0123456", "0x1F", "0o17", "1e5", "12e45678", "1.50", "007", "+5", "-0", "12_3", "0b11",
                            "abc#def", "it's", "a\"b", "a:b", "x,y", "p@ss!", "off", "yes", "2025-01-01", "1:30", "plain"]

    static func randomProfiles() -> [[String: Any]] {
        var random = Random(state: 20261230)
        var cases: [[String: Any]] = []
        var converted = 0
        for round in 0..<60 {
            var stash = "", standard = ""
            func both(_ text: String) { stash += text; standard += text }
            if round % 7 == 0 { both("\u{FEFF}") }
            for line in ["mode: rule", "secret: \"ab#1'23\"", "global-ua: it's", "external-controller: '' # it's off", "log-level: info"]
                where Bool.random(using: &random) { both(line + "\n") }
            both(round % 3 == 0 ? "\"proxies\": # nodes\n" : "proxies:\n")
            let listIndent = String(repeating: " ", count: [0, 2, 4].randomElement(using: &random)!)
            let count = Int.random(in: 1...9, using: &random)
            var hasTarget = false
            for index in 0..<count {
                let flow = Bool.random(using: &random)
                func value() -> String {
                    let text = spellings.randomElement(using: &random)!
                    switch Int.random(in: 0..<4, using: &random) {
                    case 0: return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
                    case 1: return "\"" + text.replacingOccurrences(of: "\"", with: "\\\"") + "\""
                    // Flow style cannot hold a plain comma.
                    default: return flow && text.contains(",") ? "\"\(text)\"" : text
                    }
                }
                func quoted(_ raw: String) -> String {
                    raw.hasPrefix("'") || raw.hasPrefix("\"") ? raw : "\"" + raw.replacingOccurrences(of: "\"", with: "\\\"") + "\""
                }
                // (field, as Stash writes it, as the core wants it)
                var fields: [(String, String)] = []
                var wanted: [(String, String)] = []
                func add(_ key: String, _ raw: String) { fields.append((key, raw)); wanted.append((key, raw)) }
                add("server", "192.0.2.\(index + 1)")
                add("port", "443")
                switch Int.random(in: 0..<6, using: &random) {
                case 0:
                    add("type", "ss"); add("cipher", "aes-128-gcm"); add("password", value())
                case 1:
                    add("type", "trojan"); add("password", value()); add("sni", "it.example")
                case 2:
                    add("type", "hysteria"); add("auth-str", value()); add("up", "\"30\""); add("down", "\"100\"")
                case 3:
                    add("type", "vless"); add("uuid", "11111111-1111-1111-1111-111111111111"); add("network", "ws")
                    fields.append(("ws-path", "/p\(index)?ed=2048"))
                    let host = "h\(index).example"
                    if flow || Bool.random(using: &random) {
                        fields.append(("ws-headers", "{Host: \(host)}"))
                    } else {
                        fields.append(("ws-headers", "\n\(listIndent)      Host: \(host)"))
                    }
                    wanted.append(("ws-opts", "{path: \"/p\(index)?ed=2048\", headers: {Host: \"\(host)\"}}"))
                    hasTarget = true
                default:
                    let alias = Bool.random(using: &random)
                    fields.append(("type", alias ? "hy2" : "hysteria2")); wanted.append(("type", "hysteria2"))
                    let auth = value()
                    fields.append((Bool.random(using: &random) ? "auth" : "\"auth\"", auth)); wanted.append(("password", quoted(auth)))
                    if Bool.random(using: &random) {
                        let ports = ["20000-30000", "\"443\"", "8443"].randomElement(using: &random)!
                        fields.append(("mport", ports)); wanted.append(("ports", quoted(ports)))
                    }
                    if Bool.random(using: &random) {
                        fields.append(("server-cert-fingerprint", colonHex))
                        wanted.append(("fingerprint", colonHex.replacingOccurrences(of: ":", with: "").lowercased()))
                    }
                    hasTarget = true
                }
                let name = ("name", Bool.random(using: &random) ? "n\(index)" : "\"n \(index) # x\"")
                fields.shuffle(using: &random)
                func write(_ fields: [(String, String)]) -> String {
                    let all = [name] + fields
                    if flow { return "\(listIndent)- {" + all.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + "}\n" }
                    return all.enumerated().map { offset, field in
                        listIndent + (offset == 0 ? "- " : "  ") + "\(field.0):" + (field.1.hasPrefix("\n") ? "" : " ") + field.1
                            + (offset % 3 == 2 && !field.1.hasPrefix("\n") ? " # it's a note" : "") + "\n"
                    }.joined()
                }
                stash += write(fields)
                standard += write(wanted)
                if index % 4 == 1 { both("\n# it's {a comment\n") }
            }
            both("rules: [\"MATCH,DIRECT\"]\n")
            if round % 5 == 0 {
                stash = stash.replacingOccurrences(of: "\n", with: "\r\n")
                standard = standard.replacingOccurrences(of: "\n", with: "\r\n")
            }
            if hasTarget {
                converted += 1
                cases.append(same("random_\(round)", stash: stash, standard: standard))
            } else {
                let result = StashCompat.transform(stash)
                require(result.text == stash, "nothing to convert, nothing changed")
            }
        }
        require(converted > 40, "enough random profiles")
        return cases
    }
}
