// 每个网络（含直连/拦截）的实时上下行速率。
// 由现有 ConnectionStore 的连接快照驱动，单独发布，避免 NetworkStore 每秒重绘。
import Foundation
import Combine

@MainActor
final class NetworkRateStore: ObservableObject {
    static let shared = NetworkRateStore()

    /// 最近一次采样各网络的上下行字节/秒；始终包含全部 Kind（无流量为 0）。
    @Published private(set) var rates: [NetworkAttribution.Kind: NetworkAttribution.Rate]

    /// 首页可见时为 true；不可见时置 false，丢弃基线并停止发布。
    var isActive: Bool = false {
        didSet {
            guard !isActive else { return }
            reset()
        }
    }

    private var previousSamples: [NetworkAttribution.ConnectionSample]?
    private var previousDate: Date?

#if DEBUG && targetEnvironment(simulator)
    private var previewLocked = false
#endif

    private init() {
        rates = Self.emptyRates()
    }

    func rate(for id: NetworkID) -> NetworkAttribution.Rate {
        rate(for: .network(id))
    }

    func rate(for kind: NetworkAttribution.Kind) -> NetworkAttribution.Rate {
        rates[kind] ?? NetworkAttribution.Rate()
    }

    /// 复用调用方已经取得的连接快照；date 为本次快照时间。
    func consume(_ snapshot: [NetworkAttribution.ConnectionSample], at date: Date) {
#if DEBUG && targetEnvironment(simulator)
        if previewLocked { return }
#endif
        guard isActive else { return }
        if let previousSamples, let previousDate {
            let computed = NetworkAttribution.rates(
                previous: previousSamples, current: snapshot,
                interval: date.timeIntervalSince(previousDate))
            if rates != computed { rates = computed }
        }
        previousSamples = snapshot
        previousDate = date
    }

    func reset() {
#if DEBUG && targetEnvironment(simulator)
        if previewLocked { return }
#endif
        previousSamples = nil
        previousDate = nil
        let empty = Self.emptyRates()
        if rates != empty { rates = empty }
    }

#if DEBUG && targetEnvironment(simulator)
    /// 示例场景的固定假速率；传 nil 解除预览锁定并恢复正常采样。
    func setPreviewRates(_ preview: [NetworkAttribution.Kind: NetworkAttribution.Rate]?) {
        if let preview {
            previewLocked = true
            previousSamples = nil
            previousDate = nil
            if rates != preview { rates = preview }
        } else {
            previewLocked = false
            reset()
        }
    }
#endif

    private static func emptyRates() -> [NetworkAttribution.Kind: NetworkAttribution.Rate] {
        Dictionary(uniqueKeysWithValues: NetworkAttribution.Kind.allKinds.map { ($0, NetworkAttribution.Rate()) })
    }
}
