import Foundation
#if canImport(os)
import os
#endif

/// Mirrors `String.l10n(zh:)` without requiring Localization.swift, so this
/// file still compiles in the standalone Foundation tests and the packet
/// tunnel target alike. Falls back to the Chinese source text when no string
/// table is present.
private func wgL10n(_ key: String, zh: String, _ arguments: CustomStringConvertible...) -> String {
    let code = UserDefaults.standard.string(forKey: "ConcordiOS.appLanguage") ?? ""
    let bundle: Bundle
    if !code.isEmpty,
       let path = Bundle.main.path(forResource: code, ofType: "lproj"),
       let picked = Bundle(path: path) {
        bundle = picked
    } else {
        bundle = .main
    }
    var format = zh
    let value = NSLocalizedString(key, bundle: bundle, comment: "")
    if value != key {
        format = value
    } else if let zhPath = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"),
              let zhBundle = Bundle(path: zhPath) {
        let zhValue = NSLocalizedString(key, bundle: zhBundle, comment: "")
        if zhValue != key { format = zhValue }
    }
    guard !arguments.isEmpty else { return format }
    return String(format: format, arguments: arguments.map { $0.description as CVarArg })
}

// MARK: - Apply-time WireGuard injection
//
// WireGuard nodes live in the App Group (custom-proxies.json /
// custom-proxies-raw.json), not in the user's subscription file.
// Both cores (the app-side AppCore and the PacketTunnel extension)
// apply a profile through the core's compose recipe, so the nodes are
// injected at apply time with compose patch entries:
//   * append/replace them under /proxies (append works even when the
//     source has no `proxies:` key — MinimalConfig, proxy-providers-
//     only subscriptions, inline `proxies: []`),
//   * add them to visible select groups (or create the same fallback
//     `自定义代理` group the old bake used),
//   * neutralise nodes written into a profile by older builds (the
//     `# concord-ios 自定义代理 开始/结束` marker block): a matching
//     old node is replaced in place (no duplicate name), and a stale
//     old node no longer in the store is deleted together with its
//     group references.
//
// This file is compiled into BOTH the app and the PacketTunnel target
// together with the shared JSONValue and YamlParser files. Only the
// extracted top-level `proxies` / `proxy-groups` sections (plus any
// top-level anchor-holder sections) are parsed by YamlParser; the
// rules section is never parsed here. Parse failures degrade safely:
// no injection and no injectable names, with key-free diagnostics.

struct WireGuardPeerRecord: Codable, Equatable {
    var server: String? = nil
    var port: Int? = nil
    var publicKey: String? = nil
    var preSharedKey: String? = nil
    var allowedIps: [String]? = nil
}

struct WireGuardProxyRecord: Codable, Equatable {
    var name: String? = nil
    var type: String? = nil
    var server: String? = nil
    var port: Int? = nil
    var udp: Bool? = nil
    var dialerProxy: String? = nil
    var tfo: Bool? = nil
    var mptcp: Bool? = nil
    var interfaceName: String? = nil
    var routingMark: Int? = nil
    var ipVersion: String? = nil
    var wgPrivateKey: String? = nil
    var wgPublicKey: String? = nil
    var wgPreSharedKey: String? = nil
    var wgIp: String? = nil
    var wgIpv6: String? = nil
    var wgAllowedIps: [String]? = nil
    var wgMtu: Int? = nil
    var wgDns: [String]? = nil
    var wgPersistentKeepalive: Int? = nil
    var wgRefreshServerIpInterval: Int? = nil
    var wgRemoteDnsResolve: Bool? = nil
    var wgExtraPeers: [WireGuardPeerRecord]? = nil
    /// Routing-only claim; deliberately NOT written to the core node.
    var wgClaims: [String]? = nil

    /// Why this stored node cannot be injected safely, matching the
    /// app-side WireGuard validation (CustomProxy.missingRequiredField).
    /// Returns nil when the node is usable.
    func validationProblem() -> String? {
        guard (type ?? "wireguard") == "wireguard" else { return wgL10n("wg.error.invalidType", zh: "类型不是 wireguard") }
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return wgL10n("field.name", zh: "名称") }
        guard let key = wgPrivateKey, !key.isEmpty else { return wgL10n("field.privateKey", zh: "私钥") }
        guard let server, !server.isEmpty else { return wgL10n("field.server", zh: "服务器") }
        guard let port, port > 0 else { return wgL10n("field.port", zh: "端口") }
        let extras = wgExtraPeers ?? []
        if extras.isEmpty && (wgPublicKey ?? "").isEmpty { return wgL10n("field.publicKey", zh: "公钥") }
        if extras.contains(where: {
            ($0.server ?? "").isEmpty || ($0.port ?? 0) <= 0 || ($0.publicKey ?? "").isEmpty
        }) {
            return wgL10n("field.extraPeers", zh: "额外 Peer 配置不完整")
        }
        if (wgIp ?? "").isEmpty && (wgIpv6 ?? "").isEmpty { return wgL10n("field.ip", zh: "IP 地址") }
        return nil
    }

    /// The core YAML mapping for this WireGuard node (same keys as
    /// CustomProxy.yamlLines). Returns nil unless this is a complete
    /// wireguard node.
    func coreDefinition() -> [String: Any]? {
        guard (type ?? "wireguard") == "wireguard",
              let name, !name.isEmpty,
              let server, !server.isEmpty,
              let port, port > 0 else { return nil }
        var dict: [String: Any] = [
            "name": name,
            "type": "wireguard",
            "server": server,
            "port": port,
            "udp": true,
        ]
        func key(_ value: String) -> String { WireGuardInjection.normalizedKey(value) ?? value }
        if let value = wgPrivateKey, !value.isEmpty { dict["private-key"] = key(value) }
        let extras = wgExtraPeers ?? []
        if extras.isEmpty {
            if let value = wgPublicKey, !value.isEmpty { dict["public-key"] = key(value) }
            if let value = wgPreSharedKey, !value.isEmpty { dict["pre-shared-key"] = key(value) }
            if let value = wgIp, !value.isEmpty { dict["ip"] = value }
            if let value = wgIpv6, !value.isEmpty { dict["ipv6"] = value }
            if let value = wgAllowedIps, !value.isEmpty { dict["allowed-ips"] = value }
        } else {
            if let value = wgIp, !value.isEmpty { dict["ip"] = value }
            if let value = wgIpv6, !value.isEmpty { dict["ipv6"] = value }
            var peers: [[String: Any]] = []
            var first: [String: Any] = ["server": server, "port": port]
            if let value = wgPublicKey, !value.isEmpty { first["public-key"] = key(value) }
            if let value = wgPreSharedKey, !value.isEmpty { first["pre-shared-key"] = key(value) }
            if let value = wgAllowedIps, !value.isEmpty { first["allowed-ips"] = value }
            peers.append(first)
            for extra in extras {
                guard let host = extra.server, !host.isEmpty,
                      let extraPort = extra.port, extraPort > 0 else { continue }
                var item: [String: Any] = ["server": host, "port": extraPort]
                if let value = extra.publicKey, !value.isEmpty { item["public-key"] = key(value) }
                if let value = extra.preSharedKey, !value.isEmpty { item["pre-shared-key"] = key(value) }
                if let value = extra.allowedIps, !value.isEmpty { item["allowed-ips"] = value }
                peers.append(item)
            }
            dict["peers"] = WireGuardInjection.peersForCore(peers) { $0["allowed-ips"] as? [String] ?? [] }
        }
        if let value = wgMtu { dict["mtu"] = value }
        if let value = wgDns, !value.isEmpty { dict["dns"] = value }
        if let value = wgPersistentKeepalive { dict["persistent-keepalive"] = value }
        if let value = WireGuardInjection.refreshInterval(
            explicit: wgRefreshServerIpInterval,
            servers: [server] + extras.compactMap(\.server)) { dict["refresh-server-ip-interval"] = value }
        if wgRemoteDnsResolve == true { dict["remote-dns-resolve"] = true }
        if tfo == true { dict["tfo"] = true }
        if mptcp == true { dict["mptcp"] = true }
        if let value = interfaceName, !value.isEmpty { dict["interface-name"] = value }
        if let value = routingMark { dict["routing-mark"] = value }
        if let value = ipVersion, !value.isEmpty { dict["ip-version"] = value }
        if let value = dialerProxy, !value.isEmpty { dict["dialer-proxy"] = value }
        return dict
    }
}

enum WireGuardInjection {
    static let appGroupID = AppIdentity.appGroupID
    static let customProxiesFileName = "custom-proxies.json"
    static let rawProxiesFileName = "custom-proxies-raw.json"
    static let beginMarker = "# concord-ios 自定义代理 开始"
    static let endMarker = "# concord-ios 自定义代理 结束"
    static let fallbackGroupName = "自定义代理"

    /// Built-in outbound names reserved by the core (builtin::names(),
    /// undefined_outbounds and the Tailscale mesh outbound). A node may
    /// never use one of these names: saving rejects it and an existing
    /// stored node with one of these names is never injected.
    static let builtinOutboundNames: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL",
        "REJECT-NO-DROP", "REJECT-TINYGIF", "REJECT-IMG", "REJECT-DICT", "REJECT-ARRAY",
        "REJECT-200", "REJECT-VIDEO", "TAILSCALE",
    ]

    /// App-side mark on a raw definition, see `CustomProxy.wgHomeSubnetDismissed`.
    static let homeSubnetDismissedKey = "home-subnet-dismissed"

    /// Seconds between two lookups of an endpoint given by name, so a node
    /// comes back by itself after the home connection gets a new public IP.
    static let defaultRefreshInterval = 60

    /// The user's own value (0 = never) wins; addresses need no lookup.
    static func refreshInterval(explicit: Int?, servers: [String]) -> Int? {
        if let explicit { return explicit }
        let hasName = servers.contains { raw in
            let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            var v4 = in_addr()
            var v6 = in6_addr()
            return !host.isEmpty && inet_pton(AF_INET, host, &v4) != 1 && inet_pton(AF_INET6, host, &v6) != 1
        }
        return hasName ? defaultRefreshInterval : nil
    }

    /// The core refuses the whole config when one of several peers has no
    /// AllowedIPs. WireGuard sends nothing to such a peer, so it is left out.
    static func peersForCore<Peer>(_ peers: [Peer], allowedIPs: (Peer) -> [String]) -> [Peer] {
        let used = peers.filter { !allowedIPs($0).isEmpty }
        return used.isEmpty ? peers : used
    }

    static func isBuiltinOutboundName(_ name: String) -> Bool {
        builtinOutboundNames.contains(name)
    }

    /// Decode a WireGuard key accepting standard Base64, URL-safe Base64
    /// (`-`/`_`) and missing padding, but requiring exactly 32 bytes.
    /// Returns the canonical standard padded Base64 string that the core
    /// accepts (upstream `proxy/src/wireguard/config.rs::key()` uses
    /// `base64::engine::general_purpose::STANDARD.decode`), or nil.
    static func normalizedKey(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Already standard padded Base64: keep it verbatim (the core's
        // STANDARD decoder accepts the standard alphabet + padding).
        if !trimmed.contains("-"), !trimmed.contains("_"), trimmed.count % 4 == 0,
           let data = Data(base64Encoded: trimmed), data.count == 32 {
            return trimmed
        }
        let replaced = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let body: String
        if replaced.hasSuffix("==") {
            body = String(replaced.dropLast(2))
        } else if replaced.hasSuffix("=") {
            body = String(replaced.dropLast())
        } else {
            body = replaced
        }
        guard !body.isEmpty, !body.contains("=") else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        guard body.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        let remainder = body.count % 4
        guard remainder != 1 else { return nil }
        let padded = body + String(repeating: "=", count: remainder == 0 ? 0 : 4 - remainder)
        guard let data = Data(base64Encoded: padded), data.count == 32 else { return nil }
        return data.base64EncodedString()
    }

    private static func normalizedKeyFields(_ definition: [String: Any]) -> [String: Any] {
        var out = definition
        for key in ["private-key", "public-key", "pre-shared-key"] {
            if let value = out[key] as? String, let normalized = normalizedKey(value) {
                out[key] = normalized
            }
        }
        if let peers = out["peers"] as? [[String: Any]] {
            out["peers"] = peers.map { normalizedKeyFields($0) }
        }
        return out
    }

#if canImport(os)
    private static let logger = Logger(subsystem: AppIdentity.logSubsystem, category: "WireGuardInjection")
#endif

    /// Result of analysing a source profile once: the compose
    /// entries to inject, the names that will actually exist in the
    /// core because of this injection, names that collide with a
    /// literal subscription node (never injected), and safe
    /// diagnostics (never containing key material).
    struct Analysis {
        let patch: [[String: Any]]
        let injectableNames: Set<String>
        let conflictNames: Set<String>
        /// Conflicts broken down for accurate user-facing messages.
        let subscriptionConflicts: Set<String>
        let groupConflicts: Set<String>
        let builtinConflicts: Set<String>
        let degraded: Bool
        /// Parse failures that skipped injection (already included in notes).
        let degradedNotes: [String]
        let notes: [String]
        /// Names already present in the source config (for one-shot name checks).
        let existingSubscriptionNames: Set<String>
        let existingGroupNames: Set<String>
    }

    // MARK: Loading from the App Group

    static func loadStoredDefinitions(container: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupID)) -> [(name: String, definition: [String: Any])] {
        guard let container else { return [] }
        var out: [(String, [String: Any])] = []
        var seen = Set<String>()
        if let data = try? Data(contentsOf: container.appendingPathComponent(customProxiesFileName)),
           let records = try? JSONDecoder().decode([WireGuardProxyRecord].self, from: data) {
            for record in records {
                guard record.validationProblem() == nil,
                      let definition = record.coreDefinition(),
                      let name = definition["name"] as? String,
                      !seen.contains(name), !isBuiltinOutboundName(name) else { continue }
                seen.insert(name)
                out.append((name, definition))
            }
        }
        if let data = try? Data(contentsOf: container.appendingPathComponent(rawProxiesFileName)),
           let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for definition in array {
                guard let type = definition["type"] as? String, type == "wireguard",
                      let name = definition["name"] as? String, !name.isEmpty,
                      !seen.contains(name), !isBuiltinOutboundName(name),
                      usableRawDefinition(definition) else { continue }
                seen.insert(name)
                var core = normalizedKeyFields(definition)
                if let peers = core["peers"] as? [[String: Any]], !peers.isEmpty { core["peers"] = rawPeersForCore(peers) }
                core.removeValue(forKey: homeSubnetDismissedKey)
                if core["refresh-server-ip-interval"] == nil {
                    let peers = (core["peers"] as? [[String: Any]]) ?? []
                    let servers = (peers.isEmpty ? [core] : peers).compactMap { $0["server"] as? String }
                    if let interval = refreshInterval(explicit: nil, servers: servers) {
                        core["refresh-server-ip-interval"] = interval
                    }
                }
                out.append((name, core))
            }
        }
        return out
    }

    /// A raw peer whose last subnet moved elsewhere stays in the saved node and is only
    /// left out here, as with a form node; it must not take the whole node down.
    private static func rawPeersForCore(_ peers: [[String: Any]]) -> [[String: Any]] {
        peersForCore(peers) { peer in
            guard let allowed = peer["allowed-ips"] else { return [] }
            return (allowed as? [Any])?.map { "\($0)" } ?? ["\(allowed)"]
        }
    }

    static func usableRawDefinition(_ definition: [String: Any]) -> Bool {
        guard let key = definition["private-key"] as? String, !key.isEmpty else { return false }
        if let peers = definition["peers"] as? [[String: Any]], !peers.isEmpty {
            return rawPeersForCore(peers).allSatisfy { peer in
                guard let allowed = peer["allowed-ips"] as? [Any], !allowed.isEmpty else { return false }
                return true
            }
        }
        guard let server = definition["server"] as? String, !server.isEmpty,
              let port = (definition["port"] as? NSNumber)?.intValue, port > 0 else { return false }
        return true
    }

    // MARK: Compose patch / pure helpers

    /// Single analysis of a source profile path: the same Analysis
    /// supplies both the injection patch and the injectable node
    /// names used by the routing plan at apply time (AppCore and
    /// PacketTunnel), so the source file is read/parsed once.
    static func analyzeSource(sourcePath: String, container: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupID)) -> Analysis {
        let text: String
        do {
            text = try String(contentsOfFile: sourcePath, encoding: .utf8)
        } catch {
            let note = wgL10n("wg.note.sourceUnreadable", zh: "无法读取源配置，已跳过 WireGuard 注入")
            logNotes([note])
            return Analysis(patch: [], injectableNames: [], conflictNames: [],
                            subscriptionConflicts: [], groupConflicts: [], builtinConflicts: [],
                            degraded: true, degradedNotes: [note], notes: [note],
                            existingSubscriptionNames: [], existingGroupNames: [])
        }
        let analysis = analyze(sourceText: text, definitions: loadStoredDefinitions(container: container))
        logNotes(analysis.notes)
        return analysis
    }

    /// Injection patch entries for a source profile path (read from
    /// disk). Missing/unreadable source or no WireGuard nodes = [].
    static func injectionPatch(sourcePath: String, container: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupID)) -> [[String: Any]] {
        analyzeSource(sourcePath: sourcePath, container: container).patch
    }

    static func injectionPatch(sourceText: String, records: [WireGuardProxyRecord]) -> [[String: Any]] {
        analyze(sourceText: sourceText, definitions: definitions(from: records)).patch
    }

    static func injectionPatch(sourceText: String, definitions: [(name: String, definition: [String: Any])]) -> [[String: Any]] {
        analyze(sourceText: sourceText, definitions: definitions).patch
    }

    /// Pure function shared by the app and extension: the names of
    /// WireGuard nodes that will actually be injected into the
    /// source profile (appended, or replacing an old baked node).
    /// Names conflicting with a literal subscription proxy are
    /// excluded, as is everything when the source cannot be parsed.
    /// 2A uses this to filter `wireguardRoutes` so rules never point
    /// at a subscription node with the same name.
    static func injectableNodeNames(sourceText: String,
                                    definitions: [(name: String, definition: [String: Any])]) -> Set<String> {
        analyze(sourceText: sourceText, definitions: definitions).injectableNames
    }

    static func injectableNodeNames(sourceText: String, records: [WireGuardProxyRecord]) -> Set<String> {
        injectableNodeNames(sourceText: sourceText, definitions: definitions(from: records))
    }

    static func analyze(sourceText: String, requestedNames: [String]) -> Analysis {
        let defs = requestedNames.map { ($0, ["name": $0, "type": "wireguard"]) }
        return analyze(sourceText: sourceText, definitions: defs)
    }

    static func injectableNodeNames(sourceText: String, requestedNames: [String]) -> Set<String> {
        analyze(sourceText: sourceText, requestedNames: requestedNames).injectableNames
    }

    static func injectableNodeNames(sourcePath: String, container: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupID)) -> Set<String> {
        guard let text = try? String(contentsOfFile: sourcePath, encoding: .utf8) else { return [] }
        return injectableNodeNames(sourceText: text, definitions: loadStoredDefinitions(container: container))
    }

    static func conflictNames(sourceText: String, requestedNames: [String]) -> Set<String> {
        let defs = requestedNames.map { ($0, ["name": $0, "type": "wireguard"]) }
        return analyze(sourceText: sourceText, definitions: defs).conflictNames
    }

    static func analyze(sourceText: String, records: [WireGuardProxyRecord]) -> Analysis {
        analyze(sourceText: sourceText, definitions: definitions(from: records))
    }

    static func analyze(sourceText: String,
                        definitions: [(name: String, definition: [String: Any])]) -> Analysis {
        var deduped: [(name: String, definition: [String: Any])] = []
        var seenDefs = Set<String>()
        for item in definitions where !item.name.isEmpty && !seenDefs.contains(item.name) {
            seenDefs.insert(item.name)
            deduped.append(item)
        }
        let defNames = seenDefs
        var notes: [String] = []
        let degradedNotes: [String] = []

        let splitLines = sourceText.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        let extracted = extractSections(splitLines, wanted: ["proxies", "proxy-groups"])

        func degradedAnalysis(subscription: Set<String> = [],
                              group: Set<String> = [],
                              builtin: Set<String> = [],
                              existingSubscription: Set<String> = [],
                              existingGroups: Set<String> = [],
                              note: String) -> Analysis {
            let conflicts = subscription.union(group).union(builtin)
            return Analysis(patch: [], injectableNames: [], conflictNames: conflicts,
                            subscriptionConflicts: subscription,
                            groupConflicts: group,
                            builtinConflicts: builtin,
                            degraded: true,
                            degradedNotes: [note],
                            notes: conflictNotes(subscription: subscription, group: group, builtin: builtin) + [note],
                            existingSubscriptionNames: existingSubscription,
                            existingGroupNames: existingGroups)
        }

        // Legacy baked nodes are identified by the marker block in the
        // raw text (comments are gone after YAML parsing), so parse
        // the marker blocks separately as their own proxies list.
        let markerEntries: [ParsedProxyEntry]
        if extracted.hasMarker {
            let marker = parseMarkerBlocks(splitLines)
            if let markerError = marker.error {
                let line = (markerError as? YamlParserError)?.line
                let note = line.map {
                    wgL10n("wg.note.markerParseFailedAtLine", zh: "旧版 WireGuard 标记块解析失败（第 %@ 行），已跳过本次 WireGuard 注入（节点仍可保存）", "\($0)")
                } ?? wgL10n("wg.note.markerParseFailed", zh: "旧版 WireGuard 标记块解析失败，已跳过本次 WireGuard 注入（节点仍可保存）")
                return degradedAnalysis(note: note)
            }
            markerEntries = marker.entries
        } else {
            markerEntries = []
        }
        let markerNames = Set(markerEntries.map(\.name).filter { !$0.isEmpty })

        // Parse only the extracted proxies / proxy-groups sections
        // with the shared YAML parser (never the whole profile: the
        // rules section can be tens of thousands of lines). A target
        // that references an anchor we did not collect falls back to
        // parsing every top-level section except rules once; normal
        // profiles stay on the fast path.
        var proxiesResult = parseExtractedSection(
            key: "proxies", section: extracted.proxies, anchors: extracted.anchors)
        if case .failure = proxiesResult, extracted.proxies != nil {
            proxiesResult = parseAllSectionsExceptRules(key: "proxies", lines: splitLines)
        }
        let proxies: [ParsedProxyEntry]
        switch proxiesResult {
        case .success(let entries):
            proxies = entries.enumerated().map { index, item in
                ParsedProxyEntry(index: index, name: item.name, type: item.type,
                                 isBaked: markerNames.contains(item.name))
            }
        case .failure(let error):
            let line = (error as? YamlParserError)?.line
            let note = line.map {
                wgL10n("wg.note.proxiesParseFailedAtLine", zh: "proxies 段解析失败（第 %@ 行），已跳过本次 WireGuard 注入（节点仍可保存）", "\($0)")
            } ?? wgL10n("wg.note.proxiesParseFailed", zh: "proxies 段解析失败，已跳过本次 WireGuard 注入（节点仍可保存）")
            return degradedAnalysis(note: note)
        }

        var groupsResult = parseExtractedSection(
            key: "proxy-groups", section: extracted.proxyGroups, anchors: extracted.anchors)
        if case .failure = groupsResult, extracted.proxyGroups != nil {
            groupsResult = parseAllSectionsExceptRules(key: "proxy-groups", lines: splitLines)
        }
        let groups: [ParsedGroupEntry]
        let groupsOK: Bool
        switch groupsResult {
        case .success(let entries):
            groups = entries.enumerated().map { index, item in
                ParsedGroupEntry(index: index, name: item.name, type: item.type,
                                 hidden: item.hidden, includeAll: item.includeAll,
                                 members: item.members)
            }
            groupsOK = true
        case .failure(let error):
            groups = []
            groupsOK = false
            let line = (error as? YamlParserError)?.line
            let note = line.map {
                wgL10n("wg.note.proxyGroupsParseFailedAtLine", zh: "proxy-groups 段解析失败（第 %@ 行），无法确认代理组名，已跳过本次 WireGuard 注入（节点仍可保存）", "\($0)")
            } ?? wgL10n("wg.note.proxyGroupsParseFailed", zh: "proxy-groups 段解析失败，无法确认代理组名，已跳过本次 WireGuard 注入（节点仍可保存）")
            // We cannot know the group names, so injecting a node could
            // collide with one and make the core reject the whole
            // profile. Leave the source untouched instead (the node is
            // still saved and the user gets an accurate reminder).
            var subscriptionConflicts = Set<String>()
            var builtinConflicts = Set<String>()
            for item in deduped {
                if isBuiltinOutboundName(item.name) {
                    builtinConflicts.insert(item.name)
                } else if let existing = proxies.first(where: { $0.name == item.name && !$0.name.isEmpty }),
                          !existing.isBaked {
                    subscriptionConflicts.insert(item.name)
                }
            }
            return degradedAnalysis(subscription: subscriptionConflicts,
                                    builtin: builtinConflicts,
                                    existingSubscription: Set(proxies.filter { !$0.isBaked && !$0.name.isEmpty }.map(\.name)),
                                    note: note)
        }

        var patch: [[String: Any]] = []
        var appended: [[String: Any]] = []
        var injectableNames: [String] = []
        var subscriptionConflicts = Set<String>()
        var groupConflicts = Set<String>()
        var builtinConflicts = Set<String>()
        let groupNames = Set(groups.map(\.name).filter { !$0.isEmpty })

        for item in deduped {
            if isBuiltinOutboundName(item.name) {
                builtinConflicts.insert(item.name)
                continue
            }
            if groupNames.contains(item.name) {
                groupConflicts.insert(item.name)
                continue
            }
            if let existing = proxies.first(where: { $0.name == item.name && !$0.name.isEmpty }) {
                if existing.isBaked {
                    patch.append([
                        "op": "replace",
                        "path": "/proxies/\(existing.index)",
                        "value": item.definition,
                    ])
                    injectableNames.append(item.name)
                } else {
                    // A literal subscription node has this name. Never
                    // append a duplicate (the core rejects duplicate
                    // names), and never let routes target this name:
                    // it belongs to the subscription node, not us.
                    subscriptionConflicts.insert(item.name)
                }
            } else {
                appended.append(item.definition)
                injectableNames.append(item.name)
            }
        }
        notes.append(contentsOf: conflictNotes(
            subscription: subscriptionConflicts, group: groupConflicts,
            builtin: builtinConflicts))
        if !appended.isEmpty {
            patch.append(["op": "append", "path": "/proxies", "value": appended])
        }

        let stale = proxies.filter {
            $0.isBaked && $0.type.lowercased() == "wireguard" && !defNames.contains($0.name)
        }
        let staleNames = Set(stale.map(\.name))

        if groupsOK {
            var hasVisibleSelect = false
            for group in groups {
                let visibleSelect = group.isSelect && !group.hidden
                if visibleSelect { hasVisibleSelect = true }
                let memberTexts = group.members.compactMap(\.text)
                let hasStale = group.members.contains { member in
                    guard let text = member.text else { return false }
                    return staleNames.contains(text)
                }
                let missing = injectableNames.filter {
                    !memberTexts.contains($0) && !staleNames.contains($0)
                }
                if hasStale {
                    var members = group.members.filter { member in
                        guard let text = member.text else { return true }
                        return !staleNames.contains(text)
                    }
                    if visibleSelect && !group.includeAll {
                        for name in missing where !members.contains(.string(name)) {
                            members.append(.string(name))
                        }
                    }
                    patch.append([
                        "op": "replace",
                        "path": "/proxy-groups/\(group.index)/proxies",
                        "value": groupMemberPatchValue(members),
                    ])
                } else if visibleSelect && !group.includeAll && !missing.isEmpty {
                    patch.append([
                        "op": "append",
                        "path": "/proxy-groups/\(group.index)/proxies",
                        "value": missing,
                    ])
                }
            }
            if !injectableNames.isEmpty && !hasVisibleSelect {
                var taken = Set(groups.map(\.name))
                taken.formUnion(proxies.map(\.name))
                taken.formUnion(defNames)
                taken.formUnion(builtinOutboundNames)
                var name = fallbackGroupName
                var suffix = 2
                while taken.contains(name) {
                    name = "\(fallbackGroupName) \(suffix)"
                    suffix += 1
                }
                let group: [String: Any] = [
                    "name": name,
                    "type": "select",
                    "proxies": injectableNames + ["DIRECT"],
                ]
                patch.append(["op": "append", "path": "/proxy-groups", "value": [group]])
            }
        }
        // Deletions last, descending so earlier indices remain valid.
        for entry in stale.sorted(by: { $0.index > $1.index }) {
            patch.append(["op": "delete", "path": "/proxies/\(entry.index)"])
        }
        let conflicts = subscriptionConflicts.union(groupConflicts).union(builtinConflicts)
        return Analysis(patch: patch,
                        injectableNames: Set(injectableNames),
                        conflictNames: conflicts,
                        subscriptionConflicts: subscriptionConflicts,
                        groupConflicts: groupConflicts,
                        builtinConflicts: builtinConflicts,
                        degraded: false,
                        degradedNotes: degradedNotes,
                        notes: notes,
                        existingSubscriptionNames: Set(proxies.filter { !$0.isBaked && !$0.name.isEmpty }.map(\.name)),
                        existingGroupNames: groupNames)
    }

    private static func conflictNotes(subscription: Set<String>,
                                      group: Set<String>,
                                      builtin: Set<String>) -> [String] {
        var out: [String] = []
        let separator = wgL10n("wg.note.listSeparator", zh: "、")
        if !builtin.isEmpty {
            let names = builtin.sorted().joined(separator: separator)
            out.append(wgL10n("wg.note.builtinConflict", zh: "WireGuard 节点名与内建出站重名，已跳过这些节点且不会为其生成分流规则：%@", names))
        }
        if !group.isEmpty {
            let names = group.sorted().joined(separator: separator)
            out.append(wgL10n("wg.note.groupConflict", zh: "WireGuard 节点与当前配置的代理组重名，已跳过这些节点且不会为其生成分流规则：%@", names))
        }
        if !subscription.isEmpty {
            let names = subscription.sorted().joined(separator: separator)
            out.append(wgL10n("wg.note.subscriptionConflict", zh: "订阅已有同名节点，已跳过这些 WireGuard 节点且不会为其生成分流规则：%@", names))
        }
        return out
    }

    private static func definitions(from records: [WireGuardProxyRecord]) -> [(name: String, definition: [String: Any])] {
        var defs: [(String, [String: Any])] = []
        var seen = Set<String>()
        for record in records {
            guard record.validationProblem() == nil,
                  let definition = record.coreDefinition(),
                  let name = definition["name"] as? String,
                  !seen.contains(name) else { continue }
            seen.insert(name)
            defs.append((name, definition))
        }
        return defs
    }

    // MARK: Logging (safe: notes never include key material)

    static func logNotes(_ notes: [String]) {
#if canImport(os)
        for note in notes {
            logger.warning("\(note, privacy: .public)")
        }
#endif
    }

    // MARK: Top-level section extraction (only wanted sections + anchor holders)

    private struct ExtractedSections {
        var proxies: String?
        var proxyGroups: String?
        var anchors: [String]
        var hasMarker: Bool
    }

    private static func topLevelKey(_ rawLine: Substring) -> String? {
        var line = rawLine
        if line.hasSuffix("\r") { line = line.dropLast() }
        guard !line.isEmpty else { return nil }
        let first = line.first!
        if first == " " || first == "\t" || first == "#" { return nil }
        if line == "---" || line == "..." { return nil }
        if first == "-" {
            let rest = line.dropFirst()
            if rest.isEmpty || rest.first == " " || rest.first == "\t" { return nil }
        }
        if first == "\"" || first == "'" {
            let quote = first
            var idx = line.index(after: line.startIndex)
            var value = ""
            var escaped = false
            while idx < line.endIndex {
                let ch = line[idx]
                if quote == "\"" {
                    if escaped {
                        value.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        break
                    } else {
                        value.append(ch)
                    }
                } else {
                    if ch == "'" {
                        let next = line.index(after: idx)
                        if next < line.endIndex && line[next] == "'" {
                            value.append("'")
                            idx = next
                        } else {
                            break
                        }
                    } else {
                        value.append(ch)
                    }
                }
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { return nil }
            idx = line.index(after: idx)
            while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex && line[idx] == ":" else { return nil }
            let key = value.trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : key
        }
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == ":" {
                let next = line.index(after: idx)
                if next == line.endIndex || line[next] == " " || line[next] == "\t" {
                    let key = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : key
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func valueAfterColon(_ rawLine: Substring) -> String {
        var line = rawLine
        if line.hasSuffix("\r") { line = line.dropLast() }
        guard let colon = line.firstIndex(of: ":") else { return "" }
        var value = String(line[line.index(after: colon)...])
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        return value.trimmingCharacters(in: .whitespaces)
    }

    private static func flowDelta(_ text: String, depth: inout Int, quote: inout Character?) {
        var escaped = false
        var prevSpace = true
        for ch in text {
            if escaped { escaped = false; prevSpace = false; continue }
            if let q = quote {
                if q == "\"" && ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                prevSpace = false
                continue
            }
            if ch == "#" && prevSpace { break }
            if ch == "\"" || ch == "'" { quote = ch; prevSpace = false; continue }
            if ch == "[" || ch == "{" { depth += 1 }
            if ch == "]" || ch == "}" { depth = max(0, depth - 1) }
            prevSpace = (ch == " " || ch == "\t")
        }
    }

    private static func extractSections(_ lines: [Substring], wanted: Set<String>) -> ExtractedSections {
        var result = ExtractedSections(proxies: nil, proxyGroups: nil, anchors: [], hasMarker: false)
        var currentKey: String?
        var currentWanted = false
        var currentAnchor = false
        var currentLines: [Substring] = []
        var flowDepth = 0
        var flowQuote: Character?

        func flush() {
            guard let key = currentKey else { return }
            let text = currentLines.joined(separator: "\n")
            if currentWanted {
                if key == "proxies" { result.proxies = text }
                else if key == "proxy-groups" { result.proxyGroups = text }
            } else if currentAnchor {
                result.anchors.append(text)
            }
            currentKey = nil
            currentWanted = false
            currentAnchor = false
            currentLines = []
        }

        for rawLine in lines {
            let trimmedLine = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            let trimmed = trimmedLine.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker || trimmed == endMarker {
                result.hasMarker = true
            }
            if flowDepth == 0, flowQuote == nil, let key = topLevelKey(rawLine) {
                flush()
                currentKey = key
                currentWanted = wanted.contains(key)
                let value = valueAfterColon(rawLine)
                var anchorCandidate = false
                if !currentWanted && !value.isEmpty {
                    // Include top-level helper sections that define an
                    // anchor (`x-base: &base ...`) so aliases in the
                    // extracted sections still resolve.
                    var v = value
                    if v.hasPrefix("&") {
                        anchorCandidate = true
                        let parts = v.dropFirst().split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                        v = parts.count > 1 ? String(parts[1]) : ""
                    }
                    if v.hasPrefix("[") || v.hasPrefix("{") {
                        anchorCandidate = anchorCandidate || v.contains("&")
                    }
                }
                // A helper section whose header carries an anchor, or
                // whose next lines are its anchored value.
                if !currentWanted && value.hasPrefix("&") { anchorCandidate = true }
                currentAnchor = anchorCandidate
                if currentWanted || currentAnchor { currentLines.append(rawLine) }
                flowDepth = 0
                flowQuote = nil
                flowDelta(value, depth: &flowDepth, quote: &flowQuote)
                continue
            }
            if currentKey != nil {
                if currentWanted || currentAnchor { currentLines.append(rawLine) }
                if flowDepth > 0 || flowQuote != nil {
                    flowDelta(String(trimmedLine), depth: &flowDepth, quote: &flowQuote)
                }
            } else {
                flowDepth = 0
                flowQuote = nil
            }
        }
        flush()
        return result
    }

    // MARK: Target section parsing via the shared YamlParser

    private enum GroupMember: Equatable {
        case string(String)
        /// A member the core cannot convert to a string (list/map). Kept
        /// verbatim when the member list is replaced so nothing is lost.
        case raw(JSONValue)

        var text: String? {
            if case .string(let value) = self { return value }
            return nil
        }
    }

    private struct RawSectionItem {
        let name: String
        let type: String
        let hidden: Bool
        let includeAll: Bool
        let members: [GroupMember]
    }

    private struct ParsedProxyEntry {
        let index: Int
        let name: String
        let type: String
        let isBaked: Bool
    }

    private struct ParsedGroupEntry {
        let index: Int
        let name: String
        let type: String
        let hidden: Bool
        let includeAll: Bool
        let members: [GroupMember]
        var isSelect: Bool {
            let lower = type.lowercased()
            return lower == "select" || lower == "selector"
        }
    }

    /// Core scalar-to-string rule (concord lenient::scalar_text):
    /// strings, numbers and booleans convert; null/collections do not.
    private static func coreScalarString(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text)?:
            return text
        case .int(let number)?:
            return String(number)
        case .double(let number)?:
            if number.isFinite && number.rounded() == number && abs(number) < 1e15 {
                return String(Int64(number))
            }
            return "\(number)"
        case .bool(let flag)?:
            return flag ? "true" : "false"
        case .null, .array, .object, .none:
            return nil
        }
    }

    /// Core `strings("proxies")` rule: scalar items convert, a null item
    /// becomes "", arrays/maps cannot convert and are preserved raw.
    private static func groupMember(_ value: JSONValue) -> GroupMember {
        if case .null = value { return .string("") }
        if let text = coreScalarString(value) { return .string(text) }
        return .raw(value)
    }

    private static func anyValue(_ value: JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let flag): return flag
        case .int(let number): return number
        case .double(let number): return number
        case .string(let text): return text
        case .array(let items): return items.map(anyValue)
        case .object(let dict):
            var out: [String: Any] = [:]
            for (key, item) in dict { out[key] = anyValue(item) }
            return out
        }
    }

    private static func groupMemberPatchValue(_ members: [GroupMember]) -> Any {
        if members.allSatisfy({ $0.text != nil }) {
            return members.compactMap(\.text)
        }
        return members.map { member -> Any in
            switch member {
            case .string(let text): return text
            case .raw(let value): return anyValue(value)
            }
        }
    }

    private static func stringValue(_ value: JSONValue?) -> String {
        coreScalarString(value) ?? ""
    }

    private static func boolValue(_ value: JSONValue?) -> Bool {
        switch value {
        case .bool(let flag)?: return flag
        case .int(let number)?: return number != 0
        case .string(let text)?:
            return ["true", "t", "yes", "y", "1", "on"].contains(text.lowercased())
        default: return false
        }
    }

    private static func rawSectionItems(from root: JSONValue, key: String) -> Result<[RawSectionItem], Error> {
        guard case .object(let dict) = root else {
            return .failure(YamlParserError(line: nil, message: "顶层不是映射"))
        }
        guard let value = dict[key] else { return .success([]) }
        switch value {
        case .null:
            return .success([])
        case .array(let items):
            var out: [RawSectionItem] = []
            for item in items {
                guard case .object(let obj) = item else {
                    out.append(RawSectionItem(name: "", type: "", hidden: false,
                                              includeAll: false, members: []))
                    continue
                }
                let name = stringValue(obj["name"])
                let type = stringValue(obj["type"])
                let hidden = boolValue(obj["hidden"])
                let includeAll = boolValue(obj["include-all"]) || boolValue(obj["include-all-proxies"])
                var members: [GroupMember] = []
                if let value = obj["proxies"], value != .null {
                    if case .array(let list) = value {
                        members = list.map(groupMember)
                    } else {
                        members = [groupMember(value)]
                    }
                }
                out.append(RawSectionItem(name: name, type: type, hidden: hidden,
                                          includeAll: includeAll, members: members))
            }
            return .success(out)
        default:
            if key == "proxies" || key == "proxy-groups" {
                return .failure(YamlParserError(line: nil, message: "\(key) 段不是列表"))
            }
            return .success([])
        }
    }

    private static func parseExtractedSection(key: String, section: String?,
                                              anchors: [String]) -> Result<[RawSectionItem], Error> {
        guard let section else { return .success([]) }
        let combined = (anchors + [section]).joined(separator: "\n") + "\n"
        do {
            let root = try YamlParser.parse(combined)
            return rawSectionItems(from: root, key: key)
        } catch {
            return .failure(error)
        }
    }

    /// Slow fallback used only when a target section references an anchor
    /// that was not in the fast-path extraction: parse every top-level
    /// section except `rules` together so nested/cross-section anchors
    /// resolve. The rules section is never parsed here.
    private static func parseAllSectionsExceptRules(key: String, lines: [Substring]) -> Result<[RawSectionItem], Error> {
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var inRules = false
        for rawLine in lines {
            if topLevelKey(rawLine) != nil {
                inRules = topLevelKey(rawLine) == "rules"
            }
            if inRules { continue }
            out.append(String(rawLine))
        }
        let combined = out.joined(separator: "\n") + "\n"
        do {
            let root = try YamlParser.parse(combined)
            return rawSectionItems(from: root, key: key)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Marker block parsing (comments are lost after YAML parse)

    private static func parseMarkerBlocks(_ lines: [Substring]) -> (entries: [ParsedProxyEntry], error: Error?) {
        var entries: [ParsedProxyEntry] = []
        var inBlock = false
        var blockLines: [String] = []
        var sawUnclosed = false
        var parseError: Error?
        for rawLine in lines {
            let line = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker {
                if inBlock { sawUnclosed = true; break }
                inBlock = true
                blockLines = []
                continue
            }
            if trimmed == endMarker {
                if !inBlock { continue }
                inBlock = false
                guard !blockLines.isEmpty else { continue }
                let text = "proxies:\n" + blockLines.joined(separator: "\n") + "\n"
                do {
                    let root = try YamlParser.parse(text)
                    guard case .object(let dict) = root,
                          case .array(let items)? = dict["proxies"] else {
                        throw YamlParserError(line: nil, message: "标记块不是列表")
                    }
                    for item in items {
                        guard case .object(let obj) = item else { continue }
                        let name = stringValue(obj["name"])
                        let type = stringValue(obj["type"])
                        if !name.isEmpty {
                            entries.append(ParsedProxyEntry(index: entries.count, name: name,
                                                            type: type, isBaked: true))
                        }
                    }
                } catch {
                    parseError = error
                    return (entries, parseError)
                }
                blockLines = []
                continue
            }
            if inBlock { blockLines.append(String(line)) }
        }
        if inBlock {
            sawUnclosed = true
            if parseError == nil { parseError = YamlParserError(line: nil, message: "标记块未闭合") }
        }
        _ = sawUnclosed
        return (entries, parseError)
    }
}
