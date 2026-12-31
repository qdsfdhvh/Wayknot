import Foundation

@main
struct ActivityStatsTests {
    static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static let calendar = utcCalendar()

    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var components = DateComponents()
        components.year = year; components.month = month; components.day = day
        components.hour = hour; components.minute = minute
        return utcCalendar().date(from: components)!
    }

    static func rec(_ id: String, _ when: Date, host: String, node: String, direct: Bool,
                    up: Int64, down: Int64) -> ActivityRecord {
        ActivityRecord(identity: id, slot: Int64(when.timeIntervalSince1970 * 1000),
                       domain: host, host: host, node: node, direct: direct, up: up, down: down)
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }


    static func referenceShapes(range: ActivityRange, windowStart: Date, startOfToday: Date, endOfToday: Date, calendar: Calendar) -> [(Date, Date)] {
        switch range {
        case .today:
            return (0..<24).compactMap { hour in
                guard let start = calendar.date(byAdding: .hour, value: hour, to: startOfToday),
                      let end = calendar.date(byAdding: .hour, value: 1, to: start) else { return nil }
                return (start, end)
            }
        case .week, .month:
            return (0..<range.days).compactMap { offset in
                guard let start = calendar.date(byAdding: .day, value: offset, to: windowStart),
                      let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
                return (start, end)
            }
        case .quarter:
            return (0..<13).compactMap { index in
                guard let start = calendar.date(byAdding: .day, value: index * 7, to: windowStart) else { return nil }
                let rawEnd = calendar.date(byAdding: .day, value: 7, to: start) ?? start
                let end = min(rawEnd, endOfToday)
                guard end > start else { return nil }
                return (start, end)
            }
        }
    }

    /// The original (pre-optimization) summarize algorithm, kept as an oracle.
    static func referenceSummary(_ records: [ActivityRecord], range: ActivityRange,
                                 filter: NetworkAttribution.Kind?, now: Date, calendar: Calendar,
                                 wireGuardNodes: Set<String>) -> ActivitySummary {
        let startOfToday = calendar.startOfDay(for: now)
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday.addingTimeInterval(86_400)
        let windowStart: Date
        if range == .today {
            windowStart = startOfToday
        } else {
            windowStart = calendar.date(byAdding: .day, value: 1 - range.days, to: startOfToday) ?? startOfToday
        }
        let startMs = Int64(windowStart.timeIntervalSince1970 * 1000)
        let endMs = Int64(endOfToday.timeIntervalSince1970 * 1000)
        let shapes = referenceShapes(range: range, windowStart: windowStart, startOfToday: startOfToday, endOfToday: endOfToday, calendar: calendar)
        var buckets = shapes.map { ActivityBucket(start: $0.0, end: $0.1) }
        var availableSet = Set<NetworkAttribution.Kind>()
        var filteredTotals: [NetworkAttribution.Kind: Int64] = [:]
        var requests: [ActivityRequest] = []
        var groupRecords: [UsageGroupRecord] = []
        for record in records {
            guard record.slot >= startMs, record.slot < endMs else { continue }
            let kind = NetworkAttribution.classifyUsage(node: record.node, direct: record.direct, wireGuardNodes: wireGuardNodes)
            availableSet.insert(kind)
            guard filter == nil || filter == kind else { continue }
            let bytes = ActivityStats.add(record.up, record.down)
            let date = Date(timeIntervalSince1970: Double(record.slot) / 1000)
            for (index, shape) in shapes.enumerated() where date >= shape.0 && date < shape.1 {
                buckets[index].totals[kind] = ActivityStats.add(buckets[index].totals[kind] ?? 0, bytes)
                break
            }
            filteredTotals[kind] = ActivityStats.add(filteredTotals[kind] ?? 0, bytes)
            groupRecords.append(UsageGroupRecord(host: record.host, domain: record.domain, node: record.node,
                                                 kind: kind, bytes: bytes, up: record.up, down: record.down))
            requests.append(ActivityRequest(id: record.identity, slot: record.slot, date: date, host: record.host, domain: record.domain, node: record.node, kind: kind, upload: record.up, download: record.down))
        }
        let availableKinds = ActivityStats.orderedKinds(from: availableSet)
        let seriesKinds = filter.map { [$0] } ?? availableKinds
        var grandTotal: Int64 = 0
        for kind in seriesKinds { grandTotal = ActivityStats.add(grandTotal, filteredTotals[kind] ?? 0) }
        for index in buckets.indices {
            var cumulative: Int64 = 0
            var segments: [ActivitySegment] = []
            var bucketTotal: Int64 = 0
            for kind in seriesKinds {
                let value = buckets[index].totals[kind] ?? 0
                bucketTotal = ActivityStats.add(bucketTotal, value)
                guard value > 0 else { continue }
                let upper = ActivityStats.add(cumulative, value)
                segments.append(ActivitySegment(kind: kind, value: value, lower: cumulative, upper: upper))
                cumulative = upper
            }
            buckets[index].segments = segments
            buckets[index].total = bucketTotal
        }
        requests.sort {
            if $0.slot != $1.slot { return $0.slot > $1.slot }
            return $0.id < $1.id
        }
        if requests.count > ActivityQuery.requestLimit { requests = Array(requests.prefix(ActivityQuery.requestLimit)) }
        let groups = UsageGrouping.build(groupRecords)
        return ActivitySummary(range: range, filter: filter, availableKinds: availableKinds,
                               seriesKinds: seriesKinds, totals: filteredTotals, total: grandTotal,
                               buckets: buckets, requests: requests, siteGroups: groups)
    }

    static func main() async {
        let now = date(2026, 12, 29, 16, 30)
        let wg: Set<String> = ["家里", "公司"]
        let today = calendar.startOfDay(for: now)

        let records: [ActivityRecord] = [
            rec("ts", date(2026, 12, 29, 10), host: "nas:5000", node: "TAILSCALE", direct: false, up: 100, down: 200),
            rec("wg", date(2026, 12, 29, 11), host: "git.office", node: "公司", direct: false, up: 400, down: 500),
            rec("px", date(2026, 12, 29, 11), host: "github.com", node: "新加坡 03", direct: false, up: 50, down: 60),
            rec("dr", date(2026, 12, 29, 12), host: "time.apple.com", node: "DIRECT", direct: true, up: 20, down: 30),
            rec("rej", date(2026, 12, 29, 13), host: "ads.example.com", node: "REJECT", direct: false, up: 5, down: 5),
            rec("old6", date(2026, 12, 23, 9), host: "api.example.com", node: "美国 05", direct: false, up: 70, down: 80),
            rec("old7", date(2026, 12, 22, 9), host: "outside-week.example", node: "美国 05", direct: false, up: 1000, down: 1000),
            rec("future", date(2026, 12, 30, 9), host: "future.example", node: "美国 05", direct: false, up: 999, down: 999),
            rec("boundary", date(2026, 12, 29, 0, 0), host: "midnight.example", node: "TAILSCALE", direct: false, up: 1, down: 1),
        ]

        // 1. Bucket shapes per range
        check(ActivityQuery(range: .today, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg).buckets.count == 24, "today has 24 hourly buckets")
        check(ActivityQuery(range: .week, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg).buckets.count == 7, "week has 7 daily buckets")
        check(ActivityQuery(range: .month, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg).buckets.count == 30, "month has 30 daily buckets")
        check(ActivityQuery(range: .quarter, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg).buckets.count == 13, "quarter has 13 weekly buckets")

        let week = ActivityQuery(range: .week, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg)
        check(week.total == 300 + 900 + 110 + 50 + 10 + 150 + 2, "week total includes 7 days and excludes future/day -7")

        // 2. Classification and arbitrary networks
        let summary = ActivityQuery(range: .today, filter: nil).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg)
        check(summary.availableKinds == [.network(.tailscale), .network(.wireguard), .network(.proxy), .direct, .reject], "kinds are ordered from all five kinds present")
        check(summary.total == 300 + 900 + 110 + 50 + 10 + 2, "today total")

        // 3. Filter affects totals, buckets, requests but availableKinds stays complete
        let onlyWG = ActivityQuery(range: .today, filter: .network(.wireguard)).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg)
        check(onlyWG.seriesKinds == [.network(.wireguard)], "filtered series is only wireguard")
        check(onlyWG.total == 900, "filtered total is wireguard only")
        check(onlyWG.availableKinds.count == 5, "filter chips remain stable")
        check(onlyWG.buckets.reduce(Int64(0)) { $0 + $1.total } == 900, "filter applies to chart buckets")
        check(onlyWG.requests.count == 1 && onlyWG.requests[0].id == "wg", "filter applies to requests")
        let onlyDirect = ActivityQuery(range: .today, filter: .direct).summarize(records, now: now, calendar: calendar, wireGuardNodes: wg)
        check(onlyDirect.total == 50 && onlyDirect.requests.map(\.id) == ["dr"], "direct filter")

        // 4. Stacking order and exact cumulative values
        let hour11 = summary.buckets[11]
        check(hour11.total == 1010, "hour 11 total")
        check(hour11.segments.map(\.kind) == [.network(.wireguard), .network(.proxy)], "segments follow fixed canonical order")
        check(hour11.segments[0].lower == 0 && hour11.segments[0].upper == 900, "first segment bounds")
        check(hour11.segments[1].lower == 900 && hour11.segments[1].upper == 1010, "second segment bounds")
        check(hour11.segments.reduce(Int64(0)) { $0 + $1.value } == hour11.total, "segments sum to bucket total")
        check(summary.buckets[0].segments.count == 1 && summary.buckets[0].segments[0].kind == .network(.tailscale), "midnight bucket is hour 0")

        // 4b. Website grouping stays in sync with totals, filters and empty data
        check(summary.siteGroups.reduce(Int64(0)) { $0 + $1.total } == summary.total, "site groups sum to total")
        check(summary.siteGroups.reduce(Int64(0)) { total, group in
            total + group.hosts.reduce(Int64(0)) { $0 + $1.total }
        } == summary.total, "site host totals sum to total")
        check(onlyWG.siteGroups.reduce(Int64(0)) { $0 + $1.total } == onlyWG.total, "filtered site groups sum to filtered total")
        check(onlyWG.siteGroups.allSatisfy { $0.totalsByKind.keys.allSatisfy { $0 == .network(.wireguard) } }, "filtered site groups keep only selected network")
        check(onlyDirect.siteGroups.reduce(Int64(0)) { $0 + $1.total } == onlyDirect.total, "direct site groups sum to direct total")
        let emptySummary = ActivityQuery(range: .today, filter: nil).summarize([], now: now, calendar: calendar, wireGuardNodes: wg)
        check(emptySummary.siteGroups.isEmpty, "empty site groups")
        let bySite = ActivityQuery(range: .today, filter: nil).summarize([
            rec("wx-a", date(2026, 12, 29, 9), host: "mp.example.com", node: "新加坡 03", direct: false, up: 10, down: 20),
            rec("wx-b", date(2026, 12, 29, 9), host: "www.example.com", node: "新加坡 03", direct: false, up: 10, down: 20),
        ], now: now, calendar: calendar, wireGuardNodes: wg)
        check(bySite.siteGroups.count == 1 && bySite.siteGroups.first?.site == "example.com",
              "summary merges subdomains into one website")
        check(bySite.siteGroups.reduce(Int64(0)) { $0 + $1.total } == bySite.total, "summary site groups total matches")

        // 5. Classification fallback with empty WireGuard set
        let noWG = ActivityQuery(range: .today, filter: .network(.proxy)).summarize(records, now: now, calendar: calendar, wireGuardNodes: [])
        check(noWG.total == 900 + 110, "wireguard node falls back to proxy when node list is empty")

        // 6. Request ordering, limit, and direct flag
        var many: [ActivityRecord] = []
        for index in 0..<130 {
            let when = today.addingTimeInterval(Double(index) * 60)
            many.append(rec("r\(index)", when, host: "h\(index)", node: "新加坡 03", direct: false, up: 1, down: 1))
        }
        let limited = ActivityQuery(range: .today, filter: nil).summarize(many, now: now, calendar: calendar, wireGuardNodes: [])
        check(limited.requests.count == ActivityQuery.requestLimit, "requests capped at limit")
        check(limited.requests[0].id == "r129" && limited.requests[1].id == "r128", "requests newest first")

        // 7. Empty range shapes and zero values
        for range in ActivityRange.allCases {
            let empty = ActivityQuery(range: range, filter: nil).summarize([], now: now, calendar: calendar, wireGuardNodes: [])
            check(empty.total == 0 && empty.availableKinds.isEmpty && empty.seriesKinds.isEmpty && empty.requests.isEmpty, "empty summary")
            check(empty.buckets.allSatisfy { $0.total == 0 && $0.segments.isEmpty }, "empty buckets")
        }

        // 8. Saturation does not overflow
        let huge = [rec("a", date(2026, 12, 29, 9), host: "a", node: "新加坡 03", direct: false, up: Int64.max, down: 0),
                    rec("b", date(2026, 12, 29, 10), host: "b", node: "新加坡 03", direct: false, up: Int64.max, down: 0)]
        let saturated = ActivityQuery(range: .today, filter: nil).summarize(huge, now: now, calendar: calendar, wireGuardNodes: [])
        check(saturated.total == Int64.max, "saturating total")
        check(saturated.buckets[10].total == Int64.max, "saturating bucket")

        // 9. Optimized prepared summarize matches the original reference algorithm exactly
        var varied: [ActivityRecord] = []
        let nodes = ["SG", "TAILSCALE", "DIRECT", "REJECT", "家里"]
        let hosts = ["www.google.com", "api.github.com", "mp.weixin.qq.com", "nas:5000", "10.1.2.3", "cdn.cloudfront.net", "www.example.com", "8.8.8.8"]
        let domains = ["google.com", "github.com", "qq.com", "nas.tail4f2a.ts.net", "", "cloudfront.net", "example.com", ""]
        var variedCounter = 0
        func addVaried(_ when: Date, _ host: String, _ domain: String, _ node: String, _ direct: Bool, _ up: Int64, _ down: Int64) {
            variedCounter += 1
            varied.append(ActivityRecord(identity: String(format: "v%04d", variedCounter), slot: Int64(when.timeIntervalSince1970 * 1000),
                                         domain: domain, host: host, node: node, direct: direct, up: up, down: down))
        }
        for i in 0..<500 {
            let dayOffset = i % 90
            let when = calendar.date(byAdding: .day, value: -dayOffset, to: now)!.addingTimeInterval(Double((i % 24) * 3600 + (i % 60) * 60))
            let slotIndex = i % hosts.count
            let node = nodes[i % nodes.count]
            addVaried(when, hosts[slotIndex], domains[slotIndex], node, node == "DIRECT",
                      Int64((i * 37) % 5000), Int64((i * 91) % 9000))
        }
        // same-slot ties and zero-byte record
        let tieDate = date(2026, 12, 29, 12, 0)
        for _ in 0..<4 {
            addVaried(tieDate, "tie.example.com", "example.com", "SG", false, 10, 20)
        }
        addVaried(tieDate, "zero.example.com", "example.com", "TAILSCALE", false, 0, 0)
        let variedWG: Set<String> = ["家里", "公司"]
        let allFilters: [NetworkAttribution.Kind?] = [nil, .network(.proxy), .network(.tailscale), .network(.wireguard), .direct, .reject]
        for range in ActivityRange.allCases {
            let prepared = ActivityQuery.prepare(varied, wireGuardNodes: variedWG)
            for filter in allFilters {
                let query = ActivityQuery(range: range, filter: filter)
                let optimized = query.summarize(prepared, now: now, calendar: calendar)
                let reference = referenceSummary(varied, range: range, filter: filter, now: now, calendar: calendar, wireGuardNodes: variedWG)
                check(optimized == reference, "optimized summarize matches reference (\(range.rawValue), \(String(describing: filter)))")
            }
        }
        let groupSource = varied.map { record -> UsageGroupRecord in
            let kind = NetworkAttribution.classifyUsage(node: record.node, direct: record.direct, wireGuardNodes: variedWG)
            return UsageGroupRecord(host: record.host, domain: record.domain, node: record.node, kind: kind,
                                    bytes: ActivityStats.add(record.up, record.down),
                                    up: record.up, down: record.down)
        }
        check(UsageGrouping.build(prepared: UsageGrouping.prepare(groupSource)) == UsageGrouping.build(groupSource),
              "prepared grouping equals direct grouping on same data")

        // 10. Prepared classification cache
        let repeated: [ActivityRecord] = [
            rec("rep1", date(2026, 12, 29, 9), host: "www.google.com", node: "SG", direct: false, up: 1, down: 2),
            rec("rep2", date(2026, 12, 29, 10), host: "www.google.com", node: "SG", direct: false, up: 3, down: 4),
            rec("rep3", date(2026, 12, 29, 11), host: "www.google.com", node: "SG", direct: false, up: 5, down: 6),
        ]
        let preparedRepeated = ActivityQuery.prepare(repeated, wireGuardNodes: [])
        check(preparedRepeated.records.count == 3 && preparedRepeated.classificationMisses == 1,
              "prepare classifies same (host, domain, app) once, misses=\(preparedRepeated.classificationMisses)")

        // 11. Generation gate / prepared store cache / cancellation
        var gate = ActivityGenerationGate()
        let firstGeneration = gate.begin()
        let secondGeneration = gate.begin()
        check(!gate.accepts(firstGeneration) && gate.accepts(secondGeneration), "generation gate rejects stale result")

        final class Counter {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let emptyData = ActivityQuery.prepare([], wireGuardNodes: [])
        let store = ActivityPreparedStore()
        let buildCounter = Counter()
        let firstCache = await store.prepared(key: "k", build: { buildCounter.increment(); return emptyData })
        let secondCache = await store.prepared(key: "k", build: { buildCounter.increment(); return emptyData })
        let prepareCount = await store.prepareCount
        check(firstCache != nil && secondCache != nil && buildCounter.get() == 1 && prepareCount == 1,
              "prepared store builds each key once and reuses cached result")

        let cancelStore = ActivityPreparedStore()
        let started = Counter()
        let newBuilds = Counter()
        let oldTask = Task { () -> ActivityPreparedData? in
            await cancelStore.prepared(key: "old", build: {
                started.increment()
                while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.002) }
                return emptyData
            })
        }
        var waited = 0
        while started.get() == 0 && waited < 5000 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        check(started.get() == 1, "old prepare started")
        let newValue = await cancelStore.prepared(key: "new", build: { newBuilds.increment(); return emptyData })
        let oldValue = await oldTask.value
        check(oldValue == nil && newValue != nil, "cancelled old prepare returns nil and new returns data")
        let cachedNew = await cancelStore.prepared(key: "new", build: { newBuilds.increment(); return emptyData })
        let cancelPrepareCount = await cancelStore.prepareCount
        check(cachedNew != nil && newBuilds.get() == 1 && cancelPrepareCount == 2,
              "old prepare cannot overwrite new cached key (newBuilds=\(newBuilds.get()), count=\(cancelPrepareCount))")

        let preparedForCancel = ActivityQuery.prepare(records, wireGuardNodes: wg)
        let cancellationTask = Task { () -> ActivitySummary in
            try? await Task.sleep(nanoseconds: 5_000_000)
            return ActivityQuery(range: .today, filter: nil).summarize(preparedForCancel, now: now, calendar: calendar)
        }
        cancellationTask.cancel()
        let cancelledSummary = await cancellationTask.value
        check(cancelledSummary.total == 0 && cancelledSummary.buckets.isEmpty
              && cancelledSummary.requests.isEmpty && cancelledSummary.siteGroups.isEmpty,
              "cancelled summarize returns empty summary")

        // 12. Network/node label deduplication
        check(ActivityStats.networkNodeLabel(network: "直连", node: "直连") == "直连", "same network and node shown once")
        check(ActivityStats.networkNodeLabel(network: "直连", node: "") == "直连", "empty node shown once")
        check(ActivityStats.networkNodeLabel(network: "直连", node: "家里") == "直连 · 家里", "different node keeps both")

        print("PASS: activity buckets, classification, filter, stacking, requests cap, empty, saturation, reference parity, cache, cancellation and labels")
    }
}
