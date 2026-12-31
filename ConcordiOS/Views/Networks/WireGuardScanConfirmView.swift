import SwiftUI

// MARK: - PURE WIREGUARD UI BEGIN
// 纯逻辑：不依赖 SwiftUI，可用 tools/test_wireguard_ui.py 单独编译测试。

enum WireGuardScanTarget: Equatable {
    case wireGuardConfig
    case wireGuardLink
    case subscription
    case nodeLink
    case unknown
}

struct WireGuardConfirmDefaults: Equatable {
    var name: String
    var claims: [String]
    var coversIPv4Default: Bool
    var coversIPv6Default: Bool
    /// 配置里含 0.0.0.0/0 或 ::/0（或没有 AllowedIPs，核心按默认路由处理）。
    var offersRestRoute: Bool
    var onlyIPv6Default: Bool
}

/// The camera reports the same code many times a second. One known code is
/// handed on once; an unknown one shows its hint again only after it is gone.
struct ScanGate {
    enum Outcome: Equatable { case accept(String), unknown, ignore }
    private var accepted = false
    private var showingUnknown = false

    mutating func receive(_ code: String) -> Outcome {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accepted, !text.isEmpty else { return .ignore }
        guard WireGuardUILogic.scanTarget(text) != .unknown else {
            guard !showingUnknown else { return .ignore }
            showingUnknown = true
            return .unknown
        }
        accepted = true
        return .accept(text)
    }

    mutating func unknownHintEnded() { showingUnknown = false }
}

enum WireGuardUILogic {
    static let nodeSchemes = [
        "ss://", "vmess://", "trojan://", "vless://", "ssr://", "hysteria2://", "hysteria://",
        "tuic://", "mieru://", "anytls://", "snell://", "ssh://", "socks5://", "socks://",
    ]

    /// 默认名称：文件名（parser 填入 suggestedName）优先，没有就从服务器地址取主机名。
    static func defaultName(suggestedName: String, server: String) -> String {
        let clean = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { return clean }
        var host = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") {
            if let end = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<end])
            }
        } else if let colon = host.lastIndex(of: ":"), host.filter({ $0 == ":" }).count == 1 {
            host = String(host[..<colon])
        }
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? "WireGuard" : host
    }

    static func defaultRouteInfo(allowedIPs: [String]) -> (v4: Bool, v6: Bool, empty: Bool) {
        let cleaned = allowedIPs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var v4 = false
        var v6 = false
        for item in cleaned {
            let pieces = item.split(separator: "/", omittingEmptySubsequences: false)
            guard pieces.count == 2, let prefix = Int(pieces[1]), prefix == 0 else { continue }
            if pieces[0].contains(":") { v6 = true } else { v4 = true }
        }
        return (v4, v6, cleaned.isEmpty)
    }

    static func defaults(suggestedName: String,
                         server: String,
                         allowedIPs: [String],
                         suggestedClaims: [String]) -> WireGuardConfirmDefaults {
        let route = defaultRouteInfo(allowedIPs: allowedIPs)
        let coversV4 = route.v4 || route.empty
        let coversV6 = route.v6 || route.empty
        return WireGuardConfirmDefaults(
            name: defaultName(suggestedName: suggestedName, server: server),
            claims: suggestedClaims,
            coversIPv4Default: coversV4,
            coversIPv6Default: coversV6,
            offersRestRoute: coversV4 || coversV6,
            onlyIPv6Default: coversV6 && !coversV4)
    }

    /// 找到不和已有名称冲突的第一个建议名（base、base 2、base 3…）。
    static func availableName(base: String,
                              fallback: String = "WireGuard",
                              isTaken: (String) -> Bool) -> String {
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = clean.isEmpty ? fallback : clean
        if !isTaken(stem) { return stem }
        var index = 2
        while isTaken("\(stem) \(index)") { index += 1 }
        return "\(stem) \(index)"
    }

    static func canTakeRest(allowedIPs: [String]) -> Bool {
        let route = defaultRouteInfo(allowedIPs: allowedIPs)
        return route.v4 || route.v6 || route.empty
    }

    /// A name that resolves but has no A record cannot be reached while IPv6
    /// is off. Record type 1 is A; a failed lookup says nothing.
    static func endpointNeedsIPv6(ipv6Enabled: Bool, rcode: Int, answerTypes: [Int]) -> Bool {
        !ipv6Enabled && rcode == 0 && !answerTypes.contains(1)
    }

    /// Host of an endpoint given by name; nil for addresses.
    static func endpointName(_ server: String) -> String? {
        let host = server.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n"))
        guard !host.isEmpty, !host.contains(":"),
              !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return host
    }

    static func looksLikeWireGuardConfig(_ text: String) -> Bool {
        let lines = text.components(separatedBy: .newlines)
        var hasInterface = false
        var hasPeerOrKey = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if line == "[interface]" || line.hasPrefix("[interface] ") { hasInterface = true }
            if line == "[peer]" || line.hasPrefix("[peer] ") { hasPeerOrKey = true }
            if line.hasPrefix("privatekey") && hasInterface { hasPeerOrKey = true }
        }
        return hasInterface && hasPeerOrKey
    }

    // MARK: 流量展示纯函数

    struct TrafficSource: Equatable {
        let name: String
        let claims: [String]
        let isUnavailable: Bool
    }

    struct TrafficSummary: Equatable {
        enum InactiveReason: Equatable {
            case disabled
            case notConnected
            case noActiveClaims
        }

        let claims: [String]
        let takesRest: Bool
        let inactiveReason: InactiveReason?
    }

    /// 「走这里的流量」只列真正生效的网段：不可用节点不承接流量；
    /// 关闭或 VPN 未连接时不写正在走这里；其余流量没走 WireGuard 时不显示其余流量标签。
    static func trafficSummary(isEnabled: Bool,
                               isLive: Bool,
                               sources: [TrafficSource],
                               restGoesToWireGuard: Bool) -> TrafficSummary {
        if !isEnabled {
            return TrafficSummary(claims: [], takesRest: false, inactiveReason: .disabled)
        }
        guard isLive else {
            return TrafficSummary(claims: [], takesRest: false, inactiveReason: .notConnected)
        }
        var claims: [String] = []
        for source in sources where !source.isUnavailable {
            for claim in source.claims where !claims.contains(claim) {
                claims.append(claim)
            }
        }
        let takesRest = restGoesToWireGuard
        let reason: TrafficSummary.InactiveReason? = (claims.isEmpty && !takesRest) ? .noActiveClaims : nil
        return TrafficSummary(claims: claims, takesRest: takesRest, inactiveReason: reason)
    }


    /// 扫码结果分派：WireGuard 配置/链接 → 确认页；订阅链接/节点链接 → 代理导入。
    static func scanTarget(_ raw: String) -> WireGuardScanTarget {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .unknown }
        if looksLikeWireGuardConfig(text) { return .wireGuardConfig }
        let lower = text.lowercased()
        if lower.hasPrefix("wireguard://") || lower.hasPrefix("wg://") { return .wireGuardLink }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let components = URLComponents(string: text),
               (components.path as NSString).pathExtension.lowercased() == "conf" {
                return .wireGuardLink
            }
            return .subscription
        }
        if nodeSchemes.contains(where: { lower.hasPrefix($0) }) { return .nodeLink }
        return .unknown
    }
}

enum WireGuardNameConflict: Equatable {
    case empty
    case invalidChars
    case builtin
    case local
    case group
    case subscription

    var messageKey: String {
        switch self {
        case .empty: return "wg.confirm.nameEmpty"
        case .invalidChars: return "wg.name.invalidChars"
        case .builtin: return "wg.confirm.conflictBuiltin"
        case .local: return "wg.confirm.conflictLocal"
        case .group: return "wg.confirm.conflictGroup"
        case .subscription: return "wg.confirm.conflictSubscription"
        }
    }
}

/// One-shot snapshot of all names a new WireGuard node cannot take.
/// Built once off the main thread from the source config; every lookup
/// afterwards is an O(1) Set check (no YAML parsing during body updates).
struct WireGuardNameIndex: Equatable {
    var local: Set<String> = []
    var group: Set<String> = []
    var subscription: Set<String> = []
    var builtin: Set<String> = []

    static let builtinDefault: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL",
        "REJECT-NO-DROP", "REJECT-TINYGIF", "REJECT-IMG", "REJECT-DICT", "REJECT-ARRAY",
        "REJECT-200", "REJECT-VIDEO", "TAILSCALE",
    ]

    init(local: Set<String> = [],
         group: Set<String> = [],
         subscription: Set<String> = [],
         builtin: Set<String> = WireGuardNameIndex.builtinDefault) {
        self.local = local
        self.group = group
        self.subscription = subscription
        self.builtin = builtin
    }

    func conflict(for candidate: String) -> WireGuardNameConflict? {
        let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return .empty }
        if clean.contains(",") || clean.contains("\n") || clean.contains("\r") { return .invalidChars }
        if builtin.contains(clean) { return .builtin }
        if local.contains(clean) { return .local }
        if group.contains(clean) { return .group }
        if subscription.contains(clean) { return .subscription }
        return nil
    }

    func availableName(base: String, fallback: String = "WireGuard") -> String {
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = clean.isEmpty ? fallback : clean
        if conflict(for: stem) == nil { return stem }
        var index = 2
        while conflict(for: "\(stem) \(index)") != nil { index += 1 }
        return "\(stem) \(index)"
    }
}

// MARK: - PURE WIREGUARD UI END

// MARK: - Flow layout（网段标签自动换行）

struct NetworkFlexLayout: Layout {
    var spacing: CGFloat = 8

    /// An item wider than a whole row wraps inside the row instead of running past its edge.
    private static func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > width else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = Self.size(of: subview, within: width)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = Self.size(of: subview, within: bounds.width)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Shared notice（保存成功后的提醒，WireGuard 页面上显示）

@MainActor
final class WireGuardNotice: ObservableObject {
    static let shared = WireGuardNotice()
    @Published var message: String?
    @Published var showsHomeShortcut = false

    private init() {}

    func post(warnings: [String], extra: String? = nil) {
        var parts = warnings
        if let extra, !extra.isEmpty { parts.append(extra) }
        message = parts.isEmpty ? nil : parts.joined(separator: "\n")
        let connectLater = "wg.save.enabledConnectToApply".l10n
        showsHomeShortcut = parts.contains(where: { $0.contains(connectLater) })
    }

    func clear() {
        message = nil
        showsHomeShortcut = false
    }
}

// MARK: - Background apply coordinator (save and apply are separate)

// MARK: - WIREGUARD APPLY COORDINATOR BEGIN

struct WireGuardApplyJob: Codable, Equatable, Identifiable {
    var id: String
    var nodeName: String
    var enableAfterSave: Bool
    var selectRest: Bool
    /// How often applying was started without finishing (the app was killed
    /// meanwhile). Missing in jobs saved by build 4 and earlier.
    var attempts: Int?
}

struct WireGuardApplyFailure: Codable, Equatable {
    var job: WireGuardApplyJob
    var message: String
}

enum WireGuardApplyStage: Equatable {
    case queued(ahead: String?)
    case applying
}

struct WireGuardApplyProgress: Equatable {
    var jobID: String
    var nodeName: String
    var stage: WireGuardApplyStage
}

@MainActor
final class WireGuardApplyCoordinator: ObservableObject {
    static let shared = WireGuardApplyCoordinator()
    static let storageKey = "concord.wireGuard.applyState.v1"

    @Published private(set) var progress: WireGuardApplyProgress?
    /// Every node that was saved but is not in effect, oldest first.
    @Published private(set) var failures: [WireGuardApplyFailure] = []

    private struct Stored: Codable {
        var pending: [WireGuardApplyJob]
        var failures: [WireGuardApplyFailure]?
        /// Build 4 and earlier kept only one.
        var failure: WireGuardApplyFailure?
    }

    /// Unfinished runs after which a saved job is no longer started on its
    /// own at launch; the user can still retry it.
    static let maxInterruptedAttempts = 2

    private var pending: [WireGuardApplyJob] = []
    private var processing: Task<Void, Never>?
    private weak var profileStore: ProfileStore?
    private weak var client: ConcordClient?
    private var startedJobIDs: Set<String> = []
    let timeoutSeconds: TimeInterval

    init(timeoutSeconds: TimeInterval = 20) {
        self.timeoutSeconds = timeoutSeconds
        load()
    }

    /// Load persisted pending/failed jobs on app or page launch.
    func resume(profileStore: ProfileStore, client: ConcordClient) {
        self.profileStore = profileStore
        self.client = client
        startProcessingIfNeeded()
    }

    func schedule(nodeName: String,
                  enableAfterSave: Bool,
                  selectRest: Bool,
                  profileStore: ProfileStore,
                  client: ConcordClient) {
        self.profileStore = profileStore
        self.client = client
        let job = WireGuardApplyJob(id: UUID().uuidString, nodeName: nodeName,
                                    enableAfterSave: enableAfterSave,
                                    selectRest: selectRest)
        failures.removeAll { $0.job.nodeName == nodeName }
        pending.append(job)
        persist()
        startProcessingIfNeeded()
    }

    /// Works while another job is running too: the retried job waits its turn.
    func retry(_ failed: WireGuardApplyFailure) {
        guard failures.contains(where: { $0.job.id == failed.job.id }) else { return }
        failures.removeAll { $0.job.id == failed.job.id }
        if pending.contains(where: { $0.id == failed.job.id }) {
            // It timed out on screen but is still being applied: show that
            // again instead of applying it twice.
            progress = WireGuardApplyProgress(jobID: failed.job.id, nodeName: failed.job.nodeName, stage: .applying)
        } else {
            var job = failed.job
            job.attempts = nil
            pending.append(job)
        }
        persist()
        startProcessingIfNeeded()
    }

    func dismissFailure(_ failed: WireGuardApplyFailure) {
        failures.removeAll { $0.job.id == failed.job.id }
        persist()
    }

    private func startProcessingIfNeeded() {
        guard processing == nil, !pending.isEmpty,
              let profileStore, let client else { return }
        processing = Task { @MainActor [weak self] in
            await self?.processLoop(profileStore: profileStore, client: client)
        }
    }

    private func recordFailure(_ job: WireGuardApplyJob, reason: String) {
        failures.removeAll { $0.job.id == job.id }
        failures.append(WireGuardApplyFailure(
            job: job,
            message: String(format: "wg.apply.savedNotEffective".l10n, reason)))
    }

    private func processLoop(profileStore: ProfileStore, client: ConcordClient) async {
        defer { processing = nil }
        while !pending.isEmpty {
            if Task.isCancelled { return }
            pending[0].attempts = (pending[0].attempts ?? 0) + 1
            let job = pending[0]
            persist()
            await apply(job, profileStore: profileStore, client: client)
        }
    }

    private func apply(_ job: WireGuardApplyJob,
                       profileStore: ProfileStore,
                       client: ConcordClient) async {
        let networkStore = NetworkStore.shared
        let ahead = networkStore.networkOperationQueue.first
        progress = WireGuardApplyProgress(jobID: job.id, nodeName: job.nodeName,
                                          stage: ahead == nil ? .applying : .queued(ahead: ahead))
        let work = Task { @MainActor [weak self] () -> WireGuardApplyResult in
            if Task.isCancelled { return .failure("wg.apply.timeout".l10n) }
            #if DEBUG && targetEnvironment(simulator)
            let mode = UserDefaults.standard.string(forKey: "uiPreviewSheet")
                ?? UserDefaults.standard.string(forKey: "uiPreviewConfirm") ?? ""
            let delay = UserDefaults.standard.double(forKey: "uiPreviewApplyDelay")
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if mode == "confirm-fail" || mode == "fail" {
                try? await Task.sleep(for: .milliseconds(350))
                return .failure("应用配置时核心拒绝了节点（示例错误）")
            }
            if mode == "confirm-saving" || mode == "saving" {
                self?.progress = WireGuardApplyProgress(jobID: job.id, nodeName: job.nodeName, stage: .applying)
                try? await Task.sleep(for: .seconds(4))
                return .success(warnings: [])
            }
            #endif
            return await networkStore.applyWireGuardSave(
                nodeName: job.nodeName,
                enableAfterSave: job.enableAfterSave,
                selectRest: job.selectRest,
                profileStore: profileStore,
                client: client,
                onStart: { [weak self] in
                    self?.startedJobIDs.insert(job.id)
                    self?.progress = WireGuardApplyProgress(jobID: job.id, nodeName: job.nodeName, stage: .applying)
                })
        }
        let result = await runWithTimeout(seconds: timeoutSeconds, work: work) { [weak self] in
            guard let self, self.pending.contains(where: { $0.id == job.id }) else { return }
            // 已经开始的 VPN 重启无法安全中断：让操作跑完并由它自己的结果收尾，
            // 超时只更新提示，绝不能在这里恢复开关和之后成功的结果打架。
            if !self.startedJobIDs.contains(job.id) { work.cancel() }
            self.recordFailure(job, reason: "wg.apply.timeout".l10n)
            self.persist()
            self.progress = nil
        }
        startedJobIDs.remove(job.id)
        // Dropped by a restore meanwhile: the node belongs to the old data.
        guard pending.contains(where: { $0.id == job.id }) else {
            progress = nil
            return
        }
        switch result {
        case .success(let warnings):
            pending.removeAll { $0.id == job.id }
            failures.removeAll { $0.job.id == job.id }
            persist()
            progress = nil
            WireGuardNotice.shared.post(warnings: warnings)
        case .failure(let message):
            pending.removeAll { $0.id == job.id }
            recordFailure(job, reason: message)
            persist()
            progress = nil
        }
    }

    private func runWithTimeout(seconds: TimeInterval,
                                work: Task<WireGuardApplyResult, Never>,
                                onTimeout: @escaping @MainActor () -> Void) async -> WireGuardApplyResult {
        let timeoutTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            onTimeout()
        }
        let result = await work.value
        timeoutTask.cancel()
        return result
    }

    /// After a restore: the jobs are about nodes of the data before it.
    func reload() {
        pending = []
        failures = []
        progress = nil
        load()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        failures = stored.failures ?? stored.failure.map { [$0] } ?? []
        for job in stored.pending {
            if (job.attempts ?? 0) >= Self.maxInterruptedAttempts {
                recordFailure(job, reason: "wg.apply.interrupted".l10n)
            } else {
                pending.append(job)
            }
        }
    }

    private func persist() {
        let stored = Stored(pending: pending, failures: failures)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - WIREGUARD APPLY COORDINATOR END

// MARK: - WireGuard 扫码/文件确认页

struct WireGuardScanConfirmView: View {
    let draft: WireGuardImport.Draft
    let profileStore: ProfileStore
    @ObservedObject private var store: CustomProxyStore
    let onSaved: ([String]) -> Void
    let onCancel: () -> Void
    private let saveOverride: ((String, [String]) async -> WireGuardApplyResult)?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var client: ConcordClient
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var name: String
    @State private var claims: [String]
    @State private var userEditedClaims = false
    /// A long AllowedIPs list is saved whole, but not drawn whole.
    private static let shownClaims = 60
    @State private var claimInput = ""
    @State private var claimError: String?
    @State private var homeInput: String
    @State private var homeError: String?
    @State private var homeDismissed: Bool
    @State private var asksHomeSubnet: Bool
    @State private var scrollToHome = 0
    /// Subnets added on this page and the peer picked for them.
    @State private var addedClaims: [String: Int?] = [:]
    @State private var selectedPeer: Int?
    @State private var existingNode: CustomProxy?
    @State private var allowsRest = false
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var didApplyPreview = false
    @State private var nameIndex = WireGuardNameIndex()
    @State private var namesLoaded = false
    @State private var userEditedName = false
    @State private var autoAssignedName: String?
    @State private var didSaveSuccess = false
    @State private var duplicateNodeID: String?
    @State private var duplicateNodeName: String?
    @ObservedObject private var applyCoordinator = WireGuardApplyCoordinator.shared
    private let defaults: WireGuardConfirmDefaults
    private let hasPreSharedKey: Bool
    private let allowedIPs: [String]
    private let homeNode: WireGuardHomeNode

    init(draft: WireGuardImport.Draft,
         profileStore: ProfileStore,
         store: CustomProxyStore = CustomProxyStore(),
         saveOverride: ((String, [String]) async -> WireGuardApplyResult)? = nil,
         onSaved: @escaping ([String]) -> Void = { _ in },
         onCancel: @escaping () -> Void = {}) {
        self.draft = draft
        self.profileStore = profileStore
        _store = ObservedObject(wrappedValue: store)
        self.saveOverride = saveOverride
        self.onSaved = onSaved
        self.onCancel = onCancel
        let allowed = Self.allowedIPs(of: draft.proxy)
        let defaults = WireGuardUILogic.defaults(
            suggestedName: draft.suggestedName,
            server: draft.server,
            allowedIPs: allowed,
            suggestedClaims: draft.suggestedClaims)
        self.allowedIPs = allowed
        self.defaults = defaults
        self.hasPreSharedKey = !draft.proxy.wgPreSharedKey.isEmpty
            || draft.proxy.wireGuardExtraPeers.contains(where: { !$0.preSharedKey.isEmpty })
        _name = State(initialValue: defaults.name)
        _claims = State(initialValue: defaults.claims)
        var node = WireGuardHomeNode(draft.proxy)
        node.claims = defaults.claims
        homeNode = node
        _homeInput = State(initialValue: node.suggestion ?? "")
        _homeDismissed = State(initialValue: node.dismissed)
        _asksHomeSubnet = State(initialValue: node.needsQuestion)
    }

    private static func allowedIPs(of proxy: CustomProxy) -> [String] {
        var out = proxy.wgAllowedIps
        for peer in proxy.wireGuardExtraPeers {
            for ip in peer.allowedIps where !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var localNamesExcludingSelf: Set<String> {
        var names = Set(store.proxies.filter { $0.id != draft.proxy.id }.map(\.name))
        for raw in store.rawProxies {
            if case .object(let dict) = raw, case .string(let name) = dict["name"], !name.isEmpty {
                names.insert(name)
            }
        }
        return names
    }

    private var sourceText: String {
        profileStore.activeConfigSourceText() ?? MinimalConfig.yaml
    }

    private func nameIssue(for candidate: String) -> WireGuardNameConflict? {
        nameIndex.conflict(for: candidate)
    }

    private var nameIssueMessage: String? {
        guard !isSaving, !didSaveSuccess, namesLoaded else { return nil }
        guard let issue = nameIssue(for: trimmedName) else { return nil }
        // Only an explicit user edit reports a duplicate/conflict; the default
        // name is auto-adjusted as soon as the one-shot name index arrives.
        if issue != .empty && issue != .invalidChars && !userEditedName { return nil }
        return issue.messageKey.l10n
    }

    private var suggestedName: String? {
        guard !isSaving, !didSaveSuccess, namesLoaded else { return nil }
        guard let issue = nameIssue(for: trimmedName),
              issue != .empty, issue != .invalidChars, userEditedName else { return nil }
        let fallback = WireGuardUILogic.defaultName(suggestedName: draft.suggestedName, server: draft.server)
        let suggestion = nameIndex.availableName(base: trimmedName, fallback: fallback)
        return suggestion == trimmedName ? nil : suggestion
    }

    private func loadNameIndex() async {
        let local = localNamesExcludingSelf
        let source = sourceText
        let id = draft.proxy.id
        let result = await Task.detached(priority: .userInitiated) {
            WireGuardInjection.analyze(sourceText: source, requestedNames: [])
        }.value
        guard !Task.isCancelled else { return }
        var index = WireGuardNameIndex(local: local)
        index.group = result.existingGroupNames
        index.subscription = result.existingSubscriptionNames
        index.builtin = WireGuardInjection.builtinOutboundNames
        if let duplicate = CustomProxyStore.matchingWireGuardNode(for: draft, in: store, excludingID: id) {
            duplicateNodeID = duplicate.id
            duplicateNodeName = duplicate.name
            existingNode = duplicate
            // Answered for that node already: do not ask again.
            if duplicate.wgHomeSubnetDismissed == true { homeDismissed = true }
            // "Update" must not replace the subnets the user set on that node.
            if !userEditedClaims { claims = CustomProxyStore.claimsForUpdate(of: duplicate, with: draft) }
        }
        nameIndex = index
        namesLoaded = true
        if !userEditedName, index.conflict(for: trimmedName) != nil {
            let base = WireGuardUILogic.defaultName(suggestedName: draft.suggestedName, server: draft.server)
            let replacement = index.availableName(base: base, fallback: "WireGuard")
            if replacement != trimmedName {
                autoAssignedName = replacement
                name = replacement
            }
        } else {
            autoAssignedName = trimmedName
        }
    }

    private var canSave: Bool {
        !isSaving && nameIssueMessage == nil && claimError == nil
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    confirmContent
                }
                .background(ConcordTheme.pageBackground.ignoresSafeArea())
                .navigationTitle("wg.confirm.title".l10n)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("wg.common.cancel".l10n) {
                            onCancel()
                            dismiss()
                        }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    saveBar
                }
                .onChange(of: claims) { _, newValue in
                    asksHomeSubnet = !WireGuardHomeSubnet.hasHome(claims: newValue, addresses: homeNode.addresses)
                }
                .onChange(of: scrollToHome) { _, _ in
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("homeSubnet", anchor: .center) }
                }
                .task {
                    applyPreviewIfNeeded()
                    await loadNameIndex()
                    await applyPreviewScroll(proxy)
                }
            }
        }
    }

    private var confirmContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerCard
            nameCard
            if let duplicateNodeName {
                duplicateCard(name: duplicateNodeName)
            }
            infoCard
            if showsHomeCard { homeSubnetCard.id("homeSubnet") }
            claimsCard
            if defaults.offersRestRoute {
                restRouteCard.id("restRoute")
            }
            if !draft.warnings.isEmpty { warningsCard }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .accessibilityLabel(Text("wg.confirm.saveFailed".l10n + "：" + errorMessage))
                    .id("saveError")
            }
        }
        .padding(16)
        .padding(.bottom, 16)
    }

    private func applyPreviewScroll(_ proxy: ScrollViewProxy) async {
#if DEBUG && targetEnvironment(simulator)
        let mode = UserDefaults.standard.string(forKey: "uiPreviewSheet") ?? ""
        if mode == "confirm-default" {
            try? await Task.sleep(for: .milliseconds(700))
            proxy.scrollTo("restRoute", anchor: .center)
        } else if mode.hasPrefix("confirm-home") || mode == "confirm-peers" {
            try? await Task.sleep(for: .milliseconds(700))
            proxy.scrollTo("homeSubnet", anchor: .center)
        } else if mode == "confirm-fail" {
            try? await Task.sleep(for: .milliseconds(1600))
            proxy.scrollTo("saveError", anchor: .center)
        }
#endif
    }

    private var headerCard: some View {
        HStack(alignment: .center, spacing: 12) {
            NetworkIconTile(kind: .network(.wireguard), size: .large)
            VStack(alignment: .leading, spacing: 2) {
                Text("wg.confirm.detected".l10n)
                    .font(.headline)
                Text("wg.confirm.detectedHint".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var nameCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("wg.confirm.name".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("wg.confirm.namePlaceholder".l10n, text: $name)
                .font(.body.weight(.semibold))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .disabled(isSaving)
                .onChange(of: name) { _, newValue in
                    if newValue != autoAssignedName {
                        userEditedName = true
                    }
                }
            if let issue = nameIssueMessage {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if let suggestion = suggestedName {
                    Button {
                        autoAssignedName = suggestion
                        name = suggestion
                    } label: {
                        Text(String(format: "wg.confirm.useSuggestion".l10n, suggestion))
                            .font(.footnote.weight(.semibold))
                            .frame(minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                    .disabled(isSaving)
                }
            }
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func duplicateCard(name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(format: "wg.confirm.duplicateTitle".l10n, name))
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text("wg.confirm.duplicateHint".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                duplicateOption("wg.confirm.updateExisting".l10n, primary: true) {
                    Task { await updateExisting() }
                }
                duplicateOption("wg.confirm.openExisting".l10n, primary: false) {
                    AppRouter.shared.openNetwork(.wireguard)
                    onSaved([])
                    dismiss()
                }
                duplicateOption("wg.confirm.saveAnother".l10n, primary: false) {
                    Task { await saveAnotherCopy() }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func duplicateOption(_ title: String, primary: Bool,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primary ? Color(.systemBackground) : Color(.label))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(primary ? Color(.label) : NetworkUI.controlFill,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSaving)
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            infoRow(title: "wg.confirm.server".l10n, value: draft.server, monospaced: true)
            Divider().overlay(NetworkUI.hairline)
            infoRow(title: "wg.confirm.localAddress".l10n,
                    value: draft.localAddresses.isEmpty ? "—" : draft.localAddresses.joined(separator: "，"),
                    monospaced: true)
            Divider().overlay(NetworkUI.hairline)
            infoRow(title: "wg.confirm.peers".l10n,
                    value: String(format: "wg.confirm.peerCount".l10n, draft.peerCount))
            Divider().overlay(NetworkUI.hairline)
            infoRow(title: "wg.confirm.privateKey".l10n, value: "wg.confirm.included".l10n)
            if hasPreSharedKey {
                Divider().overlay(NetworkUI.hairline)
                infoRow(title: "wg.confirm.presharedKey".l10n, value: "wg.confirm.included".l10n)
            }
        }
        .padding(.horizontal, 16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func infoRow(title: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(monospaced ? .subheadline.monospaced() : .subheadline.weight(.semibold))
                .foregroundStyle(Color(.label))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 11)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private var showsHomeCard: Bool { asksHomeSubnet && !homeDismissed }

    private var homeSubnetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("wg.home.title".l10n)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text("wg.home.hint".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // At the largest text size the subnet and the example wrap instead of
            // being cut; a prompt of its own would stay on one line.
            ZStack(alignment: .leading) {
                if homeInput.isEmpty {
                    Text("wg.home.placeholder".l10n)
                        .foregroundStyle(Color(.placeholderText))
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $homeInput, axis: .vertical)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.numbersAndPunctuation)
                    .onChange(of: homeInput) { _, text in
                        if text.contains("\n") { homeInput = text.replacingOccurrences(of: "\n", with: "") }
                    }
                    .accessibilityLabel(Text("wg.home.title".l10n))
                    .accessibilityHint(Text("wg.home.placeholder".l10n))
                    .accessibilityIdentifier("wgHomeSubnetField")
            }
            .font(.body.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .disabled(isSaving)
            if let suggestion = homeNode.suggestion, homeInput == suggestion {
                Text("wg.home.prefilled".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if homeNode.servers.count > 1 {
                WireGuardPeerPicker(servers: homeNode.servers, selection: $selectedPeer)
                    .disabled(isSaving)
            }
            if let homeError {
                Text(homeError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 8) {
                duplicateOption("wg.home.add".l10n, primary: true) { addHomeSubnet() }
                duplicateOption("wg.home.skip".l10n, primary: false) {
                    homeError = nil
                    homeDismissed = true
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var claimsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("wg.confirm.claims".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if claims.isEmpty {
                Text("wg.confirm.claimsEmpty".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                NetworkFlexLayout(spacing: 8) {
                    ForEach(claims.prefix(Self.shownClaims), id: \.self) { claim in
                        HStack(spacing: 0) {
                            Text(claim)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Button {
                                userEditedClaims = true
                                claims.removeAll { $0 == claim }
                                addedClaims.removeValue(forKey: claim)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(String(format: "wg.confirm.removeClaim".l10n, claim)))
                            .disabled(isSaving)
                        }
                        .padding(.leading, 12)
                        .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                if claims.count > Self.shownClaims {
                    Text(String(format: "wg.confirm.claimsMore".l10n, "\(claims.count - Self.shownClaims)"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                TextField("wg.confirm.claimPlaceholder".l10n, text: $claimInput)
                    .font(.subheadline)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .disabled(isSaving)
                Button("wg.confirm.addClaim".l10n) { addClaim() }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .buttonStyle(UpstreamTintButtonStyle())
                    .disabled(isSaving)
            }
            if homeNode.servers.count > 1, !showsHomeCard,
               !claimInput.trimmingCharacters(in: .whitespaces).isEmpty {
                WireGuardPeerPicker(servers: homeNode.servers, selection: $selectedPeer)
                    .disabled(isSaving)
            }
            if let claimError {
                Text(claimError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("wg.confirm.claimsHint".l10n)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var restRouteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $allowsRest) {
                Text("wg.confirm.restToggle".l10n)
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(NetworkUI.adaptiveColor(for: .network(.wireguard)))
            .frame(minHeight: 44)
            .disabled(isSaving)
            Text(defaults.onlyIPv6Default ? "wg.confirm.restOnlyIPv6".l10n : "wg.confirm.restExplanation".l10n)
                .font(.footnote)
                .foregroundStyle(allowsRest ? Color(.label) : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("wg.confirm.defaultRouteHint".l10n)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var warningsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("wg.confirm.warnings".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(draft.warnings.enumerated()), id: \.offset) { _, warning in
                Text("· \(warning)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var saveBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(NetworkUI.hairline)
            Button {
                if duplicateNodeName != nil {
                    Task { await saveAnotherCopy() }
                } else {
                    Task { await performSave() }
                }
            } label: {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView()
                            .tint(Color(.systemBackground))
                    }
                    Text(isSaving
                         ? "wg.confirm.saving".l10n
                         : (duplicateNodeName != nil
                            ? "wg.confirm.saveAnotherAndEnable".l10n
                            : "wg.confirm.save".l10n))
                        .font(.headline)
                        .foregroundStyle(Color(.systemBackground))
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 50)
                .background(Color(.label), in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                .opacity(isSaving ? 0.75 : (canSave ? 1 : 0.35))
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(ConcordTheme.pageBackground)
        }
    }

    private func addClaim() {
        let value = claimInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let result = WireGuardImport.normalizeClaim(value)
        if let error = result.error {
            claimError = error
            return
        }
        if let claim = result.claim {
            claimError = insertClaim(claim)
            if claimError == nil { claimInput = "" }
        }
    }

    /// Adds a subnet for the chosen peer. Returns what to show when it has none.
    private func insertClaim(_ claim: String) -> String? {
        guard selectedPeer != nil || WireGuardHomeSubnet.owner(of: claim, peers: homeNode.peers) != nil else {
            return "wg.peer.choose".l10n
        }
        userEditedClaims = true
        addedClaims[claim] = .some(selectedPeer)
        selectedPeer = nil
        if !claims.contains(claim) { claims.insert(claim, at: 0) }
        return nil
    }

    private func addHomeSubnet() {
        let result = WireGuardImport.normalizeClaim(homeInput)
        guard let claim = result.claim else {
            homeError = result.error
            return
        }
        homeError = insertClaim(claim)
        // The tunnel's own subnet can be the home one on some routers: the
        // answer counts even when the check still sees no home subnet.
        if homeError == nil, !WireGuardHomeSubnet.isHome(claim, addresses: homeNode.addresses) {
            homeDismissed = true
        }
    }

    /// A subnet that is filled in but not confirmed is never saved silently,
    /// and never dropped silently either.
    private func homeSubnetIsAnswered() -> Bool {
        guard showsHomeCard, !homeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        homeError = "wg.home.choose".l10n
        scrollToHome += 1
        return false
    }

    /// The scanned node with the answers of this page written into it.
    private func answeredDraft(claims: [String], replacing: Bool) -> WireGuardImport.Draft? {
        var out = draft
        if replacing, let existingNode {
            out.proxy = WireGuardHomeSubnet.keepingOwners(of: claims, from: existingNode, in: out.proxy)
        }
        guard let peers = WireGuardHomeSubnet.assigning(
            addedClaims.filter { claims.contains($0.key) },
            peers: WireGuardHomeNode(out.proxy).peers) else { return nil }
        WireGuardHomeSubnet.setPeers(peers, on: &out.proxy)
        out.proxy.wgHomeSubnetDismissed = homeDismissed ? true : nil
        return out
    }

    private func finishSave(name: String, claims: [String], replacingID: String? = nil) async {
        let normalized = CustomProxyStore.normalizeWireGuardClaims(claims)
        if let error = normalized.error {
            claimError = error
            return
        }
        let finalClaims = normalized.claims ?? []
        guard let draft = answeredDraft(claims: finalClaims, replacing: replacingID != nil) else {
            claimError = "wg.peer.choose".l10n
            return
        }
        isSaving = true
        defer { isSaving = false }
        let result: WireGuardApplyResult
        if let saveOverride, replacingID == nil {
            result = await saveOverride(name, finalClaims)
        } else {
            result = await profileStore.saveWireGuardDraft(
                draft, name: name, claims: finalClaims, store: store, replacingID: replacingID)
        }
        switch result {
        case .failure(let message):
            errorMessage = message
        case .success(let warnings):
            didSaveSuccess = true
            let savedName = store.proxies.first(where: { $0.id == (replacingID ?? draft.proxy.id) })?.name ?? name
            WireGuardNotice.shared.post(warnings: warnings)
            WireGuardApplyCoordinator.shared.schedule(
                nodeName: savedName,
                enableAfterSave: true,
                selectRest: allowsRest,
                profileStore: profileStore,
                client: client)
            AppRouter.shared.openNetwork(.wireguard)
            onSaved(warnings)
            dismiss()
        }
    }

    private func performSave(nameOverride: String? = nil) async {
        guard !isSaving else { return }
        claimError = nil
        errorMessage = nil
        guard homeSubnetIsAnswered() else { return }
        let targetName = nameOverride ?? trimmedName
        if namesLoaded, let issue = nameIssue(for: targetName) {
            if !(issue != .empty && issue != .invalidChars && !userEditedName) {
                errorMessage = issue.messageKey.l10n
                return
            }
        }
        let normalized = CustomProxyStore.normalizeWireGuardClaims(claims)
        if let error = normalized.error {
            claimError = error
            return
        }
        await finishSave(name: targetName, claims: normalized.claims ?? [])
    }

    private func updateExisting() async {
        guard !isSaving, let existingID = duplicateNodeID, let existingName = duplicateNodeName else { return }
        claimError = nil
        errorMessage = nil
        guard homeSubnetIsAnswered() else { return }
        let normalized = CustomProxyStore.normalizeWireGuardClaims(claims)
        if let error = normalized.error { claimError = error; return }
        await finishSave(name: existingName, claims: normalized.claims ?? [], replacingID: existingID)
    }

    private func saveAnotherCopy() async {
        guard !isSaving else { return }
        let base = trimmedName.isEmpty
            ? WireGuardUILogic.defaultName(suggestedName: draft.suggestedName, server: draft.server)
            : trimmedName
        let another = nameIndex.availableName(base: base, fallback: "WireGuard")
        autoAssignedName = another
        name = another
        await performSave(nameOverride: another)
    }

    private func applyPreviewIfNeeded() {
#if DEBUG && targetEnvironment(simulator)
        guard !didApplyPreview else { return }
        didApplyPreview = true
        let mode = UserDefaults.standard.string(forKey: "uiPreviewSheet")
            ?? UserDefaults.standard.string(forKey: "uiPreviewConfirm") ?? ""
        if (mode == "confirm-conflict" || mode == "conflict"),
           let firstName = name.split(separator: " ").first {
            var proxy = CustomProxy()
            proxy.name = String(firstName)
            proxy.type = "wireguard"
            if !store.proxies.contains(where: { $0.name == proxy.name }) {
                store.proxies.append(proxy)
            }
        }
        if mode == "confirm-duplicate" {
            var existing = draft.proxy
            existing.id = "preview-existing-duplicate"
            existing.name = "办公室"
            if !store.proxies.contains(where: { $0.id == existing.id }) {
                store.proxies.append(existing)
            }
        }
        if mode == "confirm-saving" || mode == "confirm-fail" || mode == "saving" || mode == "fail" {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                await performSave()
            }
        }
#endif
    }
}

// MARK: - Previews

#if DEBUG
private struct WireGuardScanConfirmPreviewHost: View {
    var body: some View {
        Text("WireGuard")
    }
}
#endif

// MARK: - Peer choice

/// Which peer a subnet the user adds is behind; shown only when there are several.
struct WireGuardPeerPicker: View {
    /// host:port of every peer, in order.
    let servers: [String]
    @Binding var selection: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("wg.peer.title".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(servers.enumerated()), id: \.offset) { index, server in
                Button {
                    selection = index
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: selection == index ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection == index ? Color(.label) : .secondary)
                            .accessibilityHidden(true)
                        Text(String(format: "wg.peer.option".l10n, "\(index + 1)", server))
                            .font(.subheadline)
                            .foregroundStyle(Color(.label))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == index ? .isSelected : [])
            }
        }
    }
}
