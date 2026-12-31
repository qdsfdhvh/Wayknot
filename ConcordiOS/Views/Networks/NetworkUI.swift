// 网络页共用界面组件：每个网络的名称、图标与浅深两色集中在一处；
// 组件只描述外观，不读写任何网络状态。
import SwiftUI
import UIKit

// MARK: - Registry (one entry per network / endpoint kind)

enum NetworkGlyphKind: Equatable {
    case proxy
    case tailscale
    case wireGuard
    case direct
    case reject
}

enum NetworkUI {
    struct Descriptor {
        /// Localization key (also the stable identifier for tests).
        let nameKey: String
        /// Light appearance colour (hex 0xRRGGBB).
        let light: UInt32
        /// Dark appearance colour (hex 0xRRGGBB).
        let dark: UInt32
        let glyph: NetworkGlyphKind

        func name() -> String { nameKey.l10n }
    }

    /// 加一个网络只需在这里加一项（同时给 NetworkID 加 case）。
    /// 颜色值见 docs/plan/peer-networks.md 约定 9。
    static let descriptors: [NetworkAttribution.Kind: Descriptor] = [
        .network(.tailscale): Descriptor(nameKey: "home.network.tailscale", light: 0x0A9D7E, dark: 0x00A888, glyph: .tailscale),
        .network(.wireguard): Descriptor(nameKey: "home.network.wireguard", light: 0x6A4CE2, dark: 0x9887EF, glyph: .wireGuard),
        .network(.proxy): Descriptor(nameKey: "home.network.proxy", light: 0xEC6236, dark: 0xEA6A45, glyph: .proxy),
        .direct: Descriptor(nameKey: "home.direct", light: 0xA3A7B0, dark: 0x6D717B, glyph: .direct),
        .reject: Descriptor(nameKey: "home.reject", light: 0xC42B2B, dark: 0xFF7A73, glyph: .reject),
    ]

    static func descriptor(for kind: NetworkAttribution.Kind) -> Descriptor {
        // 所有已知 kind 都在表里；缺项时退回代理外观，避免崩溃。
        descriptors[kind] ?? descriptors[.network(.proxy)]!
    }

    static func name(for kind: NetworkAttribution.Kind) -> String {
        descriptor(for: kind).name()
    }

    /// 按当前配色取网络色。
    static func color(for kind: NetworkAttribution.Kind, scheme: ColorScheme) -> Color {
        let d = descriptor(for: kind)
        return Self.color(hex: scheme == .dark ? d.dark : d.light)
    }

    /// 跟随系统浅深色的动态色，适合不读 @Environment 的地方。
    static func adaptiveColor(for kind: NetworkAttribution.Kind) -> Color {
        let d = descriptor(for: kind)
        let ui = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? Self.uiColor(hex: d.dark)
                : Self.uiColor(hex: d.light)
        }
        return Color(uiColor: ui)
    }

    /// 统一的中性表面色（未启用的图标底、标签底、输入框底、分段控件轨道、「+」按钮等）。
    /// 深色下与卡片同属蓝灰表面色系，避免偏棕灰。
    static let controlFill: Color = {
        let ui = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.145, green: 0.172, blue: 0.224, alpha: 1)
                : UIColor(red: 0.933, green: 0.937, blue: 0.953, alpha: 1)
        }
        return Color(uiColor: ui)
    }()

    /// 已打开但未连接 / 待命时的中性深色开关轨道。
    static let toggleIdleTrack: Color = {
        let ui = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.48, green: 0.49, blue: 0.53, alpha: 1)
                : UIColor(red: 0.36, green: 0.37, blue: 0.41, alpha: 1)
        }
        return Color(uiColor: ui)
    }()

    /// 未连接 / 过渡状态下的灰色线路。
    static let inactiveRail: Color = {
        let ui = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.45, green: 0.46, blue: 0.50, alpha: 1)
                : UIColor(red: 0.62, green: 0.64, blue: 0.68, alpha: 1)
        }
        return Color(uiColor: ui)
    }()

    /// 卡片里的细分隔线。
    static let hairline: Color = Color(.separator).opacity(0.35)

    static func color(hex: UInt32) -> Color {
        Color(uiColor: uiColor(hex: hex))
    }

    private static func uiColor(hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}

// MARK: - Shared rest wording & address token protection

enum NetworkRestText {
    static func route(effective: RestRoute, selected: RestRoute, isLive: Bool) -> RestRoute {
        NetworkPresentationRules.restRoute(effective: effective, selected: selected, isLive: isLive)
    }

    static func destination(effective: RestRoute, selected: RestRoute, restNode: String?) -> String {
        let route = route(effective: effective, selected: selected, isLive: false)
        switch route {
        case .direct:
            return NetworkUI.name(for: .direct)
        case .network(.wireguard):
            let node = restNode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let base = NetworkUI.name(for: .network(.wireguard))
            return node.isEmpty ? base : "\(base) · \(node)"
        case .network(let id):
            return NetworkUI.name(for: .network(id))
        }
    }

    /// 首页行内显示：已连接显示目的地，未连接显示「连接后走 X」。
    static func destinationText(effective: RestRoute, selected: RestRoute, isLive: Bool, restNode: String?) -> String {
        let dest = destination(effective: effective, selected: selected, restNode: restNode)
        let route = NetworkPresentationRules.restRoute(effective: effective, selected: selected, isLive: isLive)
        if !isLive {
            return String(format: NetworkPresentationRules.restLabelKey(isLive: false).l10n, dest)
        }
        return destForLive(route, dest: dest, restNode: restNode)
    }

    /// WireGuard 页说明：已连接「其余流量走 X」，未连接「连接后走 X」。
    static func detailText(effective: RestRoute, selected: RestRoute, isLive: Bool, restNode: String?) -> String {
        let dest = destination(effective: effective, selected: selected, restNode: restNode)
        let key = NetworkPresentationRules.restLabelKey(isLive: isLive)
        if isLive {
            return "\(key.l10n) \(confirmDest(dest))"
        }
        return String(format: key.l10n, dest)
    }

    private static func destForLive(_ route: RestRoute, dest: String, restNode: String?) -> String {
        dest
    }

    private static func confirmDest(_ dest: String) -> String { dest }
}

enum NetworkText {
    /// 在 IP / CIDR / IPv6 令牌内部插入 word joiner，避免最大字号下从「/」或「.」处断成两行。
    static func protectAddresses(_ text: String) -> String {
        let joiners = "\u{2060}"
        var out = ""
        var token = ""
        func isAddressChar(_ c: Character) -> Bool {
            c.isHexDigit || c == "." || c == "/" || c == ":" || c == "%"
        }
        func flush() {
            guard !token.isEmpty else { return }
            let hasNumber = token.contains(where: { $0.isNumber })
            let hasPunct = token.contains(where: { $0 == "." || $0 == "/" || $0 == ":" })
            if hasNumber && hasPunct && token.count > 1 {
                out += token.map(String.init).joined(separator: joiners)
            } else {
                out += token
            }
            token = ""
        }
        for ch in text {
            if isAddressChar(ch) { token.append(ch) } else { flush(); out.append(ch) }
        }
        flush()
        return out
    }
}

// MARK: - Glyphs（SwiftUI Shape 绘制，不用商标图形）

/// 代理：一点分出多点。
struct ProxyGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.move(to: CGPoint(x: 5 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 18 * s, y: 12 * s))
        p.move(to: CGPoint(x: 5 * s, y: 12 * s))
        p.addCurve(to: CGPoint(x: 18 * s, y: 5 * s),
                   control1: CGPoint(x: 12 * s, y: 12 * s),
                   control2: CGPoint(x: 10 * s, y: 5 * s))
        p.move(to: CGPoint(x: 5 * s, y: 12 * s))
        p.addCurve(to: CGPoint(x: 18 * s, y: 19 * s),
                   control1: CGPoint(x: 12 * s, y: 12 * s),
                   control2: CGPoint(x: 10 * s, y: 19 * s))
        return p
    }
}

/// Tailscale：点阵（外圈淡、中间十字亮）。
struct TailscaleGlyphShape: Shape {
    var dimmed: Bool

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let points: [(CGFloat, CGFloat)] = dimmed
            ? [(5, 5), (12, 5), (19, 5), (5, 19), (19, 19)]
            : [(5, 12), (12, 12), (19, 12), (12, 19)]
        var p = Path()
        let r: CGFloat = 2.5 * s
        for (x, y) in points {
            p.addEllipse(in: CGRect(x: x * s - r, y: y * s - r, width: r * 2, height: r * 2))
        }
        return p
    }
}

/// WireGuard：两点一线。
struct WireGuardGlyphLineShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.move(to: CGPoint(x: 8.7 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 15.3 * s, y: 12 * s))
        return p
    }
}

/// 直连：箭头。
struct DirectGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.move(to: CGPoint(x: 4 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 19 * s, y: 12 * s))
        p.move(to: CGPoint(x: 13.5 * s, y: 6.5 * s))
        p.addLine(to: CGPoint(x: 19 * s, y: 12 * s))
        p.addLine(to: CGPoint(x: 13.5 * s, y: 17.5 * s))
        return p
    }
}

/// 拦截：圆圈加斜杠。
struct RejectGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var p = Path()
        p.addEllipse(in: CGRect(x: 4.5 * s, y: 4.5 * s, width: 15 * s, height: 15 * s))
        p.move(to: CGPoint(x: 7.8 * s, y: 7.8 * s))
        p.addLine(to: CGPoint(x: 16.2 * s, y: 16.2 * s))
        return p
    }
}

/// 绘制某个网络/去向的图标；尺寸由调用方给（默认 20pt）。
struct NetworkGlyph: View {
    let kind: NetworkGlyphKind

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let line = max(1.2, size * 2 / 24)
            Group {
                switch kind {
                case .proxy:
                    ProxyGlyphShape()
                        .stroke(style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                    dot(4.5, 12, 2.8, size: size)
                    dot(19, 5, 2.2, size: size)
                    dot(19, 12, 2.2, size: size)
                    dot(19, 19, 2.2, size: size)
                case .tailscale:
                    TailscaleGlyphShape(dimmed: true)
                        .fill()
                        .opacity(0.42)
                    TailscaleGlyphShape(dimmed: false)
                        .fill()
                case .wireGuard:
                    WireGuardGlyphLineShape()
                        .stroke(style: StrokeStyle(lineWidth: line, lineCap: .round))
                    dot(5.5, 12, 3.2, size: size)
                    dot(18.5, 12, 3.2, size: size)
                case .direct:
                    DirectGlyphShape()
                        .stroke(style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                case .reject:
                    RejectGlyphShape()
                        .stroke(style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(width: size, height: size)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, size: CGFloat) -> some View {
        Circle()
            .frame(width: r * 2 * size / 24, height: r * 2 * size / 24)
            .position(x: x * size / 24, y: y * size / 24)
    }
}

// MARK: - Icon tile

struct NetworkIconTile: View {
    enum Size {
        case regular
        case large

        var side: CGFloat {
            switch self {
            case .regular: return 30
            case .large: return 42
            }
        }

        var radius: CGFloat {
            switch self {
            case .regular: return 9
            case .large: return 14
            }
        }

        var glyph: CGFloat {
            switch self {
            case .regular: return 19
            case .large: return 26
            }
        }
    }

    let kind: NetworkAttribution.Kind
    var size: Size = .regular
    /// false = 未启用：中性底 + 中性图标，不靠颜色单独区分。
    var isEnabled: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let glyphKind = NetworkUI.descriptor(for: kind).glyph
        RoundedRectangle(cornerRadius: size.radius, style: .continuous)
            .fill(isEnabled ? NetworkUI.color(for: kind, scheme: colorScheme) : NetworkUI.controlFill)
            .frame(width: size.side, height: size.side)
            .overlay {
                NetworkGlyph(kind: glyphKind)
                    .foregroundStyle(isEnabled ? Color.white : Color.secondary)
                    .frame(width: size.glyph, height: size.glyph)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Network tinted switch

/// 网络开关：沿用 iOS 原生开关（原生支持 tint 与 VoiceOver）。
/// 颜色只表示流量正在走这个网络：只有已连接且该网络正在承接流量时
/// 打开态才用网络色；未连接 / 待命时用中性深色。转圈时用系统
/// ProgressView（减弱动态效果下仍是系统转圈）。
struct NetworkToggle: View {
    let kind: NetworkAttribution.Kind
    @Binding var isOn: Bool
    var isEnabled: Bool = true
    /// false = 中性色（流量没有走这个网络 / 未登录 / 车辆未连接等）；
    /// 开关位置仍反映用户的设置，颜色只表示流量是否正在走这里。
    var usesNetworkColor: Bool = true
    /// 该网络此刻是否正在承接流量（已连接且生效）。
    var isLive: Bool = true
    /// 正在应用切换：显示系统转圈，替代开关。
    var showsProgress: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if showsProgress {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color(.secondaryLabel))
                    .frame(width: 51, height: 44)
                    .accessibilityElement()
                    .accessibilityLabel(Text(NetworkUI.name(for: kind)))
                    .accessibilityValue(Text("home.network.applying".l10n))
            } else {
                Toggle(isOn: $isOn) {
                    Text(NetworkUI.name(for: kind))
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(usesNetworkColor && isLive ? NetworkUI.color(for: kind, scheme: colorScheme) : NetworkUI.toggleIdleTrack)
                .disabled(!isEnabled)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel(Text(NetworkUI.name(for: kind)))
                .accessibilityValue(Text(isOn ? "home.state.on".l10n : "home.state.off".l10n))
            }
        }
        .frame(minWidth: 44, minHeight: 44)
    }
}

// MARK: - Claim chip

/// 网段/设备标签。`isEmphasized` 表示「其余流量」这类归属标签。
struct NetworkClaimChip: View {
    let text: String
    var kind: NetworkAttribution.Kind? = nil
    var isEmphasized: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .combine)
    }

    private var foreground: Color {
        guard isEmphasized, kind != nil else { return Color(.label) }
        return colorScheme == .dark ? Color.black.opacity(0.85) : Color.white
    }

    private var background: Color {
        if isEmphasized, let kind {
            return NetworkUI.color(for: kind, scheme: colorScheme)
        }
        return NetworkUI.controlFill
    }
}

// MARK: - Section header

struct NetworkSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

extension NetworkSectionHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

// MARK: - Row with chevron

struct NetworkNavRowContent: View {
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var kind: NetworkAttribution.Kind? = nil
    var showsChevron: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            if let kind {
                NetworkIconTile(kind: kind)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let value, !value.isEmpty {
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if showsChevron {
                UpstreamChevron()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct NetworkNavRow: View {
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var kind: NetworkAttribution.Kind? = nil
    var showsChevron: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            NetworkNavRowContent(
                title: title, subtitle: subtitle, value: value,
                kind: kind, showsChevron: showsChevron)
        }
        .buttonStyle(UpstreamInkButtonStyle())
    }
}

// MARK: - Previews

#if DEBUG
private enum NetworkPreviewData {
    static let kinds: [NetworkAttribution.Kind] = [
        .network(.tailscale), .network(.wireguard), .network(.proxy), .direct, .reject,
    ]
}

private struct NetworkTogglePreviewHost: View {
    @State private var on = true

    var body: some View {
        HStack {
            NetworkToggle(kind: .network(.proxy), isOn: $on)
            NetworkToggle(kind: .network(.tailscale), isOn: .constant(false))
            NetworkToggle(kind: .network(.wireguard), isOn: .constant(true))
        }
    }
}

// 每个组件的独立预览入口（PreviewProvider 等价于 #Preview）。
struct NetworkGlyph_Previews: PreviewProvider {
    static var previews: some View {
        HStack(spacing: 16) {
            ForEach(Array(NetworkPreviewData.kinds.enumerated()), id: \.offset) { _, kind in
                NetworkGlyph(kind: NetworkUI.descriptor(for: kind).glyph)
                    .foregroundStyle(NetworkUI.adaptiveColor(for: kind))
                    .frame(width: 30, height: 30)
            }
        }
        .padding()
        .background(ConcordTheme.cardBackground)
    }
}

struct NetworkIconTile_Previews: PreviewProvider {
    static var previews: some View {
        HStack(spacing: 12) {
            ForEach(Array(NetworkPreviewData.kinds.enumerated()), id: \.offset) { _, kind in
                VStack(spacing: 8) {
                    NetworkIconTile(kind: kind)
                    NetworkIconTile(kind: kind, size: .large)
                    NetworkIconTile(kind: kind, isEnabled: false)
                }
            }
        }
        .padding()
        .background(ConcordTheme.cardBackground)
    }
}

struct NetworkToggle_Previews: PreviewProvider {
    static var previews: some View {
        NetworkTogglePreviewHost()
            .padding()
            .background(ConcordTheme.cardBackground)
    }
}

struct NetworkClaimChip_Previews: PreviewProvider {
    static var previews: some View {
        HStack(spacing: 8) {
            NetworkClaimChip(text: "192.168.50.0/24")
            NetworkClaimChip(text: "其余流量", kind: .network(.tailscale), isEmphasized: true)
            NetworkClaimChip(text: "直连", kind: .direct)
        }
        .padding()
        .background(ConcordTheme.cardBackground)
    }
}

struct NetworkSectionHeader_Previews: PreviewProvider {
    static var previews: some View {
        NetworkSectionHeader("预览") {
            Text("按钮").font(.footnote)
        }
        .padding()
        .background(ConcordTheme.pageBackground)
    }
}

struct NetworkNavRow_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 0) {
            NetworkNavRow(title: "Tailscale", subtitle: "5 台设备和 192.168.50.0/24", value: "已连接", kind: .network(.tailscale)) {}
            Divider()
            NetworkNavRow(title: "WireGuard", value: "家里", kind: .network(.wireguard)) {}
            Divider()
            NetworkNavRow(title: "直连", value: "—", kind: .direct) {}
        }
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding()
    }
}
#endif
