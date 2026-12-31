// 网络页框架：网络切换条、共用头部、开关状态协调与路由消费。
import SwiftUI
import UIKit

// MARK: - PURE NETWORK PRESENTATION BEGIN
// 纯函数：网络状态 -> 文字 / 图标颜色 / 开关颜色 / 是否显示速率。
// 颜色只表示「流量正在走这个网络」；未配置、未登录、VPN 未连接、待命与切换中均用中性色。

enum NetworkVisualState: Equatable {
    case unconfigured
    case notLoggedIn
    case disabled
    case vpnOff
    case connecting
    case connected
    case standby(String)
    case enabling
    case disabling
    case failed
    case unavailable
}

enum NetworkColorRole: Equatable {
    case network
    case neutral
}

struct NetworkPresentation: Equatable {
    let statusKey: String
    let statusArgument: String?
    let iconColor: NetworkColorRole
    let toggleColor: NetworkColorRole
    let showsRate: Bool
}

enum NetworkPresentationRules {
    static func presentation(
        for state: NetworkVisualState,
        network: NetworkID,
        proxyMode: String = "rule"
    ) -> NetworkPresentation {
        switch state {
        case .unconfigured:
            let key: String
            switch network {
            case .proxy: key = "networks.proxy.notConfigured"
            case .tailscale: key = "networks.tailscale.notLoggedIn"
            case .wireguard: key = "wg.page.statusNoNodes"
            }
            return NetworkPresentation(
                statusKey: key, statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .notLoggedIn:
            return NetworkPresentation(
                statusKey: "networks.tailscale.state.needslogin", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .disabled:
            return NetworkPresentation(
                statusKey: network == .wireguard ? "wg.page.statusOff" : "networks.status.disabled", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .vpnOff:
            return NetworkPresentation(
                statusKey: "networks.status.vpnOff", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .connecting:
            return NetworkPresentation(
                statusKey: "networks.status.connecting", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .connected:
            let key: String
            switch network {
            case .tailscale:
                key = "networks.tailscale.state.running"
            case .proxy:
                switch proxyMode {
                case "global": key = "networks.proxy.status.global"
                case "direct": key = "networks.proxy.status.direct"
                default: key = "networks.proxy.status.rule"
                }
            case .wireguard:
                // The core does not report handshakes, so this must not read as
                // "the server answered".
                key = "wg.page.statusOn"
            }
            return NetworkPresentation(
                statusKey: key, statusArgument: nil,
                iconColor: .network, toggleColor: .network, showsRate: true)
        case .standby(let destination):
            return NetworkPresentation(
                statusKey: "networks.proxy.status.standby", statusArgument: destination,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .enabling:
            return NetworkPresentation(
                statusKey: "networks.status.enabling", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .disabling:
            return NetworkPresentation(
                statusKey: "networks.status.disabling", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .failed:
            return NetworkPresentation(
                statusKey: "networks.status.failed", statusArgument: nil,
                iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        case .unavailable:
            return NetworkPresentation(
                statusKey: network == .wireguard ? "wg.page.statusUnavailable" : "networks.status.failed",
                statusArgument: nil, iconColor: .neutral, toggleColor: .neutral, showsRate: false)
        }
    }

    /// 开关切换中的最高优先级状态（首页与网络页共用同一份协调状态）。
    static func switchState(
        base: NetworkVisualState,
        id: NetworkID,
        isEnabled: Bool,
        pendingID: NetworkID?,
        pendingValue: Bool?
    ) -> NetworkVisualState {
        guard pendingID == id else { return base }
        return (pendingValue ?? isEnabled) ? .enabling : .disabling
    }

    /// 首页与 WireGuard 页共用：VPN 未连接时展示将走的去向，已连接时展示实际去向。
    static func restRoute(effective: RestRoute, selected: RestRoute, isLive: Bool) -> RestRoute {
        isLive ? effective : selected
    }

    static func restLabelKey(isLive: Bool) -> String {
        isLive ? "home.rest.label" : "networks.rest.afterConnect"
    }
}
// MARK: - PURE NETWORK PRESENTATION END

// MARK: - Preview helpers (DEBUG simulator only)

enum NetworksPreview {
    static var isPreviewSample: Bool {
#if DEBUG && targetEnvironment(simulator)
        return UserDefaults.standard.bool(forKey: "uiPreviewSample")
#else
        return false
#endif
    }

    static func flag(_ key: String) -> Bool {
#if DEBUG && targetEnvironment(simulator)
        return UserDefaults.standard.bool(forKey: key)
#else
        return false
#endif
    }

    static func string(_ key: String) -> String? {
#if DEBUG && targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: key)
#else
        return nil
#endif
    }

    /// DEBUG simulator preview only: force the largest accessibility text size
    /// even though ContentView currently pins the root dynamicTypeSize to .large.
    static var dynamicTypeSize: DynamicTypeSize? {
#if DEBUG && targetEnvironment(simulator)
        switch UserDefaults.standard.string(forKey: "networksPreviewDynamicType")?.lowercased() {
        case "ax5", "accessibility5", "max": return .accessibility5
        case "ax3", "accessibility3": return .accessibility3
        default: return nil
        }
#else
        return nil
#endif
    }
}

// MARK: - Switch coordinator

/// 协调网络开关的“正在应用”界面状态：被点的开关立刻转圈并禁用所有开关，
/// 直到 NetworkStore 的一次应用彻底结束（成功或回滚）。
@MainActor
final class NetworkSwitchCoordinator: ObservableObject {
    static let shared = NetworkSwitchCoordinator()

    @Published private(set) var pendingID: NetworkID?
    @Published private(set) var pendingValue: Bool?

    var isBusy: Bool { pendingID != nil }

    private init() {}

    func setEnabled(_ enabled: Bool, for id: NetworkID, store: NetworkStore, client: ConcordClient) async {
        guard pendingID == nil, !store.isApplying else { return }
        pendingID = id
        pendingValue = enabled
        defer {
            pendingID = nil
            pendingValue = nil
        }
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: "networksPreviewSwitchFailure") {
            try? await Task.sleep(nanoseconds: 900_000_000)
            store.message = "networks.error.startFailed".l10n
            return
        }
        if UserDefaults.standard.bool(forKey: "networksPreviewSwitchSlow") {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
        }
#endif
        await store.setEnabled(enabled, for: id, client: client)
    }

#if DEBUG && targetEnvironment(simulator)
    func beginPreviewPending(id: NetworkID, value: Bool) {
        pendingID = id
        pendingValue = value
    }
#endif
}

// MARK: - Shared network chrome

/// 每个网络页顶部的统一结构：图标、名称、当前状态、开关。
/// 文字与颜色全部来自纯函数 NetworkPresentationRules。
struct NetworkHeaderCard: View {
    let id: NetworkID
    let isConfigured: Bool
    let isEnabled: Bool
    let visualState: NetworkVisualState
    var proxyMode: String = "rule"
    @ObservedObject var store: NetworkStore
    @ObservedObject var coordinator: NetworkSwitchCoordinator
    let onSet: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var presentation: NetworkPresentation {
        NetworkPresentationRules.presentation(for: visualState, network: id, proxyMode: proxyMode)
    }

    private var statusText: String {
        let p = presentation
        if let argument = p.statusArgument {
            return String(format: p.statusKey.l10n, argument)
        }
        return p.statusKey.l10n
    }

    var body: some View {
        let p = presentation
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        NetworkIconTile(
                            kind: .network(id),
                            size: .large,
                            isEnabled: p.iconColor == .network)
                        Spacer(minLength: 8)
                        toggle(p)
                    }
                    titleBlock(p)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    NetworkIconTile(
                        kind: .network(id),
                        size: .large,
                        isEnabled: p.iconColor == .network)
                    titleBlock(p)
                    Spacer(minLength: 8)
                    toggle(p)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func titleBlock(_ p: NetworkPresentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(NetworkUI.name(for: .network(id)))
                .font(.headline)
                .foregroundStyle(Color(.label))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            NetworkRateBadge(id: id, isVisible: p.showsRate)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func toggle(_ p: NetworkPresentation) -> some View {
        if coordinator.pendingID == id {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(Color(.secondaryLabel))
                .frame(width: 44, height: 44)
                .accessibilityLabel(Text("networks.toggle.busy".l10n))
        } else {
            let blocked = !isConfigured || store.isApplying || coordinator.isBusy
            NetworkToggle(
                kind: .network(id),
                isOn: Binding(
                    get: { isEnabled },
                    set: { newValue in
                        guard !store.isApplying, coordinator.pendingID == nil else { return }
                        onSet(newValue)
                    }
                ),
                isEnabled: !blocked,
                usesNetworkColor: p.toggleColor == .network
            )
        }
    }
}

/// 单独的小视图订阅速率：整页不会因为每秒的速率更新而重绘。
struct NetworkRateBadge: View {
    @ObservedObject private var rateStore = NetworkRateStore.shared
    let id: NetworkID
    let isVisible: Bool

    var body: some View {
        let rate = rateStore.rate(for: id)
        if isVisible && (rate.down > 0 || rate.up > 0) {
            Text("↓ \(Self.format(rate.down))  ↑ \(Self.format(rate.up))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityLabel(Text("networks.rate.accessibility".l10n))
        }
    }

    private static func format(_ bytesPerSecond: Double) -> String {
        let value = max(0, bytesPerSecond)
        if value >= 1_048_576 { return String(format: "%.1f MB/s", value / 1_048_576) }
        if value >= 1024 { return String(format: "%.0f KB/s", value / 1024) }
        return String(format: "%.0f B/s", value)
    }
}

/// 失败或提示信息（直接显示 NetworkStore.message）。
struct NetworkMessageBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("common.close".l10n))
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// 未配置网络时的说明与开始按钮（不显示空列表）。
struct NetworkIntroCard: View {
    let title: String
    let message: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: action) {
                Text(actionTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// 单纯的说明卡（例如 VPN 未连接时不能读取设备）。
struct NetworkReasonCard: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - NetworksView

struct NetworksView: View {
    /// 由外部接管“打开添加网络面板”；为 nil 时本页自己用 sheet 打开。
    let onAddNetwork: (() -> Void)?

    @EnvironmentObject private var client: ConcordClient
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = NetworkStore.shared
    @ObservedObject private var coordinator = NetworkSwitchCoordinator.shared
    @ObservedObject private var router = AppRouter.shared

    @State private var selected: NetworkID
    @State private var showAddSheet = false
    @State private var addPreferredType: NetworkAddKind?
    @State private var addInitialScan = false
    @State private var showRestSheet = false
    @State private var didApplyPreview = false

    init(onAddNetwork: (() -> Void)? = nil) {
        self.onAddNetwork = onAddNetwork
        var initial: NetworkID = .proxy
#if DEBUG && targetEnvironment(simulator)
        if let raw = UserDefaults.standard.string(forKey: "networksPreviewSelection")?.lowercased() {
            switch raw {
            case "tailscale", "ts": initial = .tailscale
            case "wireguard", "wg": initial = .wireguard
            default: initial = .proxy
            }
        }
#endif
        _selected = State(initialValue: initial)
    }

    var body: some View {
        Group {
            if let previewType = NetworksPreview.dynamicTypeSize {
                pageContent.environment(\.dynamicTypeSize, previewType)
            } else {
                pageContent
            }
        }
    }

    private var pageContent: some View {
        VStack(spacing: 0) {
            titleBar
            networkSwitcher
            if let message = store.message {
                NetworkMessageBanner(message: message) { store.message = nil }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            Group {
                switch selected {
                case .tailscale:
                    TailscalePage()
                case .wireguard:
                    WireGuardPage(
                        onAddNetwork: { presentAddNetwork(preferredType: .wireguard) },
                        onScan: { presentAddNetwork(preferredType: .wireguard, initialScan: true) })
                case .proxy:
                    ProxyPage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ConcordTheme.pageBackground)
        .onAppear {
            consumeRoute()
            applyPreviewIfNeeded()
        }
        .onChange(of: router.networkRoute) { _, _ in consumeRoute() }
        .sheet(isPresented: $showAddSheet) {
            AddNetworkSheet(preferredType: addPreferredType, initialScan: addInitialScan)
                .formSheetChrome()
        }
        .sheet(isPresented: $showRestSheet) {
            RestRouteSheet()
                .formSheetChrome()
        }
    }

    private var titleBar: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("networks.title".l10n)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(Color(.label))
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, ConcordTheme.pageTitleTopInset)
        .padding(.bottom, 10)
    }

    private var networkSwitcher: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(NetworkID.allCases, id: \.self) { id in
                            tabButton(id)
                                .id(id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                addButton
            }
            .padding(.horizontal, 16)
            .onChange(of: selected) { _, id in
                scroll(proxy, to: id, animated: !reduceMotion)
            }
            .onAppear {
                scroll(proxy, to: selected, animated: false, delay: 0.12)
            }
        }
        .padding(.bottom, 8)
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: NetworkID, animated: Bool, delay: Double = 0) {
        let work = {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            } else {
                proxy.scrollTo(id, anchor: .center)
            }
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            work()
        }
    }

    private func tabButton(_ id: NetworkID) -> some View {
        let kind = NetworkAttribution.Kind.network(id)
        let isSelected = selected == id
        return Button {
            selected = id
        } label: {
            HStack(spacing: 6) {
                NetworkGlyph(kind: NetworkUI.descriptor(for: kind).glyph)
                    .foregroundStyle(NetworkUI.color(for: kind, scheme: colorScheme))
                    .frame(width: 18, height: 18)
                Text(NetworkUI.name(for: kind))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(isSelected ? ConcordTheme.cardBackground : Color.clear, in: Capsule())
            .overlay(
                Capsule().strokeBorder(isSelected ? NetworkUI.hairline : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(NetworkUI.name(for: kind)))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var addButton: some View {
        Button {
            presentAddNetwork()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(.label))
                .frame(width: 44, height: 44)
                .background(NetworkUI.controlFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("networks.add".l10n))
    }

    private func presentAddNetwork(preferredType: NetworkAddKind? = nil, initialScan: Bool = false) {
        if let onAddNetwork, preferredType == nil, !initialScan {
            onAddNetwork()
        } else {
            addPreferredType = preferredType
            addInitialScan = initialScan
            showAddSheet = true
        }
    }

    private func consumeRoute() {
        guard let route = router.networkRoute else { return }
        switch route {
        case .open(let id):
            selected = id
        case .addNetwork:
            presentAddNetwork()
        case .addWireGuard:
            selected = .wireguard
            presentAddNetwork(preferredType: .wireguard)
        case .addProxy:
            selected = .proxy
            presentAddNetwork(preferredType: .proxy)
        case .scan:
            selected = .wireguard
            presentAddNetwork(preferredType: .wireguard, initialScan: true)
        case .rest:
            showRestSheet = true
        case .tailscaleLogin:
            selected = .tailscale
            switch TailnetLoginFlow.shared.phase {
            case .idle, .authorized, .failed:
                TailnetLoginFlow.shared.start(client: client)
            case .windowClosed:
                TailnetLoginFlow.shared.reopen(client: client)
            default:
                break
            }
        }
        router.clearNetworkRoute()
    }

    private func applyPreviewIfNeeded() {
#if DEBUG && targetEnvironment(simulator)
        guard NetworksPreview.isPreviewSample, !didApplyPreview else { return }
        didApplyPreview = true
        switch UserDefaults.standard.string(forKey: "networksPreviewVisual")?.lowercased() {
        case "switching", "enabling":
            coordinator.beginPreviewPending(id: selected, value: true)
        case "disabling":
            coordinator.beginPreviewPending(id: selected, value: false)
        case "failure":
            store.message = "networks.error.startFailed".l10n
        default:
            break
        }
#endif
    }
}
