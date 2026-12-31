import Foundation

/// Pure stop/start decision state for TunnelManager.
///
/// Kept free of NetworkExtension / Combine so the tricky rules — internal
/// reconnects never look like unexpected drops, a stale "user stopped" flag
/// never blocks a later system/On-Demand start, and a stop tap is never
/// mistaken for an external connect — can be compiled and tested on their own.
struct TunnelLifecycle: Equatable {
    enum DisconnectVerdict: Equatable {
        case ignore
        case unexpected
    }

    private(set) var userInitiatedStop = false
    private(set) var userStopGeneration = 0
    private(set) var reconnecting = false
    /// True after a user stop while the tunnel was still up: the next
    /// .connected status is only the stale tail of that connection and must
    /// not clear `userInitiatedStop`. Cleared when the stop's .disconnected
    /// lands.
    private var awaitingUserStopDisconnect = false

    var isUserInitiatedStop: Bool { userInitiatedStop }

    /// Explicit user disconnect (app button / shortcut).
    mutating func userStop(statusIsActive: Bool) {
        userStopGeneration &+= 1
        userInitiatedStop = true
        reconnecting = false
        awaitingUserStopDisconnect = statusIsActive
    }

    /// Internal stop before a restart. `willRestart == false` is the "last
    /// network was switched off" case: it is a normal close, not a reconnect.
    mutating func stopForReconnect(willRestart: Bool) {
        if willRestart {
            reconnecting = true
        } else {
            reconnecting = false
            userInitiatedStop = true
            awaitingUserStopDisconnect = true
        }
    }

    /// stopForReconnect timed out while the tunnel was still up: stop
    /// treating later status changes as an in-flight reconnect, so a real
    /// drop is not silently swallowed forever.
    mutating func reconnectStopTimedOut() {
        reconnecting = false
    }

    /// Whether an automatic (non-manual) start may proceed. Only the
    /// generation since the operation began matters — never a stale flag.
    func canAutoStart(expectedGeneration: Int) -> Bool {
        userStopGeneration == expectedGeneration
    }

    /// Called right before the system start is issued. Returns false when a
    /// user stop happened since `expectedGeneration`. Manual starts clear
    /// the user-stop flag; auto starts never inspect it.
    mutating func startRequested(manual: Bool, expectedGeneration: Int) -> Bool {
        guard userStopGeneration == expectedGeneration else { return false }
        if manual {
            userInitiatedStop = false
            awaitingUserStopDisconnect = false
        }
        reconnecting = false
        return true
    }

    /// A real .connected transition. A stale user-stop flag left by an old
    /// stop is cleared here (system/Settings/On-Demand start), unless the
    /// user just tapped stop and its disconnect has not arrived yet.
    mutating func connected() {
        if !awaitingUserStopDisconnect {
            userInitiatedStop = false
        }
        reconnecting = false
    }

    /// .connected/.connecting/.reasserting -> .disconnected. Updates stop
    /// bookkeeping and returns whether this counts as an unexpected drop.
    mutating func disconnected() -> DisconnectVerdict {
        if awaitingUserStopDisconnect {
            awaitingUserStopDisconnect = false
            userInitiatedStop = true
            return .ignore
        }
        if reconnecting || userInitiatedStop { return .ignore }
        return .unexpected
    }
}



/// Zombie auto-restart outcome rules: a user stop during the restart is a
/// cancellation (clear the notice, never a final error); only a real start
/// failure reports the final zombie error. A successful restart whose user
/// stop landed before returning also clears the notice.
enum ZombieRestartGate {
    static func startSucceeded(canAutoStart: Bool) -> Bool {
        canAutoStart
    }

    static func shouldReportFinalError(cancelled: Bool) -> Bool {
        !cancelled
    }
}

/// Error-banner occurrence tracker: every displayed error gets a fresh
/// revision even when the text is identical, so an older auto-dismiss timer
/// can never clear a newer error.
struct ErrorNoticeTracker: Equatable {
    private(set) var message: String?
    private(set) var revision: Int = 0

    mutating func show(_ text: String) {
        message = text
        revision &+= 1
    }

    mutating func clear() {
        message = nil
    }

    @discardableResult
    mutating func autoDismiss(revision shown: Int) -> Bool {
        guard shown == revision, message != nil else { return false }
        message = nil
        return true
    }
}

/// Pure status decision for confirmTunnelUp(). `generationMatches == false`
/// means the user tapped disconnect while the start was being confirmed:
/// the abort is a cancellation, never a start failure message.
enum TunnelConfirmStatus: Equatable {
    case connected, connecting, disconnected, disconnecting, reasserting, invalid
}

enum TunnelConfirmDecision: Equatable {
    case connected, wait, cancelled, failed
}

enum TunnelConfirmGate {
    static func decide(status: TunnelConfirmStatus,
                       sawConnecting: Bool,
                       unexpectedDisconnect: Bool,
                       generationMatches: Bool) -> TunnelConfirmDecision {
        if !generationMatches { return .cancelled }
        switch status {
        case .connected: return .connected
        case .connecting, .reasserting: return .wait
        case .disconnected:
            return (sawConnecting || unexpectedDisconnect) ? .failed : .wait
        default:
            return .wait
        }
    }
}

/// Shared live VPN power-switch state machine. A second toggle while a
/// start is in flight becomes cancelStart (stop the tunnel, no failure);
/// taps while a stop is already running are ignored.
enum VPNPowerAction: Equatable {
    case ignore, start, stop, cancelStart, alreadyStarted
}

struct VPNPowerGate {
    private var starting = false
    private var stopping = false
    private var cancelling = false
    var isBusy: Bool { starting || stopping }

    mutating func requestToggle(isRunning: Bool, isTransitioning: Bool) -> VPNPowerAction {
        if stopping { return .ignore }
        if starting {
            if cancelling { return .ignore }
            cancelling = true
            stopping = true
            return .cancelStart
        }
        if isRunning {
            stopping = true
            return .stop
        }
        if isTransitioning { return .ignore }
        starting = true
        cancelling = false
        return .start
    }

    mutating func requestStart(isRunning: Bool, isTransitioning: Bool) -> VPNPowerAction {
        if starting || stopping { return .ignore }
        if isRunning { return .alreadyStarted }
        if isTransitioning { return .ignore }
        starting = true
        cancelling = false
        return .start
    }

    mutating func requestStop() -> VPNPowerAction {
        if stopping { return .ignore }
        if starting {
            if cancelling { return .ignore }
            cancelling = true
            stopping = true
            return .cancelStart
        }
        // 已经是断开状态也照样停：可能正处在一次重连的“停”和“启”之间，这样才能取消它。
        stopping = true
        return .stop
    }

    mutating func finishStart() {
        starting = false
        cancelling = false
    }

    mutating func finishStop() {
        stopping = false
    }
}

/// Runs one "arm provider preferences, then issue startVPNTunnel" step.
/// The generation is checked AFTER the async arm/reload, closing the window
/// where a user tap on disconnect lands while the system is still saving
/// preferences and would otherwise be followed by a startVPNTunnel call.
enum TunnelStartArmGate {
    struct Cancelled: Error, Equatable {}

    @MainActor
    static func armAndStart(expectedGeneration: Int,
                            currentGeneration: () -> Int,
                            arm: () async throws -> Void,
                            issueStart: () throws -> Void) async throws {
        try await arm()
        guard currentGeneration() == expectedGeneration else { throw Cancelled() }
        try issueStart()
    }
}

/// Post-confirm On-Demand arming with a user-stop generation check after
/// every await. If the user disconnects while installRulesIfNeeded() is in
/// flight, the rules it just installed are suspended again before the start
/// is reported cancelled.
enum TunnelOnDemandArmOutcome: Equatable {
    case proceed
    case cancelled
}

enum TunnelOnDemandArmGate {
    @MainActor
    static func armAfterConfirm(expectedGeneration: Int,
                                currentGeneration: () -> Int,
                                syncFromManager: () async -> Void,
                                installRules: () async -> Bool,
                                suspendRules: () async -> Void) async -> TunnelOnDemandArmOutcome {
        guard currentGeneration() == expectedGeneration else { return .cancelled }
        await syncFromManager()
        guard currentGeneration() == expectedGeneration else { return .cancelled }
        let installed = await installRules()
        guard currentGeneration() == expectedGeneration else {
            if installed { await suspendRules() }
            return .cancelled
        }
        return .proceed
    }
}

/// App 被系统挂起时钟表照走。按期限停隧道或放弃重启的等待只算 App 清醒的时间：
/// 一次短等待实际超过 `gap`，多出来的就是挂起的时间，期限要往后顺延。
enum TunnelSuspension {
    static let gap: TimeInterval = 5

    /// 等 `poll` 纳秒，返回其间 App 挂起了多久；没有挂起返回 0。被取消时也照样量。
    static func sleep(_ poll: UInt64, now: () -> Date,
                      sleep: (UInt64) async throws -> Void) async -> TimeInterval {
        let before = now()
        try? await sleep(poll)
        let elapsed = now().timeIntervalSince(before)
        return elapsed > gap ? elapsed - Double(poll) / 1_000_000_000 : 0
    }
}

/// Bounded wait helper for the tunnel stop path. A cancelled caller must not
/// keep spinning on the MainActor: Task.sleep throws immediately when the
/// task is cancelled, so check Task.isCancelled and return (the stop itself
/// has already been issued).
enum TunnelStopWaiter {
    static func waitUntilDisconnected(timeout: TimeInterval,
                                      pollNanoseconds: UInt64 = 200_000_000,
                                      now: () -> Date = { Date() },
                                      sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
                                      suspended: (TimeInterval) -> Void = { _ in },
                                      isDisconnected: () -> Bool) async {
        var deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            if isDisconnected() { return }
            if Task.isCancelled { return }
            let lost = await TunnelSuspension.sleep(pollNanoseconds, now: now, sleep: sleep)
            if lost > 0 {
                deadline += lost
                suspended(lost)
            }
        }
    }
}


/// Human-readable presentation for a failed tunnel start. Keeps the
/// NetworkExtension domain/code mapping pure (Foundation only) so it can be
/// compiled and tested without the app target, while the caller supplies the
/// localization closure. Raw system details stay in the log.
enum TunnelStartFailureKind: Equatable {
    case configurationInvalid
    case configurationDisabled
    case connectionFailed
    case configurationStale
    case configurationReadWriteFailed
    case configurationUnknown
    case ipcUnavailable
    case configurationFailed
    case generic(String)
}

enum TunnelStartFailurePresentation {
    static func kind(for error: Error) -> TunnelStartFailureKind {
        let ns = error as NSError
        if ns.domain == "NEVPNErrorDomain" {
            switch ns.code {
            case 1: return .configurationInvalid
            case 2: return .configurationDisabled
            case 3: return .connectionFailed
            case 4: return .configurationStale
            case 5: return .configurationReadWriteFailed
            case 6: return .configurationUnknown
            default: break
            }
        }
        if ns.domain.localizedCaseInsensitiveContains("NEConfiguration") {
            return .configurationFailed
        }
        let description = ns.localizedDescription
        if description.localizedCaseInsensitiveContains("ipc failed") {
            return .ipcUnavailable
        }
        return .generic(description)
    }

    static func rawDescription(for error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain):\(ns.code)]"
    }

    static func message(for error: Error, localize: (String) -> String) -> String {
        switch kind(for: error) {
        case .configurationInvalid:
            return localize("tunnel.startError.configurationInvalid")
        case .configurationDisabled:
            return localize("tunnel.startError.configurationDisabled")
        case .connectionFailed:
            return localize("tunnel.startError.connectionFailed")
        case .configurationStale:
            return localize("tunnel.startError.configurationStale")
        case .configurationReadWriteFailed:
            return localize("tunnel.startError.configurationReadWriteFailed")
        case .configurationUnknown:
            return localize("tunnel.startError.configurationUnknown")
        case .ipcUnavailable:
            return localize("tunnel.startError.ipcUnavailable")
        case .configurationFailed:
            return localize("tunnel.startError.configurationFailed")
        case .generic(let raw):
            return String(format: localize("tunnel.startError.generic"), raw)
        }
    }
}

// MARK: - Tunnel start window (overlapping starts, no stuck flags)

/// Counts in-flight start attempts. `isRunning` keeps its real meaning
/// (connected / connecting / reasserting); only `blocksAppCore` consults
/// this window. A counter (not a Bool) so two overlapping starts — e.g.
/// a zombie auto-restart racing a manual start — cannot clear the window
/// early and leave the in-app core allowed to boot beside the extension.
final class TunnelStartWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<UUID> = []

    func begin() -> UUID {
        let token = UUID()
        lock.lock(); tokens.insert(token); lock.unlock()
        return token
    }

    func end(_ token: UUID) {
        lock.lock(); tokens.remove(token); lock.unlock()
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !tokens.isEmpty
    }

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return tokens.count
    }
}

// MARK: - Bounded system callbacks

/// Errors from bounded NetworkExtension preference callbacks. Kept in
/// Foundation-only code so tools can compile the timeout behavior tests.
/// Mirrors `String.l10n(zh:)` without requiring Localization.swift, so the
/// pure lifecycle types still compile in standalone behavior tests (where no
/// .lproj tables exist and the Chinese fallback is shown).
private func tunnelLifecycleL10n(_ key: String, zh: String, _ arguments: CustomStringConvertible...) -> String {
    let code = UserDefaults.standard.string(forKey: "ConcordiOS.appLanguage") ?? ""
    let bundle: Bundle
    if !code.isEmpty,
       let path = Bundle.main.path(forResource: code, ofType: "lproj"),
       let picked = Bundle(path: path) {
        bundle = picked
    } else {
        bundle = .main
    }
    var format = zh
    let value = NSLocalizedString(key, bundle: bundle, comment: "")
    if value != key {
        format = value
    } else if let zhPath = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"),
              let zhBundle = Bundle(path: zhPath) {
        let zhValue = NSLocalizedString(key, bundle: zhBundle, comment: "")
        if zhValue != key { format = zhValue }
    }
    guard !arguments.isEmpty else { return format }
    return String(format: format, arguments: arguments.map { $0.description as CVarArg })
}

enum TunnelSystemCallError: Error, LocalizedError, Equatable {
    case timedOut(String, TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let operation, let seconds):
            return tunnelLifecycleL10n("tunnel.error.systemCallbackTimedOut",
                                       zh: "系统 VPN 接口 %1$@ 超过 %2$@ 秒未回调：已放弃并复位，请重试",
                                       operation, "\(Int(seconds))")
        }
    }
}

/// Runs one callback-style operation with a hard deadline. The callback
/// and the timeout race through one lock-protected claim, so the
/// continuation is resumed exactly once even if the system answers after
/// the deadline. A callback that never arrives throws the timeout error
/// instead of suspending the caller forever.
enum TunnelCallbackTimeout {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var timer: DispatchWorkItem?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func arm(_ item: DispatchWorkItem?) {
            lock.lock()
            let pending = continuation != nil
            if pending { timer = item }
            lock.unlock()
            if !pending { item?.cancel() }
        }

        func complete(_ result: Result<T, Error>) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            let timer = self.timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            guard let continuation else { return }
            switch result {
            case .success(let value): continuation.resume(returning: value)
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
    }

    static func run<T>(timeout: TimeInterval, operation: String,
                       timeoutError: @escaping (String, TimeInterval) -> Error,
                       _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let box = Box(continuation)
            let timer = DispatchWorkItem {
                box.complete(.failure(timeoutError(operation, timeout)))
            }
            box.arm(timer)
            start { result in box.complete(result) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, timeout), execute: timer)
        }
    }
}

// MARK: - Cached system VPN manager

/// Caches the loaded system VPN manager. `loadAllFromPreferences` is the
/// expensive request to nesessionmanager, so it runs once and is reused
/// until explicitly invalidated (configuration changed, provider message
/// failed, app returned to foreground). `loadCount` is exposed for tests.
final class VPNManagerCache<Handle> {
    private let lock = NSLock()
    private var handle: Handle?
    private var stale = true
    private(set) var loadCount = 0

    let timeout: TimeInterval
    let loadAll: (@escaping ([Handle]?, Error?) -> Void) -> Void
    let match: (Handle) -> Bool
    let timeoutError: (String, TimeInterval) -> Error
    let missingError: () -> Error

    init(timeout: TimeInterval,
         loadAll: @escaping (@escaping ([Handle]?, Error?) -> Void) -> Void,
         match: @escaping (Handle) -> Bool,
         timeoutError: @escaping (String, TimeInterval) -> Error,
         missingError: @escaping () -> Error) {
        self.timeout = timeout
        self.loadAll = loadAll
        self.match = match
        self.timeoutError = timeoutError
        self.missingError = missingError
    }

    func current() -> Handle? {
        lock.lock(); defer { lock.unlock() }
        return handle
    }

    var needsReload: Bool {
        lock.lock(); defer { lock.unlock() }
        return stale || handle == nil
    }

    func set(_ value: Handle) {
        lock.lock(); handle = value; stale = false; lock.unlock()
    }

    func remove() {
        lock.lock(); handle = nil; stale = true; lock.unlock()
    }

    func invalidate() {
        lock.lock(); stale = true; lock.unlock()
    }

    /// Always calls loadAllFromPreferences (bounded). Returns nil when no
    /// manager matches our provider bundle id; the cache then holds nil.
    @discardableResult
    func load() async throws -> Handle? {
        lock.lock(); loadCount += 1; lock.unlock()
        let managers: [Handle] = try await TunnelCallbackTimeout.run(
            timeout: timeout, operation: "loadAllFromPreferences",
            timeoutError: timeoutError
        ) { (done: @escaping (Result<[Handle], Error>) -> Void) in
            self.loadAll { managers, error in
                if let error { done(.failure(error)) }
                else { done(.success(managers ?? [])) }
            }
        }
        let matched = managers.first(where: match)
        lock.lock(); handle = matched; stale = false; lock.unlock()
        return matched
    }

    enum LoadResult {
        case found(Handle)
        /// The system answered and has no configuration of ours.
        case missing
    }

    /// load() that tells "no configuration" apart from a failed read, which
    /// throws.
    func loadResult() async throws -> LoadResult {
        try await load().map { .found($0) } ?? .missing
    }

    /// Returns the cached manager unless nil/stale; reloads once otherwise.
    func ensureLoaded() async throws -> Handle {
        lock.lock()
        let cached = handle
        let isStale = stale
        lock.unlock()
        if let cached, !isStale { return cached }
        guard let loaded = try await load() else { throw missingError() }
        return loaded
    }

    /// Cached manager if fresh, otherwise one bounded load attempt (nil when
    /// no matching manager exists or the load failed).
    func ensureLoadedIfAvailable() async throws -> Handle? {
        lock.lock()
        let cached = handle
        let isStale = stale
        lock.unlock()
        if let cached, !isStale { return cached }
        return try await load()
    }
}

// MARK: - Provider message router (reuses cached manager, bounded wait)

/// Routes extension provider messages through the cached manager. A
/// message never triggers `loadAllFromPreferences` unless the cache was
/// invalidated. Any send failure / timeout / empty reply invalidates the
/// cache so the next message reloads it once. `sendCount` is exposed for
/// the 60 s page-traffic measurement harness.
final class TunnelProviderMessageRouter<Handle> {
    let cache: VPNManagerCache<Handle>
    private let isConnected: (Handle) -> Bool
    private let send: (Handle, Data, @escaping (Data?) -> Void) throws -> Void
    private let notRunningError: () -> Error
    private let noReplyError: () -> Error
    private let lock = NSLock()
    private var _sendCount = 0

    var sendCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _sendCount
    }

    init(cache: VPNManagerCache<Handle>,
         isConnected: @escaping (Handle) -> Bool,
         send: @escaping (Handle, Data, @escaping (Data?) -> Void) throws -> Void,
         notRunning: @escaping () -> Error,
         noReply: @escaping () -> Error) {
        self.cache = cache
        self.isConnected = isConnected
        self.send = send
        self.notRunningError = notRunning
        self.noReplyError = noReply
    }

    func sendMessage(_ data: Data, timeout: TimeInterval, method: String,
                     timeoutError: @escaping (String, TimeInterval) -> Error) async throws -> Data {
        let handle = try await cache.ensureLoaded()
        guard isConnected(handle) else { throw notRunningError() }
        lock.lock(); _sendCount += 1; lock.unlock()
        do {
            return try await TunnelCallbackTimeout.run(
                timeout: timeout, operation: method, timeoutError: timeoutError
            ) { done in
                do {
                    try self.send(handle, data) { reply in
                        if let reply { done(.success(reply)) }
                        else { done(.failure(self.noReplyError())) }
                    }
                } catch {
                    done(.failure(error))
                }
            }
        } catch {
            cache.invalidate()
            throw error
        }
    }
}


/// pure status semantics shared by TunnelManager's `isRunning` and
/// `blocksAppCore`: raw NEVPNStatus values (invalid 0, disconnected 1,
/// connecting 2, connected 3, reasserting 4, disconnecting 5).
enum TunnelStatusSemantics {
    static func isRunning(statusRaw: Int) -> Bool {
        statusRaw == 2 || statusRaw == 3 || statusRaw == 4
    }

    static func blocksAppCore(statusRaw: Int, liveStatusRaw: Int?, startInFlight: Bool) -> Bool {
        if startInFlight { return true }
        if isRunning(statusRaw: statusRaw) { return true }
        if let liveStatusRaw, isRunning(statusRaw: liveStatusRaw) { return true }
        return false
    }
}


/// Right after a cold launch the system VPN status has not been read yet
/// and looks like "not running", so an off request was answered
/// "already stopped" while the tunnel stayed up. Power actions load the
/// status first when it is unknown. Returns false when it stays unknown.
enum VPNStatusReadiness {
    static func ensureKnown(isKnown: () -> Bool, load: () async throws -> Void) async -> Bool {
        if isKnown() { return true }
        try? await load()
        return isKnown()
    }
}

/// Lets only real status changes through. The system posts
/// NEVPNStatusDidChange for every NEVPNConnection object, including the
/// ones a fresh loadAllFromPreferences creates, with an unchanged status.
/// Running the .connected follow-ups for those repeats reloaded the
/// managers, which posted again: an endless loop at 40-140 loads/s that
/// also kept every loaded object alive (2026-12-30 incident).
struct TunnelStatusEdgeFilter {
    private var last: Int?

    mutating func accept(_ statusRaw: Int) -> Bool {
        guard last != statusRaw else { return false }
        last = statusRaw
        return true
    }
}

/// Pure threshold policy for the 800 MB insurance measure.
enum MemorySpikePolicy {
    static let reliefThresholdBytes: UInt64 = 800 * 1024 * 1024
    static func shouldRelieve(footprint: UInt64, vpnRunning: Bool) -> Bool {
        vpnRunning && footprint > reliefThresholdBytes
    }
}
