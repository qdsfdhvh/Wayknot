import Foundation

// 用假时钟和假核心运行真正的 TunnelSupervisor。所有异步任务都排在主队列上，
// 只有当没有任何任务可做时假时钟才跳到下一个定时器，所以结果与机器负载无关。

private typealias EnqueueHook = @convention(thin) (UnownedJob, @convention(thin) (UnownedJob) -> Void) -> Void
nonisolated(unsafe) var activity = 0

func runEverythingOnMainQueue() {
    let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_task_enqueueGlobal_hook")!
    let hook: EnqueueHook = { job, _ in
        activity += 1
        MainActor.shared.enqueue(job)
    }
    symbol.assumingMemoryBound(to: EnqueueHook?.self).pointee = hook
}

final class FakeClock: TunnelClock {
    var now: TimeInterval = 1_000
    private var timers: [(at: TimeInterval, order: Int, work: () -> Void)] = []
    private var order = 0

    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        order += 1
        timers.append((now + max(0, seconds), order, work))
    }

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { c in after(seconds) { c.resume() } }
    }

    /// 主队列先进先出：再次轮到自己时活动数没变，说明所有任务都在等定时器。
    func run(until done: @escaping () -> Bool, limit: TimeInterval = 300) async {
        await withCheckedContinuation { finished in
            tick(end: now + limit, last: -1, done) { finished.resume() }
        }
    }

    private func tick(end: TimeInterval, last: Int, _ done: @escaping () -> Bool, _ finish: @escaping () -> Void) {
        DispatchQueue.main.async {
            if done() { return finish() }
            if activity == last {
                guard let next = self.timers.indices.min(by: { (self.timers[$0].at, self.timers[$0].order) < (self.timers[$1].at, self.timers[$1].order) }),
                      self.timers[next].at <= end else { return finish() }
                let timer = self.timers.remove(at: next)
                self.now = max(self.now, timer.at)
                timer.work()
            }
            self.tick(end: end, last: activity, done, finish)
        }
    }
}

/// 一个进程里的核心，规则与固定版本的 crates/rpc、crates/ffi 一致：同一会话的请求按顺序
/// 执行；会话关闭后调用立即失败，排队的不再执行，正在执行的会自己做完。
final class FakeCore {
    struct Closed: Error {}
    let clock: FakeClock
    init(_ clock: FakeClock) { self.clock = clock }
    /// 某一步要花多久；.infinity 表示卡死。
    var stepSeconds: [String: [TimeInterval]] = [:]
    var sessions = Set<Int>()
    var mostSessions = 0
    /// 正在运行的引擎属于哪次启动。
    var running: Int?
    var calls: [String] = []
    private var tail: [Int: Task<Void, Never>] = [:]
    private var waiting: [Int: [TunnelOneShot<Void>]] = [:]

    func take(_ name: String) async {
        let seconds: TimeInterval
        if var list = stepSeconds[name], !list.isEmpty {
            seconds = list.removeFirst()
            stepSeconds[name] = list
        } else {
            seconds = 0.05
        }
        if seconds > 0 { await clock.sleep(min(seconds, 10_000)) }
    }

    func rpc(_ name: String, session: Int) async throws {
        calls.append(name)
        guard sessions.contains(session) else { throw Closed() }
        let reply = TunnelOneShot<Void>()
        let before = tail[session]
        waiting[session, default: []].append(reply)
        tail[session] = Task {
            await before?.value
            guard self.sessions.contains(session) else { return }
            await self.take(name)
            if name == "engine.start" { self.running = session }
            if name == "engine.stop" { self.running = nil }
            reply.finish(.success(()))
        }
        try await withCheckedThrowingContinuation { reply.wait($0) }
    }

    func close(_ session: Int) {
        sessions.remove(session)
        for reply in waiting.removeValue(forKey: session) ?? [] { reply.finish(.failure(Closed())) }
    }
}

struct Refused: Error {}

final class FakeProvider: TunnelDriver {
    let core: FakeCore
    var clock: FakeClock { core.clock }
    unowned var supervisor: TunnelSupervisor
    var log: [String] = []
    var records: [String] = []
    var exitedAt: TimeInterval?
    var willExitBeforeReport = false
    var reported = 0
    var failAt: String?
    var onStep: ((TunnelBootStep, Int) -> Void)?
    var geoSeconds: TimeInterval = 0
    var finishedAfterStart: [Int] = []

    init(_ core: FakeCore, _ supervisor: TunnelSupervisor) { self.core = core; self.supervisor = supervisor }

    func begin(run: Int) { records.append("begin \(run)") }
    func prepareFiles(limit: TimeInterval) async { if geoSeconds > 0 { await clock.sleep(geoSeconds) } }
    func boot(_ run: TunnelBootRun) async throws {
        for step in TunnelBootStep.allCases {
            onStep?(step, run.id)
            do {
                try await run.step(step) { _ in
                    if self.failAt == step.rawValue { throw Refused() }
                    switch step {
                    case .coreStart:
                        self.core.calls.append(step.rawValue)
                        await self.core.take(step.rawValue)
                        guard !run.isCancelled else { throw TunnelBootError.cancelled }
                        self.core.sessions.insert(run.id)
                        self.core.mostSessions = max(self.core.mostSessions, self.core.sessions.count)
                    case .networkSettings: await self.core.take(step.rawValue)
                    default: try await self.core.rpc(step.rawValue, session: run.id)
                    }
                }
            } catch where step == .trafficReset || step == .configPatch {}
        }
    }
    func afterStart(run: Int) async {
        await core.take("usage")
        finishedAfterStart.append(run)
    }
    func stopCall(_ call: TunnelStopCall, limit: TimeInterval) async -> TunnelCallOutcome {
        guard let session = core.sessions.first else { return .ok }
        do { try await core.rpc(call.rawValue, session: session) } catch { return .failed }
        return .ok
    }
    func flushUsage(limit: TimeInterval) async throws {
        if let session = core.sessions.first { try await core.rpc("usage.flush", session: session) }
    }
    func closeSession(run: Int) async { core.close(run) }
    func recordRunning() { records.append("running") }
    func recordFailure(_ error: Error) { records.append("failed") }
    func willExit(reason: String) {
        records.append("will-exit")
        markedAt = clock.now
        willExitBeforeReport = reported == reportsBeforeExit
    }
    /// 决定退出的时间，App 从共享文件里读到的就是它。
    var markedAt: TimeInterval?
    var reportsBeforeExit = 0
    func exitProcess(after seconds: TimeInterval) { clock.after(seconds) { self.exitedAt = self.clock.now } }
    func log(_ line: String) { log.append(line) }
}

/// 系统和一个扩展进程。
final class Process {
    let clock: FakeClock
    let core: FakeCore
    let supervisor: TunnelSupervisor
    let provider: FakeProvider
    init(_ clock: FakeClock) {
        self.clock = clock
        core = FakeCore(clock)
        supervisor = TunnelSupervisor(clock: clock)
        provider = FakeProvider(core, supervisor)
    }

    final class Reply { var done = false; var error: Error?; var at: TimeInterval = 0; var rejected = false }

    func start(_ given: FakeProvider? = nil, attempt: Int = 1, limit: TimeInterval = TunnelTiming.extensionStart) -> Reply {
        let reply = Reply()
        supervisor.start(driver: given ?? provider, attempt: attempt, limit: limit, rejected: { reply.rejected = true }) { error in
            check(!reply.done, "a start is answered once")
            reply.done = true; reply.error = error; reply.at = self.clock.now
            self.provider.reported += 1
        }
        return reply
    }
    func stop() -> Reply {
        let reply = Reply()
        supervisor.willStop()
        supervisor.stop(driver: provider) {
            check(!reply.done, "a stop is answered once")
            reply.done = true; reply.at = self.clock.now
            self.provider.reported += 1
        }
        return reply
    }
    func finish(_ replies: Reply...) async { await clock.run(until: { replies.allSatisfy(\.done) }) }
    func settle(_ seconds: TimeInterval) async {
        var over = false
        clock.after(seconds) { over = true }
        await clock.run(until: { over })
    }
}

func check(_ ok: Bool, _ label: String) {
    if !ok { print("FAIL: \(label)"); exit(1) }
}
func isError(_ error: Error?, _ expected: TunnelBootError) -> Bool { (error as? TunnelBootError) == expected }

/// App 端的规则（判断用真实的 TunnelExitSignal）：扩展换了进程，就由新进程再启动一次。
/// TunnelManager 自己的流程在 test_tunnel_manager.py。
func startAsApp(_ process: Process, _ fresh: () -> Process) async -> (Process.Reply, Process) {
    let t0 = process.clock.now
    let first = process.start()
    await process.finish(first)
    guard first.error != nil else { return (first, process) }
    let record = TunnelStartupDiagnosticRecord(
        id: "run", stage: first.rejected ? TunnelStartupDiagnosticRecord.rejectedStage : TunnelStartupDiagnosticRecord.failedStage,
        date: Date())
    let signal = TunnelExitSignal.restart(
        startupID: "run", record: record, exitedAt: process.provider.markedAt.map(Date.init(timeIntervalSince1970:)),
        issuedAt: Date(timeIntervalSince1970: t0))
    guard let signal, let limit = TunnelExitSignal.restartLimit(remaining: t0 + TunnelTiming.appStart - process.clock.now) else {
        return (first, process)
    }
    await process.settle(TunnelTiming.oldProcessWait)
    check(process.provider.exitedAt != nil, "the old process is gone before the retry")
    let next = fresh()
    let second = next.start(attempt: signal == .stuck ? 2 : 1, limit: limit)
    await next.finish(second)
    return (second, next)
}

let T = TunnelTiming.self
let hang = TimeInterval.infinity

let cases: [(String, () async -> Void)] = [
    ("normal", {
        let p = Process(FakeClock()), t0 = p.clock.now
        let start = p.start(); await p.finish(start)
        check(start.error == nil && start.at - t0 < 1, "a normal start is fast: \(start.at - t0)")
        check(p.core.running == 1 && p.provider.records == ["begin 1", "running"], "running: \(p.provider.records)")
        await p.settle(1)
        let t1 = p.clock.now, stop = p.stop(); await p.finish(stop)
        check(stop.at - t1 < 1, "a normal stop is fast: \(stop.at - t1)")
        await p.settle(5)
        check(p.provider.exitedAt == nil && p.core.sessions.isEmpty, "the process stays, the session is closed")
        let again = p.start(); await p.finish(again)
        check(again.error == nil && p.core.running == 2, "a reused process starts again")
    }),
    ("slowIsNotStuck", {
        // build 4 能连上的慢启动：一次就连上，不重试，不换进程。
        let slow: [(String, [TimeInterval])] = [("config.apply", [13, 15, 20, 30, 44]), ("engine.start", [10, 20, 44]),
                                                ("core.init", [20]), ("tun.start", [20]), ("streams", [20]), ("core.start", [20])]
        for (step, times) in slow {
            for seconds in times {
                let p = Process(FakeClock()), t0 = p.clock.now
                p.core.stepSeconds[step] = [seconds]
                let start = p.start(); await p.finish(start)
                check(start.error == nil && p.core.running == 1, "\(step) takes \(seconds) s: \(String(describing: start.error))")
                check(start.at - t0 < seconds + 1, "without a detour: \(start.at - t0)")
                await p.settle(20)
                check(p.provider.exitedAt == nil && p.core.running == 1, "and it stays up")
            }
        }
        let p = Process(FakeClock())
        p.provider.geoSeconds = 39
        let start = p.start(); await p.finish(start)
        check(start.error == nil, "a slow Geo download: \(String(describing: start.error))")
    }),
    ("stuckThenRestarted", {
        for step in TunnelBootStep.allCases where step != .trafficReset {
            let clock = FakeClock(), t0 = clock.now, p = Process(clock)
            p.core.stepSeconds[step.rawValue] = [hang]
            let (result, used) = await startAsApp(p) { Process(clock) }
            check(result.error == nil && used !== p && used.core.running == 1, "\(step.rawValue): up in a new process: \(String(describing: result.error))")
            check(result.at - t0 < T.appStart, "\(step.rawValue): before the app gives up: \(result.at - t0)")
            check(p.provider.willExitBeforeReport, "marked before the answer")
        }
    }),
    ("stuckTwice", {
        let clock = FakeClock(), t0 = clock.now
        func stuck() -> Process { let p = Process(clock); p.core.stepSeconds["config.apply"] = [hang]; return p }
        let (result, used) = await startAsApp(stuck()) { stuck() }
        guard case .stepTimedOut(let step, _, let attempt)? = result.error as? TunnelBootError else { return check(false, "\(String(describing: result.error))") }
        check(step == "config.apply" && attempt == 2, "names the step and the attempt")
        check(result.at - t0 + T.appMargin <= T.appStart, "in time: \(result.at - t0)")
        await used.settle(1)
        check(used.provider.exitedAt != nil, "the next tap gets a fresh process")
    }),
    ("timeoutThenOtherError", {
        // 不影响启动的一步卡住，之后以别的错误失败：核心卡过，也要换进程。
        let p = Process(FakeClock())
        p.core.stepSeconds["traffic.reset"] = [hang]
        p.provider.failAt = "streams"
        let start = p.start(); await p.finish(start)
        check(start.error is Refused, "the second error is reported: \(start.error!)")
        await p.settle(1)
        check(p.provider.exitedAt != nil, "a stuck core is replaced whatever the error says")
        // 只是慢了一点，之后的错误与它无关：进程还是好的。
        let q = Process(FakeClock())
        q.core.stepSeconds["traffic.reset"] = [1.5]
        q.provider.failAt = "streams"
        let slow = q.start(); await q.finish(slow)
        await q.settle(5)
        check(slow.error is Refused && q.provider.exitedAt == nil, "a slow one is not")
    }),
    ("plainErrorKeepsProcess", {
        let p = Process(FakeClock())
        p.provider.failAt = "config.apply"
        let start = p.start(); await p.finish(start)
        await p.settle(5)
        check(start.error is Refused && p.provider.exitedAt == nil, "a configuration error neither retries nor exits")
        check(p.core.sessions.isEmpty && p.core.calls.filter { $0 == "core.hello" }.count == 1, "cleaned up, one attempt")
    }),
    ("cleanupHangs", {
        let p = Process(FakeClock()), t0 = p.clock.now
        p.core.stepSeconds["engine.start"] = [hang]
        p.core.stepSeconds["engine.stop"] = [hang]
        let start = p.start(); await p.finish(start)
        check(start.error != nil && p.core.calls.filter { $0 == "engine.start" }.count == 1, "no second attempt behind a stuck stop")
        check(start.at - t0 <= T.extensionStart, "in time")
        await p.settle(1)
        check(p.provider.exitedAt != nil, "replaced")
    }),
    ("coreStartHangs", {
        // 同步调用卡住，之后又返回：不能留下没人管的会话。
        let p = Process(FakeClock())
        p.core.stepSeconds["core.start"] = [50]
        let start = p.start(); await p.finish(start)
        check(start.error != nil, "gives up")
        await p.settle(10)
        check(p.core.sessions.isEmpty && p.provider.exitedAt != nil, "no late session")
    }),
    ("everythingSlow", {
        // Geo 下载卡住，每一步都慢，清理也卡住：总时间仍在一个截止时间内。
        let p = Process(FakeClock()), t0 = p.clock.now
        p.provider.geoSeconds = hang
        for step in TunnelBootStep.allCases { p.core.stepSeconds[step.rawValue] = [4] }
        p.core.stepSeconds["tun.stop"] = [hang]
        let start = p.start(); await p.finish(start)
        check(start.error != nil && start.at - t0 <= T.extensionStart, "ends inside the deadline: \(start.at - t0)")
    }),
    ("slowTailscaleStop", {
        let p = Process(FakeClock())
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["engine.stop"] = [9]
        let t0 = p.clock.now, stop = p.stop(); await p.finish(stop)
        check(stop.at - t0 >= 9 && stop.at - t0 <= T.extensionStop, "waits for Tailscale: \(stop.at - t0)")
        await p.settle(5)
        check(p.provider.exitedAt == nil && p.core.calls.contains("usage.flush"), "a slow stop is still a clean one")
        let again = p.start(); await p.finish(again)
        check(again.error == nil, "and the process can be used again")
        // 核心的 tun.stop 会连同引擎一起停，Tailscale 在线时它自己就慢。
        p.core.stepSeconds["tun.stop"] = [9]
        let t1 = p.clock.now, second = p.stop(); await p.finish(second)
        check(second.at - t1 >= 9 && second.at - t1 <= T.extensionStop, "waits for the slow tun.stop: \(second.at - t1)")
        await p.settle(5)
        check(p.provider.exitedAt == nil && p.core.running == nil, "which is clean, too")
    }),
    ("stopHangsReused", {
        // 停止超时后系统把下一次启动交给同一个进程。
        let clock = FakeClock(), p = Process(clock)
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["engine.stop"] = [hang]
        let t0 = clock.now
        p.provider.reportsBeforeExit = 1
        let stop = p.stop(); await p.finish(stop)
        check(stop.at - t0 <= T.extensionStop && stop.at - t0 < T.appStop, "stops in time: \(stop.at - t0)")
        check(p.provider.willExitBeforeReport, "no gap between the answer and the mark")
        let (result, used) = await startAsApp(p) { Process(clock) }
        check(result.error == nil && used !== p && used.core.running == 1, "up in the new process")
        check(p.core.calls.filter { $0 == "core.start" }.count == 1, "the old process never started it")
        await used.settle(10)
        check(used.provider.exitedAt == nil, "and it stays up")
    }),
    ("stopHangsNewProcess", {
        let clock = FakeClock(), p = Process(clock)
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["engine.stop"] = [hang]
        let stop = p.stop(); await p.finish(stop)
        let (result, used) = await startAsApp(Process(clock)) { fatalError("no retry needed") }
        check(result.error == nil && !result.rejected, "a new process starts at once")
        await used.settle(10)
        check(p.provider.exitedAt != nil && used.provider.exitedAt == nil && used.core.running == 1, "only the old one exits")
    }),
    ("startInsideStopAnswer", {
        // 最早可能的时刻：系统收到“停止完成”的同时就启动。
        let p = Process(FakeClock())
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["engine.stop"] = [hang]
        var next: Process.Reply?
        p.supervisor.willStop()
        p.supervisor.stop(driver: p.provider) {
            next = p.start()
            check(next!.done, "answered at once, not after waiting for the old run")
        }
        await p.clock.run(until: { next?.done == true })
        check(next!.rejected && isError(next!.error, .processExiting), "refused at once: \(String(describing: next!.error))")
        check(p.provider.exitedAt == nil, "answered before the process ends")
    }),
    ("startDuringHungStop", {
        // 停止还没结束就来了启动：等它，等到的是换进程，就拒绝。
        let p = Process(FakeClock())
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["engine.stop"] = [hang]
        let stop = p.stop()
        await p.settle(1)
        let next = p.start(); await p.finish(stop, next)
        check(next.rejected && isError(next.error, .processExiting), "refused with its own error: \(String(describing: next.error))")
    }),
    ("userStopsDuringBoot", {
        for step in TunnelBootStep.allCases {
            let p = Process(FakeClock())
            var stop: Process.Reply?
            p.provider.onStep = { current, _ in if current == step, stop == nil { p.clock.after(0.02) { stop = p.stop() } } }
            let start = p.start()
            await p.clock.run(until: { start.done && stop?.done == true })
            check(isError(start.error, .cancelled), "cancelled at \(step.rawValue): \(String(describing: start.error))")
            check(p.core.running == nil, "the engine is stopped before the stop is reported, at \(step.rawValue)")
            await p.settle(20)
            check(p.core.running == nil && p.core.sessions.isEmpty, "stays off after a stop at \(step.rawValue)")
            check(!p.provider.records.contains("running") && !p.provider.records.contains("failed"), "not a failure: \(p.provider.records)")
            check(p.provider.exitedAt == nil, "a clean stop keeps the process, at \(step.rawValue)")
        }
    }),
    ("userStopsSlowBoot", {
        // 慢步骤途中断开：排在它后面的停止也要真的执行到，否则就换进程。
        for (seconds, clean) in [(8.0, true), (30.0, false)] {
            let p = Process(FakeClock())
            p.core.stepSeconds["engine.start"] = [seconds]
            let start = p.start()
            await p.settle(1)
            let t0 = p.clock.now, stop = p.stop(); await p.finish(stop)
            check(stop.at - t0 <= T.extensionStop, "in time: \(stop.at - t0)")
            await p.finish(start)
            check(isError(start.error, .cancelled), "cancelled")
            await p.settle(1)
            check(clean ? p.core.running == nil && p.provider.exitedAt == nil : p.provider.exitedAt != nil, "\(seconds) s: stopped, or the process is replaced")
        }
    }),
    ("userStopsDuringCleanup", {
        let p = Process(FakeClock())
        p.core.stepSeconds["core.init"] = [hang]
        let start = p.start()
        await p.settle(T.boot + 1)          // 已经超时，正在清理
        let stop = p.stop(); await p.finish(start, stop)
        check(isError(start.error, .cancelled) && !p.provider.records.contains("failed"), "a disconnect, not a failure: \(p.provider.records)")
    }),
    ("oldBootCannotTouchNewRun", {
        // 旧启动卡在一个稍后才返回的调用里，期间用户断开又连接。
        let p = Process(FakeClock()), t0 = p.clock.now
        p.core.stepSeconds["core.start"] = [3]
        let old = p.start()
        await p.settle(1)
        let stop = p.stop(); await p.finish(stop)
        let new = p.start(); await p.finish(old, new)
        check(new.at - t0 > 3, "the new start waits until the old call has returned")
        check(isError(old.error, .cancelled) && new.error == nil, "old cancelled, new up: \(String(describing: new.error))")
        await p.settle(20)
        check(p.core.running == 2 && p.core.sessions == [2] && p.core.mostSessions == 1, "one session, the new one: \(p.core.sessions)")
        check(p.provider.records == ["begin 1", "begin 2", "running"], "the old run writes nothing: \(p.provider.records)")
        check(p.provider.exitedAt == nil, "nobody ends the process")
    }),
    ("reconnectTwice", {
        let p = Process(FakeClock())
        var start = p.start(); await p.finish(start)
        for run in 2...3 {
            let stop = p.stop(); await p.finish(stop)
            start = p.start(); await p.finish(start)
            check(start.error == nil && p.core.running == run && p.core.sessions == [run], "reconnect \(run)")
        }
        check(p.core.mostSessions == 1, "never two at once")
    }),
    ("startWithoutStop", {
        // 系统直接再次启动，而且给了一个新的扩展对象。
        let p = Process(FakeClock())
        let first = p.start(); await p.finish(first)
        let other = FakeProvider(p.core, p.supervisor)
        let second = p.start(other); await p.finish(second)
        check(second.error == nil && p.core.sessions == [2] && p.core.mostSessions == 1, "the earlier session is closed first")
    }),
    ("usageHangsAtStart", {
        let p = Process(FakeClock()), t0 = p.clock.now
        p.core.stepSeconds["usage"] = [hang]
        let start = p.start(); await p.finish(start)
        check(start.error == nil && start.at - t0 < 1, "the start does not wait for statistics: \(start.at - t0)")
        await p.settle(20)
        check(p.core.running == 1 && p.provider.exitedAt == nil && p.provider.finishedAfterStart.isEmpty, "still up")
        // 统计仍卡着，重连也不受影响。
        let stop = p.stop(); await p.finish(stop)
        let t1 = p.clock.now, again = p.start(); await p.finish(again)
        check(again.error == nil && again.at - t1 < 1, "nor does the next one")
    }),
    ("usageHangsAtStop", {
        let p = Process(FakeClock())
        let start = p.start(); await p.finish(start)
        p.core.stepSeconds["usage.flush"] = [hang]
        let t0 = p.clock.now, stop = p.stop(); await p.finish(stop)
        check(stop.at - t0 <= T.usageFlush + 1, "bounded: \(stop.at - t0)")
        await p.settle(5)
        check(p.provider.exitedAt == nil && p.core.sessions.isEmpty, "statistics never make a stop fail")
    }),
    ("publicLogs", {
        let p = Process(FakeClock())
        p.core.stepSeconds["core.init"] = [hang]
        let start = p.start(); await p.finish(start)
        let stop = p.stop(); await p.finish(stop)
        let words = Set(TunnelBootStep.allCases.map(\.rawValue) + ["tun.stop", "engine.stop", "boot", "step", "stop", "begin", "ok",
                         "TIMEOUT", "failed", "skipped:", "no", "time", "left", "done", "usage", "skipped"])
        for word in p.provider.log.joined(separator: " ").split(separator: " ").map(String.init) {
            check(words.contains(word) || word.range(of: "^(ms|attempt)=[0-9]+$", options: .regularExpression) != nil, "unexpected in a public log: \(word)")
        }
    }),
    ("timing", {
        check(T.engineStop > T.coreTailscaleStop, "extension waits longer than the core for Tailscale")
        check(T.tunStop + T.engineStop + T.closeSession < T.extensionStop, "a stop fits, with time left for statistics")
        check(T.appStop >= T.extensionStop + 2, "the app outwaits a stop")
        check(T.boot >= 45, "never less than build 4, whose app waited 45 s")
        check(T.extensionStart <= T.systemStart - 5, "iOS ends a start after 60 s; ours answers first")
        check(T.geoFile >= 30 && T.geoFiles >= T.geoFile && T.geoFiles < T.boot, "as long as build 4 for each Geo file")
        let restart = TunnelExitSignal.restartLimit(remaining: T.appStart - T.extensionStart)
        check(restart != nil, "a stuck start can be repeated")
        check(T.extensionStart + T.oldProcessWait + restart! + T.appMargin <= T.appStart, "and both fit")
        check(T.oldProcessWait >= T.exitGrace + 0.5, "the old process is gone before the retry")
        check(TunnelExitSignal.markerLifetime > T.oldProcessWait, "the mark is readable long enough")
        check(T.appSettle > T.appStart && T.appSettle > T.appStop, "others wait for either")
        check(T.uiStart > T.appStop + T.appStart, "the screen waits longest")
        check(T.uiStop > T.appStop, "also for a stop")
        check(TunnelBootStep.allCases.filter { $0.limit != nil } == [.trafficReset], "only the optional step has a limit of its own")
        check(TunnelExitSignal.restartLimit(remaining: T.appStart - T.extensionStop - 1) == T.extensionStart, "a refused start is repeated with the full time")
        check(TunnelExitSignal.restartLimit(remaining: 20) == nil, "not when the time is up")
    }),
    ("exitSignal", {
        let t0 = Date(timeIntervalSince1970: 1_000)
        typealias Record = TunnelStartupDiagnosticRecord
        func restart(_ id: String, _ stage: String, _ exited: TimeInterval?) -> TunnelExitSignal.Restart? {
            TunnelExitSignal.restart(startupID: "new", record: Record(id: id, stage: stage, date: t0),
                                     exitedAt: exited.map { t0.addingTimeInterval($0) }, issuedAt: t0)
        }
        check(restart("new", Record.rejectedStage, nil) == .refused, "refused")
        check(restart("old", "stopped", -0.3) == .refused, "swallowed by a process that was leaving")
        check(restart("new", Record.failedStage, 50) == .stuck, "stuck and replaced")
        check(restart("new", Record.failedStage, -0.3) == nil && restart("new", Record.failedStage, nil) == nil, "a plain failure is not repeated")
        check(restart("new", "stopped", 5) == nil && restart("new", "running", 5) == nil, "nor is a stop")
        check(restart("old", "stopped", nil) == nil && restart("old", "stopped", -60) == nil, "no process was leaving")
    }),
    ("stopReason", {
        typealias Record = TunnelStartupDiagnosticRecord
        let t0 = Date(timeIntervalSince1970: 1_000), later = t0.addingTimeInterval(9)
        let booting = Record.next(after: nil, id: "a", stage: "configuration", detail: nil, now: t0)
        let stopped = Record.next(after: booting, id: "a", stage: Record.stoppedStage, detail: "x", stopReason: 1, now: t0)
        check(stopped.stopReason == 1 && stopped.stoppedAt == t0 && stopped.stage == "stopped", "written: \(stopped)")
        check(Record.next(after: stopped, id: "a", stage: "tun-start", detail: nil, now: later) == stopped, "the old boot cannot erase it")
        let next = Record.next(after: stopped, id: "b", stage: "extension-entered", detail: nil, now: later)
        check(next.stopReason == nil && next.stoppedAt == nil, "it does not reach the next start")
        for stage in [Record.failedStage, Record.rejectedStage] {
            let ended = Record.next(after: booting, id: "a", stage: stage, detail: "why", now: t0)
            check(Record.next(after: ended, id: "a", stage: Record.stoppedStage, detail: nil, stopReason: 1, now: later) == ended, "\(stage) stays what it was")
        }
        let old = try? JSONDecoder().decode(Record.self, from: Data(#"{"id":"a","stage":"running","date":0}"#.utf8))
        check(old != nil && old?.stopReason == nil, "files of older versions")
        check([1, 9, 10, 11].allSatisfy { TunnelStopReason.isUser($0) } && ![nil, 0, 2, 3, 4, 14, 15].contains { TunnelStopReason.isUser($0) }, "the user's reasons")
    }),
]

@main
struct TunnelStartStopTests {
    @MainActor static func main() async {
        runEverythingOnMainQueue()
        let only = CommandLine.arguments.dropFirst().first
        for (name, run) in cases where only == nil || only == name {
            await run()
            print("PASS: \(name)")
        }
        exit(0)
    }
}
