import Foundation
import Combine
import NetworkExtension

// MARK: - TunnelManager: the app side of the extension IPC
//
// The Concord core runs in the PacketTunnel extension process (see
// PacketTunnel/PacketTunnelProvider.swift); this manager is the app's
// handle on the system VPN (NETunnelProviderManager) that boots it.
// The app ALSO loads the core in-process, but only for delay tests
// with the VPN off (Models/AppCore.swift) — never while the tunnel
// runs, and never for the data plane.
//
//   * start/stop the system VPN (NETunnelProviderManager), which in
//     turn boots / tears down the core inside the extension;
//   * sendProviderMessage: carry ONE JSON-RPC 2.0 request per message
//     to the extension and await its reply bytes (used by
//     ExtensionConcordTransport for every unary core method).
//
// Live snapshots (traffic / connections / logs / dns) do NOT go through
// here: the extension writes them to the App Group container and the
// live transport reads the files (see ConfigStore.snapshotURL).
//
// First launch: loadAllFromPreferences finds no saved manager, so one
// is created (providerBundleIdentifier below, serverAddress "Wayknot")
// and saved. Starting the VPN the first time prompts the user for VPN
// permission; that prompt, and the `packet-tunnel-provider`
// entitlement, require a paid Apple Developer Program provisioning
// profile (see SIGNING.md).

final class TunnelManager: ObservableObject {
    static let shared = TunnelManager()

    static let providerBundleID = AppIdentity.tunnelBundleID
    static let serverAddress = AppIdentity.displayName

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?

    /// True when the tunnel dropped without the user asking it to
    /// (v0.2.26 Batch F): the Dashboard shows an "unexpected
    /// disconnect" banner with a one-tap reconnect. Set only on a
    /// connected/connecting/reasserting -> disconnected transition
    /// that was not caused by stop(); cleared on start() and on the
    /// next successful connect. A failed start also sets it (the
    /// user asked to start and it did not stay up).
    @Published private(set) var unexpectedDisconnect = false
    /// Pure stop/start bookkeeping (TunnelLifecycle.swift): internal
    /// reconnects are not unexpected drops, a stale user-stop flag never
    /// blocks a later external start, and a stop tap still wins over an
    /// automatic restart. Tests compile the state machine directly.
    private var lifecycle = TunnelLifecycle()
    /// True from the first step of startTunnel until the start attempt
    /// finishes. During this window the system connection may still
    /// report .disconnected even though the extension is already
    /// booting, so TunnelManager.isRunning alone lets the app boot its
    /// own full core alongside the extension. blocksAppCore closes that
    /// race (2026-12-30 2.9 GB incident: AppCore was restarted during
    /// start and then shut down again at 2.9 GB RSS).
    private let startWindow = TunnelStartWindow()
    private var configObserver: NSObjectProtocol?
    /// Cached system VPN manager. loadAllFromPreferences is the expensive
    /// request to nesessionmanager: reuse the loaded manager and reload
    /// only after invalidation (config change, send failure, foreground).
    private lazy var managerCache: VPNManagerCache<NETunnelProviderManager> = {
        VPNManagerCache<NETunnelProviderManager>(
            timeout: 12,
            loadAll: { completion in
                NETunnelProviderManager.loadAllFromPreferences { managers, error in
                    completion(managers, error)
                }
            },
            match: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleID },
            timeoutError: { TunnelError.systemCallbackTimedOut($0, $1) },
            missingError: { TunnelError.noManager })
    }()
    private lazy var messageRouter: TunnelProviderMessageRouter<NETunnelProviderManager> = {
        TunnelProviderMessageRouter(
            cache: managerCache,
            isConnected: { $0.connection.status == .connected },
            send: { manager, data, done in
                guard let session = manager.connection as? NETunnelProviderSession else {
                    throw TunnelError.notRunning
                }
                try session.sendProviderMessage(data) { reply in done(reply) }
            },
            notRunning: { TunnelError.notRunning },
            noReply: { TunnelError.noReply })
    }()
    /// 每次用户断开递增，不管从哪里断开；自动重连在“停”和“启”之间发现它变化就放弃启动。
    /// 读取时会先看扩展的记录，把用户在系统设置、控制中心的断开也算上，所以要判断
    /// “用户有没有断开过”都用它，不要直接用 `lifecycle` 里的计数。
    var userStopGeneration: Int {
        noteSystemUserStop()
        return lifecycle.userStopGeneration
    }
    /// The D1 timeout reason, set by confirmTunnelUp() when a start
    /// never reaches a terminal state: the status observer's
    /// failed-start branch fires right after (the stop above lands
    /// .disconnected) and must surface THIS message, not the generic
    /// "扩展未完成启动" fallback. Consumed once by the observer.
    private var pendingStartFailureMessage: String?
    /// Set when the extension reports it could not restart the TUN
    /// runner after a live config change (config B1): the config
    /// applied, but the data plane is down until the VPN restarts.
    /// Read from the extension's tun-restart-needed.json (see
    /// checkTunRestartNeeded); the Dashboard shows it on the VPN
    /// card. Cleared when the file is gone (next successful start
    /// or restart clears it in the extension).
    @Published private(set) var tunRestartNeeded: String?
    /// True while this start attempt ever reached .connected.
    /// A connecting -> disconnected transition with this false is a
    /// FAILED START (the extension's startTunnel never completed),
    /// not a drop: On-Demand must not restart it (v0.2.32).
    private var reachedConnectedThisStart = false
    /// The startupID passed to startVPNTunnel(options:) for this
    /// run; the extension adopts it in vpn-startup.json so the
    /// diagnostic read can be correlated by ID (FlClash
    /// TunnelStartupDiagnostic), not just by 180 s freshness.
    private var currentStartupID: String?
    // MARK: Crash-loop detection (v0.2.32)
    //
    // The extension can die seconds after a successful start
    // (Jetsam memory kill / core panic) without writing any
    // diagnostic — vpn-startup.json keeps the stale "running"
    // stage, so the app cannot tell a crash from a healthy tunnel
    // except by watching the status. A drop within 20 s of a
    // successful start counts as a rapid drop; 3 rapid drops in
    // 5 minutes means the tunnel is crash-looping: suspend the
    // On-Demand rules (stop the restart loop) and surface a clear
    // error instead of restarting forever. A drop after 60 s of
    // healthy uptime resets the count; an explicit stop clears it.
    private var connectedAt: Date?
    private var rapidDropCount = 0
    private var rapidDropWindowStart: Date?
    /// Set when the crash loop trips; the Dashboard shows a
    /// "VPN 反复掉线，已暂停自动重连" banner. Cleared on the next
    /// manual start.
    @Published private(set) var crashLoopActive = false
    // MARK: Zombie detection (v0.2.96, patient probe v0.2.97, false-positive fix v0.2.101)
    //
    // A "zombie" tunnel reports .connected but its extension core
    // never answers (core log 0 entries, delay.test unreturned,
    // probe.outboundIp notRunning): the system thinks the VPN is
    // up while nothing proxies. The app probes the core after
    // every start and, at most once per manual start, restarts the
    // tunnel to recover — never silently, never in a loop.
    // v0.2.97: the probe is PATIENT — 8 s grace, then up to 3
    // attempts a few seconds apart, and a zombie is declared only
    // when ALL of them fail. v0.2.96 probed once at 2 s and the
    // call failed FAST (~1 s, not the 10 s timeout) while the
    // extension was still booting / between runs, so a healthy
    // tunnel was declared a zombie and the auto-restart disrupted
    // it. A final error also gets a recovery re-probe that clears
    // the banner if the core has since answered.
    // v0.2.101: the probe still FALSE-POSITIVED on-device
    // (IMG_1276/1277: traffic flowing, IP showing, yet
    // "VPN 核心无响应"): (a) probeExtensionCore raced the call
    // against a 10 s sleep while the call's own deadline is 60 s,
    // and a cancelled attempt stayed in the single-shot FIFO
    // until its 15 s / 60 s deadline, so attempts 2 and 3 queued
    // behind their own cancelled attempt 1; (b) the probe never
    // looked at the data plane. Fixes: the probe now awaits the
    // call itself with its own deadline; a cancelled message is
    // dropped from the queue (cancellation handler in
    // sendProviderMessage); handleZombieDetected checks the
    // traffic / connections / engine snapshots before restarting
    // or showing the final banner; the recovery re-probe repeats
    // instead of firing once; every attempt is logged to
    // ZombieProbeDiagnostics (see the bottom of this file).
    /// User-visible zombie state; nil = no zombie. Set when a
    /// zombie is detected, cleared on a successful probe, by the
    /// recovery re-probe, and on manual stop/start.
    @Published private(set) var zombieNotice: String?
    /// True once the one auto-restart for this manual start has
    /// been used. Reset only by a MANUAL start(); the auto-restart
    /// path (startTunnel(manual: false)) preserves it.
    private var zombieRestartAttempted = false
    /// Last time the tunnel status changed (any transition), for
    /// the v0.2.168 handover window in handleZombieDetected: a
    /// probe that fails across a network switch must not spend
    /// the one auto-restart on a merely flapping tunnel.
    private var lastTunnelStatusChangeAt: Date?
    /// v0.2.172: generation counter for the async status publish
    /// (see the observer below). The observer only does cheap
    /// synchronous bookkeeping and hands the transition to ONE
    /// MainActor Task; if two flips land in one runloop, only
    /// the newest Task publishes — a stale Task sees a mismatched
    /// generation (and a live status that already moved on) and
    /// skips itself, so a late .connecting can never overwrite a
    /// newer .connected. Plain Int, touched only on the main
    /// queue / MainActor, never from a background thread.
    private var statusPublishGeneration = 0
    /// The in-flight zombie probe, so stop() / a new manual start
    /// can cancel it and a stale probe can never restart a VPN the
    /// user already stopped.
    private var zombieProbeTask: Task<Void, Never>?
    /// The recovery re-probe (v0.2.97, repeating since v0.2.101):
    /// scheduled when the final zombie error is set (or when a
    /// zombie is detected but the data plane is alive), it
    /// re-probes every ~15 s and clears a stale banner if the
    /// core answers, or re-declares a zombie when the data plane
    /// is dead too. It never restarts anything itself and stops
    /// when the tunnel drops. Cancelled like the probe on manual
    /// stop / a new manual start.
    private var zombieRecoveryTask: Task<Void, Never>?
    /// Last traffic totals seen by the data-plane check
    /// (v0.2.101): cumulative up/down, for the "totals growing"
    /// signal in dataPlaneAlive().
    private var lastTrafficTotals: (up: Int64, down: Int64)?

    // MARK: In-app core idle shutdown (v0.2.101, Issue 3)
    //
    // The in-app core (AppCore, delay tests / DNS / services with
    // the VPN off) used to run forever once started — a second
    // full Tokio runtime alongside the extension core, i.e. heat.
    // A 30 s poller watches it: the tunnel coming up stops it at
    // once (see the status observer below), and with the tunnel
    // down it is stopped after 5 minutes idle. "Idle" is the last
    // observed core start or the last finished delay test
    // (report mtime), whichever is later, plus one quiet 30 s
    // grace poll and a check that no batch delay run is in
    // flight — see checkAppCoreIdleShutdown().
    private var appCoreIdleTask: Task<Void, Never>?
    /// When the poller first observed the in-app core running
    /// (a start always precedes a use: every caller boots via
    // ensureStarted). Nil while the core is down.
    private var appCoreRunningSince: Date?
    /// When the idle condition first held continuously; the core
    /// is only stopped once it has held for one more 30 s poll.
    private var appCoreIdleCandidateSince: Date?

    /// Whether the app is in the foreground (v0.2.102, MuYu
    /// parity): set from ContentView's scenePhase handler. The
    /// in-app core serves the visible Dashboard while the app is
    /// in the foreground — its DNS stream feeds the Dashboard DNS
    /// count and the DNS sheet with the VPN off — so the idle
    /// shutdown below must not stop it then. Backgrounded, the
    /// 5-minute idle rule applies as before. Defaults true: the
    /// app starts in the foreground, and the first .background
    /// scenePhase change corrects it if that is wrong.
    var isAppForeground = true

    private var manager: NETunnelProviderManager? {
        get { managerCache.current() }
        set {
            if let newValue { managerCache.set(newValue) }
            else { managerCache.remove() }
        }
    }
    private var statusObserver: NSObjectProtocol?
    private var statusEdgeFilter = TunnelStatusEdgeFilter()

    /// Original meaning: the VPN itself is connected / connecting /
    /// reasserting. NOT the start window — an explicit start that has
    /// not yet reached the system is still "not running" here, so
    /// stopping a cancelled start does not report a stop failure and
    /// callers that apply config to a live tunnel do not hit the
    /// extension before it exists.
    var isRunning: Bool {
        TunnelStatusSemantics.isRunning(statusRaw: status.rawValue)
    }

    /// True whenever the extension core is running, connecting, or an
    /// explicit start is in flight. The in-app core may run only when
    /// this is false — checking the cached @Published status alone
    /// misses the window between AppCore.shutdown() and the system's
    /// .connecting notification (and On-Demand starts).
    var blocksAppCore: Bool {
        TunnelStatusSemantics.blocksAppCore(
            statusRaw: status.rawValue,
            liveStatusRaw: (manager?.connection.status ?? status).rawValue,
            startInFlight: startWindow.isActive)
    }

    /// Foreground return is one of the explicit cache-invalidation
    /// points: reload the saved manager once so Settings changes are
    /// picked up without doing it on every extension message.
    @MainActor
    func appDidBecomeActive() {
        becameActiveAt = now()
        managerCache.invalidate()
        Task { @MainActor [weak self] in
            // A failed read tells nothing; keep what we know.
            guard let self, let live = try? await self.managerCache.loadResult() else { return }
            await self.adoptSystemStatus(live)
        }
    }

    /// Take over a status read straight from the system. It goes through the
    /// same path as a status notification, so a drop that happened while the
    /// app was suspended still shows the "disconnected unexpectedly" notice.
    /// No configuration (deleted in Settings) counts as disconnected.
    @MainActor
    private func adoptSystemStatus(_ found: VPNManagerCache<NETunnelProviderManager>.LoadResult) async {
        let live: NEVPNStatus
        switch found {
        case .found(let manager): live = manager.connection.status
        case .missing: live = .disconnected
        }
        let old = status
        guard old != live else { return }
        guard old != .invalid else {
            // First read after launch: nothing changed, we just learned it.
            status = live
            return
        }
        // This read is newer than any notification still waiting to publish.
        _ = statusEdgeFilter.accept(live.rawValue)
        statusPublishGeneration += 1
        lastTunnelStatusChangeAt = Date()
        await publishTunnelStatus(old: old, new: live)
    }

    /// Reads the status when it is still unknown (cold launch) without
    /// creating a VPN configuration. False when it stays unknown.
    @MainActor
    func ensureStatusKnown() async -> Bool {
        await VPNStatusReadiness.ensureKnown(
            isKnown: { self.status != .invalid },
            load: { try await self.prepare(createIfMissing: false) })
    }

    private static let activeStatuses: Set<NEVPNStatus> = [.connected, .connecting, .reasserting]

    /// The system is still bringing the tunnel up or tearing it down.
    var isTransitioning: Bool {
        status == .connecting || status == .disconnecting || status == .reasserting
    }

    /// The user explicitly disconnected; automatic reconnects must not
    /// override that choice.
    var isUserInitiatedStop: Bool { lifecycle.isUserInitiatedStop }

    /// Wait for connecting/disconnecting/reasserting to settle (bounded)
    /// so live config mutations are never sent to a half-open tunnel.
    @MainActor
    func waitForStableConnection() async {
        let deadline = now().addingTimeInterval(TunnelTiming.appSettle)
        while isTransitioning && now() < deadline {
            try? await sleep(100_000_000)
        }
    }

    /// 启停等待用的时钟，测试里换成加速的。
    var now: () -> Date = { Date() }
    var sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }

    private init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let connection = notification.object as? NEVPNConnection,
                  // FlClash TunnelCoordinator.handleTunnelStatusNotification:
                  // ignore status changes from OTHER apps' VPNs (the
                  // user also runs Egern) — only our manager's
                  // connection may move our status.
                  (connection.manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleID else { return }
            let old = self.status
            let new = connection.status
            // Repeats of the same status (one per live connection
            // object) must not run the follow-ups again; see
            // TunnelStatusEdgeFilter. Compared with the last OBSERVED
            // status, not the published one, so a quick drop +
            // reconnect still counts as a new connection.
            guard self.statusEdgeFilter.accept(new.rawValue) else { return }
            // v0.2.172: cheap synchronous bookkeeping ONLY here —
            // no Combine publish in the observer. The main thread
            // was deadlocking inside Combine (168–171: BLOCK in
            // __ulock_wait2, Combine+0x124c8, no lock holder on
            // any other thread — a re-entrant send, the main
            // thread waiting on its own lock). A send can only
            // nest inside another send if a publish happens
            // synchronously inside a notification callback, so
            // every @Published write now goes through ONE
            // MainActor Task below; the observer only records the
            // flip and hands it over. The value and the order are
            // unchanged — the publish just lands one runloop later.
            if new != old {
                self.lastTunnelStatusChangeAt = Date()
            }
            self.statusPublishGeneration += 1
            let generation = self.statusPublishGeneration
            Task { @MainActor [weak self] in
                guard let self, generation == self.statusPublishGeneration else { return }
                // The live status already moved past `new`: a newer
                // notification owns this transition, skip. (When
                // the manager is not loaded yet there is nothing
                // to re-read — trust the notification instead.)
                if let live = self.manager?.connection.status, live != new { return }
                await self.publishTunnelStatus(old: old, new: new)
            }
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.managerCache.invalidate() }
        }
        Task { try? await self.prepare() }
        startAppCoreIdleShutdownPoller()
    }

    /// v0.2.172: the status transition handler — ALL @Published
    /// writes for a tunnel status change happen here, on the
    /// MainActor, from the single Task the observer schedules
    /// (see above). Never call it synchronously from a
    /// notification callback: a Combine send nested inside
    /// another send is the 168–171 deadlock. The four
    /// .connected follow-ups keep their original order and run
    /// after the status write; they were four concurrent
    /// fire-and-forget Tasks before, now they await in turn
    /// inside this one Task (each is fast or a no-op when idle:
    /// checkTunRestartNeeded is one file read, AppCore.stop
    /// returns at once when the in-app core is down,
    /// launchZombieProbe only arms a Task, syncOnDemandFromManager
    /// is one preferences read). The .disconnected branch moved
    /// here too — it also wrote @Published flags synchronously
    /// (unexpectedDisconnect / lastError) and did a synchronous
    /// file read (lastStartupDiagnostic) in the observer.
    @MainActor
    private func publishTunnelStatus(old: NEVPNStatus, new: NEVPNStatus) async {
        // v0.2.181 (D1): change-only guards — every @Published
        // write publishes synchronously to all subscribers, so a
        // write of the value already held is a pure re-render.
        // The .connected branch used to write 7 values on every
        // connect even when 6 of them were already at their
        // target (nil/false); with the guards only the values
        // that actually move publish.
        if self.status != new { self.status = new }
        // Stop the full in-app core on the very first connecting /
        // reasserting edge too, not only after .connected: the
        // extension core starts booting during .connecting and the two
        // must never run a full engine side by side.
        if new == .connecting || new == .reasserting {
            if AppCore.shared.isRunning && !AppCore.shared.isBareSession {
                MemorySpikeDiagnostics.note("VPN 连接中：关闭应用内核心")
                await AppCore.shared.shutdown()
            }
            return
        }
        if new == .connected {
            MemorySpikeDiagnostics.note("VPN 已连接")
            self.lifecycle.connected()
            CombineReentrancy.withScope("publishTunnelStatus.connected") {
                if self.lastError != nil { self.lastError = nil }
                if self.pendingStartFailureMessage != nil { self.pendingStartFailureMessage = nil }
                if self.lastSystemDisconnectError != nil { self.lastSystemDisconnectError = nil }
                if self.unexpectedDisconnect { self.unexpectedDisconnect = false }
                if !self.reachedConnectedThisStart { self.reachedConnectedThisStart = true }
                // connectedAt genuinely moves on every connect
                // (the uptime anchor); it is the one write that
                // always publishes here.
                self.connectedAt = Date()
            }
            // Config B1: the extension may have written
            // tun-restart-needed.json while this tunnel was
            // coming up (or during a previous run) — re-read it
            // on every connect so the Dashboard banner shows
            // without waiting for a pull-refresh.
            // v0.2.169: the read runs on a background Task (see
            // checkTunRestartNeeded), so this publish never
            // parks on disk I/O.
            await self.checkTunRestartNeeded()
            // v0.2.101 (Issue 3): the tunnel is up — the
            // in-app core must not keep running alongside the
            // extension core (two Tokio runtimes = heat).
            // startTunnel() already stops it, but an On-Demand
            // / system reconnect never passes through
            // startTunnel, so stop it on every connect. A
            // no-op when it is not running (AppCore.shutdown()
            // returns early then). v0.2.243: a full shutdown,
            // not just stop() — the listeners-only stop left
            // the applied state resident in the app process.
            // (v0.2.249: the release is the session close in
            // shutdown(), not an engine.shutdown RPC — no such
            // method exists in the core registry.)
            // v0.2.253, MuYu-faithful: MuYu has nothing that
            // kills the app core while the tunnel runs. A bare
            // MITM / validation session (hello + init only, no
            // config / engine / listeners) costs almost nothing
            // and must stay up — this unconditional shutdown
            // killed it on every connect, so every MITM RPC
            // after that failed "核心会话已关闭" (v0.2.252
            // guarded only the 30 s poller). A full session is
            // still shut down here, as before.
            if AppCore.shared.isRunning && !AppCore.shared.isBareSession {
                MemorySpikeDiagnostics.note("VPN 已连接：关闭应用内核心")
                await AppCore.shared.shutdown()
            }
            // v0.2.101 (Issue 1): re-run the zombie probe on
            // every connect, not only after startTunnel() — an
            // On-Demand reconnect boots a fresh extension core
            // (possibly with a system-minted startupID) that
            // the app never validated. launchZombieProbe
            // cancels any probe already running, so the
            // startTunnel() call just restarts this one.
            self.launchZombieProbe()
            // v0.2.168: adopt a Settings On-Demand change made
            // while the tunnel was up (see
            // syncOnDemandFromManager).
            await self.syncOnDemandFromManager()
            return
        }
        if new == .disconnected {
            // 每次进入 .disconnected 都要更新状态机（包括正常的
            // connected -> disconnecting -> disconnected），否则残留的
            // userInitiatedStop / awaitingUserStopDisconnect 会吞掉下一次真掉线。
            // 用户在系统设置里断开的，先算上，就不会当成意外掉线。
            self.noteSystemUserStop()
            let verdict = self.lifecycle.disconnected()
            if old == .connected || old == .connecting || old == .reasserting,
               verdict == .unexpected {
            // 扩展换了进程，startTunnel 会等它结束再试一次：
            // 这里还不算失败，不报错，也不清按需规则。
            if old == .connecting, pendingRestart() != nil {
                unexpectedDisconnect = true
                return
            }
            self.captureLastDisconnectError()
            // v0.2.181 (D1/D2): the disconnect writes are one
            // publish scope (see the .connected branch) — the
            // scope must cover the whole synchronous write
            // sequence, not a single write: reentrancy is a
            // second publish landing while the first is still
            // being delivered.
            CombineReentrancy.withScope("publishTunnelStatus.disconnected") {
                if !self.unexpectedDisconnect { self.unexpectedDisconnect = true }
                if old == .connecting, !self.reachedConnectedThisStart {
                    // FAILED START (never reached .connected): the
                    // extension's startTunnel failed. Do NOT let
                    // On-Demand restart it — suspend the rules and
                    // surface the diagnostic instead of looping.
                    // D1/D6: a confirmTunnelUp() timeout already named
                    // the reason — prefer it over the generic fallback
                    // (and over a stale diagnostic from an older run).
                    if let pending = self.pendingStartFailureMessage {
                        self.pendingStartFailureMessage = nil
                        self.lastError = pending
                    } else {
                        self.lastError = self.lastStartupDiagnostic()
                            ?? "tunnel.error.startFailedIncomplete".l10n
                    }
                }
            }
            if old == .connecting, !self.reachedConnectedThisStart {
                Task { await OnDemandStore.shared.suspendRules() }
            } else if old == .connected {
                // A drop from a running tunnel: count rapid
                // drops for the crash loop (see above).
                self.noteRapidDropIfNeeded()
            }
            }
        }
    }

    /// Crash-loop bookkeeping, called on a connected -> disconnected
    /// drop. A drop within 60 s of a successful start is a rapid
    /// drop; a drop after 60 s of healthy uptime resets the count.
    /// At 3 rapid drops inside a 5-minute window the tunnel is
    /// crash-looping: suspend On-Demand (stop the restart loop) and
    /// flag it for the Dashboard banner.
    /// v0.2.182: @MainActor with its caller (publishTunnelStatus,
    /// @MainActor) — it writes @Published `crashLoopActive`.
    @MainActor
    private func noteRapidDropIfNeeded() {
        let now = Date()
        if let connectedAt, now.timeIntervalSince(connectedAt) > 60 {
            rapidDropCount = 0
            rapidDropWindowStart = nil
            return
        }
        if let windowStart = rapidDropWindowStart,
           now.timeIntervalSince(windowStart) > 300 {
            rapidDropCount = 0
            rapidDropWindowStart = now
        } else if rapidDropWindowStart == nil {
            rapidDropWindowStart = now
        }
        rapidDropCount += 1
        if rapidDropCount >= 3, !crashLoopActive {
            crashLoopActive = true
            lastError = "tunnel.error.crashLoop".l10n
            Task { await OnDemandStore.shared.suspendRules() }
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
    }

    /// Load the saved manager, or create + save one on first launch.
    /// FlClash TunnelManagerStore.isManagedManager: pick the manager
    /// whose providerBundleIdentifier is OURS — loadAllFromPreferences
    /// returns EVERY VPN configuration on the device, and taking
    /// `.first` could return another app's manager (the user also
    /// runs Egern): startVPNTunnel on a disabled/foreign manager
    /// throws or starts the wrong tunnel, with nothing shown in the
    /// UI. That is the most likely cause of the silent start failure.
    /// `createIfMissing: false` never creates a configuration, so stopping or
    /// reading the status cannot bring up the system's VPN permission prompt.
    @MainActor
    func prepare(createIfMissing: Bool = true) async throws {
        if managerCache.current() != nil, !managerCache.needsReload {
            await syncOnDemandFromManager()
            // v0.2.174 (D4): launch heartbeat — the tunnel
            // status is known (manager already loaded).
            LaunchHeartbeat.mark("status-known")
            return
        }
        if let existing = try await managerCache.load() {
            // v0.2.105 rebrand: rename the EXISTING saved VPN
            // configuration so iOS Settings → VPN shows "Wayknot".
            // Idempotent and bounded; a failed rename is best-effort.
            var needsSave = false
            if existing.localizedDescription != Self.serverAddress {
                existing.localizedDescription = Self.serverAddress
                needsSave = true
            }
            if let proto = existing.protocolConfiguration as? NETunnelProviderProtocol,
               proto.serverAddress != Self.serverAddress {
                proto.serverAddress = Self.serverAddress
                existing.protocolConfiguration = proto
                needsSave = true
            }
            if needsSave {
                do {
                    try await Self.savePreferences(existing, operation: "saveToPreferences")
                } catch {
                    NSLog("TunnelManager: renaming VPN config to \(Self.serverAddress) failed: \(error)")
                }
            }
            await adoptSystemStatus(.found(existing))
            await syncOnDemandFromManager()
            LaunchHeartbeat.mark("status-known")
            return
        }
        guard createIfMissing else {
            await adoptSystemStatus(.missing)
            return
        }
        let created = NETunnelProviderManager()
        created.localizedDescription = Self.serverAddress
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.providerBundleID
        proto.serverAddress = Self.serverAddress
        Self.applyNetworkSwitches(to: proto)
        created.protocolConfiguration = proto
        created.isEnabled = true
        try await Self.savePreferences(created, operation: "saveToPreferences")
        managerCache.set(created)
        status = created.connection.status
        await syncOnDemandFromManager()
        LaunchHeartbeat.mark("status-known")
    }

    /// Start the system VPN. The extension's startTunnel boots the
    /// core; a failure there surfaces as a status change to
    /// .disconnected (the error itself is logged by the extension and
    /// written to vpn-startup.json — see readStartupDiagnostic).
    /// The pre-start sequence mirrors FlClash (NEHelper.start /
    /// TunnelCoordinator.reconcileRunningTunnel):
    ///  * wait out a disconnect in progress (up to 5 s) — starting
    ///    mid-disconnect throws;
    ///  * re-assert isEnabled + disconnectOnSleep=false and
    ///    save + reload preferences before every start — a manager
    ///    toggled off in Settings otherwise makes startVPNTunnel
    ///    throw .configurationDisabled with nothing shown in the UI;
    ///  * on a .configurationInvalid/.configurationStale error, drop
    ///    the cached manager, reload it fresh and retry once.
    /// On-Demand (v0.2.32, FlClash iOS parity): the rules are
    /// installed ONLY after startVPNTunnel succeeds — never before,
    /// so a failed start cannot arm an auto-restart loop — and
    /// only when the user opted in (the store defaults OFF; FlClash
    /// iOS never installs the rules at all). A synchronous throw
    /// suspends any installed rules. After the start call, the
    /// tunnel is confirmed: up to TunnelTiming.appStart, one automatic restart included, for .connected (FlClash
    /// waitForTunnelStatus); a .disconnected arrival throws the
    /// diagnostic error, and a timeout while still .connecting /
    /// .disconnecting / .invalid / .reasserting STOPS the tunnel
    /// and throws (D1 — a start that never reaches a terminal state
    /// is a failed start, never a silent success). The in-app core
    /// (AppCore, delay tests with the VPN off) is stopped first —
    /// two cores must never run at once.
    @MainActor
    func start() async throws {
        try await start(since: userStopGeneration)
    }

    /// 停过之后再启动。`generation` 是停之前读到的 `userStopGeneration`：用户在那之后
    /// 断开过，就抛出 startCancelled，不启动。
    @MainActor
    func start(since generation: Int) async throws {
        do {
            // In its own task, like the stop: see runToEnd.
            try await Task { @MainActor in
                try await self.startTunnel(manual: true, expectedStopGeneration: generation)
            }.value
        } catch let error as TunnelError {
            throw error
        } catch {
            throw failStart(error)
        }
    }

    /// Maps a system/NetworkExtension start error to a friendly message,
    /// records the raw domain/code in the diagnostics log, and updates
    /// lastError so the banner and card both show the same text.
    private func failStart(_ error: Error) -> TunnelError {
        let raw = TunnelStartFailurePresentation.rawDescription(for: error)
        AppCore.recordRepairAttempt("[\(ISO8601DateFormatter().string(from: Date()))] VPN 启动失败原始错误：\(raw)")
        NSLog("TunnelManager: VPN start failed: %@", raw)
        let message = TunnelStartFailurePresentation.message(for: error, localize: { $0.l10n })
        lastError = message
        return TunnelError.startFailed(message)
    }

    /// The shared start path. `manual: true` is a user-initiated
    /// start: it resets the zombie-restart budget, cancels any
    /// stale probe and clears the zombie notice. `manual: false`
    /// is the zombie auto-restart: it preserves
    /// zombieRestartAttempted so at most one auto-restart happens
    /// per manual start.
    @MainActor
    private func startTunnel(manual: Bool, expectedStopGeneration: Int? = nil) async throws {
        let startGeneration = expectedStopGeneration ?? userStopGeneration
        if !manual && userStopGeneration != startGeneration { return }
        let startToken = startWindow.begin()
        defer {
            startWindow.end(startToken)
            awaitingStart = false
        }
        startEndedUnexplained = false
        startWasRetried = false
        // 上一次在 App 以外断开时清规则的动作要先做完，不能清掉这次装上的。
        await systemStopCleanup?.value
        MemorySpikeDiagnostics.note("VPN 开始连接（关闭应用内核心）")
        if manual {
            zombieRestartAttempted = false
            zombieProbeTask?.cancel()
            zombieProbeTask = nil
            zombieRecoveryTask?.cancel()
            zombieRecoveryTask = nil
            zombieNotice = nil
        }
        try await prepare()
        guard userStopGeneration == startGeneration else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        guard let manager else {
            throw TunnelError.noManager
        }
        // S2 (config B2): make sure the shared files the extension
        // reads (dns.json / sniffer.json / general.json / tunnel.json
        // / mitm.json) exist before the core boots — a fresh install
        // without them makes the core run its own defaults (DNS
        // disabled) instead of the UI's. SettingsStore has no shared
        // instance, so a short-lived one loads the persisted
        // settings; ensureSharedFilesExist only writes files that
        // are missing, never overwrites existing ones.
        // v0.2.169: the file writes run on a background Task, not
        // the MainActor — startTunnel runs on the MainActor and a
        // fresh install writes several shared files here. The
        // short-lived store is created inside the detached Task,
        // so nothing non-Sendable crosses the boundary; the await
        // keeps the ordering (files exist before the core boots).
        // A fresh instance reads the same persisted settings
        // (every change autosaves to UserDefaults on the next
        // main-actor turn, so by tap time the values are current).
        await Task.detached { SettingsStore().ensureSharedFilesExist() }.value
        guard userStopGeneration == startGeneration else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        guard lifecycle.startRequested(manual: manual, expectedGeneration: startGeneration) else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        unexpectedDisconnect = false
        crashLoopActive = false
        reachedConnectedThisStart = false
        // The app-side core (delay tests) must be down before the
        // system VPN starts; two cores must never run at once.
        // v0.2.243: a full shutdown, not just stop() — the
        // listeners-only stop left the applied state resident in
        // the app process, so the app kept carrying the dead
        // in-app engine's memory while the tunnel ran.
        // (v0.2.249: the release is the session close in
        // shutdown(), not an engine.shutdown RPC — no such
        // method exists in the core registry.)
        MemorySpikeDiagnostics.note("VPN 开始连接：关闭应用内核心")
        await AppCore.shared.shutdown()
        // v0.2.251: mirror the app-home CA into the tunnel home
        // BEFORE the extension core boots and reads its CA — the
        // app home is the source of truth, so a newer app-home CA
        // (e.g. one generated while the VPN was off) overwrites
        // the tunnel's stale one. Best-effort: a failed mirror
        // changes nothing, and the tunnel reports the core's own
        // error if its CA is still missing.
        _ = AppCore.mirrorCAFiles()
        if manager.connection.status == .disconnecting {
            try await waitForStableStatus(manager: manager)
        }
        if [.connecting, .connected, .reasserting].contains(manager.connection.status) {
            return
        }
        guard userStopGeneration == startGeneration else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        do {
            // Re-check the user-stop generation after armManagerForStart
            // (which awaits a preferences save) and before startVPNTunnel.
            try await TunnelStartArmGate.armAndStart(
                expectedGeneration: startGeneration,
                currentGeneration: { self.userStopGeneration },
                arm: { try await self.armManagerForStart(manager) },
                issueStart: { try self.issueStart(manager) })
        } catch is TunnelStartArmGate.Cancelled {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        } catch {
            // A synchronous throw is a failed start: suspend any
            // installed rules so the system does not restart it.
            await OnDemandStore.shared.suspendRules()
            guard isRetryablePreferenceError(error) else {
                throw failStart(error)
            }
            // Stale/invalid saved configuration: reload it fresh and
            // retry once (FlClash startWithPreferenceRetry).
            AppCore.recordRepairAttempt("[\(ISO8601DateFormatter().string(from: Date()))] VPN 启动失败（可重试配置错误），重新加载配置：\(TunnelStartFailurePresentation.rawDescription(for: error))")
            self.manager = nil
            do {
                try await prepare()
            } catch {
                throw failStart(error)
            }
            guard let retryManager = self.manager else {
                throw failStart(error)
            }
            do {
                try await TunnelStartArmGate.armAndStart(
                    expectedGeneration: startGeneration,
                    currentGeneration: { self.userStopGeneration },
                    arm: { try await self.armManagerForStart(retryManager) },
                    issueStart: { try self.issueStart(retryManager) })
            } catch is TunnelStartArmGate.Cancelled {
                lastError = nil
                pendingStartFailureMessage = nil
                throw TunnelError.startCancelled
            } catch {
                await OnDemandStore.shared.suspendRules()
                throw failStart(error)
            }
        }
        // The start call only means the system accepted the start;
        // confirm the tunnel actually came up (FlClash
        // waitForTunnelStatus, simplified: no generation
        // machinery). On-Demand rules are installed only now — a
        // failed start never arms them.
        do {
            try await confirmTunnelUp(expectedGeneration: startGeneration)
        } catch TunnelError.startFailed(let message) {
            guard let restart = pendingRestart() else { throw TunnelError.startFailed(message) }
            try await restartInNewProcess(restart.signal, limit: restart.limit, expectedGeneration: startGeneration)
        }
        awaitingStart = false
        // v0.2.168: pre-arm readback — adopt a Settings change made
        // while the tunnel was up before re-installing the rules.
        // Every await is generation-guarded: a user stop that lands
        // while these run must win, and rules installed after the
        // stop must be withdrawn so iOS cannot restart the tunnel.
        let armOutcome = await TunnelOnDemandArmGate.armAfterConfirm(
            expectedGeneration: startGeneration,
            currentGeneration: { self.userStopGeneration },
            syncFromManager: { await self.syncOnDemandFromManager() },
            installRules: { await OnDemandStore.shared.installRulesIfNeeded() },
            suspendRules: { await OnDemandStore.shared.suspendRules() })
        guard armOutcome == .proceed else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        // The tunnel reports .connected — now verify the extension
        // core actually answers (zombie check, v0.2.96).
        launchZombieProbe()
    }

    /// Zombie probe (v0.2.97): 8 s grace for the extension core to
    /// finish booting, then up to THREE config.general probes 3 s
    /// apart. Only when ALL attempts fail is the tunnel a zombie.
    /// v0.2.96 probed once at 2 s and the call failed FAST (~1 s,
    /// not the 10 s timeout) — the extension answers an app
    /// message immediately with an error envelope while its core
    /// session is not open yet (PacketTunnelProvider
    /// handleAppMessage: `guard session != 0`, and the app-side
    /// startupID guard in drainMessages /
    /// performProviderMessage threw TunnelError.notRunning just as
    /// fast when the tunnel flapped between enqueue and drain), so a
    /// tunnel that was still booting was declared a zombie and the
    /// auto-restart disrupted it. v0.2.98 dropped the connectedAt
    /// identity check in drainMessages / performProviderMessage
    /// (the exact-Date comparison rejected live IPC whenever the
    /// tunnel flapped between enqueue and drain); startupID is now
    /// the only IPC-identity guard, and drainMessages waits up to
    /// 2 s for a still-.connecting tunnel to settle. A single fast
    /// failure must never decide this on its own. Success clears the notice; failure
    /// of all three attempts goes to handleZombieDetected(). Launched
    /// from startTunnel() after confirmTunnelUp AND from the status
    /// observer on every .connected (v0.2.101 — an On-Demand
    /// reconnect boots a core startTunnel never sees).
    @MainActor
    private func launchZombieProbe() {
        zombieProbeTask?.cancel()
        zombieProbeTask = nil
        zombieRecoveryTask?.cancel()
        zombieRecoveryTask = nil
        // v0.2.174 (D5): the probe loop runs DETACHED — its sleeps
        // and RPC awaits must never share the MainActor executor
        // with the UI. The RPC itself still hops to MainActor
        // inside sendProviderMessage (the IPC queue is
        // MainActor-guarded by design), but the probe's own
        // @Published writes (zombieNotice / banner) now land as
        // fresh MainActor jobs via MainActor.run, never as
        // continuations nested inside another MainActor job (e.g.
        // a Combine send delivery — the B1 nested-publish shape).
        zombieProbeTask = Task.detached { [weak self] in
            guard let self else { return }
            // 8 s grace: the tunnel reports .connected as soon as
            // the network settings are in, while the extension's
            // core session / RPC dispatcher may still be settling
            // (and on an auto-restart, confirmTunnelUp can return
            // on a stale .connected from the run being torn down).
            // Probing at 2 s caught it mid-boot.
            try? await self.sleep(8_000_000_000)
            guard !Task.isCancelled else { return }
            // Up to 3 attempts, 3 s apart. v0.2.101: each attempt
            // is bounded by the call's OWN deadline — 60 s for
            // config.* (timeoutForMethod), not the old 10 s sleep
            // race — so the worst case here is 8 + 60 + 3 + 60 +
            // 3 + 60 ≈ 194 s after connect before a zombie is
            // declared. That patience is the point: a call that
            // would answer at 11–60 s (queued behind a slow
            // provider.get, or a slow extension boot) is no longer
            // counted as a failure at 10 s. Silent all the while,
            // and the tunnel keeps proxying if it is healthy.
            // 途中 App 被挂起过的失败不算数：那是调用的期限在挂起时走完了。
            var failures = 0
            while failures < 3 {
                let probe = await self.probeNotingSuspension()
                if probe.answered {
                    await MainActor.run { self.zombieNotice = nil }
                    return
                }
                guard !Task.isCancelled else { return }
                if !probe.suspended { failures += 1 }
                if failures < 3 {
                    try? await self.sleep(3_000_000_000)
                    guard !Task.isCancelled else { return }
                }
            }
            // All attempts failed — but only declare a zombie while
            // the tunnel is still up; if it dropped on its own the
            // disconnect path owns the recovery, not the probe.
            guard !Task.isCancelled else { return }
            let stillConnected = await MainActor.run { self.status == .connected }
            guard stillConnected else { return }
            await Task { @MainActor in await self.handleZombieDetected() }.value
        }
    }

    /// A probe, and whether the app was suspended while it ran: a 1 s
    /// tick runs beside the call and notices the gap.
    private func probeNotingSuspension() async -> (answered: Bool, suspended: Bool) {
        let watch = Task.detached { [now, sleep] in
            var suspended = false
            while !Task.isCancelled {
                if await TunnelSuspension.sleep(1_000_000_000, now: now, sleep: sleep) > 0 { suspended = true }
            }
            return suspended
        }
        let answered = await probeExtensionCoreDetached()
        watch.cancel()
        return (answered, await watch.value)
    }

    /// One config.general call against the extension core, awaited
    /// directly — v0.2.101: NO 10 s sleep race any more. The call's
    /// own deadline is 60 s for config.* (timeoutForMethod), and
    /// the extension's sendRawJSONRPC default is 15 s; racing it
    /// against a 10 s sleep counted a call that would have
    /// answered at 11–60 s as a failure. The patience lives in
    /// launchZombieProbe (grace + retries) AND here (the full
    /// deadline). A fresh ConcordClient() is deliberate here, not
    /// a bug: the client holds no session — init only reads the
    /// persisted mode, and the live transport routes every call
    /// through TunnelManager.shared.sendProviderMessage, which
    /// re-acquires the system session per call — so a fresh
    /// instance is identical to any shared one, and a fast
    /// failure is the extension not being ready yet (see
    /// launchZombieProbe), not the client. Every attempt is
    /// logged to ZombieProbeDiagnostics (error text + queue depth
    /// + status + startupID match) — the v0.2.99 false positive
    /// was undiagnosable because this used to be
    /// `catch { return false }`.
    ///
    /// v0.2.174 (D5): the probe runs in the detached loops of
    /// launchZombieProbe / scheduleZombieRecoveryReprobe, never
    /// on MainActor — the class itself is not @MainActor, so
    /// this method is nonisolated by construction (no keyword
    /// needed). The RPC itself still hops to MainActor inside
    /// sendProviderMessage (the IPC queue is MainActor-guarded
    /// by design), but the diagnostics recording is
    /// fire-and-forget (a MainActor Task that never gates the
    /// verdict), so a blocked main thread can never stall the
    /// probe's result. The @Published write (zombieNotice) is
    /// done by the CALLER via MainActor.run. The first success
    /// also marks the D4 heartbeat.
    ///
    /// v0.2.197: core.stats FIRST. It takes no engine lock (it
    /// only reads memory stats + the TUN stack counters), so it
    /// answers even while the control plane is stuck behind a
    /// held `state` / `intent` lock (the zombie). config.general
    /// needs both locks and now fails fast with a lock-timeout
    /// error when one is stuck — so stats-ok + general-failed
    /// means "core alive, control plane lock-stuck", NOT "core
    /// dead". The old probe called config.general alone and
    /// reported both cases as the same "扩展未回复", which also
    /// fed the false restart.
    private func probeExtensionCoreDetached() async -> Bool {
        do {
            let _: ConcordCoreStats = try await ConcordClient().coreStats()
        } catch {
            let captured = error
            Task { @MainActor [weak self] in
                guard let self else { return }
                ZombieProbeDiagnostics.recordFailure(error: captured, queueDepth: self.messageQueue.count, status: self.status, startupIDMatch: self.startupIDMatchText())
            }
            return false
        }
        do {
            let _: ConcordGeneralState = try await ConcordClient().configGeneral()
            Task { @MainActor [weak self] in
                guard let self else { return }
                ZombieProbeDiagnostics.record("probe ok (queue \(self.messageQueue.count), status \(self.status), \(self.startupIDMatchText()))")
            }
            LaunchHeartbeat.markOnce("first-extension-rpc-ok")
            return true
        } catch {
            let captured = error
            // The core answered core.stats but not config.general:
            // the control plane is lock-stuck (the core's
            // lock-timeout error names the lock), not dead. Name it
            // in the record so the log distinguishes it from a dead
            // core instead of lumping both under "扩展未回复".
            let lockStuck = captured.localizedDescription.contains("lock held")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let note = lockStuck ? "控制面锁死（core.stats 通，config.general 锁超时）" : "core.stats 通，config.general 失败"
                ZombieProbeDiagnostics.recordFailure(error: captured, queueDepth: self.messageQueue.count, status: self.status, startupIDMatch: "\(self.startupIDMatchText())；\(note)")
            }
            return false
        }
    }

    /// A zombie was detected (all three probes failed). v0.2.101:
    /// BEFORE restarting or showing the final banner, look at the
    /// data plane — a fresh snapshot showing flowing traffic, live
    /// connections or a running engine means the core is alive and
    /// proxying, and the IPC probe failed for its own reasons
    /// (queue contention, startupID mismatch, session race). In
    /// that case do NOT restart and do NOT show the final banner
    /// (showing "核心无响应" while traffic flows, IMG_1276/1277,
    /// is the false positive this fix removes) — just keep
    /// re-probing via the recovery loop, which re-declares a
    /// zombie only when the data plane is dead too. v0.2.168: a
    /// probe that failed within 30 s of a status change is deferred
    /// first (handover window — the guard at the top of the
    /// function). Otherwise
    /// set the visible notice and, if the one auto-restart for
    /// this manual start is still unused, spend it: stop, then
    /// restart via the internal path (which preserves
    /// zombieRestartAttempted and launches a fresh probe). If the
    /// restart's probe also fails, this runs again with the flag
    /// already set and only sets the final error — never a second
    /// restart. After the final error, the repeating recovery
    /// re-probe clears the banner if the core has since answered
    /// (v0.2.97: the v0.2.96 banner went stale — traffic flowing
    /// and the IP showing while "VPN 核心无响应" stayed on
    /// screen).
    @MainActor
    private func handleZombieDetected() async {
        // v0.2.168: never spend the one auto-restart on a handover.
        // The probe fails fast while the tunnel is .reasserting
        // (drainMessages only waits out 2 s of it) and the
        // data-plane snapshots go stale while traffic stalls
        // (>10 s), so a flap can look exactly like a dead core. If
        // the last status change was <30 s ago, defer to the
        // recovery re-probe, which re-evaluates once the tunnel has
        // been stably .connected for 30 s — a real zombie is still
        // caught then, only ~15–30 s later, and the budget is never
        // spent on a healthy-but-flapping tunnel.
        if let changedAt = lastTunnelStatusChangeAt,
           Date().timeIntervalSince(changedAt) < 30 {
            ZombieProbeDiagnostics.record("probe failed ×3 within 30 s of a status change — handover window, NOT restarting, keep re-probing")
            zombieNotice = nil
            scheduleZombieRecoveryReprobe()
            return
        }
        let plane = dataPlaneAlive()
        if plane.alive {
            ZombieProbeDiagnostics.record("probe failed ×3 but data plane alive (\(plane.detail)) — NOT restarting, keep re-probing")
            zombieNotice = nil
            scheduleZombieRecoveryReprobe()
            return
        }
        ZombieProbeDiagnostics.record("zombie confirmed: probe failed ×3, data plane dead")
        guard !zombieRestartAttempted else {
            setFinalZombieError()
            return
        }
        zombieRestartAttempted = true
        zombieNotice = "tunnel.zombie.restarting".l10n
        let restartGeneration = userStopGeneration
        await stopForReconnect(from: "核心无响应自动重启")
        // 用户在停和启之间点了断开：用户必须优先，不再自动启动。
        guard userStopGeneration == restartGeneration else {
            zombieNotice = nil
            return
        }
        // stopForReconnect 不清掉提示；恢复“正在重启”提示。
        zombieNotice = "tunnel.zombie.restarting".l10n
        do {
            try await startTunnel(manual: false, expectedStopGeneration: restartGeneration)
            guard ZombieRestartGate.startSucceeded(
                canAutoStart: userStopGeneration == restartGeneration) else {
                zombieNotice = nil
                return
            }
        } catch {
            let cancelled: Bool
            if let tunnelError = error as? TunnelError, case .startCancelled = tunnelError {
                cancelled = true
            } else {
                cancelled = false
            }
            if ZombieRestartGate.shouldReportFinalError(cancelled: cancelled) {
                // The restart itself never came up; confirmTunnelUp
                // already set lastError — surface the final zombie text.
                setFinalZombieError()
            } else {
                zombieNotice = nil
            }
            return
        }
        // If the restart succeeded, its own probe (launched by
        // startTunnel) decides: success clears the notice, failure
        // re-enters here with the flag set and only sets the final
        // error above.
    }

    /// The final zombie error text, plus the (repeating) recovery
    /// re-probe that can clear it. Shared by both final-error
    /// paths (restart budget already spent, restart itself failed).
    /// lastError keeps the message as a record even if the banner
    /// is later cleared by the recovery re-probe.
    @MainActor
    private func setFinalZombieError() {
        let message = "tunnel.zombie.final".l10n
        zombieNotice = message
        lastError = message
        scheduleZombieRecoveryReprobe()
    }

    /// Repeated re-probes every ~15 s after the final zombie error
    /// (v0.2.101 — was one-shot): if the core answers now, the
    /// banner was stale (the tunnel recovered on its own) and is
    /// cleared. Never restarts anything itself — a re-detected
    /// zombie goes through handleZombieDetected, which owns the
    /// one-restart budget. Keeps going until the core answers,
    /// the tunnel really drops (status != .connected), or a manual
    /// stop / new manual start cancels this task. Each iteration
    /// re-checks the data plane: live traffic means the core is
    /// proxying and the probe is the thing that's wrong, so keep
    /// waiting instead of restarting a working tunnel.
    @MainActor
    private func scheduleZombieRecoveryReprobe() {
        zombieRecoveryTask?.cancel()
        // v0.2.174 (D5): detached, like launchZombieProbe — the
        // 15 s sleeps and the probes never sit on MainActor. The
        // 15 s is a GAP between completed probes, not a fixed
        // period: a probe may take up to its 60 s config.general
        // deadline, which stretches the cycle to ~75 s — the two
        // never overlap or fight each other.
        zombieRecoveryTask = Task.detached { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                let connected = await MainActor.run { self.status == .connected }
                guard connected else { return }
                let probe = await self.probeNotingSuspension()
                if probe.answered {
                    await MainActor.run { self.zombieNotice = nil }
                    return
                }
                guard !Task.isCancelled else { return }
                if probe.suspended { continue }
                let stillConnected = await MainActor.run { self.status == .connected }
                guard stillConnected else { return }
                // Still no IPC answer: only re-declare a zombie
                // when the data plane is dead too.
                let alive = self.dataPlaneAlive().alive
                if !alive {
                    await Task { @MainActor in await self.handleZombieDetected() }.value
                    return
                }
                ZombieProbeDiagnostics.record("recovery re-probe: core still silent, data plane alive — keep waiting")
            }
        }
    }

    // MARK: 用户在 App 以外断开

    /// 已经算进 `userStopGeneration` 的那次启动。
    private var notedStopID: String?
    /// App 自己停掉的那次启动。系统把 App 的停止也记成“用户停止”，靠编号区分。
    private var ownStopIDs: Set<String> = []
    /// 用户在 App 以外断开后，正在清掉的按需规则。
    private var systemStopCleanup: Task<Void, Never>?

    /// 用户在系统设置、控制中心等 App 以外的地方断开，也算进 `userStopGeneration`。
    /// 只看扩展记录里的停止原因；每次启动只算一次。
    private func noteSystemUserStop() {
        guard let record = startupRecord(), let stoppedAt = record.stoppedAt,
              TunnelStopReason.isUser(record.stopReason), record.id != notedStopID,
              // App 发出过启动时，只认那一次的记录，或在它之后由系统启动又被停掉的。
              record.id == currentStartupID || stoppedAt > startIssuedAt else { return }
        notedStopID = record.id
        guard !ownStopIDs.contains(record.id) else { return }
        lifecycle.userStop(statusIsActive: isRunning)
        systemStopCleanup = Task { @MainActor in
            // 和 App 内断开一样清掉按需规则，否则系统马上又会连上。有“不自动连接”的 Wi-Fi 时
            // 不清：连上那个 Wi-Fi 也会让系统断开 VPN，分不出是不是用户。
            let store = OnDemandStore.shared
            guard store.excludedSSIDs.allSatisfy(store.directSSIDs.contains) else { return }
            await store.suspendRules()
        }
    }

    /// App 发出的停止都从这里走。
    private func issueOwnStop(source: String) {
        // 用户可能刚刚已经自己断开：先算上，再登记这次是 App 停的。
        noteSystemUserStop()
        ownStopIDs = Set([startupRecord()?.id, currentStartupID].compactMap { $0 })
        recordOwnStop(source: source)
        manager?.connection.stopVPNTunnel()
    }

    /// 系统把 App 的停止和用户在设置里断开记成同一个原因，靠这份记录区分。
    /// 只写固定的来源文字和数字，不写地址、节点名。写不进去不影响停止。
    private func recordOwnStop(source: String) {
        guard let file = ConfigStore.sharedFileURL(name: TunnelAppStopRecord.fileName) else { return }
        let at = now()
        let record = TunnelAppStopRecord(
            at: at, source: source, startupID: currentStartupID, status: manager?.connection.status.rawValue,
            suspendedSeconds: lastSuspension.map { Int($0.seconds) },
            secondsSinceResume: lastSuspension.map { Int(at.timeIntervalSince($0.at)) },
            secondsSinceActive: becameActiveAt.map { Int(at.timeIntervalSince($0)) })
        let records = Array((TunnelAppStopRecord.load(from: file) + [record]).suffix(TunnelAppStopRecord.limit))
        try? JSONEncoder().encode(records).write(to: file, options: .atomic)
    }

    /// 最近一次发现的挂起（恢复的时间、挂起多久）和最近一次回到前台，只用于停止记录。
    private var lastSuspension: (at: Date, seconds: TimeInterval)?
    private var becameActiveAt: Date?

    private func noteSuspension(_ seconds: TimeInterval) {
        lastSuspension = (now(), seconds)
    }

    private func startupRecord() -> TunnelStartupDiagnosticRecord? {
        ConfigStore.sharedFileURL(name: TunnelStartupDiagnosticRecord.fileName)
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(TunnelStartupDiagnosticRecord.self, from: $0) }
    }

    /// 自动重试、回滚和恢复按需规则之前都要问这里。
    /// 启动失败而扩展没有交代原因时（记录没写成，或被系统直接结束）也不行：那可能就是用户
    /// 断开的。宁可少连一次，让用户自己点重试。
    @MainActor
    func mayRestart(since generation: Int) -> Bool {
        userStopGeneration == generation && !startEndedUnexplained
    }

    /// 同上，而且这次启动里还没有自动重试过。
    @MainActor
    func mayRetryStart(since generation: Int) -> Bool {
        mayRestart(since: generation) && !startWasRetried
    }

    // MARK: 扩展换进程后的自动重试

    private var startEndedUnexplained = false
    private var startWasRetried = false
    /// 正在等一次启动的结果；只有这时才可能自动重试。
    private var awaitingStart = false
    private var startIssuedAt = Date.distantPast
    /// 当前这一次启动等到什么时候。
    private var attemptDeadline = Date.distantPast
    /// 整个启动（含一次自动重试）的截止时间。
    private var startDeadline = Date.distantPast

    /// 从真正发出启动时算起：保存系统 VPN 设置可能要好几秒，不能占用扩展的时间。
    private func issueStart(_ manager: NETunnelProviderManager, attempt: Int = 1,
                            limit: TimeInterval = TunnelTiming.extensionStart) throws {
        startIssuedAt = now()
        attemptDeadline = startIssuedAt.addingTimeInterval(limit + TunnelTiming.appMargin)
        if attempt == 1 { startDeadline = startIssuedAt.addingTimeInterval(TunnelTiming.appStart) }
        awaitingStart = true
        guard !Self.activeStatuses.contains(manager.connection.status) else {
            // 按需连接刚刚先启动了：等它的结果，不再启动第二次。编号由扩展决定。
            currentStartupID = nil
            return
        }
        // A fresh startupID per run, passed to the extension so the
        // diagnostic record can be correlated by ID (FlClash).
        let startupID = UUID().uuidString
        currentStartupID = startupID
        try manager.connection.startVPNTunnel(options: [
            TunnelStartOption.id: startupID as NSString,
            TunnelStartOption.attempt: NSNumber(value: attempt),
            TunnelStartOption.limit: NSNumber(value: limit),
        ])
    }

    /// 刚才的启动失败后要不要由新进程再来一次。只有扩展因卡死换了进程，或请求交给了
    /// 正在退出的旧进程，才需要；每次启动最多一次，而且时间要够。
    private func pendingRestart() -> (signal: TunnelExitSignal.Restart, limit: TimeInterval)? {
        guard awaitingStart, !startWasRetried, let startupID = currentStartupID,
              let limit = TunnelExitSignal.restartLimit(remaining: startDeadline.timeIntervalSince(now())) else { return nil }
        let exitedAt = ConfigStore.sharedFileURL(name: TunnelExitSignal.markerFileName)
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap(TimeInterval.init)
        return TunnelExitSignal.restart(startupID: startupID, record: startupRecord(),
                                        exitedAt: exitedAt.map(Date.init(timeIntervalSince1970:)),
                                        issuedAt: startIssuedAt).map { ($0, limit) }
    }

    /// 等旧进程结束，再启动一次。用户期间断开则不再启动。
    @MainActor
    private func restartInNewProcess(_ signal: TunnelExitSignal.Restart, limit: TimeInterval,
                                     expectedGeneration: Int) async throws {
        startWasRetried = true
        lastError = nil
        try await sleep(UInt64(TunnelTiming.oldProcessWait * 1_000_000_000))
        guard userStopGeneration == expectedGeneration else {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        guard let manager else { throw TunnelError.noManager }
        lastError = nil
        unexpectedDisconnect = false
        do {
            try issueStart(manager, attempt: signal == .stuck ? 2 : 1, limit: limit)
        } catch {
            await OnDemandStore.shared.suspendRules()
            throw failStart(error)
        }
        try await confirmTunnelUp(expectedGeneration: expectedGeneration)
    }

    /// 内部重连失败后恢复按需规则（失败的启动会把它清掉），这样系统之后还能把
    /// VPN 拉起来。用户已经断开，或不能排除是用户断开时，不恢复。
    @MainActor
    func restoreOnDemandAfterFailedReconnect(expectedGeneration: Int) async {
        // 失败的启动在状态变成已断开时会自己清一次规则，要排在它后面再装回去。
        await TunnelStopWaiter.waitUntilDisconnected(timeout: 2, now: now, sleep: sleep) { [weak self] in
            self?.status == .disconnected
        }
        guard mayRestart(since: expectedGeneration) else { return }
        await OnDemandStore.shared.suspendRules()
        _ = await TunnelOnDemandArmGate.armAfterConfirm(
            expectedGeneration: expectedGeneration,
            currentGeneration: { self.userStopGeneration },
            syncFromManager: {},
            installRules: { await OnDemandStore.shared.installRulesIfNeeded(whileStopped: true) },
            suspendRules: { await OnDemandStore.shared.suspendRules() })
    }

    /// Waits until `attemptDeadline` (TunnelTiming) for .connected after
    /// startVPNTunnel succeeded (FlClash waitForTunnelStatus).
    /// Decides only on a terminal state: .connected returns,
    /// .disconnected throws the startup diagnostic. A timeout while
    /// still .connecting / .disconnecting / .invalid / .reasserting
    /// is a FAILED start, not a slow one (D1): the tunnel is
    /// stopped so it cannot sit in .connecting forever showing
    /// "运行中", and a real error is thrown (D6 — ProxyStore.toggle
    /// turns the throw into proxyStore.startError, and lastError /
    /// pendingStartFailureMessage carry it to the Dashboard banner).
    @MainActor
    private func confirmTunnelUp(expectedGeneration: Int) async throws {
        var sawConnecting = false
        // 报错里写的时限：不含下面按挂起时间顺延的部分。
        let limit = attemptDeadline.timeIntervalSince(startIssuedAt)
        while now() < attemptDeadline {
            if userStopGeneration != expectedGeneration {
                lastError = nil
                pendingStartFailureMessage = nil
                throw TunnelError.startCancelled
            }
            let current = manager?.connection.status ?? status
            let signal: TunnelConfirmStatus
            switch current {
            case .connected: signal = .connected
            case .connecting: signal = .connecting
            case .disconnected: signal = .disconnected
            case .disconnecting: signal = .disconnecting
            case .reasserting: signal = .reasserting
            case .invalid: signal = .invalid
            @unknown default: signal = .invalid
            }
            if signal == .connecting || signal == .reasserting { sawConnecting = true }
            switch TunnelConfirmGate.decide(
                status: signal, sawConnecting: sawConnecting,
                unexpectedDisconnect: unexpectedDisconnect,
                generationMatches: userStopGeneration == expectedGeneration) {
            case .connected:
                lastError = nil
                pendingStartFailureMessage = nil
                return
            case .cancelled:
                lastError = nil
                pendingStartFailureMessage = nil
                throw TunnelError.startCancelled
            case .failed:
                let record = startupRecord()
                startEndedUnexplained = pendingRestart() == nil
                    && !(record?.id == currentStartupID && (record?.endedByExtension == true || record?.stoppedAt != nil))
                let message = lastStartupDiagnostic()
                    ?? "tunnel.error.startFailedIncomplete".l10n
                lastError = message
                captureLastDisconnectError()
                throw TunnelError.startFailed(message)
            case .wait:
                break
            }
            // 挂起期间可能早就连上了，刚恢复时读到的还可能是旧状态：期限顺延，接着等。
            let lost = await TunnelSuspension.sleep(200_000_000, now: now, sleep: sleep)
            try Task.checkCancellation()
            if lost > 0 {
                noteSuspension(lost)
                attemptDeadline += lost
                startDeadline += lost
            }
        }
        if userStopGeneration != expectedGeneration {
            lastError = nil
            pendingStartFailureMessage = nil
            throw TunnelError.startCancelled
        }
        let message = String(format: "tunnel.error.startTimeout".l10n, "\(Int(limit))")
        lastError = message
        pendingStartFailureMessage = message
        // 时间已经用完，调用方也不要再自动重试。
        startWasRetried = true
        issueOwnStop(source: "启动确认超时")
        throw TunnelError.startFailed(message)
    }

    /// Apply the six iOS-only NETunnelProviderProtocol switches
    /// (C2) from the saved settings onto a protocol. The saved
    /// defaults match the system defaults, so a user who never
    /// touches them sees no change. Called when the protocol is
    /// created (prepare) AND before every start (armManagerForStart),
    /// so a toggle takes effect on the next VPN start even with an
    /// already-saved manager. Pure NE API, core-independent.
    private static func applyNetworkSwitches(to proto: NETunnelProviderProtocol) {
        let settings = SettingsStore()
        proto.includeAllNetworks = settings.includeAllNetworks
        proto.excludeLocalNetworks = settings.excludeLocalNetworks
        proto.excludeAPNs = settings.excludeAPNs
        proto.excludeCellularServices = settings.excludeCellularServices
        proto.enforceRoutes = settings.enforceRoutes
        // excludeDeviceCommunication is iOS 17.4+ only; on 17.0–17.3
        // it stays at the system default (the app targets 17.0).
        if #available(iOS 17.4, *) {
            proto.excludeDeviceCommunication = settings.excludeDeviceCommunication
        }
    }

    /// isEnabled + disconnectOnSleep + save + reload, the FlClash
    /// pre-start arming. A save failure throws (the start must not
    /// proceed on a manager the system will reject); a reload
    /// failure is tolerated — the in-memory manager is still usable.
    @MainActor
    private func armManagerForStart(_ manager: NETunnelProviderManager) async throws {
        // Another VPN app may have disabled our configuration since the
        // manager was cached; read it again once per start.
        try? await Self.loadPreferences(manager, operation: "loadFromPreferences")
        let proto = manager.protocolConfiguration as? NETunnelProviderProtocol
        let switchesAlreadyMatch = proto.map { Self.networkSwitchesMatch($0) } ?? false
        let needsSave = !manager.isEnabled || proto?.disconnectOnSleep != false || !switchesAlreadyMatch
        if needsSave {
            manager.isEnabled = true
            proto?.disconnectOnSleep = false
            if let proto { Self.applyNetworkSwitches(to: proto) }
            try await Self.savePreferences(manager, operation: "saveToPreferences")
            try? await Self.loadPreferences(manager, operation: "loadFromPreferences")
        }
        let connection = manager.connection
        status = connection.status
    }

    private static func networkSwitchesMatch(_ proto: NETunnelProviderProtocol) -> Bool {
        let settings = SettingsStore()
        if proto.includeAllNetworks != settings.includeAllNetworks { return false }
        if proto.excludeLocalNetworks != settings.excludeLocalNetworks { return false }
        if proto.excludeAPNs != settings.excludeAPNs { return false }
        if proto.excludeCellularServices != settings.excludeCellularServices { return false }
        if proto.enforceRoutes != settings.enforceRoutes { return false }
        if #available(iOS 17.4, *) {
            if proto.excludeDeviceCommunication != settings.excludeDeviceCommunication { return false }
        }
        return true
    }

    /// Bounded preference saves/loads: a callback that never arrives
    /// throws a clear error and leaves the cache stale so the next
    /// attempt reloads instead of hanging forever.
    private static func savePreferences(_ manager: NETunnelProviderManager, operation: String) async throws {
        let _: Void = try await TunnelCallbackTimeout.run(
            timeout: 12, operation: operation,
            timeoutError: { TunnelError.systemCallbackTimedOut($0, $1) }
        ) { done in
            manager.saveToPreferences { error in
                if let error { done(.failure(error)) } else { done(.success(())) }
            }
        }
    }

    private static func loadPreferences(_ manager: NETunnelProviderManager, operation: String) async throws {
        let _: Void = try await TunnelCallbackTimeout.run(
            timeout: 12, operation: operation,
            timeoutError: { TunnelError.systemCallbackTimedOut($0, $1) }
        ) { done in
            manager.loadFromPreferences { error in
                if let error { done(.failure(error)) } else { done(.success(())) }
            }
        }
    }

    private static func onDemandSignature(enabled: Bool, rules: [NEOnDemandRule]) -> String {
        guard enabled else { return "off|" }
        let body = rules.map { rule in
            let ssids = (rule.ssidMatch ?? []).sorted().joined(separator: ",")
            return "\(rule.action.rawValue):\(ssids)"
        }.joined(separator: ";")
        return "on|\(body)"
    }

    /// Waits for a disconnect in progress before starting, longer than the
    /// extension may take to stop (TunnelTiming).
    @MainActor
    private func waitForStableStatus(manager: NETunnelProviderManager) async throws {
        var deadline = now().addingTimeInterval(TunnelTiming.appStop)
        var status = manager.connection.status
        while status == .disconnecting && now() < deadline {
            let lost = await TunnelSuspension.sleep(100_000_000, now: now, sleep: sleep)
            try Task.checkCancellation()
            if lost > 0 {
                noteSuspension(lost)
                deadline += lost
            }
            status = manager.connection.status
        }
        guard status != .disconnecting else {
            lastError = TunnelError.transitionTimedOut.localizedDescription
            throw TunnelError.transitionTimedOut
        }
    }

    /// FlClash NEHelper/TunnelManagerStore: only .configurationInvalid
    /// and .configurationStale are worth retrying with a fresh load.
    private func isRetryablePreferenceError(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NEVPNErrorDomain,
              let code = NEVPNError.Code(rawValue: error.code) else { return false }
        switch code {
        case .configurationInvalid, .configurationStale:
            return true
        default:
            return false
        }
    }

    /// The extension's startup stages (FlClash TunnelStartupDiagnostic):
    /// vpn-startup.json in the App Group, fresh within 1 h AND
    /// matching this run's startupID (the extension adopts the ID
    /// passed in startVPNTunnel(options:); FlClash requires
    /// record.id == id as well as freshness). v0.2.169: the window
    /// was 180 s — the 168 freeze's record was 9 minutes old at
    /// export and was dropped. Records older than 180 s are
    /// labelled with their age (see below). Returns a one-line
    /// "stage: detail" string, or nil when there is no recent
    /// startup record for this run — used by the Dashboard's
    /// unexpected-disconnect banner so an extension-side failure
    /// shows its stage instead of a generic message.
    /// System error is separate from extension records, including early launch failures.
    @Published private(set) var lastSystemDisconnectError: String?

    func captureLastDisconnectError() {
        let requestedStartupID = currentStartupID
        manager?.connection.fetchLastDisconnectError { [weak self] error in
            guard let error else { return }
            let ns = error as NSError
            let detail = "\(ns.localizedDescription) [\(ns.domain):\(ns.code)]"
            Task { @MainActor in
                guard let self, self.currentStartupID == requestedStartupID,
                      self.manager?.connection.status != .connected else { return }
                self.lastSystemDisconnectError = detail
            }
        }
    }

    func lastStartupDiagnostic() -> String? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ConfigStore.appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent("vpn-startup.json")),
              let record = try? JSONDecoder().decode(TunnelStartupDiagnosticRecord.self, from: data),
              // v0.2.169: the freshness window is 1 hour, not 180 s.
              // The 168 VPN-start freeze's record was 9 minutes old
              // when the user exported the log, so the 180 s window
              // dropped the one record that mattered. The startupID
              // correlation below is still the guard against another
              // run's record; a record older than 180 s is shown
              // with its age so the banner/export cannot mistake it
              // for a fresh failure.
              Date().timeIntervalSince(record.date) < 3600,
              // Correlate by ID when this run has one; a record from
              // an older run (different ID) is not this run's error.
              currentStartupID == nil || record.id == currentStartupID else { return nil }
        var base: String
        if let detail = record.detail, !detail.isEmpty {
            base = String(format: "tunnel.diag.withStage".l10n, record.stage, detail)
        } else {
            base = String(format: "tunnel.diag.stageOnly".l10n, record.stage)
        }
        let age = Date().timeIntervalSince(record.date)
        if age > 180 {
            base += String(format: "tunnel.diag.age".l10n, "\(Int(age / 60))")
        }
        // v0.2.96: append the extension's step trail when present,
        // so LogStore's "== VPN 启动诊断 ==" export shows it.
        if let steps = record.steps, !steps.isEmpty {
            return base + "\n" + steps.joined(separator: "\n")
        }
        return base
    }

    /// The extension's vpn-startup.json record, fresh within 180 s,
    /// or nil when there is no recent record for this run.
    /// Deliberately NOT extended to the 1 h window of
    /// lastStartupDiagnostic (v0.2.169): this record drives the
    /// startupID re-sync, and adopting a stale ID would make every
    /// IPC call throw notRunning. Only the display/export path
    /// keeps old records.
    private func extensionStartupRecord() -> TunnelStartupDiagnosticRecord? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ConfigStore.appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent("vpn-startup.json")),
              let record = try? JSONDecoder().decode(TunnelStartupDiagnosticRecord.self, from: data),
              Date().timeIntervalSince(record.date) < 180 else { return nil }
        return record
    }

    /// Adopt the extension's actually-adopted startupID (v0.2.101).
    /// The app only learns a startupID in startTunnel(); when the
    /// system / On-Demand restarts the extension on its own, the
    /// extension mints a new one (PacketTunnelProvider
    /// startTunnel, options without startupID) and every IPC call
    /// throws notRunning until the app re-syncs. Called from the
    /// drainMessages catch when IPC threw notRunning while the
    /// tunnel is .connected. A no-op when there is no fresh record
    /// or the IDs already agree.
    private func resyncStartupIDFromExtension() {
        guard let record = extensionStartupRecord(),
              record.id != currentStartupID else { return }
        let old = currentStartupID.map { String($0.prefix(8)) } ?? "nil"
        currentStartupID = record.id
        ZombieProbeDiagnostics.record("startupID re-sync: app \(old) → ext \(String(record.id.prefix(8))) (extension restarted on its own)")
    }

    /// The startupID comparison for the probe log: the app's
    /// currentStartupID against the extension's adopted ID in
    /// vpn-startup.json. "match" / "MISMATCH" / "unknown" (no
    /// fresh extension record) — the mismatch is what makes every
    /// IPC call throw notRunning after an On-Demand restart.
    private func startupIDMatchText() -> String {
        let app = currentStartupID.map { String($0.prefix(8)) } ?? "nil"
        guard let record = extensionStartupRecord() else {
            return "startupID app=\(app) ext=unknown"
        }
        let ext = String(record.id.prefix(8))
        if record.id == currentStartupID {
            return "startupID match (\(app))"
        }
        return "startupID MISMATCH app=\(app) ext=\(ext)"
    }

    /// The extension's vpn-diagnostics.json startedAt (audit D4):
    /// the tunnel's real start time, written when the tunnel comes
    /// up and refreshed on the watchdog tick (30 s). The app reads
    /// it so the Dashboard uptime survives an app restart while the
    /// VPN is running, instead of restarting from zero. Nil when
    /// there is no fresh record (updated within 180 s) or the
    /// tunnel is stopped (startedAt is null then).
    /// - Parameter notBefore: v0.2.118 (Job 6): when the app
    ///   observed a tunnel start at/after this time, only accept a
    ///   record from that run. The extension writes startedAt when
    ///   the tunnel comes up, a few seconds before the app observes
    ///   .connected, so a record up to 30 s before the transition
    ///   still belongs to this run — but the previous run's
    ///   startedAt (minutes earlier, still inside the 180 s
    ///   freshness window) does not, and reading it at the new
    ///   run's start showed the old uptime instead of 0
    ///   (v0.2.117 on-device). Nil keeps the old behaviour (D4:
    ///   the tunnel was already up when the app launched, so any
    ///   fresh record is this run's). Residual edge: a stop/start
    ///   within 30 s can still pass the previous run's record —
    ///   the diagnostics file carries no run id to match against.
    /// One tunnel run as the extension recorded it (v0.2.128 item
    /// 6): the start time plus the run's startupId. The startupId
    /// is the run id the v0.2.118 comment said the file lacked —
    /// the extension has written it all along (writeVPNDiagnostics),
    /// it just was never read. Matching it disambiguates a stale
    /// previous-run record from the current run's, so a stop/start
    /// within 30 s no longer passes the old record.
    struct TunnelRun {
        let startedAt: Date
        let startupId: String?
    }

    /// v0.2.169: async — the vpn-diagnostics.json read runs on a
    /// background Task, not the MainActor. The old sync read ran
    /// on the main thread from the Dashboard's 1 s loop
    /// (correctUptimeFromFile, every tick) and from refresh/appear
    /// — synchronous disk I/O in the post-connect path, the same
    /// class of call the 168 freeze investigation moved off the
    /// main thread. The 180 s freshness is UNCHANGED: the uptime
    /// logic depends on it (a stale record must not resurrect a
    /// previous run's uptime — v0.2.117).
    func readTunnelRun(notBefore: Date? = nil) async -> TunnelRun? {
        await Task.detached { TunnelManager.readTunnelRunSync(notBefore: notBefore) }.value
    }

    /// The vpn-diagnostics.json read itself, on whatever thread
    /// calls it (the detached Task above). Pure file I/O, no
    /// state — safe to run off the main thread.
    private nonisolated static func readTunnelRunSync(notBefore: Date? = nil) -> TunnelRun? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ConfigStore.appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent("vpn-diagnostics.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let startedMs = json["startedAt"] as? Int64,
              let updatedMs = json["updatedAt"] as? Int64,
              Date().timeIntervalSince1970 * 1000 - Double(updatedMs) < 180_000 else { return nil }
        let started = Date(timeIntervalSince1970: TimeInterval(startedMs) / 1000)
        if let notBefore, started < notBefore.addingTimeInterval(-30) { return nil }
        return TunnelRun(startedAt: started, startupId: json["startupId"] as? String)
    }

    func readTunnelStartedAt(notBefore: Date? = nil) async -> Date? {
        await readTunnelRun(notBefore: notBefore)?.startedAt
    }

    /// Reads the extension's tun-restart-needed.json (config B1):
    /// written when a live config change killed the TUN runner and
    /// the extension could not restart it, deleted on the next
    /// successful start / restart / stop. No expiry is applied —
    /// the file's lifecycle is the deletion, so a present file
    /// means the running tunnel's data plane is down right now.
    /// Called by the Dashboard on appear / pull-refresh.
    /// v0.2.169: async — the file read runs on a background Task,
    /// not the MainActor. The old sync read ran on the main queue
    /// inside the NEVPNStatusDidChange observer at every
    /// .connected, i.e. inside the ~1 s window where the 168
    /// VPN-start freeze parked the main thread. A small file read
    /// is normally microseconds, but it is still synchronous disk
    /// I/O on the main thread, so it moves off.
    func checkTunRestartNeeded() async {
        let reason = await Task.detached { TunnelManager.readTunRestartNeededReason() }.value
        await setTunRestartNeeded(reason)
    }

    /// The tun-restart-needed.json file read, on whatever thread
    /// calls it (the detached Task above). Pure file I/O, no
    /// state — safe to run off the main thread.
    private nonisolated static func readTunRestartNeededReason() -> String? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ConfigStore.appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent("tun-restart-needed.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reason = json["reason"] as? String, !reason.isEmpty else {
            return nil
        }
        return reason
    }

    /// The @Published write, always on the MainActor.
    @MainActor private func setTunRestartNeeded(_ reason: String?) {
        tunRestartNeeded = reason
    }

    /// Stop the system VPN. The extension's stopTunnel tears down the
    /// core (tun.stop -> engine.stop -> close session). An explicit
    /// stop MUST win over On-Demand: the installed rules are
    /// suspended first (v0.2.32 — the v0.2.31 "VPN 关不了" bug was
    /// that stop() never cleared them, so iOS restarted the tunnel
    /// immediately). Then wait briefly for a terminal status
    /// (FlClash reconcileStoppedTunnel).
    @MainActor
    func stop() async {
        await stop(from: "关闭 VPN（开关、快捷指令或链接）")
    }

    /// `source` 只写进停止记录。
    @MainActor
    func stop(from source: String) async {
        lifecycle.userStop(statusIsActive: status == .connected || status == .connecting || status == .reasserting)
        await runToEnd { await self.stopTunnel(source: source) }
    }

    /// Internal reconnect / auto-restart stop: does not count as a user
    /// disconnect (nor an unexpected drop) while it is in progress. A user
    /// tapping disconnect during the gap still wins through
    /// `userStopGeneration`. When the stop will not be followed by a start
    /// (the last network was switched off), it is recorded as a normal close.
    @MainActor
    func stopForReconnect(willRestart: Bool) async {
        await stopForReconnect(willRestart: willRestart, from: "网络设置或 Tailscale 登录引起的重连")
    }

    @MainActor
    func stopForReconnect(willRestart: Bool = true, from source: String) async {
        let generation = userStopGeneration
        lifecycle.stopForReconnect(willRestart: willRestart)
        await runToEnd {
            await self.stopTunnel(source: source)
            // The VPN is still up, so the caller will not restart it. Put the
            // On-Demand rules back that stopTunnel() cleared, unless the user
            // disconnected meanwhile.
            if willRestart, self.isRunning, self.userStopGeneration == generation {
                await OnDemandStore.shared.installRulesIfNeeded()
            }
        }
    }

    /// 改了设置之后重启 VPN。用户在途中断开就停在断开，抛出 startCancelled。
    @MainActor
    func restart() async throws {
        let generation = userStopGeneration
        await stopForReconnect(from: "设置变更后重启")
        guard !isRunning else { throw TunnelError.transitionTimedOut }
        try await start(since: generation)
    }

    /// Runs a stop or start in its own task: the caller's cancellation (a
    /// page that went away) must not leave the VPN halfway.
    @MainActor
    private func runToEnd(_ work: @escaping @MainActor () async -> Void) async {
        await Task { @MainActor in await work() }.value
    }

    @MainActor
    private func stopTunnel(source: String) async {
        try? await prepare(createIfMissing: false)
        zombieProbeTask?.cancel()
        zombieProbeTask = nil
        zombieRecoveryTask?.cancel()
        zombieRecoveryTask = nil
        zombieNotice = nil
        unexpectedDisconnect = false
        crashLoopActive = false
        rapidDropCount = 0
        rapidDropWindowStart = nil
        await OnDemandStore.shared.suspendRules()
        issueOwnStop(source: source)
        // Best-effort wait for a terminal status, longer than the extension
        // may take (TunnelTiming); the stop itself is already issued, so a
        // timeout is not an error.
        await TunnelStopWaiter.waitUntilDisconnected(timeout: TunnelTiming.appStop, now: now, sleep: sleep,
                                                     suspended: { self.noteSuspension($0) }) { [weak self] in
            self?.status == .disconnected
        }
        if status != .disconnected {
            lifecycle.reconnectStopTimedOut()
        }
    }

    /// On-Demand readback (v0.2.168): the manager is the live truth
    /// for what the system will do, but a bare "manager off" must not
    /// wipe the standing preference — our own suspendRules() also
    /// leaves it off on every stop. The watermark in OnDemandStore
    /// (the manager state WE last wrote) disambiguates: live ==
    /// watermark → no external change, keep the preference; live !=
    /// watermark → the user changed it in Settings, adopt it. An
    /// enabled manager with no rules evaluates to nothing, so it
    /// does not count as "on" for the next start's install. The
    /// adoption goes through `store.enabled`, so the autosave sink
    /// propagates it (install / clear) like any in-app edit.
    /// Called from prepare(), on every .connected, and after
    /// confirmTunnelUp before installRulesIfNeeded — the last one is
    /// the pre-arm readback, so a Settings change made while the
    /// tunnel was up is honoured instead of re-armed.
    /// LIMIT, stated honestly: a Settings toggle made while the VPN
    /// is STOPPED changes nothing observable (the manager is already
    /// off with empty rules, exactly our suspend state), so it cannot
    /// be detected from here — the standing in-app preference is
    /// re-armed on the next manual start. Turn it off in the app
    /// (Tools → 按需连接） to change the standing preference.
    @MainActor
    func syncOnDemandFromManager() async {
        guard let live = (try? await managerCache.ensureLoadedIfAvailable()) ?? nil else { return }
        let store = OnDemandStore.shared
        guard let lastEnabled = store.lastManagerEnabled,
              let lastEmpty = store.lastManagerRulesEmpty else { return }
        let currentEnabled = live.isOnDemandEnabled
        let currentEmpty = live.onDemandRules?.isEmpty ?? true
        guard currentEnabled != lastEnabled || currentEmpty != lastEmpty else { return }
        let adopted = currentEnabled && !currentEmpty
        store.noteManagerWrite(enabled: currentEnabled, rulesEmpty: currentEmpty)
        if adopted != store.enabled {
            store.enabled = adopted
        }
    }

    /// Install (or clear) the on-demand rules on the saved VPN
    /// manager (FlClash: On-Demand, exclude SSIDs). One disconnect
    /// rule per DISCONNECT SSID — excluded but not direct (fork
    /// SharedStateStore.disconnectSSIDs) — then a connect rule for
    /// every other network; rule order matters, disconnect first. A
    /// direct SSID must NOT get a disconnect rule: the tunnel has to
    /// stay up on it so the extension's SsidDirectController can
    /// switch the core to direct mode. With no excluded SSIDs the
    /// single connect rule means "always connect on demand". Disabled
    /// clears the rules and turns on-demand off. The manager must be
    /// saved for the rules to take effect; a failure surfaces to the
    /// caller instead of being swallowed.
    @MainActor
    func updateOnDemandRules(enabled: Bool, excludedSSIDs: [String], directSSIDs: [String] = []) async throws {
        try await prepare(createIfMissing: enabled)
        guard let manager else {
            // Nothing to clear when there is no configuration.
            if !enabled { return }
            throw TunnelError.noManager
        }
        let rules: [NEOnDemandRule]
        if enabled {
            let direct = Set(directSSIDs)
            var built: [NEOnDemandRule] = excludedSSIDs.filter { !direct.contains($0) }.map { ssid in
                let rule = NEOnDemandRuleDisconnect()
                rule.ssidMatch = [ssid]
                return rule
            }
            built.append(NEOnDemandRuleConnect())
            rules = built
        } else {
            rules = []
        }
        let desired = Self.onDemandSignature(enabled: enabled, rules: rules)
        let current = Self.onDemandSignature(enabled: manager.isOnDemandEnabled,
                                             rules: manager.onDemandRules ?? [])
        guard desired != current else { return }
        let previousRules = manager.onDemandRules
        let previousEnabled = manager.isOnDemandEnabled
        manager.onDemandRules = rules
        manager.isOnDemandEnabled = enabled
        do {
            try await Self.savePreferences(manager, operation: "saveToPreferences")
        } catch {
            // The system may still hold the old rules: do not let the next
            // comparison believe these were saved.
            manager.onDemandRules = previousRules
            manager.isOnDemandEnabled = previousEnabled
            managerCache.invalidate()
            throw error
        }
    }

    /// Send one JSON-RPC request to the extension and await its reply.
    /// Throws TunnelError.notRunning unless the tunnel is connected,
    /// TunnelError.noReply when the extension answers nothing, and
    /// TunnelError.timedOut when the extension does not answer within
    /// the deadline (interface B1 / proxy B4 — a dead extension used
    /// to hang every live call forever). The deadline comes from the
    /// method, FlClash's values (lib/core/interface.dart,
    /// lib/common/constant.dart): delay calls 30 s
    /// (delayTestGuardDuration), probe.outboundIp 30 s too
    /// (v0.2.119 Fix 1 — the core-side fetch runs up to 15 s),
    /// snapshots / other probes and everything else 10 s
    /// (_snapshotTimeout), slow config / profile / provider
    /// / geo loads 60 s (the extension's own boot timeout for
    /// config.apply). An explicit timeoutSeconds overrides the table.
    private struct QueuedMessage {
        /// Set by the sender so the cancellation handler in
        /// sendProviderMessage can drop exactly this message.
        let id: UUID
        let data: Data
        let deadline: Date
        let startupID: String?
        let continuation: CheckedContinuation<Data, Error>
    }
    private var messageQueue: [QueuedMessage] = []
    private var messageBusy = false

    /// One active system IPC request, matching FlClash's provider queue.
    @MainActor
    func sendProviderMessage(_ data: Data, timeoutSeconds: TimeInterval? = nil) async throws -> Data {
        // Already cancelled: fail fast instead of enqueueing a
        // message the caller will never collect (the handler below
        // runs before the enqueue when the task is already
        // cancelled, so without this the message would drain
        // normally and its reply would go nowhere).
        guard !Task.isCancelled else { throw CancellationError() }
        let messageID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard messageQueue.count < 128 else {
                    continuation.resume(throwing: TunnelError.noReply)
                    return
                }
                let timeout = timeoutSeconds ?? Self.timeoutForMethod(Self.methodName(in: data) ?? "?")
                messageQueue.append(QueuedMessage(id: messageID, data: data, deadline: Date().addingTimeInterval(timeout),
                                                  startupID: currentStartupID,
                                                  continuation: continuation))
                drainMessages()
            }
        } onCancel: {
            // v0.2.101: a cancelled call must not poison the
            // single-shot FIFO. Before this, the zombie probe's
            // 10 s race cancelled attempt 1, but its continuation
            // stayed queued until the 15 s / 60 s deadline — so
            // attempts 2 and 3 queued behind their own cancelled
            // attempt 1 and failed the same way. A still-queued
            // message is now dropped here and resumed with a
            // cancellation error, so the next attempt proceeds.
            // Already draining (in flight via
            // session.sendProviderMessage, which has no cancel
            // API): the call finishes on its own deadline and the
            // queue is unblocked once it completes — removing it
            // from the queue is what the drop above does, and the
            // remove is the single claim, so the continuation can
            // never be resumed twice.
            // NOTE: this project is Swift 5 mode (SWIFT_VERSION
            // 5.0), which allows capturing self in this @Sendable
            // handler; under Swift 6 mode this wants a
            // lock-protected claim box on QueuedMessage instead.
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let index = self.messageQueue.firstIndex(where: { $0.id == messageID }) {
                    let cancelled = self.messageQueue.remove(at: index)
                    cancelled.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    @MainActor
    private func drainMessages() {
        guard !messageBusy, !messageQueue.isEmpty else { return }
        messageBusy = true
        let next = messageQueue.removeFirst()
        Task { @MainActor in
            do {
                guard next.startupID == self.currentStartupID else {
                    throw TunnelError.notRunning
                }
                // v0.2.98: the tunnel may still be .connecting when a probe
                // is enqueued right after confirmTunnelUp — wait briefly for
                // the status to settle instead of failing immediately. The
                // .connected notification can lag behind the IPC enqueue, and
                // a fast notRunning here is what made the zombie probe
                // misfire. Bounded to 2 s; performProviderMessage still
                // re-checks .connected before sending.
                // v0.2.101: also wait out .reasserting (a network
                // handover re-asserts the tunnel; IPC during it fails
                // just like during .connecting), and read the LIVE
                // connection status rather than the cached
                // self.status — the notification can lag behind the
                // enqueue by more than the settle window.
                if [.connecting, .reasserting].contains(self.manager?.connection.status ?? self.status) {
                    let settleDeadline = Date().addingTimeInterval(2)
                    while Date() < settleDeadline {
                        guard [.connecting, .reasserting].contains(self.manager?.connection.status ?? self.status) else { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                guard next.deadline > Date() else {
                    throw TunnelError.timedOut(Self.methodName(in: next.data) ?? "?", 0)
                }
                let reply = try await self.performProviderMessage(next.data, deadline: next.deadline,
                                                                 startupID: next.startupID)
                next.continuation.resume(returning: reply)
            } catch {
                // v0.2.101: a notRunning while the tunnel is
                // .connected usually means the extension restarted
                // on its own (system / On-Demand) and minted a new
                // startupID the app never learned — re-sync from
                // the extension's own record so the NEXT call is
                // not rejected the same way. The failed call
                // itself is not retried: the probe loop (and any
                // other caller) retries on its own.
                if case TunnelError.notRunning = error,
                   (self.manager?.connection.status ?? self.status) == .connected {
                    self.resyncStartupIDFromExtension()
                }
                next.continuation.resume(throwing: error)
            }
            self.messageBusy = false
            self.drainMessages()
        }
    }

    @MainActor
    private func performProviderMessage(_ data: Data, deadline: Date, startupID: String?) async throws -> Data {
        let method = Self.methodName(in: data) ?? "?"
        guard startupID == currentStartupID else {
            throw TunnelError.notRunning
        }
        let timeout = deadline.timeIntervalSinceNow
        guard timeout > 0 else { throw TunnelError.timedOut(method, 0) }
        let reply = try await messageRouter.sendMessage(
            data, timeout: timeout, method: method,
            timeoutError: { method, seconds in TunnelError.timedOut(method, seconds) })
        // Config B1: the extension re-starts the TUN runner (or records
        // tun-restart-needed.json) before answering a live config.apply /
        // config.patch — re-read the flag now, so the Dashboard banner
        // appears without waiting for a pull-refresh or a reconnect.
        if method == "config.apply" || method == "config.patch" {
            Task { @MainActor [weak self] in await self?.checkTunRestartNeeded() }
        }
        return reply
    }

    /// The "method" field of a JSON-RPC envelope, for the timeout
    /// table below. Nil when the bytes are not a request object.
    private static func methodName(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["method"] as? String
    }

    /// FlClash-matching deadline for one extension call (see
    /// sendProviderMessage). Delay tests may legitimately spend up
    /// to 8 s queueing + 8 s probing twice over, so they get the
    /// 30 s guard; config / profile / provider / geo work may
    /// download, so it gets 60 s; everything else answers fast or
    /// the extension is dead, so 10 s. probe.outboundIp is the
    /// one exception to the 10 s default: the core-side fetch
    /// runs up to 15 s after 5 consecutive failures
    /// (TrafficStore probeOutboundIpThroughCore,
    /// OutboundIpParams.timeout), so the app-side deadline must
    /// be longer than that or the 15 s attempt is killed at
    /// 10 s and its late reply dropped (v0.2.119 Fix 1) — 30 s,
    /// like delay.*.
    private static func timeoutForMethod(_ method: String) -> TimeInterval {
        if method.hasPrefix("delay.") { return 30 }
        if method == "probe.outboundIp" { return 30 }
        if method.hasPrefix("config.") || method.hasPrefix("profile.")
            || method.hasPrefix("provider.") || method == "geo.update"
            || method == "ruleSet.compile" || method == "convert.subscription" {
            return 60
        }
        return 10
    }

    // MARK: - Data-plane evidence (v0.2.101, Issue 1)

    /// One App Group snapshot file ({updatedAt: <epoch ms>,
    /// data: …}), decoded only when fresh within 10 s — the same
    /// freshness rule ConcordClient.readSnapshot applies (a file
    /// older than that is a previous run's stale data: the
    /// extension only rewrites while the tunnel is alive).
    private func readFreshSnapshot<Payload: Decodable>(name: String, type: Payload.Type) -> Payload? {
        guard let url = ConfigStore.snapshotURL(name: name),
              let raw = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let snapshot = try? decoder.decode(SnapshotFile<Payload>.self, from: raw),
              Date().timeIntervalSince1970 * 1000 - Double(snapshot.updatedAt) <= 10_000 else { return nil }
        return snapshot.data
    }

    /// The snapshot envelope shared by every snapshots/*.json file.
    private struct SnapshotFile<Payload: Decodable>: Decodable {
        let updatedAt: Int64
        let data: Payload
    }

    /// Whether the data plane shows life right now (v0.2.101):
    /// a FRESH traffic / connections / engine snapshot showing
    /// flowing traffic, growing totals, live connections, or a
    /// running engine. Any one of these means the extension core
    /// is alive and proxying — an IPC probe failure then is the
    /// probe's problem (queue / startupID / session race), not a
    /// dead core, and must NOT trigger a restart or the final
    /// banner. Returns the evidence found, for the probe log.
    /// Callers are serialized by probe-task cancellation (only
    /// one probe / recovery task runs at a time), which is what
    /// makes the lastTrafficTotals write safe here.
    private func dataPlaneAlive() -> (alive: Bool, detail: String) {
        var evidence: [String] = []
        if let traffic: ConcordTraffic = readFreshSnapshot(name: "traffic", type: ConcordTraffic.self) {
            if traffic.up > 0 || traffic.down > 0 {
                evidence.append("流量流动中 ↑\(traffic.up)/↓\(traffic.down) B/s")
            } else if let last = lastTrafficTotals,
                      traffic.totalUp > last.up || traffic.totalDown > last.down {
                evidence.append("累计流量增长 (↑\(traffic.totalUp)/↓\(traffic.totalDown))")
            } else if lastTrafficTotals == nil, traffic.totalUp + traffic.totalDown > 0 {
                evidence.append("累计流量非零 (↑\(traffic.totalUp)/↓\(traffic.totalDown))")
            }
            lastTrafficTotals = (traffic.totalUp, traffic.totalDown)
        }
        if let connections: ConcordConnectionSnapshot = readFreshSnapshot(name: "connections", type: ConcordConnectionSnapshot.self) {
            if !connections.connections.isEmpty {
                evidence.append("\(connections.connections.count) 个实时连接")
            }
        }
        if let engine: ConcordEngineStatus = readFreshSnapshot(name: "engine", type: ConcordEngineStatus.self) {
            if engine.state == "running" {
                evidence.append("engine.state=running")
            }
        }
        return (alive: !evidence.isEmpty, detail: evidence.joined(separator: "；"))
    }

    // MARK: - In-app core idle shutdown (v0.2.101, Issue 3)

    /// Starts the 30 s poller that stops the in-app core after
    /// 5 minutes idle (see checkAppCoreIdleShutdown). Started
    /// once in init; it runs for the app's lifetime and costs one
    /// Bool read per poll while the core is down.
    private func startAppCoreIdleShutdownPoller() {
        appCoreIdleTask?.cancel()
        appCoreIdleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.checkAppCoreIdleShutdown()
            }
        }
    }

    /// One idle-shutdown poll (v0.2.101, Issue 3). Rules, in order:
    ///  * tunnel up + in-app core running: stop it at once (the
    ///    status observer normally does this on .connected; this
    ///    is the backstop for a connect the observer missed);
    ///  * tunnel down + core down: nothing to do, reset timers;
    ///  * tunnel down + core up + app in foreground: never stop
    ///    (v0.2.102 — the core serves the visible Dashboard's DNS
    ///    with the VPN off, like MuYu); reset timers;
    ///  * tunnel down + core up + app backgrounded: stop it once
    ///    it has been idle for 5 minutes, where "idle" is the last
    ///    observed core start or the last finished delay test
    ///    (report mtime), whichever is later — plus one quiet 30 s
    ///    grace poll, and never while a batch delay run is in
    ///    flight (delayRunPoll non-nil with done == false; a
    ///    finished run keeps a done == true snapshot until the
    ///    core stops, so done == true is NOT "in flight").
    /// A stopped core is re-booted on demand by the next use
    /// (every caller goes through AppCore.ensureStarted), so a
    /// shutdown only ever costs one re-boot, never a failure.
    /// v0.2.243: the stop is a full shutdown (not the
    /// listeners-only stop), so the applied state is actually
    /// released — the release is the session close in
    /// AppCore.shutdown() (v0.2.249: there is no engine.shutdown
    /// RPC in the core registry); and the v0.2.101 residual gap
    /// is closed — the in-flight counter in AppCore
    /// (inFlightRequestCount) now tells this poller when a DNS
    /// query, service probe or config validate is running, so
    /// none of them is ever cut off mid-call with "核心会话已关闭".
    private func checkAppCoreIdleShutdown() async {
        guard !isRunning, !blocksAppCore else {
            appCoreRunningSince = nil
            appCoreIdleCandidateSince = nil
            // v0.2.252: a bare MITM / validation session (hello +
            // init only, no config / engine / listeners) costs
            // almost nothing and must stay up while the tunnel
            // runs — killing it made every MITM RPC fail with
            // "核心会话已关闭" (v0.2.251: the poller killed the
            // bare session within 30 s of opening). A full
            // session is still shut down here, as before.
            if AppCore.shared.isRunning && !AppCore.shared.isBareSession {
                await AppCore.shared.shutdown()
            }
            return
        }
        guard AppCore.shared.isRunning else {
            appCoreRunningSince = nil
            appCoreIdleCandidateSince = nil
            return
        }
        // v0.2.253: a bare MITM / validation session is never
        // idle-shut down either — it holds almost nothing (no
        // config / engine / listeners) and exists only to serve
        // MITM RPCs, so stopping it buys nothing but a re-boot
        // on the next use. MuYu never idle-shuts its app core.
        // Full sessions still shut down after 5 min idle below.
        if AppCore.shared.isBareSession {
            appCoreRunningSince = nil
            appCoreIdleCandidateSince = nil
            return
        }
        // v0.2.102 (MuYu parity): while the app is in the
        // foreground the in-app core serves the visible Dashboard
        // — its dns.watch stream feeds the DNS count and the DNS
        // sheet with the VPN off — so the idle shutdown must not
        // stop it then. The 5-minute rule below applies only once
        // the app is backgrounded (nobody reads the Dashboard
        // then). Timers reset here so a return to the foreground
        // restarts the idle window from scratch.
        if isAppForeground {
            appCoreRunningSince = nil
            appCoreIdleCandidateSince = nil
            return
        }
        let now = Date()
        if appCoreRunningSince == nil {
            appCoreRunningSince = now
        }
        // Last delay test that FINISHED (ProxyStore writes the
        // report at the end of every run, single or batch).
        let lastUse = max(appCoreRunningSince ?? .distantPast,
                          lastDelayTestReportDate() ?? .distantPast)
        guard now.timeIntervalSince(lastUse) >= 300 else {
            appCoreIdleCandidateSince = nil
            return
        }
        if let run = await AppCore.shared.delayRunPoll(), !run.done {
            appCoreIdleCandidateSince = nil
            return
        }
        // v0.2.243: never stop mid-operation — a DNS query, a
        // service probe or a config validate in flight at the stop
        // moment used to fail once with "核心会话已关闭" (the
        // v0.2.101 residual gap); the in-flight counter in AppCore
        // closes it. A busy poll just waits for the next one.
        if AppCore.shared.inFlightRequestCount != 0 {
            appCoreIdleCandidateSince = nil
            return
        }
        // Quiet grace: the idle condition must hold for one more
        // 30 s poll before stopping, so a short one-shot call that
        // started just before the threshold (single delay test,
        // config validate) finishes — and, for a delay test, writes
        // its report, which moves lastUse and aborts the shutdown.
        if let candidateSince = appCoreIdleCandidateSince {
            if now.timeIntervalSince(candidateSince) >= 30 {
                await AppCore.shared.shutdown()
                appCoreRunningSince = nil
                appCoreIdleCandidateSince = nil
            }
        } else {
            appCoreIdleCandidateSince = now
        }
    }

    /// Modification date of AppCore's last delay-test report
    /// (last-delay-test-report.txt in the app home dir — see
    /// AppCore.recordDelayTestReport, AppCore.swift:230; the
    /// filename is private there, so the literal is repeated here
    /// with this pointer), or nil when no test has ever been
    /// recorded. The report is written at the END of every delay
    /// test, so its mtime is the last delay test that finished.
    private func lastDelayTestReportDate() -> Date? {
        guard let home = try? AppCore.appHomeDirectory() else { return nil }
        let url = home.appendingPathComponent("last-delay-test-report.txt")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        return mtime
    }
}

/// One-shot guard so a sendProviderMessage reply and its timeout
/// can never resume the same continuation twice (which would trap).
private final class ReplyClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

enum TunnelError: LocalizedError {
    case noManager
    case notRunning
    case noReply
    case timedOut(String, TimeInterval)
    case transitionTimedOut
    case systemCallbackTimedOut(String, TimeInterval)
    case startCancelled
    case startFailed(String)

    var errorDescription: String? {
        switch self {
        case .noManager:
            return "tunnel.error.noManager".l10n
        case .notRunning:
            return "tunnel.error.notRunning".l10n
        case .noReply:
            return "tunnel.error.noReply".l10n
        case .timedOut(let method, let seconds):
            return String(format: "tunnel.error.timedOut".l10n, "\(Int(seconds))", method)
        case .transitionTimedOut:
            return "tunnel.error.transitionTimedOut".l10n
        case .systemCallbackTimedOut(let operation, let seconds):
            return String(format: "tunnel.error.systemCallbackTimedOut".l10n, operation, "\(Int(seconds))")
        case .startCancelled:
            return "tunnel.error.startCancelled".l10n
        case .startFailed(let message):
            return message
        }
    }
}

extension Error {
    /// True when the failure only means the tunnel is not running.
    /// Background refreshes/pollers treat this as an idle state, not
    /// an error to show on the home page.
    var isTunnelNotRunning: Bool {
        if let tunnelError = self as? TunnelError, case .notRunning = tunnelError { return true }
        return false
    }
}

// MARK: - Zombie probe diagnostics (v0.2.101)
//
// The v0.2.99 false positive (banner "VPN 核心无响应" while
// traffic flowed, IMG_1276/1277) was undiagnosable: every probe
// swallowed its error (`catch { return false }`). Same pattern as
// IPLookupDiagnostics (DashboardView.swift): each probe attempt
// writes one timestamped line (last 12 kept) to UserDefaults.
// FOLLOW-UP (one line, LogStore.swift — deliberately not this
// file): LogStore.fullExportText must add a
// "== 僵尸探测诊断 ==\n" + (ZombieProbeDiagnostics.lastDiagnosticText() ?? "暂无记录")
// section next to the IP lookup diagnostics, so the next
// recurrence ships its cause in the log export.
struct ZombieProbeDiagnostics {
    private static let storageKey = "concord.zombieProbeDiagnostics"
    private static let maxLines = 12

    static func record(_ line: String) {
        var lines = UserDefaults.standard.string(forKey: storageKey)
            .map { $0.split(separator: "\n").map(String.init) } ?? []
        lines.append("[\(timestamp())] \(line)")
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        UserDefaults.standard.set(lines.joined(separator: "\n"), forKey: storageKey)
    }

    /// One failed probe attempt: the error (with its domain +
    /// code, so a timeout, a notRunning and a session error can be
    /// told apart), the IPC queue depth and the tunnel status at
    /// the time, and whether the startupID matched.
    static func recordFailure(error: Error, queueDepth: Int, status: NEVPNStatus, startupIDMatch: String) {
        let nsError = error as NSError
        record("probe failed: \(error.localizedDescription) (\(nsError.domain) code \(nsError.code)); queue=\(queueDepth); status=\(status); \(startupIDMatch)")
    }

    static func lastDiagnosticText() -> String? {
        guard let text = UserDefaults.standard.string(forKey: storageKey),
              !text.isEmpty else { return nil }
        return text
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }
}
