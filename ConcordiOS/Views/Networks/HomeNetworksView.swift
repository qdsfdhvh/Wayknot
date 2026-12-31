// 首页网络区：电源与状态、各网络的线、网络卡片、其余流量与首次使用。
import SwiftUI
import Combine
import UIKit
import NetworkExtension

// MARK: - Pure hub state machine (Foundation-only; tested by tools/test_home_state.py)

enum HomeObservedStatus: String, Equatable {
    case invalid
    case disconnected
    case connecting
    case connected
    case reasserting
    case disconnecting
}

enum HomePowerIntent: Equatable {
    case starting(Date)
    case stopping(Date)
}

enum HomeFailureReason: Equatable {
    case error(String)
    case startTimeout
    case reconnectTimeout
    case other(String)
}

enum HomeHubPhase: Equatable {
    case firstUse
    case disconnected
    case connecting
    case reconnecting
    case connected
    case disconnecting
    case applying
    case failed(HomeFailureReason)
}

enum HomeRailMode: Equatable {
    case none
    case inactive
    case live
}

struct HomeHubInput: Equatable {
    var hasNetworks: Bool
    var observed: HomeObservedStatus
    var observedChangedAt: Date
    var ignoredObserved: HomeObservedStatus? = nil
    var intent: HomePowerIntent? = nil
    var startError: String? = nil
    var localFailure: String? = nil
    var isApplying: Bool = false
    var now: Date
    var startTimeout: TimeInterval = TunnelTiming.uiStart
    var stopTimeout: TimeInterval = TunnelTiming.uiStop
}

struct HomeHubEvaluation: Equatable {
    var phase: HomeHubPhase
    var powerOn: Bool
    var showsSpinner: Bool
    var powerEnabled: Bool
    var rails: HomeRailMode
    var clearIntent: Bool
    var timeoutDeadline: Date?

    var isTransient: Bool {
        switch phase {
        case .connecting, .reconnecting, .disconnecting: return true
        default: return false
        }
    }
}

enum HomeHubEvaluator {
    static let startTimeout = TunnelTiming.uiStart
    static let stopTimeout = TunnelTiming.uiStop

    static func evaluate(_ input: HomeHubInput) -> HomeHubEvaluation {
        let inactiveRails: HomeRailMode = input.hasNetworks ? .inactive : .none
        guard input.hasNetworks else {
            return HomeHubEvaluation(phase: .firstUse, powerOn: false, showsSpinner: false,
                                     powerEnabled: false, rails: .none, clearIntent: true,
                                     timeoutDeadline: nil)
        }
        let observed: HomeObservedStatus =
            input.ignoredObserved == input.observed ? .disconnected : input.observed

        func connectedEval(clearIntent: Bool) -> HomeHubEvaluation {
            if input.isApplying {
                return HomeHubEvaluation(phase: .applying, powerOn: true, showsSpinner: false,
                                         powerEnabled: false, rails: .live, clearIntent: clearIntent,
                                         timeoutDeadline: nil)
            }
            return HomeHubEvaluation(phase: .connected, powerOn: true, showsSpinner: false,
                                     powerEnabled: true, rails: .live, clearIntent: clearIntent,
                                     timeoutDeadline: nil)
        }

        func disconnectedEval(clearIntent: Bool) -> HomeHubEvaluation {
            if input.isApplying {
                return HomeHubEvaluation(phase: .applying, powerOn: false, showsSpinner: false,
                                         powerEnabled: false, rails: inactiveRails,
                                         clearIntent: clearIntent, timeoutDeadline: nil)
            }
            return HomeHubEvaluation(phase: .disconnected, powerOn: false, showsSpinner: false,
                                     powerEnabled: true, rails: inactiveRails,
                                     clearIntent: clearIntent, timeoutDeadline: nil)
        }

        func failedEval(_ reason: HomeFailureReason) -> HomeHubEvaluation {
            HomeHubEvaluation(phase: .failed(reason), powerOn: false, showsSpinner: false,
                              powerEnabled: true, rails: inactiveRails, clearIntent: true,
                              timeoutDeadline: nil)
        }

        func connectingEval(deadline: Date?) -> HomeHubEvaluation {
            HomeHubEvaluation(phase: .connecting, powerOn: false, showsSpinner: true,
                              powerEnabled: false, rails: inactiveRails, clearIntent: false,
                              timeoutDeadline: deadline)
        }

        func reconnectingEval(deadline: Date?) -> HomeHubEvaluation {
            HomeHubEvaluation(phase: .reconnecting, powerOn: false, showsSpinner: true,
                              powerEnabled: false, rails: inactiveRails, clearIntent: false,
                              timeoutDeadline: deadline)
        }

        func disconnectingEval(deadline: Date?) -> HomeHubEvaluation {
            HomeHubEvaluation(phase: .disconnecting, powerOn: false, showsSpinner: true,
                              powerEnabled: false, rails: inactiveRails, clearIntent: false,
                              timeoutDeadline: deadline)
        }

        if let intent = input.intent {
            switch intent {
            case .starting(let since):
                if observed == .connected { return connectedEval(clearIntent: true) }
                if input.now.timeIntervalSince(since) >= input.startTimeout {
                    return failedEval(.startTimeout)
                }
                return connectingEval(deadline: since.addingTimeInterval(input.startTimeout))
            case .stopping(let since):
                if observed == .disconnected || observed == .invalid {
                    return disconnectedEval(clearIntent: true)
                }
                if input.now.timeIntervalSince(since) >= input.stopTimeout {
                    switch observed {
                    case .connected: return connectedEval(clearIntent: true)
                    case .connecting:
                        return connectingEval(deadline: input.observedChangedAt.addingTimeInterval(input.startTimeout))
                    case .reasserting:
                        return reconnectingEval(deadline: input.observedChangedAt.addingTimeInterval(input.startTimeout))
                    case .disconnecting, .disconnected, .invalid:
                        return disconnectedEval(clearIntent: true)
                    }
                }
                return disconnectingEval(deadline: since.addingTimeInterval(input.stopTimeout))
            }
        }

        if observed == .connected { return connectedEval(clearIntent: true) }
        if let local = input.localFailure, !local.isEmpty {
            return failedEval(.other(local))
        }
        if let error = input.startError, !error.isEmpty,
           observed == .disconnected || observed == .invalid {
            return failedEval(.error(error))
        }

        switch observed {
        case .disconnected, .invalid:
            return disconnectedEval(clearIntent: false)
        case .connecting:
            let deadline = input.observedChangedAt.addingTimeInterval(input.startTimeout)
            if input.now >= deadline { return failedEval(.startTimeout) }
            return connectingEval(deadline: deadline)
        case .reasserting:
            let deadline = input.observedChangedAt.addingTimeInterval(input.startTimeout)
            if input.now >= deadline { return failedEval(.reconnectTimeout) }
            return reconnectingEval(deadline: deadline)
        case .disconnecting:
            let deadline = input.observedChangedAt.addingTimeInterval(input.stopTimeout)
            if input.now >= deadline { return disconnectedEval(clearIntent: true) }
            return disconnectingEval(deadline: deadline)
        case .connected:
            return connectedEval(clearIntent: true)
        }
    }
}

/// 网络线的流动效果何时播放（纯函数，由 tools/test_home_state.py 测试）。
enum HomeRailFlow {
    /// 流量停下后再流动多久，避免断断续续的小流量让线条一停一动。
    static let holdSeconds: TimeInterval = 3

    static func isAllowed(live: Bool, visible: Bool, reduceMotion: Bool, lowPower: Bool) -> Bool {
        live && visible && !reduceMotion && !lowPower
    }

    /// 有流量的线立刻开始流动；已经在流动的先保留，等 holdSeconds 后再收回。
    static func begin<Key: Hashable>(current: Set<Key>, busy: Set<Key>) -> Set<Key> {
        current.union(busy)
    }
}

// MARK: - NEVPNStatus bridge

extension HomeObservedStatus {
    init(_ status: NEVPNStatus) {
        switch status {
        case .invalid: self = .invalid
        case .disconnected: self = .disconnected
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .reasserting: self = .reasserting
        case .disconnecting: self = .disconnecting
        @unknown default: self = .disconnected
        }
    }
}

// MARK: - Formatting

enum HomeRateFormat {
    /// 字节/秒 -> "2.8 MB/s" / "320 KB/s"（与原型一致，保留一位小数）。
    static func rate(_ bytesPerSecond: Double, arrow: Bool = false) -> String {
        let value = max(0, bytesPerSecond)
        let text: String
        if value >= 1024 * 1024 {
            let mb = value / (1024 * 1024)
            var s = String(format: "%.1f", mb)
            if s.hasSuffix(".0") { s.removeLast(2) }
            text = "\(s) MB/s"
        } else {
            let kb = (value / 1024).rounded()
            text = "\(Int(kb)) KB/s"
        }
        return arrow ? "↓ \(text)" : text
    }
}

// MARK: - Snapshot model (excludes per-second rates)

struct NetworkHomeSnapshot: Equatable {
    var networks: [NetworkState] = []
    var effectiveRest: RestRoute = .direct
    var selectedRest: RestRoute = .network(.proxy)
    var restNode: String?
    var isApplying = false
    var message: String?
    var wireGuardNodes: [NetworkWireGuardNode] = []
    var tailscaleExitNode = ""
    var tailscalePeerCount = 0

    var isFirstUse: Bool {
        !networks.contains(where: \.isConfigured)
    }

    func state(for id: NetworkID) -> NetworkState? {
        networks.first(where: { $0.id == id })
    }
}

@MainActor
final class NetworkHomeModel: ObservableObject {
    @Published private(set) var snapshot: NetworkHomeSnapshot
    private var cancellables = Set<AnyCancellable>()

    init(store: NetworkStore? = nil) {
        let store = store ?? NetworkStore.shared
        snapshot = Self.read(store)
        let state = store.$networks
            .combineLatest(store.$effectiveRest, store.$selectedRest, store.$restNode)
        let flags = store.$isApplying
            .combineLatest(store.$message, store.$wireGuardNodes, store.$tailscaleExitNode)
        let peers = store.$meshStatus
            .combineLatest(TailnetLoginFlow.shared.$phase)
            .map { status, phase -> Int in
                guard Self.phaseShowsDevices(phase),
                      let status, status.isLoggedInSession else { return 0 }
                return status.otherPeers.count
            }

        state.combineLatest(flags, peers)
            .map { stateTuple, flagsTuple, peerCount -> NetworkHomeSnapshot in
                NetworkHomeSnapshot(
                    networks: stateTuple.0,
                    effectiveRest: stateTuple.1,
                    selectedRest: stateTuple.2,
                    restNode: stateTuple.3,
                    isApplying: flagsTuple.0,
                    message: flagsTuple.1,
                    wireGuardNodes: flagsTuple.2,
                    tailscaleExitNode: flagsTuple.3,
                    tailscalePeerCount: peerCount)
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                self?.snapshot = value
            }
            .store(in: &cancellables)
    }

    private static func read(_ store: NetworkStore) -> NetworkHomeSnapshot {
        let peerCount: Int
        if phaseShowsDevices(TailnetLoginFlow.shared.phase),
           let status = store.meshStatus, status.isLoggedInSession {
            peerCount = status.otherPeers.count
        } else {
            peerCount = 0
        }
        return NetworkHomeSnapshot(
            networks: store.networks,
            effectiveRest: store.effectiveRest,
            selectedRest: store.selectedRest,
            restNode: store.restNode,
            isApplying: store.isApplying,
            message: store.message,
            wireGuardNodes: store.wireGuardNodes,
            tailscaleExitNode: store.tailscaleExitNode,
            tailscalePeerCount: peerCount)
    }

    static func phaseShowsDevices(_ phase: TailnetLoginFlow.Phase) -> Bool {
        switch phase {
        case .idle, .authorized: return true
        default: return false
        }
    }
}

// MARK: - Rail anchors + single continuous rail layer

struct HomeRailAnchorsKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] = [:]

    static func reduce(value: inout [String: Anchor<CGRect>],
                       nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct HomeRailLayer: View {
    let frames: [String: CGRect]
    /// All configured networks in display order (Tailscale, WireGuard, proxy).
    let lanes: [NetworkID]
    /// Networks that should have a line in the current mode.
    let lineNetworks: Set<NetworkID>
    let effectiveRest: RestRoute
    let mode: HomeRailMode
    let isActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    /// 此刻有流量的网络，以及线条正在流动的网络（后者多保留几秒）。
    @State private var busyKinds: Set<NetworkAttribution.Kind> = []
    @State private var flowingKinds: Set<NetworkAttribution.Kind> = []

    struct Segment {
        var path: Path
        var color: Color
        var kind: NetworkAttribution.Kind
    }

    private var xValues: [NetworkID: CGFloat] {
        var out: [NetworkID: CGFloat] = [:]
        let total = lanes.count
        for (index, id) in lanes.enumerated() {
            out[id] = xPosition(index, count: total)
        }
        return out
    }

    private func xPosition(_ index: Int, count: Int) -> CGFloat {
        let n = count + 1
        let gap: CGFloat = n < 4 ? 7 : 6
        return 24 + gap * (CGFloat(n - 1) / 2 - CGFloat(index))
    }

    private var restX: CGFloat {
        xPosition(lanes.count, count: lanes.count)
    }

    private var lineStartY: CGFloat {
        frames["power"]?.midY ?? 30
    }

    private func segments() -> [Segment] {
        guard mode != .none, let powerFrame = frames["power"] else { return [] }
        let startY = powerFrame.midY
        let railColor = NetworkUI.inactiveRail
        let restKind: NetworkAttribution.Kind
        switch effectiveRest {
        case .direct: restKind = .direct
        case .network(let id): restKind = .network(id)
        }
        let restColor = mode == .live
            ? NetworkUI.color(for: restKind, scheme: colorScheme)
            : railColor
        var out: [Segment] = []
        let radius: CGFloat = 9

        func peelPath(x: CGFloat, targetY: CGFloat, cardMinX: CGFloat) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: x, y: startY))
            p.addLine(to: CGPoint(x: x, y: max(startY, targetY - radius)))
            p.addQuadCurve(to: CGPoint(x: x + radius, y: targetY),
                           control: CGPoint(x: x, y: targetY))
            p.addLine(to: CGPoint(x: cardMinX + 14, y: targetY))
            return p
        }

        for (index, id) in lanes.enumerated() where lineNetworks.contains(id) {
            guard let rect = frames["lane-\(id.rawValue)"] else { continue }
            let x = xPosition(index, count: lanes.count)
            let peelY = rect.minY + 29
            let color: Color
            if mode == .live {
                color = NetworkUI.color(for: .network(id), scheme: colorScheme)
            } else {
                color = railColor
            }
            out.append(Segment(path: peelPath(x: x, targetY: peelY, cardMinX: rect.minX),
                               color: color, kind: .network(id)))
        }

        if let restRect = frames["rest"] {
            let targetY = restRect.midY
            let color = restColor
            var p = Path()
            p.move(to: CGPoint(x: restX, y: startY))
            p.addLine(to: CGPoint(x: restX, y: max(startY, targetY - radius)))
            p.addQuadCurve(to: CGPoint(x: restX + radius, y: targetY),
                           control: CGPoint(x: restX, y: targetY))
            p.addLine(to: CGPoint(x: restRect.minX + 14, y: targetY))
            out.append(Segment(path: p, color: color, kind: restKind))
        }
        return out
    }

    var body: some View {
        let allowed = HomeRailFlow.isAllowed(live: mode == .live, visible: isActive,
                                             reduceMotion: reduceMotion, lowPower: lowPower)
        HomeRailShapes(items: segments().map {
            HomeRailShapes.Item(path: $0.path, color: $0.color,
                                flows: allowed && flowingKinds.contains($0.kind))
        }, scheme: colorScheme)
        .onReceive(NetworkRateStore.shared.$rates) { rates in
            let busy = Set(rates.filter { $0.value.up > 0 || $0.value.down > 0 }.keys)
            guard busy != busyKinds else { return }
            busyKinds = busy
            let next = HomeRailFlow.begin(current: flowingKinds, busy: busy)
            if next != flowingKinds { flowingKinds = next }
        }
        .task(id: busyKinds) {
            guard flowingKinds != busyKinds else { return }
            try? await Task.sleep(nanoseconds: UInt64(HomeRailFlow.holdSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            flowingKinds = busyKinds
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: RunLoop.main)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 线条本体。流动由 Core Animation 在系统渲染进程里播放，App 不逐帧重画，
/// 也不会带着整页重新排版。
private struct HomeRailShapes: UIViewRepresentable {
    struct Item: Equatable {
        var path: Path
        var color: Color
        var flows: Bool
    }

    let items: [Item]
    let scheme: ColorScheme

    func makeUIView(context: Context) -> HomeRailUIView { HomeRailUIView() }

    func updateUIView(_ view: HomeRailUIView, context: Context) {
        view.apply(items, scheme: scheme)
    }

    final class HomeRailUIView: UIView {
        private static let flowKey = "flow"
        private var lines: [(base: CAShapeLayer, dash: CAShapeLayer)] = []
        private var applied: [Item] = []
        private var appliedScheme: ColorScheme?

        func apply(_ items: [Item], scheme: ColorScheme) {
            guard items != applied || scheme != appliedScheme else { return }
            applied = items
            appliedScheme = scheme
            let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
            let gap = UIColor(ConcordTheme.pageBackground).resolvedColor(with: traits)
                .withAlphaComponent(0.82).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            while lines.count > items.count {
                let last = lines.removeLast()
                last.base.removeFromSuperlayer()
                last.dash.removeFromSuperlayer()
            }
            while lines.count < items.count {
                let base = Self.makeLine(width: 3.5)
                let dash = Self.makeLine(width: 1.5)
                dash.lineDashPattern = [5, 19]
                layer.addSublayer(base)
                layer.addSublayer(dash)
                lines.append((base, dash))
            }
            for (line, item) in zip(lines, items) {
                let path = item.path.cgPath
                line.base.path = path
                line.base.strokeColor = UIColor(item.color).resolvedColor(with: traits).cgColor
                line.dash.path = path
                line.dash.strokeColor = gap
                line.dash.isHidden = !item.flows
                if !item.flows {
                    line.dash.removeAnimation(forKey: Self.flowKey)
                } else if line.dash.animation(forKey: Self.flowKey) == nil {
                    line.dash.add(Self.flowAnimation(), forKey: Self.flowKey)
                }
            }
        }

        private static func makeLine(width: CGFloat) -> CAShapeLayer {
            let line = CAShapeLayer()
            line.fillColor = nil
            line.lineWidth = width
            line.lineCap = .butt
            line.lineJoin = .round
            return line
        }

        private static func flowAnimation() -> CABasicAnimation {
            let flow = CABasicAnimation(keyPath: "lineDashPhase")
            flow.fromValue = 0
            flow.toValue = -24
            flow.duration = 1.1
            flow.repeatCount = .infinity
            flow.isRemovedOnCompletion = false
            flow.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
            return flow
        }
    }
}

// MARK: - Small leaves (rates/uptime keep their own subscriptions)

struct HomeTotalRateText: View {
    @State private var rates: [NetworkAttribution.Kind: NetworkAttribution.Rate] = [:]

    var body: some View {
        let down = rates.values.reduce(0.0) { $0 + $1.down }
        Text(HomeRateFormat.rate(down, arrow: true))
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .onReceive(NetworkRateStore.shared.$rates) { rates = $0 }
            .accessibilityLabel(Text(("home.rate.down".l10n) + " " + HomeRateFormat.rate(down)))
    }
}

struct HomeNetworkRateText: View {
    let kind: NetworkAttribution.Kind
    @State private var rate = NetworkAttribution.Rate()

    var body: some View {
        Text(HomeRateFormat.rate(rate.down, arrow: true))
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .onReceive(NetworkRateStore.shared.$rates) { rates in
                rate = rates[kind] ?? NetworkAttribution.Rate()
            }
            .accessibilityLabel(Text(("home.rate.down".l10n) + " " + HomeRateFormat.rate(rate.down)))
    }
}

struct HomeUptimeText: View {
    let startedAt: Date?
    let isActive: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0, paused: !isActive)) { timeline in
            let seconds = startedAt.map { max(0, Int64(timeline.date.timeIntervalSince($0))) } ?? 0
            Text(startedAt == nil ? "—" : ConcordFormat.uptimeHMS(seconds: seconds))
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel(Text("home.hub.duration".l10n))
    }
}

// MARK: - First-use card

private struct HomeFirstUseCard: View {
    let kind: NetworkAttribution.Kind
    let intro: String
    let primaryTitle: String
    let primaryAction: () -> Void
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                NetworkIconTile(kind: kind, isEnabled: false)
                Text(NetworkUI.name(for: kind))
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Text(intro)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    button(primaryTitle, primary: true, action: primaryAction)
                    if let secondaryTitle, let secondaryAction {
                        button(secondaryTitle, primary: false, action: secondaryAction)
                    }
                }
            } else if let secondaryTitle, let secondaryAction {
                HStack(spacing: 8) {
                    button(primaryTitle, primary: true, action: primaryAction)
                    button(secondaryTitle, primary: false, action: secondaryAction)
                }
            } else {
                button(primaryTitle, primary: true, action: primaryAction)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .concordCard(padding: 0)
    }

    private func button(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primary ? Color(.systemBackground) : Color(.label))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.vertical, 4)
                .background(primary ? Color(.label) : NetworkUI.controlFill,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 14))
    }
}

// MARK: - Network lane card

private struct HomeNetworkLane: View {
    let id: NetworkID
    let state: NetworkState
    let claim: String
    let pickLabel: String?
    let pickValue: String?
    let compact: Bool
    let isFlowing: Bool
    let showsRate: Bool
    let showsToggleProgress: Bool
    let toggleDisabled: Bool
    let onOpen: () -> Void
    let onToggle: (Bool) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var kind: NetworkAttribution.Kind { .network(id) }
    private var toggleBinding: Binding<Bool> {
        Binding(get: { state.isEnabled }, set: { onToggle($0) })
    }

    var body: some View {
        if compact {
            miniCard
        } else {
            fullCard
        }
    }

    private var fullCard: some View {
        VStack(spacing: 0) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    Button(action: onOpen) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 10) {
                                NetworkIconTile(kind: kind, isEnabled: isFlowing)
                                Text(NetworkUI.name(for: kind))
                                    .font(.headline)
                                    .foregroundStyle(Color(.label))
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.8)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                            claimAndRate
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 11)
                        .padding(.bottom, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 24))
                    HStack {
                        Spacer(minLength: 0)
                        NetworkToggle(kind: kind, isOn: toggleBinding,
                                      isEnabled: !toggleDisabled, isLive: isFlowing,
                                      showsProgress: showsToggleProgress)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 20)
                    .padding(.bottom, 2)
                }
            } else {
                ZStack(alignment: .topTrailing) {
                    Button(action: onOpen) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                NetworkIconTile(kind: kind, isEnabled: isFlowing)
                                Text(NetworkUI.name(for: kind))
                                    .font(.headline)
                                    .foregroundStyle(Color(.label))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 54)
                            }
                            claimAndRate
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 11)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 24))

                    NetworkToggle(kind: kind, isOn: toggleBinding,
                                  isEnabled: !toggleDisabled, isLive: isFlowing,
                                  showsProgress: showsToggleProgress)
                        .padding(.trailing, 20)
                        .padding(.top, 3)
                }
            }
            if state.isEnabled, let pickLabel {
                Rectangle()
                    .fill(NetworkUI.hairline)
                    .frame(height: 1)
                pickRow(label: pickLabel, value: pickValue ?? "—")
            }
        }
        .concordCard(padding: 0)
    }

    @ViewBuilder
    private var claimAndRate: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(NetworkText.protectAddresses(claim))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.65)
                if showsRate { HomeNetworkRateText(kind: kind) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(NetworkText.protectAddresses(claim))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if showsRate { HomeNetworkRateText(kind: kind) }
            }
        }
    }

    private func pickRow(label: String, value: String) -> some View {
        Button(action: onOpen) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label).font(.footnote).foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(value)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            UpstreamChevron()
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(label).font(.footnote).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(value)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .multilineTextAlignment(.trailing)
                        UpstreamChevron()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }

    private var miniCard: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .trailing) {
                Button(action: onOpen) {
                    HStack(spacing: 10) {
                        NetworkIconTile(kind: kind, isEnabled: isFlowing)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(NetworkUI.name(for: kind))
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                                .lineLimit(2)
                                .minimumScaleFactor(0.85)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(NetworkText.protectAddresses(claim))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: dynamicTypeSize.isAccessibilitySize ? 0 : 54)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 24))

                if !dynamicTypeSize.isAccessibilitySize {
                    NetworkToggle(kind: kind, isOn: toggleBinding,
                                  isEnabled: !toggleDisabled, isLive: isFlowing,
                                  showsProgress: showsToggleProgress)
                        .padding(.trailing, 20)
                }
            }
            if dynamicTypeSize.isAccessibilitySize {
                HStack {
                    Spacer(minLength: 0)
                    NetworkToggle(kind: kind, isOn: toggleBinding,
                                  isEnabled: !toggleDisabled, isLive: isFlowing,
                                  showsProgress: showsToggleProgress)
                }
                .padding(.leading, 6)
                .padding(.trailing, 20)
                .padding(.bottom, 4)
            }
        }
        .concordCard(padding: 0)
    }
}

// MARK: - Home networks view

struct HomeNetworksView: View {
    var startedAt: Date? = nil
    var onOpenNetwork: (NetworkID) -> Void = { _ in }
    var onAddNetwork: () -> Void = {}
    var onAddWireGuard: () -> Void = {}
    var onAddProxy: () -> Void = {}
    var onScan: () -> Void = {}

    @StateObject private var model = NetworkHomeModel()
    @ObservedObject private var coordinator = NetworkSwitchCoordinator.shared
    @ObservedObject private var loginFlow = TailnetLoginFlow.shared
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var tunnelManager: TunnelManager
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var client: ConcordClient
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
    @State private var showRestSheet = false
    @State private var visible = false

    @State private var powerIntent: HomePowerIntent?
    @State private var timeoutFailure: String?
    @State private var ignoredObserved: HomeObservedStatus?
    @State private var statusChangedAt = Date()
    @State private var now = Date()
    @State private var restApplying = false

    private var snapshot: NetworkHomeSnapshot { model.snapshot }
    private var isActive: Bool { isEnabled && visible && scenePhase == .active }

    private var orderedIDs: [NetworkID] {
        let all = NetworkID.allCases
        return all.filter { $0 != .proxy } + all.filter { $0 == .proxy }
    }

    private var configuredIDs: [NetworkID] {
        orderedIDs.filter { snapshot.state(for: $0)?.isConfigured == true }
    }

    private var firstUse: Bool { configuredIDs.isEmpty }
    private var compact: Bool { configuredIDs.count > 3 }

    // MARK: DEBUG preview overrides (simulator only)

    private func debugString(_ key: String) -> String? {
#if DEBUG && targetEnvironment(simulator)
        let value = UserDefaults.standard.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
#else
        return nil
#endif
    }

    private func debugBool(_ key: String) -> Bool {
#if DEBUG && targetEnvironment(simulator)
        UserDefaults.standard.bool(forKey: key)
#else
        return false
#endif
    }

    private var debugPreviewStartError: String? {
        debugString("uiPreviewStartError")
    }

    private var debugRestApplying: Bool {
        debugBool("uiPreviewRestApplying")
    }

    private var debugTogglingNetwork: NetworkID? {
        guard let raw = debugString("uiPreviewTogglingNetwork")?.lowercased() else { return nil }
        return NetworkID(rawValue: raw)
    }

    private var debugMessage: String? {
        debugString("uiPreviewMessage")
    }

    private var debugHubOverride: HomeObservedStatus? {
        guard let raw = debugString("uiPreviewHubPhase")?.lowercased() else { return nil }
        switch raw {
        case "connecting": return .connecting
        case "disconnecting": return .disconnecting
        case "reasserting": return .reasserting
        case "connected": return .connected
        case "disconnected": return .disconnected
        default: return nil
        }
    }

    private var observedStatus: HomeObservedStatus {
        if let debugHubOverride { return debugHubOverride }
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.string(forKey: "uiPreviewScene") != nil {
            return anyLive ? .connected : .disconnected
        }
#endif
        return HomeObservedStatus(tunnelManager.status)
    }

    private var anyLive: Bool {
        snapshot.networks.contains(where: \.isLive)
    }

    private var startErrorText: String? {
        if let debugPreviewStartError { return debugPreviewStartError }
        if let error = proxyStore.startError, !error.isEmpty { return error }
        return nil
    }

    private var hubInput: HomeHubInput {
        HomeHubInput(
            hasNetworks: !firstUse,
            observed: observedStatus,
            observedChangedAt: statusChangedAt,
            ignoredObserved: ignoredObserved,
            intent: powerIntent,
            startError: startErrorText,
            localFailure: timeoutFailure,
            isApplying: snapshot.isApplying && !debugRestApplying,
            now: now,
            startTimeout: HomeHubEvaluator.startTimeout,
            stopTimeout: HomeHubEvaluator.stopTimeout)
    }

    private var hub: HomeHubEvaluation {
        HomeHubEvaluator.evaluate(hubInput)
    }

    private var trafficLive: Bool { hub.rails == .live }

    private var effectivePendingNetwork: NetworkID? {
        coordinator.pendingID ?? debugTogglingNetwork
    }

    private var effectivePendingValue: Bool? {
        coordinator.pendingID != nil ? coordinator.pendingValue : (debugTogglingNetwork != nil ? true : nil)
    }

    private var effectiveRestApplying: Bool {
        restApplying || debugRestApplying
    }

    private var networkInteractionLocked: Bool {
        snapshot.isApplying || effectivePendingNetwork != nil || effectiveRestApplying
            || hub.isTransient || hub.phase == .applying
    }

    private func isFlowing(_ id: NetworkID) -> Bool {
        guard trafficLive, let state = snapshot.state(for: id), state.isEnabled, state.isLive else {
            return false
        }
        if id == .proxy {
            return snapshot.effectiveRest == .network(.proxy)
        }
        return true
    }

    private var lineNetworks: Set<NetworkID> {
        switch hub.rails {
        case .none:
            return []
        case .live:
            var out = Set<NetworkID>()
            for id in configuredIDs where isFlowing(id) { out.insert(id) }
            return out
        case .inactive:
            var out = Set<NetworkID>()
            for id in configuredIDs {
                guard let state = snapshot.state(for: id), state.isEnabled else { continue }
                if id == .proxy {
                    // 代理只承接其余流量；未连接时也不显示待命代理的线。
                    if case .network(.proxy) = snapshot.effectiveRest { out.insert(id) }
                } else {
                    out.insert(id)
                }
            }
            return out
        }
    }

    private var restDisplayRoute: RestRoute {
        NetworkRestText.route(effective: snapshot.effectiveRest,
                              selected: snapshot.selectedRest,
                              isLive: trafficLive)
    }

    private var actualRestKind: NetworkAttribution.Kind {
        switch restDisplayRoute {
        case .direct: return .direct
        case .network(let id): return .network(id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hubRow
            messageLines
            if firstUse {
                firstUseCards
            } else {
                normalContent
            }
        }
        .coordinateSpace(name: "homeRail")
        .backgroundPreferenceValue(HomeRailAnchorsKey.self) { anchors in
            GeometryReader { geo in
                let frames = anchors.mapValues { geo[$0] }
                HomeRailLayer(
                    frames: frames,
                    lanes: configuredIDs,
                    lineNetworks: lineNetworks,
                    effectiveRest: snapshot.effectiveRest,
                    mode: hub.rails,
                    isActive: isActive)
            }
        }
        .onAppear {
            visible = true
            now = Date()
            statusChangedAt = now
#if DEBUG && targetEnvironment(simulator)
            if UserDefaults.standard.string(forKey: "uiPreviewSheet") == "rest" {
                showRestSheet = true
            }
#endif
        }
        .onDisappear { visible = false }
        .onChange(of: observedStatus) { _, newStatus in
            let date = Date()
            now = date
            statusChangedAt = date
            if let ignored = ignoredObserved, ignored != newStatus {
                ignoredObserved = nil
            }
            if newStatus == .connected {
                timeoutFailure = nil
                ignoredObserved = nil
            }
        }
        .onChange(of: hub.clearIntent) { _, clear in
            if clear, powerIntent != nil { powerIntent = nil }
        }
        .onChange(of: hub.phase) { _, phase in
            if phase == .connected {
                timeoutFailure = nil
                ignoredObserved = nil
            }
            announce(phase)
        }
        .onChange(of: scenePhase) { _, phase in
            now = Date()
            if phase == .active {
                let current = observedStatus
                if let ignored = ignoredObserved, ignored != current { ignoredObserved = nil }
            }
        }
        .onChange(of: proxyStore.startError) { _, error in
            if let error, !error.isEmpty, case .starting = powerIntent {
                powerIntent = nil
                now = Date()
            }
        }
        .task(id: hub.timeoutDeadline) {
            guard let deadline = hub.timeoutDeadline else { return }
            let delay = deadline.timeIntervalSinceNow
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                handleTimeout(deadline)
            }
        }
        .sheet(isPresented: $showRestSheet) {
            RestRouteSheet(onSelect: { route in
                restApplying = true
                Task {
                    await NetworkStore.shared.selectRest(route, client: client)
                    await MainActor.run {
                        restApplying = false
                        now = Date()
                    }
                }
            })
            .presentationDetents([.fraction(0.68), .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(ConcordTheme.pageBackground)
            .presentationCornerRadius(28)
        }
    }

    private func handleTimeout(_ deadline: Date) {
        let current = Date()
        now = current
        if let intent = powerIntent {
            switch intent {
            case .starting(let since)
                where current >= since.addingTimeInterval(HomeHubEvaluator.startTimeout):
                timeoutFailure = "home.hub.startTimeout".l10n
                let observed = observedStatus
                if observed == .connecting || observed == .reasserting {
                    ignoredObserved = observed
                }
                powerIntent = nil
            case .stopping(let since)
                where current >= since.addingTimeInterval(HomeHubEvaluator.stopTimeout):
                if observedStatus == .disconnecting { ignoredObserved = .disconnecting }
                powerIntent = nil
            default:
                break
            }
            return
        }
        switch observedStatus {
        case .connecting:
            if current >= statusChangedAt.addingTimeInterval(HomeHubEvaluator.startTimeout) {
                timeoutFailure = "home.hub.startTimeout".l10n
                ignoredObserved = .connecting
            }
        case .reasserting:
            if current >= statusChangedAt.addingTimeInterval(HomeHubEvaluator.startTimeout) {
                timeoutFailure = "home.hub.reconnectTimeout".l10n
                ignoredObserved = .reasserting
            }
        case .disconnecting:
            if current >= statusChangedAt.addingTimeInterval(HomeHubEvaluator.stopTimeout) {
                ignoredObserved = .disconnecting
            }
        default:
            break
        }
    }

    // MARK: Hub

    private var debugPreviewStart: Date? {
#if DEBUG && targetEnvironment(simulator)
        if startedAt == nil, hub.phase == .connected,
           UserDefaults.standard.string(forKey: "uiPreviewScene") != nil {
            return Date(timeIntervalSinceNow: -(2 * 3600 + 14 * 60 + 36))
        }
#endif
        return nil
    }

    private var effectiveStartedAt: Date? { startedAt ?? debugPreviewStart }

    private var hubTitle: String {
        switch hub.phase {
        case .firstUse: return "home.hub.chooseStart".l10n
        case .disconnected: return "home.hub.disconnected".l10n
        case .connecting: return "home.hub.connecting".l10n
        case .reconnecting: return "home.hub.reconnecting".l10n
        case .connected: return "home.hub.connected".l10n
        case .disconnecting: return "home.hub.disconnecting".l10n
        case .applying: return "home.hub.applying".l10n
        case .failed: return "home.hub.startFailed".l10n
        }
    }

    private var failureText: String? {
        guard case .failed(let reason) = hub.phase else { return nil }
        switch reason {
        case .error(let message): return message
        case .startTimeout: return "home.hub.startTimeout".l10n
        case .reconnectTimeout: return "home.hub.reconnectTimeout".l10n
        case .other(let message): return message
        }
    }

    private var powerAccessibilityLabel: String {
        switch hub.phase {
        case .connecting, .reconnecting, .connected:
            return hubTitle
        case .disconnecting:
            return hubTitle
        case .firstUse:
            return "home.power.connect".l10n
        default:
            return hub.powerOn ? "home.power.disconnect".l10n : "home.power.connect".l10n
        }
    }

    private func announce(_ phase: HomeHubPhase) {
        let text: String
        switch phase {
        case .firstUse, .disconnected: return
        case .connecting: text = "home.hub.connecting".l10n
        case .reconnecting: text = "home.hub.reconnecting".l10n
        case .connected: text = "home.hub.connected".l10n
        case .disconnecting: text = "home.hub.disconnecting".l10n
        case .applying: text = "home.hub.applying".l10n
        case .failed(let reason):
            let detail: String
            switch reason {
            case .error(let message), .other(let message): detail = message
            case .startTimeout: detail = "home.hub.startTimeout".l10n
            case .reconnectTimeout: detail = "home.hub.reconnectTimeout".l10n
            }
            text = "\("home.hub.startFailed".l10n)：\(detail)"
        }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private var hubRow: some View {
        HStack(alignment: .top, spacing: 0) {
            Button(action: powerTapped) {
                ZStack {
                    Circle()
                        .fill(hub.powerOn ? Color(.label) : ConcordTheme.cardBackground)
                    if !hub.powerOn {
                        Circle().strokeBorder(Color(.separator).opacity(0.6), lineWidth: 1)
                    }
                    if hub.showsSpinner {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(Color(.label))
                    } else {
                        Image(systemName: "power")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundStyle(hub.powerOn ? Color(.systemBackground) : Color.secondary)
                    }
                }
                .frame(width: 48, height: 48)
                .contentShape(Circle())
            }
            .buttonStyle(UpstreamSwellButtonStyle(longestSide: 48))
            .disabled(!hub.powerEnabled)
            .opacity(hub.phase == .firstUse ? 0.5 : 1)
            .frame(width: 44, alignment: .leading)
            .padding(.top, 2)
            .zIndex(1)
            .anchorPreference(key: HomeRailAnchorsKey.self, value: .bounds) { ["power": $0] }
            .accessibilityLabel(Text(powerAccessibilityLabel))

            VStack(alignment: .leading, spacing: 2) {
                Text(hubTitle)
                    .font(.title.weight(.bold))
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
                hubSubtitle
            }
            .padding(.leading, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .padding(.bottom, 16)
        .background(alignment: .topLeading) {
            // Rail layer is drawn across the whole section; nothing per-row.
            Color.clear
        }
    }

    @ViewBuilder
    private var hubSubtitle: some View {
        switch hub.phase {
        case .firstUse:
            Text("home.hub.firstUseHint".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .connected:
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    HomeUptimeText(startedAt: effectiveStartedAt, isActive: isActive)
                    HomeTotalRateText()
                }
                VStack(alignment: .leading, spacing: 3) {
                    HomeUptimeText(startedAt: effectiveStartedAt, isActive: isActive)
                    HomeTotalRateText()
                }
            }
        case .disconnected:
            Text("home.hub.tapToConnect".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .applying:
            Text("home.hub.applyingHint".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed:
            if let failureText, !failureText.isEmpty {
                Text(failureText)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                subtitlePlaceholder
            }
        case .connecting, .reconnecting, .disconnecting:
            subtitlePlaceholder
        }
    }

    /// 这些状态没有副标题文字，但保留一行脚注行高，避免切换状态时下方卡片跳动。
    private var subtitlePlaceholder: some View {
        Text(" ")
            .font(.footnote)
            .hidden()
            .accessibilityHidden(true)
    }

    private func powerTapped() {
        guard hub.powerEnabled, !firstUse else { return }
        let date = Date()
        now = date
        timeoutFailure = nil
        ignoredObserved = nil
        if hub.powerOn {
            powerIntent = .stopping(date)
        } else {
            powerIntent = .starting(date)
        }
        let starting = !hub.powerOn
        Task {
            await proxyStore.toggle()
            await MainActor.run {
                now = Date()
                if starting {
                    if case .starting = powerIntent {
                        if proxyStore.startError != nil ||
                            (!proxyStore.isRunning && HomeObservedStatus(tunnelManager.status) != .connected) {
                            powerIntent = nil
                        }
                    }
                } else if case .stopping = powerIntent {
                    if proxyStore.startError != nil ||
                        HomeObservedStatus(tunnelManager.status) == .disconnected {
                        powerIntent = nil
                    }
                }
            }
        }
    }

    private var messageLines: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = debugMessage ?? snapshot.message, !message.isEmpty {
                messageLine(message, color: .red, icon: "exclamationmark.circle.fill")
            }
        }
        .padding(.leading, 62)
        .padding(.bottom, 10)
    }

    private func messageLine(_ text: String, color: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.footnote)
                .foregroundStyle(color)
                .padding(.top, 2)
            Text(text)
                .font(.footnote)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: First use

    private var firstUseCards: some View {
        VStack(spacing: 10) {
            HomeFirstUseCard(
                kind: .network(.tailscale),
                intro: "home.firstUse.tailscale.intro".l10n,
                primaryTitle: "home.firstUse.tailscale.action".l10n,
                primaryAction: {
                    TailnetLoginFlow.shared.start(client: client)
                    onOpenNetwork(.tailscale)
                })
            HomeFirstUseCard(
                kind: .network(.wireguard),
                intro: "home.firstUse.wireguard.intro".l10n,
                primaryTitle: "home.firstUse.wireguard.scan".l10n,
                primaryAction: onScan,
                secondaryTitle: "home.firstUse.wireguard.other".l10n,
                secondaryAction: onAddWireGuard)
            HomeFirstUseCard(
                kind: .network(.proxy),
                intro: "home.firstUse.proxy.intro".l10n,
                primaryTitle: "home.firstUse.proxy.action".l10n,
                primaryAction: onAddProxy)
        }
        .padding(.bottom, 4)
    }

    // MARK: Normal home

    private var normalContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(configuredIDs, id: \.self) { id in
                if let state = snapshot.state(for: id) {
                    laneRow(id: id, state: state)
                }
            }
            restRow
            addNetworkRow
        }
    }

    private func laneRow(id: NetworkID, state: NetworkState) -> some View {
        let gap: CGFloat = compact ? 8 : 10
        let pendingID = effectivePendingNetwork
        let toggling = pendingID == id
        let baseState: NetworkVisualState
        if !state.isConfigured { baseState = .unconfigured }
        else if !state.isEnabled { baseState = .disabled }
        else if isFlowing(id) { baseState = .connected }
        else { baseState = .vpnOff }
        let visualState = NetworkPresentationRules.switchState(
            base: baseState, id: id, isEnabled: state.isEnabled,
            pendingID: pendingID, pendingValue: effectivePendingValue)
        let presentation = NetworkPresentationRules.presentation(
            for: visualState, network: id, proxyMode: settingsStore.mode.rawValue)
        let flowing = isFlowing(id) && !toggling && presentation.toggleColor == .network
        let claim = toggling ? presentation.statusKey.l10n : claimText(for: id, state: state)
        let disabled = networkInteractionLocked && !toggling
        return HomeNetworkLane(
            id: id,
            state: state,
            claim: claim,
            pickLabel: pickLabel(for: id),
            pickValue: pickValue(for: id),
            compact: compact,
            isFlowing: flowing,
            showsRate: presentation.showsRate && !toggling,
            showsToggleProgress: toggling,
            toggleDisabled: disabled || snapshot.isApplying || pendingID != nil || hub.isTransient,
            onOpen: { onOpenNetwork(id) },
            onToggle: { enabled in toggleNetwork(id, enabled: enabled) })
        .anchorPreference(key: HomeRailAnchorsKey.self, value: .bounds) {
            ["lane-\(id.rawValue)": $0]
        }
        .padding(.leading, 44)
        .padding(.bottom, gap)
    }

    private func toggleNetwork(_ id: NetworkID, enabled: Bool) {
        guard coordinator.pendingID == nil, !snapshot.isApplying,
              !effectiveRestApplying, !hub.isTransient else { return }
        if id == .tailscale && enabled && !tailscaleLoggedIn {
            // 打开 Tailscale 开关但还没登录：走同一个登录流程，并进入 Tailscale 页看进度。
            TailnetLoginFlow.shared.start(client: client)
            onOpenNetwork(.tailscale)
            return
        }
        timeoutFailure = nil
        ignoredObserved = nil
        now = Date()
        Task {
            await coordinator.setEnabled(enabled, for: id, store: NetworkStore.shared, client: client)
            await MainActor.run { now = Date() }
        }
    }

    private var tailscaleLoggedIn: Bool {
        guard NetworkHomeModel.phaseShowsDevices(loginFlow.phase),
              let status = NetworkStore.shared.meshStatus,
              status.isLoggedInSession else { return false }
        return true
    }

    private var restRow: some View {
        let kind = actualRestKind
        let connected = trafficLive
        let applying = effectiveRestApplying
        return HStack(spacing: 0) {
            Color.clear.frame(width: 44)
            Button { showRestSheet = true } label: {
                HStack(spacing: 10) {
                    Text("home.rest.titleRow".l10n)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color(.label))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if applying {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .frame(width: 18, height: 18)
                        Text("home.rest.applying".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        NetworkGlyph(kind: NetworkUI.descriptor(for: kind).glyph)
                            .foregroundStyle(connected
                                             ? NetworkUI.adaptiveColor(for: kind)
                                             : NetworkUI.inactiveRail)
                            .frame(width: 17, height: 17)
                        Text(NetworkRestText.destinationText(
                            effective: snapshot.effectiveRest,
                            selected: snapshot.selectedRest,
                            isLive: connected,
                            restNode: snapshot.restNode))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .fixedSize(horizontal: false, vertical: true)
                        UpstreamChevron()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 28))
            .disabled(applying)
            .concordCard(padding: 0)
            .anchorPreference(key: HomeRailAnchorsKey.self, value: .bounds) { ["rest": $0] }
            .accessibilityElement(children: .combine)
        }
        .padding(.bottom, 10)
        .id("home.rest")
    }

    private var addNetworkRow: some View {
        Button(action: onAddNetwork) {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.footnote.weight(.semibold))
                Text("home.addNetwork".l10n)
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 44)
            .padding(.trailing, 12)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 16))
        .padding(.bottom, 2)
    }

    // MARK: Claims / pickers

    private func claimText(for id: NetworkID, state: NetworkState) -> String {
        guard state.isEnabled else { return "home.claim.disabled".l10n }
        guard trafficLive, state.isLive else { return "home.claim.afterConnect".l10n }
        if id == .proxy {
            if case .network(.proxy) = snapshot.effectiveRest {
                switch settingsStore.mode {
                case .rule: return "home.proxy.claim.rule".l10n
                case .global: return "home.proxy.claim.global".l10n
                case .direct: return "home.proxy.claim.direct".l10n
                }
            }
            return String(format: "home.proxy.standby".l10n, viaText(snapshot.effectiveRest))
        }
        let base: String
        if id == .tailscale {
            let claims = state.claims
            if snapshot.tailscalePeerCount > 0 && !claims.isEmpty {
                base = String(format: "home.claim.tailscaleDevicesAndClaims".l10n,
                              "\(snapshot.tailscalePeerCount)", claims.joined(separator: "、"))
            } else if snapshot.tailscalePeerCount > 0 {
                base = String(format: "home.claim.tailscaleDevices".l10n,
                              "\(snapshot.tailscalePeerCount)")
            } else if !claims.isEmpty {
                base = claims.joined(separator: "、")
            } else {
                base = "home.claim.noRange".l10n
            }
        } else if id == .wireguard {
            let claims = state.claims
            if claims.isEmpty {
                base = "home.claim.noRange".l10n
            } else if claims.count == 1 {
                base = claims[0]
            } else {
                base = String(format: "home.claim.wireguardNetworks".l10n, "\(claims.count)")
            }
        } else {
            base = state.claims.joined(separator: "、")
        }
        if case .network(let restID) = snapshot.effectiveRest, restID == id {
            return base.isEmpty ? "home.claim.alsoRest".l10n
                : String(format: "home.claim.claimsAndRest".l10n, base)
        }
        return base.isEmpty ? "home.claim.noRange".l10n : base
    }

    private func viaText(_ route: RestRoute) -> String {
        switch route {
        case .direct: return "home.via.direct".l10n
        case .network(.proxy): return "home.via.proxy".l10n
        case .network(let id):
            return String(format: "home.via.network".l10n, NetworkUI.name(for: .network(id)))
        }
    }

    private func pickLabel(for id: NetworkID) -> String? {
        switch id {
        case .tailscale: return "home.pick.exitNode".l10n
        case .wireguard: return "home.pick.line".l10n
        case .proxy: return "home.pick.node".l10n
        }
    }

    private func pickValue(for id: NetworkID) -> String? {
        switch id {
        case .tailscale:
            let exit = snapshot.tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines)
            return exit.isEmpty ? "home.pick.noExit".l10n : exit
        case .wireguard:
            let selected = snapshot.restNode ?? snapshot.wireGuardNodes.first?.name
            guard let name = selected, !name.isEmpty else { return "home.pick.none".l10n }
            if let latency = proxyStore.latencies[name], latency >= 0 {
                return "\(name) · \(latency) ms"
            }
            return name
        case .proxy:
            guard let node = proxyStore.selectedOutbound, !node.isEmpty else {
                return "home.pick.none".l10n
            }
            if let latency = proxyStore.latencies[node], latency >= 0 {
                return "\(node) · \(latency) ms"
            }
            return node
        @unknown default:
            return nil
        }
    }
}

// MARK: - Preview

#if DEBUG
struct HomeNetworksView_Previews: PreviewProvider {
    static var previews: some View {
        ScrollView {
            HomeNetworksView()
                .padding(16)
        }
        .background(ConcordTheme.pageBackground)
        .environmentObject(ProxyStore())
        .environmentObject(TunnelManager.shared)
        .environmentObject(SettingsStore())
        .environmentObject(ConcordClient())
    }
}
#endif
