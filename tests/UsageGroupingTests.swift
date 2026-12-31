import Foundation

@main
struct UsageGroupingTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        // Chart axis: whole units, never 3.0E6.
        let mega = 1_048_576.0
        check(ByteAxis.values(max: 3 * mega) == [0, mega, 2 * mega, 3 * mega], "axis up to 3 MB: \(ByteAxis.values(max: 3 * mega))")
        check(ByteAxis.values(max: 3 * mega).map(ByteAxis.label) == ["0 B", "1 MB", "2 MB", "3 MB"], "axis labels")
        for max in [0, 1, 900, 1023, 1024, 1_500_000, 999 * mega, 1_000 * mega, 5e12] {
            let ticks = ByteAxis.values(max: max)
            check((1...5).contains(ticks.count) && ticks.last! <= Swift.max(max, 0), "ticks for \(max): \(ticks)")
        }

        // 1. Main domain grouping: subdomains share one website.
        check(UsageGrouping.classify(host: "www.example.com", domain: "example.com") == "example.com", "subdomain uses registrable domain")
        check(UsageGrouping.classify(host: "a.b.example.co.uk", domain: "") == "example.co.uk", "fallback handles co.uk")
        check(UsageGrouping.classify(host: "a.b.example.com.cn", domain: "") == "example.com.cn", "fallback handles com.cn")
        check(UsageGrouping.classify(host: "api.example.com", domain: "") == "example.com", "host-only fallback")
        check(UsageGrouping.classify(host: "www.example.com", domain: "www.example.com") == "example.com", "reduces a full subdomain domain field too")
        check(UsageGrouping.classify(host: "localhost", domain: "") == "localhost", "single label kept")
        check(UsageGrouping.classify(host: "nas.tail4f2a.ts.net", domain: "nas.tail4f2a.ts.net") == "nas.tail4f2a.ts.net", "tailnet device name kept")

        // 2. IP addresses always display whole, never cut to the last labels.
        for (host, recorded, full) in [
            ("100.64.1.7", "1.7", "100.64.1.7"), ("100.64.1.7:443", "1.7", "100.64.1.7"),
            ("203.0.113.9", "113.9", "203.0.113.9"), ("203.0.113.9:53", "113.9:53", "203.0.113.9"),
            ("2001:db8::7", "db8::7", "2001:db8::7"), ("[2001:db8::7]:443", "7]:443", "2001:db8::7"),
            ("[fd00::7]", "fd00::7]", "fd00::7"), ("192.0.2.44", "", "192.0.2.44"),
        ] {
            let result = UsageGrouping.classifyFull(host: host, domain: recorded)
            check(result.site == full && result.hostLabel == host, "\(host) is shown as \(result.site)")
        }
        let twoAddresses = UsageGrouping.build([
            UsageGroupRecord(host: "203.0.113.9", domain: "113.9", kind: .direct, bytes: 1),
            UsageGroupRecord(host: "192.0.2.44", domain: "44", kind: .direct, bytes: 2),
        ])
        check(twoAddresses.map(\.site) == ["192.0.2.44", "203.0.113.9"], "two addresses stay apart: \(twoAddresses.map(\.site))")

        // 3. Aggregation: website -> hosts, networks, nodes, upload/download.
        let records: [UsageGroupRecord] = [
            .init(host: "www.example.com", domain: "example.com", node: "新加坡 03", kind: .network(.proxy), bytes: 300, up: 100, down: 200),
            .init(host: "api.example.com", domain: "example.com", node: "美国 05", kind: .network(.proxy), bytes: 200, up: 50, down: 150),
            .init(host: "www.example.com", domain: "example.com", node: "美国 05", kind: .network(.proxy), bytes: 150, up: 50, down: 100),
            .init(host: "docs.example.org", domain: "example.org", node: "公司", kind: .network(.wireguard), bytes: 600, up: 60, down: 540),
            .init(host: "cdn.example.net", domain: "example.net", node: "直连", kind: .direct, bytes: 100, up: 10, down: 90),
            .init(host: "nas:5000", domain: "nas.tail4f2a.ts.net", node: "TAILSCALE", kind: .network(.tailscale), bytes: 400, up: 40, down: 360),
            .init(host: "192.0.2.44", domain: "", node: "家里", kind: .network(.wireguard), bytes: 50, up: 5, down: 45),
            .init(host: "203.0.113.9", domain: "", node: "直连", kind: .direct, bytes: 70, up: 7, down: 63),
            .init(host: "zero.example", domain: "zero.example", node: "直连", kind: .direct, bytes: 0, up: 0, down: 0),
        ]
        let groups = UsageGrouping.build(records)
        check(groups.map(\.total) == groups.map(\.total).sorted(by: >), "groups sorted by bytes desc")
        let total = groups.reduce(Int64(0)) { $0 + $1.total }
        let inputTotal = records.reduce(Int64(0)) { $0 + $1.bytes }
        check(total == inputTotal && total == 1870, "group totals equal input total, got \(total)")
        check(groups.reduce(Int64(0)) { $0 + $1.up } == records.reduce(Int64(0)) { $0 + $1.up }, "upload totals preserved")
        check(groups.reduce(Int64(0)) { $0 + $1.down } == records.reduce(Int64(0)) { $0 + $1.down }, "download totals preserved")
        check(groups.allSatisfy { $0.total == $0.up + $0.down }, "up + down equals total")
        check(groups.allSatisfy { $0.total == $0.totalsByKind.values.reduce(0, +) }, "group kind totals match group total")
        check(groups.allSatisfy { group in
            group.total == group.hosts.reduce(Int64(0)) { $0 + $1.total }
        }, "host totals sum to group total")
        let example = groups.first { $0.site == "example.com" }
        check(example?.total == 650 && example?.up == 200 && example?.down == 450, "example.com merged subdomains with up/down")
        check(example?.hosts.map(\.host) == ["www.example.com", "api.example.com"], "example.com hosts sorted by traffic")
        check(example?.hosts.first?.total == 450 && example?.hosts.first?.up == 150 && example?.hosts.first?.down == 300, "host up/down totals")
        check(Set(example?.nodes ?? []) == ["新加坡 03", "美国 05"], "example.com records nodes")
        check(example?.totalsByKind[.network(.proxy)] == 650, "example.com network totals")
        let tailnet = groups.first { $0.site == "nas.tail4f2a.ts.net" }
        check(tailnet?.hosts.first?.host == "nas:5000" && tailnet?.total == 400, "tailnet host kept")
        let privateGroup = groups.first { $0.site == "192.0.2.44" }
        check(privateGroup?.total == 50 && privateGroup?.nodes == ["家里"], "documentation IP group")
        check(!groups.contains { $0.site == "zero.example" }, "zero-byte record is skipped")
        check(groups.first?.site == "example.com", "largest site first")

        check(UsageGrouping.build([]).isEmpty, "empty records produce no groups")

        // 4. Classification cache: same (host, domain) classified only once.
        var classifier = UsageGrouping.Classifier()
        let c1 = classifier.classification(host: "www.example.com", domain: "example.com")
        let c2 = classifier.classification(host: "www.example.com", domain: "example.com")
        let c3 = classifier.classification(host: "api.example.com", domain: "example.com")
        let c4 = classifier.classification(host: "www.example.com", domain: "example.org")
        check(c1 == c2 && c1.site == "example.com", "cached classification same result")
        check(classifier.misses == 3, "classification cache misses count distinct keys, got \(classifier.misses)")
        check(c3.site == "example.com" && c4.site == "example.org", "distinct keys classified separately")

        // 5. Prepared path matches direct build exactly (groups, totals, order).
        let prepared = UsageGrouping.prepare(records)
        check(UsageGrouping.build(prepared: prepared) == UsageGrouping.build(records),
              "prepared build equals direct build")

        // 6. Saturation does not overflow.
        let huge = [
            UsageGroupRecord(host: "example.com", domain: "example.com", kind: .network(.proxy), bytes: Int64.max),
            UsageGroupRecord(host: "www.example.com", domain: "example.com", kind: .network(.proxy), bytes: Int64.max),
        ]
        let saturated = UsageGrouping.build(huge)
        check(saturated.first?.total == Int64.max, "saturating group total")
        check(saturated.first?.up == Int64.max, "saturating upload total")

        // 7. 5000+ records classify quickly.
        var bulk: [UsageGroupRecord] = []
        bulk.reserveCapacity(9000)
        for i in 0..<9000 {
            let site = "site\(i % 600).example"
            let host = (i % 3 == 0 ? "www." : "api.") + site
            bulk.append(UsageGroupRecord(host: host, domain: site, node: "node\(i % 5)", kind: .network(.proxy),
                                         bytes: Int64(100 + i % 1000), up: 10, down: 90))
        }
        let started = Date()
        let preparedBulk = UsageGrouping.prepare(bulk)
        let elapsed = Date().timeIntervalSince(started)
        let builtBulk = UsageGrouping.build(prepared: preparedBulk)
        check(preparedBulk.count == 9000 && builtBulk.count == 600, "bulk grouping keeps every record and 600 sites")
        check(builtBulk.reduce(Int64(0)) { $0 + $1.total } == bulk.reduce(Int64(0)) { $0 + $1.bytes }, "bulk totals match")
        check(elapsed < 2.0, "9000 records classified in \(elapsed) s")

        print("PASS: website grouping, main domains, whole IPs, nodes/up/down, cache, saturation and speed")
    }
}
