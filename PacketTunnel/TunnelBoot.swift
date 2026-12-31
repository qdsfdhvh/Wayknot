// 扩展启动的步骤、错误和有时限的等待（不依赖 NetworkExtension，由 tools/test_tunnel_startstop.py 测试）。
import Foundation

/// 启动步骤。名字会以公开级别写进系统日志，不能带任何用户数据。
enum TunnelBootStep: String, CaseIterable {
    case coreStart = "core.start"
    case hello = "core.hello"
    case coreInit = "core.init"
    case configApply = "config.apply"
    case engineStart = "engine.start"
    case configPatch = "config.patch"
    case networkSettings = "network.settings"
    case tunStart = "tun.start"
    case trafficReset = "traffic.reset"
    case streams = "streams"

    /// 单步自己的时限。只有失败也不影响启动的步骤才有；其他步骤用整次启动剩下的时间，
    /// 因为慢（大规则、Geo 数据、Tailscale）不等于卡死。
    var limit: TimeInterval? { self == .trafficReset ? 1 : nil }
}

/// 核心没有在时限内回答。
struct TunnelCallTimeout: LocalizedError {
    let seconds: TimeInterval
    var errorDescription: String? { "核心调用失败：调用超时（\(Int(seconds))s）" }
}

enum TunnelBootError: LocalizedError, Equatable {
    case stepTimedOut(step: String, seconds: Int, attempt: Int)
    /// 上一次启动或停止还没有结束。
    case previousRunStuck
    /// 这个进程马上要退出，不能再启动。App 会等它结束后重试一次。
    case processExiting
    case cancelled
    /// config.apply 失败，而这些规则数据库缺失或损坏：核心在里面等下载。
    case geoFilesUnusable(files: String, timedOut: Bool)

    /// config.apply 的错误只说“超时”，用户看不出是数据库的问题。
    static func explain(_ error: Error, unusableGeo: [String]) -> Error {
        guard !unusableGeo.isEmpty, (error as? TunnelBootError) != .cancelled else { return error }
        let text = error.localizedDescription
        guard isTimeout(error) || ["MMDB", "GeoSite", "GeoIP"].contains(where: text.contains) else { return error }
        return TunnelBootError.geoFilesUnusable(files: unusableGeo.joined(separator: "、"), timedOut: isTimeout(error))
    }

    var errorDescription: String? {
        switch self {
        case .stepTimedOut(let step, let seconds, let attempt):
            return attempt > 1
                ? "VPN 启动失败：\(step) 这一步超过 \(seconds) 秒没有完成，自动重试一次后仍然如此。请再连接一次；如果反复出现，请导出日志"
                : "VPN 启动失败：\(step) 这一步超过 \(seconds) 秒没有完成。请再连接一次；如果反复出现，请导出日志"
        case .previousRunStuck:
            return "VPN 启动失败：上一次连接还没有完全停止。请再连接一次"
        case .processExiting:
            return "VPN 扩展正在重新启动，请稍后再连接"
        case .cancelled:
            return "启动已取消"
        case .geoFilesUnusable(let files, _):
            return "VPN 启动失败：规则数据库 \(files) 缺失或损坏，也没能重新下载。请打开 App 等它恢复数据库后再连接；如果仍然失败，请换个网络或重新安装 App"
        }
    }

    static func isTimeout(_ error: Error) -> Bool {
        if error is TunnelCallTimeout { return true }
        switch error as? TunnelBootError {
        case .stepTimedOut?, .geoFilesUnusable(_, timedOut: true)?: return true
        default: return false
        }
    }
}

/// 单调时钟。测试里换成手动推进的假时钟。
protocol TunnelClock: AnyObject {
    var now: TimeInterval { get }
    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void)
}

final class SystemTunnelClock: TunnelClock {
    private let queue = DispatchQueue(label: "tunnel.clock")
    var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
    func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
        queue.asyncAfter(deadline: .now() + max(0, seconds), execute: work)
    }
}

/// 只会恢复一次的续体：结果和超时谁先到用谁，结果先于等待者到达也可以。
final class TunnelOneShot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?

    func wait(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        let ready = result
        if ready == nil { self.continuation = continuation }
        lock.unlock()
        if let ready { continuation.resume(with: ready) }
    }

    /// 第一个结果返回 true，之后的都被忽略。
    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return false }
        self.result = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
        return true
    }
}

extension TunnelClock {
    /// 最多等 `seconds` 秒。超时后不再等 `work`（会通知它取消），所以即使里面是一个卡住的
    /// 同步调用，调用方也能继续。外层任务被取消时只通知 `work`，由它自己决定何时结束。
    func bounded<T>(_ seconds: TimeInterval, _ work: @escaping () async throws -> T) async throws -> T {
        let reply = TunnelOneShot<T>()
        let task = Task {
            do { reply.finish(.success(try await work())) } catch { reply.finish(.failure(error)) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reply.wait(continuation)
                after(seconds) {
                    if reply.finish(.failure(TunnelCallTimeout(seconds: seconds))) { task.cancel() }
                }
            }
        } onCancel: {
            task.cancel()
        }
    }
}
