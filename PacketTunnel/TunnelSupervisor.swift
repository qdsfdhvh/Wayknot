// 扩展启停的状态机：编号、截止时间、清理和换进程（不依赖 NetworkExtension，
// 由 tools/test_tunnel_startstop.py 用假时钟和假核心测试）。
import Foundation

enum TunnelStopCall: String {
    case tunStop = "tun.stop"
    case engineStop = "engine.stop"
}

enum TunnelCallOutcome: String {
    case ok, failed, timedOut = "TIMEOUT"
}

/// 状态机要用到的实际动作，由 PacketTunnelProvider 实现。
protocol TunnelDriver: AnyObject {
    /// 新的一次启动开始，此前的启动和停止都已结束。
    func begin(run: Int)
    /// 准备核心需要的文件。尽力而为。
    func prepareFiles(limit: TimeInterval) async
    /// 一次启动尝试，每一步都要经过 `run.step`。
    func boot(_ run: TunnelBootRun) async throws
    /// 启动已经成功并报告给系统之后的工作（流量统计）。
    func afterStart(run: Int) async
    func stopCall(_ call: TunnelStopCall, limit: TimeInterval) async -> TunnelCallOutcome
    func flushUsage(limit: TimeInterval) async throws
    /// 只关闭属于这个编号的会话。
    func closeSession(run: Int) async
    func recordRunning()
    func recordFailure(_ error: Error)
    /// 决定退出进程，在报告结果之前调用。
    func willExit(reason: String)
    func exitProcess(after seconds: TimeInterval)
    /// 公开日志：只能有步骤名、耗时和次数。
    func log(_ line: String)
}

/// 一次启动：编号、App 的第几次尝试、截止时间。
final class TunnelBootRun: @unchecked Sendable {
    let id: Int
    let attempt: Int
    private let end: TimeInterval
    private let clock: TunnelClock
    private let isCurrent: () -> Bool
    private let log: (String) -> Void
    init(id: Int, attempt: Int, end: TimeInterval, clock: TunnelClock,
         isCurrent: @escaping () -> Bool, log: @escaping (String) -> Void) {
        self.id = id
        self.attempt = attempt
        self.end = end
        self.clock = clock
        self.isCurrent = isCurrent
        self.log = log
    }

    /// 用户已经断开，或者有了更新的启动。
    var isCancelled: Bool { !isCurrent() }

    /// 执行一步。最多用整次启动剩下的时间，到时间一定返回。
    func step<T>(_ step: TunnelBootStep, _ work: @escaping (TimeInterval) async throws -> T) async throws -> T {
        guard !isCancelled else { throw TunnelBootError.cancelled }
        let limit = min(step.limit ?? .infinity, end - clock.now)
        guard limit > 0 else {
            log("boot step \(step.rawValue) skipped: no time left attempt=\(attempt)")
            throw timedOut(step, seconds: 0)
        }
        let started = clock.now
        log("boot step \(step.rawValue) begin attempt=\(attempt)")
        do {
            let value = try await clock.bounded(limit) { try await work(limit) }
            log("boot step \(step.rawValue) ok ms=\(Int((clock.now - started) * 1000))")
            // 等待期间用户断开了：不能带着旧的结果继续。
            guard !isCancelled else { throw TunnelBootError.cancelled }
            return value
        } catch {
            if isCancelled { throw TunnelBootError.cancelled }
            let isTimeout = TunnelBootError.isTimeout(error)
            log("boot step \(step.rawValue) \(isTimeout ? "TIMEOUT" : "failed") ms=\(Int((clock.now - started) * 1000)) attempt=\(attempt)")
            throw isTimeout ? timedOut(step, seconds: Int(limit.rounded())) : error
        }
    }

    private func timedOut(_ step: TunnelBootStep, seconds: Int) -> TunnelBootError {
        .stepTimedOut(step: step.rawValue, seconds: seconds, attempt: attempt)
    }
}

/// 每个进程一个。系统可能复用扩展进程，所以“正在退出”和编号属于进程，不属于某个扩展对象。
final class TunnelSupervisor: @unchecked Sendable {
    static let shared = TunnelSupervisor(clock: SystemTunnelClock())

    private struct OpenRun {
        let id: Int
        let driver: TunnelDriver
    }

    private let clock: TunnelClock
    private let lock = NSLock()
    private var lastID = 0
    private var active: Int?
    private var open: OpenRun?
    private var exiting = false
    private var bootTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?

    init(clock: TunnelClock) { self.clock = clock }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return work()
    }

    /// 这个编号的启动仍然有效：没有被停止，也没有被更新的启动取代。
    func isActive(_ id: Int) -> Bool { locked { active == id } }

    // MARK: 启动

    /// `limit` 包括清理。`rejected` 在进程正在退出时调用，用来留下 App 能认出的记录。
    func start(driver: TunnelDriver, attempt: Int = 1, limit: TimeInterval = TunnelTiming.extensionStart,
               rejected: @escaping () -> Void, completion: @escaping (Error?) -> Void) {
        let deadline = clock.now + limit
        lock.lock()
        guard !exiting else {
            lock.unlock()
            rejected()
            completion(TunnelBootError.processExiting)
            return
        }
        lastID += 1
        let id = lastID
        active = id
        let earlier = [bootTask, stopTask].compactMap { $0 }
        bootTask?.cancel()
        bootTask = Task {
            await self.run(id: id, attempt: attempt, driver: driver, after: earlier, deadline: deadline,
                           rejected: rejected, completion: completion)
        }
        lock.unlock()
    }

    private func run(id: Int, attempt: Int, driver: TunnelDriver, after earlier: [Task<Void, Never>], deadline: TimeInterval,
                     rejected: () -> Void, completion: @escaping (Error?) -> Void) async {
        // 核心在每个进程里只有一份：旧的启动和停止都结束了才能开始新的。
        do {
            try await clock.bounded(TunnelTiming.extensionStop) { for task in earlier { await task.value } }
        } catch {
            return fail(id: id, driver: driver, error: TunnelBootError.previousRunStuck,
                        exitReason: "previous run stuck", completion: completion)
        }
        if locked({ exiting }) {
            rejected()
            return completion(TunnelBootError.processExiting)
        }
        // 系统没有先调用停止就再次启动：先关掉上一次的。
        if let left = locked({ open }), await !cleanUp(left) {
            return fail(id: id, driver: driver, error: TunnelBootError.previousRunStuck,
                        exitReason: "previous run did not stop", completion: completion)
        }
        guard isActive(id) else { return completion(TunnelBootError.cancelled) }
        driver.begin(run: id)
        let end = deadline - TunnelTiming.cleanup
        let geo = min(TunnelTiming.geoFiles, max(0, end - clock.now))
        try? await clock.bounded(geo) { await driver.prepareFiles(limit: TunnelTiming.geoFile) }
        guard isActive(id) else { return completion(TunnelBootError.cancelled) }

        let boot = TunnelBootRun(id: id, attempt: attempt, end: end, clock: clock,
                                 isCurrent: { self.isActive(id) }, log: driver.log)
        let current = OpenRun(id: id, driver: driver)
        locked { open = current }
        let started = clock.now
        do {
            try await driver.boot(boot)
            guard isActive(id) else { throw TunnelBootError.cancelled }
            driver.log("boot done attempt=\(attempt) ms=\(Int((clock.now - started) * 1000))")
            driver.recordRunning()
            completion(nil)
            // 不属于启动：卡住也不影响这次连接，也不会让下一次启动等它。
            Task { await driver.afterStart(run: id) }
        } catch {
            // 被停止或被取代：会话留给 stop 或下一次启动，由它们停完核心再关。在这里关掉，
            // 核心就收不到还在排队的 tun.stop 和 engine.stop，引擎会留在后台。
            guard isActive(id) else { return completion(TunnelBootError.cancelled) }
            let clean = await cleanUp(current)
            guard isActive(id) else { return completion(TunnelBootError.cancelled) }
            // 核心卡过就不在这个进程里再试；App 看到换进程后会自动再启动一次。
            fail(id: id, driver: driver, error: error,
                 exitReason: TunnelBootError.isTimeout(error) || !clean ? "boot did not finish cleanly" : nil,
                 completion: completion)
        }
    }

    private func fail(id: Int, driver: TunnelDriver, error: Error, exitReason: String?,
                      completion: (Error?) -> Void) {
        let isCurrent = locked { () -> Bool in
            let isCurrent = active == id
            if isCurrent { active = nil }
            if exitReason != nil { exiting = true }
            return isCurrent
        }
        if isCurrent { driver.recordFailure(error) }
        finish(driver: driver, exitReason: exitReason) { completion(error) }
    }

    // MARK: 停止

    /// 停止一开始就调用：当前启动立即作废，启动途中的等待收到取消。
    func willStop() {
        let boot = locked { () -> Task<Void, Never>? in active = nil; return bootTask }
        boot?.cancel()
    }

    func stop(driver: TunnelDriver, completion: @escaping () -> Void) {
        let deadline = clock.now + TunnelTiming.extensionStop
        lock.lock()
        active = nil
        guard !exiting else {
            lock.unlock()
            return completion()
        }
        let earlier = stopTask
        let boot = bootTask
        stopTask = Task {
            await earlier?.value
            var clean = true
            if let current = self.locked({ self.open }) {
                clean = await self.stopCalls(current.driver, tun: TunnelTiming.tunStop, engine: TunnelTiming.engineStop)
                let left = deadline - self.clock.now - TunnelTiming.closeSession
                if clean, left > 0 {
                    let limit = min(TunnelTiming.usageFlush, left)
                    do { try await self.clock.bounded(limit) { try await current.driver.flushUsage(limit: limit) } }
                    catch { driver.log("stop step usage skipped") }
                }
                clean = await self.close(current) && clean
            }
            let reason = clean ? nil : "stop timed out"
            self.locked { if reason != nil { self.exiting = true } }
            self.finish(driver: driver, exitReason: reason, report: completion)
        }
        lock.unlock()
        boot?.cancel()
    }

    // MARK: 清理和换进程

    /// 返回是否停干净。
    private func cleanUp(_ run: OpenRun) async -> Bool {
        let stopped = await stopCalls(run.driver, tun: TunnelTiming.cleanupCall, engine: TunnelTiming.cleanupCall)
        return await close(run) && stopped
    }

    private func stopCalls(_ driver: TunnelDriver, tun: TimeInterval, engine: TimeInterval) async -> Bool {
        // 核心按顺序执行：engine.stop 有了回答，前面的 tun.stop 也一定做完了。Tailscale 在线时
        // tun.stop 自己就可能要十秒，只是慢，不算没停干净。
        var clean = true
        for (call, limit) in [(TunnelStopCall.tunStop, tun), (.engineStop, engine)] {
            let started = clock.now
            let outcome = (try? await clock.bounded(limit) { await driver.stopCall(call, limit: limit) }) ?? .timedOut
            clean = outcome != .timedOut
            driver.log("stop step \(call.rawValue) \(outcome.rawValue) ms=\(Int((clock.now - started) * 1000))")
        }
        return clean
    }

    private func close(_ run: OpenRun) async -> Bool {
        let closed: Void? = try? await clock.bounded(TunnelTiming.closeSession) { await run.driver.closeSession(run: run.id) }
        locked { if open?.id == run.id { open = nil } }
        return closed != nil
    }

    /// 报告结果。要换进程时顺序固定：先标记（之后的启动都会被拒绝）、再写记录、
    /// 再报告，最后留出系统收消息的时间才退出。
    private func finish(driver: TunnelDriver, exitReason: String?, report: () -> Void) {
        guard let exitReason else { return report() }
        driver.willExit(reason: exitReason)
        report()
        driver.exitProcess(after: TunnelTiming.exitGrace)
    }
}
