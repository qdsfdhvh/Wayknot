#!/usr/bin/env python3
"""Compile production TailnetLoginFlow with injected fake client/clock/tunnel/window and run behavior tests."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

STUBS = r'''import Foundation
import Combine

struct ConcordMeshLogin: Equatable { var state: String = "idle"; var url: String? = nil; var error: String? = nil }
struct ConcordMeshPeer: Equatable {
    var id: String = ""
    var name: String = ""
    var dnsName: String = ""
    var addrs: [String] = []
    var os: String = ""
    var online: Bool = false
    var exitOption: Bool = false
    var lastSeen: Int64 = 0
    var keyExpiry: Int64 = 0
    var routes: [String] = []
    var rx: UInt64 = 0
    var tx: UInt64 = 0
}
struct ConcordMeshStatus: Equatable {
    var network: String = "tailscale"
    var state: String = "needslogin"
    var login: ConcordMeshLogin = ConcordMeshLogin()
    var error: String? = nil
    var name: String = ""
    var own: ConcordMeshPeer? = nil
    var exitNode: String = ""
    var peers: [ConcordMeshPeer] = []
}
@MainActor final class ConcordClient {
    func meshStatus() async throws -> ConcordMeshStatus { ConcordMeshStatus() }
    func meshLogin() async throws {}
}
@MainActor final class TunnelManager {
    static let shared = TunnelManager()
    var isRunning = false
    func stop() async {}
    func start() async throws {}
}
@MainActor final class NetworkStore {
    static let shared = NetworkStore()
    func refresh() {}
    /// The queue itself is tested with the real store in test_network_queue.py.
    func runExclusive(label: String, _ operation: @escaping @MainActor () async throws -> Void) async throws {
        try await operation()
    }
}
struct TailnetSettings { var enable = false; static func load() -> TailnetSettings { TailnetSettings() }; func save() throws {} }

@MainActor
final class ManualClock: TailnetClock {
    var current: Date
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }
    func now() -> Date { current }
    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }
    func advance(_ seconds: TimeInterval) {
        current = current.addingTimeInterval(seconds)
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume() }
    }
    func cancel(_ id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor final class FakeTunnel: TailnetTunnelControlling {
    var isRunning = false
    var stopCalls = 0
    var startCalls = 0
    func stop() async { stopCalls += 1; isRunning = false }
    func start() async throws { startCalls += 1; isRunning = true }
}

/// 前几次启动失败；记录恢复按需规则的次数。
@MainActor final class FailingTunnel: TailnetTunnelControlling {
    struct Failure: LocalizedError { var errorDescription: String? { "start failed" } }
    var isRunning = true
    var userStopGeneration = 0
    var failures: Int
    var starts = 0, restores = 0
    var userStopsDuringStart = false
    init(failures: Int) { self.failures = failures }
    func stop() async { userStopGeneration += 1; isRunning = false }
    func stopForReconnect(willRestart: Bool) async { isRunning = false }
    func start() async throws {
        starts += 1
        if userStopsDuringStart { await stop(); throw Failure() }
        if failures > 0 { failures -= 1; throw Failure() }
        isRunning = true
    }
    func restoreOnDemandAfterFailedReconnect(expectedGeneration: Int) async {
        if expectedGeneration == userStopGeneration { restores += 1 }
    }
}

/// start()/stop() stay pending until released, like the real system calls.
@MainActor final class SlowTunnel: TailnetTunnelControlling {
    var isRunning = false
    var userStopGeneration = 0
    var userStops = 0, reconnectStops = 0, startCalls = 0
    var startCancelled = false
    var holdStart = true, holdStop = false
    func stop() async { userStops += 1; userStopGeneration += 1; isRunning = false }
    func stopForReconnect(willRestart: Bool) async {
        reconnectStops += 1
        while holdStop { try? await Task.sleep(nanoseconds: 200_000) }
        isRunning = false
    }
    func start() async throws {
        startCalls += 1
        while holdStart {
            do { try await Task.sleep(nanoseconds: 200_000) } catch { startCancelled = true; throw error }
        }
        isRunning = true
    }
}

@MainActor final class AuthClient: TailnetLoginClient {
    var status: ConcordMeshStatus
    var statusCalls = 0
    var loginCalls = 0
    var statusError: String?
    var onLogin: (() -> Void)?
    init(_ status: ConcordMeshStatus) { self.status = status }
    func meshStatus() async throws -> ConcordMeshStatus {
        statusCalls += 1
        if let statusError { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: statusError]) }
        return status
    }
    func meshLogin() async throws {
        loginCalls += 1
        onLogin?()
    }
}

@MainActor final class SettingsBox {
    var settings = TailnetSettings()
    var saves = 0
    var refreshes = 0
}

@MainActor final class FakeWindow: TailnetLoginWindow {
    let url: URL
    var closeCalls = 0
    var closed = false
    var userClosed = false
    var onCancel: (@MainActor () -> Void)?
    init(url: URL, onCancel: @escaping @MainActor () -> Void) { self.url = url; self.onCancel = onCancel }
    func close() { closeCalls += 1; closed = true }
    func userClose() { userClosed = true; onCancel?() }
}

@MainActor final class WindowBox {
    var windows: [FakeWindow] = []
    func open(_ url: URL, _ onCancel: @escaping @MainActor () -> Void) -> TailnetLoginWindow {
        let window = FakeWindow(url: url, onCancel: onCancel)
        windows.append(window)
        return window
    }
}

@MainActor func waitUntil(_ timeout: Int = 3000, _ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<timeout {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 200_000)
    }
    return condition()
}

@MainActor func makeFlow(tunnel: FakeTunnel, clock: TailnetClock,
                         box: SettingsBox, windows: WindowBox) -> TailnetLoginFlow {
    TailnetLoginFlow(dependencies: .init(
        tunnel: tunnel,
        clock: clock,
        refreshNetwork: { box.refreshes += 1 },
        loadSettings: { box.settings },
        saveSettings: { box.settings = $0; box.saves += 1 },
        openURL: { _ in },
        openLoginWindow: { url, onCancel in windows.open(url, onCancel) },
        pollInterval: 1_500_000_000))
}

@MainActor func makeSlowFlow(_ tunnel: TailnetTunnelControlling, _ clock: TailnetClock, _ box: SettingsBox) -> TailnetLoginFlow {
    TailnetLoginFlow(dependencies: .init(
        tunnel: tunnel, clock: clock, refreshNetwork: { box.refreshes += 1 },
        loadSettings: { box.settings }, saveSettings: { box.settings = $0; box.saves += 1 },
        openURL: { _ in }, openLoginWindow: { _, _ in NoopTailnetLoginWindow() },
        pollInterval: 1_500_000_000))
}

func linkStatus(_ url: String, state: String = "needslogin", loginState: String = "ready") -> ConcordMeshStatus {
    ConcordMeshStatus(state: state, login: ConcordMeshLogin(state: loginState, url: url))
}

func runningStatus() -> ConcordMeshStatus {
    let own = ConcordMeshPeer(id: "self", name: "wayknot-iphone", addrs: ["100.64.0.1"], online: true)
    return ConcordMeshStatus(state: "running", login: ConcordMeshLogin(state: "idle"),
                             own: own, peers: [])
}

func approvalStatus() -> ConcordMeshStatus {
    let own = ConcordMeshPeer(id: "self", name: "wayknot-iphone", addrs: ["100.64.0.1"], online: true)
    return ConcordMeshStatus(state: "needsapproval", login: ConcordMeshLogin(state: "idle"),
                             own: own, peers: [])
}

@main struct TailnetLoginTests {
    @MainActor static func main() async throws {
        // A) VPN 还在启动时 App 回到前台（系统授权弹窗也会这样）：不能取消启动。
        do {
            let tunnel = SlowTunnel(), clock = ManualClock(), box = SettingsBox()
            let flow = makeSlowFlow(tunnel, clock, box)
            let client = AuthClient(linkStatus("https://login.example/a/slow"))
            flow.start(client: client)
            let starting = await waitUntil { tunnel.startCalls == 1 }
            precondition(starting, "start issued")
            flow.checkNow(client: client)
            try? await Task.sleep(nanoseconds: 5_000_000)
            precondition(flow.phase == .preparing, "foreground during start keeps preparing: \(flow.phase)")
            tunnel.holdStart = false
            let waiting = await waitUntil { flow.phase == .waitingAuthorization }
            precondition(waiting && !tunnel.startCancelled && tunnel.startCalls == 1, "login continues after start")
            flow.cancel()
        }
        // B) 重连途中取消登录：VPN 仍完整重启；马上再登录不会并发启动第二次。
        do {
            let tunnel = SlowTunnel(), clock = ManualClock(), box = SettingsBox()
            tunnel.isRunning = true
            tunnel.holdStop = true
            let flow = makeSlowFlow(tunnel, clock, box)
            let client = AuthClient(linkStatus("https://login.example/a/again"))
            flow.start(client: client)
            let stopping = await waitUntil { tunnel.reconnectStops == 1 }
            precondition(stopping && tunnel.userStops == 0, "restart is not a user disconnect")
            flow.cancel()
            precondition(flow.phase == .idle, "cancelled at once")
            flow.start(client: client)
            tunnel.holdStop = false
            let restarted = await waitUntil { tunnel.startCalls == 1 }
            precondition(restarted, "cancel must not leave the VPN stopped")
            try? await Task.sleep(nanoseconds: 5_000_000)
            tunnel.holdStart = false
            let waiting = await waitUntil { flow.phase == .waitingAuthorization }
            precondition(waiting && tunnel.isRunning && !tunnel.startCancelled, "second login continues: \(flow.phase)")
            precondition(tunnel.startCalls == 1 && tunnel.reconnectStops == 1, "no second start: \(tunnel.startCalls)")
            flow.cancel()
        }
        // C) 重连途中用户自己断开 VPN：以用户为准，不再启动。
        do {
            let tunnel = SlowTunnel(), clock = ManualClock(), box = SettingsBox()
            tunnel.isRunning = true
            tunnel.holdStop = true
            tunnel.holdStart = false
            let flow = makeSlowFlow(tunnel, clock, box)
            flow.start(client: AuthClient(linkStatus("https://login.example/a/off")))
            let stopping = await waitUntil { tunnel.reconnectStops == 1 }
            precondition(stopping, "restarting")
            await tunnel.stop()
            tunnel.holdStop = false
            let failed = await waitUntil { if case .failed = flow.phase { return true }; return false }
            precondition(failed && tunnel.startCalls == 0 && !tunnel.isRunning, "user disconnect wins over login restart")
        }
        // C2) 重连第一次失败：自动再试一次，VPN 恢复，登录继续。
        do {
            let tunnel = FailingTunnel(failures: 1)
            let flow = makeSlowFlow(tunnel, ManualClock(), SettingsBox())
            flow.start(client: AuthClient(linkStatus("https://login.example/a/retry")))
            let waiting = await waitUntil { flow.phase == .waitingAuthorization }
            precondition(waiting && tunnel.isRunning && tunnel.starts == 2, "a failed reconnect is tried again: \(flow.phase) \(tunnel.starts)")
            flow.cancel()
        }
        // C3) 两次都失败：恢复按需规则、显示错误；点“重试”能重新连上。
        do {
            let tunnel = FailingTunnel(failures: 2)
            let flow = makeSlowFlow(tunnel, ManualClock(), SettingsBox())
            let client = AuthClient(linkStatus("https://login.example/a/twice"))
            flow.start(client: client)
            let failed = await waitUntil { flow.phase == .failed("start failed") }
            precondition(failed && tunnel.starts == 2 && tunnel.restores == 1, "error shown, rules back: \(flow.phase) \(tunnel.starts) \(tunnel.restores)")
            flow.start(client: client)
            let waiting = await waitUntil { flow.phase == .waitingAuthorization }
            precondition(waiting && tunnel.isRunning && tunnel.starts == 3, "retry works: \(flow.phase)")
            flow.cancel()
        }
        // C4) 重连的启动途中用户断开：不再试，也不恢复按需规则。
        do {
            let tunnel = FailingTunnel(failures: 0)
            tunnel.userStopsDuringStart = true
            let flow = makeSlowFlow(tunnel, ManualClock(), SettingsBox())
            flow.start(client: AuthClient(linkStatus("https://login.example/a/off2")))
            let failed = await waitUntil { if case .failed = flow.phase { return true }; return false }
            precondition(failed && tunnel.starts == 1 && tunnel.restores == 0 && !tunnel.isRunning, "the user's disconnect holds")
        }
        // D) 轮询 40 次、状态没变：不发布界面更新，也不碰系统 VPN。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/poll"))
            flow.start(client: client)
            let waiting = await waitUntil { flow.phase == .waitingAuthorization }
            precondition(waiting, "waiting")
            var publishes = 0
            let observer = flow.objectWillChange.sink { _ in publishes += 1 }
            for _ in 0..<40 {
                let calls = client.statusCalls
                try? await Task.sleep(nanoseconds: 1_000_000)
                clock.advance(1.5)
                let polled = await waitUntil { client.statusCalls > calls }
                precondition(polled, "poll continues")
            }
            precondition(publishes == 0, "unchanged polls must not publish: \(publishes)")
            precondition(tunnel.startCalls == 0 && tunnel.stopCalls == 0, "polling never touches the VPN")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done && publishes > 0, "a real change is still published")
            _ = observer
        }

        // 1) VPN 没开：保存 enable、启动 VPN、拿到链接自动弹窗口、成功后自动关窗并刷新。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/one"))
            flow.start(client: client)
            let opened = await waitUntil { flow.phase == .waitingAuthorization && windows.windows.count == 1 }
            precondition(opened, "auto opened login window: phase=\(flow.phase) windows=\(windows.windows.count)")
            precondition(box.settings.enable && box.saves == 1, "enable saved")
            precondition(box.refreshes == 1, "refresh after settings save")
            precondition(tunnel.startCalls == 1 && tunnel.stopCalls == 0, "started VPN once without stopping")
            precondition(windows.windows[0].url.absoluteString == "https://login.example/a/one", "window URL")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "reached authorized: \(flow.phase)")
            precondition(windows.windows[0].closed, "app actively closes the login window on success")
            precondition(flow.loginURL == nil, "login URL cleared after success")
            precondition(box.refreshes == 2, "refresh network after authorized")
            flow.reset()
            precondition(flow.phase == .idle, "reset returns idle")
        }

        // 2) VPN 已开且核心里 Tailscale 已启用：不重启 VPN。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/already"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "opened login window")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "authorized")
            precondition(tunnel.stopCalls == 0 && tunnel.startCalls == 0,
                         "VPN already running with Tailscale enabled must not restart: stop=\(tunnel.stopCalls) start=\(tunnel.startCalls)")
            precondition(box.saves == 0 && box.refreshes == 1, "no settings write, only authorized refresh")
        }

        // 3) VPN 已开但配置真的变了（Tailscale 原本未启用）：重连使开关生效。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = false
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/changed"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "opened after reconnect")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "authorized")
            precondition(box.settings.enable && box.saves == 1, "enable saved")
            precondition(tunnel.stopCalls == 1 && tunnel.startCalls == 1,
                         "config change reconnects once: stop=\(tunnel.stopCalls) start=\(tunnel.startCalls)")
        }

        // 4) 用户自己关掉窗口：回到未登录状态可继续；同一个链接重新打开，不重走流程。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/closed"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "window opened")
            windows.windows[0].userClose()
            let closed = await waitUntil { flow.phase == .windowClosed }
            precondition(closed, "user close moves to windowClosed: \(flow.phase)")
            precondition(flow.loginURL == "https://login.example/a/closed", "link retained")
            let callsBefore = client.statusCalls
            flow.reopen(client: client)
            precondition(flow.phase == .waitingAuthorization, "reopen enters waiting")
            precondition(windows.windows.count == 2 && windows.windows[1].url.absoluteString == "https://login.example/a/closed",
                         "same link reopens without fetching a new one")
            precondition(client.loginCalls == 0, "no new link requested while link still valid")
            precondition(tunnel.stopCalls == 0 && tunnel.startCalls == 0, "no VPN touch during reopen")
            _ = callsBefore
            client.status = runningStatus()
            flow.checkNow(client: client)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done && windows.windows[1].closed, "second window closed on success")
        }

        // 5) 链接过期自动换新：旧窗口被关掉，请求新链接并自动打开新链接窗口。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/expired"))
            client.onLogin = { client.status = linkStatus("https://login.example/a/fresh") }
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "initial window opened")
            // 等轮询进入 sleep 后把时间推过 15 分钟链接有效期。
            try? await Task.sleep(nanoseconds: 10_000_000)
            clock.advance(15 * 60 + 1)
            let asked = await waitUntil { client.loginCalls >= 1 && flow.phase == .requestingLink }
            precondition(asked, "expired link asks for fresh link: phase=\(flow.phase) loginCalls=\(client.loginCalls)")
            clock.advance(1.5)
            let refreshed = await waitUntil { windows.windows.count == 2 && flow.phase == .waitingAuthorization }
            precondition(refreshed, "expired link replaced automatically: phase=\(flow.phase) windows=\(windows.windows.count) loginCalls=\(client.loginCalls)")
            precondition(client.loginCalls >= 1, "asked core for a fresh login link")
            precondition(windows.windows[0].closed, "old window closed")
            precondition(windows.windows[1].url.absoluteString == "https://login.example/a/fresh", "new link window: \(windows.windows[1].url)")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done && windows.windows[1].closed, "authorized and new window closed")
        }

        // 6) 登录中 VPN 断开：明确失败并关闭窗口。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/drop"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "window opened")
            tunnel.isRunning = false
            clock.advance(1.5)
            let failed = await waitUntil { if case .failed = flow.phase { return true }; return false }
            precondition(failed, "VPN disconnect fails flow: \(flow.phase)")
            if case .failed(let message) = flow.phase {
                precondition(message.contains("tailnet.login.vpnDisconnected") || message.contains("VPN 已断开"), "reason: \(message)")
            }
            precondition(windows.windows[0].closed, "window closed on failure")
            precondition(!flow.isBusy, "not busy after failure")
        }

        // 7) 需要管理员批准：明确进入批准状态，不显示成未登录、不转圈；批准后自动完成。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/approval"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "window opened")
            client.status = approvalStatus()
            clock.advance(1.5)
            let approval = await waitUntil { flow.phase == .needsApproval }
            precondition(approval, "entered needsApproval: \(flow.phase)")
            precondition(windows.windows[0].closed, "login window closed once login succeeded")
            precondition(flow.phase != .authorized && flow.isBusy, "approval is not treated as logged out or done")
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "approved state becomes authorized: \(flow.phase)")
            // 页面未点登录但核心已在等待批准：observe 也显示批准态。
            let idleFlow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: WindowBox())
            idleFlow.observe(status: approvalStatus())
            precondition(idleFlow.phase == .needsApproval, "observe maps approval state")
        }

        // 8) 随时取消：关闭窗口、清掉链接、停止轮询。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/cancel"))
            flow.start(client: client)
            let opened = await waitUntil { windows.windows.count == 1 }
            precondition(opened, "window opened")
            flow.cancel()
            precondition(flow.phase == .idle && flow.loginURL == nil, "cancel resets state")
            precondition(windows.windows[0].closed, "cancel closes window")
            let calls = client.statusCalls
            clock.advance(1.5)
            try? await Task.sleep(nanoseconds: 20_000_000)
            precondition(client.statusCalls == calls, "no polling after cancel")
        }

        // 9) 从后台/Safari 回来：checkNow 立刻查询，不等下一次轮询。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/foreground"))
            flow.start(client: client)
            let opened = await waitUntil { flow.phase == .waitingAuthorization && windows.windows.count == 1 }
            precondition(opened, "window opened")
            let timeBefore = clock.now()
            let callsBefore = client.statusCalls
            client.status = runningStatus()
            flow.checkNow(client: client)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "checkNow queried immediately: \(flow.phase)")
            precondition(client.statusCalls > callsBefore, "status queried immediately after foreground")
            precondition(clock.now() == timeBefore, "completed without advancing the poll clock")
            precondition(windows.windows[0].closed, "window closed on success")
        }

        // 10) 瞬时 meshStatus 失败：连续 3 次才失败，成功一次即清零。
        do {
            let tunnel = FakeTunnel(), clock = ManualClock(), box = SettingsBox(), windows = WindowBox()
            tunnel.isRunning = true
            box.settings.enable = true
            let flow = makeFlow(tunnel: tunnel, clock: clock, box: box, windows: windows)
            let client = AuthClient(linkStatus("https://login.example/a/retry"))
            flow.start(client: client)
            _ = await waitUntil { flow.phase == .waitingAuthorization }
            client.statusError = "temporary"
            clock.advance(1.5)
            let first = await waitUntil { client.statusCalls >= 2 }
            precondition(first, "first failure polled")
            client.statusError = nil
            client.status = runningStatus()
            clock.advance(1.5)
            let done = await waitUntil { flow.phase == .authorized }
            precondition(done, "one transient failure recovers")
        }

        print("PASS: Tailnet login flow VPN reuse/reconnect, auto window + auto close, user close/continue, link expiry renewal, VPN drop, needs approval, cancel and foreground immediate check")
    }
}
'''

def compile_and_run(directory: Path, flow_source: Path, label: str):
    stubs = directory / f'Stubs-{label}.swift'
    stubs.write_text(STUBS, encoding='utf-8')
    binary = directory / f'login-tests-{label}'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/TailnetDevices.swift'),
        str(flow_source),
        '-o', str(binary),
    ], check=True)
    return subprocess.run([str(binary)], capture_output=True, text=True)

with tempfile.TemporaryDirectory(prefix='concord-login-tests-') as temporary:
    directory = Path(temporary)
    flow_src = ROOT / 'ConcordiOS/Models/TailnetLoginFlow.swift'
    result = compile_and_run(directory, flow_src, 'base')
    if result.returncode != 0:
        print(result.stdout)
        print(result.stderr)
        raise SystemExit(result.returncode)
    print(result.stdout.strip())

    source = flow_src.read_text(encoding='utf-8')
    # Waiting for user authorization polls outside NetworkStore's serial queue;
    # it must never enqueue through the store or hold up a concurrent WireGuard save.
    for forbidden in ['tailscaleConfigurationChanged', 'applyWireGuardSave', 'selectRest(', 'enqueue(']:
        assert forbidden not in source, f'Tailnet login flow must not occupy NetworkStore queue via {forbidden}'
    print('PASS: Tailnet login flow waits for authorization outside NetworkStore serial queue')
    mutations = [
        ('a failed reconnect leaves the VPN off',
         "catch where restart && !(error is CancellationError)", "catch where false && !(error is CancellationError)"),
        ('On-Demand is not restored after a failed reconnect',
         '                    await tunnel.restoreOnDemandAfterFailedReconnect(expectedGeneration: generation)\n', ''),
        ('the retry ignores a disconnect by the user',
         'if tunnel.mayRetryStart(since: generation) {', 'if true {'),
        ('foreground cancels the VPN start', 'isBusy, phase != .preparing else', 'isBusy else'),
        ('user disconnect ignored during login restart',
         'guard tunnel.userStopGeneration == generation else {', 'guard true || generation == 0 else {'),
        ('login cancel stops the VPN restart halfway',
         '        try await work.value\n    }', """        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }"""),
        ('unchanged poll publishes', 'if status != current { status = current }', 'status = current'),
        ('VPN already enabled still restarts',
         '''                if !wasEnabled {
                    // VPN 在跑''',
         '''                if true {
                    // VPN 在跑'''),
        ('does not auto-open login window',
         '''                phase = .waitingAuthorization
                if let url = Self.safeURL(urlText) { presentWindow(url) }''',
         '''                phase = .waitingAuthorization'''),
        ('does not auto-close window on success',
         '''                phase = .authorized
                shouldAutomaticallyPresent = false
                closeWindow()''',
         '''                phase = .authorized
                shouldAutomaticallyPresent = false'''),
        ('approval misreported as not logged in / spinner',
         '''            if state == "needsapproval" || state == "needsmachineauth" {
                shouldAutomaticallyPresent = false
                closeWindow()
                awaitingFreshLink = false
                staleURL = nil
                linkDeadline = nil
                linkRequestDeadline = nil
                if phase != .needsApproval { phase = .needsApproval }''',
         '''            if state == "needsapproval" || state == "needsmachineauth" {
                phase = .requestingLink'''),
    ]
    def reverse_check(item):
        index, (label, old, new) = item
        assert old in source, f'missing mutation target: {label}'
        mutated = directory / f'MutatedFlow{index}.swift'
        mutated.write_text(source.replace(old, new), encoding='utf-8')
        reverse = compile_and_run(directory, mutated, f'm{index}')
        assert reverse.returncode != 0, f'reverse check failed: {label}'
        return f'REVERSE OK ({label}): mutated code failed behavior tests with exit {reverse.returncode}'
    with ThreadPoolExecutor(4) as pool:
        for line in pool.map(reverse_check, enumerate(mutations)):
            print(line)
