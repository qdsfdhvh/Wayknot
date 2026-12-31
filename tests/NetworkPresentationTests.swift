import Foundation

struct PresentationCase {
    let name: String
    let state: NetworkVisualState
    let network: NetworkID
    let proxyMode: String
    let key: String
    let argument: String?
    let icon: NetworkColorRole
    let toggle: NetworkColorRole
    let showsRate: Bool
}

@main struct NetworkPresentationTests {
    static func main() {
        let cases: [PresentationCase] = [
            PresentationCase(name: "未配置 代理", state: .unconfigured, network: .proxy, proxyMode: "rule",
                             key: "networks.proxy.notConfigured", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "未配置 Tailscale", state: .unconfigured, network: .tailscale, proxyMode: "rule",
                             key: "networks.tailscale.notLoggedIn", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "未登录", state: .notLoggedIn, network: .tailscale, proxyMode: "rule",
                             key: "networks.tailscale.state.needslogin", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "已关闭", state: .disabled, network: .proxy, proxyMode: "rule",
                             key: "networks.status.disabled", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "VPN 未连接", state: .vpnOff, network: .tailscale, proxyMode: "rule",
                             key: "networks.status.vpnOff", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "连接中", state: .connecting, network: .proxy, proxyMode: "rule",
                             key: "networks.status.connecting", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "已连接 Tailscale", state: .connected, network: .tailscale, proxyMode: "rule",
                             key: "networks.tailscale.state.running", argument: nil,
                             icon: .network, toggle: .network, showsRate: true),
            PresentationCase(name: "已连接 代理规则", state: .connected, network: .proxy, proxyMode: "rule",
                             key: "networks.proxy.status.rule", argument: nil,
                             icon: .network, toggle: .network, showsRate: true),
            PresentationCase(name: "已连接 代理全局", state: .connected, network: .proxy, proxyMode: "global",
                             key: "networks.proxy.status.global", argument: nil,
                             icon: .network, toggle: .network, showsRate: true),
            PresentationCase(name: "已连接 代理直连", state: .connected, network: .proxy, proxyMode: "direct",
                             key: "networks.proxy.status.direct", argument: nil,
                             icon: .network, toggle: .network, showsRate: true),
            PresentationCase(name: "已连接 WireGuard", state: .connected, network: .wireguard, proxyMode: "rule",
                             key: "wg.page.statusOn", argument: nil,
                             icon: .network, toggle: .network, showsRate: true),
            PresentationCase(name: "待命", state: .standby("WireGuard"), network: .proxy, proxyMode: "rule",
                             key: "networks.proxy.status.standby", argument: "WireGuard",
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "正在开启", state: .enabling, network: .proxy, proxyMode: "rule",
                             key: "networks.status.enabling", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "正在关闭", state: .disabling, network: .tailscale, proxyMode: "rule",
                             key: "networks.status.disabling", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
            PresentationCase(name: "失败", state: .failed, network: .proxy, proxyMode: "rule",
                             key: "networks.status.failed", argument: nil,
                             icon: .neutral, toggle: .neutral, showsRate: false),
        ]
        var failures: [String] = []
        for c in cases {
            let p = NetworkPresentationRules.presentation(for: c.state, network: c.network, proxyMode: c.proxyMode)
            if p.statusKey != c.key || p.statusArgument != c.argument
                || p.iconColor != c.icon || p.toggleColor != c.toggle || p.showsRate != c.showsRate {
                failures.append("\(c.name): got key=\(p.statusKey) arg=\(String(describing: p.statusArgument)) icon=\(p.iconColor) toggle=\(p.toggleColor) rate=\(p.showsRate)")
            }
        }
        precondition(failures.isEmpty, "presentation table mismatches:\n" + failures.joined(separator: "\n"))
        print("PASS: network presentation table (\(cases.count) cases: text, icon color, toggle color, rate visibility)")

        // Shared switch state: pending switch overrides base only for the tapped network.
        let switchCases: [(String, NetworkVisualState, NetworkID, Bool, NetworkID?, Bool?, NetworkVisualState)] = [
            ("切换中-开启", .disabled, .proxy, false, .proxy, true, .enabling),
            ("切换中-关闭", .connected, .tailscale, true, .tailscale, false, .disabling),
            ("切换已开启-无 pendingValue 回退当前值", .disabled, .wireguard, true, .wireguard, nil, .enabling),
            ("切换已关闭-无 pendingValue 回退当前值", .connected, .wireguard, false, .wireguard, nil, .disabling),
            ("别的网络切换中-不覆盖自身", .connected, .proxy, true, .tailscale, false, .connected),
            ("无切换-保持基础状态", .vpnOff, .proxy, true, nil, nil, .vpnOff),
        ]
        var switchFailures: [String] = []
        for c in switchCases {
            let got = NetworkPresentationRules.switchState(
                base: c.1, id: c.2, isEnabled: c.3, pendingID: c.4, pendingValue: c.5)
            if got != c.6 { switchFailures.append("\(c.0): got \(got), want \(c.6)") }
        }
        precondition(switchFailures.isEmpty, "switch state mismatches:\n" + switchFailures.joined(separator: "\n"))
        print("PASS: shared switch state (\(switchCases.count) cases: enabling/disabling override, other network untouched, base preserved)")

        // WireGuard reuses the shared presentation table.
        let wgUnconfigured = NetworkPresentationRules.presentation(for: .unconfigured, network: .wireguard)
        let wgUnavailable = NetworkPresentationRules.presentation(for: .unavailable, network: .wireguard)
        let wgDisabled = NetworkPresentationRules.presentation(for: .disabled, network: .wireguard)
        precondition(wgUnconfigured.statusKey == "wg.page.statusNoNodes" && wgUnconfigured.iconColor == .neutral && !wgUnconfigured.showsRate)
        precondition(wgUnavailable.statusKey == "wg.page.statusUnavailable" && wgUnavailable.toggleColor == .neutral)
        precondition(wgDisabled.statusKey == "wg.page.statusOff")
        print("PASS: wireguard shared presentation (noNodes/unavailable/disabled)")

        // Shared rest route text rule: offline uses intended destination, online uses effective.
        precondition(NetworkPresentationRules.restRoute(effective: .direct, selected: .network(.proxy), isLive: false) == .network(.proxy))
        precondition(NetworkPresentationRules.restRoute(effective: .direct, selected: .network(.proxy), isLive: true) == .direct)
        precondition(NetworkPresentationRules.restLabelKey(isLive: false) == "networks.rest.afterConnect")
        precondition(NetworkPresentationRules.restLabelKey(isLive: true) == "home.rest.label")
        print("PASS: shared rest route presentation (offline intended / online effective)")
    }
}
