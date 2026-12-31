import Foundation

/// The names, types, order, members and hidden flags the core loads from every
/// way of writing the same profile; and what the app writes into such a file.
@main
enum LocalProxyGroupsTests {
    static var failures = 0

    static func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1; print("FAIL: \(message)") }
    }

    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("local-groups-\(UUID().uuidString)")

    static func profile(_ text: String) -> Profile {
        let url = directory.appendingPathComponent("\(UUID().uuidString).yaml")
        try! Data(text.utf8).write(to: url)
        return Profile(url: url)
    }

    static func groups(_ text: String) -> ProfileStore.LocalProxyGroups? {
        ProfileStore().localProxyGroups(for: profile(text))
    }

    static func summary(_ parsed: ProfileStore.LocalProxyGroups?) -> String {
        guard let parsed else { return "nil" }
        return (parsed.nodes.map { "\($0.name)|\($0.type)|\($0.provider ?? "")" }
            + parsed.groups.map { "\($0.name)|\($0.type)|\($0.nodeNames.joined(separator: ";"))|\($0.hidden)" })
            .joined(separator: "\n")
    }

    static let expected = """
    🇭🇰 HK: 01|ss|
    it's #2|trojan|
    123|vmess|
    🚀 Pick|select|Auto;🇭🇰 HK: 01;DIRECT|false
    Auto|url-test|🇭🇰 HK: 01;it's #2;123|true
    """

    static let indented = """
    port: 7890
    proxies:
      - name: "🇭🇰 HK: 01"
        type: ss
        server: hk.example.com
      # a comment
      - name: 'it''s #2'
        type: trojan
        ws-opts:
          path: /
          headers:
            Host: a.example.com
      - type: vmess   # name comes last
        name: 123
    proxy-groups:
      - name: "🚀 Pick"
        type: select
        proxies:
          - Auto
          - "🇭🇰 HK: 01"
          - DIRECT
      - name: Auto
        type: url-test
        hidden: true
        url: https://example.com/204
        proxies:
          - "🇭🇰 HK: 01"
          - 'it''s #2'
          - 123
    rules:
      - IP-CIDR6,2001:db8::/32,DIRECT
      - MATCH,Auto
    """

    /// Lists at column 0, members two spaces in (Stash, PyYAML's top level).
    static let columnZero = """
    port: 7890
    proxies:
    - name: "🇭🇰 HK: 01"
      type: ss
      server: hk.example.com
    # a comment
    - name: 'it''s #2'
      type: trojan
      ws-opts:
        path: /
        headers:
          Host: a.example.com
    - type: vmess   # name comes last
      name: 123
    proxy-groups:
    - name: "🚀 Pick"
      type: select
      proxies:
        - Auto
        - "🇭🇰 HK: 01"
        - DIRECT
    - name: Auto
      type: url-test
      hidden: true
      url: https://example.com/204
      proxies:
        - "🇭🇰 HK: 01"
        - 'it''s #2'
        - 123
    rules:
    - IP-CIDR6,2001:db8::/32,DIRECT
    - MATCH,Auto
    """

    static let flow = """
    port: 7890
    proxies:
    - {name: "🇭🇰 HK: 01", type: ss, server: hk.example.com}
    - { name: 'it''s #2', type: trojan, ws-opts: {path: /, headers: {Host: a.example.com}} }
    - {type: vmess, name: 123}
    proxy-groups:
    - {name: "🚀 Pick", type: select, proxies: [Auto, "🇭🇰 HK: 01", DIRECT]}
    - {name: Auto, type: url-test, hidden: true, url: "https://example.com/204", proxies: ["🇭🇰 HK: 01", 'it''s #2', 123]}
    rules:
    - IP-CIDR6,2001:db8::/32,DIRECT
    - MATCH,Auto
    """

    /// Members in line with `proxies:`, in lists at column 0 or 2.
    static func aligned(_ text: String) -> String {
        text.replacingOccurrences(of: "\n    - ", with: "\n  - ")
    }

    static let alignedIndented = indented.replacingOccurrences(of: "\n      - ", with: "\n    - ")

    static var shapes: [(String, String)] {
        [("indented", indented), ("column 0", columnZero), ("aligned", aligned(columnZero)),
         ("indented, aligned", alignedIndented), ("flow", flow)]
    }

    static func testReading() {
        for (name, text) in shapes {
            for (ending, written) in [("LF", text), ("CRLF", text.replacingOccurrences(of: "\n", with: "\r\n"))] {
                let got = summary(groups(written))
                check(got == expected, "\(name) \(ending):\n\(got)")
                let names = ProfileStore().localNodeNames(for: profile(written))
                check(names == ["🇭🇰 HK: 01", "it's #2", "123"], "\(name) \(ending) node names: \(names)")
            }
        }
        let wide = "proxies:\n-   name: A\n    type: ss\nproxy-groups:\n-   name: G\n    type: select\n    proxies:\n    -   A\n"
        check(summary(groups(wide)) == "A|ss|\nG|select|A|false", "wide dashes: \(summary(groups(wide)))")
        let tagged = "proxies:\n- name: A\n  type: vless\n  reality-opts:\n    short-id: !<str> 12\nproxy-groups:\n- name: G\n  proxies:\n  - A\n"
        check(summary(groups(tagged)) == "A|vless|\nG|select|A|false", "a tag: \(summary(groups(tagged)))")
        let nodesOnly = "proxies:\n- name: A\n  type: ss\n- name: B\n  type: ss\n"
        check(summary(groups(nodesOnly)) == "A|ss|\nB|ss|\nGLOBAL|select|A;B|false", "no groups: \(summary(groups(nodesOnly)))")
        check(groups("proxies: []\nproxy-groups: []\nrules:\n- MATCH,DIRECT\n") == nil, "empty lists")
        check(groups("rules:\n- MATCH,DIRECT\n") == nil, "neither section")
    }

    static func testProviders() {
        for (index, list) in ["proxies:\n- name: P1\n  type: ss\n- name: X2\n  type: ss\n",
                              "proxies:\n  - name: P1\n    type: ss\n  - {name: X2, type: ss}\n"].enumerated() {
            try! Data(list.utf8).write(to: directory.appendingPathComponent("nodes\(index).yaml"))
            let text = """
            proxy-providers:
              second:
                type: file
                path: nodes\(index).yaml
                exclude-filter: X
              first: {type: http, url: "https://example.com/a"}
            proxy-groups:
            - name: G
              type: select
              use:
              - second
              proxies:
              - DIRECT
            """
            let parsed = groups(text)
            check(summary(parsed) == "P1|ss|second\nG|select|DIRECT;P1|false", "provider file \(index): \(summary(parsed))")
            check(parsed?.providers.map { "\($0.name)|\($0.type)|\($0.url)" } == ["second|file|", "first|http|https://example.com/a"],
                  "providers in the order written")
        }
    }

    /// What the app writes into the profile must still be the same profile, plus the addition.
    static func testWriting() {
        var node = CustomProxy()
        node.name = "Mine"
        node.type = "ss"
        node.server = "192.0.2.1"
        node.port = 8388
        for (name, text) in shapes {
            for (ending, written) in [("LF", text), ("CRLF", text.replacingOccurrences(of: "\n", with: "\r\n"))] {
                let label = "\(name) \(ending)"
                guard case .object(let before)? = try? YamlParser.parse(text) else { return check(false, "\(label): fixture") }
                func after(_ what: String, _ result: String) -> [String: JSONValue] {
                    do { return try YamlParser.parse(result).objectValue ?? [:] } catch {
                        check(false, "\(label), \(what): broken YAML: \(error.localizedDescription)")
                        return [:]
                    }
                }
                let rules = before["rules"]!.arrayValue!
                let extra = ExtendConfigStore.bakeProfileRules(["DOMAIN,a.test,Auto"], into: written)
                check(after("rules", extra)["rules"]?.arrayValue == rules + [.string("DOMAIN,a.test,Auto")], "\(label): added rule")
                let match = ExtendConfigStore.bakeMatchTarget("DIRECT", into: extra)
                check(after("match", match)["rules"]?.arrayValue
                    == rules + [.string("DOMAIN,a.test,Auto"), .string("MATCH,DIRECT")], "\(label): match target last")
                check(ExtendConfigStore.bakeMatchTarget("DIRECT", into: match) == match, "\(label): match twice")

                let baked = CustomProxyStore.bakeProxies([node], into: written)
                let result = after("node", baked)
                let nodes = (result["proxies"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.displayString }
                check(nodes == ["Mine", "🇭🇰 HK: 01", "it's #2", "123"], "\(label): nodes \(nodes)")
                check(result["rules"] == before["rules"], "\(label): rules kept")
                if name != "flow" { // One-line groups are left alone; a group of its own is added.
                    var wanted = before["proxy-groups"]!.arrayValue!
                    var first = wanted[0].objectValue!
                    first["proxies"] = .array(first["proxies"]!.arrayValue! + [.string("Mine")])
                    wanted[0] = .object(first)
                    check(result["proxy-groups"]?.arrayValue == wanted, "\(label): only the select group gains the node")
                    let filtered = after("filter", CustomProxyStore.bakeFilterOverrides(["Auto": "HK"], into: written))
                    var auto = before["proxy-groups"]!.arrayValue![1].objectValue!
                    auto["filter"] = .string("HK")
                    check(filtered["proxy-groups"]?.arrayValue?.last == .object(auto), "\(label): filter")
                } else {
                    check(result["proxy-groups"]?.arrayValue?.count == 3, "\(label): own group")
                }
                check(CustomProxyStore.bakeProxies([node], into: baked) == baked, "\(label): node twice")
            }
        }
        let flowFirst = "proxies:\n- name: A\n  type: ss\nproxy-groups:\n- proxies: [A]\n  name: G\n  type: select\n"
        let result = try? YamlParser.parse(CustomProxyStore.bakeProxies([node], into: flowFirst))
        check(result?.objectValue?["proxy-groups"]?.arrayValue?.first?.objectValue?["proxies"] == .array([.string("A"), .string("Mine")]),
              "members first in the group")
    }

    static func testRuleProviders() {
        for (name, pad) in [("indented", "      "), ("aligned", "    ")] {
            let text = "rule-providers:\n  Mine:\n    type: inline\n    payload:\n\(pad)- a.test\n\(pad)- b.test\n    behavior: domain\n  Other:\n    type: http\n"
            let scanned = MitmModuleStore().scanRuleProviders(in: text)
            check(scanned?["Mine"] == ["type": .string("inline"), "behavior": .string("domain"),
                                       "payload": .array([.string("a.test"), .string("b.test")])]
                && scanned?["Other"] == ["type": .string("http")], "rule provider payload, \(name): \(String(describing: scanned))")
        }
    }

    static func testDisplayName() {
        for (name, text) in shapes where name != "flow" {
            check(ProfileStore.orphanProfileDisplayName(yamlText: text) == "🚀 Pick", "recovered profile name, \(name)")
        }
    }

    static func main() {
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        if CommandLine.arguments.count > 1 { return report(CommandLine.arguments[1]) }
        testReading()
        testProviders()
        testWriting()
        testRuleProviders()
        testDisplayName()
        print(failures == 0 ? "PASS: groups and nodes from the profile's own file" : "\(failures) failures")
        try? FileManager.default.removeItem(at: directory)
        if failures > 0 { exit(1) }
    }

    /// `test_local_proxy_groups.py FILE`: counts only, for a file with real nodes in it.
    static func report(_ path: String) {
        let start = Date()
        let parsed = ProfileStore().localProxyGroups(for: Profile(url: URL(fileURLWithPath: path)))
        let milliseconds = Int(Date().timeIntervalSince(start) * 1000)
        let known = Set((parsed?.nodes.map(\.name) ?? []) + (parsed?.groups.map(\.name) ?? []) + ["DIRECT", "REJECT"])
        print("groups \(parsed?.groups.count ?? 0), nodes \(parsed?.nodes.count ?? 0),",
              "members \(parsed?.groups.map(\.nodeNames.count) ?? []),",
              "all members known \(parsed?.groups.allSatisfy { $0.nodeNames.allSatisfy(known.contains) } ?? false), \(milliseconds) ms")
    }
}
