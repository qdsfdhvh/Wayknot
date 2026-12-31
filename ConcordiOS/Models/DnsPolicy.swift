import Foundation

// MARK: - Effective DNS policy (app core + packet tunnel)
//
// The profile's own dns section now applies unless the user changed the
// app's DNS settings (or explicitly picked the app's DNS on the DNS page).
// Both cores resolve this through the same pure pipeline:
//   choose base (profile / app default / app customized)
//   -> module network edits -> user overrides
//   -> iOS invariants (virtual DNS address + fake-ip range matching the
//      tunnel, loopback-only or no DNS listen port, respect-rules always
//      valid with a non-empty proxy-server-nameserver, direct-nameserver
//      supplied for direct lookups when respect-rules sends the main
//      resolver through proxies).
enum DnsPolicy {
    static let profileSource = "profile"
    static let appSource = "app"

    static let defaultFakeIPRange = "198.18.0.1/16"
    static let defaultFakeIPRange6 = "fdfe:dcba:9876::1/64"

    /// Exactly what SettingsStore.saveSharedFiles writes for its untouched
    /// default DNS settings. Used to tell an upgraded install whose DNS
    /// was never changed from a restored/customised one.
    static let defaultAppDns: [String: Any] = [
        "enable": true,
        "enhanced-mode": "fake-ip",
        "ipv6": false,
        "ipv6-timeout": 100,
        "prefer-h3": false,
        "use-hosts": true,
        "use-system-hosts": true,
        "respect-rules": false,
        "cache-algorithm": "lru",
        "cache-max-size": 1024,
        "fake-ip-filter-mode": "blacklist",
        "fake-ip-ttl": 1,
        "fallback-lazy-query": false,
        "direct-nameserver-follow-policy": false,
        "nameserver": ["https://dns.alidns.com/dns-query"],
        "fake-ip-range": defaultFakeIPRange,
        "fake-ip-filter": ["dns.msftncsi.com", "www.msftncsi.com", "www.msftconnecttest.com"],
        "default-nameserver": ["114.114.114.114", "223.5.5.5", "8.8.8.8", "1.0.0.1"],
        "fallback-filter": ["geoip": true, "geoip-code": ""],
    ]

    struct ProfileDns {
        let section: [String: Any]
        let usable: Bool
    }

    struct Result {
        let source: String
        let dns: [String: Any]
    }

    // MARK: Selection

    static func profileDns(from text: String?) -> ProfileDns? {
        guard let text, !text.isEmpty,
              let value = StashCompat.sectionValue("dns", in: text, keepKeyOrder: true),
              case .object(let object) = value else { return nil }
        var section = anyDictionary(object)
        for key in policyKeys {
            guard case .object(let policy)? = object[key] else { continue }
            section[key] = OrderedObject(YamlParser.keyOrder(policy).compactMap { name in
                policy[name].flatMap(anyValue).map { (name, $0) }
            })
        }
        let enabled = (section["enable"] as? Bool) ?? true
        let servers = stringList(section["nameserver"])
        let usable = enabled && !servers.isEmpty
        return ProfileDns(section: section, usable: usable)
    }

    static func appDnsCustomized(_ appDns: [String: Any]) -> Bool {
        canonical(appDns) != canonical(defaultAppDns)
    }

    static func resolveSource(profileText: String?, appDns: [String: Any]?,
                              preference: String?) -> (source: String, profile: ProfileDns?) {
        let profile = profileDns(from: profileText)
        return (source(profileUsable: profile?.usable == true, appDns: appDns, preference: preference), profile)
    }

    /// The choice alone, for a page that already knows whether the
    /// profile's dns section can be used.
    static func source(profileUsable: Bool, appDns: [String: Any]?, preference: String?) -> String {
        guard profileUsable else { return appSource }
        switch preference ?? "auto" {
        case profileSource: return profileSource
        case appSource: return appSource
        default: return appDnsCustomized(appDns ?? defaultAppDns) ? appSource : profileSource
        }
    }

    // MARK: Policy order

    /// The core asks these from top to bottom (domains next to each other
    /// count as one step, where the closest match wins), so their order is
    /// part of the setting.
    private static let policyKeys = ["nameserver-policy", "proxy-server-nameserver-policy"]

    /// The entries in order. Values that come from the app's own JSON files
    /// have none left: domains go before sets there, so that a set never
    /// hides a domain, and the result is the same every time.
    private static func policyEntries(_ value: Any?) -> [(key: String, value: Any)] {
        if let ordered = value as? OrderedObject { return ordered.entries }
        guard let map = value as? [String: Any] else { return [] }
        func isSet(_ key: String) -> Bool {
            let key = key.lowercased()
            return key.hasPrefix("geosite:") || key.hasPrefix("rule-set:")
        }
        return map.sorted { (isSet($0.key) ? 1 : 0, $0.key) < (isSet($1.key) ? 1 : 0, $1.key) }
            .map { ($0.key, $0.value) }
    }

    /// Whether one of these patterns already decides `domain` (or, for
    /// `+.domain`, all names below it).
    private static func isCovered(_ pattern: String, by keys: [String]) -> Bool {
        let wantsSubdomains = pattern.hasPrefix("+.")
        let domain = wantsSubdomains ? String(pattern.dropFirst(2)) : pattern
        return keys.flatMap { $0.lowercased().split(separator: ",") }.contains { part in
            let key = part.trimmingCharacters(in: .whitespaces)
            if key == pattern { return true }
            if key.hasPrefix("+.") {
                let parent = key.dropFirst(2)
                return domain == parent || domain.hasSuffix("." + parent)
            }
            if key.hasPrefix(".") {
                return domain.hasSuffix(key) || (wantsSubdomains && domain == key.dropFirst())
            }
            // `*.com` stands for one label.
            return !wantsSubdomains && key.hasPrefix("*.")
                && domain.split(separator: ".", maxSplits: 1).last.map(String.init) == String(key.dropFirst(2))
        }
    }

    // MARK: Pipeline

    static func effective(profileText: String?, appDns: [String: Any]?,
                          preference: String?, moduleNetwork: [String: Any]?,
                          overrides: [String: Any]?, listen: String,
                          cacheMaxSize: Int?) -> Result {
        let choice = resolveSource(profileText: profileText, appDns: appDns, preference: preference)
        let app = appDns ?? defaultAppDns
        var dns: [String: Any]
        if choice.source == profileSource, let profile = choice.profile, profile.usable {
            dns = profile.section
        } else {
            dns = app
        }
        if let network = moduleNetwork {
            applyModuleNetwork(network, to: &dns)
        }
        if var overrides {
            for key in policyKeys {
                guard overrides[key] is [String: Any] else { continue }
                mergePolicy(overrides.removeValue(forKey: key), into: &dns, key: key)
            }
            deepMerge(into: &dns, overrides)
        }
        if let cacheMaxSize {
            dns["cache-max-size"] = cacheMaxSize
        }
        sanitize(&dns, listen: listen)
        return Result(source: choice.source, dns: dns)
    }

    /// Read the same shared App Group files both processes use.
    static func effectiveFromSharedContainer(listen: String, cacheMaxSize: Int?) -> Result {
        let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppIdentity.appGroupID)
        func read(_ name: String) -> [String: Any]? {
            guard let container else { return nil }
            let url = container.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object
        }
        var profileText: String?
        if let container {
            profileText = try? String(contentsOf: container.appendingPathComponent("config.yaml"), encoding: .utf8)
        }
        let appDns = read("dns.json")
        let preference = read("dns-source.json")?["preference"] as? String
        let moduleNetwork = read("module-mitm.json")?["network"] as? [String: Any]
        var overrides: [String: Any] = [:]
        if let doc = read("overrides.json") {
            if let global = doc["global"] as? [String: Any],
               let keys = global["dns"] as? [String: Any] {
                mergeDotted(into: &overrides, keys)
            }
            if let active = doc["activeProfileId"] as? String,
               let profiles = doc["profiles"] as? [String: Any],
               let profile = profiles[active] as? [String: Any],
               let keys = profile["dns"] as? [String: Any] {
                mergeDotted(into: &overrides, keys)
            }
        }
        return effective(profileText: profileText, appDns: appDns, preference: preference,
                         moduleNetwork: moduleNetwork,
                         overrides: overrides.isEmpty ? nil : overrides,
                         listen: listen, cacheMaxSize: cacheMaxSize)
    }

    // MARK: Module edits + overrides

    private static func applyModuleNetwork(_ network: [String: Any], to base: inout [String: Any]) {
        for key in ["nameserver", "default-nameserver", "fake-ip-filter"] {
            guard let edit = network[key] as? [String: Any] else { continue }
            base[key] = applyModuleListEdit(edit, to: stringList(base[key]))
        }
        if let policy = network["nameserver-policy"] as? [[String: Any]] {
            var entries = policyEntries(base["nameserver-policy"])
            for entry in policy {
                guard let domain = entry["domain"] as? String,
                      let values = entry["values"] as? [String], !values.isEmpty else { continue }
                let value: Any = values.count == 1 ? values[0] : values
                if let index = entries.firstIndex(where: { $0.key == domain }) {
                    entries[index].value = value
                } else {
                    entries.append((domain, value))
                }
            }
            base["nameserver-policy"] = OrderedObject(entries)
        }
    }

    private static func applyModuleListEdit(_ edit: [String: Any], to current: [String]) -> [String] {
        let replace = edit["replace"] as? Bool ?? false
        let before = edit["before"] as? [String] ?? []
        let after = edit["after"] as? [String] ?? []
        var out: [String] = []
        for value in before + (replace ? [] : current) + after where !out.contains(value) {
            out.append(value)
        }
        return out
    }

    private static func mergeDotted(into dict: inout [String: Any], _ keys: [String: Any]) {
        for (key, value) in keys {
            let parts = key.split(separator: ".").map(String.init)
            assignDotted(into: &dict, parts: parts, value: value)
        }
    }

    private static func assignDotted(into dict: inout [String: Any], parts: [String], value: Any) {
        guard let first = parts.first else { return }
        if parts.count == 1 {
            dict[first] = value
            return
        }
        var child = dict[first] as? [String: Any] ?? [:]
        assignDotted(into: &child, parts: Array(parts.dropFirst()), value: value)
        dict[first] = child
    }

    /// The user's own entries win: a known one keeps its place with the new
    /// servers, new ones are asked first.
    private static func mergePolicy(_ overrides: Any?, into dns: inout [String: Any], key: String) {
        var entries = policyEntries(dns[key])
        var added: [(key: String, value: Any)] = []
        for (name, value) in policyEntries(overrides) {
            if let index = entries.firstIndex(where: { $0.key == name }) {
                entries[index].value = value
            } else {
                added.append((name, value))
            }
        }
        dns[key] = OrderedObject(added + entries)
    }

    private static func deepMerge(into base: inout [String: Any], _ overrides: [String: Any]) {
        for (key, value) in overrides {
            if var baseChild = base[key] as? [String: Any],
               let overrideChild = value as? [String: Any] {
                deepMerge(into: &baseChild, overrideChild)
                base[key] = baseChild
            } else {
                base[key] = value
            }
        }
    }

    // MARK: iOS invariants + core validation constraints

    private static func sanitize(_ dns: inout [String: Any], listen: String) {
        if dns["enable"] == nil { dns["enable"] = true }
        // The tunnel interface/DNS virtual addresses are fixed at
        // 198.18.0.1/30 + 198.18.0.2 (and fdfe:dcba:9876::1/126 + ::2);
        // the core derives its TUN IPv4 prefix from fake-ip-range, so the
        // range must keep the 198.18.0.1 base. IPv6 range (when present)
        // follows the matching fdfe range.
        dns["fake-ip-range"] = defaultFakeIPRange
        if let range6 = dns["fake-ip-range6"] as? String,
           !range6.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dns["fake-ip-range6"] = defaultFakeIPRange6
        }
        // The extension runs no DNS listener (TUN hijack only); the app core
        // owns a loopback port. Never let a profile bind a system port.
        dns["listen"] = listen

        if (dns["respect-rules"] as? Bool) == true {
            if nonEmptyList(dns["proxy-server-nameserver"]) == nil {
                let candidates = nonEmptyList(dns["direct-nameserver"])
                    ?? nonEmptyList(dns["default-nameserver"])
                    ?? nonEmptyList(dns["nameserver"]).map(asDirectServers)
                if let candidates {
                    dns["proxy-server-nameserver"] = candidates
                } else {
                    // Never emit respect-rules: true without a proxy resolver:
                    // the core rejects the whole config.
                    dns["respect-rules"] = false
                }
            }
            // With respect-rules, the main resolver dials through the rules
            // (a dead proxy takes it down). DIRECT outbound/mesh lookups use
            // direct-nameserver; supply one from the already-direct proxy
            // resolver list when the profile did not set it. This never
            // changes where proxied domains resolve: direct-nameserver is
            // only consulted for Initiator::Direct (direct dials, mesh).
            if nonEmptyList(dns["direct-nameserver"]) == nil,
               let proxy = nonEmptyList(dns["proxy-server-nameserver"]) {
                dns["direct-nameserver"] = asDirectServers(proxy)
            }
            // Tailscale login/control domains must resolve even when the
            // profile's main resolver is routed through dead proxies (not
            // logged in yet, or the session expired). Pin them to the
            // already-direct resolver list. They go last, and only where no
            // policy of the profile or the user decides these names.
            if let direct = nonEmptyList(dns["direct-nameserver"])
                ?? nonEmptyList(dns["proxy-server-nameserver"]) {
                let pinned = pinnedDirect(direct)
                let policy = policyEntries(dns["nameserver-policy"])
                let known = policy.map(\.key)
                let added = ["tailscale.com", "+.tailscale.com"].filter { !isCovered($0, by: known) }
                dns["nameserver-policy"] = OrderedObject(policy + added.map { ($0, pinned) })
            }
        }
        for key in policyKeys where dns[key] is [String: Any] {
            dns[key] = OrderedObject(policyEntries(dns[key]))
        }
        if nonEmptyMap(dns["proxy-server-nameserver-policy"]) == nil { return }
        if nonEmptyList(dns["proxy-server-nameserver"]) == nil {
            if let candidates = nonEmptyList(dns["direct-nameserver"])
                ?? nonEmptyList(dns["default-nameserver"]) {
                dns["proxy-server-nameserver"] = candidates
            } else {
                dns.removeValue(forKey: "proxy-server-nameserver-policy")
            }
        }
    }

    /// The parts after `#`, as the core reads them: `name=value` parts are
    /// options of the server, any other part names the proxy to ask through.
    private static func splitServer(_ server: String) -> (address: String, options: [String], proxy: String?) {
        guard let hash = server.firstIndex(of: "#") else { return (server, [], nil) }
        let raw = String(server[server.index(after: hash)...])
        let parts = (raw.removingPercentEncoding ?? raw).components(separatedBy: "&")
        return (String(server[..<hash]), parts.filter { $0.contains("=") }, parts.last { !$0.contains("=") })
    }

    private static func directServer(_ address: String, options: [String]) -> String {
        let options = options.map { $0.replacingOccurrences(of: "%", with: "%25") }
        return address + "#" + (options + ["DIRECT"]).joined(separator: "&")
    }

    private static func asDirectServers(_ servers: [String]) -> [String] {
        servers.map { server in
            let parts = splitServer(server)
            guard parts.proxy?.uppercased() == "RULES" else { return server }
            return directServer(parts.address, options: parts.options)
        }
    }

    /// A nameserver-policy entry inherits the main section's respect-rules
    /// setting, so its servers need an explicit DIRECT fragment to bypass
    /// a dead proxy.
    static func pinnedDirect(_ servers: [String]) -> [String] {
        servers.map { server in
            let parts = splitServer(server)
            if let scheme = parts.address.range(of: "://").map({ parts.address[..<$0.lowerBound].lowercased() }) {
                // These never go through a proxy, and the name after them is
                // read as an interface, a code or a node.
                if ["system", "dhcp", "rcode", "et", "easytier", "ts", "tailscale"].contains(scheme) { return server }
                return directServer(parts.address, options: parts.options)
            }
            if parts.address == "system" { return server }
            var ipv6 = in6_addr()
            // The core only recognises an IPv6 address that stands alone.
            let isIPv6 = inet_pton(AF_INET6, parts.address, &ipv6) == 1
            return directServer(isIPv6 ? "udp://[\(parts.address)]" : parts.address, options: parts.options)
        }
    }

    // MARK: Value helpers

    private static func stringList(_ value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { item in
            if let text = item as? String { return text }
            if let number = item as? NSNumber { return number.stringValue }
            return nil
        }
    }

    private static func nonEmptyList(_ value: Any?) -> [String]? {
        let list = stringList(value).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return list.isEmpty ? nil : list
    }

    private static func nonEmptyMap(_ value: Any?) -> [String: Any]? {
        guard let map = value as? [String: Any], !map.isEmpty else { return nil }
        return map
    }

    private static func anyDictionary(_ value: [String: JSONValue]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, item) in value where key != YamlParser.keyOrderEntry {
            if let converted = anyValue(item) { out[key] = converted }
        }
        return out
    }

    private static func anyValue(_ value: JSONValue) -> Any? {
        switch value {
        case .null: return NSNull()
        case .bool(let flag): return flag
        case .int(let number): return number
        case .double(let number): return number
        case .string(let text): return text
        case .array(let items): return items.compactMap(anyValue)
        case .object(let dict): return anyDictionary(dict)
        }
    }

    private static func canonical(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// A JSON object that is written in a fixed order. JSONSerialization asks a
/// dictionary for its keys one by one, so this reaches the core as it is.
final class OrderedObject: NSDictionary, @unchecked Sendable {
    let entries: [(key: String, value: Any)]
    private let index: [String: Any]

    /// The first entry of a repeated key counts.
    init(_ entries: [(key: String, value: Any)]) {
        var index: [String: Any] = [:]
        self.entries = entries.filter { index.updateValue($0.value, forKey: $0.key) == nil }
        self.index = Dictionary(self.entries.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        super.init()
    }

    override init() {
        entries = []
        index = [:]
        super.init()
    }

    override init(objects: UnsafePointer<AnyObject>?, forKeys keys: UnsafePointer<NSCopying>?, count: Int) {
        entries = []
        index = [:]
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override var count: Int { entries.count }
    override func object(forKey key: Any) -> Any? { (key as? String).flatMap { index[$0] } }
    override func keyEnumerator() -> NSEnumerator { (entries.map(\.key) as NSArray).objectEnumerator() }
    override func copy(with zone: NSZone? = nil) -> Any { self }
}
