// 按出站名称与链路把连接归类到网络、直连或拦截；以及连接快照的速率计算（纯函数）。
import Foundation

enum NetworkAttribution {
    enum Kind: Equatable, Hashable {
        case network(NetworkID)
        case direct
        case reject

        static var allKinds: [Kind] {
            [.network(.tailscale), .network(.wireguard), .network(.proxy), .direct, .reject]
        }
    }

    struct Rate: Equatable {
        var up: Double = 0
        var down: Double = 0
    }

    /// 单条连接的计数快照（累计字节）及其归类。
    struct ConnectionSample: Equatable {
        var id: UInt64
        var up: Int64
        var down: Int64
        var kind: Kind

        init(id: UInt64, up: Int64, down: Int64, kind: Kind) {
            self.id = id
            self.up = up
            self.down = down
            self.kind = kind
        }

        init(id: UInt64, up: Int64, down: Int64, proxy: String?, chains: [String], wireGuardNodes: Set<String>) {
            self.id = id
            self.up = up
            self.down = down
            self.kind = NetworkAttribution.classify(proxy: proxy, chains: chains, wireGuardNodes: wireGuardNodes)
        }
    }

    // MARK: Classification

    /// 按最终出站（chains 的第一个，即链路的叶子）归类；chains 为空时回退 proxy。
    static func classify(proxy: String?, chains: [String], wireGuardNodes: Set<String>) -> Kind {
        let leaf = chains.first(where: { !$0.isEmpty }) ?? proxy ?? ""
        return classifyName(leaf, wireGuardNodes: wireGuardNodes)
    }

    /// usage 记录只有 node + direct。
    static func classifyUsage(node: String, direct: Bool, wireGuardNodes: Set<String>) -> Kind {
        if direct { return .direct }
        return classifyName(node, wireGuardNodes: wireGuardNodes)
    }

    private static func classifyName(_ raw: String, wireGuardNodes: Set<String>) -> Kind {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .network(.proxy) }
        let upper = name.uppercased()
        if upper == "TAILSCALE" { return .network(.tailscale) }
        if wireGuardNodes.contains(name) { return .network(.wireguard) }
        if upper == "DIRECT" { return .direct }
        if upper.hasPrefix("REJECT") { return .reject }
        return .network(.proxy)
    }

    // MARK: Rates

    /// 由前后两次连接快照计算每个网络（以及直连/拦截）的上下行字节/秒。
    /// - previous == nil：首次采样，全部为 0（不把历史累计当瞬时速率）。
    /// - 连接从 current 消失：已关闭，不计入也不会产生负值。
    /// - current 计数比 previous 小：计数回退，按 0 处理。
    /// - 非首次采样中新出现的连接：按它当前的累计值计入这一区间。
    static func rates(previous: [ConnectionSample]?, current: [ConnectionSample], interval: TimeInterval) -> [Kind: Rate] {
        var result: [Kind: Rate] = [:]
        for kind in Kind.allKinds { result[kind] = Rate() }
        guard let previous, interval.isFinite, interval > 0 else { return result }

        var previousByID: [UInt64: ConnectionSample] = [:]
        previousByID.reserveCapacity(previous.count)
        for sample in previous { previousByID[sample.id] = sample }

        var totals: [Kind: (up: Double, down: Double)] = [:]
        var seen = Set<UInt64>()
        for sample in current {
            guard seen.insert(sample.id).inserted else { continue }
            let upDelta: Int64
            let downDelta: Int64
            if let old = previousByID[sample.id] {
                upDelta = positiveDelta(from: old.up, to: sample.up)
                downDelta = positiveDelta(from: old.down, to: sample.down)
            } else {
                upDelta = max(0, sample.up)
                downDelta = max(0, sample.down)
            }
            guard upDelta != 0 || downDelta != 0 else { continue }
            var entry = totals[sample.kind] ?? (0, 0)
            entry.up += Double(upDelta)
            entry.down += Double(downDelta)
            totals[sample.kind] = entry
        }
        for (kind, entry) in totals {
            result[kind] = Rate(up: entry.up / interval, down: entry.down / interval)
        }
        return result
    }

    private static func positiveDelta(from old: Int64, to new: Int64) -> Int64 {
        let a = max(0, old)
        let b = max(0, new)
        guard b >= a else { return 0 }
        let (diff, overflow) = b.subtractingReportingOverflow(a)
        return overflow ? 0 : diff
    }
}
