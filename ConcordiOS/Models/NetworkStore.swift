// 各网络的开关、其余流量与 WireGuard 节点状态存储。
// 界面只用这里的接口；名称/图标/颜色等界面信息不放在这里。
import Foundation
import Combine

/// 一个网络在界面与路由层的当前状态。
struct NetworkState: Identifiable, Equatable {
    let id: NetworkID
    var isConfigured: Bool
    var isEnabled: Bool
    var isLive: Bool
    var claims: [String]
    var canTakeRest: Bool
    var unavailableReason: String?
}

/// WireGuard 节点摘要（界面与预览共用；仅含数据，不含界面信息）。
struct NetworkWireGuardNode: Identifiable, Equatable {
    var name: String
    var endpoint: String
    var allowedIPs: [String]
    var claims: [String]

    var id: String { name }
}

/// 启动/停止隧道与应用配置的小接口；正式实现包装 TunnelManager + ConcordClient，测试可注入假实现。
/// Start cancellation marker that both the live implementation and test
/// doubles can throw distinctly from a real start failure.
enum NetworkTunnelControlError: Error, LocalizedError, Equatable {
    case startCancelled
    /// The extension could not be reached because the tunnel was exiting
    /// (no reply / not running over IPC, or the local controller connection
    /// disappeared). Only a user-stop generation change makes this a cancel.
    case tunnelUnavailable
    /// A hot apply / rollback operation was interrupted by an explicit user
    /// stop (translated from tunnelUnavailable after the generation check).
    case userStopCancelled

    var errorDescription: String? {
        switch self {
        case .startCancelled, .userStopCancelled:
            return "tunnel.error.startCancelled".l10n
        case .tunnelUnavailable:
            return "tunnel.error.noReply".l10n(zh: "扩展未回复（隧道可能正在启动或已断开）")
        }
    }
}

@MainActor
protocol NetworkTunnelControl: AnyObject {
    var isLiveMode: Bool { get }
    var isRunning: Bool { get }
    var isTransitioning: Bool { get }
    var isUserInitiatedStop: Bool { get }
    var userStopGeneration: Int { get }
    /// Reads the system VPN status when it has not been read yet (right
    /// after a cold launch). False: still unknown, so "not running" must
    /// not be trusted.
    func ensureStatusKnown() async -> Bool
    func waitUntilStable() async
    func start() async throws
    /// 用户在 `generation` 之后断开过（不管从哪里），就抛出 startCancelled，不启动。
    func start(since generation: Int) async throws
    /// 能不能为了回滚再启动：用户没有断开，也没有理由怀疑是用户断开的。
    func mayRestart(since generation: Int) -> Bool
    func stop() async
    func stopForReconnect(willRestart: Bool) async
    func applyConfig() async throws
    func patchMode(_ mode: String) async throws
    func isStartCancellation(_ error: Error) -> Bool
    func isTunnelUnavailable(_ error: Error) -> Bool
}

extension NetworkTunnelControl {
    /// VPN connecting/disconnecting/reasserting: isRunning is already true
    /// while connecting, so mutations must wait for a stable status instead
    /// of sending config.apply to a half-open tunnel.
    var isTransitioning: Bool { false }
    var isUserInitiatedStop: Bool { false }
    var userStopGeneration: Int { 0 }
    func start(since generation: Int) async throws {
        guard userStopGeneration == generation else { throw NetworkTunnelControlError.startCancelled }
        try await start()
    }
    func mayRestart(since generation: Int) -> Bool { userStopGeneration == generation }
    func ensureStatusKnown() async -> Bool { true }
    func waitUntilStable() async {}
    func stopForReconnect(willRestart: Bool) async { await stop() }
    func stopForReconnect() async { await stopForReconnect(willRestart: true) }
    func isStartCancellation(_ error: Error) -> Bool {
        guard let error = error as? NetworkTunnelControlError else { return false }
        return error == .startCancelled || error == .userStopCancelled
    }
    func isTunnelUnavailable(_ error: Error) -> Bool {
        if let error = error as? NetworkTunnelControlError, error == .tunnelUnavailable { return true }
        return false
    }
}

@MainActor
private final class LiveNetworkTunnelControl: NetworkTunnelControl {
    private let client: ConcordClient

    init(client: ConcordClient) {
        self.client = client
    }

    var isLiveMode: Bool { client.mode == .live }
    var isRunning: Bool { TunnelManager.shared.isRunning }
    var isTransitioning: Bool { TunnelManager.shared.isTransitioning }
    var isUserInitiatedStop: Bool { TunnelManager.shared.isUserInitiatedStop }
    var userStopGeneration: Int { TunnelManager.shared.userStopGeneration }

    func ensureStatusKnown() async -> Bool {
        await TunnelManager.shared.ensureStatusKnown()
    }

    func waitUntilStable() async {
        await TunnelManager.shared.waitForStableConnection()
    }

    func start() async throws { try await start(since: userStopGeneration) }

    func mayRestart(since generation: Int) -> Bool { TunnelManager.shared.mayRestart(since: generation) }

    func start(since generation: Int) async throws {
        do {
            try await TunnelManager.shared.start(since: generation)
        } catch let error as TunnelError {
            if case .startCancelled = error { throw NetworkTunnelControlError.startCancelled }
            throw error
        }
    }

    func stop() async {
        await TunnelManager.shared.stop()
    }

    func stopForReconnect(willRestart: Bool) async {
        await TunnelManager.shared.stopForReconnect(willRestart: willRestart)
    }

    func applyConfig() async throws {
        do {
            _ = try await client.configApply(profilePath: nil)
        } catch let error as TunnelError {
            if case .notRunning = error { throw NetworkTunnelControlError.tunnelUnavailable }
            if case .noReply = error { throw NetworkTunnelControlError.tunnelUnavailable }
            if case .timedOut = error { throw NetworkTunnelControlError.tunnelUnavailable }
            throw error
        }
    }

    func patchMode(_ mode: String) async throws {
        do {
            try await client.configPatchMode(mode)
        } catch let error as URLError {
            switch error.code {
            case .cannotConnectToHost, .networkConnectionLost, .timedOut,
                 .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost:
                throw NetworkTunnelControlError.tunnelUnavailable
            default:
                throw error
            }
        }
    }
}

/// Result of a network switch mutation: explicit success with any warning,
/// or failure with the user-facing reason.
enum NetworkSetEnabledResult: Equatable {
    case success(warning: String?)
    case failure(String)

    var failureMessage: String? {
        if case .failure(let message) = self { return message }
        return nil
    }
    var warning: String? {
        if case .success(let warning) = self { return warning }
        return nil
    }
}

enum NetworkStoreError: LocalizedError {
    case vpnStopFailed(String)
    case vpnStartFailed(String)
    case applyFailed(String)

    var errorDescription: String? {
        switch self {
        case .vpnStopFailed(let message): return message
        case .vpnStartFailed(let message): return "network.error.vpnStartFailed".l10n(zh: "启动 VPN 失败：%@", message)
        case .applyFailed(let message): return "override.apply.failed".l10n(zh: "应用失败：%@", message)
        }
    }
}

/// Marks the tasks that run inside a queued network operation.
private enum NetworkQueueContext {
    @TaskLocal static var token: UUID?
}

/// Whether a queued operation has started or was given up before that.
private final class NetworkQueueTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    /// False when the caller gave up while waiting.
    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

@MainActor
final class NetworkStore: ObservableObject {
    static let shared = NetworkStore()
    nonisolated static let fileName = "routing-switches.json"

    // MARK: Published state

    @Published private(set) var networks: [NetworkState] = []
    @Published private(set) var selectedRest: RestRoute = .network(.proxy)
    @Published private(set) var effectiveRest: RestRoute = .direct
    @Published private(set) var restNode: String?
    @Published private(set) var isApplying = false
    /// Human-readable labels of queued network operations (first = running,
    /// rest = waiting). The WireGuard background apply uses this to show
    /// what it is waiting for.
    @Published private(set) var networkOperationQueue: [String] = []
    @Published var message: String?
    @Published private(set) var meshStatus: ConcordMeshStatus?
    @Published private(set) var wireGuardNodes: [NetworkWireGuardNode] = []
    @Published private(set) var tailscaleExitNode: String = ""
    /// 不能写进当前配置而被过滤掉的 WireGuard 节点名 -> 原因（2B 接入后的过滤结果）。
    @Published private(set) var wireGuardUnavailableReasons: [String: String] = [:]

    // MARK: Private state

    private let injectedTunnel: NetworkTunnelControl?
    private var proxyOn = true
    private var wireguardOn = false
    private var tailscaleOn = false
    private var proxyConfigured = true
    private var tailscaleConfigured = false
    /// Available routes for display/planning (filtered by the current
    /// source config's injectable nodes).
    private var routes: [WireGuardRoute] = []
    /// All WireGuard node routes; this is what routing-switches.json stores.
    private var allRoutes: [WireGuardRoute] = []
    private var switchesReadFailed = false
    private var switchesCorrupt = false
    private var tailscaleSettings = TailnetSettings()
    private var vpnRunning = false
    private var operationTail: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var boundProfileStore: ProfileStore?
    private var boundCustomProfileStore = false
    private var profileBindRetryTask: Task<Void, Never>?
    /// 上一次自动刷新已经失败过的 Tailscale 子网集合；同一组不再自动重试。
    private var failedTailscaleSubnets: [String]?
    private var lastObservedTunnelRunning = false
    private var meshAutoRefreshInFlight = false
    private var meshRefreshInFlight = false
    /// Bumped whenever the device list is cleared (logout / account switch):
    /// an answer requested before that belongs to the old session.
    private var meshSession = 0
    private var cachedWireGuardSourceText: String?
    private var cachedWireGuardRequestedNames: [String] = []
    private var cachedWireGuardAnalysis: WireGuardInjection.Analysis?

#if DEBUG && targetEnvironment(simulator)
    private var isPreviewScene = false
    private var previewVpnRunning = false
    private var previewProxyConfigured = true
    private var previewTailscaleConfigured = true
#endif

    private struct Snapshot {
        var proxyOn: Bool
        var wireguardOn: Bool
        var tailscaleOn: Bool
        var proxyConfigured: Bool
        var tailscaleConfigured: Bool
        var routes: [WireGuardRoute]
        var allRoutes: [WireGuardRoute]
        var selectedRest: RestRoute
        var restNode: String?
        var tailscaleSettings: TailnetSettings
        var tailscaleExitNode: String
        var meshStatus: ConcordMeshStatus?
        var meshSession: Int
        var wireGuardNodes: [NetworkWireGuardNode]
        var wireGuardUnavailableReasons: [String: String]
        var wasVpnRunning: Bool
    }

    // MARK: Init

    init(tunnelControl: NetworkTunnelControl? = nil) {
        injectedTunnel = tunnelControl
        TunnelManager.shared.$status
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.vpnStatusDidChange() }
            }
            .store(in: &cancellables)

#if DEBUG && targetEnvironment(simulator)
        if let raw = UserDefaults.standard.string(forKey: "uiPreviewScene")?.lowercased(),
           let scene = PreviewScene(rawValue: raw) {
            loadPreview(scene)
            return
        }
#endif
        reloadFromDisk()
    }

    // MARK: Public interface

    /// 当前开关/路由的完整状态（界面读取用）。
    func state(for id: NetworkID) -> NetworkState {
        networks.first(where: { $0.id == id }) ?? NetworkState(
            id: id, isConfigured: false, isEnabled: false, isLive: false,
            claims: [], canTakeRest: false, unavailableReason: nil)
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, for id: NetworkID, client: ConcordClient) async -> NetworkSetEnabledResult {
        await enqueue(label: "切换 \(id.rawValue)") { [self] in
            await performSetEnabled(enabled, for: id, client: client)
        }
    }

    func selectRest(_ route: RestRoute, node: String? = nil, client: ConcordClient) async {
        let restores = restoreGeneration
        await enqueue(label: "切换其余流量") { [self] in
            guard restores == restoreGeneration else { return }
            await performSelectRest(route, node: node, client: client)
        }
    }

    /// 重新读取磁盘开关、mesh.json 与自定义 WireGuard 节点并重算。
    func refresh() {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            rebuildStates()
            return
        }
#endif
        reloadFromDisk()
    }

    /// VPN 连上后 / App 回到前台且已连接时的全局刷新：只在 Tailscale 启用、
    /// 实际连接时做，最多 3 次（每次间隔 2 秒），不是常驻轮询。
    func refreshMeshOnLifecycleEvent(client: ConcordClient) async {
        guard tailscaleOn else { return }
        guard client.mode == .live else { return }
        let control = tunnelControl(for: client)
        guard control.isRunning else { return }
        guard !meshAutoRefreshInFlight else { return }
        meshAutoRefreshInFlight = true
        defer { meshAutoRefreshInFlight = false }
        for attempt in 1...3 {
            await refreshMesh(client: client)
            if let mesh = meshStatus, !mesh.peers.isEmpty { return }
            if attempt < 3 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
    }

    /// 退出登录 / 换账号时立即清掉旧账号的设备与出口节点，不等下一次刷新。
    func clearMeshData() {
        meshSession += 1
        guard meshStatus != nil else { return }
        meshStatus = nil
        rebuildStates()
    }

    func refreshMesh(client: ConcordClient) async {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            rebuildStates()
            return
        }
#endif
        guard !meshRefreshInFlight else { return }
        meshRefreshInFlight = true
        defer { meshRefreshInFlight = false }
        // A refresh asked for while this one is in flight is dropped, so when
        // the list was cleared meanwhile, read the new session here instead.
        while true {
            let session = meshSession
            await refreshMeshOnce(client: client, session: session)
            if session == meshSession || Task.isCancelled { return }
        }
    }

    private func refreshMeshOnce(client: ConcordClient, session: Int) async {
        guard tailscaleOn else {
            if meshStatus != nil {
                meshStatus = nil
                rebuildStates()
            }
            return
        }
        guard client.mode == .live else { return }
        guard tunnelControl(for: client).isRunning else {
            if meshStatus != nil {
                meshStatus = nil
                rebuildStates()
            }
            return
        }
        do {
            let latest = (try await client.meshStatus()).clearingStaleSessionData()
            guard session == meshSession else { return }
            // A freshly connected node often reports Running with an empty
            // peer list before the netmap arrives. Only trust a Running
            // status that also carries a device list.
            guard latest.isLoggedInSession,
                  latest.own != nil, !latest.peers.isEmpty else {
                guard meshStatus != latest else { return }
                meshStatus = latest
                rebuildStates()
                return
            }
            let ownAddresses = latest.own?.addrs ?? []
            var extracted: [String] = []
            var seen = Set<String>()
            for peer in latest.peers {
                let peerAddresses = peer.addrs + ownAddresses
                for raw in peer.routes {
                    guard let cidr = NetworkRouting.normalizedTunnelCIDR(raw) else { continue }
                    if NetworkRouting.isHostRoute(cidr, matching: peerAddresses) { continue }
                    if seen.insert(cidr).inserted { extracted.append(cidr) }
                }
            }
            let newSorted = extracted.sorted()
            // Nothing changed: stay out of the queue. Queueing publishes the
            // waiting labels, which would redraw every page on each poll.
            if meshStatus == latest,
               Set(knownTailscaleSubnets().compactMap { NetworkRouting.normalizedTunnelCIDR($0) }) == Set(newSorted) {
                return
            }
            await enqueue(ifCancelledWhileWaiting: {}) { [self] in
                guard session == meshSession else { return }
                let oldKnown = knownTailscaleSubnets()
                let oldSet = Set(oldKnown.compactMap { NetworkRouting.normalizedTunnelCIDR($0) })
                let newSet = Set(newSorted)
                let additions = newSet.subtracting(oldSet)
                let knownChanged = oldSet != newSet
                if knownChanged { writeKnownTailscaleSubnets(newSorted) }
                let meshChanged = meshStatus != latest
                if meshChanged { meshStatus = latest }
                if knownChanged || meshChanged { rebuildStates() }
                guard !additions.isEmpty else { return }
                guard tailscaleOn, tailscaleSettings.acceptRoutes, anyNetworkEnabled else { return }
                let control = tunnelControl(for: client)
                guard control.isRunning else { return }
                // Compare against what the extension actually adopted at
                // startup (route-exclusions.json), not the previous local
                // record. Subnet removals only update the record for the
                // next launch and never trigger a reconnect.
                let desired = desiredTunnelSettings()
                let baseline = appliedTunnelSettings()
                    ?? desiredTunnelSettings(tailscaleOverride: oldKnown)
                guard desired.differs(fromApplied: baseline) else { return }
                guard failedTailscaleSubnets != newSorted else { return }
                await reconnectForRouteExclusionsLocked(previousKnown: oldKnown,
                                                        known: newSorted,
                                                        applied: baseline,
                                                        client: client)
            }
        } catch {
            guard session == meshSession else { return }
            message = "network.error.tailscaleStatus".l10n(zh: "读取 Tailscale 状态失败：%@", error.localizedDescription)
        }
    }

    // MARK: Legacy compatibility helpers (used by existing pages)

    var proxyEnabled: Bool { state(for: .proxy).isEnabled }
    var tailscaleEnabled: Bool { state(for: .tailscale).isEnabled }
    var wireguardEnabled: Bool { state(for: .wireguard).isEnabled }
    var wireGuardRouteCount: Int { NetworkRouting.usableWireGuardNodeNames(in: routes).count }
    var lastMessage: String? { message }

    /// 全关时手动启动 VPN：代理配好就打开代理，否则打开第一个配好的网络。
    func prepareForManualStart() {
        guard !(proxyOn || wireguardOn || tailscaleOn) else { return }
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            if previewProxyConfigured {
                proxyOn = true
                selectedRest = .network(.proxy)
            } else if previewTailscaleConfigured {
                tailscaleOn = true
            } else if !routes.isEmpty {
                wireguardOn = true
            }
            rebuildStates()
            return
        }
#endif
        guard reloadSwitchesIfReadFailed() else { return }
        proxyConfigured = Self.detectProxyConfigured()
        if proxyConfigured {
            proxyOn = true
            selectedRest = .network(.proxy)
        } else if tailscaleConfigured {
            tailscaleOn = true
        } else if !NetworkRouting.usableWireGuardNodeNames(in: routes).isEmpty {
            wireguardOn = true
        }
        persistSwitches()
        rebuildStates()
    }

    /// 旧页面在自定义代理增删改后调用：重算 WireGuard 节点与路由并写盘。
    func refreshWireGuardRoutes() {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            rebuildStates()
            return
        }
#endif
        refreshRoutesFromCustomProxies()
        persistSwitches()
        loadWireGuardNodes()
        rebuildStates()
    }

    /// 旧 Tailnet 页面保存配置后调用：重读设置并按需重启 VPN。
    /// `startIfStopped` defaults to false: saving settings while the VPN is
    /// off never starts it (only the home master switch / shortcuts /
    /// On-Demand / an explicit sign-in or start action may start it).
    func tailscaleConfigurationChanged(enabled: Bool, client: ConcordClient,
                                       startIfStopped: Bool = false) async {
        await enqueue(label: "Tailscale 登录/设置") { [self] in
#if DEBUG && targetEnvironment(simulator)
            if isPreviewScene {
                tailscaleOn = enabled
                rebuildStates()
                return
            }
#endif
            guard reloadSwitchesIfReadFailed() else { return }
            reloadTailnetFromDisk()
            persistSwitches()
            let control = tunnelControl(for: client)
            guard control.isLiveMode else {
                rebuildStates()
                return
            }
            let stopGeneration = control.userStopGeneration
            isApplying = true
            defer {
                isApplying = false
                rebuildStates()
            }
            guard control.isRunning else {
                guard startIfStopped, anyNetworkEnabled else { return }
                do {
                    try await control.start(since: stopGeneration)
                    message = nil
                } catch {
                    if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                        message = nil
                    } else {
                        message = NetworkStoreError.vpnStartFailed(error.localizedDescription).localizedDescription
                    }
                }
                return
            }
            await control.stopForReconnect(willRestart: anyNetworkEnabled)
            guard !control.isRunning else {
                message = "ts.error.vpnStopping".l10n(zh: "VPN 尚未停止，请稍后重试应用配置")
                return
            }
            guard control.userStopGeneration == stopGeneration else {
                message = nil
                return
            }
            if anyNetworkEnabled {
                do {
                    try await control.start(since: stopGeneration)
                    message = nil
                } catch {
                    if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                        message = nil
                    } else {
                        message = String(format: "network.vpn.restartFailed".l10n, error.localizedDescription)
                    }
                }
            } else {
                message = nil
            }
        }
    }

    // MARK: Routing plan

    /// 发给核心的规则与模式。与扩展保持一致：代理是否已配置只影响界面显示和可选状态，
    /// 不参与核心模式/规则判断（扩展读到的缺省值就是 true）。
    func routingPlan(baseRules: [String], proxyMode: String? = nil,
                     injectableNodeNames: Set<String>? = nil,
                     profilePath: String? = nil) -> NetworkRoutingPlan {
        let mode = proxyMode ?? Self.desiredProxyMode() ?? "rule"
        let selectedRoutes = injectableNodeNames.map {
            NetworkRouting.availableWireGuardRoutes(allRoutes, injectableNodeNames: $0)
        }
        var input = makeInput(baseRules: baseRules, proxyMode: mode,
                              forCore: true, routesOverride: selectedRoutes)
        if tailscaleOn {
            input.profileRules = NetworkRouting.profileRuleLines(
                path: profilePath, controlURL: input.tailscaleControlURL)
        }
        return NetworkRouting.plan(input)
    }

    /// 核心当前是否必须由独立网络接管模式（为 true 时外部状态不回写 mode）。
    var overridesCoreMode: Bool {
        routingPlan(baseRules: []).mode != nil
    }

    func effectiveCoreMode(desired: String) -> String {
        routingPlan(baseRules: [], proxyMode: desired).mode ?? desired
    }

    private func makeInput(baseRules: [String], proxyMode: String, forCore: Bool,
                           routesOverride: [WireGuardRoute]? = nil) -> NetworkRoutingInput {
        NetworkRoutingInput(
            proxyEnabled: proxyOn,
            proxyConfigured: forCore ? true : proxyConfigured,
            wireguardEnabled: wireguardOn,
            wireguardRoutes: routesOverride ?? routes,
            tailscaleEnabled: tailscaleOn,
            tailscaleExitNode: tailscaleExitNode,
            tailscaleControlURL: tailscaleSettings.controlURL,
            rest: selectedRest,
            restNode: restNode,
            proxyMode: proxyMode,
            baseRules: baseRules)
    }

    nonisolated static func savedGeneral() -> [String: Any]? {
        guard let file = ConfigStore.sharedFileURL(name: ConfigStore.generalSettingsFileName),
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func desiredProxyMode() -> String? { savedGeneral()?["mode"] as? String }

    // MARK: Toggle / rest mutations

    private func performSetEnabled(_ enabled: Bool, for id: NetworkID, client: ConcordClient) async -> NetworkSetEnabledResult {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            previewSetEnabled(enabled, for: id)
            return .success(warning: nil)
        }
#endif
        guard reloadSwitchesIfReadFailed() else { return .failure(message ?? "network.error.switchesReadFailed".l10n(zh: "读取路由开关失败")) }
        let snapshot = makeSnapshot()
        let settingsBefore = desiredTunnelSettings()
        var warning: String?
        var prepareWarnings: [String] = []
        var restartForMesh = false

        switch id {
        case .proxy:
            proxyOn = enabled
        case .wireguard:
            wireguardOn = enabled
            if enabled {
                guard let warnings = await prepareWireGuardWarnings(snapshot: snapshot) else {
                    return .failure(message ?? "network.error.prepareWireGuardFailed".l10n(zh: "准备 WireGuard 节点失败"))
                }
                prepareWarnings = warnings
            }
            refreshRoutesFromCustomProxies()
            if enabled && NetworkRouting.usableWireGuardNodeNames(in: routes).isEmpty {
                warning = "network.warning.noWireGuardNodes".l10n(zh: "还没有 WireGuard 节点：先在网络页添加 WireGuard")
            }
        case .tailscale:
            reloadTailnetFromDisk()
            var settings = tailscaleSettings
            settings.enable = enabled
            do {
                try settings.save()
            } catch {
                let failure = "network.error.saveTailscaleFailed".l10n(zh: "保存 Tailscale 设置失败：%@", error.localizedDescription)
                message = failure
                return .failure(failure)
            }
            tailscaleSettings = settings
            tailscaleOn = enabled
            tailscaleExitNode = settings.exitNode
            restartForMesh = true
        }

        if !prepareWarnings.isEmpty {
            let warningText = prepareWarnings.joined(separator: "；")
            warning = warning.map { $0 + "；" + warningText } ?? warningText
        }
        persistSwitches()
        let restartForNetworkSettings = desiredTunnelSettings()
            .differs(fromApplied: restartBaseline(before: settingsBefore, client: client))
        // Turning a single network on while the VPN is disconnected only
        // changes the saved setting; the home master switch / shortcuts /
        // On-Demand remain the explicit ways to start the VPN.
        return await applyMutation(snapshot: snapshot, client: client, successWarning: warning,
                                   restartForMesh: restartForMesh,
                                   restartForNetworkSettings: restartForNetworkSettings,
                                   startIfStopped: false)
    }

    private func performSelectRest(_ route: RestRoute, node: String?, client: ConcordClient) async {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            previewSelectRest(route, node: node)
            return
        }
#endif
        guard reloadSwitchesIfReadFailed() else { return }
        reloadTailnetFromDisk()
        let settingsBefore = desiredTunnelSettings()
        proxyConfigured = Self.detectProxyConfigured()
        let wgNodes = NetworkRouting.usableWireGuardNodeNames(in: routes)
        var chosenNode = restNode
        switch route {
        case .direct:
            break
        case .network(.proxy):
            guard proxyConfigured else {
                message = "network.error.proxyNotConfigured".l10n(zh: "代理还没有配置，先添加订阅或节点")
                return
            }
        case .network(.tailscale):
            guard tailscaleConfigured else {
                message = "network.error.tailscaleNotConfigured".l10n(zh: "Tailscale 还没有配置")
                return
            }
            guard !tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                message = "network.error.tailscaleNoExitNode".l10n(zh: "Tailscale 还没有出口节点，请先在 Tailscale 页选择出口节点")
                return
            }
        case .network(.wireguard):
            guard !wgNodes.isEmpty else {
                if let reason = wireGuardUnavailableReasons.values.sorted().first {
                    message = "network.error.wireGuardUnavailable".l10n(zh: "WireGuard 节点不可用：%@", reason)
                } else {
                    message = "network.error.wireGuardNotConfigured".l10n(zh: "WireGuard 还没有配置")
                }
                return
            }
            if let requested = node?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
                guard let match = wgNodes.first(where: { $0 == requested }) else {
                    if let reason = wireGuardUnavailableReasons[requested] {
                        message = "network.error.wireGuardUnavailable".l10n(zh: "WireGuard 节点不可用：%@", reason)
                    } else {
                        message = "network.error.wireGuardMissing".l10n(zh: "WireGuard 节点不存在：%@", requested)
                    }
                    return
                }
                chosenNode = match
            } else if let current = chosenNode, wgNodes.contains(current) {
                // keep current selection
            } else {
                chosenNode = wgNodes.first
            }
        }

        let snapshot = makeSnapshot()
        var restartForMesh = false
        var prepareWarnings: [String] = []
        if let id = route.networkID, !isEnabledInMemory(id) {
            switch id {
            case .proxy:
                proxyOn = true
            case .wireguard:
                wireguardOn = true
                guard let warnings = await prepareWireGuardWarnings(snapshot: snapshot) else { return }
                prepareWarnings = warnings
                refreshRoutesFromCustomProxies()
            case .tailscale:
                var settings = tailscaleSettings
                settings.enable = true
                do {
                    try settings.save()
                } catch {
                    message = "network.error.saveTailscaleFailed".l10n(zh: "保存 Tailscale 设置失败：%@", error.localizedDescription)
                    return
                }
                tailscaleSettings = settings
                tailscaleOn = true
                tailscaleExitNode = settings.exitNode
                restartForMesh = true
            }
        }

        selectedRest = route
        if route == .network(.wireguard) {
            restNode = chosenNode
        }
        persistSwitches()
        let restartForNetworkSettings = desiredTunnelSettings()
            .differs(fromApplied: restartBaseline(before: settingsBefore, client: client))
        _ = await applyMutation(snapshot: snapshot, client: client,
                                successWarning: prepareWarnings.isEmpty ? nil : prepareWarnings.joined(separator: "；"),
                                restartForMesh: restartForMesh,
                                restartForNetworkSettings: restartForNetworkSettings,
                                startIfStopped: false)
    }

    private func isEnabledInMemory(_ id: NetworkID) -> Bool {
        switch id {
        case .proxy: return proxyOn
        case .wireguard: return wireguardOn
        case .tailscale: return tailscaleOn
        }
    }

    private var anyNetworkEnabled: Bool {
        proxyOn || wireguardOn || tailscaleOn
    }

    // MARK: Apply / rollback

    /// Runs `operation` after every earlier network operation has finished.
    ///
    /// The operation runs in its own task and never sees the caller's
    /// cancellation: a page that goes away must not break a stop -> start in
    /// half. `ifCancelledWhileWaiting` lets a caller give up its turn, which
    /// is only possible before the operation has started.
    @discardableResult
    private func enqueue<T>(label: String = "网络操作",
                            ifCancelledWhileWaiting: (@MainActor () -> T)? = nil,
                            _ operation: @escaping @MainActor () async -> T) async -> T {
        if let current = NetworkQueueContext.token, current == runningToken {
            // Queued from inside the running operation: waiting for our own
            // turn would never end.
            Self.onReentrantOperation("\(label) queued inside a running network operation")
            return await operation()
        }
        let previous = operationTail
        let token = UUID()
        let turn = NetworkQueueTurn()
        queueTokens.append((token, label))
        networkOperationQueue = queueTokens.map(\.1)
        let task = Task { @MainActor () -> T in
            await previous?.value
            if !turn.begin(), let ifCancelledWhileWaiting { return ifCancelledWhileWaiting() }
            runningToken = token
            defer { runningToken = nil }
            return await NetworkQueueContext.$token.withValue(token) {
                await operation()
            }
        }
        operationTail = Task { @MainActor in
            _ = await task.value
            queueTokens.removeAll { $0.0 == token }
            networkOperationQueue = queueTokens.map(\.1)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            turn.cancel()
        }
    }

    /// Reports an operation that was queued from inside another one. Debug
    /// builds stop here; release builds run it directly instead of hanging.
    static var onReentrantOperation: (String) -> Void = { assertionFailure($0) }

    private var runningToken: UUID?

    /// Runs a VPN stop/start that belongs to another flow (Tailscale login)
    /// in turn with the network switches. Never wait for the user in here.
    func runExclusive(label: String, _ operation: @escaping @MainActor () async throws -> Void) async throws {
        let result: Result<Void, Error> = await enqueue(label: label) {
            do {
                try await operation()
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try result.get()
    }

    private var queueTokens: [(UUID, String)] = []

    @discardableResult
    private func applyMutation(snapshot: Snapshot, client: ConcordClient, successWarning: String?,
                               restartForMesh: Bool, restartForNetworkSettings: Bool = false,
                               startIfStopped: Bool, rollbackOnFailure: Bool = true) async -> NetworkSetEnabledResult {
        isApplying = true
        let control = tunnelControl(for: client)
        if control.isLiveMode { _ = await control.ensureStatusKnown() }
        let stopGeneration = control.userStopGeneration
        if control.isTransitioning { await control.waitUntilStable() }
        do {
            let restarted = try await applyCoreChange(control: control, restartForMesh: restartForMesh,
                                                      restartForNetworkSettings: restartForNetworkSettings,
                                                      startIfStopped: startIfStopped)
            if restarted, control.isRunning { writeAppliedTunnelSettings(desiredTunnelSettings()) }
            failedTailscaleSubnets = nil
            message = successWarning
            isApplying = false
            loadWireGuardNodes()
            rebuildStates()
            return .success(warning: successWarning)
        } catch {
            let original = error.localizedDescription
            if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                // Only a real cancellation (user stop) keeps the new setting
                // without an error. A real failure below must still roll back.
                failedTailscaleSubnets = nil
                message = successWarning
                isApplying = false
                loadWireGuardNodes()
                rebuildStates()
                return .success(warning: successWarning)
            }
            if !rollbackOnFailure {
                failedTailscaleSubnets = nil
                message = original
                isApplying = false
                loadWireGuardNodes()
                rebuildStates()
                return .failure(original)
            }
            let mayRestart = control.mayRestart(since: stopGeneration)
            restore(snapshot)
            var rollbackError: String?
            var rollbackCancelled = false
            if control.isLiveMode {
                do {
                    if snapshot.wasVpnRunning {
                        if control.isRunning {
                            try await control.applyConfig()
                            try await control.patchMode(effectiveCoreMode(desired: Self.desiredProxyMode() ?? "rule"))
                        } else if mayRestart {
                            // Never start the VPN again for a rollback after
                            // the user already disconnected.
                            try await control.start(since: stopGeneration)
                        }
                    }
                } catch {
                    if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                        rollbackCancelled = true
                    } else {
                        rollbackError = error.localizedDescription
                    }
                }
            }
            loadWireGuardNodes()
            rebuildStates()
            isApplying = false
            if rollbackCancelled {
                let combined = String(format: "network.rollbackDidNotApply".l10n, original)
                message = combined
                return .failure(combined)
            }
            if let rollbackError {
                let combined = String(format: "network.rollbackWithReason".l10n, original, rollbackError)
                message = combined
                return .failure(combined)
            } else {
                message = original
                return .failure(original)
            }
        }
    }

    /// Returns true when the tunnel was actually (re)started, i.e. the
    /// extension will read tunnel settings on boot. Hot applies return false.
    private func applyCoreChange(control: NetworkTunnelControl, restartForMesh: Bool,
                                 restartForNetworkSettings: Bool = false,
                                 startIfStopped: Bool) async throws -> Bool {
        guard control.isLiveMode else { return false }
        let running = control.isRunning
        let entryGeneration = control.userStopGeneration
        if restartForMesh || restartForNetworkSettings {
            if running {
                let stopGeneration = control.userStopGeneration
                await control.stopForReconnect(willRestart: anyNetworkEnabled)
                guard !control.isRunning else {
                    throw NetworkStoreError.vpnStopFailed("ts.error.vpnStopping".l10n(zh: "VPN 尚未停止，请稍后重试应用配置"))
                }
                guard control.userStopGeneration == stopGeneration else { return false }
                if anyNetworkEnabled {
                    do {
                        try await control.start(since: stopGeneration)
                    } catch {
                        if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                            throw NetworkTunnelControlError.startCancelled
                        }
                        throw NetworkStoreError.vpnStartFailed(error.localizedDescription)
                    }
                    return true
                }
            } else if startIfStopped && anyNetworkEnabled {
                do {
                    try await control.start(since: entryGeneration)
                } catch {
                    if isUserStopCancellation(error, control: control, generation: entryGeneration) {
                        throw NetworkTunnelControlError.startCancelled
                    }
                    throw NetworkStoreError.vpnStartFailed(error.localizedDescription)
                }
                return true
            }
            return false
        }
        if !anyNetworkEnabled {
            if running {
                await control.stopForReconnect(willRestart: false)
                guard !control.isRunning else {
                    throw NetworkStoreError.vpnStopFailed("ts.error.vpnStopping".l10n(zh: "VPN 尚未停止，请稍后重试应用配置"))
                }
            }
            return false
        }
        if running {
            let hotGeneration = control.userStopGeneration
            do {
                try await control.applyConfig()
                let desired = Self.desiredProxyMode() ?? "rule"
                try await control.patchMode(effectiveCoreMode(desired: desired))
            } catch {
                if control.userStopGeneration != hotGeneration,
                   control.isTunnelUnavailable(error) {
                    throw NetworkTunnelControlError.userStopCancelled
                }
                throw NetworkStoreError.applyFailed(error.localizedDescription)
            }
        } else if startIfStopped {
            let startGeneration = control.userStopGeneration
            do {
                try await control.start(since: startGeneration)
            } catch {
                if isUserStopCancellation(error, control: control, generation: startGeneration) {
                    throw NetworkTunnelControlError.startCancelled
                }
                throw NetworkStoreError.vpnStartFailed(error.localizedDescription)
            }
            return true
        }
        return false
    }

    // MARK: Route-exclusion settings (network settings are read only at tunnel start)

    private func tunnelSettingsFile() -> (bypassPrivate: Bool, userExcluded: [String], ipv6: Bool) {
        guard let file = ConfigStore.sharedFileURL(name: "tunnel.json"),
              let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (true, [], false)
        }
        let bypass = json["bypass-private-route"] as? Bool ?? true
        let user = (json["route-exclude-address"] as? [String]) ?? []
        let ipv6 = json["ipv6"] as? Bool ?? false
        return (bypass, user, ipv6)
    }

    private func knownTailscaleSubnets() -> [String] {
        guard let file = ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName) else { return [] }
        return NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: file))
    }

    private func writeKnownTailscaleSubnets(_ subnets: [String]) {
        guard let file = ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName),
              let data = NetworkRouting.encodeCIDRList(subnets) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// The network settings the extension actually adopted when it last
    /// started (written at startup and after a successful reconnect).
    /// 改动前的比较基线：VPN 正在运行时以扩展启动/重连时写入的实际生效记录
    /// 为准；记录不存在才退回改动前的期望值。旧记录缺 IPv6 项时沿用“未知”规则。
    private func restartBaseline(before: NetworkRouting.AppliedTunnelSettings,
                                 client: ConcordClient) -> NetworkRouting.AppliedTunnelSettings {
        guard tunnelControl(for: client).isRunning else { return before }
        return appliedTunnelSettings() ?? before
    }

    private func appliedTunnelSettings() -> NetworkRouting.AppliedTunnelSettings? {
        guard let file = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName) else { return nil }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return NetworkRouting.AppliedTunnelSettings.decode(data)
    }

    private func writeAppliedTunnelSettings(_ settings: NetworkRouting.AppliedTunnelSettings) {
        guard let file = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName),
              let data = settings.encode() else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Exclusion count if WireGuard were enabled with the current node set,
    /// used to validate a WireGuard save before it is applied/saved.
    func validationRouteExclusionCount() -> Int {
        let settings = tunnelSettingsFile()
        let wgCIDRs = NetworkRouting.claimCIDRs(in: routes)
        let tsCIDRs = tailscaleOn && tailscaleSettings.acceptRoutes ? knownTailscaleSubnets() : []
        return NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: settings.bypassPrivate,
            userExcluded: settings.userExcluded,
            wireGuardCIDRs: wgCIDRs,
            tailscaleCIDRs: tsCIDRs).cidrs.count
    }

    /// What the extension would compute for the current switches right now.
    func desiredRouteExclusions(tailscaleOverride: [String]? = nil) -> [String] {
        let settings = tunnelSettingsFile()
        let wgCIDRs = wireguardOn ? NetworkRouting.claimCIDRs(in: routes) : []
        let tsCIDRs: [String]
        if tailscaleOn && tailscaleSettings.acceptRoutes {
            tsCIDRs = tailscaleOverride ?? knownTailscaleSubnets()
        } else {
            tsCIDRs = []
        }
        return NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: settings.bypassPrivate,
            userExcluded: settings.userExcluded,
            wireGuardCIDRs: wgCIDRs,
            tailscaleCIDRs: tsCIDRs,
            rest: plannedRest()).cidrs
    }

    /// Where the rest of the traffic goes with the current switches.
    private func plannedRest() -> RestRoute {
        let mode = Self.desiredProxyMode() ?? "rule"
        return NetworkRouting.plan(makeInput(baseRules: [], proxyMode: mode, forCore: false)).effectiveRest
    }

    /// 当前开关/规则下，隧道下一次启动时会生效的全部网络设置。
    func desiredTunnelSettings(tailscaleOverride: [String]? = nil) -> NetworkRouting.AppliedTunnelSettings {
        let exclusions = desiredRouteExclusions(tailscaleOverride: tailscaleOverride)
        let rest = plannedRest()
        let ipv6 = tunnelSettingsFile().ipv6
        let capture = ipv6 || NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: rest)
        return NetworkRouting.AppliedTunnelSettings(exclusions: exclusions, captureIPv6: capture)
    }

    /// Background apply of a saved WireGuard node. Runs through the same
    /// serial queue as user switches and reports when it actually starts
    /// (after earlier operations drain). When the core rejects the config,
    /// the WireGuard switch goes back to what it was when this operation
    /// started, so a node added earlier keeps working. The saved node itself
    /// is never removed here.
    @discardableResult
    func applyWireGuardSave(nodeName: String,
                            enableAfterSave: Bool,
                            selectRest: Bool,
                            profileStore: ProfileStore,
                            client: ConcordClient,
                            onStart: @escaping @MainActor () -> Void = {}) async -> WireGuardApplyResult {
        let restores = restoreGeneration
        return await enqueue(label: enableAfterSave ? "启用 WireGuard「\(nodeName)」" : "应用 WireGuard「\(nodeName)」",
                      ifCancelledWhileWaiting: { .failure("wg.apply.timeout".l10n) }) { [self] in
            guard restores == restoreGeneration else {
                return .failure("backup.restoredMeanwhile".l10n(zh: "刚刚恢复了备份，这次修改没有保存"))
            }
            onStart()
            var warnings: [String] = []
            let control = tunnelControl(for: client)
            if control.isLiveMode {
                guard await control.ensureStatusKnown() else {
                    return .failure("tunnel.error.statusUnknown".l10n)
                }
            }
            let wasRunning = control.isRunning
            if enableAfterSave {
                // performSetEnabled restores the switch itself on failure.
                switch await performSetEnabled(true, for: .wireguard, client: client) {
                case .failure(let reason):
                    return .failure(reason)
                case .success(let warning):
                    if let warning, !warning.isEmpty { warnings.append(warning) }
                }
            } else {
                let settingsBefore = desiredTunnelSettings()
                let wireGuardWasOn = wireguardOn
                switch await profileStore.prepareWireGuardNodes(applyConfig: true) {
                case .failure(let message):
                    return .failure(message)
                case .success(let preparedWarnings):
                    warnings.append(contentsOf: preparedWarnings)
                }
                if wireGuardWasOn, wasRunning,
                   let error = await reconcileRouteExclusionsLocked(previous: settingsBefore, client: client) {
                    warnings.append(String(format: "wg.apply.networkSettingsFailed".l10n, error))
                }
            }
            if selectRest {
                await performSelectRest(.network(.wireguard), node: nodeName, client: client)
                if selectedRest != .network(.wireguard) || restNode != nodeName {
                    let reason = message?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .failure(String(format: "wg.apply.restFailed".l10n, reason?.isEmpty == false ? reason! : "network.error.restSwitchFailed".l10n(zh: "无法切换其余流量")))
                }
                message = nil
            }
            if enableAfterSave && (!wasRunning || !control.isLiveMode) {
                warnings.append("wg.apply.connectLater".l10n)
            }
            return .success(warnings: warnings)
        }
    }

    /// Restores a backup in turn with the network operations: earlier ones have
    /// finished (or rolled back) before `change` runs, later ones see the new
    /// data. A running VPN is reconnected once afterwards, because network
    /// settings, subscription and Tailscale are all read at its start.
    /// `change` runs inside the queue: it must not call anything that queues.
    /// Returns a message when the data is restored but the VPN is not.
    func restoreExclusively(client: ConcordClient?,
                            _ change: @escaping @MainActor () async throws -> Void) async throws -> String? {
        var note: String?
        try await runExclusive(label: "network.queue.restore".l10n(zh: "恢复备份")) { [self] in
            let control = client.map { tunnelControl(for: $0) }
            if let control, control.isLiveMode {
                _ = await control.ensureStatusKnown()
                if control.isTransitioning { await control.waitUntilStable() }
            }
            // Counted from here: a disconnect during the restore wins.
            let generation = control?.userStopGeneration ?? 0
            try await change()
            restoreGeneration += 1
            failedTailscaleSubnets = nil
            message = nil
            guard let control, control.isLiveMode else { return }
            if control.isTransitioning { await control.waitUntilStable() }
            guard control.isRunning, control.userStopGeneration == generation else { return }
            isApplying = true
            defer { isApplying = false; rebuildStates() }
            do {
                let restarted = try await applyCoreChange(control: control, restartForMesh: true, startIfStopped: false)
                if restarted, control.isRunning { writeAppliedTunnelSettings(desiredTunnelSettings()) }
            } catch {
                guard !isUserStopCancellation(error, control: control, generation: generation) else { return }
                note = "network.restore.reconnectFailed".l10n(zh: "数据已恢复，但 VPN 没有重新连上（%@），请手动连接", error.localizedDescription)
            }
        }
        return note
    }

    /// Goes up with every restore. A job queued with the old data in mind
    /// must not change the restored data.
    private var restoreGeneration = 0

    /// Called after node edits changed the route table while connected:
    /// serialized through the same queue as user switches so snapshots and
    /// rollbacks can never overwrite a concurrent user change.
    @discardableResult
    func reconcileRouteExclusions(previous: NetworkRouting.AppliedTunnelSettings, client: ConcordClient) async -> String? {
        await enqueue { [self] in
            await reconcileRouteExclusionsLocked(previous: previous, client: client)
        }
    }

    /// Must only be called from inside the store's serial queue.
    private func reconcileRouteExclusionsLocked(previous: NetworkRouting.AppliedTunnelSettings,
                                                client: ConcordClient) async -> String? {
        guard client.mode == .live else { return nil }
        let control = tunnelControl(for: client)
        let baseline = appliedTunnelSettings() ?? previous
        let desired = desiredTunnelSettings()
        guard control.isRunning,
              desired.differs(fromApplied: baseline) else { return nil }
        let snapshot = makeSnapshot()
        let appliedBefore = appliedTunnelSettings()
        let stopGeneration = control.userStopGeneration
        isApplying = true
        if control.isTransitioning { await control.waitUntilStable() }
        do {
            let restarted = try await applyCoreChange(control: control, restartForMesh: false,
                                                      restartForNetworkSettings: true, startIfStopped: false)
            if restarted { writeAppliedTunnelSettings(desiredTunnelSettings()) }
            failedTailscaleSubnets = nil
            isApplying = false
            rebuildStates()
            return nil
        } catch {
            let original = error.localizedDescription
            if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                isApplying = false
                rebuildStates()
                message = nil
                return nil
            }
            let mayRestart = control.mayRestart(since: stopGeneration)
            restore(snapshot)
            if let appliedBefore { writeAppliedTunnelSettings(appliedBefore) }
            var rollbackError: String?
            var rollbackCancelled = false
            do {
                if control.isRunning {
                    try await control.applyConfig()
                } else if mayRestart {
                    try await control.start(since: stopGeneration)
                }
            } catch {
                if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                    rollbackCancelled = true
                } else {
                    rollbackError = error.localizedDescription
                }
            }
            isApplying = false
            rebuildStates()
            if rollbackCancelled {
                let combined = String(format: "network.rollbackDidNotApply".l10n, original)
                message = combined
                return combined
            }
            if let rollbackError {
                let combined = String(format: "network.rollbackWithReason".l10n, original, rollbackError)
                message = combined
                return combined
            }
            message = original
            return original
        }
    }

    /// Must only be called from inside the store's serial queue.
    private func reconnectForRouteExclusionsLocked(previousKnown: [String], known: [String],
                                                   applied: NetworkRouting.AppliedTunnelSettings, client: ConcordClient) async {
        let control = tunnelControl(for: client)
        guard control.isRunning else { return }
        let snapshot = makeSnapshot()
        let stopGeneration = control.userStopGeneration
        isApplying = true
        if control.isTransitioning { await control.waitUntilStable() }
        guard control.userStopGeneration == stopGeneration else {
            isApplying = false
            rebuildStates()
            message = nil
            return
        }
        do {
            let restarted = try await applyCoreChange(control: control, restartForMesh: false,
                                                      restartForNetworkSettings: true, startIfStopped: false)
            if restarted { writeAppliedTunnelSettings(desiredTunnelSettings()) }
            failedTailscaleSubnets = nil
            isApplying = false
            rebuildStates()
            message = nil
        } catch {
            let original = error.localizedDescription
            if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                failedTailscaleSubnets = nil
                isApplying = false
                rebuildStates()
                message = nil
                return
            }
            let mayRestart = control.mayRestart(since: stopGeneration)
            failedTailscaleSubnets = known
            writeKnownTailscaleSubnets(previousKnown)
            restore(snapshot)
            var rollbackError: String?
            var rollbackCancelled = false
            do {
                if control.isRunning {
                    try await control.applyConfig()
                } else if mayRestart {
                    try await control.start(since: stopGeneration)
                }
            } catch {
                if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                    rollbackCancelled = true
                } else {
                    rollbackError = error.localizedDescription
                }
            }
            isApplying = false
            rebuildStates()
            if rollbackCancelled {
                message = String(format: "network.rollbackDidNotApply".l10n, original)
            } else if let rollbackError {
                message = String(format: "network.tailscale.reconnectFailedWithRollback".l10n, original, rollbackError)
            } else {
                message = String(format: "network.tailscale.reconnectFailed".l10n, original)
            }
        }
    }

    /// A user stop wins only when the error itself says the extension/tunnel
    /// was exiting (no reply / not running), not when the core rejected the
    /// config (e.g. validation): the latter stays a real failure even if the
    /// user disconnected at the same time.
    private func isUserStopCancellation(_ error: Error, control: NetworkTunnelControl,
                                        generation: Int) -> Bool {
        if control.isStartCancellation(error) { return true }
        return control.userStopGeneration != generation && control.isTunnelUnavailable(error)
    }

    private func tunnelControl(for client: ConcordClient) -> NetworkTunnelControl {
        if let injectedTunnel { return injectedTunnel }
        return LiveNetworkTunnelControl(client: client)
    }

    private var currentTunnelRunning: Bool {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { return previewVpnRunning }
#endif
        return injectedTunnel?.isRunning ?? TunnelManager.shared.isRunning
    }

    private func makeSnapshot() -> Snapshot {
        Snapshot(
            proxyOn: proxyOn, wireguardOn: wireguardOn, tailscaleOn: tailscaleOn,
            proxyConfigured: proxyConfigured, tailscaleConfigured: tailscaleConfigured,
            routes: routes, allRoutes: allRoutes, selectedRest: selectedRest, restNode: restNode,
            tailscaleSettings: tailscaleSettings, tailscaleExitNode: tailscaleExitNode,
            meshStatus: meshStatus, meshSession: meshSession, wireGuardNodes: wireGuardNodes,
            wireGuardUnavailableReasons: wireGuardUnavailableReasons,
            wasVpnRunning: currentTunnelRunning)
    }

    private func restore(_ snapshot: Snapshot) {
        proxyOn = snapshot.proxyOn
        wireguardOn = snapshot.wireguardOn
        tailscaleOn = snapshot.tailscaleOn
        proxyConfigured = snapshot.proxyConfigured
        tailscaleConfigured = snapshot.tailscaleConfigured
        routes = snapshot.routes
        allRoutes = snapshot.allRoutes
        selectedRest = snapshot.selectedRest
        restNode = snapshot.restNode
        // Never bring back devices of a session that was cleared meanwhile.
        if snapshot.meshSession == meshSession { meshStatus = snapshot.meshStatus }
        wireGuardNodes = snapshot.wireGuardNodes
        wireGuardUnavailableReasons = snapshot.wireGuardUnavailableReasons
        if snapshot.tailscaleSettings.enable != tailscaleSettings.enable
            || snapshot.tailscaleSettings.exitNode != tailscaleSettings.exitNode
            || snapshot.tailscaleSettings.authKey != tailscaleSettings.authKey
            || snapshot.tailscaleSettings.controlURL != tailscaleSettings.controlURL
            || snapshot.tailscaleSettings.allowLAN != tailscaleSettings.allowLAN
            || snapshot.tailscaleSettings.acceptRoutes != tailscaleSettings.acceptRoutes
            || snapshot.tailscaleSettings.ephemeral != tailscaleSettings.ephemeral
            || snapshot.tailscaleSettings.hostname != tailscaleSettings.hostname
            || snapshot.tailscaleSettings.dialerProxy != tailscaleSettings.dialerProxy {
            tailscaleSettings = snapshot.tailscaleSettings
            try? tailscaleSettings.save()
        }
        tailscaleExitNode = snapshot.tailscaleExitNode
        persistSwitches()
    }

    // MARK: WireGuard nodes / routes

    private func prepareWireGuardWarnings(snapshot: Snapshot) async -> [String]? {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { return [] }
#endif
        guard let store = AppCore.profileStore else { return [] }
        switch await store.prepareWireGuardNodes(applyConfig: false) {
        case .failure(let error):
            restore(snapshot)
            message = error
            return nil
        case .success(let warnings):
            return warnings
        }
    }

    static func computeRoutes(from store: CustomProxyStore = CustomProxyStore()) -> [WireGuardRoute] {
        var out: [WireGuardRoute] = []
        var seenNames = Set<String>()
        func normalize(_ ips: [String]) -> [String] {
            var unique: [String] = []
            for raw in ips {
                let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ip.isEmpty else { continue }
                let normalized: String
                if ip.contains("/") {
                    normalized = ip
                } else if ip.contains(":") {
                    normalized = "\(ip)/128"
                } else {
                    normalized = "\(ip)/32"
                }
                if !unique.contains(normalized) { unique.append(normalized) }
            }
            return unique
        }
        for proxy in store.proxies where proxy.type == "wireguard" && !proxy.name.isEmpty {
            var ips = proxy.wgAllowedIps
            for peer in proxy.wireGuardExtraPeers {
                for ip in peer.allowedIps where !ips.contains(ip) { ips.append(ip) }
            }
            var normalized = normalize(ips)
            if normalized.isEmpty {
                if !proxy.wgIp.isEmpty { normalized.append("0.0.0.0/0") }
                if !proxy.wgIpv6.isEmpty { normalized.append("::/0") }
            }
            guard !normalized.isEmpty, seenNames.insert(proxy.name).inserted else { continue }
            // Claims always come from the node itself (wgClaims or its
            // non-default AllowedIPs), never inherited by name from an
            // older route, so renames and range edits take effect.
            out.append(WireGuardRoute(name: proxy.name, allowedIPs: normalized,
                                      claims: proxy.effectiveWireGuardClaims))
        }
        for raw in store.rawProxies {
            guard case .object(let dict) = raw,
                  dict["type"]?.stringValue == "wireguard",
                  let name = dict["name"]?.stringValue, !name.isEmpty,
                  seenNames.insert(name).inserted else { continue }
            var ips: [String] = []
            if let arr = dict["allowed-ips"]?.arrayValue {
                ips.append(contentsOf: arr.compactMap { $0.stringValue })
            }
            if let peers = dict["peers"]?.arrayValue {
                for peer in peers {
                    if let arr = peer.objectValue?["allowed-ips"]?.arrayValue {
                        ips.append(contentsOf: arr.compactMap { $0.stringValue })
                    }
                }
            }
            var normalized = normalize(ips)
            if normalized.isEmpty {
                if dict["ip"]?.stringValue?.isEmpty == false { normalized.append("0.0.0.0/0") }
                if dict["ipv6"]?.stringValue?.isEmpty == false { normalized.append("::/0") }
            }
            guard !normalized.isEmpty else { continue }
            var claims: [String]? = nil
            if let arr = dict["claims"]?.arrayValue {
                claims = arr.compactMap { $0.stringValue }
            }
            out.append(WireGuardRoute(name: name, allowedIPs: normalized, claims: claims))
        }
        return out
    }

    /// Recompute the full route table from the local WireGuard nodes
    /// and, for display only, filter it by what the current source
    /// config can actually inject. routing-switches.json keeps all
    /// routes; apply-time paths repeat the restriction from their own
    /// single source analysis.
    private func refreshRoutesFromCustomProxies() {
        let store = CustomProxyStore()
        let computed = Self.computeRoutes(from: store)
        allRoutes = computed
        let source = AppCore.profileStore?.activeConfigSourceText() ?? MinimalConfig.yaml
        let selection = CustomProxyStore.usableWireGuardNodes(in: store)
        let analysis: WireGuardInjection.Analysis
        if let cached = cachedWireGuardAnalysis,
           cachedWireGuardSourceText == source,
           cachedWireGuardRequestedNames == selection.names {
            analysis = cached
        } else {
            let fresh = WireGuardInjection.analyze(sourceText: source,
                                                   requestedNames: selection.names)
            cachedWireGuardSourceText = source
            cachedWireGuardRequestedNames = selection.names
            cachedWireGuardAnalysis = fresh
            analysis = fresh
        }
        let allowed = analysis.injectableNames
        let validNames = Set(selection.names)
        var reasons: [String: String] = [:]
        for route in computed where !allowed.contains(route.name) {
            if !validNames.contains(route.name) {
                reasons[route.name] = selection.warnings.first(where: {
                    $0.contains("「\(route.name)」")
                }) ?? "network.reason.invalidNode".l10n(zh: "节点配置无效，已跳过")
            } else if analysis.builtinConflicts.contains(route.name) {
                reasons[route.name] = "network.reason.builtinConflict".l10n(zh: "与内建出站重名，请换一个名字")
            } else if analysis.groupConflicts.contains(route.name) {
                reasons[route.name] = "network.reason.groupConflict".l10n(zh: "与代理组重名，请重命名其中一个")
            } else if analysis.subscriptionConflicts.contains(route.name) {
                reasons[route.name] = "network.reason.subscriptionConflict".l10n(zh: "与订阅节点重名，请重命名其中一个")
            } else if analysis.degraded {
                reasons[route.name] = analysis.degradedNotes.first
                    ?? "network.reason.unparseable".l10n(zh: "当前配置无法解析，无法确认能否注入")
            } else {
                reasons[route.name] = "network.reason.cannotWrite".l10n(zh: "无法写入当前配置")
            }
        }
        routes = computed.filter { allowed.contains($0.name) }
        wireGuardUnavailableReasons = reasons
    }

    private func loadWireGuardNodes() {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { return }
#endif
        let store = CustomProxyStore()
        var endpointByName: [String: String] = [:]
        for proxy in store.proxies where proxy.type == "wireguard" {
            endpointByName[proxy.name] = proxy.server.isEmpty ? "\(proxy.port)" : "\(proxy.server):\(proxy.port)"
        }
        for raw in store.rawProxies {
            guard case .object(let dict) = raw,
                  dict["type"]?.stringValue == "wireguard",
                  let name = dict["name"]?.stringValue, !name.isEmpty else { continue }
            let server = dict["server"]?.stringValue ?? ""
            let port: String = {
                if case .int(let value)? = dict["port"] { return String(value) }
                if case .double(let value)? = dict["port"] { return String(Int(value)) }
                return ""
            }()
            if !server.isEmpty { endpointByName[name] = port.isEmpty ? server : "\(server):\(port)" }
        }
        wireGuardNodes = NetworkRouting.usableWireGuardNodeNames(in: allRoutes).map { name in
            let route = allRoutes.first(where: { $0.name == name })
            return NetworkWireGuardNode(
                name: name,
                endpoint: endpointByName[name] ?? "",
                allowedIPs: route?.allowedIPs ?? [],
                claims: NetworkRouting.claimCIDRs(in: route.map { [$0] } ?? []))
        }
    }

    // MARK: Disk state

    private func reloadFromDisk() {
        switchesReadFailed = false
        switchesCorrupt = false
        var decoded: RoutingSwitches?
        var loadMessage: String?
        let file = ConfigStore.sharedFileURL(name: Self.fileName)
        if let file, FileManager.default.fileExists(atPath: file.path) {
            do {
                let data = try Data(contentsOf: file)
                switch NetworkRouting.parseSwitches(from: data) {
                case .success(let value):
                    decoded = value
                case .failure(let error):
                    switchesCorrupt = true
                    loadMessage = "network.error.parseSwitchesFailed".l10n(zh: "路由开关文件无法解析，未覆盖原文件：%@", error.localizedDescription)
                }
            } catch {
                switchesReadFailed = true
                loadMessage = "network.error.readSwitchesFailed".l10n(zh: "读取路由开关文件失败，未覆盖原文件：%@", error.localizedDescription)
            }
        } else {
            decoded = RoutingSwitches()
        }
        if let decoded {
            proxyOn = decoded.proxyEnabled
            wireguardOn = decoded.wireguardEnabled
            selectedRest = decoded.rest
            restNode = decoded.restNode
            allRoutes = decoded.wireguardRoutes
        }
        // Tailscale settings and WireGuard node info are read even when
        // routing-switches.json is temporarily unreadable or corrupt.
        tailscaleSettings = TailnetSettings.load()
        tailscaleOn = tailscaleSettings.enable
        tailscaleExitNode = tailscaleSettings.exitNode
        tailscaleConfigured = Self.detectTailscaleConfigured(settings: tailscaleSettings, meshStatus: meshStatus)
        proxyConfigured = Self.detectProxyConfigured()
        refreshRoutesFromCustomProxies()
        loadWireGuardNodes()
        bindProfileStoreIfNeeded()
        rebuildStates()
        if let loadMessage {
            message = loadMessage
        } else if decoded != nil {
            let switchFileErrorPrefixes = [
                "network.error.parseSwitchesFailed".l10n(zh: "路由开关文件无法解析，未覆盖原文件：%@", ""),
                "network.error.readSwitchesFailed".l10n(zh: "读取路由开关文件失败，未覆盖原文件：%@", ""),
            ]
            if let current = message, switchFileErrorPrefixes.contains(where: { current.hasPrefix($0) }) {
                message = nil
            }
            persistSwitches()
        }
    }

    private func reloadSwitchesIfReadFailed() -> Bool {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { return true }
#endif
        guard switchesReadFailed else { return true }
        reloadFromDisk()
        return !switchesReadFailed
    }

    private static func tailscaleSettingsChanged(_ a: TailnetSettings, _ b: TailnetSettings) -> Bool {
        a.enable != b.enable || a.exitNode != b.exitNode || a.authKey != b.authKey
            || a.controlURL != b.controlURL || a.allowLAN != b.allowLAN
            || a.acceptRoutes != b.acceptRoutes || a.ephemeral != b.ephemeral
            || a.hostname != b.hostname || a.dialerProxy != b.dialerProxy
    }

    private func reloadTailnetFromDisk() {
        tailscaleSettings = TailnetSettings.load()
        tailscaleOn = tailscaleSettings.enable
        tailscaleExitNode = tailscaleSettings.exitNode
        tailscaleConfigured = Self.detectTailscaleConfigured(settings: tailscaleSettings, meshStatus: meshStatus)
    }

    private func persistSwitches() {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { return }
#endif
        guard !switchesReadFailed else { return }
        guard let file = ConfigStore.sharedFileURL(name: Self.fileName) else { return }
        if switchesCorrupt, FileManager.default.fileExists(atPath: file.path) {
            let backup = file.appendingPathExtension("bak")
            do {
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: file, to: backup)
                switchesCorrupt = false
            } catch {
                message = "network.error.backupCorruptSwitches".l10n(zh: "备份损坏的路由开关文件失败：%@", error.localizedDescription)
                return
            }
        }
        let switches = RoutingSwitches(
            proxyEnabled: proxyOn,
            wireguardEnabled: wireguardOn,
            wireguardRoutes: allRoutes,
            rest: selectedRest,
            restNode: restNode)
        guard let data = NetworkRouting.encodeSwitches(switches) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private static func detectProxyConfigured() -> Bool {
        AppCore.profileStore?.activeProfile != nil
    }

    private static func detectTailscaleConfigured(settings: TailnetSettings, meshStatus: ConcordMeshStatus?) -> Bool {
        if settings.enable || !settings.authKey.isEmpty || !settings.controlURL.isEmpty
            || !settings.exitNode.isEmpty || !settings.dialerProxy.isEmpty {
            return true
        }
        if let status = meshStatus {
            if status.state == "running" || status.login.state == "ready"
                || !status.peers.isEmpty || status.own != nil {
                return true
            }
        }
        return false
    }

    // MARK: ProfileStore observation

    private func bindProfileStoreIfNeeded() {
        if let store = AppCore.profileStore {
            if boundProfileStore !== store {
                boundProfileStore = store
                store.$profiles
                    .combineLatest(store.$activeCustomProfileID)
                    .sink { [weak self] _ in
                        Task { @MainActor in self?.profileStoreDidChange() }
                    }
                    .store(in: &cancellables)
            }
            if !boundCustomProfileStore {
                boundCustomProfileStore = true
                CustomProfileStore.shared.$profiles
                    .sink { [weak self] _ in
                        Task { @MainActor in self?.profileStoreDidChange() }
                    }
                    .store(in: &cancellables)
            }
            return
        }
        guard profileBindRetryTask == nil else { return }
        profileBindRetryTask = Task { @MainActor [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard let self else { return }
                if AppCore.profileStore != nil {
                    self.profileBindRetryTask = nil
                    self.bindProfileStoreIfNeeded()
                    self.rebuildStates()
                    return
                }
            }
            self?.profileBindRetryTask = nil
        }
    }

    private func profileStoreDidChange() {
#if DEBUG && targetEnvironment(simulator)
        guard !isPreviewScene else { return }
#endif
        proxyConfigured = Self.detectProxyConfigured()
        // The active subscription is the source config that decides
        // which WireGuard nodes can be injected: recompute display
        // availability so the reasons, canTakeRest and effectiveRest
        // follow switches and updates.
        refreshRoutesFromCustomProxies()
        loadWireGuardNodes()
        rebuildStates()
    }

    // MARK: Derived states

    private func vpnStatusDidChange() {
#if DEBUG && targetEnvironment(simulator)
        guard !isPreviewScene else { return }
#endif
        let running = currentTunnelRunning
        if running && !lastObservedTunnelRunning {
            failedTailscaleSubnets = nil
        }
        lastObservedTunnelRunning = running
        rebuildStates()
    }

    private func rebuildStates() {
#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene {
            vpnRunning = previewVpnRunning
            proxyConfigured = previewProxyConfigured
            tailscaleConfigured = previewTailscaleConfigured
        } else {
            applyLiveEnvironment()
        }
#else
        applyLiveEnvironment()
#endif

        let wgUsable = NetworkRouting.usableWireGuardNodeNames(in: routes)
        let wgConfigured = !wgUsable.isEmpty
        let wgClaims = NetworkRouting.claimCIDRs(in: routes)
        let tsClaims = tailscaleClaims()

        var built: [NetworkState] = []
        for id in NetworkID.allCases {
            let configured: Bool
            let enabled: Bool
            switch id {
            case .proxy:
                configured = proxyConfigured
                enabled = proxyOn
            case .wireguard:
                configured = wgConfigured
                enabled = wireguardOn
            case .tailscale:
                configured = tailscaleConfigured
                enabled = tailscaleOn
            }
            let live = vpnRunning && enabled && configured
            let claims: [String]
            switch id {
            case .proxy: claims = []
            case .wireguard: claims = wgClaims
            case .tailscale: claims = tsClaims
            }
            let canTake: Bool
            let reason: String?
            switch id {
            case .proxy:
                canTake = configured
                reason = configured ? nil : "networks.proxy.notConfigured".l10n(zh: "还没有订阅")
            case .wireguard:
                canTake = configured
                if configured {
                    reason = nil
                } else if let selected = restNode,
                          let excluded = wireGuardUnavailableReasons[selected] {
                    reason = "network.reason.selectedUnavailable".l10n(zh: "所选节点不可用：%@", excluded)
                } else if let excluded = wireGuardUnavailableReasons.values.sorted().first {
                    reason = "network.reason.nodeCannotWrite".l10n(zh: "节点无法写入当前配置：%@", excluded)
                } else {
                    reason = "home.rest.unconfigured".l10n(zh: "还没有配置")
                }
            case .tailscale:
                let hasExit = !tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                canTake = configured && hasExit
                if !configured {
                    reason = "network.reason.notLoggedIn".l10n(zh: "还没有登录或配置")
                } else if !hasExit {
                    reason = "network.reason.noExitSelected".l10n(zh: "还没有选择出口节点")
                } else {
                    reason = nil
                }
            }
            built.append(NetworkState(
                id: id, isConfigured: configured, isEnabled: enabled,
                isLive: live, claims: claims, canTakeRest: canTake,
                unavailableReason: reason))
        }
        if networks != built { networks = built }

        let mode: String
#if DEBUG && targetEnvironment(simulator)
        mode = isPreviewScene ? "rule" : (Self.desiredProxyMode() ?? "rule")
#else
        mode = Self.desiredProxyMode() ?? "rule"
#endif
        let newRest = NetworkRouting.plan(makeInput(baseRules: [], proxyMode: mode, forCore: false)).effectiveRest
        if effectiveRest != newRest { effectiveRest = newRest }

#if DEBUG && targetEnvironment(simulator)
        if isPreviewScene { updatePreviewRates() }
#endif
    }

    private func applyLiveEnvironment() {
        vpnRunning = currentTunnelRunning
        proxyConfigured = Self.detectProxyConfigured()
        tailscaleConfigured = Self.detectTailscaleConfigured(settings: tailscaleSettings, meshStatus: meshStatus)
        bindProfileStoreIfNeeded()
    }

    private func tailscaleClaims() -> [String] {
        guard let status = meshStatus else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        for peer in status.peers {
            for route in peer.routes where !route.isEmpty {
                if seen.insert(route).inserted { out.append(route) }
            }
        }
        return out
    }

    // MARK: Preview scenes (-uiPreviewScene all|ts|wg|off|new)

#if DEBUG && targetEnvironment(simulator)
    private enum PreviewScene: String {
        case all, ts, wg, off, new
    }

    private static let previewRoutes: [WireGuardRoute] = [
        WireGuardRoute(name: "家里", allowedIPs: ["0.0.0.0/0", "::/0"], claims: ["10.8.0.0/24"]),
        WireGuardRoute(name: "公司", allowedIPs: ["10.20.0.0/16"]),
    ]

    private static func previewMesh(running: Bool) -> ConcordMeshStatus {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let peers = [
            ConcordMeshPeer(id: "mac-mini", name: "mac-mini", dnsName: "mac-mini.tail4f2a.ts.net",
                            addrs: ["100.84.12.20"], os: "macOS", online: true, exitOption: true,
                            lastSeen: now - 4_000, keyExpiry: 0, routes: ["192.168.50.0/24"], rx: 3_200_000, tx: 520_000),
            ConcordMeshPeer(id: "nas", name: "nas", dnsName: "nas.tail4f2a.ts.net",
                            addrs: ["100.84.12.31"], os: "Linux", online: true, exitOption: false,
                            lastSeen: now - 6_000, keyExpiry: 0, routes: [], rx: 18_200_000, tx: 2_100_000),
            ConcordMeshPeer(id: "home-server", name: "home-server", dnsName: "home-server.tail4f2a.ts.net",
                            addrs: ["100.84.12.40"], os: "Linux", online: true, exitOption: true,
                            lastSeen: now - 9_000, keyExpiry: 0, routes: [], rx: 1_100_000, tx: 240_000),
            ConcordMeshPeer(id: "office-pc", name: "office-pc", dnsName: "office-pc.tail4f2a.ts.net",
                            addrs: ["100.84.12.52"], os: "Windows", online: false, exitOption: false,
                            lastSeen: now - 86_400_000, keyExpiry: 0, routes: [], rx: 0, tx: 0),
            ConcordMeshPeer(id: "raspberry-pi", name: "raspberry-pi", dnsName: "raspberry-pi.tail4f2a.ts.net",
                            addrs: ["100.84.12.66"], os: "Linux", online: false, exitOption: false,
                            lastSeen: now - 172_800_000, keyExpiry: 0, routes: [], rx: 0, tx: 0),
            ConcordMeshPeer(id: "concord-old", name: "concord-ios", dnsName: "concord-ios.tail4f2a.ts.net",
                            addrs: ["100.84.12.80"], os: "iOS", online: false, exitOption: false,
                            lastSeen: now - 604_800_000, keyExpiry: 0, routes: [], rx: 0, tx: 0),
        ]
        let own = ConcordMeshPeer(id: "self", name: "wayknot-iphone", dnsName: "wayknot-iphone.tail4f2a.ts.net",
                                  addrs: ["100.84.12.7"], os: "iOS", online: true, exitOption: false,
                                  lastSeen: now, keyExpiry: 0, routes: [], rx: 0, tx: 0)
        return ConcordMeshStatus(
            network: "tailscale",
            state: running ? "running" : "stopped",
            login: ConcordMeshLogin(state: "ready"),
            error: nil,
            name: "tail4f2a.ts.net",
            own: own,
            exitNode: "",
            peers: peers)
    }

    private func loadPreview(_ scene: PreviewScene) {
        isPreviewScene = true
        tailscaleExitNode = ""
        tailscaleSettings = TailnetSettings()
        selectedRest = .network(.proxy)
        restNode = nil
        previewVpnRunning = true
        previewProxyConfigured = true
        previewTailscaleConfigured = true
        let baseRoutes = Self.previewRoutes

        switch scene {
        case .all:
            proxyOn = true
            wireguardOn = true
            tailscaleOn = true
            routes = baseRoutes
        case .ts:
            proxyOn = false
            wireguardOn = false
            tailscaleOn = true
            routes = baseRoutes
        case .wg:
            proxyOn = true
            wireguardOn = true
            tailscaleOn = true
            routes = baseRoutes
            selectedRest = .network(.wireguard)
            restNode = "家里"
        case .off:
            proxyOn = true
            wireguardOn = true
            tailscaleOn = true
            routes = baseRoutes
            previewVpnRunning = false
        case .new:
            proxyOn = false
            wireguardOn = false
            tailscaleOn = false
            routes = []
            previewVpnRunning = false
            previewProxyConfigured = false
            previewTailscaleConfigured = false
        }
        allRoutes = routes
        wireGuardUnavailableReasons = [:]

        meshStatus = scene == .new ? nil : Self.previewMesh(running: previewVpnRunning)
        wireGuardNodes = NetworkRouting.usableWireGuardNodeNames(in: routes).map { name in
            let route = routes.first(where: { $0.name == name })
            let endpoint = name == "家里" ? "home.example.com:51820" : "vpn.example.com:51820"
            return NetworkWireGuardNode(
                name: name,
                endpoint: endpoint,
                allowedIPs: route?.allowedIPs ?? [],
                claims: NetworkRouting.claimCIDRs(in: route.map { [$0] } ?? []))
        }
        rebuildStates()
    }

    private func previewSetEnabled(_ enabled: Bool, for id: NetworkID) {
        switch id {
        case .proxy: proxyOn = enabled
        case .wireguard: wireguardOn = enabled
        case .tailscale: tailscaleOn = enabled
        }
        if enabled {
            previewVpnRunning = true
        } else if !(proxyOn || wireguardOn || tailscaleOn) {
            previewVpnRunning = false
        }
        message = nil
        rebuildStates()
    }

    private func previewSelectRest(_ route: RestRoute, node: String?) {
        let wgNodes = NetworkRouting.usableWireGuardNodeNames(in: routes)
        switch route {
        case .direct:
            break
        case .network(.proxy):
            guard previewProxyConfigured else {
                message = "network.error.proxyNotConfigured".l10n(zh: "代理还没有配置，先添加订阅或节点")
                return
            }
        case .network(.tailscale):
            guard previewTailscaleConfigured else {
                message = "network.error.tailscaleNotConfigured".l10n(zh: "Tailscale 还没有配置")
                return
            }
            guard !tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                message = "network.error.tailscaleNoExitNode".l10n(zh: "Tailscale 还没有出口节点，请先在 Tailscale 页选择出口节点")
                return
            }
        case .network(.wireguard):
            guard !wgNodes.isEmpty else {
                message = "network.error.wireGuardNotConfigured".l10n(zh: "WireGuard 还没有配置")
                return
            }
            if let requested = node?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
                guard wgNodes.contains(requested) else {
                    message = "network.error.wireGuardMissing".l10n(zh: "WireGuard 节点不存在：%@", requested)
                    return
                }
                restNode = requested
            } else if let current = restNode, wgNodes.contains(current) {
                // keep
            } else {
                restNode = wgNodes.first
            }
        }
        selectedRest = route
        if let id = route.networkID {
            switch id {
            case .proxy: proxyOn = true
            case .wireguard: wireguardOn = true
            case .tailscale: tailscaleOn = true
            }
            previewVpnRunning = true
        }
        message = nil
        rebuildStates()
    }

    private func updatePreviewRates() {
        var result: [NetworkAttribution.Kind: NetworkAttribution.Rate] = [:]
        for kind in NetworkAttribution.Kind.allKinds { result[kind] = .init() }
        if previewVpnRunning {
            let liveIDs = Set(networks.filter(\.isLive).map(\.id))
            var kb: [NetworkAttribution.Kind: Double] = [:]
            let base: [NetworkID: Double] = [.tailscale: 320, .wireguard: 96, .proxy: 0]
            for id in NetworkID.allCases where liveIDs.contains(id) {
                kb[.network(id)] = base[id] ?? 0
            }
            switch effectiveRest {
            case .network(let id) where liveIDs.contains(id):
                kb[.network(id), default: 0] += 2400
            case .direct:
                kb[.direct, default: 0] += 2400
            default:
                break
            }
            for (kind, value) in kb where value > 0 {
                result[kind] = NetworkAttribution.Rate(up: value * 96, down: value * 1024)
            }
        }
        NetworkRateStore.shared.setPreviewRates(result)
    }
#endif
}
