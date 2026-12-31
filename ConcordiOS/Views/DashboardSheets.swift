import SwiftUI
import UIKit

// MARK: - Dashboard bottom sheets (v0.2.56, MuYu iOS build)
//
// Every dashboard card opens a bottom sheet in the MuYu build:
// a drawer sliding up from the bottom with a drag handle on top,
// an ✕ close button top-left, a centred title, and action buttons
// top-right (one action: its own circle; two actions: one pill).
// DashboardBottomSheet is that chrome;
// the sheets below are the card details. Every number in them
// comes from a real source (core APIs / existing stores) — see
// each sheet's notes. Nothing here invents data.
//
// Sheets that are full pages with search/toolbars (DNS queries,
// Connections) keep their NavigationStack — their content needs
// a navigation bar — and get the drag handle + leading ✕ instead
// (wired in DashboardView).

// MARK: - Shared formatting

/// MuYu `traffic.show`: one decimal, no space ("1.1GB",
/// "713.5MB"). ConcordBytes.split already trims a ".0", so
/// number + unit is exactly MuYu's form.
func dashboardBytesNoSpace(_ value: Int64) -> String {
    let split = ConcordBytes.split(value)
    return split.number + split.unit
}

/// Rule counts the way MuYu shows them ("7.09K 条规则",
/// "759 条规则"): below 1000 plain, at/above two decimals
/// trimmed ("7.09K", "1.5K", never "7.10K").
func dashboardCompactCount(_ value: UInt64) -> String {
    if value < 1000 { return "\(value)" }
    let thousands = Double(value) / 1000
    var text = String(format: "%.2f", thousands)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text + "K"
}

/// MuYu trafficStatisticsUptimeText: "18 小时 56 分钟",
/// "18 小时" when the minutes are zero, "56 分钟" below one
/// hour, "0 分钟" at zero.
func formatCumulativeUptime(seconds: Int64) -> String {
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = LocalizationManager.shared.locale
    let formatter = DateComponentsFormatter()
    formatter.calendar = calendar
    formatter.allowedUnits = hours > 0 ? [.hour, .minute] : [.minute]
    formatter.unitsStyle = .short
    formatter.zeroFormattingBehavior = .dropAll
    return formatter.string(from: DateComponents(hour: Int(hours), minute: Int(minutes)))
        ?? "\(minutes)"
}

/// Flag emoji for a 2-letter country code ("HK" -> 🇭🇰).
/// Returns nil for anything that is not exactly two ASCII
/// letters, so a region like "" or "EU" never renders a
/// misleading flag.
func flagEmoji(countryCode: String?) -> String? {
    guard let code = countryCode?.uppercased(), code.count == 2,
          code.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else { return nil }
    let base: UInt32 = 0x1F1E6
    let scalars = code.unicodeScalars.compactMap { Unicode.Scalar(base + $0.value - 65) }
    guard scalars.count == 2 else { return nil }
    return String(String.UnicodeScalarView(scalars))
}

/// Display name for a probe-service registry name
/// ("chatgpt" -> "ChatGPT", "disney-plus" -> "Disney+").
/// Only the fixed registry names are mapped; anything else
/// shows capitalised as-is, never invented.
func serviceDisplayName(_ name: String) -> String {
    switch name.lowercased() {
    case "google": return "Google"
    case "github": return "GitHub"
    case "youtube": return "YouTube"
    case "chatgpt": return "ChatGPT"
    case "claude": return "Claude"
    case "gemini": return "Gemini"
    case "netflix": return "Netflix"
    case "disney-plus": return "Disney+"
    case "prime-video": return "Prime Video"
    case "spotify": return "Spotify"
    case "tiktok": return "TikTok"
    case "discord": return "Discord"
    case "bilibili": return "Bilibili"
    default: return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// Service probe status label (core contract, upstream
/// crates/engine/src/probe/services.rs) and colour. Mirrors
/// DashboardView's serviceStatusLabel/serviceStatusColor —
/// duplicated here because those are instance methods on
/// DashboardView and this file's sheets cannot call them.
func dashboardServiceStatusLabel(_ status: String) -> String {
    switch status {
    case "available": return "home.service.available".l10n
    case "unavailable": return "home.service.unavailable".l10n
    case "restricted": return "home.service.restricted".l10n
    case "disallowed-isp": return "home.service.disallowedIsp".l10n
    case "blocked": return "home.service.blocked".l10n
    case "unsupported-region": return "home.service.unsupportedRegion".l10n
    case "originals-only": return "home.service.originalsOnly".l10n
    case "coming-soon": return "home.service.comingSoon".l10n
    case "timeout": return "home.service.timeout".l10n
    case "failed": return "home.service.failed".l10n
    case "": return "home.service.unknown".l10n
    default: return status
    }
}

func dashboardServiceStatusColor(_ status: String) -> Color {
    switch status {
    case "available": return .green
    case "blocked", "failed", "timeout", "unavailable": return .red
    default: return .orange
    }
}

// MARK: - Rings

/// Solid proxy-share ring (MuYu ProxyRatioRing, dashboard card):
/// 64pt, 6pt stroke, round caps, arc starts at the top and runs
/// clockwise; the track is the soft fill. Built from Circle trim
/// + rotation — iOS 17-safe, no iOS 26 glass.
struct ProxyRatioRing: View {
    let ratio: Double
    var size: CGFloat = 64
    var strokeWidth: CGFloat = 6

    var body: some View {
        ZStack {
            Circle()
                .stroke(ConcordTheme.softFill, lineWidth: strokeWidth)
            Circle()
                .trim(from: 0, to: CGFloat(min(max(ratio, 0), 1)))
                .stroke(ConcordTheme.accent, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int((min(max(ratio, 0), 1) * 100).rounded()))%")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(width: size, height: size)
    }
}

/// Dashed proxy gauge (MuYu TrafficGaugeTicks, traffic sheet):
/// 30 ticks around a 96pt circle, stroke 3.5, round caps; the
/// first (1 - ratio) * 30 ticks from the top, clockwise, are the
/// direct colour (accent 45% over the card), the rest proxy
/// (accent). The centre shows the proxy percent + "dashboard.traffic.proxy".l10n.
struct ProxyGaugeTicks: View {
    let ratio: Double
    var size: CGFloat = 96

    private var tickCount: Int { 30 }

    var body: some View {
        ZStack {
            ForEach(0..<tickCount, id: \.self) { index in
                let directTicks = Int(((1 - min(max(ratio, 0), 1)) * Double(tickCount)).rounded())
                let isDirect = index < directTicks
                Capsule()
                    .fill(isDirect ? ConcordTheme.accent.opacity(0.45) : ConcordTheme.accent)
                    .frame(width: 3.5, height: 9)
                    .offset(y: -(size / 2 - 2 - 4.5))
                    .rotationEffect(.degrees(Double(index) * 360 / Double(tickCount)))
            }
            VStack(spacing: 0) {
                Text("\(Int((min(max(ratio, 0), 1) * 100).rounded()))%")
                    .font(.system(size: 20, weight: .bold))
                Text("dashboard.traffic.proxy".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Sheet chrome

/// One action pill for the sheet header (MuYu's top-right
/// capsule holding the refresh, bolt/sliders or
/// trash/refresh buttons).
struct SheetActionsPill<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(ConcordTheme.cardBackground, in: Capsule())
    }
}

private struct SheetActionButton: View {
    let systemImage: String
    let label: String
    let disabled: Bool
    /// v0.2.128 item 10a (upstream _CheckAllButton): while a probe
    /// runs the button shows a spinner instead of its glyph, but
    /// stays tappable — it is never disabled for loading. A spinner
    /// that cannot be tapped reads as broken; a disabled button
    /// that does nothing reads as broken too.
    let loading: Bool
    let action: () -> Void

    /// Explicit init: the synthesized memberwise init does NOT
    /// carry the defaulted `loading` (CI: "extra arguments at
    /// positions #4, #5"), so the signature is spelled out here
    /// with `loading` defaulting to false for the existing call
    /// sites that do not pass it.
    init(systemImage: String, label: String, disabled: Bool, loading: Bool = false, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.label = label
        self.disabled = disabled
        self.loading = loading
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            if loading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(.label))
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
        }
        // v0.2.218 (P3): upstream's sheet top-bar action is an
        // IconButton (state-layer tint), not Ink.
        .buttonStyle(UpstreamTintButtonStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityLabel(label)
    }
}

/// The MuYu bottom-sheet chrome: drag handle, ✕ top-left,
/// centred title, actions top-right. Content fills the rest
/// of the sheet (scrollable content scrolls inside it).
/// Present with .presentationDragIndicator(.hidden) (the
/// handle here replaces the system one) and
/// .presentationBackground(Color(.systemGroupedBackground)).
struct DashboardBottomSheet<Content: View, Actions: View>: View {
    let title: String
    /// v0.2.68: one action renders as its own independent 36pt
    /// circle (same style as the ✕); two actions render in the
    /// shared SheetActionsPill capsule (call sites wrap them).
    let singleAction: Bool
    let actions: Actions
    let content: Content
    /// v0.2.124: explicit close for sheets rendered as a custom
    /// overlay (no system presentation, so @Environment(\.dismiss)
    /// is a no-op there). Nil keeps the old dismiss() path for
    /// every system-sheet call site.
    let onClose: (() -> Void)?
    /// v0.2.124: drag callbacks for the overlay sheets (drag the
    /// header to grow / dismiss, mirroring the overlay sheets in
    /// ContentView). Nil
    /// means no gesture is attached at all — system sheets are
    /// untouched. The gesture lives on the header only (never on
    /// the scrollable content — v0.2.114: a gesture on the
    /// container captures vertical drags and the list never
    /// scrolls). Velocity is 0: DragGesture.Value exposes no
    /// public velocity; the overlay relies on the translation
    /// branches, same as DnsQueriesView's header.
    let onDragChanged: ((CGFloat) -> Void)?
    let onDragEnded: ((CGFloat, CGFloat) -> Void)?

    @Environment(\.dismiss) private var dismiss

    init(title: String, singleAction: Bool = false, onClose: (() -> Void)? = nil, onDragChanged: ((CGFloat) -> Void)? = nil, onDragEnded: ((CGFloat, CGFloat) -> Void)? = nil, @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) {
        self.title = title
        self.singleAction = singleAction
        self.actions = actions()
        self.content = content()
        self.onClose = onClose
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
    }

    init(title: String, onClose: (() -> Void)? = nil, onDragChanged: ((CGFloat) -> Void)? = nil, onDragEnded: ((CGFloat, CGFloat) -> Void)? = nil, @ViewBuilder content: () -> Content) where Actions == EmptyView {
        self.title = title
        self.singleAction = false
        self.actions = EmptyView()
        self.content = content()
        self.onClose = onClose
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// Handle + title row. The drag gesture (overlay sheets only)
    /// attaches here; a tap (<10pt movement) still reaches the ✕
    /// / action buttons because the gesture's minimumDistance is
    /// 10pt.
    private var header: some View {
        Group {
            if onDragChanged != nil {
                headerContent
                    .gesture(
                        DragGesture(minimumDistance: 10)
                            .onChanged { onDragChanged?($0.translation.height) }
                            .onEnded { onDragEnded?($0.translation.height, 0) }
                    )
            } else {
                headerContent
            }
        }
    }

    private var headerContent: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color(.systemGray3))
                .frame(width: 36, height: 5)
                .padding(.top, 10)
            ZStack {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                HStack {
                    Button { if let onClose { onClose() } else { dismiss() } } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(.label))
                            .frame(width: 36, height: 36)
                            .background(ConcordTheme.cardBackground, in: Circle())
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                    .accessibilityLabel("common.close".l10n)
                    Spacer()
                    if singleAction {
                        actions
                            .frame(width: 36, height: 36)
                            .background(ConcordTheme.cardBackground, in: Circle())
                    } else {
                        actions
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
    }
}

// MARK: - Outbound IP sheet (status card)
//
// MuYu key_3: "出站 IP" — note "依赖第三方api，仅供参考",
// then a "基础信息" card (IP 地址， 等级， …). The IP comes
// ONLY from the core's egress probe (displayIp, v0.2.115 —
// the direct HTTP IP chain is gone); the ip-api.com lookup
// (DashboardView.fetchIPInfo) only enriches that IP's geo/org
// for the level/type rows (hosting -> 机房， silence ->
// residential, inferred).
// The IP row opens the full IP-quality page (MuYu taps the
// IP line for the same page); v0.2.68 removed the in-sheet
// "查看完整 IP 质量" button (the video's sheet has none), and
// v0.2.85 removed the dashboard's dead IP-quality sheet
// presentation (its trigger was deleted in v0.2.68 and nothing
// ever set it) — the IP-quality page itself stays reachable
// from Settings. The refresh button re-runs the probe plus the
// enrichment lookup. hideIp masks the address like the card does.

// MARK: - Service status sheet (services card)
//
// MuYu key_7: "dashboard.card.services".l10n — one row per service: brand tile
// with a status dot, name, flag + egress IP, latency right.
// Top-right: bolt (test all) + sliders (manage services).
// The egress IP is probed per exit node (probe.outboundIp
// through the service's first chain, MuYu's per-node
// outboundIpProbeProvider); while a probe is pending the row
// shows the node name, and when it fails the node name stays
// (never a made-up IP). The flag is the service's region
// code. Row tap re-checks that one service.

struct ServiceStatusSheet: View {
    @EnvironmentObject private var trafficStore: TrafficStore
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var client: ConcordClient

    /// v0.2.124: explicit close + header-drag callbacks for the
    /// custom-overlay presentation (ContentView root — the system
    /// .sheet path froze, see the overlay note). Nil = the old
    /// system-sheet presentation (dismiss() + no drag gesture).
    /// NOTE: no `= nil` defaults here — a `let` with a default is
    /// already initialized and cannot be assigned again in init
    /// (CI: "immutable value may only be initialized once"); the
    /// defaults live on the explicit init's parameters below.
    let onClose: (() -> Void)?
    let onDragChanged: ((CGFloat) -> Void)?
    let onDragEnded: ((CGFloat, CGFloat) -> Void)?

    @State private var nodeIPs: [String: String] = [:]
    @State private var nodeIPPending: Set<String> = []
    @State private var showManage = false
    /// IP-quality sheet target (v0.2.139, upstream
    /// service_status.dart:498): tapping a service row's
    /// address line opens the per-IP quality sheet — only when
    /// the line is a real IP.
    @State private var ipQualitySelection: IpQualitySheetTarget?

    /// v0.2.124 (services=0): the proxy a services probe runs
    /// through. Every probe call site used to gate on
    /// selectedOutbound != nil, and this user never picked a node
    /// (出站=无), so no probe ever ran and services stayed empty
    /// forever — the card's "?" pills and the empty sheet. DIRECT
    /// is the core's own default probe proxy (upstream
    /// probe/testing.rs: None => "DIRECT"), i.e. the route the
    /// user's traffic actually takes with nothing selected. Once
    /// the user picks a node, ServiceProbeStore.outboundChanged
    /// re-probes through it, replacing these results.
    private var probeProxy: String {
        proxyStore.selectedOutbound ?? "DIRECT"
    }

    /// v0.2.124 diagnostic: body-evaluation counter. If the
    /// overlay still freezes, the ring buffer settles whether the
    /// SwiftUI body is re-evaluating in a loop (count explodes to
    /// 1024 within a second) or the body is quiet (count stays
    /// ~1-3 while the main thread spins, so the spin is in UIKit
    /// layout, not the body). A static counter — NOT @State /
    /// @Published — so counting itself can never trigger a
    /// re-render; logged only at powers of two, capped at 1024.
    private static var bodyEvaluations = 0

    private static func noteBodyEvaluation() {
        bodyEvaluations += 1
        let n = bodyEvaluations
        if n <= 1024, n & (n - 1) == 0 {
            ServiceSheetDiagnostics.record("ServiceStatusSheet body 已评估 \(n) 次")
        }
    }

    /// v0.2.124: explicit initializer. The memberwise initializer
    /// is not usable here — the @EnvironmentObject / @State
    /// properties leave the struct with only a zero-argument
    /// init (CI: "argument passed to call that takes no
    /// arguments" at the overlay's ServiceStatusSheet(onClose:)
    /// call), so the overlay parameters get their own init.
    /// The environment objects and @State keep their defaults.
    init(onClose: (() -> Void)? = nil, onDragChanged: ((CGFloat) -> Void)? = nil, onDragEnded: ((CGFloat, CGFloat) -> Void)? = nil) {
        self.onClose = onClose
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
    }

    var body: some View {
        Self.noteBodyEvaluation()
        return DashboardBottomSheet(
            title: "dashboard.card.services".l10n,
            onClose: onClose,
            onDragChanged: onDragChanged,
            onDragEnded: onDragEnded,
            actions: {
                SheetActionsPill {
                    // v0.2.128 item 10a (upstream _CheckAllButton):
                    // the bolt is NEVER disabled — it shows a spinner
                    // while a sweep runs and stays tappable, so the
                    // user can always re-run the probe. A tap during
                    // a sweep is a no-op inside probeServices (its
                    // isProbingServices guard), but the spinner shows
                    // a probe is already in flight; a tap when idle
                    // starts a fresh sweep at once.
                    SheetActionButton(systemImage: "bolt.fill", label: "home.services.checkAll".l10n, disabled: false, loading: trafficStore.isProbingServices) {
                        Task { await recheckAll() }
                    }
                    SheetActionButton(systemImage: "slider.horizontal.3", label: "home.services.manage".l10n, disabled: false) {
                        showManage = true
                    }
                }
            }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if trafficStore.services.isEmpty {
                        Text("home.services.emptyNote".l10n)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(16)
                    } else {
                        // v0.2.128 item 10c (upstream _ServiceRow /
                        // SliverPrismList): each row is its own
                        // rounded card (cardBackground, radius 16 —
                        // the DNS sheet's row radius), not a flat
                        // list row with a divider. The dividers are
                        // gone; the 8pt gaps between cards are the
                        // separation.
                        VStack(spacing: 8) {
                            ForEach(trafficStore.services) { service in
                                serviceRow(service)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    if trafficStore.servicesHeld {
                        Text("home.services.heldNote".l10n)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(16)
                    }
                    if let error = trafficStore.servicesError {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }
                    Text("home.services.ipNote".l10n)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(16)
                }
                .padding(.bottom, 20)
            }
        }
        // v0.2.123 diagnostic (服务状态 freeze 2026-11-26 08:08):
        // phase 3 — the sheet content actually appeared. On 124
        // the sheet is a custom overlay (no system .sheet), so
        // this line now means the overlay mounted and its body
        // evaluated; if a freeze still shows the tap + target
        // lines but not this one, the main thread died mounting
        // the overlay; if this line is present, the freeze is
        // inside the sheet (probeNodeIPs lines below say where,
        // and the body-evaluation counter says whether the body
        // itself is looping). Logging only.
        .onAppear { ServiceSheetDiagnostics.record("服务状态 sheet 已出现") }
        .task { await probeNodeIPs(source: "打开时") }
        // v0.2.181 (D3): per-store publish counters — which store
        // is publishing how often (the 179 log's 1024 body
        // evaluations in 11 s had no named publisher). Counts
        // only; the export's "发布风暴诊断" section shows them,
        // and a ≥50/s burst is logged once to the service-sheet
        // diagnostics. The counters touch no @Published state,
        // so counting can never re-render the sheet itself.
        .onReceive(trafficStore.objectWillChange) { _ in PublishStormDiagnostics.notePublish(store: "trafficStore") }
        .onReceive(proxyStore.objectWillChange) { _ in PublishStormDiagnostics.notePublish(store: "proxyStore") }
        .onReceive(client.objectWillChange) { _ in PublishStormDiagnostics.notePublish(store: "client") }
        .sheet(isPresented: $showManage) {
            ServiceManageSheet()
                .presentationDetents([.fraction(0.5625), .fraction(0.9)])
                .presentationDragIndicator(.visible)
                .presentationBackground(ConcordTheme.pageBackground)
                .presentationCornerRadius(28)
        }
        .sheet(item: $ipQualitySelection) { target in
            IPQualityView(ip: target.ip)
                .presentationDetents([.fraction(0.5625), .fraction(0.9)])
                .presentationDragIndicator(.visible)
                .presentationBackground(ConcordTheme.pageBackground)
                .presentationCornerRadius(28)
        }
    }

    private func serviceRow(_ service: ConcordServiceItem) -> some View {
        // v0.2.218 (P3): the row is a Button with the row-radius
        // Ink (16) — the onTapGesture gave zero press feedback.
        // The inner IP Button keeps its own tap (the inner
        // control wins), so tapping the IP opens the quality
        // sheet while tapping the row elsewhere re-checks.
        Button {
            guard !trafficStore.isProbingServices else { return }
            Task { await recheckOne(service) }
        } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    PackTileImage(
                        name: service.name,
                        fallback: serviceTileText(service.name),
                        fontSize: service.name.lowercased() == "github" ? 13 : 20
                    )
                    .foregroundStyle(Color(.label))
                    // v0.2.158 (upstream service_status.dart:766,545-590):
                    // tile 40pt, glyph 56% of the tile (~22pt) — the
                    // 9pt inset keeps the brand mark off the tile
                    // edges, as upstream's _ServiceBadge does.
                    .padding(9)
                    .frame(width: 40, height: 40)
                    .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.05), radius: 4, x: 0, y: 1)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    Circle()
                        .fill(dashboardServiceStatusColor(service.status))
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                        .offset(x: 2, y: 2)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(serviceDisplayName(service.name))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if let flag = flagEmoji(countryCode: service.region) {
                            Text(flag)
                        }
                        // v0.2.139 (Q-D3/Q-M5, upstream
                        // service_status.dart:498): the address line
                        // is tappable only when it is a real IP —
                        // tapping it opens the per-IP quality sheet
                        // for that IP. The node-name fallback and
                        // the "—" are plain text (not tappable, like
                        // upstream). Per the v0.2.128 lesson, a
                        // Button inside the row's tap area does NOT
                        // trigger the row's action — only its own.
                        // v0.2.218 (P3): the IP tap has no press
                        // visual (plain style) — upstream's touch
                        // shows nothing either.
                        if let ip = serviceIp(for: service) {
                            Button {
                                ipQualitySelection = IpQualitySheetTarget(ip: ip)
                            } label: {
                                Text(ip)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(nodeLine(for: service))
                                .lineLimit(1)
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(trailingText(for: service))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(trailingColor(for: service))
                    .multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 16)
            // v0.2.158 (upstream service_status.dart:766): row 64pt =
            // 40pt tile + 2x12pt — was 68pt (48 + 2x10).
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 16))
        // v0.2.128 item 10c: the row itself is a rounded card
        // (cardBackground — pure white under default blue, ~5%
        // accent tint under a non-default theme; radius 16,
        // the DNS sheet's row radius).
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16))
        // Row tap re-checks that one service — a tap during a
        // sweep is a no-op inside the action instead of a
        // disabled row (upstream's row is never disabled either).
    }

    private func serviceTileText(_ name: String) -> String {
        if name.lowercased() == "github" { return "GH" }
        return String(name.prefix(1)).uppercased()
    }

    /// The service row's real IP, if the second line shows one
    /// (upstream service_status.dart:498: the address line is
    /// tappable only when `address != null`): the service's own
    /// `ip`, else the probed egress IP through its exit node.
    /// Nil while pending or when the probe failed — the row then
    /// shows the node name (not tappable).
    private func serviceIp(for service: ConcordServiceItem) -> String? {
        if let ip = service.ip, !ip.isEmpty { return ip }
        guard let node = service.chains?.first, !node.isEmpty else { return nil }
        return nodeIPs[node]
    }

    /// Second line: the address the service itself saw the
    /// check come from (the core fills `ip` only for checks
    /// whose answer names it — Claude/ChatGPT, from their
    /// Cloudflare trace); else the probed egress IP through
    /// the service's exit node; the node name while pending
    /// or when the probe failed; "—" when there is no node
    /// at all.
    private func nodeLine(for service: ConcordServiceItem) -> String {
        guard let node = service.chains?.first, !node.isEmpty else { return "—" }
        if let ip = service.ip, !ip.isEmpty { return ip }
        if let ip = nodeIPs[node] { return ip }
        return node
    }

    private func trailingText(for service: ConcordServiceItem) -> String {
        // v0.2.86 item 16: a failed/timeout status reads as
        // checking until ServiceProbeStore confirms it (1 s
        // confirm re-probe); verdicts are shown as-is.
        if ServiceProbeStore.isFailure(service),
           !trafficStore.serviceProbeStore.confirmedFailures.contains(service.name) {
            return "home.services.checking".l10n
        }
        if service.status == "available", let delay = service.delay {
            return "\(delay) ms"
        }
        return dashboardServiceStatusLabel(service.status)
    }

    private func trailingColor(for service: ConcordServiceItem) -> Color {
        if ServiceProbeStore.isFailure(service),
           !trafficStore.serviceProbeStore.confirmedFailures.contains(service.name) {
            return .secondary
        }
        if service.status == "available", service.delay != nil {
            return Color(.label)
        }
        return dashboardServiceStatusColor(service.status)
    }

    private func recheckAll() async {
        // S-P15 (v0.2.249): only the enabled services, like
        // upstream's enabledServiceTargets and every other probe
        // path here (probeServices defaults to
        // enabledServiceNames). The full list used to re-probe
        // disabled services, and probeServices' wholesale replace
        // then resurrected them in the table.
        await trafficStore.serviceProbeStore.probeAll(proxy: probeProxy, names: trafficStore.enabledServiceNames)
        await probeNodeIPs(source: "home.services.checkAll".l10n)
    }

    private func recheckOne(_ service: ConcordServiceItem) async {
        await trafficStore.probeService(proxy: probeProxy, name: service.name)
        // v0.2.86 item 16: feed the single-service result through
        // the confirm/backoff machine instead of showing a first
        // failure instantly.
        await trafficStore.serviceProbeStore.evaluate(trafficStore.services)
        await probeNodeIPs(source: "home.services.recheckOne".l10n)
    }

    /// Probes the egress IP through each distinct exit node
    /// (sequential: usually one or two nodes; a failed probe
    /// leaves the node name in place).
    ///
    /// v0.2.123 diagnostic (服务状态 freeze 2026-11-26 08:08):
    /// phase 4 — enter/exit + one line per node, recorded
    /// BEFORE each probeOutboundIp await, so a freeze inside
    /// one node's probe leaves "正在探测节点 X" as the last
    /// line with no completion after it. `source` tells the
    /// appear-probe apart from a bolt/row re-probe. The probe
    /// itself is unchanged (same calls, same order, same
    /// fallbacks); only record lines were added.
    private func probeNodeIPs(source: String) async {
        let nodes = Set(
            trafficStore.services.compactMap { $0.chains?.first }.filter { !$0.isEmpty })
        let pending = nodes.filter { nodeIPs[$0] == nil && !nodeIPPending.contains($0) }
        guard !pending.isEmpty else {
            ServiceSheetDiagnostics.record("出口 IP 探测跳过 (\(source), services=\(trafficStore.services.count) 个, 无待探测节点)")
            return
        }
        ServiceSheetDiagnostics.record("开始探测出口 IP (\(source), 待探测节点=\(pending.count) 个: \(pending.sorted().joined(separator: "、")))")
        for node in pending { nodeIPPending.insert(node) }
        var succeeded = 0
        for node in pending.sorted() {
            ServiceSheetDiagnostics.record("正在探测节点 \(node) 的出口 IP")
            do {
                let result = try await client.probeOutboundIp(proxy: node)
                let ip = result.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ip.isEmpty {
                    nodeIPs[node] = ip
                    succeeded += 1
                    ServiceSheetDiagnostics.record("节点 \(node) 出口 IP: \(ip)")
                } else {
                    ServiceSheetDiagnostics.record("节点 \(node) 探测返回空")
                }
            } catch {
                ServiceSheetDiagnostics.record("节点 \(node) 探测失败: \(error.localizedDescription)")
            }
            nodeIPPending.remove(node)
        }
        ServiceSheetDiagnostics.record("出口 IP 探测完成 (\(source), 成功 \(succeeded)/\(pending.count) 个)")
    }
}

// MARK: - Profile providers sheet (config card)
//
// v0.2.145 (providers placement): the active profile's name as
// the title, then one row per provider — ALL providers (proxy +
// rule), like upstream's ExternalProvidersSliver. Data is
// provider.list via RuleStore; count is the provider's item
// count and updatedAt is epoch seconds. Top-right: refresh
// re-reads the list; the providers section has an update-all
// button (upstream's sliver header sync) and each HTTP provider
// row has an update action in its context menu. There is no
// eye toggle — upstream's sliver has no filter.

/// The profile-detail sheet (upstream profile_detail.dart
/// ProfileDetailSheet, opened from the dashboard profile card):
/// stat cells, the subscription section, the 配置 section (last
/// updated) and the providers sliver — ALL providers, like
/// upstream's ExternalProvidersSliver, not rule-only.
struct ProfileDetailSheet: View {
    @EnvironmentObject private var ruleStore: RuleStore
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var profileStore: ProfileStore
    @EnvironmentObject private var client: ConcordClient
    /// Extend settings + the MITM script library, for the 扩展脚本
    /// row (upstream profile_detail.dart reads profile.scriptId
    /// against the scripts library). Ours stores the picked
    /// library script's id in ExtendSettings.scriptId (v0.2.147)
    /// alongside the copied content, so the label is an exact
    /// id lookup (see scriptLabel), not a content match.
    @StateObject private var extendStore = ExtendConfigStore()
    @StateObject private var scriptStore = MitmScriptStore()

    let profileName: String
    /// The active profile's subscription info, passed from the
    /// dashboard (same source as the profile card's traffic
    /// text, so the sheet and the card always agree).
    let subscription: ConcordSubscriptionInfo?
    @State private var isRefreshing = false
    @State private var isSyncingProviders = false
    @State private var isSyncingProfile = false
    @State private var showPreview = false
    @State private var headerError: String?
    /// Last provider health-check outcome (v0.2.189, G36):
    /// shown under the header like headerError, but in the
    /// secondary colour — a success is not an error.
    @State private var healthCheckMessage: String?
    /// Update-all failures, one line per failed provider
    /// (upstream _updateProviders → dialogs.showFailures).
    @State private var providerFailures: String?
    /// Stat counts parsed from the applied config file on disk
    /// (upstream _countConfigFile / configCountsOf, 8 MB cap).
    /// Nil = not loaded yet or the file could not be read — the
    /// cells then fall back to the live stores, and to "—" when
    /// those are empty too. Only used in live mode; sample mode
    /// keeps the live-store counts (its mock data has no real
    /// file behind it).
    @State private var localCounts: ProfileStore.AppliedConfigCounts?
    /// Provider rows: edit (text files) and .mrs dump preview.
    @State private var editingProvider: ConcordProviderInfo?
    @State private var previewingProvider: ConcordProviderInfo?
    /// Subscription-info dialog (upstream _handleShowSubscriptionInfo).
    @State private var subscriptionInfoProvider: ConcordProviderInfo?
    /// Side-load upload target.
    @State private var uploadTarget: ConcordProviderInfo?

    private var providers: [ConcordProviderInfo] {
        ruleStore.providers
    }

    /// Header (v0.2.64, video sheet_2 bottom-right): four stat
    /// cells (策略组 / 代理 / 规则 / 外部资源）, a 订阅信息
    /// section (used/total + expiry date, only when the profile
    /// actually has subscription traffic — upstream shows the
    /// section only when total > 0), and a 配置 section
    /// (上次更新 + 扩展脚本）. Counts come from the applied
    /// config file when it could be parsed (works VPN-off,
    /// upstream profile_detail.dart), falling back to the live
    /// stores; with no loaded data they show "—" — never an
    /// invented number. A legitimately empty config shows 0,
    /// not "—" (upstream reserves "-" for a load failure).
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                profileStatCell(value: groupCountText, label: "dashboard.card.groups".l10n)
                profileStatCell(value: nodeCountText, label: "dashboard.traffic.proxy".l10n)
                profileStatCell(value: ruleCountText, label: "dashboard.stats.rules".l10n)
                profileStatCell(value: providerCountText, label: "home.profile.externalResources".l10n)
            }
            if let info = subscription, info.total > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("home.profile.subscriptionInfo".l10n)
                        .font(.headline)
                    HStack {
                        Text(subscriptionText)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(expireText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // v0.2.68: wavy usage bar under the used/total line.
                    WavyProgressBar(
                        progress: Double(info.upload + info.download) / Double(info.total),
                        color: ConcordTheme.accent
                    )
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("home.profile.config".l10n)
                    .font(.headline)
                HStack {
                    Text("home.profile.lastUpdate".l10n)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(updatedText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // Upstream profile_detail.dart:229-237: the 扩展脚本
                // row, for non-custom profiles (every profile here
                // is url/file). The label is the library script
                // whose content matches the extend settings, or
                // "home.profile.customScript".l10n when a script is set but came from
                // nowhere in the library.
                HStack {
                    Text("home.profile.script".l10n)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(scriptLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let headerError {
                Text(headerError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if let healthCheckMessage {
                Text(healthCheckMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
    }

    private func profileStatCell(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 22, weight: .bold))
            Text(label)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // v0.2.68: white rounded-card backgrounds, like the video.
        .padding(12)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
    }

    private func refreshProviders() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await ruleStore.refresh()
        await loadLocalCounts()
    }

    /// Parses the applied config file off the main thread
    /// (ProfileStore.localAppliedConfigCounts, upstream
    /// _countConfigFile). Live mode only: sample mode has no real
    /// file behind its mock stores.
    private func loadLocalCounts() async {
        guard client.mode == .live else { return }
        let counts = await Task.detached(priority: .userInitiated) {
            ProfileStore.localAppliedConfigCounts()
        }.value
        // The detached parse resumes off the main thread; the
        // @State write must hop back explicitly.
        await MainActor.run { localCounts = counts }
    }

    /// The extend-script label for the 配置 section: the library
    /// script named by the active profile's stored script id
    /// (v0.2.147, upstream Profile.scriptId). No script set →
    /// "common.none".l10n; an id whose library entry is gone, or text with no
    /// id at all (pasted in), → "home.profile.customScript".l10n. The old
    /// content-match mislabelled a pasted script that happened
    /// to equal a library entry.
    private var scriptLabel: String {
        guard let active = profileStore.activeProfile else { return "common.none".l10n }
        let settings = extendStore.settings(for: active.id)
        guard settings.mode == .script, settings.scriptEnabled,
              !settings.scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "common.none".l10n }
        if let scriptId = settings.scriptId,
           let match = scriptStore.scripts.first(where: { $0.id == scriptId }) {
            return match.label
        }
        return "home.profile.customScript".l10n
    }

    /// Upstream profile_detail.dart syncProfile: re-downloads the
    /// active URL profile (the sheet's sync icon action). Errors
    /// surface under the header; a success re-reads the counts
    /// and the provider list.
    private func syncProfile() async {
        guard let active = profileStore.activeProfile, active.kind == .url else { return }
        isSyncingProfile = true
        defer { isSyncingProfile = false }
        await profileStore.update(active)
        if let error = profileStore.lastError {
            headerError = error
        } else {
            headerError = nil
            await loadLocalCounts()
            await ruleStore.refresh()
        }
    }

    /// Upstream's sliver header sync (providers.dart
    /// _updateProviders): updates every provider in the sliver in
    /// parallel, reports EVERY failed provider (not just the
    /// last), then refreshes the proxy groups
    /// (updateGroupsDebounce) and the list.
    private func syncAllProviders() async {
        guard !isSyncingProviders else { return }
        isSyncingProviders = true
        defer { isSyncingProviders = false }
        providerFailures = nil
        let store = ruleStore
        let failures: [(String, String)] = await withTaskGroup(of: (String, String)?.self) { group in
            for provider in providers {
                group.addTask {
                    do {
                        try await store.updateProviderThrowing(provider)
                        return nil
                    } catch {
                        return (provider.name, error.localizedDescription)
                    }
                }
            }
            var collected: [(String, String)] = []
            for await item in group {
                if let item { collected.append(item) }
            }
            return collected
        }
        if !failures.isEmpty {
            providerFailures = String(format: "home.providers.updateFailed".l10n, "\(failures.count)") + "\n"
                + failures.sorted(by: { $0.0 < $1.0 }).map { String(format: "home.providers.failureLine".l10n, $0.0, $0.1) }.joined(separator: "\n")
        }
        await ruleStore.refresh()
        await proxyStore.refresh(activeProfile: profileStore.activeProfile)
    }

    /// Upstream ProviderItem._handleUpdateProvider (via
    /// RuleStore.updateProvider, which handles the HTTP case, the
    /// app-rule-set remote sync, and the VPN-off in-app core),
    /// then the groups refresh (upstream updateGroupsDebounce).
    private func updateProvider(_ provider: ConcordProviderInfo) async {
        await ruleStore.updateProvider(provider)
        await proxyStore.refresh(activeProfile: profileStore.activeProfile)
    }

    /// Runs one health-check probe round for a proxy provider
    /// (provider.healthCheck, v0.2.189, G36): one probe round
    /// at the provider's configured health-check URL — NOT a
    /// subscription re-fetch. Proxy providers only (rule
    /// providers would fail the core's provider lookup).
    private func healthCheckProvider(_ provider: ConcordProviderInfo) async {
        do {
            try await client.providerHealthCheck(name: provider.name)
            await ruleStore.loadProviderDetailIfNeeded(provider)
            healthCheckMessage = String(format: "home.providers.healthDone".l10n, provider.name)
            headerError = nil
        } catch {
            healthCheckMessage = nil
            headerError = String(format: "home.providers.healthFailed".l10n, provider.name, error.localizedDescription)
        }
    }

    /// Tap-to-preview (upstream ProviderItem._handlePreviewProvider):
    /// a text provider opens the editor; an .mrs rule set is dumped
    /// by the core to text first and shown read-only (a binary
    /// .mrs must never be opened as text). A binary provider has
    /// no preview — the row tap is disabled for it.
    private func previewProvider(_ provider: ConcordProviderInfo) async {
        let kind = await ruleStore.probeProviderFile(provider)
        if kind == .ruleSet {
            await ruleStore.dumpRuleSet(provider)
            if ruleStore.dumpedRuleSetName == provider.name, ruleStore.dumpedRuleSetText != nil {
                previewingProvider = provider
            }
        } else if kind == .text {
            editingProvider = provider
        }
    }

    /// Upstream _sideLoadProvider: uploads a picked file's text
    /// into the core under the provider's name. Non-UTF-8 files
    /// are refused (the core's string side-load cannot take them,
    /// same as upstream's _decodeProviderFile).
    private func handleUploadResult(_ result: Result<URL, Error>) async {
        guard let provider = uploadTarget else { return }
        switch result {
        case .success(let url):
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                // The file-picker completion runs off the main
                // thread; the @Published write hops explicitly.
                await MainActor.run { ruleStore.lastError = "home.providers.uploadEmpty".l10n }
                return
            }
            await ruleStore.sideLoadProvider(name: provider.name, data: text)
            await proxyStore.refresh(activeProfile: profileStore.activeProfile)
        case .failure(let error):
            await MainActor.run { ruleStore.lastError = String(format: "home.providers.pickFileFailed".l10n, error.localizedDescription) }
        }
    }

    private var groupCountText: String {
        if let local = localCounts { return "\(local.groups)" }
        return proxyStore.groups.isEmpty ? "—" : "\(proxyStore.groups.count)"
    }

    private var nodeCountText: String {
        // Upstream profileStatsOf: the applied config's own proxies
        // PLUS the proxies provided by proxy providers.
        if let local = localCounts { return "\(local.proxies + providedProxyCount)" }
        // allNodes repeats a node once per group that lists it;
        // dedup by name (unique within a profile) for the true
        // proxy count.
        return proxyStore.groups.isEmpty ? "—" : "\(Set(proxyStore.allNodes.map { $0.name }).count)"
    }

    private var ruleCountText: String {
        if let local = localCounts { return "\(local.rules)" }
        return ruleStore.rules.isEmpty ? "—" : "\(ruleStore.rules.count)"
    }

    private var providerCountText: String {
        ruleStore.providers.isEmpty ? "—" : "\(ruleStore.providers.count)"
    }

    /// Proxies contributed by proxy providers (upstream
    /// profileStatsOf's providedProxies fold). Core provider
    /// types arrive lowercase ("proxy" / "rule", see the sample
    /// transport); the comparison is case-insensitive so a core
    /// that reports "Proxy" counts the same.
    private var providedProxyCount: Int {
        providers.filter { $0.type.lowercased() == "proxy" }.reduce(0) { $0 + Int($1.count) }
    }

    private var subscriptionText: String {
        guard let info = subscription, info.total > 0 else { return "—" }
        return "\(dashboardBytesNoSpace(info.upload + info.download)) / \(dashboardBytesNoSpace(info.total))"
    }

    private var expireText: String {
        guard let info = subscription, info.expire > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(info.expire))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private var updatedText: String {
        guard let date = profileStore.activeProfile?.updatedAt else { return "—" }
        return ConcordRelativeTime.string(since: date)
    }

    var body: some View {
        DashboardBottomSheet(
            title: profileName,
            actions: {
                // Upstream profile_detail.dart:178-192 icon actions:
                // sync (URL profiles only, with the updating
                // spinner) + runtime-config preview (eye). The
                // 刷新 pill stays as the third action: it only
                // re-reads the provider/rule lists.
                SheetActionsPill {
                    if profileStore.activeProfile?.kind == .url {
                        SheetActionButton(systemImage: "arrow.clockwise", label: "common.sync".l10n, disabled: isSyncingProfile, loading: isSyncingProfile) {
                            Task { await syncProfile() }
                        }
                    }
                    SheetActionButton(systemImage: "eye", label: "home.providers.runtimeConfig".l10n, disabled: profileStore.activeProfile == nil) {
                        showPreview = true
                    }
                    SheetActionButton(systemImage: "arrow.triangle.2.circlepath", label: "common.refresh".l10n, disabled: isRefreshing) {
                        Task { await refreshProviders() }
                    }
                }
            }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headerSection
                    Divider().padding(.horizontal, 16)
                    // Upstream's sliver header sync (providers.dart
                    // _updateProviders): parallel, every failure
                    // reported, groups refreshed afterwards. The
                    // header pill above only reloads the list.
                    HStack {
                        Text("home.profile.externalResources".l10n)
                            .font(.headline)
                        Spacer()
                        Button { Task { await syncAllProviders() } } label: {
                            if isSyncingProviders {
                                ProgressView()
                                    .frame(width: 36, height: 36)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color(.label))
                                    .frame(width: 36, height: 36)
                                    .background(ConcordTheme.cardBackground, in: Circle())
                            }
                        }
                        .buttonStyle(UpstreamTintButtonStyle())
                        .disabled(isRefreshing || isSyncingProviders)
                        .opacity(isRefreshing || isSyncingProviders ? 0.4 : 1)
                        .accessibilityLabel("home.providers.updateAll".l10n)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
                    if providers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("home.providers.none".l10n)
                                .font(.subheadline.weight(.semibold))
                            Text("home.providers.emptyHint".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)
                    } else {
                        ForEach(providers) { provider in
                            providerRow(provider)
                            if provider.id != providers.last?.id {
                                Divider().padding(.leading, 16)
                            }
                        }
                    }
                    if let failures = providerFailures {
                        Text(failures)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .padding(16)
                    }
                    if let error = ruleStore.lastError {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .padding(16)
                    }
                }
                .padding(.bottom, 20)
            }
        }
        .task {
            await loadLocalCounts()
            await ruleStore.refreshAppRuleSetNames()
            if ruleStore.providers.isEmpty {
                await ruleStore.refresh()
            }
        }
        .sheet(isPresented: $showPreview) {
            if let active = profileStore.activeProfile {
                NavigationStack { ProfilePreviewView(profile: active) }
            }
        }
        .sheet(item: $editingProvider) { provider in
            EditProviderView(provider: provider)
        }
        .sheet(item: $previewingProvider) { provider in
            ProviderDumpPreviewSheet(name: provider.name, text: ruleStore.dumpedRuleSetText ?? "")
        }
        // v0.2.186: the upload file is picked through
        // FileImportPresenter (v0.2.177) — SwiftUI's .fileImporter
        // orphans its coordinator here, so the pick never fires.
        // handleUploadResult is unchanged, see below.
        .alert(
            "home.profile.subscriptionInfo".l10n,
            isPresented: Binding(
                get: { subscriptionInfoProvider != nil },
                set: { if !$0 { subscriptionInfoProvider = nil } }
            ),
            presenting: subscriptionInfoProvider
        ) { _ in
            Button("home.dialog.ok".l10n, role: .cancel) {}
        } message: { provider in
            Text(subscriptionInfoMessage(ruleStore.providerDetails[provider.name]?.subscriptionInfo ?? provider.subscriptionInfo))
        }
    }

    /// Upstream ProviderItem (providers.dart:160-371): tap
    /// previews (editor, or the core's dumpRules for .mrs),
    /// the menu offers edit (text files), preview (.mrs),
    /// side-load upload, sync (HTTP or app rule set), and the
    /// subscription-info dialog when the provider has
    /// subscription traffic. The subtitle is the traffic meter
    /// (used/total + progress bar) when subscription info is
    /// known, else the rule/proxy count; the title carries the
    /// expiry chip; the trailing shows a spinner while this
    /// provider updates, else the last-update time. The detail
    /// (provider.get) and the file kind are fetched when the row
    /// appears; until the kind lands the row is not tappable and
    /// the menu shows only the always-available items.
    private func providerRow(_ provider: ConcordProviderInfo) -> some View {
        let detail = ruleStore.providerDetails[provider.name]
        let info = detail?.subscriptionInfo ?? provider.subscriptionInfo
        let kind = ruleStore.providerFileKinds[provider.name]
        let isUpdating = ruleStore.updatingProviderNames.contains(provider.name)
        let previewable = kind != nil && kind != .binary
        let syncable = provider.vehicleType == "HTTP" || ruleStore.isAppRuleSetProvider(provider)
        // v0.2.219 (P3): upstream views/proxies/providers.dart
        // _ExternalProviderItem — the row is a
        // DecorationListItem (onPressed: editor / preview), so
        // the tap shows the state layer; the onTapGesture
        // showed nothing. Flat full-width row (dividers, no
        // card), so the Ink radius is 10 like LogsView flat
        // rows. A tap while the kind is still loading or the
        // provider is updating stays a no-op inside the
        // action, not a disabled row — disabling would also
        // block the context menu.
        return Button {
            guard !isUpdating, previewable else { return }
            Task { await previewProvider(provider) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(provider.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let expire = providerExpireText(info) {
                            Text(expire)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ConcordTheme.accent.opacity(0.12), in: Capsule())
                                .foregroundStyle(ConcordTheme.accent)
                                .lineLimit(1)
                        }
                    }
                    if let info, info.total > 0 {
                        providerTrafficMeter(info: info)
                    } else {
                        Text(countText(for: provider))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isUpdating {
                    ProgressView()
                        .frame(width: 24, height: 24)
                } else {
                    Text(updatedText(for: provider))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 10))
        .task {
            _ = await ruleStore.probeProviderFile(provider)
            await ruleStore.loadProviderDetailIfNeeded(provider)
        }
        .contextMenu {
            if kind == .text {
                Button("home.providers.edit".l10n) {
                    editingProvider = provider
                }
            }
            if kind == .ruleSet {
                Button("home.providers.preview".l10n) {
                    Task { await previewProvider(provider) }
                }
            }
            Button("home.providers.upload".l10n) {
                uploadTarget = provider
                FileImportPresenter.shared.present { url in
                    Task { await handleUploadResult(.success(url)) }
                }
            }
            if syncable {
                Button("home.providers.update".l10n) {
                    Task { await updateProvider(provider) }
                }
            }
            // v0.2.189 (G36): health check is proxy-provider
            // only — a rule provider would fail the core's
            // provider lookup (provider.healthCheck resolves
            // proxy providers).
            if provider.type == "proxy" {
                Button("home.providers.healthCheck".l10n) {
                    Task { await healthCheckProvider(provider) }
                }
            }
            if let info, info.total > 0 {
                Button("home.profile.subscriptionInfo".l10n) {
                    subscriptionInfoProvider = provider
                }
            }
        }
    }

    /// Upstream ProviderItem._TrafficMeter: used/total + a thin
    /// progress bar. The header's wavy bar is the profile-level
    /// one; rows use the plain bar, like upstream's
    /// LinearProgressIndicator.
    private func providerTrafficMeter(info: ConcordSubscriptionInfo) -> some View {
        let used = info.upload + info.download
        let usage = info.total > 0 ? min(Double(used) / Double(info.total), 1.0) : 0
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(dashboardBytesNoSpace(used)) / \(dashboardBytesNoSpace(info.total))")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ProgressView(value: usage)
                .tint(ConcordTheme.accent)
        }
    }

    /// Expiry date chip (upstream ChipTitle expire): "yyyy-MM-dd",
    /// nil when the provider has no subscription expiry.
    private func providerExpireText(_ info: ConcordSubscriptionInfo?) -> String? {
        guard let info, info.expire > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(info.expire))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Subscription-info dialog body (upstream
    /// SubscriptionInfoDetailView): used / total / expiry, one
    /// line each. No traffic info at all → the fallback line.
    private func subscriptionInfoMessage(_ info: ConcordSubscriptionInfo?) -> String {
        guard let info else { return "home.providers.noSubscription".l10n }
        var lines = [
            String(format: "home.providers.used".l10n, dashboardBytesNoSpace(info.upload + info.download)),
            String(format: "home.providers.total".l10n, info.total > 0 ? dashboardBytesNoSpace(info.total) : "home.providers.unlimited".l10n),
        ]
        if let expire = providerExpireText(info) {
            lines.append(String(format: "home.providers.expires".l10n, expire))
        }
        return lines.joined(separator: "\n")
    }

    private func countText(for provider: ConcordProviderInfo) -> String {
        if provider.type == "rule" {
            return String(format: "home.providers.ruleCount".l10n, dashboardCompactCount(provider.count))
        }
        return String(format: "home.providers.itemCount".l10n, dashboardCompactCount(provider.count))
    }

    private func updatedText(for provider: ConcordProviderInfo) -> String {
        guard let updatedAt = provider.updatedAt else { return "—" }
        return ConcordRelativeTime.string(since: Date(timeIntervalSince1970: TimeInterval(updatedAt)))
    }
}

/// Read-only dump preview for an .mrs rule-set provider
/// (upstream ProviderItem._handlePreviewProvider with
/// core.dumpRules): the dumped text in a monospaced, selectable
/// scroll view with copy. Kept separate from EditProviderView
/// on purpose — saving dumped text back through side-load would
/// corrupt the compiled set.
private struct ProviderDumpPreviewSheet: View {
    let name: String
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .background(ConcordTheme.pageBackground)
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(copied ? "common.copied".l10n : "common.copy".l10n) {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                    // v0.2.219 (P3): toolbar text button — Tint (218 P2-6).
                    .buttonStyle(UpstreamBarTextButtonStyle())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.done".l10n) { dismiss() }
                        // v0.2.219 (P3): toolbar text button — Tint (218 P2-6).
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
        }
    }
}

// MARK: - Traffic statistics sheet (traffic card)
//
// MuYu key_28 + views/traffic_statistics.dart: 日/周/月
// segmented control, date navigator, a 流量概括 card (total,
// down/up pills, dashed 45% 代理 gauge, 累计运行 + 代理/直连
// mini-cells), then a 流量趋势 chart, a 规则命中 list, then
// a ranking list (策略/节点/域名 tabs). All figures come from
// TrafficStore's daily history (recorded since v0.2.55; ranges
// with no recorded day show "暂无记录", never invented
// numbers). The trash button clears the recorded history
// after confirmation; refresh re-reads the live snapshot.
//
// v0.2.57 adds, in MuYu's order (key_28 / f_029): the hourly
// trend chart (hourly buckets collected from v0.2.57 on, no
// backfill — a pre-upgrade day has a daily total but no bars),
// the rule-hit list (per-day counts from the connection
// feed's `rule` field, same 1 s sampling as the split), and
// per-day uptime (past ranges show recorded values; days with
// no observation show "—"). v0.2.64 adds the 4th ranking tab
// 配置 (video sheet_3): a single row, the active profile with
// the range totals — only one profile is ever active.

private enum TrafficRankingTab: String, CaseIterable {
    case policy, node, domain, config

    var title: String {
        switch self {
        case .policy: return "home.rank.policy".l10n
        case .node: return "home.rank.node".l10n
        case .domain: return "home.rank.domain".l10n
        case .config: return "home.profile.config".l10n
        }
    }
}

private struct TrafficRankingRow: Identifiable {
    let id: String
    let up: Int64
    let down: Int64

    var total: Int64 { up + down }
}

// MARK: - Traffic trend chart (v0.2.57, MuYu 流量趋势)
//
// MuYu key_28 / f_029: a 流量趋势 card — legend 下载 (dark) /
// 上传 (light) top-right, grouped vertical bars per hour,
// x-axis 0/6/12/18, y-axis max / max/2 / 0 on the right,
// dashed gridlines. Day range shows 24 hourly buckets;
// week/month show one grouped bar per day (daily totals,
// recorded since v0.2.55). A bucket with no recorded data
// draws no bar — never an invented value. Pure SwiftUI,
// iOS 17-safe (no Charts framework, no iOS 18 APIs).

private struct TrafficTrendChart: View {
    /// One bar group: down + up bytes. `label` is the x-axis
    /// label (nil for most groups — only a few hours/days are
    /// labelled, like MuYu's 0/6/12/18).
    struct Bucket: Identifiable {
        let id: Int
        let down: Int64
        let up: Int64
        let label: String?
    }

    let buckets: [Bucket]

    private var maxValue: Int64 {
        max(buckets.map { $0.down + $0.up }.max() ?? 0, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(ConcordTheme.accent.opacity(0.15))
                        .frame(width: 28, height: 28)
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ConcordTheme.accent)
                }
                Text("home.traffic.trend".l10n)
                    .font(.headline)
                Spacer()
                legendDot(color: ConcordTheme.accent)
                Text("dashboard.traffic.download".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                legendDot(color: ConcordTheme.accent.opacity(0.45))
                Text("dashboard.traffic.upload".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    GeometryReader { geo in
                        chartBody(width: geo.size.width, height: geo.size.height)
                    }
                    .frame(height: 160)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(dashboardBytesNoSpace(maxValue))
                        Spacer()
                        Text(dashboardBytesNoSpace(maxValue / 2))
                        Spacer()
                        Text("0")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, height: 160, alignment: .top)
                }
                HStack(spacing: 0) {
                    ForEach(buckets) { bucket in
                        Text(bucket.label ?? "")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                // Same width as the y-axis column + spacing, so
                // the labels sit under the bars, not under the
                // axis.
                .padding(.trailing, 60)
            }
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
    }

    private func legendDot(color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    /// Dashed horizontal grid line for the trend chart (restored v0.2.69:
    /// the v0.2.68 stacked-bar rewrite deleted this helper but left its
    /// two call sites in chartBody).
    private func dashedLine(width: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 0.5))
            path.addLine(to: CGPoint(x: width, y: 0.5))
        }
        .stroke(Color(.systemGray4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        .frame(height: 1)
    }

    private func chartBody(width: CGFloat, height: CGFloat) -> some View {
        let groupWidth = width / CGFloat(max(buckets.count, 1))
        let barWidth = max(4, groupWidth - 6)
        return ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                dashedLine(width: width)
                Spacer()
                dashedLine(width: width)
                Spacer()
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 1)
            }
            // v0.2.68: vertical dashed gridlines at 0/6/12/18.
            HStack(spacing: 0) {
                ForEach(buckets) { bucket in
                    ZStack {
                        if ["0", "6", "12", "18"].contains(bucket.label ?? "") {
                            Path { path in
                                path.move(to: CGPoint(x: groupWidth / 2, y: 0))
                                path.addLine(to: CGPoint(x: groupWidth / 2, y: height))
                            }
                            .stroke(Color(.systemGray4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        }
                    }
                    .frame(width: groupWidth, height: height)
                }
            }
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(buckets) { bucket in
                    stackedColumn(bucket: bucket, height: height, width: barWidth)
                        .frame(width: groupWidth, alignment: .center)
                }
            }
        }
    }

    /// One stacked column (v0.2.68): download below, upload
    /// stacked on top in the same column; the bar top is down+up.
    /// Wide, with a fully rounded top (the top segment carries
    /// the rounding; a lone download segment is rounded itself).
    private func stackedColumn(bucket: Bucket, height: CGFloat, width: CGFloat) -> some View {
        let downHeight: CGFloat = bucket.down <= 0 ? 0 : max(2, CGFloat(bucket.down) / CGFloat(maxValue) * height)
        let upHeight: CGFloat = bucket.up <= 0 ? 0 : max(2, CGFloat(bucket.up) / CGFloat(maxValue) * height)
        let radius = min(6, width / 2)
        return VStack(spacing: 0) {
            if bucket.up > 0 {
                UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                    .fill(ConcordTheme.accent.opacity(0.45))
                    .frame(width: width, height: upHeight)
            }
            if bucket.down > 0 {
                Group {
                    if bucket.up > 0 {
                        Rectangle().fill(ConcordTheme.accent)
                    } else {
                        UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                            .fill(ConcordTheme.accent)
                    }
                }
                .frame(width: width, height: downHeight)
            }
        }
        .frame(width: width, height: downHeight + upHeight, alignment: .bottom)
    }
}

/// Custom pill segmented control (v0.2.68, video): white
/// rounded track, selected item = accent-filled pill with white
/// text. Replaces the native segmented Pickers in the traffic
/// sheet (range + ranking tabs).
private struct PillSegmentedControl: View {
    let titles: [String]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                Button { selection = index } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selection == index ? .white : Color(.label))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        // v0.2.218 (P3): the selected background
                        // fades in over 250 ms easeOut instead of
                        // switching instantly. (A sliding indicator
                        // would need a layout restructure — not
                        // done; the background fade is the cheap
                        // half of the upstream motion.)
                        .background(selection == index ? ConcordTheme.accent : Color.clear, in: Capsule())
                        .animation(.easeOut(duration: 0.25), value: selection)
                }
                .buttonStyle(UpstreamInkButtonStyle())
            }
        }
        .padding(4)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
    }
}

struct TrafficStatsSheet: View {
    @EnvironmentObject private var trafficStore: TrafficStore
    @EnvironmentObject private var profileStore: ProfileStore

    @State private var range: TrafficRange = .day
    @State private var offset = 0
    @State private var rankingTab: TrafficRankingTab = .policy
    @State private var showClearConfirm = false

    private var rangeSelection: Binding<Int> {
        Binding(
            get: { TrafficRange.allCases.firstIndex(of: range) ?? 0 },
            set: { range = TrafficRange.allCases[$0]; offset = 0 }
        )
    }

    private var rankingSelection: Binding<Int> {
        Binding(
            get: { TrafficRankingTab.allCases.firstIndex(of: rankingTab) ?? 0 },
            set: { rankingTab = TrafficRankingTab.allCases[$0] }
        )
    }

    private var dates: [String] { trafficStore.rangeDates(range: range, offset: offset) }
    private var totals: DayTotals { trafficStore.totalsForDates(dates) }

    private var rankedRows: [TrafficRankingRow] {
        switch rankingTab {
        case .policy:
            return totals.groups.map { TrafficRankingRow(id: $0.key, up: $0.value.up, down: $0.value.down) }
                .sorted { $0.total > $1.total }
        case .node:
            return totals.nodes.map { TrafficRankingRow(id: $0.key, up: $0.value.up, down: $0.value.down) }
                .sorted { $0.total > $1.total }
        case .domain:
            return totals.domains.map { TrafficRankingRow(id: $0.key, up: $0.value.up, down: $0.value.down) }
                .sorted { $0.total > $1.total }
        case .config:
            // v0.2.64 (video sheet_3): the 4th tab 配置. Only one
            // profile is ever active, so it is a single row — the
            // active profile's name with the range totals.
            let name = profileStore.activeProfile?.name ?? "home.profile.config".l10n
            return [TrafficRankingRow(id: name, up: totals.up, down: totals.down)]
        }
    }

    private var shownRows: [TrafficRankingRow] { Array(rankedRows.prefix(30)) }

    var body: some View {
        DashboardBottomSheet(
            title: "dashboard.card.traffic".l10n,
            actions: {
                SheetActionsPill {
                    SheetActionButton(systemImage: "trash", label: "home.traffic.clearStats".l10n, disabled: false) {
                        showClearConfirm = true
                    }
                    SheetActionButton(systemImage: "arrow.clockwise", label: "common.refresh".l10n, disabled: false) {
                        Task { await trafficStore.refresh() }
                    }
                }
            }
        ) {
            // v0.2.68: the range picker + date navigator are PINNED
            // below the sheet title; only the content below scrolls.
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    PillSegmentedControl(titles: TrafficRange.allCases.map(\.title), selection: rangeSelection)
                    dateNavigator
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if totals.recordedDays == 0 {
                            Text("home.traffic.empty".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
                        } else {
                            summaryCard
                            trendSection
                            ruleHitsSection
                            rankingSection
                            Text("home.traffic.footnote".l10n)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                }
            }
        }
        .alert(Text("home.traffic.clearTitle".l10n), isPresented: $showClearConfirm) {
            Button("home.traffic.clear".l10n, role: .destructive) {
                Task {
                    await trafficStore.clearDailyHistory()
                    offset = 0
                }
            }
            Button("common.cancel".l10n, role: .cancel) {}
        } message: {
            Text("home.traffic.clearConfirm".l10n)
        }
    }

    private var dateNavigator: some View {
        HStack {
            Button { offset += 1 } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(offset >= range.maxOffset ? Color.gray : ConcordTheme.accent)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(UpstreamTintButtonStyle())
            .disabled(offset >= range.maxOffset)
            .opacity(offset >= range.maxOffset ? 0.3 : 1)
            .accessibilityLabel("home.traffic.prevRange".l10n)
            Spacer()
            Text(trafficStore.rangeLabel(range: range, offset: offset))
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button { offset -= 1 } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.gray)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(UpstreamTintButtonStyle())
            .disabled(offset == 0)
            .opacity(offset == 0 ? 0.3 : 1)
            .accessibilityLabel("home.traffic.nextRange".l10n)
        }
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(ConcordTheme.accent.opacity(0.15))
                        .frame(width: 28, height: 28)
                    Image(systemName: "chart.pie")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ConcordTheme.accent)
                }
                Text("home.traffic.summary".l10n)
                    .font(.headline)
                Spacer()
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("activity.total".l10n)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(ConcordBytes.split(totals.total).number)
                            .font(.system(size: 30, weight: .bold))
                        Text(ConcordBytes.split(totals.total).unit)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        trafficPill(label: "↓ \(dashboardBytesNoSpace(totals.down))")
                        trafficPill(label: "↑ \(dashboardBytesNoSpace(totals.up))")
                    }
                }
                Spacer()
                ProxyGaugeTicks(ratio: totals.proxyRatio)
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("home.traffic.uptime".l10n)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    // v0.2.68: numbers big/bold, units small.
                    if let uptime = totals.uptimeText {
                        uptimeBigSmall(uptime)
                    } else {
                        Text("—")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(ConcordTheme.accent).frame(width: 8, height: 8)
                        Text("dashboard.traffic.proxy".l10n)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ConcordFormat.bytes(totals.proxyBytes))
                            .font(.subheadline.weight(.semibold))
                    }
                    HStack(spacing: 6) {
                        Circle().fill(ConcordTheme.accent.opacity(0.45)).frame(width: 8, height: 8)
                        Text("common.direct".l10n)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ConcordFormat.bytes(totals.directBytes))
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
    }

    /// Renders "18 小时 56 分钟" with the numbers big/bold and
    /// the units small, like the video.
    private func uptimeBigSmall(_ text: String) -> some View {
        let segments = uptimeSegments(text)
        return HStack(alignment: .firstTextBaseline, spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                Text(segment.value)
                    .font(segment.isNumber
                          ? .system(size: 20, weight: .bold)
                          : .footnote)
                    .foregroundStyle(segment.isNumber ? Color(.label) : .secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func uptimeSegments(_ text: String) -> [(value: String, isNumber: Bool)] {
        var segments: [(value: String, isNumber: Bool)] = []
        var current = ""
        var currentIsNumber: Bool? = nil
        for ch in text {
            let isNumber = ch.isNumber
            if let flag = currentIsNumber, flag != isNumber {
                segments.append((value: current, isNumber: flag))
                current = ""
            }
            currentIsNumber = isNumber
            current.append(ch)
        }
        if !current.isEmpty, let flag = currentIsNumber {
            segments.append((value: current, isNumber: flag))
        }
        return segments
    }

    private func trafficPill(label: String) -> some View {
        Text(label)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(ConcordTheme.softFill, in: Capsule())
    }

    /// Chart buckets, oldest first. Day range: 24 hourly
    /// buckets (x labels 0/6/12/18, like MuYu). Week/month:
    /// one grouped bar per day from the daily totals (week
    /// dates come back newest-first, so they are reversed;
    /// month dates are already oldest-first).
    private var trendBuckets: [TrafficTrendChart.Bucket] {
        if range == .day {
            let date = dates.first ?? ""
            return (0..<24).map { hour in
                let key = "\(date) \(String(format: "%02d", hour))"
                let split = trafficStore.hourlyBucket(for: key)
                return TrafficTrendChart.Bucket(
                    id: hour, down: split?.down ?? 0, up: split?.up ?? 0,
                    label: [0, 6, 12, 18].contains(hour) ? "\(hour)" : nil)
            }
        }
        let ordered = range == .week ? Array(dates.reversed()) : dates
        return ordered.enumerated().map { (index, date) in
            let day = trafficStore.totalsForDates([date])
            let label: String?
            if range == .week {
                label = TrafficStore.shortDayLabel(date)
            } else if let dayNumber = Int(date.suffix(2)), dayNumber == 1 || (dayNumber - 1) % 5 == 0 {
                label = "\(dayNumber)"
            } else {
                label = nil
            }
            return TrafficTrendChart.Bucket(id: index, down: day.down, up: day.up, label: label)
        }
    }

    /// Whether the selected day has any recorded hourly bucket
    /// (false for a pre-v0.2.57 day, which has only a daily
    /// total, and for a day with no traffic at all).
    private var dayHasHourlyData: Bool {
        trendBuckets.contains { $0.down > 0 || $0.up > 0 }
    }

    private struct TopRuleHit: Identifiable {
        let name: String
        let count: Int

        var id: String { name }
    }

    private var topRuleHits: [TopRuleHit] {
        totals.ruleHits
            .sorted { $0.value > $1.value }
            .prefix(10)
            .map { TopRuleHit(name: $0.key, count: $0.value) }
    }

    /// The 流量趋势 card (MuYu f_029: below the summary, above
    /// 规则命中). A pre-v0.2.57 day shows an honest note instead
    /// of an empty chart — its hourly buckets were never
    /// recorded.
    private var trendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if range == .day && !dayHasHourlyData {
                Text("home.traffic.dayNoHourly".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
            } else {
                TrafficTrendChart(buckets: trendBuckets)
                if range == .day {
                    Text("home.traffic.hourlyNote".l10n)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The 规则命中 list (MuYu f_029: below 流量趋势, above the
    /// ranking tabs — the frames show the header but no rows, so
    /// the rows use the same card/row style as the ranking list:
    /// rule name, hit count, share of the range's hits).
    private var ruleHitsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("home.traffic.ruleHits".l10n)
                .font(.headline)
            if topRuleHits.isEmpty {
                Text("home.traffic.ruleHitsEmpty".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
            } else {
                VStack(spacing: 0) {
                    ForEach(topRuleHits) { hit in
                        ruleHitRow(hit)
                        if hit.name != topRuleHits.last?.name {
                            Divider().padding(.leading, 56)
                        }
                    }
                    if totals.ruleHits.count > topRuleHits.count {
                        Text(String(format: "home.traffic.rulesTruncated".l10n, "\(topRuleHits.count)", "\(totals.ruleHits.count)"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
                .padding(16)
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
            }
        }
    }

    private func ruleHitRow(_ hit: TopRuleHit) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(ConcordTheme.softFill)
                    .frame(width: 40, height: 40)
                Image(systemName: "tag")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(String(format: "home.traffic.hitCount".l10n, "\(hit.count)"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(totals.totalRuleHits > 0
                 ? String(format: "%.1f%%", Double(hit.count) / Double(totals.totalRuleHits) * 100)
                 : "—")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private var rankingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("home.traffic.ranking".l10n)
                .font(.headline)
            PillSegmentedControl(titles: TrafficRankingTab.allCases.map(\.title), selection: rankingSelection)
            if rankedRows.isEmpty {
                Text("home.traffic.rankingEmpty".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
            } else {
                VStack(spacing: 0) {
                    ForEach(shownRows) { row in
                        rankingRow(row)
                        if row.id != shownRows.last?.id {
                            Divider().padding(.leading, 56)
                        }
                    }
                    if rankedRows.count > shownRows.count {
                        Text(String(format: "home.traffic.rankingTruncated".l10n, "\(shownRows.count)", "\(rankedRows.count)"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
                .padding(16)
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
            }
        }
    }

    private func rankingRow(_ row: TrafficRankingRow) -> some View {
        let share = totals.total > 0 ? Double(row.total) / Double(totals.total) : 0
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(ConcordTheme.accent.opacity(0.15))
                    .frame(width: 40, height: 40)
                Image(systemName: "globe")
                    .font(.system(size: 17))
                    .foregroundStyle(ConcordTheme.accent)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(row.id)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("↓ \(dashboardBytesNoSpace(row.down))  ↑ \(dashboardBytesNoSpace(row.up))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // v0.2.68: thin progress bar under the name (accent
                // fill by share %, gray track).
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(.systemGray5))
                        Capsule()
                            .fill(ConcordTheme.accent)
                            .frame(width: max(0, geo.size.width * CGFloat(min(max(share, 0), 1))))
                    }
                }
                .frame(height: 4)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(dashboardBytesNoSpace(row.total))
                    .font(.subheadline.weight(.semibold))
                Text(totals.total > 0 ? String(format: "%.1f%%", Double(row.total) / Double(totals.total) * 100) : "—")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Memory detail sheet (memory card)
//
// Moved from DashboardView.swift unchanged in content, only
// the chrome changed to the dashboard bottom-sheet style
// (was a NavigationStack with a "common.done".l10n button). App RSS +
// core RSS are separate processes while the tunnel runs;
// VPN-off the in-app core runs inside the app process, so
// its rss IS the app's rss and is never listed or added on
// top (v0.2.202, upstream FlClash MemorySnapshot — two legs
// only). The release action calls core.releaseMemory.

struct MemoryDetailSheet: View {
    let appBytes: UInt64
    let coreBytes: UInt64?
    /// Whether the tunnel is running. VPN-off there is no
    /// separate core process to list: the in-app core's rss
    /// is the app's own rss, so the sheet totals app only
    /// and shows no core row (v0.2.202, upstream two-leg
    /// model). The release button is unaffected — it still
    /// releases the in-app core while it runs (see
    /// MemoryDetailSheetHost).
    let isTunnelRunning: Bool
    @Binding var isReleasing: Bool
    @Binding var releaseMessage: String?
    let onRelease: () async -> Void
    /// v0.2.189 (D-43): release is enabled exactly where a
    /// route exists — VPN-on the tunnel core answers
    /// core.releaseMemory over the existing JSON-RPC route,
    /// sample mode keeps its mock answer, VPN-off live now
    /// has a route too (AppCore.releaseMemory, the in-app
    /// core — see MemoryDetailSheetHost).
    let canRelease: Bool

    /// v0.2.202: the core leg counts only while the tunnel
    /// runs (its rss is the extension process's rss); VPN-off
    /// it IS the app's rss, so it contributes 0 to the total.
    /// Nil = no core answering.
    private var coreLeg: UInt64 { isTunnelRunning ? (coreBytes ?? 0) : 0 }
    private var totalBytes: UInt64 { appBytes + coreLeg }

    var body: some View {
        DashboardBottomSheet(
            title: "dashboard.card.memoryTitle".l10n,
            // v0.2.68: ONE action — the broom — as its own
            // independent circle, like the video (was: no button
            // at all; the release lived as a text button in-body).
            singleAction: true,
            actions: {
                Button { Task { await onRelease() } } label: {
                    BroomIcon(size: 18, color: Color(.label))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                // v0.2.218 (P3): upstream's sheet top-bar action
                // is an IconButton (state-layer tint), not Ink.
                .buttonStyle(UpstreamTintButtonStyle())
                .disabled(isReleasing || coreBytes == nil || !canRelease)
                .opacity(isReleasing || coreBytes == nil || !canRelease ? 0.4 : 1)
                .accessibilityLabel("home.memory.release".l10n)
            }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // v0.2.68: big total number (number big, unit small).
                    let split = ConcordBytes.split(Int64(totalBytes))
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(split.number)
                            .font(.system(size: 34, weight: .bold))
                        Text(split.unit)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    // Segmented bar: app + core
                    // (v0.2.202 — two legs only, upstream
                    // MemorySnapshot; no extension segment).
                    MemoryDetailBar(appBytes: appBytes, coreBytes: coreLeg)
                    VStack(spacing: 0) {
                        memoryRow("home.memory.total".l10n, value: ConcordFormat.bytes(Int64(totalBytes)))
                        Divider()
                        memoryRow("home.memory.appShared".l10n, value: ConcordFormat.bytes(Int64(appBytes)))
                        // v0.2.202: no core row while the
                        // tunnel is off — the in-app core's
                        // rss is the app's own rss, already
                        // counted in the row above.
                        if isTunnelRunning {
                            Divider()
                            if let core = coreBytes {
                                memoryRow("home.memory.core".l10n, value: ConcordFormat.bytes(Int64(core)))
                            } else {
                                memoryRow("home.memory.core".l10n, value: "核心未运行")
                            }
                        }
                    }
                    .padding(16)
                    .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: ConcordTheme.panelRadius))
                    if let message = releaseMessage {
                        Text(message).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
        }
    }

    private func memoryRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .font(.footnote.weight(.semibold))
        .padding(.vertical, 10)
    }
}

/// Two-segment memory bar for the detail sheet (app in accent,
/// core in the series2 tone, on a soft track).
/// v0.2.202: no extension segment — upstream MemorySnapshot
/// has two legs only (app + coreTotal).
private struct MemoryDetailBar: View {
    let appBytes: UInt64
    let coreBytes: UInt64

    var body: some View {
        GeometryReader { geo in
            let total = max(1, appBytes + coreBytes)
            let appWidth = geo.size.width * CGFloat(appBytes) / CGFloat(total)
            ZStack(alignment: .leading) {
                Capsule().fill(ConcordTheme.softFill)
                HStack(spacing: 2) {
                    Capsule().fill(ConcordTheme.accent).frame(width: max(0, appWidth - 1))
                    Capsule().fill(ConcordTheme.accent.opacity(0.45)).frame(width: max(0, geo.size.width - appWidth - 1))
                }
            }
        }
        .frame(height: 8)
    }
}

// MARK: - Service management sheet
//
// Moved verbatim from DashboardView.swift (only `private`
// dropped): the services sheet opens it nested, and the
// dashboard's expanded services section opens it too. Kept
// in its NavigationStack style — it is a management list,
// not a card detail sheet.

/// One service row in the manage sheet (v0.2.219, P3 —
/// upstream service_status.dart _ServiceManageItem): the
/// whole row toggles (DecorationListItem onPressed) with a
/// Switch trailing. A Button inside a List row mis-measures
/// the cell height (LogsView LogRowView, v0.2.128 item 4),
/// so the row stays a plain HStack with an onTapGesture and
/// the same press-tracked Ink state layer (label @ 10%,
/// easeInOut 200 ms in, linear 200 ms out; a drag past 10pt
/// is a list scroll and drops the Ink; radius 10 like the
/// LogsView flat rows). Tapping the Toggle itself toggles
/// once through its own binding — the row tap does not also
/// fire there (v0.2.128 lesson). The Toggle keeps the
/// default iOS switch (not UpstreamToggleStyle): the style
/// restyles the track and inks only its own frame, and the
/// row-level Ink already covers the press feedback.
private struct ServiceManageRow: View {
    let name: String
    let statusText: String?
    let toggle: Binding<Bool>
    let toggleLocked: Bool

    @State private var pressed = false

    var body: some View {
        HStack(spacing: 8) {
            Text(name)
            Spacer()
            if let statusText {
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            // The last enabled service's toggle is locked
            // (see toggleBinding's guard in ServiceManageSheet).
            Toggle("", isOn: toggle)
                .labelsHidden()
                .disabled(toggleLocked)
        }
        .contentShape(Rectangle())
        .overlay {
            Color(.label)
                .opacity(pressed ? 0.1 : 0)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .allowsHitTesting(false)
        }
        .animation(pressed ? .easeInOut(duration: MotionDuration.seconds(0.2)) : .linear(duration: MotionDuration.seconds(0.2)), value: pressed)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if abs(value.translation.width) > 10 || abs(value.translation.height) > 10 {
                        pressed = false
                    } else if !pressed {
                        pressed = true
                    }
                }
                .onEnded { _ in pressed = false }
        )
        .onTapGesture {
            toggle.wrappedValue = !toggle.wrappedValue
        }
        .onDisappear { pressed = false }
    }
}

struct ServiceManageSheet: View {
    @EnvironmentObject private var trafficStore: TrafficStore
    @Environment(\.dismiss) private var dismiss

    @State private var order: [String] = []

    private var enabledCount: Int {
        order.filter { !trafficStore.disabledServices.contains($0) }.count
    }

    private func isEnabled(_ name: String) -> Bool {
        !trafficStore.disabledServices.contains(name)
    }

    private func toggleBinding(for name: String) -> Binding<Bool> {
        Binding(
            get: { isEnabled(name) },
            set: { enabled in
                // Refuse to disable the last enabled service.
                if !enabled, enabledCount <= 1 { return }
                trafficStore.setServiceDisabled(name, disabled: !enabled)
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("home.services.order".l10n)) {
                    ForEach(order, id: \.self) { name in
                        ServiceManageRow(
                            name: name,
                            statusText: trafficStore.services.first(where: { $0.name.lowercased() == name.lowercased() }).map { serviceStatusText($0.status) },
                            toggle: toggleBinding(for: name),
                            toggleLocked: isEnabled(name) && enabledCount <= 1
                        )
                    }
                    .onMove { from, to in
                        order.move(fromOffsets: from, toOffset: to)
                        trafficStore.setServiceOrder(order)
                    }
                }
                Section {
                    Text("home.services.orderHint".l10n)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .font(.footnote.weight(.semibold))
            .background(ConcordTheme.pageBackground)
            .navigationTitle("home.services.manage".l10n)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.done".l10n) { dismiss() }
                        // v0.2.219 (P3): toolbar text button — Tint (218 P2-6).
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
            .onAppear { order = trafficStore.orderedServiceNames }
        }
    }

    private func serviceStatusText(_ status: String) -> String {
        switch status {
        case "available": return "home.service.available".l10n
        case "unavailable": return "home.service.unavailable".l10n
        case "blocked": return "home.service.blocked".l10n
        case "timeout": return "home.service.timeout".l10n
        case "failed": return "home.service.failed".l10n
        case "": return "home.service.unknown".l10n
        default: return status
        }
    }
}

// MARK: - Today's traffic by network (首页「今天的流量」卡)

struct DashboardTodayTrafficCard: View {
    @ObservedObject private var usageStore = UsageStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var pageEnabled
    @State private var wireGuardNames: Set<String> = []
    @State private var recordingEnabled = UsageRecordingSettings.loadCurrent().enabled
    @State private var dayStart = Calendar.current.startOfDay(for: Date())
    @State private var totals: [NetworkAttribution.Kind: Int64] = [:]
    @State private var showHistory = false

    private struct ComputeKey: Hashable {
        let revision: UInt64
        let wireGuard: String
        let dayStart: Int
        let recording: Bool
    }

    private var computeKey: ComputeKey {
        ComputeKey(revision: usageStore.revision,
                   wireGuard: wireGuardNames.sorted().joined(separator: "\u{1F}"),
                   dayStart: Int(dayStart.timeIntervalSince1970),
                   recording: recordingEnabled)
    }

    private var previewUsage: Bool {
#if DEBUG && targetEnvironment(simulator)
        UserDefaults.standard.bool(forKey: "uiPreviewUsage") && totals.isEmpty
#else
        false
#endif
    }

    private var displayTotals: [NetworkAttribution.Kind: Int64] {
        if previewUsage {
            return [
                .network(.tailscale): 348 * 1024 * 1024,
                .network(.wireguard): 184 * 1024 * 1024,
                .network(.proxy): 1239 * 1024 * 1024,
                .direct: 133 * 1024 * 1024,
            ]
        }
        return totals
    }

    private var totalBytes: Int64 {
        displayTotals.values.reduce(0, +)
    }

    private var segments: [(kind: NetworkAttribution.Kind, bytes: Int64)] {
        NetworkAttribution.Kind.allKinds.compactMap { kind in
            let value = displayTotals[kind] ?? 0
            return value > 0 ? (kind, value) : nil
        }
    }

    var body: some View {
        Button { showHistory = true } label: {
            VStack(alignment: .leading, spacing: 12) {
                CardTitleRow(icon: "chart.bar", title: "home.today.title".l10n)
                if !recordingEnabled {
                    emptyMessage(title: "home.today.recordingOff".l10n,
                                 detail: "home.today.recordingOffDetail".l10n)
                } else {
                    Text(totalBytes > 0 ? dashboardBytesNoSpace(totalBytes) : "0 B")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Color(.label))
                        .fixedSize(horizontal: false, vertical: true)
                    if totalBytes > 0 {
                        segmentedBar
                        legend
                    } else {
                        emptyMessage(title: "home.today.empty".l10n,
                                     detail: "home.today.emptyDetail".l10n)
                    }
                }
                if let error = usageStore.error, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 28))
        .concordCard()
        .sheet(isPresented: $showHistory) {
            UsageHistorySheet()
        }
        .onReceive(NetworkStore.shared.$wireGuardNodes) { nodes in
            wireGuardNames = Set(nodes.map(\.name))
        }
        .task(id: computeKey) {
            await recompute()
        }
        .task {
            await usageStore.refresh()
            recordingEnabled = UsageRecordingSettings.loadCurrent().enabled
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                } catch { break }
                guard pageEnabled else { continue }
                await usageStore.refresh()
                recordingEnabled = UsageRecordingSettings.loadCurrent().enabled
                dayStart = Calendar.current.startOfDay(for: Date())
            }
        }
    }

    private func emptyMessage(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var segmentedBar: some View {
        let items = segments
        let total = max(1, totalBytes)
        return GeometryReader { geo in
            let count = max(1, items.count)
            let available = max(1, geo.size.width - CGFloat(max(0, count - 1)) * 2)
            HStack(spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(NetworkUI.color(for: item.kind, scheme: colorScheme))
                        .frame(width: max(2, available * CGFloat(item.bytes) / CGFloat(total)))
                }
            }
        }
        .frame(height: 8)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary()))
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(NetworkUI.color(for: item.kind, scheme: colorScheme))
                        .frame(width: 8, height: 8)
                    Text(NetworkUI.name(for: item.kind))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(dashboardBytesNoSpace(item.bytes))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func accessibilitySummary() -> String {
        let total = max(1, totalBytes)
        return segments.map { item in
            let percent = Int((Double(item.bytes) / Double(total) * 100).rounded())
            return "\(NetworkUI.name(for: item.kind)) \(dashboardBytesNoSpace(item.bytes)) \(percent)%"
        }.joined(separator: "，")
    }

    private func recompute() async {
        let rows = usageStore.entries
        let names = wireGuardNames
        let startMs = Int64(dayStart.timeIntervalSince1970 * 1000)
        let enabled = recordingEnabled
        guard enabled else {
            totals = [:]
            return
        }
        let worker = Task.detached(priority: .utility) {
            Self.summarize(entries: rows, wireGuardNames: names, dayStartMs: startMs)
        }
        let value = await worker.value
        guard !Task.isCancelled else { return }
        totals = value
    }

    private nonisolated static func summarize(entries: [ConcordUsageEntry],
                                             wireGuardNames: Set<String>,
                                             dayStartMs: Int64) -> [NetworkAttribution.Kind: Int64] {
        var result: [NetworkAttribution.Kind: Int64] = [:]
        for entry in entries where entry.slot >= dayStartMs {
            let kind = NetworkAttribution.classifyUsage(
                node: entry.node, direct: entry.direct, wireGuardNodes: wireGuardNames)
            result[kind, default: 0] = UsageJournal.add(result[kind, default: 0], entry.total)
        }
        return result
    }
}
