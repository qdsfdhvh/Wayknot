import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct RouteFixTests {
    static func main() {
        testCIDRSubtraction()
        testEffectiveExclusions()
        testEndToEndWireGuardRouteAndExclusion()
        testRuleOrder()
        testIPv6Capture()
        testRandomSubsetMatchesLegacyAndMerging()
        testRandomIPv6SubtractionEdges()
        testExclusionLimitMessage()
        print("PASS: route exclusion subtraction, tailscale/user priority, end-to-end WG route, rule order, IPv6 capture, random legacy coverage parity and exclusion cap")
    }

    static func testCIDRSubtraction() {
        let equal = NetworkRouting.subtractCIDRs(["10.8.0.0/24"], removing: ["10.8.0.0/24"])
        expect(equal.isEmpty, "equal block removed")

        let larger = NetworkRouting.subtractCIDRs(["10.8.0.0/24"], removing: ["10.0.0.0/8"])
        expect(larger.isEmpty, "larger removed block wipes smaller base")

        let smaller = NetworkRouting.subtractCIDRs(["10.0.0.0/8"], removing: ["10.8.0.0/24"])
        expect(!smaller.isEmpty && !smaller.contains("10.0.0.0/8"), "smaller removal splits base")
        expect(smaller.count == 16, "split /8 minus /24 produces 16 minimal prefixes: \(smaller)")
        expect(NetworkRouting.subtractCIDRs(smaller, removing: ["10.8.0.0/24"]) == smaller,
               "remaining blocks do not overlap removed /24")

        let overlap = NetworkRouting.subtractCIDRs(["10.0.0.0/8"], removing: ["10.4.0.0/14", "10.5.0.0/16", "10.4.0.0/14"])
        expect(!overlap.contains("10.0.0.0/8"), "overlapping/duplicate removals applied")
        expect(NetworkRouting.subtractCIDRs(overlap, removing: ["10.4.0.0/14", "10.5.0.0/16"]) == overlap,
               "no remaining block overlaps either removed range")

        let duplicateBase = NetworkRouting.subtractCIDRs(["10.0.0.0/8", "10.0.0.0/8"], removing: ["10.8.0.0/24", "10.8.0.0/24"])
        expect(duplicateBase == smaller, "duplicate base/removal entries deduplicated identically")
    }

    static func testEffectiveExclusions() {
        let baseline = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: [], wireGuardCIDRs: [], tailscaleCIDRs: [])
        expect(baseline.cidrs.contains("10.0.0.0/8") && baseline.cidrs.contains("192.168.0.0/16"),
               "default private bypass list intact without takeover")

        let wg = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: [],
            wireGuardCIDRs: ["10.8.0.0/24"], tailscaleCIDRs: [])
        expect(!wg.cidrs.contains("10.0.0.0/8"), "WG claim deducts from 10/8")
        expect(wg.cidrs.contains("172.16.0.0/12") && wg.cidrs.contains("192.168.0.0/16"),
               "other private ranges stay excluded")
        expect(NetworkRouting.subtractCIDRs(wg.cidrs, removing: ["10.8.0.0/24"]) == wg.cidrs,
               "WG claim not left in exclusions")

        let ts = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: [],
            wireGuardCIDRs: [], tailscaleCIDRs: ["192.168.1.0/24"])
        expect(!ts.cidrs.contains("192.168.0.0/16"), "Tailscale accepted subnet deducts from 192.168/16")
        expect(NetworkRouting.subtractCIDRs(ts.cidrs, removing: ["192.168.1.0/24"]) == ts.cidrs,
               "Tailscale subnet not left in exclusions")

        // User list wins (never subtracted) and conflicting entries warn.
        let user = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: ["10.8.0.0/24"], wireGuardCIDRs: ["10.8.0.0/24"], tailscaleCIDRs: [])
        expect(user.cidrs.contains("10.8.0.0/24"), "user route-exclude wins over WG deduction")
        expect(!user.warnings.isEmpty && (user.warnings[0] == "network.route.conflict" || user.warnings[0].contains("10.8.0.0/24")), "conflict warning names CIDR")

        let noBypass = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: false, userExcluded: ["10.9.0.0/24"], wireGuardCIDRs: ["10.8.0.0/24"], tailscaleCIDRs: [])
        expect(noBypass.cidrs == ["10.9.0.0/24"], "bypass off keeps only user exclusions: \(noBypass.cidrs)")

        // Prefix 0 from either tunnel source must never deduct private ranges.
        let defaults = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: [],
            wireGuardCIDRs: ["0.0.0.0/0", "::/0"], tailscaleCIDRs: ["0.0.0.0/0", "::/0"])
        expect(defaults.cidrs == baseline.cidrs, "default routes cannot wipe the private bypass list: \(defaults.cidrs)")
        expect(NetworkRouting.normalizedTunnelCIDR("0.0.0.0/0") == nil
               && NetworkRouting.normalizedTunnelCIDR("::/0") == nil, "normalizedTunnelCIDR ignores prefix 0")
        expect(NetworkRouting.normalizedTunnelCIDR("10.8.0.1/24") == "10.8.0.0/24", "takeover CIDR canonicalized")
        expect(NetworkRouting.isHostRoute("100.64.0.9/32", matching: ["100.64.0.9"]), "peer own /32 detected")
        expect(!NetworkRouting.isHostRoute("10.8.0.0/24", matching: ["10.8.0.0"]), "subnet is not a host route")
    }

    static func testEndToEndWireGuardRouteAndExclusion() {
        let source = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old]
        rules:
          - DOMAIN,example.com,PROXY
          - MATCH,PROXY
        """
        let fakeKey = String(repeating: "A", count: 43) + "="
        let record = WireGuardProxyRecord(
            name: "home", type: "wireguard", server: "203.0.113.1", port: 51820, udp: true,
            wgPrivateKey: fakeKey, wgPublicKey: String(repeating: "B", count: 43) + "=",
            wgIp: "10.8.0.2/32", wgAllowedIps: ["0.0.0.0/0"], wgClaims: ["10.8.0.0/24"])
        let analysis = WireGuardInjection.analyze(sourceText: source, records: [record])
        expect(analysis.injectableNames == ["home"], "node injected from same analysis")

        let switches = RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "home", allowedIPs: ["0.0.0.0/0"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy), restNode: nil)
        let wgCIDRs = NetworkRouting.activeWireGuardCIDRs(switches: switches,
                                                          injectableNodeNames: analysis.injectableNames)
        expect(wgCIDRs == ["10.8.0.0/24"], "active WG CIDR uses analyzed injectable node")
        let exclusions = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: [], wireGuardCIDRs: wgCIDRs, tailscaleCIDRs: [])
        expect(!exclusions.cidrs.contains("10.0.0.0/8"), "default bypass no longer excludes whole 10/8")
        expect(NetworkRouting.subtractCIDRs(exclusions.cidrs, removing: ["10.8.0.0/24"]) == exclusions.cidrs,
               "excluded routes sent to iOS contain no overlap with 10.8.0.0/24")

        let plan = NetworkRouting.plan(NetworkRoutingInput(
            proxyEnabled: true, proxyConfigured: true, wireguardEnabled: true,
            wireguardRoutes: switches.wireguardRoutes, rest: .network(.proxy),
            baseRules: ["DOMAIN,example.com,PROXY", "MATCH,PROXY"]))
        expect(plan.rules.contains("IP-CIDR,10.8.0.0/24,home,no-resolve"), "no-resolve rule points 10.8.0.0/24 at home")
        expect(plan.rules.contains("IP-CIDR,10.8.0.0/24,home"), "resolving rule points 10.8.0.0/24 at home")
        expect(plan.rules.last == "MATCH,PROXY", "final match preserved")
    }

    static func testRuleOrder() {
        let routes = [WireGuardRoute(name: "home", allowedIPs: ["0.0.0.0/0"], claims: ["10.8.0.0/24"])]
        let plan = NetworkRouting.plan(NetworkRoutingInput(
            wireguardEnabled: true, wireguardRoutes: routes, rest: .network(.proxy),
            baseRules: ["DOMAIN,a.test,PROXY", "DOMAIN,b.test,DIRECT", "MATCH,PROXY"]))
        expect(plan.rules == [
            "IP-CIDR,10.8.0.0/24,home,no-resolve",
            "DOMAIN,a.test,PROXY",
            "DOMAIN,b.test,DIRECT",
            "IP-CIDR,10.8.0.0/24,home",
            "MATCH,PROXY",
        ], "no-resolve first, domain rules middle, resolving copy before MATCH: \(plan.rules)")
    }

    static func testIPv6Capture() {
        expect(NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.wireguard)), "WG rest captures IPv6 when disabled")
        expect(NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.tailscale)), "TS rest captures IPv6 when disabled")
        expect(!NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.proxy)), "proxy rest unchanged")
        expect(!NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .direct), "direct rest unchanged")
    }

    // Legacy pairwise implementation kept here only as a reference oracle.
    static func legacySubtract(_ base: [String], removing remove: [String]) -> [String] {
        struct B: Equatable { let family: Int; let prefix: Int; let bytes: [UInt8] }
        func parse(_ raw: String) -> B? { nil }
        let blocks = base.filter { _ in true }
        _ = blocks
        return legacySub(base, remove)
    }
    static func legacySub(_ base: [String], _ remove: [String]) -> [String] {
        // Parse via NetworkRouting.mergedCIDRs single-element parsing helper: use
        // CIDR text + Foundation inet_pton, matching old semantics.
        func parseBlock(_ raw: String) -> (family: Int, prefix: Int, bytes: [UInt8])? {
            let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
            let host = String(parts[0])
            var bytes = [UInt8](repeating: 0, count: host.contains(":") ? 16 : 4)
            var family = 4
            if host.contains(":") {
                family = 6
                var addr = in6_addr()
                guard inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
                withUnsafeBytes(of: &addr) { bytes = Array($0.prefix(16)) }
            } else {
                var addr = in_addr()
                guard inet_pton(AF_INET, host, &addr) == 1 else { return nil }
                withUnsafeBytes(of: &addr) { bytes = Array($0.prefix(4)) }
            }
            let maxPrefix = family == 4 ? 32 : 128
            guard (0...maxPrefix).contains(prefix) else { return nil }
            let full = prefix / 8, rem = prefix % 8
            if rem > 0 { bytes[full] &= UInt8(truncatingIfNeeded: 0xFF << (8 - rem)) }
            let start = full + (rem > 0 ? 1 : 0)
            if start < bytes.count { for i in start..<bytes.count { bytes[i] = 0 } }
            return (family, prefix, bytes)
        }
        func text(_ b: (family: Int, prefix: Int, bytes: [UInt8])) -> String {
            var bytes = b.bytes
            let bits = bytes.count * 8
            var maskBytes = bytes
            for bit in b.prefix..<bits { maskBytes[bit / 8] &= ~UInt8(1 << (7 - bit % 8)) }
            // canonical network bytes already masked
            _ = maskBytes
            var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if b.family == 4 {
                var a = in_addr()
                withUnsafeMutableBytes(of: &a) { dst in bytes.withUnsafeBytes { dst.copyBytes(from: $0.prefix(4)) } }
                inet_ntop(AF_INET, &a, &out, socklen_t(out.count))
            } else {
                var a = in6_addr()
                withUnsafeMutableBytes(of: &a) { dst in bytes.withUnsafeBytes { dst.copyBytes(from: $0.prefix(16)) } }
                inet_ntop(AF_INET6, &a, &out, socklen_t(out.count))
            }
            return "\(String(cString: out))/\(b.prefix)"
        }
        func contains(_ a: (family: Int, prefix: Int, bytes: [UInt8]), _ b: (family: Int, prefix: Int, bytes: [UInt8])) -> Bool {
            guard a.family == b.family, a.prefix <= b.prefix else { return false }
            let full = a.prefix / 8
            if full > 0 && Array(a.bytes[0..<full]) != Array(b.bytes[0..<full]) { return false }
            let rem = a.prefix % 8
            if rem > 0 {
                let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rem))
                if (a.bytes[full] & mask) != (b.bytes[full] & mask) { return false }
            }
            return true
        }
        func bit(_ b: (family: Int, prefix: Int, bytes: [UInt8]), _ i: Int) -> Int {
            Int((b.bytes[i / 8] >> UInt8(7 - i % 8)) & 1)
        }
        func setBit(_ bytes: inout [UInt8], _ index: Int, _ value: Int) {
            let mask = UInt8(1 << (7 - index % 8))
            if value == 1 { bytes[index / 8] |= mask } else { bytes[index / 8] &= ~mask }
        }
        func masked(_ family: Int, _ bytes: [UInt8], _ prefix: Int) -> (family: Int, prefix: Int, bytes: [UInt8]) {
            var out = bytes
            let full = prefix / 8, rem = prefix % 8
            if rem > 0 && full < out.count { out[full] &= UInt8(truncatingIfNeeded: 0xFF << (8 - rem)) }
            let start = full + (rem > 0 ? 1 : 0)
            if start < out.count { for i in start..<out.count { out[i] = 0 } }
            return (family, prefix, out)
        }
        func subtractOne(_ remove: (family: Int, prefix: Int, bytes: [UInt8]), from base: (family: Int, prefix: Int, bytes: [UInt8])) -> [(family: Int, prefix: Int, bytes: [UInt8])] {
            guard base.family == remove.family else { return [base] }
            if !contains(base, remove) { return contains(remove, base) ? [] : [base] }
            if remove.prefix <= base.prefix { return [] }
            var out: [(family: Int, prefix: Int, bytes: [UInt8])] = []
            var current = base
            for bitIndex in base.prefix..<remove.prefix {
                let remBit = bit(remove, bitIndex)
                var sibling = current.bytes
                setBit(&sibling, bitIndex, 1 - remBit)
                out.append(masked(base.family, sibling, bitIndex + 1))
                var next = current.bytes
                setBit(&next, bitIndex, remBit)
                current = masked(base.family, next, bitIndex + 1)
            }
            return out
        }
        var blocks = base.compactMap(parseBlock)
        let removals = remove.compactMap(parseBlock)
        for r in removals {
            var next: [(family: Int, prefix: Int, bytes: [UInt8])] = []
            for b in blocks { next.append(contentsOf: subtractOne(r, from: b)) }
            blocks = next
        }
        var seen = Set<String>(); var out: [String] = []
        for b in blocks {
            let t = text(b); let key = "\(b.family):\(t)"
            if seen.insert(key).inserted { out.append(t) }
        }
        return out
    }

    static func testRandomSubsetMatchesLegacyAndMerging() {
        var rng = SystemRandomNumberGenerator()
        func randV4CIDR() -> String {
            let a = UInt8.random(in: 0...255, using: &rng)
            let secondChoices: [UInt8] = [0, 0, 0, 1, 2, 4, 8, 16, 32, 64, 128, 255]
            let b = secondChoices.randomElement(using: &rng)!
            let c = UInt8.random(in: 0...255, using: &rng)
            let d = UInt8.random(in: 0...255, using: &rng)
            let prefixes = [8, 12, 16, 20, 22, 24, 28, 32]
            let prefix = prefixes.randomElement(using: &rng)!
            return "\(a).\(b).\(c).\(d)/\(prefix)"
        }
        func randV6CIDR() -> String {
            let groups = (0..<8).map { _ in String(UInt16.random(in: 0...65535, using: &rng), radix: 16) }
            let prefixes = [32, 48, 56, 64, 96, 112, 128]
            let prefix = prefixes.randomElement(using: &rng)!
            return groups.joined(separator: ":") + "/\(prefix)"
        }
        for trial in 0..<60 {
            let base = (0..<6).map { _ in trial % 2 == 0 ? randV4CIDR() : randV6CIDR() }
            let remove = (0..<6).map { _ in trial % 2 == 0 ? randV4CIDR() : randV6CIDR() }
            let new = NetworkRouting.subtractCIDRs(base, removing: remove)
            let old = legacySub(base, remove)
            expect(NetworkRouting.mergedCIDRs(new) == NetworkRouting.mergedCIDRs(old),
                   "trial \(trial) coverage differs: base=\(base) remove=\(remove) new=\(new) old=\(old)")
        }
        // Merge adjacent and contained IPv4/IPv6 first.
        expect(NetworkRouting.mergedCIDRs(["10.0.0.0/25", "10.0.0.128/25", "10.0.0.0/26"]) == ["10.0.0.0/24"],
               "adjacent/contained IPv4 merged")
        expect(NetworkRouting.mergedCIDRs(["fd00::/64", "fd00:0:0:1::/64", "fd00::/65"]) == ["fd00::/63"],
               "adjacent/contained IPv6 merged: \(NetworkRouting.mergedCIDRs(["fd00::/64", "fd00:0:0:1::/64", "fd00::/65"]))")
    }


    static func testRandomIPv6SubtractionEdges() {
        let start = "::/0"
        let top = "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff/128"
        let topPrev = "ffff:ffff:ffff:ffff:ffff:ffff:ffff:fffe/127"
        let low = "::/128"
        let lowHalf = "::/1"
        let highHalf = "8000::/1"
        let edges = [start, top, topPrev, low, lowHalf, highHalf, "2001:db8::/32", "2001:db8:ffff::/48"]
        for base in edges {
            for remove in edges {
                let new = NetworkRouting.subtractCIDRs([base], removing: [remove])
                let old = legacySub([base], [remove])
                expect(NetworkRouting.mergedCIDRs(new) == NetworkRouting.mergedCIDRs(old),
                       "edge \(base) - \(remove): new=\(new.prefix(4)) old=\(old.prefix(4))")
            }
        }
        // Explicit address-space boundaries and /128 handling.
        expect(NetworkRouting.subtractCIDRs([start], removing: [low]) ==
               NetworkRouting.subtractCIDRs([start], removing: [low]),
               "::/0 minus ::/128 deterministic")
        expect(NetworkRouting.subtractCIDRs([top], removing: [low]) == [top],
               "top /128 untouched by removing ::/128")
        expect(NetworkRouting.subtractCIDRs([top], removing: [top]).isEmpty,
               "top /128 fully removed")
        expect(NetworkRouting.subtractCIDRs([start], removing: [start]).isEmpty,
               "::/0 fully removed")
        let split = NetworkRouting.subtractCIDRs([start], removing: [highHalf])
        expect(split == [lowHalf], "::/0 minus 8000::/1 leaves ::/1: \(split)")

        var rng = SystemRandomNumberGenerator()
        func randomIPv6() -> String {
            var groups = [UInt16](repeating: 0, count: 8)
            for i in 0..<8 { groups[i] = UInt16.random(in: 0...UInt16.max, using: &rng) }
            let mode = Int.random(in: 0..<8, using: &rng)
            if mode == 0 { groups = [UInt16](repeating: 0, count: 8) }
            if mode == 1 { groups = [UInt16](repeating: UInt16.max, count: 8) }
            if mode == 2 { groups[0] = 0x8000; for i in 1..<8 { groups[i] = 0 } }
            if mode == 3 { groups[7] = 1; for i in 0..<7 { groups[i] = UInt16.max } }
            if mode == 4 { groups = [0, 0, 0, 0, 0, 0, 0, 0]; groups[7] = UInt16.random(in: 0...4, using: &rng) }
            let prefix = [0, 1, 32, 64, 96, 126, 127, 128].randomElement(using: &rng)!
            return groups.map { String($0, radix: 16) }.joined(separator: ":") + "/\(prefix)"
        }
        for trial in 0..<40 {
            let base = (0..<4).map { _ in randomIPv6() }
            let remove = (0..<4).map { _ in randomIPv6() }
            let new = NetworkRouting.subtractCIDRs(base, removing: remove)
            let old = legacySub(base, remove)
            expect(NetworkRouting.mergedCIDRs(new) == NetworkRouting.mergedCIDRs(old),
                   "IPv6 random trial \(trial) differs: base=\(base) remove=\(remove) new=\(new) old=\(old)")
        }
    }

    static func testExclusionLimitMessage() {
        expect(NetworkRouting.maxRouteExclusionCount == 4096, "documented conservative cap")
        expect(NetworkRouting.routeExclusionLimitMessage(for: 4096) == nil, "at cap allowed")
        let msg = NetworkRouting.routeExclusionLimitMessage(for: 4097) ?? ""
        expect(msg == "network.route.limit" || (msg.contains("4097") && msg.contains("合并") && msg.contains("4096")),
               "over cap explains how to fix: \(msg)")
    }
}
