import Foundation

/// VPN 启停的全部时限（秒），App 和扩展共用这一份。
///
/// 规则：里层先结束，外层才放弃。核心 < 扩展 < App < 界面。
/// 启动只有一个总时限，单步不另设：慢不等于卡死，总时间用完才算卡死。
/// 大小关系由 tools/test_tunnel_startstop.py 检查，改数字要让它继续通过。
/// 正常启动约 0.5 秒、停止也很快，这些时限只在出问题时起作用。
enum TunnelTiming {
    // MARK: 核心
    /// 核心停止 Tailscale 最多用这么久（upstream crates/mesh/src/receipts.rs 的 STOP_TIMEOUT）。
    static let coreTailscaleStop: TimeInterval = 10

    // MARK: 扩展：一次停止共用一个截止时间
    static let tunStop: TimeInterval = 3
    /// 必须长于 coreTailscaleStop，否则正常的慢停止会被当成卡死。
    static let engineStop: TimeInterval = 11
    /// 最后一次流量统计。只用剩下的时间，失败不影响停止。
    static let usageFlush: TimeInterval = 2
    static let closeSession: TimeInterval = 1
    static let extensionStop: TimeInterval = 16

    // MARK: 扩展：一次启动（含清理）共用一个截止时间
    /// iOS 16.5 起，系统只给扩展 60 秒完成启动（Apple DTS，developer.apple.com/forums/thread/731820）。
    static let systemStart: TimeInterval = 60
    /// 从收到启动请求到判定卡死。build 4 的 App 总共等 45 秒，不能比它短。
    static let boot: TimeInterval = 45
    /// 缺少 Geo 文件时，每个文件的下载（与 build 4 相同）和全部下载最多用多久。
    static let geoFile: TimeInterval = 30
    static let geoFiles: TimeInterval = 40
    /// 启动失败后的清理里，tun.stop 和 engine.stop 各自最多等多久。
    static let cleanupCall: TimeInterval = 2
    static let cleanup: TimeInterval = 2 * cleanupCall + closeSession
    static let extensionStart: TimeInterval = boot + cleanup
    /// 因卡死换进程后的第二次启动至少要有这么久，否则不再试。
    static let shortestRestart: TimeInterval = 25

    // MARK: 换进程
    /// 报告结果之后、退出之前留给系统收消息的时间。期间的启动请求会被立即拒绝。
    static let exitGrace: TimeInterval = 0.5
    /// App 看到“旧进程正在退出”后，等这么久再重试。
    static let oldProcessWait: TimeInterval = 1.5

    // MARK: App
    /// 等 VPN 变成已断开。
    static let appStop: TimeInterval = 19
    /// App 比扩展多等这么久，让扩展先给出原因。
    static let appMargin: TimeInterval = 3
    /// 从发出启动到放弃，包括换进程后自动再启动的那一次。
    static let appStart: TimeInterval = 88
    /// 其他操作等 VPN 状态稳定下来。
    static let appSettle: TimeInterval = 92

    // MARK: 界面
    /// 首页显示“启动超时”。从点击算起，可能先等一次停止再启动。
    static let uiStart: TimeInterval = 115
    /// 首页显示“正在断开”。
    static let uiStop: TimeInterval = 22
}

/// vpn-startup.json 的内容：扩展为最近一次启动写下的记录，App 和扩展共用这个类型。
struct TunnelStartupDiagnosticRecord: Codable, Equatable {
    static let fileName = "vpn-startup.json"
    static let failedStage = "startup-failed"
    static let stoppedStage = "stopped"
    /// 进程正在退出，拒绝了这次启动。
    static let rejectedStage = "process-exiting"

    /// 这一次启动的编号。
    let id: String
    var stage: String
    var detail: String?
    var date: Date
    /// 带时间的启动步骤。旧文件里没有。
    var steps: [String]?
    /// 系统调用停止时给的原因（NEProviderStopReason）和时间。旧文件里没有。
    var stopReason: Int?
    var stoppedAt: Date?

    /// 扩展自己结束了这次启动，而不是被停止或被系统直接结束。
    var endedByExtension: Bool { stage == Self.failedStage || stage == Self.rejectedStage }

    /// 这次启动的下一条记录。已经结束的启动不再改写：停止原因不能被还没退场的旧启动
    /// 盖掉，失败之后系统再调用停止也不能把失败变成“用户断开”。
    static func next(after previous: Self?, id: String, stage: String, detail: String?,
                     stopReason: Int? = nil, now: Date = Date()) -> Self {
        let same = previous?.id == id ? previous : nil
        if let same, same.stopReason != nil || same.endedByExtension { return same }
        return Self(id: id, stage: stage, detail: detail, date: now, steps: same?.steps ?? [],
                    stopReason: stopReason, stoppedAt: stopReason == nil ? nil : now)
    }
}

/// App 自己发出的停止。单独一个文件、只有 App 写：vpn-startup.json 由扩展读改写，
/// 两个进程一起写会互相覆盖。
struct TunnelAppStopRecord: Codable, Equatable {
    static let fileName = "vpn-app-stops.json"
    static let limit = 20

    var at: Date
    /// 调用来源，固定文字。
    var source: String
    var startupID: String?
    /// 停止前的 NEVPNStatus。
    var status: Int?
    /// 本次运行里等待中最近一次发现的挂起有多久、是停止前多少秒恢复的；没发现过为 nil。
    var suspendedSeconds: Int?
    var secondsSinceResume: Int?
    /// 距 App 最近一次回到前台多少秒。
    var secondsSinceActive: Int?

    static func load(from file: URL) -> [Self] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
    }

    static func exportText(_ records: [Self]) -> String {
        guard !records.isEmpty else { return "暂无记录" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return records.map { record in
            let resumed = record.suspendedSeconds.map { "挂起约 \($0) 秒，停止前 \(record.secondsSinceResume ?? 0) 秒恢复" }
                ?? "未检测到"
            return "[\(formatter.string(from: record.at))] 来源：\(record.source)；最近一次挂起：\(resumed)；"
                + "距回到前台：\(record.secondsSinceActive.map { "\($0) 秒" } ?? "未知")；"
                + "停止前状态码：\(record.status.map(String.init) ?? "无配置")；启动编号：\(record.startupID ?? "无")"
        }.joined(separator: "\n")
    }
}

/// NEProviderStopReason 里代表“用户不想要这个 VPN 了”的那些。
enum TunnelStopReason {
    /// 用户断开（1）、停用（5、9）、删除配置（10）、改用别的 VPN（11）、退出登录（12）。
    /// App 自己调用停止时系统也给 1，由 TunnelManager 区分。
    static func isUser(_ raw: Int?) -> Bool {
        raw.map { [1, 5, 9, 10, 11, 12].contains($0) } ?? false
    }
}

/// App 传给扩展的启动参数。
enum TunnelStartOption {
    static let id = "startupID"
    /// 第几次：2 表示扩展卡死换进程后，App 自动再启动的那一次。
    static let attempt = "attempt"
    /// 扩展这次最多用多少秒（含清理）。没有就用 TunnelTiming.extensionStart。
    static let limit = "startLimit"
}

/// 扩展换进程时，App 靠这些信息判断要不要自动再启动一次。
/// 错误本身可能来不及送达就随进程一起消失，所以以扩展写下的文件为准。
enum TunnelExitSignal {
    enum Restart: Equatable {
        /// 旧进程正在退出，没有接受这次启动。
        case refused
        /// 这次启动卡死，扩展已经换掉进程。
        case stuck
    }

    /// 扩展决定退出时写下的时间（Unix 秒）。
    static let markerFileName = "tunnel-exit"
    /// 退出记录在这段时间内才可能影响新的启动。
    static let markerLifetime: TimeInterval = 5

    /// - record: vpn-startup.json 里最近一次启动的记录。
    /// - exitedAt: 扩展上一次决定退出的时间。
    static func restart(startupID: String, record: TunnelStartupDiagnosticRecord?,
                        exitedAt: Date?, issuedAt: Date) -> Restart? {
        if let record, record.id == startupID {
            if record.stage == TunnelStartupDiagnosticRecord.rejectedStage { return .refused }
            guard record.stage == TunnelStartupDiagnosticRecord.failedStage, let exitedAt else { return nil }
            return exitedAt >= issuedAt ? .stuck : nil
        }
        // 扩展没有留下这次启动的记录：请求可能交给了正在退出的旧进程。
        guard let exitedAt else { return nil }
        return abs(issuedAt.timeIntervalSince(exitedAt)) < markerLifetime ? .refused : nil
    }

    /// App 总时间还剩 `remaining` 秒时，再启动一次能给扩展多少秒；不够就不再试。
    static func restartLimit(remaining: TimeInterval) -> TimeInterval? {
        let limit = min(TunnelTiming.extensionStart, remaining - TunnelTiming.oldProcessWait - TunnelTiming.appMargin)
        return limit >= TunnelTiming.shortestRestart ? limit : nil
    }
}
