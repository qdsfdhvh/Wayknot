// 活动页「按网站（主域名）→ 主机」分组：纯 Foundation 逻辑，不依赖 SwiftUI。
// iOS 拿不到连接所有者进程；这里只按真实的主机名/主域名与 IP 归类，不推断 App。
import Foundation

/// 送入分组器的一条流量（网络归属已由 ActivityQuery 分类）。
struct UsageGroupRecord: Equatable {
    let host: String
    let domain: String
    let node: String
    let kind: NetworkAttribution.Kind
    let bytes: Int64
    let up: Int64
    let down: Int64

    init(host: String, domain: String, node: String = "", kind: NetworkAttribution.Kind,
         bytes: Int64, up: Int64? = nil, down: Int64? = nil) {
        self.host = host
        self.domain = domain
        self.node = node
        self.kind = kind
        self.bytes = bytes
        if up != nil || down != nil {
            self.up = max(0, up ?? 0)
            self.down = max(0, down ?? 0)
        } else {
            self.up = max(0, bytes)
            self.down = 0
        }
    }
}

/// 一条记录归类后的展示信息（同一个 host/domain 只计算一次）。
struct UsageClassificationResult: Equatable {
    let site: String
    let hostLabel: String
}

/// 已归类、待汇总的分组记录。
struct UsagePreparedRecord: Equatable {
    let site: String
    let hostLabel: String
    let node: String
    let kind: NetworkAttribution.Kind
    let bytes: Int64
    let up: Int64
    let down: Int64
}

struct UsageHostGroup: Equatable, Identifiable {
    let host: String
    var total: Int64 = 0
    var up: Int64 = 0
    var down: Int64 = 0
    var totalsByKind: [NetworkAttribution.Kind: Int64] = [:]
    var nodeTotals: [String: Int64] = [:]

    var id: String { host }

    var nodes: [String] {
        UsageGrouping.sortedNodes(nodeTotals)
    }
}

/// 一个网站（主域名或完整 IP）的分组。
struct UsageSiteGroup: Equatable, Identifiable {
    let site: String
    var total: Int64 = 0
    var up: Int64 = 0
    var down: Int64 = 0
    var totalsByKind: [NetworkAttribution.Kind: Int64] = [:]
    var nodeTotals: [String: Int64] = [:]
    var hosts: [UsageHostGroup] = []

    var id: String { site }

    var nodes: [String] {
        UsageGrouping.sortedNodes(nodeTotals)
    }
}

enum UsageGrouping {
    /// 常见多段公共后缀（仅在记录的 domain 为空时用于回退；正常使用核心算好的 domain）。
    private static let multiPartSuffixes: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "co.jp", "ne.jp", "or.jp", "ac.jp",
        "com.au", "net.au", "org.au",
        "com.hk", "com.tw", "com.sg", "com.my",
        "co.kr", "co.nz", "com.br", "com.mx", "com.ar",
        "co.in", "co.za", "com.tr", "com.ru", "com.ua",
    ]

    // MARK: - Classification

    /// 归类缓存：(host, domain) → 归类结果。缓存由调用方长期持有以跨筛选复用。
    struct Classifier {
        private struct Key: Hashable {
            let host: String
            let domain: String
        }
        private var cache: [Key: UsageClassificationResult] = [:]
        private(set) var misses = 0

        mutating func classification(host: String, domain: String) -> UsageClassificationResult {
            let key = Key(host: host, domain: domain)
            if let hit = cache[key] { return hit }
            misses &+= 1
            let result = UsageGrouping.classifyFull(host: host, domain: domain)
            cache[key] = result
            return result
        }
    }

    /// 主域名（或完整 IP）作为网站归类的 key。
    static func classify(host: String, domain: String) -> String {
        classifyFull(host: host, domain: domain).site
    }

    static func classifyFull(host: String, domain: String) -> UsageClassificationResult {
        let normalizedHost = normalizeHost(host)
        let normalizedDomain = normalizeHost(domain)
        let rawHost = trimmed(host)
        let rawDomain = trimmed(domain)
        let displayHost = !rawHost.isEmpty ? rawHost : (!rawDomain.isEmpty ? rawDomain : normalizedHost)
        let hostLabel = displayHost.isEmpty ? "?" : displayHost
        let site = siteLabel(host: normalizedHost, domain: normalizedDomain, rawHost: host, rawDomain: domain)
        let safeSite = site.isEmpty ? hostLabel : site
        return UsageClassificationResult(site: safeSite, hostLabel: hostLabel)
    }

    /// 没有域名的 IP 显示完整地址；域名显示主域名（由核心给好，或在缺失时按后缀回退）。
    static func siteLabel(host: String, domain: String) -> String {
        let normalizedHost = normalizeHost(host)
        let normalizedDomain = normalizeHost(domain)
        let site = siteLabel(host: normalizedHost, domain: normalizedDomain, rawHost: host, rawDomain: domain)
        let hostLabel = trimmed(host).isEmpty ? (trimmed(domain).isEmpty ? normalizedHost : trimmed(domain)) : trimmed(host)
        return site.isEmpty ? hostLabel : site
    }

    private static func siteLabel(host normalizedHost: String, domain normalizedDomain: String,
                                  rawHost: String, rawDomain: String) -> String {
        // 地址始终完整显示（去掉端口与 IPv6 方括号），不能被 domain 字段里残缺的值截断。
        if let address = UsageJournal.address(in: rawHost) { return address }
        if let address = UsageJournal.address(in: rawDomain) { return address }
        if !normalizedDomain.isEmpty {
            return registrableFallbackIfNeeded(normalizedDomain)
        }
        if normalizedHost.isEmpty { return "" }
        return registrableFallback(normalizedHost)
    }

    /// 核心给的 domain 通常已是可注册域名；若再次传入多级子域名，仍归到主域名。
    private static func registrableFallbackIfNeeded(_ value: String) -> String {
        // Tailnet 的 MagicDNS 名称按设备保留，避免都并到 ts.net。
        if isTsNet(value) { return value }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 2 else { return value }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if multiPartSuffixes.contains(lastTwo), labels.count >= 3 {
            return labels.suffix(3).joined(separator: ".")
        }
        return labels.suffix(2).joined(separator: ".")
    }

    static func registrableFallback(_ host: String) -> String {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 2 else { return host }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if multiPartSuffixes.contains(lastTwo), labels.count >= 3 {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }

    private static func trimmed(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var needsTrim = false
        if let first = raw.first, first.isWhitespace { needsTrim = true }
        if let last = raw.last, last.isWhitespace { needsTrim = true }
        return needsTrim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
    }

    private static func lowercaseIfNeeded(_ value: String) -> String {
        for byte in value.utf8 {
            if (byte >= 65 && byte <= 90) || byte >= 128 {
                return value.lowercased()
            }
        }
        return value
    }

    /// 主机名去掉端口、方括号与尾部点，转小写；IPv6 保持完整。
    static func hostWithoutPort(_ raw: String) -> String {
        normalizeHost(raw)
    }

    private static func normalizeHost(_ raw: String) -> String {
        let trimmedRaw = trimmed(raw)
        guard !trimmedRaw.isEmpty else { return "" }
        var value = lowercaseIfNeeded(trimmedRaw)
        while value.utf8.last == 46 { value.removeLast() }
        guard !value.isEmpty else { return "" }
        if value.utf8.first == 91 { // "["
            if let end = value.firstIndex(of: "]") {
                return String(value[value.index(after: value.startIndex)..<end])
            }
        }
        var singleColon = false
        var multipleColons = false
        var hasColon = false
        for byte in value.utf8 where byte == 58 {
            hasColon = true
            if singleColon { multipleColons = true; break }
            singleColon = true
        }
        if hasColon, singleColon, !multipleColons, let colon = value.lastIndex(of: ":") {
            let port = value[value.index(after: colon)...]
            if !port.isEmpty, port.allSatisfy(\.isNumber) {
                value = String(value[..<colon])
            }
        }
        if value.hasPrefix("::ffff:") { value.removeFirst(7) }
        return value
    }

    static func isTsNet(_ host: String) -> Bool {
        host == "ts.net" || host.hasSuffix(".ts.net")
    }

    /// *.ts.net 返回设备名（最左标签）；其余返回 nil。
    static func tailnetDeviceName(host: String, domain: String) -> String? {
        if let device = tsNetDevice(normalizeHost(host)) { return device }
        return tsNetDevice(normalizeHost(domain))
    }

    private static func tsNetDevice(_ host: String) -> String? {
        guard host.hasSuffix(".ts.net") else { return nil }
        let prefix = host.dropLast(".ts.net".count)
        return prefix.split(separator: ".").first.map(String.init)
    }

    static func isPrivateAddress(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard let first = normalized.first else { return false }
        if normalized.utf8.contains(58) {
            if isIPv6Address(normalized) {
                if normalized == "::1" || normalized == "::" { return true }
                let prefix = normalized.prefix(4)
                if prefix.hasPrefix("fe8") || prefix.hasPrefix("fe9")
                    || prefix.hasPrefix("fea") || prefix.hasPrefix("feb") { return true }
                if normalized.hasPrefix("fc") || normalized.hasPrefix("fd") { return true }
            }
            return false
        }
        guard let ascii = first.asciiValue, ascii >= 48, ascii <= 57,
              let octets = ipv4Octets(normalized) else { return false }
        let a = octets.0, b = octets.1
        if a == 10 { return true }
        if a == 172, (16...31).contains(b) { return true }
        if a == 192, b == 168 { return true }
        if a == 127 { return true }
        if a == 169, b == 254 { return true }
        if a == 100, (64...127).contains(b) { return true }
        if a == 0 { return true }
        return false
    }

    static func isIPAddress(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard let first = normalized.first else { return false }
        if first == ":" { return isIPv6Address(normalized) }
        let ascii = first.asciiValue ?? 255
        let maybeHexDigit = (ascii >= 48 && ascii <= 57) || (ascii >= 97 && ascii <= 102) || (ascii >= 65 && ascii <= 70)
        guard maybeHexDigit else { return false }
        if normalized.utf8.contains(58) { return isIPv6Address(normalized) }
        return ascii >= 48 && ascii <= 57 && ipv4Octets(normalized) != nil
    }

    private static func ipv4Octets(_ host: String) -> (Int, Int, Int, Int)? {
        var values = (0, 0, 0, 0)
        var part = 0
        var value = 0
        var digits = 0
        var anyDigit = false
        for byte in host.utf8 {
            if byte == 46 {
                guard digits > 0 else { return nil }
                switch part {
                case 0: values.0 = value
                case 1: values.1 = value
                case 2: values.2 = value
                default: return nil
                }
                part += 1
                value = 0
                digits = 0
                anyDigit = false
            } else if byte >= 48 && byte <= 57 {
                digits += 1
                guard digits <= 3 else { return nil }
                value = value * 10 + Int(byte - 48)
                guard value <= 255 else { return nil }
                anyDigit = true
            } else {
                return nil
            }
        }
        guard part == 3, anyDigit else { return nil }
        values.3 = value
        return values
    }

    private static func isIPv6Address(_ host: String) -> Bool {
        var value = host
        if let percent = value.firstIndex(of: "%") { value = String(value[..<percent]) }
        guard value.utf8.contains(58), value.count >= 2 else { return false }
        return value.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }

    // MARK: - Aggregation

    private struct KindAccumulator {
        var total: Int64 = 0
        var up: Int64 = 0
        var down: Int64 = 0
        var byKind: [NetworkAttribution.Kind: Int64] = [:]
        var nodes: [String: Int64] = [:]

        mutating func add(_ bytes: Int64, up: Int64, down: Int64, kind: NetworkAttribution.Kind, node: String) {
            total = UsageGrouping.addBytes(total, bytes)
            self.up = UsageGrouping.addBytes(self.up, up)
            self.down = UsageGrouping.addBytes(self.down, down)
            byKind[kind] = UsageGrouping.addBytes(byKind[kind] ?? 0, bytes)
            let label = node.trimmingCharacters(in: .whitespacesAndNewlines)
            nodes[label] = UsageGrouping.addBytes(nodes[label] ?? 0, bytes)
        }
    }

    private struct HostAccumulator {
        var bytes = KindAccumulator()
    }

    private struct GroupAccumulator {
        var bytes = KindAccumulator()
        var hosts: [String: HostAccumulator] = [:]
    }

    /// 只归类一次，产出待汇总记录；同一个 (host, domain) 复用缓存。
    static func prepare(_ records: [UsageGroupRecord]) -> [UsagePreparedRecord] {
        var classifier = Classifier()
        var prepared: [UsagePreparedRecord] = []
        prepared.reserveCapacity(records.count)
        for record in records {
            let bytes = max(0, record.bytes)
            guard bytes > 0 else { continue }
            let classification = classifier.classification(host: record.host, domain: record.domain)
            prepared.append(UsagePreparedRecord(
                site: classification.site,
                hostLabel: classification.hostLabel,
                node: record.node,
                kind: record.kind,
                bytes: bytes,
                up: max(0, record.up),
                down: max(0, record.down)))
        }
        return prepared
    }

    static func build(_ records: [UsageGroupRecord]) -> [UsageSiteGroup] {
        build(prepared: prepare(records))
    }

    /// 把已归类的记录汇总成「网站 → 主机」分组；不再做任何字符串归类。
    static func build(prepared records: [UsagePreparedRecord], sortOutput: Bool = true) -> [UsageSiteGroup] {
        var accumulators: [String: GroupAccumulator] = [:]
        var order: [String] = []

        for record in records {
            guard record.bytes > 0 else { continue }
            let site = record.site.isEmpty ? record.hostLabel : record.site
            let hostLabel = record.hostLabel.isEmpty ? "?" : record.hostLabel
            if accumulators[site] == nil { order.append(site) }
            accumulators[site, default: GroupAccumulator()]
                .bytes.add(record.bytes, up: record.up, down: record.down, kind: record.kind, node: record.node)
            accumulators[site, default: GroupAccumulator()]
                .hosts[hostLabel, default: HostAccumulator()]
                .bytes.add(record.bytes, up: record.up, down: record.down, kind: record.kind, node: record.node)
        }

        var groups: [UsageSiteGroup] = []
        groups.reserveCapacity(order.count)
        for site in order {
            guard let group = accumulators[site] else { continue }
            var hosts: [UsageHostGroup] = []
            hosts.reserveCapacity(group.hosts.count)
            for (hostName, host) in group.hosts {
                hosts.append(UsageHostGroup(
                    host: hostName, total: host.bytes.total,
                    up: host.bytes.up, down: host.bytes.down,
                    totalsByKind: host.bytes.byKind, nodeTotals: host.bytes.nodes))
            }
            if sortOutput {
                hosts.sort { lhs, rhs in
                    lhs.total == rhs.total ? lhs.host < rhs.host : lhs.total > rhs.total
                }
            }
            groups.append(UsageSiteGroup(
                site: site, total: group.bytes.total,
                up: group.bytes.up, down: group.bytes.down,
                totalsByKind: group.bytes.byKind,
                nodeTotals: group.bytes.nodes, hosts: hosts))
        }
        if sortOutput {
            groups.sort { lhs, rhs in
                lhs.total == rhs.total ? lhs.site < rhs.site : lhs.total > rhs.total
            }
        }
        return groups
    }

    static func sortedNodes(_ totals: [String: Int64]) -> [String] {
        totals.filter { $0.value > 0 || !$0.key.isEmpty }
            .sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }
            .map(\.key)
    }

    private static func addBytes(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? Int64.max : value
    }
}

/// Round byte values for a chart axis. Charts picks round decimal numbers
/// itself, which read as "2.9 MB" or "3.0E6".
enum ByteAxis {
    static func values(max: Double) -> [Double] {
        guard max.isFinite, max >= 1 else { return [0] }
        var unit = 1.0
        while max / unit >= 1024 { unit *= 1024 }
        let step = [1.0, 2, 5, 10, 20, 50, 100, 200, 500].first { max / unit / $0 <= 4 } ?? 500
        return stride(from: 0, through: max, by: step * unit).map { $0 }
    }

    static func label(_ value: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = Swift.max(0, value), index = 0
        while value >= 1024, index < units.count - 1 { value /= 1024; index += 1 }
        return String(format: "%.0f %@", value, units[index])
    }
}
