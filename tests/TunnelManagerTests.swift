import Foundation
import Combine

func fail(_ message: String) -> Never { print("FAIL: \(message)"); exit(1) }
func check(_ condition: Bool, _ message: String) { if !condition { fail(message) } }

/// Runs the real TunnelManager against the fake system, one case per process.
/// App 的等待按这个倍数加速。
var speed = 5.0

@main
@MainActor
struct TunnelManagerTests {
    static let system = FakeSystem.shared
    static var tunnel: TunnelManager { TunnelManager.shared }

    static func wait(_ what: String, seconds: Double = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { fail("\(what): did not happen; status \(tunnel.status), log \(system.log)") }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
    static func settle(_ seconds: Double = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    static func connected(onDemand: Bool = false) async {
        system.install(status: .connected, onDemand: onDemand)
        await wait("known status") { tunnel.status == .connected }
        if onDemand {
            OnDemandStore.shared.enabled = true
            await settle()
            check(system.savedOnDemand == true, "On-Demand is on")
        }
        await settle()
        system.log = []
    }

    /// 等很久的场景用。要在读时钟之前调用。
    static func hurry(_ factor: Double) {
        speed = factor
        let began = Date()
        suspendedFor = 0
        tunnel.now = { began.addingTimeInterval(Date().timeIntervalSince(began) * factor + suspendedFor) }
    }
    /// 挂起期间钟表照走、代码不跑：直接把钟往后拨。
    static var suspendedFor: TimeInterval = 0
    /// App 在下一次长 `poll` 的等待里被挂起 `seconds` 秒。`resumed` 从恢复那次起，每次同样的等待结束时调用。
    static func suspend(_ seconds: TimeInterval, during poll: UInt64 = 200_000_000,
                        resumed: @escaping @MainActor (Int) -> Void = { _ in }) {
        let sleep = tunnel.sleep
        var polls = 0
        tunnel.sleep = { nanoseconds in
            try await sleep(nanoseconds)
            guard nanoseconds == poll else { return }
            await MainActor.run {
                polls += 1
                if polls == 1 { suspendedFor += seconds }
                resumed(polls)
            }
        }
    }
    /// 一次停在“连接中”的启动，只记之后的动作。
    static func pendingStart() async {
        await connected()
        await tunnel.stop()
        system.log = []
        system.stepDelay = 60
    }
    static func appStops() -> [TunnelAppStopRecord] {
        TunnelAppStopRecord.load(from: ConfigStore.sharedFileURL(name: TunnelAppStopRecord.fileName)!)
    }
    static var starts: Int { system.log.filter { $0 == "start" }.count }

    /// 真实的登录流程：VPN 开着、Tailscale 关着，所以会先停再启。
    static func login() -> TailnetLoginFlow {
        let flow = TailnetLoginFlow(dependencies: .init(
            tunnel: tunnel, clock: SystemTailnetClock(), refreshNetwork: {},
            loadSettings: { TailnetSettings() }, saveSettings: { _ in }, openURL: { _ in },
            openLoginWindow: { _, _ in NoopTailnetLoginWindow() }, pollInterval: 5_000_000))
        flow.start(client: ConcordClient())
        return flow
    }
    static func ended(_ flow: TailnetLoginFlow) async {
        await wait("the login ends", seconds: 12) {
            if case .failed = flow.phase { return true }
            return flow.phase == .authorized
        }
        await settle()
    }
    static func checkOff(_ what: String) {
        check(system.status == .disconnected && tunnel.status == .disconnected, "\(what): stays off: \(system.log)")
        check(system.savedOnDemand == false, "\(what): without On-Demand: \(system.log)")
    }

    static let cases: [(String, () async -> Void)] = [
        // 登录触发的重连途中，用户从系统设置断开。
        ("settingsStopDuringLogin", {
            await connected(onDemand: true)
            system.stepDelay = 0.6
            let flow = login()
            await wait("connecting") { starts == 1 && system.status == .connecting }
            await settle(0.1)
            system.userTurnsOff()
            await ended(flow)
            checkOff("the user's disconnect")
            check(starts == 1 && flow.phase != .authorized, "no second start: \(system.log)")
            check(!tunnel.unexpectedDisconnect, "and no surprise")
            // 之后用户自己点连接，旧记录不能拦住它。
            do { try await tunnel.start() } catch { fail("the next tap: \(error)") }
            await wait("the On-Demand rules") { system.savedOnDemand == true }
        }),
        // 记录没写成（扩展被直接结束）：不能证明不是用户断开的，就不自动重试。
        ("endWithoutReason", {
            await connected(onDemand: true)
            system.stepDelay = 0.6
            let flow = login()
            await wait("connecting") { starts == 1 && system.status == .connecting }
            system.userTurnsOff(recorded: false)
            await ended(flow)
            checkOff("no reason given")
            check(starts == 1, "no second start: \(system.log)")
            system.stepDelay = 0.05
            let again = login()
            await ended(again)
            check(again.phase == .authorized, "the user can try again: \(again.phase)")
        }),
        ("loginRetriesFailure", {
            await connected(onDemand: true)
            system.startResults = [.failed]
            let flow = login()
            await ended(flow)
            check(flow.phase == .authorized && starts == 2, "a failure the extension explains is tried again: \(flow.phase) \(system.log)")
            system.startResults = [.failed, .failed]
            let twice = login()
            await ended(twice)
            check(starts == 4 && system.savedOnDemand == true, "then the rules come back: \(system.log)")
        }),
        // 等候重连时用户已经在系统设置里断开：排在后面的启动不能再连上。
        ("settingsStopBeforeRestart", {
            await connected(onDemand: true)
            let generation = tunnel.userStopGeneration
            system.stopDelay = 0.3
            system.userTurnsOff()
            do { try await tunnel.start(since: generation); fail("must not start") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle(0.5)
            checkOff("an earlier disconnect")
            check(starts == 0 && !tunnel.mayRestart(since: generation), "never started: \(system.log)")
        }),
        ("settingsStopWhileConnected", {
            await connected(onDemand: true)
            system.userTurnsOff()
            await settle(0.5)
            checkOff("Control Center")
            check(!tunnel.unexpectedDisconnect && tunnel.lastError == nil, "nothing to report")
        }),
        // 有“不自动连接”的 Wi-Fi 时，系统也会自己断开：规则要留着，离开后才能连回来。
        ("onDemandDisconnectKeepsRules", {
            await connected(onDemand: true)
            OnDemandStore.shared.excludedSSIDs = ["office"]
            await settle()
            system.userTurnsOff()
            await settle(0.5)
            check(system.savedOnDemand == true, "the rules stay: \(system.log)")
        }),
        // App 自己的停止在扩展看来也是“用户停止”，不能算成用户断开。
        ("ownStopIsNotTheUser", {
            await connected(onDemand: true)
            let generation = tunnel.userStopGeneration
            do { try await tunnel.restart() } catch { fail("\(error)") }
            check(tunnel.status == .connected && tunnel.userStopGeneration == generation, "a restart is ours: \(system.log)")
            await wait("the On-Demand rules") { system.savedOnDemand == true }
        }),
        ("slowStart", {
            hurry(40)
            await connected()
            for seconds in [13.0, 20, 44] {
                await tunnel.stop()
                system.startResults = [.slow(seconds)]
                let before = starts
                do { try await tunnel.start() } catch { fail("\(seconds) s: \(error)") }
                check(tunnel.status == .connected && starts == before + 1, "\(seconds) s: connects at the first attempt: \(system.log)")
            }
        }),
        ("stuckIsRestartedOnce", {
            hurry(40)
            await connected(onDemand: true)
            await tunnel.stop()
            system.log = []
            system.attempts = []
            system.startResults = [.slow(1_000)]
            do { try await tunnel.start() } catch { fail("the new process: \(error)") }
            check(starts == 2 && system.attempts == [1, 2] && tunnel.lastError == nil, "one restart: \(system.log) \(system.attempts)")
            // 两次都卡死：在界面的限制内报错；登录流程也不再加一次。
            system.log = []
            system.startResults = [.slow(1_000), .slow(1_000), .slow(1_000)]
            let began = tunnel.now()
            let flow = login()
            await ended(flow)
            check(starts == 2 && tunnel.lastError != nil, "never a third: \(system.log)")
            check(tunnel.now().timeIntervalSince(began) < TunnelTiming.uiStart, "before the screen gives up")
            system.startResults = []
            do { try await tunnel.start() } catch { fail("the next tap: \(error)") }
        }),
        ("userStopsStuckStart", {
            hurry(40)
            await connected(onDemand: true)
            system.startResults = [.slow(1_000)]
            let restart = Task { try await tunnel.restart() }
            await wait("connecting") { starts == 1 }
            await settle(0.3)
            system.userTurnsOff()
            do { try await restart.value; fail("must not succeed") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle()
            checkOff("Settings during a stuck start")
            check(starts == 1, "no restart: \(system.log)")
        }),
        // 重连的间隙里状态已经是“已断开”，快捷指令和链接的断开仍要取消后面的启动。
        ("stopInTheGap", {
            await connected(onDemand: true)
            let generation = tunnel.userStopGeneration
            await tunnel.stopForReconnect(willRestart: true)
            check(tunnel.status == .disconnected, "in the gap")
            let outcome = await VPNPowerController.stop()
            check(outcome == .stopped, "answered: \(outcome)")
            do { try await tunnel.start(since: generation); fail("must not start") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle()
            checkOff("a disconnect in the gap")
            check(starts == 0, "never started: \(system.log)")
            let next = await VPNPowerController.start()
            check(next == .started, "the switch is free again: \(next)")
            // 等旧进程退出的那段时间也一样。
            system.startResults = [.refused]
            system.log = []
            let sleep = tunnel.sleep
            tunnel.sleep = {
                if $0 == UInt64(TunnelTiming.oldProcessWait * 1_000_000_000) { _ = await VPNPowerController.stop() }
                try await sleep($0)
            }
            do { try await tunnel.restart(); fail("must not start") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle()
            checkOff("a disconnect while waiting")
            check(starts == 1, "no second start: \(system.log)")
        }),
        // 等旧进程退出时，按需连接先启动了：接着等它，不再启动第二次。
        ("onDemandStartsFirst", {
            await connected()
            await tunnel.stop()
            system.log = []
            system.startResults = [.refused]
            let sleep = tunnel.sleep
            tunnel.sleep = {
                try await sleep($0)
                if $0 == UInt64(TunnelTiming.oldProcessWait * 1_000_000_000) {
                    system.stepDelay = 0.4
                    system.startOnDemand()
                }
            }
            do { try await tunnel.start() } catch { fail("\(error)") }
            check(tunnel.status == .connected && system.log.filter { $0.hasPrefix("start") } == ["start"], "one VPN, started once: \(system.log)")
        }),
        ("restartSurvivesCancel", {
            await connected(onDemand: true)
            let page = Task {
                await tunnel.stopForReconnect(willRestart: true)
                try? await tunnel.start()
            }
            await wait("the stop") { system.log.contains("stop") }
            page.cancel()
            _ = await page.value
            await wait("connected again") { tunnel.status == .connected }
            check(system.log.filter { $0 == "stop" || $0 == "start" } == ["stop", "start"], "stop, then start: \(system.log)")
            await wait("the On-Demand rules") { system.savedOnDemand == true }
        }),
        ("userStopWins", {
            await connected(onDemand: true)
            // As NetworkStore restarts: not after a stop by the user.
            let restart = Task {
                let generation = tunnel.userStopGeneration
                await tunnel.stopForReconnect(willRestart: true)
                if tunnel.userStopGeneration == generation { try? await tunnel.start() }
            }
            await wait("the stop") { system.log.contains("stop") }
            await tunnel.stop()
            await restart.value
            await settle()
            check(tunnel.status == .disconnected && !system.log.contains("start"), "the user's stop holds: \(system.log)")
            check(system.savedOnDemand == false, "nothing brings the VPN back")
        }),
        ("rulesReturnWhenStopFails", {
            await connected(onDemand: true)
            system.ignoresStop = true
            await tunnel.stopForReconnect(willRestart: true)
            check(tunnel.status == .connected, "still up")
            check(system.savedOnDemand == true, "the On-Demand rules are back: \(system.log)")
        }),
        ("failedClearIsRetried", {
            await connected(onDemand: true)
            system.failSaves = true
            await OnDemandStore.shared.suspendRules()
            check(system.savedOnDemand == true, "the system still has the rules")
            system.failSaves = false
            await OnDemandStore.shared.suspendRules()
            check(system.savedOnDemand == false, "the next clear is really saved: \(system.log)")
        }),
        ("removedInSettings", {
            await connected()
            system.removeConfiguration()
            tunnel.appDidBecomeActive()
            await wait("shown as off") { tunnel.status == .disconnected }
            check(!tunnel.isRunning, "not running")
            await tunnel.stop()
            await settle()
            check(!system.log.contains("create"), "a stop does not create a configuration: \(system.log)")
            // Starting is what creates it again.
            try? await tunnel.start()
            check(system.log.contains("create") && tunnel.status == .connected, "start works again: \(system.log)")
        }),
        ("droppedInBackground", {
            await connected()
            // The notification never reached the suspended app.
            system.reportsWhenLoaded = false
            system.status = .disconnected
            tunnel.appDidBecomeActive()
            await wait("the notice") { tunnel.unexpectedDisconnect }
            check(tunnel.status == .disconnected, "shown as off")
        }),
        ("stoppedByUserInBackground", {
            await connected()
            await tunnel.stop()
            tunnel.appDidBecomeActive()
            await settle()
            check(!tunnel.unexpectedDisconnect, "the user's own stop is no surprise")
        }),
        ("failedReadChangesNothing", {
            await connected()
            system.failLoads = true
            tunnel.appDidBecomeActive()
            await settle()
            check(tunnel.status == .connected && !tunnel.unexpectedDisconnect, "keeps what is known")
        }),
        ("coldLaunch", {
            system.failLoads = true
            system.install(status: .connected)
            check(await tunnel.ensureStatusKnown() == false, "unknown, not off")
            check(tunnel.status == .invalid, "nothing invented")
            system.failLoads = false
            check(await tunnel.ensureStatusKnown(), "known after a read")
            check(tunnel.status == .connected && !tunnel.unexpectedDisconnect, "the VPN that was running")
        }),
        // Loading the configuration makes the system report the status again.
        // Following up on each report by loading once more grew without end.
        ("noStatusLoop", {
            await connected()
            var published = 0
            let subscription = tunnel.$status.dropFirst().sink { _ in published += 1 }
            let loads = system.loads
            for _ in 0..<5 { system.set(.connected); await settle(0.02) }
            await settle()
            check(published == 0 && system.loads == loads, "repeats: \(published) changes, \(system.loads - loads) loads")
            for _ in 0..<3 {
                NotificationCenter.default.post(name: .NEVPNConfigurationChange, object: nil)
                system.set(.reasserting); await settle(0.05)
                system.set(.connected); await settle(0.05)
            }
            await settle(0.5)
            check(system.loads - loads <= 6, "bounded: \(system.loads - loads) loads")
            let settled = system.loads
            await settle(0.5)
            check(system.loads == settled, "and it ends")
            _ = subscription
        }),
        // 旧进程正在退出：两种情况都要等它结束，由新进程再启动一次。
        ("refusedByExitingProcess", {
            for result in [FakeSystem.StartResult.refused, .swallowed] {
                await connected(onDemand: true)
                system.startResults = [result]
                system.startedAt = []
                let generation = tunnel.userStopGeneration
                await tunnel.stopForReconnect(willRestart: true)
                do { try await tunnel.start() } catch { fail("\(result): \(error)") }
                check(tunnel.status == .connected && tunnel.userStopGeneration == generation, "\(result): up again")
                check(system.startedAt.count == 2 && system.startedAt[1].timeIntervalSince(system.startedAt[0]) >= TunnelTiming.oldProcessWait,
                      "\(result): waited for the old process")
                check(tunnel.lastError == nil && !tunnel.unexpectedDisconnect, "\(result): nothing to report")
                await wait("the On-Demand rules") { system.savedOnDemand == true }
            }
        }),
        // 保存系统 VPN 设置很慢：这段时间不能从等待扩展的时间里扣。
        ("slowPreferences", {
            hurry(40)
            await connected()
            await tunnel.stop()
            system.saveDelay = 10 / speed
            system.startResults = [.slow(44)]
            do { try await tunnel.start() } catch { fail("the time to save counts against the start: \(error)") }
            check(tunnel.status == .connected, "up")
        }),
        ("refusedTwice", {
            await connected(onDemand: true)
            system.startResults = [.refused, .refused, .refused]
            await tunnel.stopForReconnect(willRestart: true)
            do { try await tunnel.start(); fail("must fail") } catch {}
            await settle()
            check(system.log.filter { $0 == "start" }.count == 2, "one retry only: \(system.log)")
            check(tunnel.lastError != nil && tunnel.status == .disconnected, "and it is reported")
        }),
        ("failureIsNotRetried", {
            await connected()
            await tunnel.stop()
            system.startResults = [.failed]
            do { try await tunnel.start(); fail("must fail") } catch {}
            check(system.log.filter { $0 == "start" }.count == 1 && tunnel.lastError != nil, "a real failure: \(system.log)")
        }),
        ("userStopsWhileWaitingForOldProcess", {
            await connected(onDemand: true)
            system.startResults = [.refused]
            await tunnel.stopForReconnect(willRestart: true)
            // 正好在等旧进程结束的时候断开。
            let sleep = tunnel.sleep
            var stopped = false
            tunnel.sleep = {
                if $0 == UInt64(TunnelTiming.oldProcessWait * 1_000_000_000) { stopped = true; await tunnel.stop() }
                try await sleep($0)
            }
            defer { tunnel.sleep = sleep; check(stopped, "the wait was reached") }
            do { try await tunnel.start(); fail("must not succeed") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle(0.5)
            check(system.log.filter { $0 == "start" }.count == 1 && tunnel.status == .disconnected, "stays off: \(system.log)")
            check(system.savedOnDemand == false, "without On-Demand")
        }),
        // 扩展停止可能要 16 秒（Tailscale 10 秒）：App 不能先放弃。
        ("slowStopThenStart", {
            await connected()
            system.stopDelay = TunnelTiming.extensionStop / speed
            await tunnel.stopForReconnect(willRestart: true)
            check(tunnel.status == .disconnected, "waited for the whole stop: \(tunnel.status)")
            do { try await tunnel.start() } catch { fail("\(error)") }
            // 用户在系统设置里断开，马上又在 App 里点连接：等停完再启动。
            system.userTurnsOff()
            do { try await tunnel.start() } catch { fail("start during a stop: \(error)") }
            check(tunnel.status == .connected, "up again")
        }),
        ("rulesReturnAfterFailedReconnect", {
            await connected(onDemand: true)
            system.startResults = [.failed]
            await tunnel.stopForReconnect(willRestart: true)
            let generation = tunnel.userStopGeneration
            try? await tunnel.start()
            await tunnel.restoreOnDemandAfterFailedReconnect(expectedGeneration: generation)
            await settle()
            check(system.savedOnDemand == true && tunnel.lastError != nil, "rules back, error shown: \(system.log)")
            // 用户断开之后不能装回去。
            await tunnel.stop()
            await tunnel.restoreOnDemandAfterFailedReconnect(expectedGeneration: generation)
            await settle()
            check(system.savedOnDemand == false, "not after a disconnect by the user")
        }),
        // App 发起连接后被挂起，挂起期间已经连上：回来时不能把它停掉。
        ("connectedWhileSuspended", {
            await pendingStart()
            suspend(572) { if $0 == 1 { system.set(.connected) } }
            do { try await tunnel.start() } catch { fail("connected while suspended: \(error) \(system.log)") }
            check(tunnel.status == .connected && !system.log.contains("stop"), "left running: \(system.log)")
            check(tunnel.lastError == nil && starts == 1, "nothing to report")
        }),
        // 刚恢复时状态还是旧的“连接中”，稍后才变成“已连接”。
        ("staleStatusAfterSuspension", {
            await pendingStart()
            suspend(572) { if $0 == 4 { system.set(.connected) } }
            do { try await tunnel.start() } catch { fail("stale status: \(error) \(system.log)") }
            check(tunnel.status == .connected && !system.log.contains("stop"), "left running: \(system.log)")
        }),
        ("shortSuspension", {
            await pendingStart()
            suspend(20) { if $0 == 4 { system.set(.connected) } }
            do { try await tunnel.start() } catch { fail("\(error)") }
            check(tunnel.status == .connected && !system.log.contains("stop"), "left running: \(system.log)")
        }),
        // 一直连不上：清醒的时间用完仍然停止并报错，并记下是 App 停的。
        ("neverConnectsAfterSuspension", {
            hurry(20)
            await pendingStart()
            suspend(572)
            let began = tunnel.now()
            do { try await tunnel.start(); fail("must time out") } catch TunnelError.startFailed {} catch { fail("\(error)") }
            let awake = tunnel.now().timeIntervalSince(began) - 572
            let limit = TunnelTiming.extensionStart + TunnelTiming.appMargin
            check(awake >= limit - 1 && awake < limit + 15, "the usual limit, counted awake: \(awake) of \(limit)")
            check(system.log.filter { $0 == "start" || $0 == "stop" } == ["start", "stop"], "one start, then stopped: \(system.log)")
            check(tunnel.lastError != nil, "reported")
            let record = appStops().last
            check(record?.source == "启动确认超时" && (record?.suspendedSeconds ?? 0) > 500 && (record?.secondsSinceResume ?? 0) > 40, "recorded: \(String(describing: record))")
        }),
        ("userCancelsAfterSuspension", {
            await pendingStart()
            var stop: Task<Void, Never>?
            suspend(572) { if $0 == 2 { stop = Task { await tunnel.stop() } } }
            let began = Date()
            do { try await tunnel.start(); fail("must not succeed") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            check(Date().timeIntervalSince(began) < 3, "at once")
            await stop?.value
            check(system.status == .disconnected && starts == 1, "stays off: \(system.log)")
            check(appStops().last?.source.hasPrefix("关闭 VPN") == true, "recorded as the user's: \(appStops())")
        }),
        // 启动前在等上一次停完，这时被挂起：不能放弃启动。
        ("suspendedWaitingForStop", {
            await connected()
            system.stopDelay = 1
            system.userTurnsOff()
            suspend(600, during: 100_000_000)
            do { try await tunnel.start() } catch { fail("\(error) \(system.log)") }
            check(tunnel.status == .connected, "up again: \(system.log)")
        }),
        // 停止途中被挂起：停完了才算结束，后面的重启照常。
        ("suspendedWhileStopping", {
            await connected()
            system.stopDelay = 1
            suspend(600)
            await tunnel.stopForReconnect(willRestart: true)
            check(tunnel.status == .disconnected, "waited for the whole stop: \(tunnel.status)")
        }),
        // 探测途中被挂起，调用超时：不算核心无响应，不重启。
        ("suspendedProbesDoNotCount", {
            await connected()
            var calls = 0
            ConcordClient.coreStatsHook = {
                calls += 1
                guard calls <= 4 else { return }
                try await Task.sleep(nanoseconds: 50_000_000)
                suspendedFor += 600
                throw FakeSystem.Failure()
            }
            system.set(.reasserting); await settle(0.05)
            system.set(.connected)
            await wait("a probe that counts", seconds: 15) { calls >= 5 }
            await settle()
            check(!system.log.contains("stop") && tunnel.zombieNotice == nil, "no restart: \(system.log)")
        }),
        ("startAndStop", {
            system.install(status: .disconnected)
            await wait("known status") { tunnel.status == .disconnected }
            AppCore.shared.isRunning = true
            try? await tunnel.start()
            check(tunnel.status == .connected && AppCore.shared.shutdowns > 0, "started, the app's own core is off")
            await tunnel.stop()
            check(tunnel.status == .disconnected && !tunnel.unexpectedDisconnect, "stopped")
            let first = Task { try await tunnel.start() }
            await wait("connecting") { system.log.filter { $0 == "start" }.count == 2 }
            await tunnel.stop()
            do { try await first.value; fail("a stopped start must not succeed") } catch TunnelError.startCancelled {} catch { fail("\(error)") }
            await settle()
            check(tunnel.status == .disconnected && tunnel.lastError == nil, "a stop during a start holds")
        }),
    ]

    static func main() async {
        UserDefaults.standard.removeObject(forKey: "ConcordiOS.ondemand.v1")
        hurry(speed)
        tunnel.sleep = { try await Task.sleep(nanoseconds: UInt64(Double($0) / speed)) }
        guard let name = CommandLine.arguments.dropFirst().first else {
            print(cases.map(\.0).joined(separator: "\n"))
            return
        }
        guard let test = cases.first(where: { $0.0 == name }) else { fail("no case \(name)") }
        let limit = Task.detached { try await Task.sleep(nanoseconds: 25_000_000_000); fail("\(name) hangs") }
        await test.1()
        limit.cancel()
        print("PASS: \(name)")
        exit(0)
    }
}
