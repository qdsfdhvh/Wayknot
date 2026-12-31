// 活动页：按时间范围与网络查看流量、按网络堆叠的柱状图、最近请求与各入口。
// 汇总与筛选逻辑全部在 PURE ACTIVITY 块中的纯函数里，后台线程执行。
import SwiftUI
import UIKit
import Charts

// MARK: - PURE ACTIVITY BEGIN

/// 活动页时间范围。
enum ActivityRange: String, CaseIterable, Identifiable, Equatable {
    case today
    case week
    case month
    case quarter

    var id: String { rawValue }

    var days: Int {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .quarter: return 90
        }
    }
}

/// 一条用于统计/列表的流量记录（与存储层解耦，便于后台汇总与纯函数测试）。
struct ActivityRecord: Equatable, Identifiable {
    var identity: String
    var slot: Int64
    var domain: String
    var host: String
    var node: String
    var direct: Bool
    var up: Int64
    var down: Int64

    var id: String { identity }
}

/// 柱状图中一段（一个时间桶里的某个网络）。
struct ActivitySegment: Equatable, Identifiable {
    let kind: NetworkAttribution.Kind
    let value: Int64
    let lower: Int64
    let upper: Int64

    var id: String { "\(kind)-\(lower)-\(upper)" }
}

/// 一个时间桶（时段）的汇总。
struct ActivityBucket: Equatable, Identifiable {
    let start: Date
    let end: Date
    var totals: [NetworkAttribution.Kind: Int64] = [:]
    var segments: [ActivitySegment] = []
    var total: Int64 = 0

    var id: Date { start }
}

/// 最近请求（带归类后的网络）。
struct ActivityRequest: Equatable, Identifiable {
    let id: String
    let slot: Int64
    let date: Date
    let host: String
    let domain: String
    let node: String
    let kind: NetworkAttribution.Kind
    let upload: Int64
    let download: Int64

    var total: Int64 { ActivityStats.add(upload, download) }
}

/// 活动页的汇总结果。
struct ActivitySummary: Equatable {
    var range: ActivityRange = .today
    var filter: NetworkAttribution.Kind?
    /// 当前时间范围内出现过的全部网络（不受筛选影响，用于筛选条保持稳定）。
    var availableKinds: [NetworkAttribution.Kind] = []
    /// 当前筛选下展示的网络顺序（图表堆叠/列表/合计）。
    var seriesKinds: [NetworkAttribution.Kind] = []
    var totals: [NetworkAttribution.Kind: Int64] = [:]
    var total: Int64 = 0
    var buckets: [ActivityBucket] = []
    var requests: [ActivityRequest] = []
    /// 按网站（主域名）汇总的分组，合计等于 total。
    var siteGroups: [UsageSiteGroup] = []

    static func empty(range: ActivityRange, filter: NetworkAttribution.Kind?) -> ActivitySummary {
        ActivitySummary(range: range, filter: filter)
    }
}

/// 一条 ActivityRecord 加其归类结果；由 prepare 一次算好，后续只做筛选与汇总。
struct ActivityPreparedRecord: Equatable {
    let record: ActivityRecord
    let group: UsagePreparedRecord
}

/// 已归类数据集；缓存起来跨筛选/时间范围复用。
struct ActivityPreparedData: Equatable {
    let records: [ActivityPreparedRecord]
    var classificationMisses: Int = 0
}

/// 只接受最新一次计算的 generation token，防止旧任务结果覆盖新结果。
struct ActivityGenerationGate: Equatable {
    private(set) var current: UInt64 = 0

    mutating func begin() -> UInt64 {
        current &+= 1
        return current
    }

    func accepts(_ generation: UInt64) -> Bool {
        generation == current
    }
}

/// 归类/准备数据的后台缓存：同一 key 只构建一次，key 变化时取消旧构建且旧结果不落缓存。
actor ActivityPreparedStore {
    private var cachedKey: String?
    private var cached: ActivityPreparedData?
    private var inFlightKey: String?
    private var inFlightID: UUID?
    private var inFlightTask: Task<ActivityPreparedData?, Never>?
    private(set) var prepareCount = 0

    func prepared(key: String, build: @escaping () -> ActivityPreparedData) async -> ActivityPreparedData? {
        if key == cachedKey, let cached { return cached }
        if key == inFlightKey, let task = inFlightTask {
            let result = await task.value
            guard let result, !task.isCancelled else { return nil }
            return result
        }
        inFlightTask?.cancel()
        let id = UUID()
        prepareCount += 1
        let task = Task.detached(priority: .utility) { () -> ActivityPreparedData? in
            guard !Task.isCancelled else { return nil }
            return build()
        }
        inFlightKey = key
        inFlightID = id
        inFlightTask = task
        let result = await task.value
        if inFlightID == id {
            inFlightKey = nil
            inFlightID = nil
            inFlightTask = nil
            if let result, !task.isCancelled {
                cachedKey = key
                cached = result
                return result
            }
        }
        return nil
    }
}

/// 活动页查询：时间范围 + 网络筛选。
struct ActivityQuery: Equatable {
    var range: ActivityRange
    var filter: NetworkAttribution.Kind?

    static let requestLimit = 100

    /// 归类阶段：只对每个 (host, domain) 做一次归类；网络归属每条算一次。
    static func prepare(_ records: [ActivityRecord], wireGuardNodes: Set<String>) -> ActivityPreparedData {
        var classifier = UsageGrouping.Classifier()
        var prepared: [ActivityPreparedRecord] = []
        prepared.reserveCapacity(records.count)
        for (index, record) in records.enumerated() {
            if index & 1023 == 0, Task.isCancelled { break }
            let kind = NetworkAttribution.classifyUsage(
                node: record.node, direct: record.direct, wireGuardNodes: wireGuardNodes)
            let bytes = ActivityStats.add(record.up, record.down)
            let classification = classifier.classification(
                host: record.host, domain: record.domain)
            let group = UsagePreparedRecord(
                site: classification.site,
                hostLabel: classification.hostLabel,
                node: record.node,
                kind: kind, bytes: bytes,
                up: max(0, record.up), down: max(0, record.down))
            prepared.append(ActivityPreparedRecord(record: record, group: group))
        }
        return ActivityPreparedData(records: prepared, classificationMisses: classifier.misses)
    }

    /// 兼容入口：直接传入原始记录时先准备再汇总。
    func summarize(
        _ records: [ActivityRecord],
        now: Date = Date(),
        calendar: Calendar = .current,
        wireGuardNodes: Set<String>
    ) -> ActivitySummary {
        let prepared = Self.prepare(records, wireGuardNodes: wireGuardNodes)
        return summarize(prepared, now: now, calendar: calendar)
    }

    /// 汇总阶段：只做时间/网络筛选、累加、Top 列表与分组，可复用已准备好的归类结果。
    func summarize(
        _ prepared: ActivityPreparedData,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ActivitySummary {
        summarize(prepared, now: now, calendar: calendar, includeGroups: true)
    }

    func summarize(
        _ prepared: ActivityPreparedData,
        now: Date = Date(),
        calendar: Calendar = .current,
        includeGroups: Bool
    ) -> ActivitySummary {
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

        let bucketShapes = Self.bucketShapes(range: range, windowStart: windowStart,
                                             startOfToday: startOfToday, endOfToday: endOfToday,
                                             calendar: calendar)
        var buckets = bucketShapes.map { ActivityBucket(start: $0.start, end: $0.end) }
        var availableSet = Set<NetworkAttribution.Kind>()
        var filteredTotals: [NetworkAttribution.Kind: Int64] = [:]
        let items = prepared.records
        var topHeap: [Int] = []
        topHeap.reserveCapacity(Self.requestLimit)
        var groupRecords: [UsagePreparedRecord] = []
        if includeGroups { groupRecords.reserveCapacity(items.count) }

        for index in items.indices {
            if index & 1023 == 0, Task.isCancelled {
                return ActivitySummary.empty(range: range, filter: filter)
            }
            let item = items[index]
            let record = item.record
            guard record.slot >= startMs, record.slot < endMs else { continue }
            let kind = item.group.kind
            availableSet.insert(kind)
            guard filter == nil || filter == kind else { continue }
            let bytes = item.group.bytes
            if let bucketIndex = Self.bucketIndex(forSlot: record.slot, shapes: bucketShapes) {
                buckets[bucketIndex].totals[kind] = ActivityStats.add(buckets[bucketIndex].totals[kind] ?? 0, bytes)
            }
            filteredTotals[kind] = ActivityStats.add(filteredTotals[kind] ?? 0, bytes)
            if includeGroups { groupRecords.append(item.group) }
            if topHeap.count < Self.requestLimit {
                topHeap.append(index)
                Self.siftUp(&topHeap, at: topHeap.count - 1, records: items)
            } else if Self.isBetter(index, than: topHeap[0], records: items) {
                topHeap[0] = index
                Self.siftDown(&topHeap, at: 0, records: items)
            }
        }

        let availableKinds = ActivityStats.orderedKinds(from: availableSet)
        let seriesKinds: [NetworkAttribution.Kind]
        if let filter {
            seriesKinds = [filter]
        } else {
            seriesKinds = availableKinds
        }

        // 每个时间桶按固定网络顺序堆叠；段与段之间由界面留视觉间隙，值本身保持精确。
        var grandTotal: Int64 = 0
        for kind in seriesKinds {
            grandTotal = ActivityStats.add(grandTotal, filteredTotals[kind] ?? 0)
        }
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

        let sortedTop = topHeap.sorted {
            Self.isBetter($0, than: $1, records: items)
        }
        let requests: [ActivityRequest] = sortedTop.map { index in
            let item = items[index]
            let record = item.record
            return ActivityRequest(
                id: record.identity, slot: record.slot,
                date: Date(timeIntervalSince1970: Double(record.slot) / 1000),
                host: record.host, domain: record.domain, node: record.node,
                kind: item.group.kind, upload: record.up, download: record.down)
        }

        let siteGroups = includeGroups ? UsageGrouping.build(prepared: groupRecords) : []
        return ActivitySummary(
            range: range, filter: filter, availableKinds: availableKinds,
            seriesKinds: seriesKinds, totals: filteredTotals, total: grandTotal,
            buckets: buckets, requests: requests, siteGroups: siteGroups)
    }

    /// a 排在 b 前面（更晚/更大的 slot，同 slot 下 id 更小）。
    private static func isBetter(_ a: Int, than b: Int, records: [ActivityPreparedRecord]) -> Bool {
        let ra = records[a].record
        let rb = records[b].record
        if ra.slot != rb.slot { return ra.slot > rb.slot }
        return ra.identity < rb.identity
    }

    private static func isWorse(_ a: Int, than b: Int, records: [ActivityPreparedRecord]) -> Bool {
        let ra = records[a].record
        let rb = records[b].record
        if ra.slot != rb.slot { return ra.slot < rb.slot }
        return ra.identity > rb.identity
    }

    private static func siftUp(_ heap: inout [Int], at index: Int, records: [ActivityPreparedRecord]) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            if isWorse(heap[child], than: heap[parent], records: records) {
                heap.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    private static func siftDown(_ heap: inout [Int], at index: Int, records: [ActivityPreparedRecord]) {
        var parent = index
        let count = heap.count
        while true {
            let left = parent * 2 + 1
            guard left < count else { break }
            let right = left + 1
            var worst = parent
            if isWorse(heap[left], than: heap[worst], records: records) { worst = left }
            if right < count, isWorse(heap[right], than: heap[worst], records: records) { worst = right }
            if worst == parent { break }
            heap.swapAt(parent, worst)
            parent = worst
        }
    }

    private struct BucketShape {
        let start: Date
        let end: Date
        let startMs: Int64
        let endMs: Int64

        init(start: Date, end: Date) {
            self.start = start
            self.end = end
            self.startMs = Int64(start.timeIntervalSince1970 * 1000)
            self.endMs = Int64(end.timeIntervalSince1970 * 1000)
        }
    }

    private static func bucketShapes(
        range: ActivityRange, windowStart: Date, startOfToday: Date, endOfToday: Date,
        calendar: Calendar
    ) -> [BucketShape] {
        switch range {
        case .today:
            return (0..<24).compactMap { hour in
                guard let start = calendar.date(byAdding: .hour, value: hour, to: startOfToday),
                      let end = calendar.date(byAdding: .hour, value: 1, to: start) else { return nil }
                return BucketShape(start: start, end: end)
            }
        case .week, .month:
            return (0..<range.days).compactMap { offset in
                guard let start = calendar.date(byAdding: .day, value: offset, to: windowStart),
                      let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
                return BucketShape(start: start, end: end)
            }
        case .quarter:
            let count = 13
            return (0..<count).compactMap { index in
                guard let start = calendar.date(byAdding: .day, value: index * 7, to: windowStart) else { return nil }
                let rawEnd = calendar.date(byAdding: .day, value: 7, to: start) ?? start
                let end = min(rawEnd, endOfToday)
                guard end > start else { return nil }
                return BucketShape(start: start, end: end)
            }
        }
    }

    private static func bucketIndex(forSlot slot: Int64, shapes: [BucketShape]) -> Int? {
        var low = 0
        var high = shapes.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let shape = shapes[mid]
            if slot < shape.startMs {
                high = mid - 1
            } else if slot >= shape.endMs {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }
}

enum ActivityStats {
    static func orderedKinds(from set: Set<NetworkAttribution.Kind>) -> [NetworkAttribution.Kind] {
        var ordered = NetworkAttribution.Kind.allKinds.filter { set.contains($0) }
        for kind in set where !ordered.contains(kind) { ordered.append(kind) }
        return ordered
    }

    static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? Int64.max : value
    }

    static func percent(_ value: Int64, of total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return Double(max(0, value)) / Double(total)
    }

    /// 网络名与节点名相同时只显示一次。
    static func networkNodeLabel(network: String, node: String) -> String {
        let trimmed = node.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == network { return network }
        return "\(network) · \(trimmed)"
    }
}

// MARK: - PURE ACTIVITY END

extension ActivityRecord {
    init(entry: ConcordUsageEntry) {
        self.init(identity: entry.identity, slot: entry.slot,
                  domain: entry.site, host: entry.host, node: entry.node,
                  direct: entry.direct, up: entry.up, down: entry.down)
    }
}

// MARK: - View

private enum ActivityDestination: Hashable {
    case requests
    case dns
    case httpCapture
    case usageHistory
    case logs
    case otherSites
    case site(String)
}

struct ActivityView: View {
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var usageStore = UsageStore.shared
    @ObservedObject private var networkStore = NetworkStore.shared
    @ObservedObject private var navDepthStore = NavDepthStore.shared
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 24
    @ScaledMetric(relativeTo: .title) private var totalSize: CGFloat = 28
    static let homeSiteLimit = 8

    @State private var range: ActivityRange
    @State private var filter: NetworkAttribution.Kind?
    @State private var summary: ActivitySummary
    @State private var computing = false
    @State private var recording = UsageRecordingSettings.loadCurrent()
    @State private var recordingError: String?
    @State private var selectedKey: String?
    @State private var navPath: [ActivityDestination] = []
    @State private var previewOpenedDetail = false
    @State private var axisLabelPositions: [Int: CGFloat] = [:]
    @State private var preparedStore = ActivityPreparedStore()
    @State private var generationGate = ActivityGenerationGate()

    init() {
        var initialRange: ActivityRange = .today
        var initialFilter: NetworkAttribution.Kind?
#if DEBUG && targetEnvironment(simulator)
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "activityPreviewRange"),
           let parsed = ActivityRange(rawValue: raw.lowercased()) {
            initialRange = parsed
        }
        if let raw = defaults.string(forKey: "activityPreviewFilter") {
            initialFilter = ActivityView.previewKind(raw)
        }
#endif
        _range = State(initialValue: initialRange)
        _filter = State(initialValue: initialFilter)
        _summary = State(initialValue: ActivitySummary.empty(range: initialRange, filter: initialFilter))
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "activityPreviewRecordingOff") {
            _recording = State(initialValue: UsageRecordingSettings(enabled: false))
        }
#endif
    }

    private var recordingOff: Bool { !recording.enabled }

    private var isConnected: Bool {
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "uiPreviewSample") {
            return !UserDefaults.standard.bool(forKey: "activityPreviewDisconnected")
        }
#endif
        return proxyStore.isRunning || TunnelManager.shared.isRunning
    }

    private var query: ActivityQuery { ActivityQuery(range: range, filter: filter) }

    private var wireGuardNodes: Set<String> {
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "uiPreviewSample") { return ["家里", "公司"] }
#endif
        return Set(networkStore.wireGuardNodes.map(\.name))
    }

    private var preparationKey: String {
        let wg = wireGuardNodes.sorted().joined(separator: ",")
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "uiPreviewSample") {
            let day = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
            let empty = UserDefaults.standard.bool(forKey: "activityPreviewEmpty")
            return "preview|\(empty)|\(day)|\(wg)"
        }
#endif
        return "\(usageStore.revision)|\(wg)"
    }

    private var requestTaskKey: String {
        "\(preparationKey)-\(range.rawValue)-\(filter.map(ActivityView.kindKey) ?? "all")"
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("tab.activity".l10n)
                        .font(.system(size: titleSize, weight: .bold))
                        .padding(.top, ConcordTheme.pageTitleTopInset)

                    rangeControl

                    filterBar

                    if !isConnected { disconnectedCard }
                    if recordingOff { recordingOffCard }
                    if let recordingError {
                        Text(recordingError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if let usageError = usageStore.error, !usageError.isEmpty {
                        Text(usageError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !usageStore.unreadableFiles.isEmpty {
                        Text(String(format: "usage.unreadableFiles".l10n, "\(usageStore.unreadableFiles.count)"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if summary.total > 0 {
                        chartCard
                        networkBreakdownCard
                        sitesCard
                    } else if !computing {
                        emptyCard
                    }

                    recentRequestsCard
                    entriesCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, ConcordTheme.tabBarClearance)
                .id("activityTop")
            }
            .background(ConcordTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .onReceive(NotificationCenter.default.publisher(for: .tabReselected)) { note in
                guard let raw = note.object as? Int, raw == AppTab.activity.rawValue else { return }
                withAnimation { proxy.scrollTo("activityTop", anchor: .top) }
            }
            .onChange(of: summary.siteGroups.count) { _, _ in
#if DEBUG && targetEnvironment(simulator)
                if let target = UserDefaults.standard.string(forKey: "activityPreviewScroll"), !target.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        withAnimation(nil) { proxy.scrollTo(target, anchor: .top) }
                    }
                }
#endif
            }
            .navigationDestination(for: ActivityDestination.self) { destination in
                destinationView(destination)
                    .concordNavBarBackground()
                    .modifier(FullScreenDragBack())
            }
            .task(id: requestTaskKey) {
                await recompute()
            }
            .task {
                reloadRecording()
                while !Task.isCancelled {
                    if TunnelManager.shared.isAppForeground {
                        await usageStore.refresh(force: true)
                        reloadRecording()
                    }
                    do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { break }
                }
            }
            .refreshable {
                await usageStore.refresh(force: true)
                await recompute()
            }
            }
        }
        .onChange(of: navPath.count) { _, count in
            navDepthStore.setDepth(count, forTab: AppTab.activity.rawValue)
            if count == 0 { reloadRecording() }
        }
        .onAppear {
            navDepthStore.setDepth(navPath.count, forTab: AppTab.activity.rawValue)
        }
        .onChange(of: range) { _, _ in selectedKey = nil }
        .onChange(of: filter) { _, _ in selectedKey = nil }
        .onChange(of: recording.enabled) { _, _ in
            saveRecording()
        }
    }

    // MARK: - Range & filter

    private var rangeControl: some View {
        HStack(spacing: 0) {
            ForEach(ActivityRange.allCases) { item in
                Button {
                    range = item
                } label: {
                    Text(rangeTitle(item))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                        .foregroundStyle(range == item ? Color(.systemBackground) : Color(.label))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(range == item ? Color(.label) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(range == item ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func rangeTitle(_ item: ActivityRange) -> String {
        switch item {
        case .today: return "activity.range.today".l10n
        case .week: return "activity.range.week".l10n
        case .month: return "activity.range.month".l10n
        case .quarter: return "activity.range.quarter".l10n
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "activity.filter.all".l10n, kind: nil, selected: filter == nil) {
                    filter = nil
                }
                let kinds = summary.availableKinds
                ForEach(Array(kinds.enumerated()), id: \.element) { _, kind in
                    filterChip(title: NetworkUI.name(for: kind), kind: kind, selected: filter == kind) {
                        filter = kind
                    }
                }
            }
            .padding(.horizontal, 0)
        }
        .scrollClipDisabled()
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
    }

    private func filterChip(title: String, kind: NetworkAttribution.Kind?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let kind {
                    NetworkGlyph(kind: NetworkUI.descriptor(for: kind).glyph)
                        .foregroundStyle(selected ? Color(.systemBackground) : NetworkUI.color(for: kind, scheme: colorScheme))
                        .frame(width: 16, height: 16)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? Color(.systemBackground) : Color(.label))
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(
                Capsule().fill(selected ? Color(.label) : ConcordTheme.cardBackground)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - States

    private var disconnectedCard: some View {
        stateCard(
            title: "activity.disconnected.title".l10n,
            message: "activity.disconnected.message".l10n,
            primaryTitle: "activity.goHome".l10n,
            primaryAction: { AppRouter.shared.selectTab(.home) })
    }

    private var recordingOffCard: some View {
        stateCard(
            title: "activity.recordingOff.title".l10n,
            message: "activity.recordingOff.message".l10n,
            primaryTitle: "activity.recordingOff.action".l10n,
            primaryAction: {
                var updated = recording
                updated.enabled = true
                recording = updated
            })
    }

    private var emptyCard: some View {
        let filtered = filter != nil
        return stateCard(
            title: filtered ? "activity.emptyFilter.title".l10n : "activity.empty.title".l10n,
            message: filtered ? "activity.emptyFilter.message".l10n : "activity.empty.message".l10n,
            primaryTitle: filtered ? "activity.showAll".l10n : "activity.openNetworks".l10n,
            primaryAction: {
                if filtered {
                    filter = nil
                } else {
                    AppRouter.shared.selectTab(.networks)
                }
            })
    }

    private func stateCard(title: String, message: String, primaryTitle: String, primaryAction: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Color(.label))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: primaryAction) {
                Text(primaryTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ConcordTheme.accent)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Chart

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("activity.total".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ConcordTheme.onSurfaceVariant)
            Text(ActivityView.formatBytes(summary.total))
                .font(.system(size: totalSize, weight: .bold))
                .foregroundStyle(Color(.label))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.numericText())

            if summary.seriesKinds.isEmpty {
                EmptyView()
            } else {
                chart
                chartAxisLabels
                if let index = selectedBucketIndex, summary.buckets.indices.contains(index) {
                    selectedBucketDetail(index)
                } else {
                    Text("activity.chart.hint".l10n)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var chart: some View {
        let maxTotal = summary.buckets.map(\.total).max() ?? 0
        let gap = Double(maxTotal) * 0.008
        return Chart {
            ForEach(Array(summary.buckets.enumerated()), id: \.element.id) { index, bucket in
                ForEach(Array(bucket.segments.enumerated()), id: \.element.id) { segIndex, segment in
                    let isTop = segIndex == bucket.segments.count - 1
                    let isBottom = segIndex == 0
                    let rawStart = Double(segment.lower) + (isBottom ? 0 : gap / 2)
                    let rawEnd = Double(segment.upper) - (isTop ? 0 : gap / 2)
                    let start = rawEnd > rawStart ? rawStart : Double(segment.lower)
                    let end = rawEnd > rawStart ? rawEnd : Double(segment.upper)
                    BarMark(
                        x: .value("activity.chart.time", "b\(index)"),
                        yStart: .value("activity.chart.low", start),
                        yEnd: .value("activity.chart.high", end),
                        width: .ratio(0.58)
                    )
                    .foregroundStyle(NetworkUI.color(for: segment.kind, scheme: colorScheme))
                    .cornerRadius(3)
                    .accessibilityHidden(true)
                }
            }
        }
        .chartXScale(domain: summary.buckets.indices.map { "b\($0)" })
        .chartXAxis(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            guard let plotFrame = proxy.plotFrame else { return }
                            let origin = geo[plotFrame].origin
                            let x = location.x - origin.x
                            if let key: String = proxy.value(atX: x) {
                                selectedKey = key
                            }
                        }
                    Color.clear
                        .preference(key: ChartAxisPositionsKey.self, value: axisPositions(proxy: proxy, geo: geo))
                }
            }
        }
        .onPreferenceChange(ChartAxisPositionsKey.self) { positions in
            if positions != axisLabelPositions { axisLabelPositions = positions }
        }
        .chartYScale(domain: 0...(Double(maxTotal) * 1.05 + 1))
        .chartYAxis {
            AxisMarks(position: .trailing, values: ByteAxis.values(max: Double(maxTotal))) { value in
                AxisGridLine()
                    .foregroundStyle(NetworkUI.hairline)
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(ByteAxis.label(bytes))
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                    }
                }
            }
        }
        .frame(height: 210)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("activity.chart.accessibility".l10n))
        .accessibilityValue(Text(chartAccessibilityValue))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: moveSelection(by: 1)
            case .decrement: moveSelection(by: -1)
            @unknown default: break
            }
        }
    }

    private var axisIndices: [Int] {
        let count = summary.buckets.count
        guard count > 0 else { return [] }
        if count <= 7 { return Array(0..<count) }
        if count <= 13 { return [0, count / 2, count - 1] }
        return [0, count / 4, count / 2, (count * 3) / 4, count - 1]
    }

    private func axisPositions(proxy: ChartProxy, geo: GeometryProxy) -> [Int: CGFloat] {
        guard let plotFrame = proxy.plotFrame else { return [:] }
        let origin = geo[plotFrame].origin
        var result: [Int: CGFloat] = [:]
        for index in axisIndices {
            if let x = proxy.position(forX: "b\(index)") {
                result[index] = origin.x + x
            }
        }
        return result
    }

    private var chartAxisLabels: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(axisIndices, id: \.self) { index in
                    if let raw = axisLabelPositions[index] {
                        let half: CGFloat = 18
                        let x = min(max(raw, half), max(half, geo.size.width - half))
                        Text(axisLabel(index))
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .fixedSize(horizontal: true, vertical: false)
                            .position(x: x, y: 8)
                    }
                }
            }
        }
        .frame(height: 16)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityHidden(true)
    }

    private var selectedBucketIndex: Int? {
        guard let selectedKey, let index = Int(selectedKey.dropFirst()),
              summary.buckets.indices.contains(index) else { return nil }
        return index
    }

    private var chartAccessibilityValue: String {
        if let index = selectedBucketIndex, summary.buckets.indices.contains(index) {
            return bucketAccessibility(index)
        }
        let parts = summary.seriesKinds.map { kind in
            "\(NetworkUI.name(for: kind)) \(ActivityView.formatBytes(summary.totals[kind] ?? 0))"
        }
        return "\(ActivityView.formatBytes(summary.total))，\(parts.joined(separator: "，"))"
    }

    private func bucketAccessibility(_ index: Int) -> String {
        let bucket = summary.buckets[index]
        let parts = bucket.segments.map {
            "\(NetworkUI.name(for: $0.kind)) \(ActivityView.formatBytes($0.value))"
        }
        return "\(bucketTitle(index))，\(ActivityView.formatBytes(bucket.total))\(parts.isEmpty ? "" : "，" + parts.joined(separator: "，"))"
    }

    private func moveSelection(by delta: Int) {
        guard !summary.buckets.isEmpty else { return }
        let current = selectedBucketIndex ?? summary.buckets.count - 1
        let next = min(max(current + delta, 0), summary.buckets.count - 1)
        selectedKey = "b\(next)"
    }

    private func selectedBucketDetail(_ index: Int) -> some View {
        let bucket = summary.buckets[index]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(bucketTitle(index))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(ActivityView.formatBytes(bucket.total))
                    .font(.subheadline.weight(.semibold))
            }
            ForEach(bucket.segments) { segment in
                HStack(spacing: 8) {
                    NetworkGlyph(kind: NetworkUI.descriptor(for: segment.kind).glyph)
                        .foregroundStyle(NetworkUI.color(for: segment.kind, scheme: colorScheme))
                        .frame(width: 16, height: 16)
                    Text(NetworkUI.name(for: segment.kind))
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                    Spacer()
                    Text(ActivityView.formatBytes(segment.value))
                        .font(.footnote)
                        .foregroundStyle(Color(.label))
                }
            }
        }
        .padding(12)
        .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var networkBreakdownCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(summary.seriesKinds.enumerated()), id: \.element) { index, kind in
                if index > 0 {
                    Rectangle()
                        .fill(NetworkUI.hairline)
                        .frame(height: 1 / UIScreen.main.scale)
                        .padding(.leading, 54)
                }
                let value = summary.totals[kind] ?? 0
                let share = ActivityStats.percent(value, of: summary.total)
                let shareText = shareLabel(value: value, share: share)
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            NetworkIconTile(kind: kind, isEnabled: true)
                            Text(NetworkUI.name(for: kind))
                                .font(.body)
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            Text(shareText)
                                .font(.footnote)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            Spacer(minLength: 8)
                            Text(ActivityView.formatBytes(value))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text("\(NetworkUI.name(for: kind)) \(ActivityView.formatBytes(value)) \(shareText)"))
                } else {
                    HStack(spacing: 10) {
                        NetworkIconTile(kind: kind, isEnabled: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(NetworkUI.name(for: kind))
                                .font(.body)
                                .foregroundStyle(Color(.label))
                            Text(shareText)
                                .font(.footnote)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        }
                        Spacer()
                        Text(ActivityView.formatBytes(value))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 52)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text("\(NetworkUI.name(for: kind)) \(ActivityView.formatBytes(value)) \(shareText)"))
                }
            }
        }
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .id("activityBreakdown")
    }

    private func shareLabel(value: Int64, share: Double) -> String {
        let rounded = Int((share * 100).rounded())
        if value > 0, rounded == 0 { return "activity.shareLessThanOne".l10n }
        return String(format: "activity.share".l10n, "\(rounded)%")
    }

    // MARK: - Sites (main domains)

    private var sitesCard: some View {
        let groups = summary.siteGroups
        let shown = Array(groups.prefix(Self.homeSiteLimit))
        let rest = Array(groups.dropFirst(Self.homeSiteLimit))
        return VStack(alignment: .leading, spacing: 8) {
            Text("activity.sites.title".l10n)
                .font(.headline)
                .foregroundStyle(Color(.label))
            VStack(spacing: 0) {
                if groups.isEmpty {
                    Text("activity.sites.empty".l10n)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Rectangle()
                                .fill(NetworkUI.hairline)
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 16)
                        }
                        Button {
                            navPath.append(.site(group.id))
                        } label: {
                            UsageSiteRowContent(
                                title: group.site,
                                total: group.total,
                                totalsByKind: group.totalsByKind,
                                share: ActivityStats.percent(group.total, of: summary.total))
                        }
                        .buttonStyle(.plain)
                    }
                    if !rest.isEmpty {
                        Rectangle()
                            .fill(NetworkUI.hairline)
                            .frame(height: 1 / UIScreen.main.scale)
                            .padding(.leading, 16)
                        Button {
                            navPath.append(.otherSites)
                        } label: {
                            UsageOtherSitesRow(
                                groups: rest,
                                share: ActivityStats.percent(rest.reduce(Int64(0)) { $0 + $1.total }, of: summary.total))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .id("activitySites")
    }

    // MARK: - Recent requests

    private var recentRequestsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("activity.recent".l10n)
                    .font(.headline)
                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                Spacer()
                Button {
                    navPath.append(.requests)
                } label: {
                    Text("activity.all".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ConcordTheme.accent)
                        .frame(minHeight: 44)
                        .padding(.leading, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            VStack(spacing: 0) {
                if summary.requests.isEmpty {
                    Text("activity.noRequests".l10n)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(summary.requests.prefix(30).enumerated()), id: \.element.id) { index, request in
                        if index > 0 {
                            Rectangle()
                                .fill(NetworkUI.hairline)
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 42)
                        }
                        requestRow(request)
                    }
                }
            }
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .id("activityRecent")
    }

    private func requestRow(_ request: ActivityRequest) -> some View {
        let networkName = NetworkUI.name(for: request.kind)
        let combined = ActivityStats.networkNodeLabel(network: networkName, node: nodeLabel(request))
        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(NetworkUI.color(for: request.kind, scheme: colorScheme))
                .frame(width: 4, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayHost(request))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    NetworkGlyph(kind: NetworkUI.descriptor(for: request.kind).glyph)
                        .foregroundStyle(NetworkUI.color(for: request.kind, scheme: colorScheme))
                        .frame(width: 12, height: 12)
                    Text(combined)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(ActivityView.formatBytes(request.total))
                    .font(.footnote)
                    .foregroundStyle(Color(.label))
                    .monospacedDigit()
                Text(request.date, style: .time)
                    .font(.caption2)
                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(displayHost(request))，\(combined)，\(ActivityView.formatBytes(request.total))"))
    }

    private func displayHost(_ request: ActivityRequest) -> String {
        if !request.host.isEmpty { return request.host }
        if !request.domain.isEmpty { return request.domain }
        return "activity.unknownHost".l10n
    }

    private func nodeLabel(_ request: ActivityRequest) -> String {
        if request.kind == .network(.tailscale) {
            if let device = UsageGrouping.tailnetDeviceName(host: request.host, domain: request.domain) {
                return device
            }
            if request.node.uppercased() == "TAILSCALE" {
                return "Tailscale"
            }
        }
        if !request.node.isEmpty { return request.node }
        switch request.kind {
        case .direct: return NetworkUI.name(for: .direct)
        case .reject: return NetworkUI.name(for: .reject)
        default: return "—"
        }
    }

    // MARK: - Entries

    private var entriesCard: some View {
        UpstreamCardSection(header: nil) {
            UpstreamNavRow(icon: "list.bullet", title: "activity.requests".l10n) {
                navPath.append(.requests)
            }
            UpstreamDivider()
            UpstreamNavRow(icon: "magnifyingglass", title: "activity.dns".l10n) {
                navPath.append(.dns)
            }
            UpstreamDivider()
            UpstreamNavRow(icon: "arrow.left.arrow.right", title: "activity.http".l10n,
                           value: httpCaptureOn ? "activity.state.on".l10n : "activity.state.off".l10n) {
                navPath.append(.httpCapture)
            }
            if settingsStore.openLogs {
                UpstreamDivider()
                UpstreamNavRow(icon: "terminal", title: "activity.logs".l10n) {
                    navPath.append(.logs)
                }
            }
            UpstreamDivider()
            UpstreamNavRow(icon: "chart.bar.xaxis", title: "activity.usageHistory".l10n,
                           subtitle: "activity.usageHistory.subtitle".l10n) {
                navPath.append(.usageHistory)
            }
        }
    }

    private var httpCaptureOn: Bool {
        settingsStore.mitmEnabled && settingsStore.mitmCapture
    }

    @ViewBuilder
    private func destinationView(_ destination: ActivityDestination) -> some View {
        switch destination {
        case .requests:
            ConnectionsView(applyTabBarClearance: true)
        case .dns:
            DnsQueriesView(mode: .page)
        case .httpCapture:
            ConnectionsView(initialSegment: .http, applyTabBarClearance: true)
        case .usageHistory:
            UsageHistoryView()
        case .logs:
            LogsView()
        case .otherSites:
            ActivityOtherSitesView(groups: Array(summary.siteGroups.dropFirst(Self.homeSiteLimit))) { group in
                navPath.append(.site(group.id))
            }
        case .site(let id):
            if let group = summary.siteGroups.first(where: { $0.id == id }) {
                ActivitySiteDetailView(group: group)
            } else {
                Text("activity.sites.empty".l10n)
                    .font(.footnote)
                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ConcordTheme.pageBackground)
                    .upstreamNavBar(title: "activity.sites.title".l10n)
            }
        }
    }

    // MARK: - Data

    private var sourceRecords: [ActivityRecord] {
#if DEBUG && targetEnvironment(simulator)
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "uiPreviewSample") {
            if defaults.bool(forKey: "activityPreviewEmpty") { return [] }
            return ActivityView.previewRecords(now: Date())
        }
#endif
        return usageStore.entries.map { ActivityRecord(entry: $0) }
    }

    private func recompute() async {
        let generation = generationGate.begin()
        computing = true
        let key = preparationKey
        let query = self.query
        let now = Date()
        let calendar = Calendar.current
        let wgNodes = wireGuardNodes
        let entries = usageStore.entries
#if DEBUG && targetEnvironment(simulator)
        let previewSample = UserDefaults.standard.bool(forKey: "uiPreviewSample")
        let previewEmpty = UserDefaults.standard.bool(forKey: "activityPreviewEmpty")
#else
        let previewSample = false
        let previewEmpty = false
#endif
        let store = preparedStore
        let build: () -> ActivityPreparedData = {
            let records: [ActivityRecord]
            if previewSample {
#if DEBUG && targetEnvironment(simulator)
                records = previewEmpty ? [] : ActivityView.previewRecords(now: now)
#else
                records = []
#endif
            } else {
                records = entries.map { ActivityRecord(entry: $0) }
            }
            return ActivityQuery.prepare(records, wireGuardNodes: wgNodes)
        }
        guard !Task.isCancelled,
              let prepared = await store.prepared(key: key, build: build) else { return }
        guard !Task.isCancelled, generationGate.accepts(generation) else { return }
        let worker = Task.detached(priority: .utility) {
            query.summarize(prepared, now: now, calendar: calendar)
        }
        let result = await withTaskCancellationHandler(
            operation: { await worker.value },
            onCancel: { worker.cancel() }
        )
        guard !Task.isCancelled, generationGate.accepts(generation) else { return }
        summary = result
        if let selectedKey, let index = Int(selectedKey.dropFirst()),
           !result.buckets.indices.contains(index) {
            self.selectedKey = nil
        }
        computing = false
#if DEBUG && targetEnvironment(simulator)
        if !previewOpenedDetail {
            let defaults = UserDefaults.standard
            let target = defaults.string(forKey: "activityPreviewSite")
                ?? defaults.string(forKey: "activityPreviewApp")
            if let target, !target.isEmpty,
               let group = result.siteGroups.first(where: { $0.id == target }) {
                previewOpenedDetail = true
                navPath.append(.site(group.id))
            } else if defaults.bool(forKey: "activityPreviewUsageHistory") {
                previewOpenedDetail = true
                navPath.append(.usageHistory)
            } else if defaults.bool(forKey: "activityPreviewRequests") {
                previewOpenedDetail = true
                navPath.append(.requests)
            }
        }
#endif
    }

    private func reloadRecording() {
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "uiPreviewSample") {
            recording = UsageRecordingSettings(enabled: !UserDefaults.standard.bool(forKey: "activityPreviewRecordingOff"))
            return
        }
#endif
        recording = UsageRecordingSettings.loadCurrent()
    }

    private func saveRecording() {
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "uiPreviewSample") {
            recordingError = nil
            return
        }
#endif
        do {
            try recording.saveCurrent()
            recordingError = nil
        } catch {
            recordingError = error.localizedDescription
        }
    }

    // MARK: - Labels & formatting

    private func axisLabel(_ index: Int) -> String {
        guard summary.buckets.indices.contains(index) else { return "" }
        let bucket = summary.buckets[index]
        switch range {
        case .today:
            let hour = Calendar.current.component(.hour, from: bucket.start)
            return String(format: "activity.hourLabel".l10n, "\(hour)")
        case .quarter, .week, .month:
            return shortDate(bucket.start)
        }
    }

    private func bucketTitle(_ index: Int) -> String {
        guard summary.buckets.indices.contains(index) else { return "" }
        let bucket = summary.buckets[index]
        if range == .quarter {
            let endDate = Date(timeIntervalSince1970: bucket.end.timeIntervalSince1970 - 1)
            return String(format: "activity.weekRange".l10n, shortDate(bucket.start), shortDate(endDate))
        }
        return axisLabel(index)
    }

    private func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.setLocalizedDateFormatFromTemplate("M/d")
        return formatter.string(from: date)
    }

    static func formatBytes(_ value: Int64) -> String {
        let v = max(0, value)
        let kb = 1024.0
        let mb = kb * 1024
        let gb = mb * 1024
        if Double(v) >= gb {
            return String(format: "%.2f GB", Double(v) / gb)
        }
        if Double(v) >= mb {
            return String(format: "%.1f MB", Double(v) / mb)
        }
        if Double(v) >= kb {
            return String(format: "%.0f KB", Double(v) / kb)
        }
        return "\(v) B"
    }

    static func selectedPercent(_ summary: ActivitySummary, kind: NetworkAttribution.Kind?) -> Double {
        guard let kind else { return summary.total > 0 ? 1 : 0 }
        return ActivityStats.percent(summary.totals[kind] ?? 0, of: summary.total)
    }

    static func kindKey(_ kind: NetworkAttribution.Kind) -> String {
        switch kind {
        case .network(let id): return "network.\(id.rawValue)"
        case .direct: return "direct"
        case .reject: return "reject"
        }
    }
}

private struct ChartAxisPositionsKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - Site grouping presentation

private enum UsageSiteDisplay {
    static func kinds(_ totals: [NetworkAttribution.Kind: Int64]) -> [NetworkAttribution.Kind] {
        ActivityStats.orderedKinds(from: Set(totals.filter { $0.value > 0 }.keys))
    }

    static func networksText(_ totals: [NetworkAttribution.Kind: Int64]) -> String {
        kinds(totals).map { NetworkUI.name(for: $0) }.joined(separator: ", ")
    }

    static func nodesText(_ nodes: [String], totals: [NetworkAttribution.Kind: Int64]) -> String {
        let named = nodes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if named.isEmpty { return networksText(totals) }
        return named.joined(separator: ", ")
    }

    static func mergedKinds(_ groups: [UsageSiteGroup]) -> [NetworkAttribution.Kind: Int64] {
        var result: [NetworkAttribution.Kind: Int64] = [:]
        for group in groups {
            for (kind, value) in group.totalsByKind {
                result[kind] = ActivityStats.add(result[kind] ?? 0, value)
            }
        }
        return result
    }
}

private struct UsageNetworkGlyphs: View {
    let totals: [NetworkAttribution.Kind: Int64]
    var size: CGFloat = 14
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ForEach(UsageSiteDisplay.kinds(totals), id: \.self) { kind in
                NetworkGlyph(kind: NetworkUI.descriptor(for: kind).glyph)
                    .foregroundStyle(NetworkUI.color(for: kind, scheme: colorScheme))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct UsageSiteRowContent: View {
    let title: String
    var subtitle: String? = nil
    let total: Int64
    let totalsByKind: [NetworkAttribution.Kind: Int64]
    var share: Double = 0
    var showsChevron = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var shareBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(NetworkUI.controlFill)
                Capsule().fill(ConcordTheme.accent.opacity(0.85))
                    .frame(width: max(2, geo.size.width * CGFloat(max(0, min(1, share)))))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }

    private var networksText: String {
        UsageSiteDisplay.networksText(totalsByKind)
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.body)
                                .foregroundStyle(Color(.label))
                                .lineLimit(2)
                                .minimumScaleFactor(0.75)
                            if let subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 4)
                        if showsChevron { UpstreamChevron() }
                    }
                    HStack(spacing: 8) {
                        UsageNetworkGlyphs(totals: totalsByKind)
                        Spacer(minLength: 8)
                        Text(ActivityView.formatBytes(total))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    shareBar
                }
            } else {
                // The bar has its own line, so its width does not depend on the numbers.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title)
                                .font(.body)
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            if let subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    .lineLimit(1)
                            }
                            UsageNetworkGlyphs(totals: totalsByKind)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(ActivityView.formatBytes(total))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .monospacedDigit()
                            if share > 0 {
                                Text(String(format: "activity.share".l10n, "\(Int((share * 100).rounded()))%"))
                                    .font(.caption2)
                                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    .monospacedDigit()
                            }
                        }
                        if showsChevron {
                            UpstreamChevron()
                        }
                    }
                    shareBar
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(title), \(networksText), \(ActivityView.formatBytes(total))"))
    }
}

private struct UsageOtherSitesRow: View {
    let groups: [UsageSiteGroup]
    var share: Double = 0

    private var total: Int64 {
        groups.reduce(Int64(0)) { ActivityStats.add($0, $1.total) }
    }

    var body: some View {
        UsageSiteRowContent(
            title: "activity.sites.other".l10n,
            subtitle: String(format: "activity.sites.otherCount".l10n, "\(groups.count)"),
            total: total,
            totalsByKind: UsageSiteDisplay.mergedKinds(groups),
            share: share)
    }
}

private struct ActivityOtherSitesView: View {
    let groups: [UsageSiteGroup]
    let onSelect: (UsageSiteGroup) -> Void

    var body: some View {
        let grandTotal = groups.reduce(Int64(0)) { ActivityStats.add($0, $1.total) }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Rectangle()
                                .fill(NetworkUI.hairline)
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 16)
                        }
                        Button {
                            onSelect(group)
                        } label: {
                            UsageSiteRowContent(
                                title: group.site,
                                total: group.total,
                                totalsByKind: group.totalsByKind,
                                share: ActivityStats.percent(group.total, of: grandTotal))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, ConcordTheme.pushedPageClearance)
        }
        .background(ConcordTheme.pageBackground)
        .upstreamNavBar(title: "activity.sites.other".l10n)
    }
}

private struct ActivitySiteDetailView: View {
    let group: UsageSiteGroup
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                Text("activity.sites.hosts".l10n)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                    .padding(.horizontal, 4)
                VStack(spacing: 0) {
                    ForEach(Array(group.hosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 {
                            Rectangle()
                                .fill(NetworkUI.hairline)
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 16)
                        }
                        hostRow(host)
                    }
                }
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, ConcordTheme.pushedPageClearance)
        }
        .background(ConcordTheme.pageBackground)
        .upstreamNavBar(title: group.site)
    }

    private var header: some View {
        let connectionsText = UsageSiteDisplay.networksText(group.totalsByKind)
        // Networks are on the line above, so without node names there is no nodes line.
        let nodesText = UsageSiteDisplay.nodesText(group.nodes, totals: [:])
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    Text(group.site)
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                    HStack(alignment: .top, spacing: 6) {
                        UsageNetworkGlyphs(totals: group.totalsByKind, size: 13)
                        Text(connectionsText)
                            .font(.caption)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .lineLimit(2)
                    }
                    if !nodesText.isEmpty {
                        Text("\("activity.sites.nodes".l10n)：\(nodesText)")
                            .font(.caption)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ActivityView.formatBytes(group.total))
                            .font(.subheadline.weight(.semibold))
                        Text("↑ \(ActivityView.formatBytes(group.up))")
                        Text("↓ \(ActivityView.formatBytes(group.down))")
                    }
                    .foregroundStyle(Color(.label))
                    .monospacedDigit()
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.site)
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        HStack(spacing: 6) {
                            UsageNetworkGlyphs(totals: group.totalsByKind, size: 13)
                            Text(connectionsText)
                                .font(.caption)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        if !nodesText.isEmpty {
                            Text("\("activity.sites.nodes".l10n)：\(nodesText)")
                                .font(.caption)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ActivityView.formatBytes(group.total))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .monospacedDigit()
                        Text("↑ \(ActivityView.formatBytes(group.up))")
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .monospacedDigit()
                        Text("↓ \(ActivityView.formatBytes(group.down))")
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func hostRow(_ host: UsageHostGroup) -> some View {
        let nodesText = UsageSiteDisplay.nodesText(host.nodes, totals: host.totalsByKind)
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(host.host)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                    HStack(alignment: .top, spacing: 6) {
                        UsageNetworkGlyphs(totals: host.totalsByKind, size: 12)
                        Text(nodesText)
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .lineLimit(2)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ActivityView.formatBytes(host.total))
                            .font(.footnote)
                            .monospacedDigit()
                        Text("↑ \(ActivityView.formatBytes(host.up)) ↓ \(ActivityView.formatBytes(host.down))")
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(Color(.label))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.host)
                            .font(.subheadline)
                            .foregroundStyle(Color(.label))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        HStack(spacing: 6) {
                            UsageNetworkGlyphs(totals: host.totalsByKind, size: 12)
                            Text(nodesText)
                                .font(.caption2)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ActivityView.formatBytes(host.total))
                            .font(.footnote)
                            .foregroundStyle(Color(.label))
                            .monospacedDigit()
                        Text("↑ \(ActivityView.formatBytes(host.up)) ↓ \(ActivityView.formatBytes(host.down))")
                            .font(.caption2)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(host.host), \(nodesText), \(ActivityView.formatBytes(host.total))"))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension ActivityView {
    static func previewKind(_ raw: String) -> NetworkAttribution.Kind? {
        switch raw.lowercased() {
        case "tailscale", "ts": return .network(.tailscale)
        case "wireguard", "wg": return .network(.wireguard)
        case "proxy", "px": return .network(.proxy)
        case "direct", "dr": return .direct
        case "reject": return .reject
        default: return nil
        }
    }

    static func previewRecords(now: Date) -> [ActivityRecord] {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: now)
        var result: [ActivityRecord] = []
        var counter = 0
        func add(_ slot: Date, _ host: String, _ domain: String, _ node: String, _ direct: Bool, _ up: Int64, _ down: Int64) {
            counter += 1
            result.append(ActivityRecord(
                identity: "preview-\(counter)", slot: Int64(slot.timeIntervalSince1970 * 1000),
                domain: domain, host: host, node: node, direct: direct, up: up, down: down))
        }
        // 虚构数据：example.* 域名与 RFC 5737 / RFC 3849 文档网段。
        let kinds: [(String, String, String, Bool, Int64, Int64)] = [
            ("nas.example.ts.net:5000", "nas.example.ts.net", "TAILSCALE", false, 34_000, 1_820_000),
            ("home.example.ts.net:8123", "home.example.ts.net", "TAILSCALE", false, 21_000, 1_100_000),
            ("www.example.com", "example.com", "新加坡 03", false, 180_000, 2_400_000),
            ("api.example.com", "example.com", "新加坡 03", false, 60_000, 480_000),
            ("mail.example.com", "example.com", "美国 05", false, 20_000, 140_000),
            ("docs.example.org", "example.org", "新加坡 03", false, 45_000, 310_000),
            ("static.example.org", "example.org", "美国 05", false, 12_000, 84_000),
            ("cdn.example.net", "example.net", "新加坡 03", false, 26_000, 240_000),
            ("www.example.co.uk", "example.co.uk", "公司", false, 18_000, 390_000),
            ("shop.example.co.uk", "example.co.uk", "公司", false, 14_000, 640_000),
            ("www.example.co.jp", "example.co.jp", "直连", true, 16_000, 620_000),
            ("api.example.com.cn", "example.com.cn", "美国 05", false, 12_000, 96_000),
            ("192.0.2.10", "", "家里", false, 8_000, 212_000),
            ("198.51.100.20:443", "", "新加坡 03", false, 4_000, 62_000),
            ("203.0.113.30", "", "直连", true, 2_000, 18_000),
            ("2001:db8::7", "", "直连", true, 1_000, 9_000),
        ]
        for hour in 0..<22 {
            let base = calendar.date(byAdding: .hour, value: hour, to: startOfToday) ?? startOfToday
            for (kindIndex, item) in kinds.enumerated() {
                let factor = 1 + ((hour * 7 + kindIndex * 5) % 6)
                let slot = base.addingTimeInterval(Double((kindIndex * 7) % 60) * 60 + 180)
                add(slot, item.0, item.1, item.2, item.3,
                    item.4 * Int64(factor) / 3, item.5 * Int64(factor) / 3)
            }
        }
        for dayOffset in 1..<7 {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: startOfToday) else { continue }
            for (kindIndex, item) in kinds.enumerated() {
                let slot = day.addingTimeInterval(Double(3600 * (8 + kindIndex) + dayOffset * 300))
                let factor = Int64(4 + (dayOffset + kindIndex) % 5)
                add(slot, item.0, item.1, item.2, item.3,
                    item.4 * factor, item.5 * factor * 2)
            }
        }
        for dayOffset in stride(from: 20, through: 80, by: 15) {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: startOfToday) else { continue }
            for (kindIndex, item) in kinds.enumerated() {
                let slot = day.addingTimeInterval(Double(3600 * (9 + kindIndex)))
                add(slot, item.0, item.1, item.2, item.3, item.4 * 12, item.5 * 18)
            }
        }
        return result
    }
}
#endif
