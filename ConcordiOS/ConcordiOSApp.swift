import SwiftUI
import UIKit

// Wayknot — main app entry point.
// One shared ConcordClient feeds every store; the stores are the single
// source of truth for their page. The client runs in `.live` mode by
// default: the real core lives in the PacketTunnel extension process
// and the app reaches it through TunnelManager (sendProviderMessage)
// plus the App Group snapshot files — the app never loads the core
// itself (see ConcordClient.swift and PacketTunnelProvider.swift).
// `.sample` is an explicit, labelled fallback only.

// 旧版流量统计会按 App 目录缓存图标；现已不再使用，启动后在后台清理一次，
// 只删除我们自己的 Caches/AppIcons 目录，不碰其它缓存。
private enum LegacyAppIconCacheCleanup {
    static func schedule() {
        Task.detached(priority: .utility) {
            let manager = FileManager.default
            guard let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let cachesURL = caches.standardizedFileURL
            let directory = cachesURL.appendingPathComponent("AppIcons", isDirectory: true).standardizedFileURL
            guard directory.lastPathComponent == "AppIcons",
                  directory.deletingLastPathComponent() == cachesURL else { return }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return }
            try? manager.removeItem(at: directory)
        }
    }
}

// MARK: - Questions about links opened from outside

@MainActor
enum WireGuardDownloadPrompt {
    static func install() {
        WireGuardImport.downloadConfirmationHandler = { url in
            await confirm(url)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: { $0.isKeyWindow })
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            if presented.isBeingDismissed { return nil }
            top = presented
        }
        guard let top, top.viewIfLoaded?.window != nil,
              !top.isBeingDismissed, !top.isBeingPresented else { return nil }
        return top
    }

    /// 另一个弹层正在关闭时等一下它退场（有界 1 秒），不直接往正在消失的
    /// 控制器上 present，也不让调用方无限挂起。
    private static func waitForPresenter() async -> UIViewController? {
        for attempt in 0..<20 {
            if let top = topViewController() { return top }
            if attempt < 19 { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        return nil
    }

    private static let turns = PromptTurns()

    private static func confirm(_ url: URL) async -> Bool {
        await turns.ask(attempts: 1) {
            await ask(title: "wg.download.title".l10n,
                      message: String(format: "wg.download.message".l10n, url.host ?? url.absoluteString),
                      accept: "wg.download.confirm".l10n)
        } == .answered(true)
    }

    /// 冷启动时链接比界面先到：每次最多等 1 秒，隔半秒再试，合计约 30 秒。
    /// 返回用户同意的动作（弹框里写的那个），没有同意就是 nil。
    static func confirm(_ action: ExternalLink.Action) async -> ExternalLink.Action? {
        await turns.askAboutLink(action, attempts: 20, vpnIsOn: {
            _ = await TunnelManager.shared.ensureStatusKnown()
            return TunnelManager.shared.isRunning
        }) { shown in
            await ask(title: "link.confirm.title".l10n,
                      message: String(format: "link.confirm.source".l10n, shown.explanation),
                      accept: "link.confirm.allow".l10n)
        }
    }

    private static func ask(title: String, message: String, accept: String) async -> PromptTurns.Outcome {
        guard let presenter = await waitForPresenter() else { return .notShown }
        let gate = DownloadConfirmationGate()
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        var answered = false
        let accepted = await gate.wait(timeoutSeconds: 1.0, shouldTimeout: {
            alert.presentingViewController == nil
        }, present: { finish in
            alert.addAction(UIAlertAction(title: "wg.common.cancel".l10n, style: .cancel) { _ in
                answered = true
                finish(false)
            })
            alert.addAction(UIAlertAction(title: accept, style: .default) { _ in
                answered = true
                finish(true)
            })
            presenter.present(alert, animated: true) {
                if alert.presentingViewController == nil { finish(false) }
            }
        })
        return answered ? .answered(accepted) : .notShown
    }
}

private extension ExternalLink.Action {
    var explanation: String {
        switch self {
        case .vpnOn: return "link.action.vpnOn".l10n
        case .vpnOff: return "link.action.vpnOff".l10n
        case .vpnToggle: return "link.action.vpnToggle".l10n
        case .mode(let raw):
            let name: String
            switch OutboundMode(rawValue: raw) {
            case .rule: name = "shortcuts.modeRule".l10n
            case .global: name = "shortcuts.modeGlobal".l10n
            case .direct: name = "shortcuts.modeDirect".l10n
            case nil: name = raw
            }
            return String(format: "link.action.mode".l10n, name)
        case .tailnetLogin, .tailnetCancel: return "link.action.tailnetLogin".l10n
        }
    }
}

/// 每秒都在变的 store 的引用，给根视图和生命周期代码调用方法用。
/// 只传引用、不订阅：根部订阅它们会让四个常驻标签页每秒整棵重算、文字重新测量，
/// 首页静止时也要占近三分之一个核。要显示数据的叶子视图仍用 @EnvironmentObject。
final class QuietStores {
    let connection: ConnectionStore
    let log: LogStore
    let dns: DnsStore
    let event: EventStore
    let rule: RuleStore

    init(connection: ConnectionStore, log: LogStore, dns: DnsStore, event: EventStore, rule: RuleStore) {
        self.connection = connection
        self.log = log
        self.dns = dns
        self.event = event
        self.rule = rule
    }
}

private struct QuietStoresKey: EnvironmentKey {
    static let defaultValue: QuietStores? = nil
}

extension EnvironmentValues {
    var quietStores: QuietStores? {
        get { self[QuietStoresKey.self] }
        set { self[QuietStoresKey.self] = newValue }
    }
}

/// Data first: a restore that was killed halfway is undone before any store
/// reads. Stores that read a mix would save it again.
@main
enum AppLauncher {
    static func main() {
        let outcome = recover()
        RestoreRecoveryModel.launchOutcome = outcome
        switch outcome {
        case .clean, .rolledBack:
            BackupFiles.cleanLeftovers()
            ConcordiOSApp.main()
        case .busy, .failed, .damaged:
            RestoreRecoveryApp.main()
        }
    }

    static func recover() -> RestoreJournal.Recovery {
        guard let container = ConfigStore.sharedContainerURL else { return .clean }
        return RestoreJournal.recover(container: container, preferences: true, wait: 3)
    }
}

/// Shown instead of the app while the old data cannot be put back.
@MainActor
final class RestoreRecoveryModel: ObservableObject {
    nonisolated(unsafe) static var launchOutcome: RestoreJournal.Recovery = .clean
    @Published var outcome = RestoreRecoveryModel.launchOutcome

    var isDone: Bool { outcome == .clean || outcome == .rolledBack }

    func retry() {
        guard !isDone else { return }
        outcome = AppLauncher.recover()
    }

    func giveUp() {
        guard let container = ConfigStore.sharedContainerURL else { return }
        RestoreJournal.giveUp(container: container)
        outcome = AppLauncher.recover()
    }
}

struct RestoreRecoveryApp: App {
    @StateObject private var model = RestoreRecoveryModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var asksToGiveUp = false

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Image(systemName: model.isDone ? "checkmark.circle" : "arrow.counterclockwise.circle")
                    .font(.system(size: 48))
                Text(model.isDone ? "backup.recovery.done".l10n(zh: "数据已经处理好。请从多任务界面关闭 App，再重新打开。")
                     : "backup.recovery.pending".l10n(zh: "上一次恢复备份没有完成，需要先还原原来的数据，才能打开 App。"))
                    .multilineTextAlignment(.center)
                if case .failed(let reason) = model.outcome {
                    Text(reason).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if !model.isDone {
                    Button("backup.recovery.retry".l10n(zh: "重试")) { model.retry() }
                        .buttonStyle(.borderedProminent)
                }
                if model.outcome == .damaged {
                    Text("backup.recovery.damaged".l10n(zh: "原来数据的副本已经损坏，无法自动还原。"))
                        .font(.footnote).multilineTextAlignment(.center)
                    Button("backup.recovery.giveUp".l10n(zh: "保留现在的数据"), role: .destructive) { asksToGiveUp = true }
                }
            }
            .padding(32)
            .onChange(of: scenePhase) { _, phase in
                // The usual reason is a phone that was not unlocked yet.
                if phase == .active, model.outcome != .damaged { model.retry() }
            }
            .alert("backup.recovery.giveUp".l10n(zh: "保留现在的数据"), isPresented: $asksToGiveUp) {
                Button("common.cancel".l10n, role: .cancel) {}
                Button("backup.recovery.giveUp".l10n(zh: "保留现在的数据"), role: .destructive) { model.giveUp() }
            } message: {
                Text("backup.recovery.giveUp.message".l10n(zh: "现在的数据可能一半是旧的、一半来自备份。打开后请再恢复一次完整的备份。"))
            }
        }
    }
}

struct ConcordiOSApp: App {
    // proxy / traffic / connection / log / dns / event / rule 用 @State 持有而不是
    // @StateObject：App 只负责注入，不显示它们，不能跟着每秒的发布重算（见 QuietStores）。
    @StateObject private var client = ConcordClient()
    @State private var proxyStore: ProxyStore
    @StateObject private var configStore = ConfigStore()
    @State private var trafficStore: TrafficStore
    @State private var connectionStore: ConnectionStore
    @State private var logStore: LogStore
    @StateObject private var profileStore: ProfileStore
    @State private var ruleStore: RuleStore
    @StateObject private var settingsStore: SettingsStore
    @State private var dnsStore: DnsStore
    @StateObject private var mitmStore: MitmStore
    @State private var eventStore: EventStore
    @StateObject private var mitmModuleStore: MitmModuleStore
    @StateObject private var themeStore: ThemeStore
    @StateObject private var fontStore: FontStore
    // The Proxies page style store lives here (not in ProxiesView)
    // so a backup restore can reload it like the other stores
    // (audit B8); ProxiesView reads the same instance.
    @StateObject private var proxyStyleStore = ProxyStyleStore()
    // The Proxies page group-order store (v0.2.209): the per-profile
    // custom group order, read by ProxiesView and written by the
    // reorder sheet. Lives here so the page and the sheet share one
    // instance.
    @StateObject private var proxyGroupOrderStore = ProxyGroupOrderStore()
    // The ClashProvider records store lives here (v0.2.157):
    // the scheduled auto-update runs on this one instance (the
    // 20-minute timer in ContentView) and the Providers page
    // reads its lastAutoUpdateError from the same instance.
    // Ad-hoc ClashProviderStore() instances elsewhere keep
    // working — they reload from disk on init — but only this
    // instance carries the scheduled run's result.
    @StateObject private var clashProviderStore = ClashProviderStore()

    @State private var quietStores: QuietStores

    /// The migration report for the one-time sheet below (S-P11).
    /// Set in init from migrateAll(); nil when there is nothing to
    /// show (clean run, already ran, or no legacy file).
    @State private var migrationReport: CustomProfileMigrationReport?
    /// Tailnet 的浏览器授权登录弹层（由 TailnetLoginFlow 推出、收回）。
    @StateObject private var tailnetLoginFlow = TailnetLoginFlow.shared
    @State private var showMigrationReport = false
    /// Signature of the report already shown once, so a retry run
    /// that produces the same failures does not re-open the sheet
    /// on every launch; a NEW failure / warning does.
    @State private var migrationReportSignature = ""
    private static let migrationReportShownKey = "ConcordiOS.customProfileMigration.v1.reportShownSignature"

    init() {
        // v0.2.174 (D4): launch heartbeat — the first two stages.
        LaunchHeartbeat.mark("app-init")
        WireGuardDownloadPrompt.install()
        // v0.2.102: the main-thread watchdog (see
        // MainThreadWatchdog.swift) — start once at launch so a
        // future freeze leaves its time + last user action in the
        // log export.
        MainThreadWatchdog.start()
        MemorySpikeDiagnostics.configureContext(
            vpnStatus: { "\(TunnelManager.shared.status.rawValue)" },
            appCoreRunning: { AppCore.shared.isRunning ? "是" : "否" },
            bareSession: { AppCore.shared.isBareSession ? "是" : "否" },
            vpnRunning: { TunnelManager.shared.isRunning })
        MemorySpikeDiagnostics.configureRelief {
            let before = MemorySpikeDiagnostics.currentFootprintBytes() ?? 0
            await AppCore.shared.shutdown()
            URLCache.shared.removeAllCachedResponses()
            let after = MemorySpikeDiagnostics.currentFootprintBytes() ?? 0
            return "已停应用内核心并清空网络缓存（URLCache），VPN 扩展未触碰；\(before) → \(after)"
        }
        MemorySpikeDiagnostics.start()
        // v0.2.181 (P0): MetricKit hang diagnostics — the
        // system-side witness for the freeze (see
        // MetricKitHangDiagnostics.swift). Daily payloads, raw
        // addresses only, never symbolicated in-app; a missing
        // payload is a silent no-op.
        MetricKitHangDiagnostics.shared.start()
        // v0.2.174 (D4): the watchdog is running.
        LaunchHeartbeat.mark("watchdog-started")
        let client = ConcordClient()
        _client = StateObject(wrappedValue: client)
        let proxyStore = ProxyStore(client: client)
        _proxyStore = State(initialValue: proxyStore)
        let trafficStore = TrafficStore(client: client)
        _trafficStore = State(initialValue: trafficStore)
        let connectionStore = ConnectionStore(client: client)
        _connectionStore = State(initialValue: connectionStore)
        let logStore = LogStore(client: client)
        _logStore = State(initialValue: logStore)
        let profileStore = ProfileStore(client: client)
        // The Proxies page falls back to the active profile's local
        // YAML when the VPN is off; ProxyStore reads it through here.
        proxyStore.profileStore = profileStore
        // The dashboard service probes run through the backoff /
        // confirm machine (v0.2.86 item 16); ProxyStore fires its
        // immediate re-probe when the selected outbound changes.
        // Weak, like profileStore above.
        proxyStore.serviceProbeStore = trafficStore.serviceProbeStore
        // The app-side core heals a stale shared config.yaml from
        // the active profile and names it in the boot report
        // (FIX 1a + FIX 2, v0.2.45); AppCore reads it through here.
        AppCore.profileStore = profileStore
        _profileStore = StateObject(wrappedValue: profileStore)
        let ruleStore = RuleStore(client: client)
        _ruleStore = State(initialValue: ruleStore)
        let settingsStore = SettingsStore(client: client)
        _settingsStore = StateObject(wrappedValue: settingsStore)
        // The in-app core patches the "统一延迟测试" toggle into
        // the core at boot and on every flip (v0.2.65); AppCore
        // reads it through here. Weak, like profileStore above.
        AppCore.settingsStore = settingsStore
        // ProxyStore's delay timeout reads the live setting through
        // here (audit B1: 8000ms FlClash default); it falls back to
        // the persisted blob when this is unset.
        proxyStore.settingsStore = settingsStore
        let dnsStore = DnsStore(client: client)
        _dnsStore = State(initialValue: dnsStore)
        _mitmStore = StateObject(wrappedValue: MitmStore(client: client))
        let events = EventStore(client: client)
        events.onExternalState = { [weak settingsStore, weak proxyStore] state in
            InboundAccessSettings.adopt(state)
            settingsStore?.adoptExternalState(state)
            if let selections = state.selections { proxyStore?.adoptExternalSelections(selections) }
        }
        events.onResourceUpdate = { [weak proxyStore] event in
            if event.kind == "proxyProvider" && event.phase == "updated" {
                Task { @MainActor in await proxyStore?.refresh() }
            }
        }
        _eventStore = State(initialValue: events)
        _quietStores = State(initialValue: QuietStores(
            connection: connectionStore, log: logStore, dns: dnsStore, event: events, rule: ruleStore))
        // A module change rewrites the merged files; re-apply the
        // active profile live when the tunnel is running, so the
        // change takes effect without a VPN restart.
        let mitmModuleStore = MitmModuleStore()
        mitmModuleStore.client = client
        mitmModuleStore.onModulesChanged = { await profileStore.reapplyActive() }
        // A profile switch rewrites the shared config.yaml; the
        // merged module files (profileDigest + merged profile
        // providers) must be recomputed against it, or the extension
        // falls back to module-only providers after the switch.
        profileStore.onProfileApplied = { await mitmModuleStore.refreshMergedFileOnly() }
        _mitmModuleStore = StateObject(wrappedValue: mitmModuleStore)
        // The theme store is a singleton (DesignSystem reads the
        // accent from it); the app owns the same instance so a theme
        // change re-renders the root.
        _themeStore = StateObject(wrappedValue: ThemeStore.shared)
        // Same pattern for the font store: the root applies its
        // default font to the whole app (see .font below).
        _fontStore = StateObject(wrappedValue: FontStore.shared)
        // v0.2.247 (Package D): one-time migration of the old
        // custom subscriptions into the upstream-shaped
        // custom-profile model (CustomProfileStore). Runs here —
        // App init, once per process launch, before any view
        // appears — not in a view's .onAppear, which would re-run
        // on every navigation. migrateAll is self-guarding:
        // alreadyRan == true once the flag
        // (ConcordiOS.customProfileMigration.v1) is set, and a
        // phone with no custom-subscriptions.json returns
        // sourceMissing == true WITHOUT setting hasRun (a file
        // restored later can still be migrated). The old file is
        // NEVER deleted (safety net). The bake map is dead with
        // the bake layer: clear it once so no stale mapping can
        // ever point a profile at the deleted model. The outcome
        // is written to the launch heartbeat log (on-device,
        // visible in the diagnostics export) as one line:
        // total/clean/warned/failed + sourceMissing/alreadyRan +
        // topLevelError when set.
        let migrationReport = CustomProfileMigration.migrateAll()
        LegacyAppIconCacheCleanup.schedule()
        UserDefaults.standard.removeObject(forKey: "ConcordiOS.customBakeMap.v1")
        LaunchHeartbeat.mark("custom-migration total=\(migrationReport.total) clean=\(migrationReport.clean) warned=\(migrationReport.warned) failed=\(migrationReport.failed) sourceMissing=\(migrationReport.sourceMissing) alreadyRan=\(migrationReport.alreadyRan)" + (migrationReport.topLevelError.map { " error=\($0)" } ?? ""))
        // S-P11: surface the migration result in UI — a one-time
        // sheet on the first launch after a run that failed,
        // warned, or could not read the file at all. Clean runs,
        // already-ran runs and missing-source runs show nothing.
        // The sheet is shown once per distinct outcome (signature
        // = counts + top-level error + failed item names); a retry
        // that fails the same way does not re-open it, a new
        // failure does. The signature is recorded when the sheet
        // is dismissed (see body).
        let interesting = migrationReport.failed > 0
            || migrationReport.warned > 0
            || migrationReport.topLevelError != nil
        #if DEBUG && targetEnvironment(simulator)
        let isPreviewLaunch = UserDefaults.standard.bool(forKey: "uiPreviewSample")
        #else
        let isPreviewLaunch = false
        #endif
        if interesting && !isPreviewLaunch {
            let signature = [
                "\(migrationReport.total)",
                "\(migrationReport.clean)",
                "\(migrationReport.warned)",
                "\(migrationReport.failed)",
                migrationReport.topLevelError ?? "",
                migrationReport.items
                    .filter { $0.status == .failed }
                    .map(\.sourceName).joined(separator: ","),
            ].joined(separator: "|")
            _migrationReportSignature = State(initialValue: signature)
            if UserDefaults.standard.string(forKey: Self.migrationReportShownKey) != signature {
                _migrationReport = State(initialValue: migrationReport)
                _showMigrationReport = State(initialValue: true)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(client)
                .environmentObject(proxyStore)
                .environmentObject(configStore)
                .environmentObject(trafficStore)
                .environmentObject(connectionStore)
                .environmentObject(logStore)
                .environmentObject(profileStore)
                .environmentObject(ruleStore)
                .environmentObject(settingsStore)
                .environmentObject(dnsStore)
                .environmentObject(mitmStore)
                .environmentObject(eventStore)
                .environmentObject(mitmModuleStore)
                .environmentObject(themeStore)
                .environmentObject(fontStore)
                .environmentObject(proxyStyleStore)
                .environmentObject(proxyGroupOrderStore)
                .environmentObject(clashProviderStore)
                // T-D1 (v0.2.138): the picked app language — the
                // Tools picker and ContentView's remount read it.
                .environmentObject(LocalizationManager.shared)
                .environmentObject(TunnelManager.shared)
                .environmentObject(AppRouter.shared)
                .environment(\.quietStores, quietStores)
                .environment(\.font, fontStore.rootFont)
                .onOpenURL { url in
                    Task { await handleOpenURL(url) }
                }
                .task {
                    if let link = ExternalLink.debug.launchLink,
                       let action = ExternalLink.action(of: link, scheme: AppIdentity.urlScheme) {
                        await run(action)
                    }
                }
                .task {
                    await autoImportClashRulesIfNeeded()
                    // Resume any WireGuard apply that was interrupted by the app
                    // being killed, and surface a saved-but-not-effective retry.
                    WireGuardApplyCoordinator.shared.resume(profileStore: profileStore, client: client)
                }
                // S-P11: the one-time migration report sheet. The
                // shown-signature is recorded on dismiss, so this
                // outcome is not shown again on the next launch.
                .sheet(isPresented: $showMigrationReport) {
                    if let migrationReport {
                        CustomProfileMigrationReportView(report: migrationReport)
                            .onDisappear {
                                UserDefaults.standard.set(
                                    migrationReportSignature,
                                    forKey: Self.migrationReportShownKey)
                            }
                    }
                }
        }
    }

    /// 本地补丁：启动时若 Documents/clash-rules.yaml 存在且还没有同名 profile，
    /// 就导入并激活它（用于把 clash-rules 配置预置进 App）。
    @MainActor
    private func autoImportClashRulesIfNeeded() async {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = docs.appendingPathComponent("clash-rules.yaml")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        let name = "clash-rules"
        if let existing = profileStore.profiles.first(where: { $0.name == name }) {
            if !existing.isActive { await profileStore.activate(existing) }
            return
        }
        profileStore.addFromFile(name: name, data: data)
        if let created = profileStore.profiles.first(where: { $0.name == name }) {
            await profileStore.activate(created)
        }
    }

    /// Handles the `wayknot://` URL scheme (see ShortcutsView): the
    /// fallback the Shortcuts intents name when they cannot act
    /// without the app. wayknot://vpn/on|off|toggle and
    /// wayknot://mode/rule|global|direct. Anyone can open these, so the
    /// user is asked first (see ExternalLink).
    @MainActor
    private func handleOpenURL(_ url: URL) async {
        let scheme = url.scheme?.lowercased() ?? ""
        if url.isFileURL || scheme == "wireguard" || scheme == "wg"
            || WireGuardImport.isConfigURL(url.absoluteString) {
            // 外部打开的 .conf 文件、wireguard:// / wg:// 链接一律先进确认页，不直接保存。
            AppRouter.shared.openNetwork(.wireguard)
            await WireGuardPendingImport.shared.receive(url: url)
            return
        }
        switch ExternalLink.decide(url, scheme: AppIdentity.urlScheme, debug: ExternalLink.debug) {
        case .ignore: break
        case .run(let action): await run(action)
        case .confirm(let action):
            if let agreed = await WireGuardDownloadPrompt.confirm(action) { await run(agreed) }
        }
    }

    @MainActor
    private func run(_ action: ExternalLink.Action) async {
        switch action {
        case .vpnOn: _ = await VPNPowerController.start()
        case .vpnOff: _ = await VPNPowerController.stop()
        case .vpnToggle: _ = await VPNPowerController.toggle()
        case .mode(let raw):
            guard let mode = OutboundMode(rawValue: raw) else { return }
            settingsStore.chooseMode(mode)
            await settingsStore.applyGeneralToCore()
        case .tailnetLogin:
            // wayknot://tailnet/login — 一键走「浏览器授权」登录 Tailnet（免 Auth Key）
            // 同时切到 网络 › Tailscale（由 AppRouter 把路由交给网络页）。
            AppRouter.shared.openTailscaleLogin()
            tailnetLoginFlow.start(client: client)
        case .tailnetCancel:
            tailnetLoginFlow.cancel()
        }
    }
}
