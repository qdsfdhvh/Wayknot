import Foundation
import Combine

// Stands in for NetworkExtension so that the real TunnelManager.swift and
// OnDemandStore run on a Mac. `FakeSystem` is what iOS holds: the saved VPN
// configuration, and a VPN that starts and stops with a delay.

enum NEVPNStatus: Int { case invalid, disconnected, connecting, connected, reasserting, disconnecting }
let NEVPNErrorDomain = "NEVPNErrorDomain"
struct NEVPNError { enum Code: Int { case configurationInvalid = 1, configurationDisabled, connectionFailed, configurationStale } }
extension Notification.Name {
    static let NEVPNStatusDidChange = Notification.Name("fake.status")
    static let NEVPNConfigurationChange = Notification.Name("fake.configuration")
}

enum NEOnDemandRuleAction: Int { case connect = 1, disconnect }
class NEOnDemandRule {
    var ssidMatch: [String]?
    var action: NEOnDemandRuleAction { .connect }
}
final class NEOnDemandRuleConnect: NEOnDemandRule {}
final class NEOnDemandRuleDisconnect: NEOnDemandRule { override var action: NEOnDemandRuleAction { .disconnect } }

class NEVPNProtocol { var serverAddress: String?; var disconnectOnSleep = false }
final class NETunnelProviderProtocol: NEVPNProtocol {
    var providerBundleIdentifier: String?
    var includeAllNetworks = false, excludeLocalNetworks = false, excludeAPNs = false
    var excludeCellularServices = false, enforceRoutes = false, excludeDeviceCommunication = false
}

class NEVPNConnection {
    unowned let manager: NETunnelProviderManager
    init(_ manager: NETunnelProviderManager) { self.manager = manager }
    var status: NEVPNStatus { FakeSystem.shared.status }
    func startVPNTunnel(options: [String: NSObject]?) throws { FakeSystem.shared.start(options ?? [:]) }
    func stopVPNTunnel() { FakeSystem.shared.stop() }
    func fetchLastDisconnectError(completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
}
final class NETunnelProviderSession: NEVPNConnection {
    func sendProviderMessage(_ data: Data, responseHandler: ((Data?) -> Void)?) throws { responseHandler?(data) }
}

final class NETunnelProviderManager {
    var localizedDescription: String?
    var protocolConfiguration: NEVPNProtocol?
    var isEnabled = false
    var isOnDemandEnabled = false
    var onDemandRules: [NEOnDemandRule]?
    lazy var connection: NEVPNConnection = NETunnelProviderSession(self)

    static func loadAllFromPreferences(completionHandler: @escaping ([NETunnelProviderManager]?, Error?) -> Void) {
        FakeSystem.shared.load(completionHandler)
    }
    func saveToPreferences(completionHandler: ((Error?) -> Void)?) { FakeSystem.shared.save(self, completionHandler) }
    func loadFromPreferences(completionHandler: @escaping (Error?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + FakeSystem.shared.saveDelay) { completionHandler(nil) }
    }
}

final class FakeSystem {
    static let shared = FakeSystem()
    struct Failure: Error {}

    var status = NEVPNStatus.invalid
    /// The saved configuration's On-Demand switch; nil without a configuration.
    var savedOnDemand: Bool?
    var log: [String] = []
    var loads = 0
    var failSaves = false
    var failLoads = false
    var reportsWhenLoaded = true
    /// The VPN ignores a stop, as when it hangs.
    var ignoresStop = false
    var stepDelay = 0.05

    /// As left by an earlier launch, without a notification.
    func install(status: NEVPNStatus, onDemand: Bool = false) {
        runID = UUID().uuidString
        if status == .connected { record("running") }
        self.status = status
        savedOnDemand = onDemand
    }

    /// Removed under Settings → VPN while the app is suspended.
    func removeConfiguration() {
        savedOnDemand = nil
        status = .invalid
    }

    func load(_ done: @escaping ([NETunnelProviderManager]?, Error?) -> Void) {
        loads += 1
        DispatchQueue.main.async {
            if self.failLoads { return done(nil, Failure()) }
            guard let onDemand = self.savedOnDemand else { return done([], nil) }
            let manager = NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = AppIdentity.tunnelBundleID
            proto.serverAddress = AppIdentity.displayName
            manager.localizedDescription = AppIdentity.displayName
            manager.protocolConfiguration = proto
            manager.isEnabled = true
            manager.isOnDemandEnabled = onDemand
            manager.onDemandRules = onDemand ? [NEOnDemandRuleConnect()] : []
            // The system may report the status for each object that is loaded.
            if self.reportsWhenLoaded { self.post(manager) }
            done([manager], nil)
        }
    }

    /// 读写系统 VPN 设置要多久。
    var saveDelay = 0.0
    func save(_ manager: NETunnelProviderManager, _ done: ((Error?) -> Void)?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay) {
            if self.failSaves { done?(Failure()); return }
            if self.savedOnDemand == nil {
                self.log.append("create")
                self.status = .disconnected
            }
            if self.savedOnDemand != manager.isOnDemandEnabled { self.log.append("onDemand \(manager.isOnDemandEnabled)") }
            self.savedOnDemand = manager.isOnDemandEnabled
            done?(nil)
        }
    }

    enum StartResult {
        case up, refused, swallowed, failed
        /// 要这么多秒（App 的时钟）才连上；超过扩展的时限就是卡死，扩展会换掉进程。
        case slow(TimeInterval)
        /// 扩展在启动途中被系统直接结束，什么都没写。
        case killed
    }
    /// 接下来几次启动的结果，用完后都成功。
    var startResults: [StartResult] = []
    var startedAt: [Date] = []
    var attempts: [Int] = []
    /// 扩展停止要多久。
    var stopDelay = 0.05
    private var runID = ""
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fake-group-\(getpid())")

    private func write(_ name: String, _ data: Data?) {
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? data?.write(to: Self.directory.appendingPathComponent(name), options: .atomic)
    }
    /// 和扩展一样，用真实的合并规则写 vpn-startup.json。
    private func record(_ stage: String, stopReason: Int? = nil) {
        let name = TunnelStartupDiagnosticRecord.fileName
        let previous = (try? Data(contentsOf: Self.directory.appendingPathComponent(name)))
            .flatMap { try? JSONDecoder().decode(TunnelStartupDiagnosticRecord.self, from: $0) }
        write(name, try? JSONEncoder().encode(TunnelStartupDiagnosticRecord.next(
            after: previous, id: runID, stage: stage, detail: nil, stopReason: stopReason, now: TunnelManager.shared.now())))
    }
    private func markExit() {
        write(TunnelExitSignal.markerFileName, Data(String(TunnelManager.shared.now().timeIntervalSince1970).utf8))
    }

    func start(_ options: [String: NSObject]) {
        if status != .disconnected { log.append("start while \(status)") }
        log.append("start")
        startedAt.append(TunnelManager.shared.now())
        attempts.append((options[TunnelStartOption.attempt] as? NSNumber)?.intValue ?? 1)
        let limit = (options[TunnelStartOption.limit] as? NSNumber)?.doubleValue ?? TunnelTiming.extensionStart
        begin(options[TunnelStartOption.id] as? String ?? UUID().uuidString, limit: limit)
    }

    /// 按需连接：系统自己启动，App 不知道编号。
    func startOnDemand() {
        log.append("on demand")
        begin(UUID().uuidString, limit: TunnelTiming.extensionStart)
    }

    private func begin(_ id: String, limit: TimeInterval) {
        runID = id
        switch startResults.isEmpty ? .up : startResults.removeFirst() {
        case .up:
            record("running")
            move(to: .connecting, then: .connected)
        case .refused:
            record(TunnelStartupDiagnosticRecord.rejectedStage)
            move(to: .connecting, then: .disconnected)
        case .swallowed:
            markExit()
            move(to: .connecting, then: .disconnected)
        case .failed:
            record(TunnelStartupDiagnosticRecord.failedStage)
            move(to: .connecting, then: .disconnected)
        case .killed:
            record("configuration")
            move(to: .connecting, then: .disconnected)
        case .slow(let seconds):
            record("configuration")
            let stuck = seconds > limit - TunnelTiming.cleanup
            move(to: .connecting, then: stuck ? .disconnected : .connected, after: (stuck ? limit : seconds) / speed) {
                self.record(stuck ? TunnelStartupDiagnosticRecord.failedStage : "running")
                if stuck { self.markExit() }
            }
        }
    }

    /// App 停止。系统给扩展的原因和用户在系统设置里断开时一样。
    func stop() {
        log.append("stop")
        if !ignoresStop { end() }
    }

    /// 用户在系统设置或控制中心断开。`recorded: false`：扩展来不及写记录。
    func userTurnsOff(recorded: Bool = true) {
        log.append("USER OFF")
        end(recorded: recorded)
    }

    private func end(recorded: Bool = true) {
        guard status != .disconnected, status != .invalid, status != .disconnecting else { return }
        if recorded { record(TunnelStartupDiagnosticRecord.stoppedStage, stopReason: 1) }
        move(to: .disconnecting, then: .disconnected, after: stopDelay)
    }

    func move(to first: NEVPNStatus, then second: NEVPNStatus, after delay: Double? = nil,
              before finish: @escaping () -> Void = {}) {
        set(first)
        moves += 1
        let move = moves
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? stepDelay)) {
            guard self.moves == move else { return }
            finish()
            self.set(second)
        }
    }
    private var moves = 0

    private let notifier = NETunnelProviderManager()
    func set(_ new: NEVPNStatus) {
        status = new
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppIdentity.tunnelBundleID
        notifier.protocolConfiguration = proto
        post(notifier)
    }
    private func post(_ manager: NETunnelProviderManager) {
        NotificationCenter.default.post(name: .NEVPNStatusDidChange, object: manager.connection)
    }
}

// MARK: The rest of the app, as far as TunnelManager touches it

final class AppCore {
    static let shared = AppCore()
    var isRunning = false, isBareSession = false, inFlightRequestCount = 0
    var shutdowns = 0
    func shutdown() async { shutdowns += 1; isRunning = false }
    struct Run { var done = true }
    func delayRunPoll() async -> Run? { nil }
    static func recordRepairAttempt(_ text: String) {}
    static func mirrorCAFiles() -> Bool { true }
    static func appHomeDirectory() -> URL? { nil }
}
struct SettingsStore {
    var includeAllNetworks = false, excludeLocalNetworks = false, excludeAPNs = false
    var excludeCellularServices = false, enforceRoutes = false, excludeDeviceCommunication = false
    func ensureSharedFilesExist() {}
}
enum MemorySpikeDiagnostics { static func note(_ text: String) {} }
enum LaunchHeartbeat { static func mark(_ text: String) {}; static func markOnce(_ text: String) {} }
enum CombineReentrancy { static func withScope(_ name: String, _ body: () -> Void) { body() } }
struct ConcordCoreStats: Decodable {}
struct ConcordGeneralState: Decodable {}
struct ConcordTraffic: Decodable { var up: Int64, down: Int64, totalUp: Int64, totalDown: Int64 }
struct ConcordConnectionSnapshot: Decodable { struct Item: Decodable {}; var connections: [Item] }
struct ConcordEngineStatus: Decodable { var state: String }
@MainActor final class NetworkStore {
    static let shared = NetworkStore()
    func refresh() {}
    func runExclusive(label: String, _ operation: @escaping @MainActor () async throws -> Void) async throws { try await operation() }
}
struct TailnetSettings { var enable = false; static func load() -> TailnetSettings { TailnetSettings() }; func save() throws {} }
struct ConcordMeshLogin: Equatable { var state = "idle"; var url: String?; var error: String? }
struct ConcordMeshPeer: Equatable {
    var id = "", name = "", dnsName = "", addrs: [String] = [], os = "", online = false, exitOption = false
    var lastSeen: Int64 = 0, keyExpiry: Int64 = 0, routes: [String] = [], rx: UInt64 = 0, tx: UInt64 = 0
}
struct ConcordMeshStatus: Equatable {
    var network = "tailscale", state = "running", login = ConcordMeshLogin(), error: String?
    var name = "", own: ConcordMeshPeer?, exitNode = "", peers: [ConcordMeshPeer] = []
}
final class ConcordClient {
    func meshStatus() async throws -> ConcordMeshStatus { ConcordMeshStatus() }
    func meshLogin() async throws {}
    static var coreStatsHook: (() async throws -> Void)?
    func coreStats() async throws -> ConcordCoreStats {
        try await Self.coreStatsHook?()
        return ConcordCoreStats()
    }
    func configGeneral() async throws -> ConcordGeneralState { ConcordGeneralState() }
}
enum ConfigStore {
    static let appGroupID = "invalid"
    static func snapshotURL(name: String) -> URL? { nil }
    static func sharedFileURL(name: String) -> URL? { FakeSystem.directory.appendingPathComponent(name) }
}
extension String {
    var l10n: String { self }
    func l10n(zh: String, _ arguments: CustomStringConvertible...) -> String {
        guard !arguments.isEmpty else { return zh }
        return String(format: zh, arguments: arguments.map { $0.description as CVarArg })
    }
}
