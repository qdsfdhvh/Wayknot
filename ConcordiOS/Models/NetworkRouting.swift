// 网络规则组装（App 与 PacketTunnel 共用；仅依赖 Foundation）。
import Foundation

// MARK: - Shared network vocabulary

/// 同级网络的固定匹配顺序：Tailscale（核心固定最先）→ WireGuard → 代理。
enum NetworkID: String, Codable, CaseIterable, Hashable {
    case tailscale
    case wireguard
    case proxy
}

/// 「其余流量」的去向。
enum RestRoute: Hashable, Codable {
    case network(NetworkID)
    case direct

    /// routing-switches.json 里的字符串写法（旧文件没有这个键）。
    var storageValue: String {
        switch self {
        case .network(let id): return id.rawValue
        case .direct: return "direct"
        }
    }

    init?(storageValue: String) {
        switch storageValue.lowercased() {
        case "tailscale": self = .network(.tailscale)
        case "wireguard": self = .network(.wireguard)
        case "proxy": self = .network(.proxy)
        case "direct": self = .direct
        default: return nil
        }
    }

    var networkID: NetworkID? {
        if case .network(let id) = self { return id }
        return nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = RestRoute(storageValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown rest route: \(raw)")
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

/// wireguardRoutes 的一项。
/// - allowedIPs 保持配置原样。
/// - claims 是节点实际接管的网段；没有这个键时取 allowedIPs 里前缀不为 0 的部分。
/// - 0.0.0.0/0 与 ::/0 只表示「能接其余流量」，不生成具体网段规则。
struct WireGuardRoute: Codable, Equatable {
    var name: String
    var allowedIPs: [String]
    var claims: [String]?

    init(name: String, allowedIPs: [String], claims: [String]? = nil) {
        self.name = name
        self.allowedIPs = allowedIPs
        self.claims = claims
    }

    enum CodingKeys: String, CodingKey {
        case name, allowedIPs, claims
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        allowedIPs = try values.decodeIfPresent([String].self, forKey: .allowedIPs) ?? []
        claims = try values.decodeIfPresent([String].self, forKey: .claims)
    }
}

/// routing-switches.json 的读写模型（旧键 proxy / wireguard / wireguardRoutes 继续沿用）。
struct RoutingSwitches: Equatable {
    var proxyEnabled: Bool = true
    var wireguardEnabled: Bool = false
    var wireguardRoutes: [WireGuardRoute] = []
    var rest: RestRoute = .network(.proxy)
    var restNode: String?
}

// MARK: - Pure routing

struct NetworkRoutingInput {
    var proxyEnabled: Bool = true
    /// 代理是否已配置（没有订阅时界面应显示直连）。缺省 true 保持旧行为。
    var proxyConfigured: Bool = true
    var wireguardEnabled: Bool = false
    var wireguardRoutes: [WireGuardRoute] = []
    var tailscaleEnabled: Bool = false
    var tailscaleExitNode: String = ""
    var tailscaleControlURL: String = ""
    /// The profile's own rule text (see `profileRuleLines`). `baseRules` does not hold it.
    var profileRules: [String] = []
    var rest: RestRoute = .network(.proxy)
    var restNode: String?
    var proxyMode: String = "rule"
    var baseRules: [String] = []
}

struct NetworkRoutingPlan: Equatable {
    var effectiveRest: RestRoute
    /// nil 表示不覆盖核心模式（与改造前完全一致）。
    var mode: String?
    var rules: [String]
}

enum NetworkRoutingError: LocalizedError, Equatable {
    case invalidFormat(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let message): return message
        }
    }
}

enum NetworkRouting {
    // MARK: CIDR parsing / validation

    private struct ParsedCIDR {
        let family: Int
        let prefix: Int
        let host: String
        let key: String
        let bytes: [UInt8]
        var ruleType: String { family == 4 ? "IP-CIDR" : "IP-CIDR6" }
        var isIPv4Default: Bool { family == 4 && prefix == 0 }
        var canonicalText: String {
            CIDRBlock(family: family, prefix: prefix, bytes: bytes).text
        }
    }

    private struct CIDRBlock: Equatable {
        let family: Int
        let prefix: Int
        let bytes: [UInt8]
        var text: String {
            var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if family == 4 {
                var v4 = in_addr()
                withUnsafeMutableBytes(of: &v4) { dst in
                    bytes.withUnsafeBytes { src in
                        dst.copyBytes(from: src.prefix(4))
                    }
                }
                inet_ntop(AF_INET, &v4, &out, socklen_t(out.count))
            } else {
                var v6 = in6_addr()
                withUnsafeMutableBytes(of: &v6) { dst in
                    bytes.withUnsafeBytes { src in
                        dst.copyBytes(from: src.prefix(16))
                    }
                }
                inet_ntop(AF_INET6, &v6, &out, socklen_t(out.count))
            }
            return "\(String(cString: out))/\(prefix)"
        }
        func bit(at index: Int) -> Int {
            let byte = bytes[index / 8]
            return Int((byte >> UInt8(7 - index % 8)) & 1)
        }
        func contains(_ other: CIDRBlock) -> Bool {
            guard family == other.family, prefix <= other.prefix else { return false }
            let full = prefix / 8
            if full > 0 && Array(bytes[0..<full]) != Array(other.bytes[0..<full]) { return false }
            let rem = prefix % 8
            if rem > 0 {
                let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rem))
                if (bytes[full] & mask) != (other.bytes[full] & mask) { return false }
            }
            return true
        }
        var isDefault: Bool { prefix == 0 }
    }

    private static func parseBlock(_ raw: String) -> CIDRBlock? {
        guard let parsed = parseCIDR(raw) else { return nil }
        return CIDRBlock(family: parsed.family, prefix: parsed.prefix, bytes: parsed.bytes)
    }

    private static func maskedBlock(family: Int, bytes: [UInt8], prefix: Int) -> CIDRBlock {
        var out = bytes
        let full = prefix / 8
        let rem = prefix % 8
        if rem > 0 && full < out.count {
            out[full] &= UInt8(truncatingIfNeeded: 0xFF << (8 - rem))
        }
        let start = full + (rem > 0 ? 1 : 0)
        if start < out.count {
            for idx in start..<out.count { out[idx] = 0 }
        }
        return CIDRBlock(family: family, prefix: prefix, bytes: out)
    }

    private struct AddrInterval {
        var start: [UInt8]
        var end: [UInt8]
    }

    private static func addrCompare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        for i in 0..<min(a.count, b.count) {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        }
        if a.count == b.count { return 0 }
        return a.count < b.count ? -1 : 1
    }

    private static func incAddr(_ a: inout [UInt8]) -> Bool {
        var i = a.count - 1
        while i >= 0 {
            if a[i] == 255 { a[i] = 0; i -= 1 } else { a[i] += 1; return true }
        }
        return false
    }

    private static func decAddr(_ a: inout [UInt8]) -> Bool {
        var i = a.count - 1
        while i >= 0 {
            if a[i] == 0 { a[i] = 255; i -= 1 } else { a[i] -= 1; return true }
        }
        return false
    }

    private static func interval(of block: CIDRBlock) -> AddrInterval {
        var end = block.bytes
        let bits = end.count * 8
        if block.prefix < bits {
            for bit in block.prefix..<bits {
                end[bit / 8] |= UInt8(1 << (7 - bit % 8))
            }
        }
        return AddrInterval(start: block.bytes, end: end)
    }

    private static func mergedIntervals(family: Int, blocks: [CIDRBlock]) -> [AddrInterval] {
        let sorted = blocks.filter { $0.family == family }.map(interval(of:)).sorted { a, b in
            let c = addrCompare(a.start, b.start)
            if c != 0 { return c < 0 }
            return addrCompare(a.end, b.end) < 0
        }
        var out: [AddrInterval] = []
        out.reserveCapacity(sorted.count)
        for iv in sorted {
            if var last = out.last {
                var next = last.end
                let hasNext = incAddr(&next)
                if addrCompare(iv.start, last.end) <= 0 || (hasNext && addrCompare(iv.start, next) <= 0) {
                    if addrCompare(iv.end, last.end) > 0 {
                        last.end = iv.end
                        out[out.count - 1] = last
                    }
                    continue
                }
            }
            out.append(iv)
        }
        return out
    }

    private static func subtractIntervals(_ base: [AddrInterval], _ remove: [AddrInterval]) -> [AddrInterval] {
        var out: [AddrInterval] = []
        var ri = 0
        for b in base {
            var cursor = b.start
            var hasCursor = true
            while ri < remove.count, hasCursor {
                let r = remove[ri]
                if addrCompare(r.end, cursor) < 0 { ri += 1; continue }
                if addrCompare(r.start, b.end) > 0 { break }
                if addrCompare(r.start, cursor) > 0 {
                    var e = r.start
                    _ = decAddr(&e)
                    out.append(AddrInterval(start: cursor, end: e))
                }
                var after = r.end
                if incAddr(&after), addrCompare(after, b.end) <= 0 {
                    cursor = after
                } else {
                    hasCursor = false
                }
            }
            if hasCursor { out.append(AddrInterval(start: cursor, end: b.end)) }
        }
        return out
    }

    private static func cidrs(from iv: AddrInterval) -> [String] {
        var out: [String] = []
        let bits = iv.start.count * 8
        let family = iv.start.count == 4 ? 4 : 6
        var cursor = iv.start
        while true {
            var trailingZeros = 0
            for bit in stride(from: bits - 1, through: 0, by: -1) {
                if (cursor[bit / 8] >> UInt8(7 - bit % 8)) & 1 == 0 { trailingZeros += 1 } else { break }
            }
            var prefix = bits - trailingZeros
            while prefix <= bits {
                var end = cursor
                if prefix < bits {
                    for bit in prefix..<bits { end[bit / 8] |= UInt8(1 << (7 - bit % 8)) }
                }
                if addrCompare(end, iv.end) <= 0 { break }
                prefix += 1
            }
            out.append(CIDRBlock(family: family, prefix: prefix, bytes: cursor).text)
            var end = cursor
            if prefix < bits {
                for bit in prefix..<bits { end[bit / 8] |= UInt8(1 << (7 - bit % 8)) }
            }
            guard incAddr(&end), addrCompare(end, iv.end) <= 0 else { break }
            cursor = end
        }
        return out
    }

    /// Merge adjacent and contained CIDRs (IPv4 and IPv6 separately) into a
    /// canonical minimal sorted list. Coverage is preserved exactly.
    static func mergedCIDRs(_ raw: [String]) -> [String] {
        let blocks = raw.compactMap(parseBlock)
        return mergedIntervals(family: 4, blocks: blocks).flatMap(cidrs(from:))
            + mergedIntervals(family: 6, blocks: blocks).flatMap(cidrs(from:))
    }

    /// Pure CIDR subtraction used by the tunnel's private-route bypass:
    /// removes every CIDR in `remove` from the `base` list. Inputs are
    /// merged first (adjacent/contained), then subtracted with a linear
    /// interval sweep. Covers exactly the same addresses as the old
    /// pairwise subtraction; output is canonical, minimal, deduplicated
    /// and sorted. Invalid CIDRs are ignored.
    static func subtractCIDRs(_ base: [String], removing remove: [String]) -> [String] {
        let baseBlocks = base.compactMap(parseBlock)
        let removeBlocks = remove.compactMap(parseBlock)
        let base4 = mergedIntervals(family: 4, blocks: baseBlocks)
        let remove4 = mergedIntervals(family: 4, blocks: removeBlocks)
        let out4 = subtractIntervals(base4, remove4).flatMap(cidrs(from:))
        let base6 = mergedIntervals(family: 6, blocks: baseBlocks)
        let remove6 = mergedIntervals(family: 6, blocks: removeBlocks)
        let out6 = subtractIntervals(base6, remove6).flatMap(cidrs(from:))
        return out4 + out6
    }

    /// Conservative cap on final exclusion routes handed to NEIPv4/6.
    /// Apple does not document an official limit for includedRoutes /
    /// excludedRoutes; 4096 is far below the 17k+ observed fragmentation
    /// while leaving ample room for normal configurations (one route per
    /// LAN segment / bypass entry). Only the final exclusion count counts,
    /// never the number of AllowedIPs entries.
    static let maxRouteExclusionCount = 4096

    static func routeExclusionLimitMessage(for count: Int) -> String? {
        guard count > maxRouteExclusionCount else { return nil }
        return String(format: "network.route.limit".l10n, "\(count)", "\(maxRouteExclusionCount)")
    }

    /// Private ranges a home or office network may use.
    static let privateLANCIDRs = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
    /// Link-local addresses only mean something on the current network.
    private static let linkLocalCIDRs = ["169.254.0.0/16"]

    /// True when every address of `inner` is in `outer`.
    static func covers(_ outer: String, _ inner: String) -> Bool {
        guard let outer = parseBlock(outer), let inner = parseBlock(inner) else { return false }
        return outer.contains(inner)
    }

    /// Exclusions sent to NEIPv4/6. The built-in private bypass list has
    /// the active WireGuard and Tailscale takeover CIDRs subtracted out;
    /// user-entered route-exclude addresses win and are never subtracted.
    /// When the rest of the traffic goes to WireGuard, the private LAN ranges
    /// are part of it and are not excluded at all.
    /// Canonical takeover CIDR, or nil for invalid input and default routes
    /// (prefix 0 never participates in the private-bypass deduction).
    static func normalizedTunnelCIDR(_ raw: String) -> String? {
        guard let block = parseBlock(raw), block.prefix > 0 else { return nil }
        return block.text
    }

    /// One user-visible exclusion entry: accepts a CIDR or a bare IP
    /// (bare IPv4 -> /32, bare IPv6 -> /128) and returns its canonical
    /// network form. Invalid input returns nil so callers can warn/drop
    /// it instead of keeping an unparseable entry that would compare
    /// unequal to the extension's decoded list forever.
    static func normalizedUserExclusionCIDR(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let candidate: String
        if text.contains("/") {
            candidate = text
        } else if text.contains(":") {
            candidate = "\(text)/128"
        } else {
            candidate = "\(text)/32"
        }
        guard let block = parseBlock(candidate) else { return nil }
        return block.text
    }

    /// True when the CIDR is a /32 or /128 whose address is one of the
    /// supplied host addresses (a peer's own Tailscale address).
    static func isHostRoute(_ rawCIDR: String, matching addresses: [String]) -> Bool {
        guard let block = parseBlock(rawCIDR),
              (block.family == 4 && block.prefix == 32) || (block.family == 6 && block.prefix == 128) else {
            return false
        }
        return addresses.contains(where: { address in
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = parseBlock(trimmed.contains("/") ? trimmed : "\(trimmed)/\(block.family == 4 ? 32 : 128)") else {
                return false
            }
            return parsed.bytes == block.bytes
        })
    }

    static func effectiveRouteExclusions(bypassPrivateRoute: Bool,
                                         userExcluded: [String],
                                         wireGuardCIDRs: [String],
                                         tailscaleCIDRs: [String],
                                         rest: RestRoute = .direct)
        -> (cidrs: [String], warnings: [String]) {
        let rawTunnel = (wireGuardCIDRs + tailscaleCIDRs).compactMap(parseBlock).filter { $0.prefix > 0 }
        let tunnelCIDRs: [CIDRBlock] = (mergedIntervals(family: 4, blocks: rawTunnel).flatMap(cidrs(from:))
            + mergedIntervals(family: 6, blocks: rawTunnel).flatMap(cidrs(from:))).compactMap(parseBlock)
        let system = bypassPrivateRoute
            ? subtractCIDRs((rest == .network(.wireguard) ? [] : privateLANCIDRs) + linkLocalCIDRs,
                            removing: tunnelCIDRs.map(\.text))
            : []
        var out: [String] = []
        var seen = Set<String>()
        var warnings: [String] = []
        for raw in userExcluded {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard let normalized = normalizedUserExclusionCIDR(text) else {
                warnings.append(String(format: "network.route.invalid".l10n, text))
                continue
            }
            if seen.insert(normalized).inserted { out.append(normalized) }
        }
        for raw in userExcluded {
            guard let user = parseBlock(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? normalizedUserExclusionCIDR(raw).flatMap(parseBlock) else { continue }
            guard let overlap = tunnelCIDRs.first(where: { $0.contains(user) || user.contains($0) }) else { continue }
            warnings.append(String(format: "network.route.conflict".l10n, user.text, overlap.text))
        }
        for cidr in system where seen.insert(parseBlock(cidr)?.text ?? cidr).inserted {
            out.append(cidr)
        }
        return (out, Array(Set(warnings)).sorted())
    }

    /// Active WireGuard claim CIDRs, filtered by the same injection
    /// analysis that generates the routing rules.
    static func activeWireGuardCIDRs(switches: RoutingSwitches,
                                     injectableNodeNames: Set<String>) -> [String] {
        guard switches.wireguardEnabled else { return [] }
        let routes = availableWireGuardRoutes(switches.wireguardRoutes,
                                              injectableNodeNames: injectableNodeNames)
        return claimEntries(in: routes).map { "\($0.host)/\($0.prefix)" }
    }

    static let knownTailscaleSubnetsFileName = "tailscale-known-subnets.json"
    static let appliedRouteExclusionsFileName = "route-exclusions.json"

    /// 隧道启动时一次性生效的网络设置：排除列表 + 是否接管 IPv6 默认路由。
    /// route-exclusions.json 新格式是对象；旧文件是 [String]（IPv6 一项未知）。
    struct AppliedTunnelSettings: Equatable {
        var exclusions: [String]
        /// nil 表示旧记录没有 IPv6 这一项（未知）。
        var captureIPv6: Bool?

        func differs(fromApplied applied: AppliedTunnelSettings) -> Bool {
            if exclusions != applied.exclusions { return true }
            guard let appliedCapture = applied.captureIPv6 else { return false }
            return captureIPv6 != appliedCapture
        }

        func encode() -> Data? {
            var object: [String: Any] = ["exclusions": exclusions]
            if let captureIPv6 { object["captureIPv6"] = captureIPv6 }
            return try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        }

        static func decode(_ data: Data?) -> AppliedTunnelSettings? {
            guard let data else { return nil }
            if (try? JSONSerialization.jsonObject(with: data)) is [String] {
                return AppliedTunnelSettings(exclusions: decodeCIDRList(from: data), captureIPv6: nil)
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = object["exclusions"] as? [Any] else { return nil }
            let listData = try? JSONSerialization.data(withJSONObject: raw)
            let exclusions = decodeCIDRList(from: listData)
            let capture = object["captureIPv6"] as? Bool
            return AppliedTunnelSettings(exclusions: exclusions, captureIPv6: capture)
        }
    }

    static func decodeCIDRList(from data: Data?) -> [String] {
        guard let data,
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for raw in list {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let block = parseBlock(text) else { continue }
            let canonical = block.text
            if seen.insert(canonical).inserted { out.append(canonical) }
        }
        return out
    }

    static func encodeCIDRList(_ list: [String]) -> Data? {
        var seen = Set<String>()
        var out: [String] = []
        for raw in list {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let block = parseBlock(text) else { continue }
            let canonical = block.text
            if seen.insert(canonical).inserted { out.append(canonical) }
        }
        return try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    }

    /// Whether the tunnel must also capture the IPv6 default route even
    /// when the IPv6 setting is off: the core cleanly rejects IPv6 with
    /// Ipv6Disabled when IPv6 is off, so hiding IPv6 inside the tunnel
    /// avoids a local-network leak when the rest route is a mesh/VPN.
    static func capturesIPv6DefaultWhenDisabled(rest: RestRoute) -> Bool {
        switch rest {
        case .network(.wireguard), .network(.tailscale): return true
        case .network(.proxy), .direct: return false
        }
    }

    private static func parseCIDR(_ raw: String) -> ParsedCIDR? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let prefixText = String(parts[1])
        guard !prefixText.isEmpty,
              prefixText.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
              let prefix = Int(prefixText) else { return nil }
        let host = String(parts[0])
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace }) else { return nil }
        let family = host.contains(":") ? 6 : 4
        let maximum = family == 4 ? 32 : 128
        guard (0...maximum).contains(prefix) else { return nil }
        var bytes = [UInt8](repeating: 0, count: family == 4 ? 4 : 16)
        let ok: Bool
        if family == 4 {
            var address = in_addr()
            ok = inet_pton(AF_INET, host, &address) == 1
            if ok {
                withUnsafeBytes(of: &address) { bytes = Array($0.prefix(4)) }
            }
        } else {
            var address = in6_addr()
            ok = inet_pton(AF_INET6, host, &address) == 1
            if ok {
                withUnsafeBytes(of: &address) { bytes = Array($0.prefix(16)) }
            }
        }
        guard ok else { return nil }
        // Canonical (network) bytes for duplicate detection.
        var network = bytes
        let fullBytes = prefix / 8
        let remainingBits = prefix % 8
        if remainingBits > 0 && fullBytes < network.count {
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - remainingBits))
            network[fullBytes] &= mask
        }
        if fullBytes + (remainingBits > 0 ? 1 : 0) < network.count {
            let start = fullBytes + (remainingBits > 0 ? 1 : 0)
            for index in start..<network.count { network[index] = 0 }
        }
        let key = "\(family):\(Data(network).base64EncodedString())/\(prefix)"
        return ParsedCIDR(family: family, prefix: prefix, host: host, key: key, bytes: network)
    }

    /// 合法节点名：非空、不含逗号/换行（否则会破坏规则行）。
    static func validNodeName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !name.contains(",") && !name.contains("\n") && !name.contains("\r")
    }

    /// 所有启用规则可用的节点名（保持路由表顺序、去重）。
    static func usableWireGuardNodeNames(in routes: [WireGuardRoute]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for route in routes {
            guard validNodeName(route.name),
                  route.allowedIPs.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { continue }
            if seen.insert(route.name).inserted { out.append(route.name) }
        }
        return out
    }

    private struct ClaimEntry {
        let prefix: Int
        let order: Int
        let host: String
        let ruleType: String
        let node: String
    }

    /// 带节点名的唯一内部实现：校验、去重、按前缀降序（同前缀按列表顺序）。
    private static func claimEntries(in routes: [WireGuardRoute]) -> [ClaimEntry] {
        var entries: [ClaimEntry] = []
        var seen = Set<String>()
        var order = 0
        for route in routes {
            guard validNodeName(route.name) else { continue }
            let source = route.claims ?? route.allowedIPs
            for raw in source {
                guard let parsed = parseCIDR(raw), parsed.prefix > 0 else { continue }
                guard seen.insert(parsed.key).inserted else { continue }
                entries.append(ClaimEntry(
                    prefix: parsed.prefix, order: order, host: parsed.host,
                    ruleType: parsed.ruleType, node: route.name))
                order += 1
            }
        }
        entries.sort { a, b in a.prefix != b.prefix ? a.prefix > b.prefix : a.order < b.order }
        return entries
    }

    /// 合并后的网段（不含节点名），用于界面展示。
    static func claimCIDRs(in routes: [WireGuardRoute]) -> [String] {
        claimEntries(in: routes).map { "\($0.host)/\($0.prefix)" }
    }

    private static func specificRules(for routes: [WireGuardRoute], noResolve: Bool) -> [String] {
        claimEntries(in: routes).map {
            "\($0.ruleType),\($0.host)/\($0.prefix),\($0.node)" + (noResolve ? ",no-resolve" : "")
        }
    }

    /// Core semantics (concord-rules): an IP-CIDR rule without no-resolve
    /// resolves a domain before matching, so placing it before domain rules
    /// adds a lookup per domain (and leaks DNS). A no-resolve copy first
    /// catches literal IP flows cheaply; a resolving copy right before the
    /// final MATCH catches domains that resolve into a taken-over subnet.
    private static func insertBeforeFinalMatch(_ inserted: [String], in base: [String]) -> [String] {
        guard !inserted.isEmpty else { return base }
        if let matchIndex = base.lastIndex(where: {
            let head = $0.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init)?.trimmingCharacters(in: .whitespaces).uppercased()
            return head == "MATCH" || head == "FINAL"
        }) {
            var out = base
            out.insert(contentsOf: inserted, at: matchIndex)
            return out
        }
        return base + inserted
    }

    // MARK: Outbound mode

    /// The mode the user picked (general.json), or nil while the profile's own one counts.
    /// general.json always holds a mode, so the pick is recorded beside it. Files from
    /// build 10 and earlier lack that mark: there "rule" may just be the default, while
    /// the others were set at some point.
    static func chosenMode(general: [String: Any]?) -> String? {
        guard let mode = general?["mode"] as? String, ["rule", "global", "direct"].contains(mode) else { return nil }
        return (general?[modeChosenKey] as? Bool ?? (mode != "rule")) ? mode : nil
    }

    /// App-side mark in general.json; the core does not know it.
    static let modeChosenKey = "modeChosen"

    /// The mode every config.apply carries, so that sending the config again never
    /// brings back the profile's mode over the user's. Nil leaves the profile's own.
    static func applyMode(plan: String?, general: [String: Any]?) -> String? {
        plan ?? chosenMode(general: general)
    }

    // MARK: Plan

    static func plan(_ input: NetworkRoutingInput) -> NetworkRoutingPlan {
        let specific = input.wireguardEnabled ? specificRules(for: input.wireguardRoutes, noResolve: false) : []
        let specificNoResolve = input.wireguardEnabled ? specificRules(for: input.wireguardRoutes, noResolve: true) : []
        let nodes = input.wireguardEnabled ? usableWireGuardNodeNames(in: input.wireguardRoutes) : []

        var resolvedRestNode: String?
        if input.wireguardEnabled, !nodes.isEmpty {
            if let wanted = input.restNode?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
                resolvedRestNode = nodes.first(where: { $0 == wanted })
            } else {
                resolvedRestNode = nodes.first
            }
        }

        let proxyAvailable = input.proxyEnabled && input.proxyConfigured
        let exitNode = input.tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines)
        let tailscaleAvailable = input.tailscaleEnabled && !exitNode.isEmpty

        let effectiveRest: RestRoute
        switch input.rest {
        case .direct:
            effectiveRest = .direct
        case .network(.proxy):
            effectiveRest = proxyAvailable ? .network(.proxy) : .direct
        case .network(.tailscale):
            effectiveRest = tailscaleAvailable ? .network(.tailscale) : .direct
        case .network(.wireguard):
            effectiveRest = resolvedRestNode != nil ? .network(.wireguard) : .direct
        }

        if effectiveRest == .network(.proxy) {
            // A self-hosted control server may sit in a WireGuard network, and the user may have
            // a rule for its domain: only what would fall through to the proxy goes direct.
            let (login, controlServer) = tailscaleLoginRules(input)
            if specific.isEmpty {
                // Global mode ignores rules: use rule mode + MATCH,GLOBAL, as with WireGuard.
                // This must not depend on the user's rules: the app asks for the mode without them.
                if input.tailscaleEnabled, input.proxyMode.lowercased() == "global" {
                    return NetworkRoutingPlan(effectiveRest: effectiveRest, mode: "rule", rules: login + controlServer + ["MATCH,GLOBAL"])
                }
                return NetworkRoutingPlan(effectiveRest: effectiveRest, mode: nil, rules: login + insertBeforeFinalMatch(controlServer, in: input.baseRules))
            }
            var tail: [String]
            switch input.proxyMode.lowercased() {
            case "global": tail = ["MATCH,GLOBAL"]
            case "direct": tail = ["MATCH,DIRECT"]
            default: tail = input.baseRules
            }
            let rules = specificNoResolve + login + insertBeforeFinalMatch(specific + controlServer, in: tail)
            return NetworkRoutingPlan(effectiveRest: effectiveRest, mode: "rule", rules: rules)
        }

        var rules = specificNoResolve + specific
        switch effectiveRest {
        case .network(.tailscale):
            rules.append("MATCH,TAILSCALE")
        case .network(.wireguard):
            rules.append("MATCH,\(resolvedRestNode ?? "")")
        case .direct, .network(.proxy):
            rules.append("MATCH,DIRECT")
        }
        return NetworkRoutingPlan(effectiveRest: effectiveRest, mode: "rule", rules: rules)
    }

    /// The routes whose node will actually be injected into the
    /// source profile at apply time.
    static func availableWireGuardRoutes(_ routes: [WireGuardRoute],
                                         injectableNodeNames: Set<String>) -> [WireGuardRoute] {
        routes.filter { injectableNodeNames.contains($0.name) }
    }

    /// Apply-time plan shared by the app core and the extension: the
    /// route table comes from the persisted switches file (all nodes),
    /// restricted to the nodes the source profile analysis says will be
    /// injected right now.
    static func applyPlan(switches: RoutingSwitches,
                          mesh: [String: Any]?,
                          proxyMode: String,
                          baseRules: [String],
                          injectableNodeNames: Set<String>,
                          profilePath: String? = nil) -> NetworkRoutingPlan {
        let tailscale = tailscaleState(mesh: mesh)
        let controlURL = tailscaleControlURL(mesh: mesh)
        let routes = availableWireGuardRoutes(switches.wireguardRoutes,
                                              injectableNodeNames: injectableNodeNames)
        return plan(NetworkRoutingInput(
            proxyEnabled: switches.proxyEnabled,
            proxyConfigured: true,
            wireguardEnabled: switches.wireguardEnabled,
            wireguardRoutes: routes,
            tailscaleEnabled: tailscale.enabled,
            tailscaleExitNode: tailscale.exitNode,
            tailscaleControlURL: controlURL,
            profileRules: tailscale.enabled ? profileRuleLines(path: profilePath, controlURL: controlURL) : [],
            rest: switches.rest,
            restNode: switches.restNode,
            proxyMode: proxyMode,
            baseRules: baseRules))
    }

    // MARK: Persistence / migration (shared by app and extension)

    static func decodeSwitches(from data: Data?) -> RoutingSwitches {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return RoutingSwitches()
        }
        return decodeSwitches(json: object)
    }

    /// 严格解析磁盘文件：JSON 语法/类型错误返回失败，调用方不得用默认值覆盖原文件。
    static func parseSwitches(from data: Data) -> Result<RoutingSwitches, Error> {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .failure(error)
        }
        guard let json = object as? [String: Any] else {
            return .failure(NetworkRoutingError.invalidFormat("文件根节点不是 JSON 对象"))
        }
        if let value = json["proxy"], !(value is Bool) {
            return .failure(NetworkRoutingError.invalidFormat("proxy 必须是布尔值"))
        }
        if let value = json["wireguard"], !(value is Bool) {
            return .failure(NetworkRoutingError.invalidFormat("wireguard 必须是布尔值"))
        }
        if let value = json["wireguardRoutes"] {
            guard let array = value as? [Any] else {
                return .failure(NetworkRoutingError.invalidFormat("wireguardRoutes 必须是数组"))
            }
            for item in array {
                guard let dict = item as? [String: Any], dict["name"] is String else {
                    return .failure(NetworkRoutingError.invalidFormat("wireguardRoutes 的条目缺少 name"))
                }
                if let ips = dict["allowedIPs"], !(ips is [Any]) {
                    return .failure(NetworkRoutingError.invalidFormat("allowedIPs 必须是数组"))
                }
                if let claims = dict["claims"], !(claims is NSNull), !(claims is [Any]) {
                    return .failure(NetworkRoutingError.invalidFormat("claims 必须是数组"))
                }
            }
        }
        if let value = json["rest"] {
            guard let raw = value as? String, RestRoute(storageValue: raw) != nil else {
                return .failure(NetworkRoutingError.invalidFormat("rest 取值无效"))
            }
        }
        if let value = json["restNode"], !(value is NSNull), !(value is String) {
            return .failure(NetworkRoutingError.invalidFormat("restNode 必须是字符串"))
        }
        return .success(decodeSwitches(json: json))
    }

    static func decodeSwitches(json: [String: Any]?) -> RoutingSwitches {
        guard let json else { return RoutingSwitches() }
        let proxyEnabled = (json["proxy"] as? Bool) ?? true
        let wireguardEnabled = (json["wireguard"] as? Bool) ?? false
        var routes: [WireGuardRoute] = []
        if let rawRoutes = json["wireguardRoutes"] as? [[String: Any]] {
            for raw in rawRoutes {
                guard let name = raw["name"] as? String else { continue }
                let ips = (raw["allowedIPs"] as? [Any])?.compactMap { $0 as? String } ?? []
                var claims: [String]? = nil
                if let rawClaims = raw["claims"], !(rawClaims is NSNull) {
                    claims = (rawClaims as? [Any])?.compactMap { $0 as? String } ?? []
                }
                routes.append(WireGuardRoute(name: name, allowedIPs: ips, claims: claims))
            }
        }

        if let rawRest = json["rest"] as? String, let parsed = RestRoute(storageValue: rawRest) {
            return RoutingSwitches(
                proxyEnabled: proxyEnabled,
                wireguardEnabled: wireguardEnabled,
                wireguardRoutes: routes,
                rest: parsed,
                restNode: json["restNode"] as? String
            )
        }

        // Legacy file without `rest`: wireguard enabled + first node
        // containing 0.0.0.0/0 (with or without ::/0) -> wireguard + node.
        // A node with only ::/0 does not count (it did not take IPv4).
        if wireguardEnabled {
            for route in routes where validNodeName(route.name) {
                let hasIPv4Default = route.allowedIPs.contains { raw in
                    parseCIDR(raw)?.isIPv4Default == true
                }
                if hasIPv4Default {
                    return RoutingSwitches(
                        proxyEnabled: proxyEnabled,
                        wireguardEnabled: wireguardEnabled,
                        wireguardRoutes: routes,
                        rest: .network(.wireguard),
                        restNode: route.name
                    )
                }
            }
        }
        return RoutingSwitches(
            proxyEnabled: proxyEnabled,
            wireguardEnabled: wireguardEnabled,
            wireguardRoutes: routes,
            rest: .network(.proxy),
            restNode: nil
        )
    }

    static func encodeSwitches(_ switches: RoutingSwitches) -> Data? {
        var json: [String: Any] = [
            "proxy": switches.proxyEnabled,
            "wireguard": switches.wireguardEnabled,
            "rest": switches.rest.storageValue,
        ]
        if let restNode = switches.restNode { json["restNode"] = restNode }
        json["wireguardRoutes"] = switches.wireguardRoutes.map { route -> [String: Any] in
            var entry: [String: Any] = ["name": route.name, "allowedIPs": route.allowedIPs]
            if let claims = route.claims { entry["claims"] = claims }
            return entry
        }
        return try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }

    /// mesh.json -> tailscale enable / exit-node.
    static func tailscaleState(mesh: [String: Any]?) -> (enabled: Bool, exitNode: String) {
        guard let tailscale = mesh?["tailscale"] as? [String: Any] else { return (false, "") }
        return ((tailscale["enable"] as? Bool) ?? false, (tailscale["exit-node"] as? String) ?? "")
    }
}


extension NetworkRouting {
    /// 清除 Tailscale 出口节点后，如果「其余流量」仍指向 Tailscale，按 effectiveRest 回退。
    /// 返回 nil 表示无需切换（当前不是 Tailscale，或仍可继续走 Tailscale）。
    static func tailnetExitClearedFallback(selected: RestRoute, effective: RestRoute) -> RestRoute? {
        guard selected == .network(.tailscale), effective != .network(.tailscale) else { return nil }
        return effective
    }
}

// MARK: - Tailscale sign-in pages

extension NetworkRouting {
    static func tailscaleControlURL(mesh: [String: Any]?) -> String {
        ((mesh?["tailscale"] as? [String: Any])?["control-url"] as? String) ?? ""
    }

    /// Sends Tailscale's sign-in and admin pages, and a self-hosted control server, to
    /// DIRECT, so signing in works while the proxy is down. A host the user wrote a rule
    /// for is left to that rule. Empty when Tailscale is off or the mode is direct.
    /// The profile's rules come after all of ours, so the ones that hold the control
    /// server have to be found here; the order takes care of the rest.
    fileprivate static func tailscaleLoginRules(_ input: NetworkRoutingInput) -> (login: [String], controlServer: [String]) {
        let mode = input.proxyMode.lowercased()
        guard input.tailscaleEnabled, mode != "direct" else { return ([], []) }
        let userRules = input.baseRules + input.profileRules
        func direct(_ host: String) -> String? {
            // Global mode never reads the user's rules; one that says DIRECT agrees with ours.
            let decided = userRules.contains {
                namesHost($0, host: host, ignoringDirect: mode == "global")
            }
            if decided { return nil }
            if host == "tailscale.com" { return "DOMAIN-SUFFIX,\(host),DIRECT" }
            guard let address = normalizedUserExclusionCIDR(host) else { return "DOMAIN,\(host),DIRECT" }
            return "\(host.contains(":") ? "IP-CIDR6" : "IP-CIDR"),\(address),DIRECT,no-resolve"
        }
        // An address stays in front, where nothing has been looked up yet: further down its
        // rule would also catch every name a WireGuard rule has just resolved to it.
        let hosts = tailscaleLoginHosts(controlURL: input.tailscaleControlURL)
        let first = hosts.filter { $0 == "tailscale.com" || normalizedUserExclusionCIDR($0) != nil }
        return (first.compactMap(direct), hosts.filter { !first.contains($0) }.compactMap(direct))
    }

    /// `vpn.home.example.com` -> `home.example.com`, `example.com`. None for tailscale.com
    /// and addresses: only a self-hosted name shares its domain with the user's other hosts.
    private static func parentDomains(_ host: String) -> [String] {
        guard host != "tailscale.com", normalizedUserExclusionCIDR(host) == nil else { return [] }
        let labels = host.split(separator: ".")
        return labels.count < 3 ? [] : (1...(labels.count - 2)).map { labels[$0...].joined(separator: ".") }
    }

    private static func tailscaleLoginHosts(controlURL: String) -> [String] {
        let text = controlURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URLComponents(string: text.contains("://") ? text : "https://\(text)")
        let host = (url?.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        // Anything else would break the rule line.
        guard !host.isEmpty, host.range(of: "^[a-z0-9._:-]+$", options: .regularExpression) != nil,
              host != "tailscale.com", !host.hasSuffix(".tailscale.com") else { return ["tailscale.com"] }
        return ["tailscale.com", host]
    }

    /// Text of which every rule that names `host` must hold one, to skip the others cheaply.
    /// A regex rule writes the dots as `\.`, and an IPv6 address has several spellings.
    private static func hostNeedles(_ host: String) -> [String] {
        if host.contains(":") { return ["ip-cidr"] }
        guard normalizedUserExclusionCIDR(host) == nil else { return [host] }
        // The shortest parent is part of all the longer ones.
        return [String(host.prefix { $0 != "." })] + parentDomains(host).suffix(1)
    }

    /// Whether a rule line spells out `host`, a name under it, its exact address, or a
    /// parent domain of a self-hosted control server. MATCH, GEOSITE, rule sets, other
    /// wider suffixes and wider networks do not count.
    private static func namesHost(_ line: String, host: String, ignoringDirect: Bool) -> Bool {
        guard hostNeedles(host).contains(where: { line.range(of: $0, options: .caseInsensitive) != nil }) else { return false }
        let start = "(?i)(?:^|[^a-z0-9-])"
        let end = "\\s*(?:[)\"'\\]]|$|,\\s*" + (ignoringDirect ? "(?!DIRECT\\s*(?:[,\"'\\]]|$))" : "") + ")"
        func found(_ pattern: String) -> Bool {
            line.range(of: start + pattern + end, options: .regularExpression) != nil
        }
        if let address = normalizedUserExclusionCIDR(host) {
            // IPv6 has several spellings, so compare every single-address rule by value.
            let cidr = "ip-cidr6?\\s*,\\s*"
            guard found(cidr + "[0-9a-f.:]+/[0-9]+") else { return false }
            return line.components(separatedBy: CharacterSet(charactersIn: ", ()\"'[]"))
                .contains { isHostRoute($0, matching: [address]) }
        }
        let name = NSRegularExpression.escapedPattern(for: host)
        if found("domain(?:-suffix|-keyword|-wildcard)?\\s*,\\s*(?:[a-z0-9*?+_-]*\\.)*\(name)\\.?") { return true }
        for parent in parentDomains(host).map(NSRegularExpression.escapedPattern(for:))
        where found("domain-suffix\\s*,\\s*(?:\\+?\\.)?\(parent)\\.?") || found("domain-wildcard\\s*,\\s*[*+]\\.\(parent)\\.?") {
            return true
        }
        let inRegex = host.components(separatedBy: ".").joined(separator: "\\\\*\\.")
        return found("domain-regex\\s*,(?:[^\"']*[^a-z0-9\"'-])?\(inRegex)(?![a-z0-9.-])[^,\"']*")
    }

    /// The lines of the profile's `rules` / `sub-rules` that may name one of our hosts.
    /// Profiles can hold tens of thousands of rules, so this never parses the YAML.
    static func profileRuleLines(path: String?, controlURL: String) -> [String] {
        guard let path, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        let needles = tailscaleLoginHosts(controlURL: controlURL).flatMap(hostNeedles)
            .filter { text.range(of: $0, options: .caseInsensitive) != nil }
        guard !needles.isEmpty else { return [] }
        var out: [String] = []
        var inRules = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let first = line.utf8.first else { continue }
            if first != UInt8(ascii: " "), first != UInt8(ascii: "\t"), first != UInt8(ascii: "-"),
               first != UInt8(ascii: "#"), first != UInt8(ascii: "]") {
                let key = line.prefix { $0 != ":" }.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                inRules = key == "rules" || key == "sub-rules"
            }
            guard inRules, needles.contains(where: { line.range(of: $0, options: .caseInsensitive) != nil }) else { continue }
            let rule = line.trimmingCharacters(in: .whitespaces)
            guard !rule.hasPrefix("#") else { continue }
            out.append(rule.range(of: " #").map { String(rule[..<$0.lowerBound]) } ?? rule)
        }
        return out
    }
}
