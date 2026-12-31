import Foundation

// The fixture generator only needs MinimalConfig.yaml; these two
// constants satisfy its writeToSharedConfig helper without linking
// the app's ConfigStore.
enum ConfigStore {
    static let appGroupID = AppIdentity.appGroupID
    static let configFileName = "config.yaml"
}

@main
struct WireGuardCoreFixtures {
    struct Case {
        let name: String
        let source: String
        let patch: [[String: Any]]
        let expectValid: Bool
        let expectErrorContains: String
        var expectExplicitGroupMembers: [String] = []
        var expectNoExplicitGroupMembers: [String] = []
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: WireGuardCoreFixtures <output.json>\n", stderr)
            exit(2)
        }
        let priv = String(repeating: "A", count: 43) + "="
        let pub = String(repeating: "B", count: 43) + "="
        let record = WireGuardProxyRecord(
            name: "wg", type: "wireguard", server: "203.0.113.1", port: 51820, udp: true,
            wgPrivateKey: priv, wgPublicKey: pub,
            wgIp: "10.0.0.2/32", wgAllowedIps: ["0.0.0.0/0", "::/0"],
            wgDns: ["1.1.1.1"], wgRemoteDnsResolve: true)
        let records = [record]
        let rules = """
        rules:
          - IP-CIDR,10.0.0.0/24,wg
          - MATCH,wg
        """
        let topRules = """
        rules:
        - IP-CIDR,10.0.0.0/24,wg
        - MATCH,wg
        """
        func withRules(_ base: String) -> String {
            if base.contains("rules: []") {
                return base.replacingOccurrences(of: "rules: []", with: rules.trimmingCharacters(in: .newlines))
            }
            return base + "\n" + rules
        }
        let minimalSource = withRules(MinimalConfig.yaml)
        let normalSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old]
        """ + "\n" + rules
        let topLevelSource = """
        mode: rule
        proxies:
        - name: old
          type: direct
        proxy-groups:
        - name: PROXY
          type: select
          proxies:
          - old
        """ + "\n" + topRules
        let providersSource = """
        mode: rule
        proxy-providers:
          p:
            type: inline
            payload:
              - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            use: [p]
        """ + "\n" + rules
        let inlineFlowSource = """
        mode: rule
        proxies: [{name: old, type: direct}]
        proxy-groups: [{name: PROXY, type: select, proxies: [old]}]
        """ + "\n" + rules
        let anchorSource = """
        mode: rule
        proxies:
          - &base
            name: old
            type: direct
          - <<: *base
            name: old2
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old, old2]
        """ + "\n" + rules
        let oldBakedSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        # concord-ios 自定义代理 开始
          - name: wg
            type: wireguard
            server: stale.example
            port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old, wg]
        """ + "\n" + rules
        let oldDeletedSource = """
        mode: rule
        proxies:
        # concord-ios 自定义代理 开始
        - name: gone
          type: wireguard
          server: stale.example
          port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
        - name: PROXY
          type: select
          proxies:
          - gone
          - DIRECT
        """ + "\n" + topRules
        let invalidSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        rules:
          - IP-CIDR,10.0.0.0/24,missing
          - MATCH,missing
        """

        var cases: [Case] = []
        func addInjected(_ name: String, _ source: String,
                         explicitMembers: [String] = [],
                         noExplicitMembers: [String] = []) {
            let patch = WireGuardInjection.injectionPatch(sourceText: source, records: records)
            cases.append(Case(name: name, source: source, patch: patch,
                              expectValid: true, expectErrorContains: "",
                              expectExplicitGroupMembers: explicitMembers,
                              expectNoExplicitGroupMembers: noExplicitMembers))
        }
        addInjected("no_subscription_minimal", minimalSource)
        addInjected("normal_subscription", normalSource)
        addInjected("proxy_providers_only", providersSource)
        addInjected("custom_subscription", inlineFlowSource)
        addInjected("top_level_lists", topLevelSource)
        addInjected("inline_flow", normalSource.replacingOccurrences(
            of: "proxies:\n  - {name: old, type: direct}\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies: [old]",
            with: "proxies: [{name: old, type: direct}]\nproxy-groups: [{name: PROXY, type: select, proxies: [old]}]"))
        addInjected("anchors_alias_merge", anchorSource)
        addInjected("old_node_written", oldBakedSource)
        addInjected("old_node_deleted", oldDeletedSource)

        // WireGuard node name equal to an existing proxy group: skipped so
        // the core accepts; injecting it anyway would be rejected.
        let wgGroupSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: wg
            type: select
            proxies: [old]
        """ + "\n" + rules
        addInjected("proxy_group_name_conflict_skipped", wgGroupSource)
        let wgDefinition = records[0].coreDefinition()!
        cases.append(Case(name: "proxy_group_name_conflict_unhandled_rejected",
                          source: wgGroupSource,
                          patch: [["op": "append", "path": "/proxies", "value": [wgDefinition]]],
                          expectValid: false, expectErrorContains: "duplicate name"))

        // `proxies:` with a null value.
        let proxiesNullSource = """
        mode: rule
        proxies:
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [DIRECT]
        """ + "\n" + rules
        addInjected("proxies_null", proxiesNullSource)

        // Group with only `use:`, and include-all groups (node must not be
        // appended explicitly to include-all groups).
        addInjected("group_use_only", providersSource)
        let includeAllSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            include-all: true
        """ + "\n" + rules
        addInjected("group_include_all", includeAllSource, noExplicitMembers: ["wg"])
        let includeAllProxiesSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            include-all-proxies: true
        """ + "\n" + rules
        addInjected("group_include_all_proxies", includeAllProxiesSource, noExplicitMembers: ["wg"])

        // Nested helper anchors and anchors defined in proxies referenced by groups.
        let nestedHelperAnchorSource = """
        mode: rule
        x-templates:
          base: &base
            type: select
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - <<: *base
            name: PROXY
            proxies: [old]
        """ + "\n" + rules
        addInjected("nested_helper_anchor", nestedHelperAnchorSource)
        let crossSectionAnchorSource = """
        mode: rule
        proxies:
          - &base
            name: old
            type: direct
          - <<: *base
            name: old2
        proxy-groups:
          - <<: *base
            name: PROXY
            type: select
            proxies: [old, old2]
        """ + "\n" + rules
        addInjected("group_anchor_from_proxies", crossSectionAnchorSource)

        // Numeric YAML node/member names survive stale-member replacement.
        let numericStaleSource = """
        mode: rule
        proxies:
          - name: 2024
            type: direct
        # concord-ios 自定义代理 开始
          - name: gone
            type: wireguard
            server: stale.example
            port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - 2024
              - gone
              - DIRECT
        """ + "\n" + rules
        addInjected("numeric_member_kept", numericStaleSource, explicitMembers: ["2024"])
        var numericRecord = record
        numericRecord.name = "2024"
        let numericConflictSource = """
        mode: rule
        proxies:
          - name: 2024
            type: direct
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [2024]
        rules:
          - MATCH,PROXY
        """
        let numericConflictPatch = WireGuardInjection.injectionPatch(
            sourceText: numericConflictSource, records: [numericRecord])
        cases.append(Case(name: "numeric_name_conflict_skipped", source: numericConflictSource,
                          patch: numericConflictPatch, expectValid: true, expectErrorContains: ""))

        let emptyAnalysisPatch = WireGuardInjection.injectionPatch(sourceText: invalidSource, records: [])
        cases.append(Case(name: "rule_missing_node_rejected", source: invalidSource,
                          patch: emptyAnalysisPatch, expectValid: false,
                          expectErrorContains: "missing"))

        // Apply-time source analysis + saved switches (all routes) drive
        // both the injection patch and the routing plan. The same
        // switch bytes are used with two subscriptions: one normal,
        // one whose proxy group has the same name as the WireGuard node.
        let switchesData = NetworkRouting.encodeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(
                name: "wg", allowedIPs: ["0.0.0.0/0", "::/0"],
                claims: ["10.0.0.0/24"])],
            rest: .network(.wireguard), restNode: "wg"))!
        let sharedSwitches = NetworkRouting.decodeSwitches(from: switchesData)
        func applyCase(_ name: String, _ source: String, _ mesh: [String: Any]? = nil,
                       expectLastRule: String? = nil, expectValid: Bool = true) -> Case {
            let analysis = WireGuardInjection.analyze(sourceText: source, records: records)
            let plan = NetworkRouting.applyPlan(
                switches: sharedSwitches, mesh: mesh, proxyMode: "rule",
                baseRules: [], injectableNodeNames: analysis.injectableNames)
            if let expectLastRule {
                precondition(plan.rules.last == expectLastRule,
                             "\(name): expected \(expectLastRule), got \(plan.rules)")
            }
            var patch = analysis.patch
            if let mode = plan.mode {
                patch.append(["op": "replace", "path": "/mode", "value": mode])
            }
            if !plan.rules.isEmpty {
                patch.append(["op": "replace", "path": "/rules", "value": plan.rules])
            }
            return Case(name: name, source: source, patch: patch,
                        expectValid: expectValid, expectErrorContains: "")
        }
        let applyNormalSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old]
        rules:
          - MATCH,PROXY
        """
        let applyGroupConflictSource = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: wg
            type: select
            proxies: [old]
        rules:
          - MATCH,wg
        """
        cases.append(applyCase("same_switches_normal_subscription", applyNormalSource,
                               expectLastRule: "MATCH,wg"))
        cases.append(applyCase("same_switches_group_conflict_subscription", applyGroupConflictSource,
                               expectLastRule: "MATCH,DIRECT"))
        let missingRestSource = applyNormalSource
        let missingRestSwitches = NetworkRouting.decodeSwitches(from: NetworkRouting.encodeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(
                name: "wg", allowedIPs: ["0.0.0.0/0", "::/0"],
                claims: ["10.0.0.0/24"])],
            rest: .network(.wireguard), restNode: "gone"))!)
        let missingRestAnalysis = WireGuardInjection.analyze(sourceText: missingRestSource, records: records)
        let missingRestPlan = NetworkRouting.applyPlan(
            switches: missingRestSwitches, mesh: nil, proxyMode: "rule",
            baseRules: [], injectableNodeNames: missingRestAnalysis.injectableNames)
        precondition(missingRestPlan.rules.last == "MATCH,DIRECT",
                     "unavailable rest node must fall back to MATCH,DIRECT: \(missingRestPlan.rules)")
        var missingRestPatch = missingRestAnalysis.patch
        if let mode = missingRestPlan.mode {
            missingRestPatch.append(["op": "replace", "path": "/mode", "value": mode])
        }
        if !missingRestPlan.rules.isEmpty {
            missingRestPatch.append(["op": "replace", "path": "/rules", "value": missingRestPlan.rules])
        }
        cases.append(Case(name: "wireguard_rest_unavailable_node_direct",
                          source: missingRestSource, patch: missingRestPatch,
                          expectValid: true, expectErrorContains: ""))

        let baseForMesh = MinimalConfig.yaml.replacingOccurrences(of: "rules: []", with: "")
        func meshCase(_ enable: Bool) -> Case {
            let patch: [[String: Any]] = [
                ["op": "replace", "path": "/mesh",
                 "value": ["tailscale": ["enable": enable]]],
                ["op": "prepend", "path": "/rules", "value": ["MATCH,TAILSCALE"]],
            ]
            return Case(name: enable ? "mesh_tailscale_enabled" : "mesh_tailscale_disabled",
                        source: baseForMesh, patch: patch,
                        expectValid: enable, expectErrorContains: enable ? "" : "TAILSCALE")
        }
        cases.append(meshCase(true))
        cases.append(meshCase(false))

        let output: [String: Any] = [
            "cases": cases.map { c in
                [
                    "name": c.name,
                    "source": c.source,
                    "patch": c.patch,
                    "expectValid": c.expectValid,
                    "expectErrorContains": c.expectErrorContains,
                    "expectExplicitGroupMembers": c.expectExplicitGroupMembers,
                    "expectNoExplicitGroupMembers": c.expectNoExplicitGroupMembers,
                ] as [String: Any]
            }
        ]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
