import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AuthenticationServices) && canImport(UIKit)
import AuthenticationServices
#endif

/// 一键登录 Tailnet：点一次，自动起 VPN、拿授权链接、弹出 App 内系统登录窗口
/// （ASWebAuthenticationSession，和 Safari 共享登录状态、支持通行密钥，App 保持前台、
/// 轮询不中断），核心确认登录成功后由 App 主动关闭窗口。
///
/// 只在用户刚刚点了登录时才自动弹登录页；只是打开 App / 页面不会自动弹。
@MainActor
protocol TailnetLoginClient {
    func meshStatus() async throws -> ConcordMeshStatus
    func meshLogin() async throws
}

extension ConcordClient: TailnetLoginClient {}

@MainActor
protocol TailnetTunnelControlling {
    var isRunning: Bool { get }
    var userStopGeneration: Int { get }
    func stop() async
    func stopForReconnect(willRestart: Bool) async
    func start() async throws
    /// 停过之后再启动；用户在 `generation` 之后断开过就不启动。
    func start(since generation: Int) async throws
    /// 能不能自动再试一次：用户没有断开，而且启动里还没有自动重试过。
    func mayRetryStart(since generation: Int) -> Bool
    /// 重连失败后恢复按需规则；用户已经断开时什么都不做。
    func restoreOnDemandAfterFailedReconnect(expectedGeneration: Int) async
}

extension TailnetTunnelControlling {
    func restoreOnDemandAfterFailedReconnect(expectedGeneration: Int) async {}
    var userStopGeneration: Int { 0 }
    func start(since generation: Int) async throws { try await start() }
    func mayRetryStart(since generation: Int) -> Bool { userStopGeneration == generation }
    func stopForReconnect(willRestart: Bool) async { await stop() }
}

extension TunnelManager: TailnetTunnelControlling {}

@MainActor
protocol TailnetLoginWindow: AnyObject {
    func close()
}

@MainActor
final class NoopTailnetLoginWindow: TailnetLoginWindow {
    func close() {}
}

@MainActor
protocol TailnetClock {
    func now() -> Date
    func sleep(nanoseconds: UInt64) async throws
}

@MainActor
struct SystemTailnetClock: TailnetClock {
    func now() -> Date { Date() }
    func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

#if canImport(AuthenticationServices) && canImport(UIKit)
/// 包一层系统 ASWebAuthenticationSession：不用 WKWebView，共享 Safari 登录态，
/// 支持通行密钥；用户自己关掉时回调 onCancel，App 主动关掉时不再回调。
@MainActor
final class SystemTailnetLoginWindow: NSObject, TailnetLoginWindow, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private let onCancel: @MainActor () -> Void
    private var closedByApp = false

    init(url: URL, callbackScheme: String, onCancel: @escaping @MainActor () -> Void) {
        self.onCancel = onCancel
        super.init()
        let created = ASWebAuthenticationSession(
            url: url, callbackURLScheme: callbackScheme,
            completionHandler: { [weak self] _, error in
                Task { @MainActor in self?.completed(error) }
            })
        // 需要共享 Safari 的登录状态与 iCloud 钥匙串 / 通行密钥，不能用临时会话。
        created.prefersEphemeralWebBrowserSession = false
        created.presentationContextProvider = self
        session = created
    }

    func start() {
        guard let session else {
            onCancel()
            return
        }
        if !session.start() {
            onCancel()
        }
    }

    func close() {
        closedByApp = true
        session?.cancel()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return window }
        if let window = scenes.flatMap(\.windows).first { return window }
        return ASPresentationAnchor()
    }

    private func completed(_ error: Error?) {
        guard !closedByApp else { return }
        _ = error
        onCancel()
    }
}
#endif

@MainActor
final class TailnetLoginFlow: ObservableObject {
    struct Dependencies {
        var tunnel: TailnetTunnelControlling
        var clock: TailnetClock
        var refreshNetwork: @MainActor () -> Void
        var loadSettings: () -> TailnetSettings
        var saveSettings: (TailnetSettings) throws -> Void
        var openURL: @MainActor (URL) -> Void
        /// 打开 App 内登录窗口；返回可被 App 主动 close 的句柄，onCancel 在用户自己关掉时调用。
        var openLoginWindow: @MainActor (URL, @escaping @MainActor () -> Void) -> TailnetLoginWindow
        var pollInterval: UInt64
        /// Runs the VPN start/restart in turn with the network switches, so a
        /// login never stops the VPN while a WireGuard apply is using it.
        /// Only the start/restart: waiting for the user stays outside.
        var runExclusive: @MainActor (@escaping @MainActor () async throws -> Void) async throws -> Void = { try await $0() }

        @MainActor static var live: Dependencies {
            Dependencies(
                tunnel: TunnelManager.shared,
                clock: SystemTailnetClock(),
                refreshNetwork: { NetworkStore.shared.refresh() },
                loadSettings: { TailnetSettings.load() },
                saveSettings: { try $0.save() },
                openURL: { url in
#if canImport(UIKit)
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
#endif
                },
                openLoginWindow: { url, onCancel in
#if canImport(AuthenticationServices) && canImport(UIKit)
                    let window = SystemTailnetLoginWindow(url: url, callbackScheme: AppIdentity.urlScheme, onCancel: onCancel)
                    window.start()
                    return window
#else
                    _ = url
                    _ = onCancel
                    return NoopTailnetLoginWindow()
#endif
                },
                pollInterval: 1_500_000_000,
                runExclusive: { operation in
                    try await NetworkStore.shared.runExclusive(label: "Tailscale 登录/设置", operation)
                })
        }
    }

    static let shared = TailnetLoginFlow(dependencies: .live)
    static let adminMachinesURL = TailnetDeviceRules.adminMachinesURL

    enum Phase: Equatable {
        case idle
        /// 连接 VPN（或重连使新配置生效）。
        case preparing
        /// 获取登录链接。
        case requestingLink
        /// 系统登录窗口已打开，等你登录。
        case waitingAuthorization
        /// 用户关掉了登录窗口，链接保留，可点一下继续。
        case windowClosed
        /// 已登录，等待 Tailnet 管理员在后台批准设备。
        case needsApproval
        /// 完成。
        case authorized
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 核心最近一次报告的登录地址。
    @Published private(set) var loginURL: String?
    @Published private(set) var status: ConcordMeshStatus?

    private let dependencies: Dependencies
    private var task: Task<Void, Never>?
    private var activeTaskID: UUID?
    /// The VPN start/restart of a login. Not a child of `task`: cancelling the
    /// login must not leave the VPN stopped halfway or report a failed start.
    private var tunnelWork: Task<Void, Error>?
    private var lastLoginRequestAt: Date?
    private var linkDeadline: Date?
    private var linkRequestDeadline: Date?
    private var awaitingFreshLink = false
    private var staleURL: String?
    private var shouldAutomaticallyPresent = false
    private var window: TailnetLoginWindow?
    private var windowOpen = false
    private var windowToken: UUID?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var isBusy: Bool {
        switch phase {
        case .preparing, .requestingLink, .waitingAuthorization, .windowClosed, .needsApproval: return true
        default: return false
        }
    }

    /// 授权页地址（校验过的 http/https）。
    var authorizationURL: URL? {
        guard let loginURL else { return nil }
        return Self.safeURL(loginURL)
    }

    var isWindowOpen: Bool { windowOpen }

    func cancel() {
        shouldAutomaticallyPresent = false
        closeWindow()
        let current = task
        task = nil
        activeTaskID = nil
        current?.cancel()
        clearLinkState()
        phase = .idle
    }

    /// 退出登录或登录过期后复位，避免页面同时显示「已授权」和「未登录」。
    func reset() {
        cancel()
    }

    /// 同步核心状态：已授权后如果核心报告未登录，复位以便接收新链接；
    /// 页面只是打开时如果核心已在等待管理员批准，也显示批准提示而不是“未登录”。
    func observe(status value: ConcordMeshStatus) {
        if phase == .authorized && !Self.isLoggedIn(value) {
            reset()
            return
        }
        if phase == .idle && Self.isNeedsApproval(value) {
            status = value
            phase = .needsApproval
        } else if phase == .needsApproval && !Self.isNeedsApproval(value) && !Self.isLoggedIn(value) {
            status = value
            phase = .idle
        }
    }

    /// 用户点“登录 Tailscale”（首页引导、网络页、添加网络、打开开关但未登录时）。
    func start(client: TailnetLoginClient) {
        guard task == nil else { return }
        shouldAutomaticallyPresent = true
        clearLinkState()
        phase = .preparing
        let id = UUID()
        activeTaskID = id
        task = Task { [weak self] in
            await self?.run(client: client, id: id)
        }
    }

    /// 只打开过一次系统登录窗口但用户关掉了：用同一个链接重新打开，不重走整个流程；
    /// 链接已过期则自动换新链接（向核心再要一次）。
    func reopen(client: TailnetLoginClient) {
        guard task != nil else {
            start(client: client)
            return
        }
        guard phase == .windowClosed else { return }
        shouldAutomaticallyPresent = true
        let now = dependencies.clock.now()
        if let url = authorizationURL, let deadline = linkDeadline, !awaitingFreshLink, now <= deadline {
            phase = .waitingAuthorization
            presentWindow(url)
            return
        }
        // 链接过期：丢弃旧链接，向核心要一条新的，并立刻查询不等下一次轮询。
        if let old = loginURL { staleURL = old }
        loginURL = nil
        linkDeadline = nil
        awaitingFreshLink = true
        linkRequestDeadline = now.addingTimeInterval(90)
        lastLoginRequestAt = nil
        phase = .requestingLink
        checkNow(client: client)
    }

    /// 从 Safari / 后台回到 App：立刻查一次状态，不等下一次轮询。
    func checkNow(client: TailnetLoginClient) {
        // While preparing, the task is still starting the VPN (the system's VPN
        // permission prompt also makes the App inactive and active again).
        guard task != nil, isBusy, phase != .preparing else { return }
        let old = task
        old?.cancel()
        let id = UUID()
        activeTaskID = id
        task = Task { [weak self] in
            await self?.poll(client: client, id: id)
        }
    }

    /// 用系统 Safari 打开授权页（备用入口）。
    func openInSystemBrowser() {
        guard let url = authorizationURL else { return }
        dependencies.openURL(url)
    }

    func copyLoginLink() -> String? {
        guard let url = authorizationURL?.absoluteString else { return nil }
#if canImport(UIKit)
        UIPasteboard.general.string = url
#endif
        return url
    }

    func openAdminConsole() {
        dependencies.openURL(Self.adminMachinesURL)
    }

    private static func isLoggedIn(_ value: ConcordMeshStatus) -> Bool {
        value.state.lowercased() == "running"
    }

    private static func isNeedsApproval(_ value: ConcordMeshStatus) -> Bool {
        let state = value.state.lowercased()
        return state == "needsapproval" || state == "needsmachineauth"
    }

    private static func safeURL(_ value: String) -> URL? {
        guard let url = URL(string: value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func isActive(_ id: UUID) -> Bool {
        activeTaskID == id
    }

    private func finish(id: UUID) {
        guard activeTaskID == id else { return }
        activeTaskID = nil
        task = nil
    }

    private func clearLinkState() {
        loginURL = nil
        linkDeadline = nil
        linkRequestDeadline = nil
        awaitingFreshLink = false
        staleURL = nil
        lastLoginRequestAt = nil
    }

    private func presentWindow(_ url: URL) {
        guard shouldAutomaticallyPresent, !windowOpen else { return }
        let token = UUID()
        windowToken = token
        windowOpen = true
        let handle = dependencies.openLoginWindow(url) { [weak self] in
            Task { @MainActor [weak self] in
                self?.windowDidClose(token: token)
            }
        }
        window = handle
    }

    private func windowDidClose(token: UUID) {
        guard windowToken == token else { return }
        window = nil
        windowOpen = false
        windowToken = nil
        guard phase == .waitingAuthorization else { return }
        shouldAutomaticallyPresent = false
        phase = .windowClosed
    }

    private func closeWindow() {
        windowToken = nil
        windowOpen = false
        let current = window
        window = nil
        current?.close()
    }

    private func fail(_ message: String, link: String? = nil) {
        _ = link
        shouldAutomaticallyPresent = false
        closeWindow()
        phase = .failed(message)
    }

    private func run(client: TailnetLoginClient, id: UUID) async {
        defer { finish(id: id) }
        do {
            // 1) 打开 Tailscale 开关；只有配置真的变了才重连。
            var settings = dependencies.loadSettings()
            let wasEnabled = settings.enable
            if !wasEnabled {
                settings.enable = true
                try dependencies.saveSettings(settings)
                dependencies.refreshNetwork()
            }
            guard isActive(id) else { return }
            try Task.checkCancellation()
            if let pending = tunnelWork {
                // 上一次登录被取消时留下的启动还没结束：等它，不并发再启动一次。
                _ = try? await pending.value
                try Task.checkCancellation()
                guard isActive(id) else { return }
            }
            if dependencies.tunnel.isRunning {
                if !wasEnabled {
                    // VPN 在跑但 Tailscale 原本没启用：配置变了，重连使开关生效。
                    try await bringTunnelUp(restart: true, id: id)
                }
                // 已经在跑且配置没变：不重启。
            } else {
                try await bringTunnelUp(restart: false, id: id)
            }
            try Task.checkCancellation()
            guard isActive(id) else { return }
            guard dependencies.tunnel.isRunning else {
                fail("tailnet.login.vpnNotStarted".l10n(zh: "VPN 未能启动，请检查网络连接"))
                return
            }
            try Task.checkCancellation()
            guard isActive(id) else { return }
            phase = .requestingLink
            linkRequestDeadline = dependencies.clock.now().addingTimeInterval(90)
            try await follow(client: client, id: id)
        } catch is CancellationError {
            return
        } catch {
            guard isActive(id) else { return }
            fail(error.localizedDescription)
        }
    }

    private struct TunnelRestartError: LocalizedError {
        let errorDescription: String?
    }

    /// 启动（或重连）VPN。放在独立任务里跑完，登录被取消也不会停在半路。
    /// 重连用内部停止，不算用户断开；重连途中用户自己点了断开，则不再启动。
    private func bringTunnelUp(restart: Bool, id: UUID) async throws {
        let tunnel = dependencies.tunnel
        let runExclusive = dependencies.runExclusive
        // Counted from the tap, so a disconnect while waiting in line wins too.
        let generation = tunnel.userStopGeneration
        let work = Task { @MainActor [weak self] in
            try await runExclusive {
                guard tunnel.userStopGeneration == generation else {
                    throw TunnelRestartError(errorDescription: "tailnet.login.vpnDisconnected".l10n)
                }
                if !tunnel.isRunning, self?.isActive(id) != true {
                    // Cancelled while waiting in line: do not turn the VPN on.
                    throw CancellationError()
                }
                if !restart, tunnel.isRunning { return }
                if restart, tunnel.isRunning {
                    await tunnel.stopForReconnect(willRestart: true)
                    guard tunnel.userStopGeneration == generation else {
                        throw TunnelRestartError(errorDescription: "tailnet.login.vpnDisconnected".l10n)
                    }
                    guard !tunnel.isRunning else {
                        throw TunnelRestartError(errorDescription: "tailnet.login.vpnNotStopped".l10n(zh: "VPN 尚未停止，请稍后重试"))
                    }
                }
                do {
                    try await tunnel.start(since: generation)
                } catch where restart && !(error is CancellationError) {
                    var failure = error
                    if tunnel.mayRetryStart(since: generation) {
                        // VPN 是为了登录才被我们停掉的，不能就这样留在断开状态：再试一次。
                        do {
                            if !tunnel.isRunning { try await tunnel.start(since: generation) }
                            return
                        } catch { failure = error }
                    }
                    // 仍然失败：恢复按需规则，错误由登录界面显示，并可以重试。
                    await tunnel.restoreOnDemandAfterFailedReconnect(expectedGeneration: generation)
                    throw failure
                }
            }
        }
        tunnelWork = work
        defer { if tunnelWork == work { tunnelWork = nil } }
        try await work.value
    }

    private func poll(client: TailnetLoginClient, id: UUID) async {
        defer { finish(id: id) }
        do {
            try await follow(client: client, id: id)
        } catch is CancellationError {
            return
        } catch {
            guard isActive(id) else { return }
            fail(error.localizedDescription)
        }
    }

    private func sleepPoll(id: UUID) async throws {
        guard isActive(id) else { throw CancellationError() }
        do {
            try await dependencies.clock.sleep(nanoseconds: dependencies.pollInterval)
        } catch {
            throw CancellationError()
        }
    }

    private func maybeRequestLogin(client: TailnetLoginClient, now: Date, force: Bool = false) async throws {
        let shouldAsk = force || lastLoginRequestAt.map { now.timeIntervalSince($0) > 5 } ?? true
        guard shouldAsk else { return }
        lastLoginRequestAt = now
        try? await client.meshLogin()
        try Task.checkCancellation()
    }

    private func acceptLink(_ urlText: String, now: Date) {
        let changed = loginURL != urlText
        if changed {
            if windowOpen { closeWindow() }
            loginURL = urlText
            linkDeadline = now.addingTimeInterval(15 * 60)
        }
        awaitingFreshLink = false
        staleURL = nil
        linkRequestDeadline = nil
        if shouldAutomaticallyPresent {
            if changed || !windowOpen {
                phase = .waitingAuthorization
                if let url = Self.safeURL(urlText) { presentWindow(url) }
            }
        } else if phase != .windowClosed {
            phase = .windowClosed
        }
    }

    private func expireLink(now: Date) {
        if let old = loginURL { staleURL = old }
        loginURL = nil
        linkDeadline = nil
        awaitingFreshLink = true
        linkRequestDeadline = now.addingTimeInterval(90)
        lastLoginRequestAt = nil
        closeWindow()
        if shouldAutomaticallyPresent {
            phase = .requestingLink
        } else if phase != .windowClosed {
            phase = .windowClosed
        }
    }

    private func follow(client: TailnetLoginClient, id: UUID) async throws {
        var consecutiveMeshFailures = 0
        let maxMeshFailures = 3
        while true {
            try Task.checkCancellation()
            guard isActive(id) else { return }
            guard dependencies.tunnel.isRunning else {
                fail("tailnet.login.vpnDisconnected".l10n, link: loginURL)
                return
            }
            let current: ConcordMeshStatus
            do {
                current = try await client.meshStatus()
                consecutiveMeshFailures = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard isActive(id) else { return }
                if !dependencies.tunnel.isRunning {
                    fail(String(format: "tailnet.login.vpnDisconnectedReason".l10n, error.localizedDescription), link: loginURL)
                    return
                }
                consecutiveMeshFailures += 1
                if consecutiveMeshFailures >= maxMeshFailures {
                    fail(String(format: "tailnet.login.meshStatusFailed".l10n, "\(maxMeshFailures)", error.localizedDescription), link: loginURL)
                    return
                }
                try await sleepPoll(id: id)
                continue
            }
            try Task.checkCancellation()
            guard isActive(id) else { return }
            guard dependencies.tunnel.isRunning else {
                fail("tailnet.login.vpnDisconnected".l10n, link: loginURL)
                return
            }
            if status != current { status = current }

            let state = current.state.lowercased()
            if state == "running" {
                phase = .authorized
                shouldAutomaticallyPresent = false
                closeWindow()
                loginURL = nil
                linkDeadline = nil
                awaitingFreshLink = false
                staleURL = nil
                linkRequestDeadline = nil
                dependencies.refreshNetwork()
                return
            }
            if state == "failed" {
                let why = current.error?.isEmpty == false ? current.error! : "tailnet.login.startFailed".l10n(zh: "Tailscale 启动失败")
                fail(why, link: current.login.url)
                return
            }
            if state == "needsapproval" || state == "needsmachineauth" {
                shouldAutomaticallyPresent = false
                closeWindow()
                awaitingFreshLink = false
                staleURL = nil
                linkDeadline = nil
                linkRequestDeadline = nil
                if phase != .needsApproval { phase = .needsApproval }
                try await sleepPoll(id: id)
                continue
            }

            let now = dependencies.clock.now()
            let reportedURL = current.login.url.flatMap { Self.safeURL($0) }?.absoluteString

            if current.login.state.lowercased() == "failed" {
                let why = current.login.error ?? "tailnet.login.noLink".l10n(zh: "无法获取登录链接")
                fail(why, link: reportedURL ?? loginURL)
                return
            }

            if awaitingFreshLink {
                if let url = reportedURL, url != staleURL {
                    acceptLink(url, now: now)
                } else {
                    if state == "needslogin" || reportedURL != nil {
                        try await maybeRequestLogin(client: client, now: now, force: true)
                        guard isActive(id) else { return }
                    }
                    if let deadline = linkRequestDeadline, now > deadline {
                        fail("tailnet.login.newLinkTimeout".l10n(zh: "获取新的登录链接超时，请重试"), link: nil)
                        return
                    }
                }
            } else if let url = reportedURL {
                if loginURL == nil || loginURL != url {
                    acceptLink(url, now: now)
                } else if shouldAutomaticallyPresent && !windowOpen && phase == .waitingAuthorization {
                    if let parsed = Self.safeURL(url) { presentWindow(parsed) }
                }
                if let deadline = linkDeadline, now > deadline {
                    expireLink(now: now)
                    try await maybeRequestLogin(client: client, now: now, force: true)
                    guard isActive(id) else { return }
                }
            } else if state == "needslogin" {
                if linkRequestDeadline == nil { linkRequestDeadline = now.addingTimeInterval(90) }
                try await maybeRequestLogin(client: client, now: now)
                guard isActive(id) else { return }
                if loginURL == nil && shouldAutomaticallyPresent { phase = .requestingLink }
                if let deadline = linkRequestDeadline, now > deadline {
                    fail(loginURL != nil
                        ? "tailnet.login.authTimeout".l10n(zh: "授权等待超时，请重新发起登录")
                        : "tailnet.login.linkTimeout".l10n(zh: "等待登录链接超时。请确认 VPN 已连接，且 Tailscale 控制服务器可访问"),
                         link: loginURL)
                    return
                }
            } else if let deadline = linkRequestDeadline, now > deadline {
                fail("tailnet.login.linkTimeout".l10n(zh: "等待登录链接超时。请确认 VPN 已连接，且 Tailscale 控制服务器可访问"), link: loginURL)
                return
            }

            try await sleepPoll(id: id)
        }
    }
}
