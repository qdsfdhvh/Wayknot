// 设置入口页：隧道（所有网络共用）/ 应用 / 诊断 / 其他。
// 复用现有子页面，不重写；旧 Tools 页面的入口在这里全部可达。
import SwiftUI

/// 设置页内部的子页面目的。只服务于本页的单一 NavigationStack。
enum SettingsHubDestination: Hashable {
    case onDemand
    case dns
    case network
    case lanAccess
    case dashboardCards
    case theme
    case backup
    case generalSettings
    case coreDiagnostics
    case resources
    case logs
    case shortcuts
    case about
    case disclaimer
    case developer
}

struct SettingsHubView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var localization: LocalizationManager
    @ObservedObject private var navDepthStore = NavDepthStore.shared
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 24
    @State private var navPath: [SettingsHubDestination] = []

    private var currentLanguageName: String {
        LocalizationManager.supportedLanguages.first(where: { $0.code == localization.language })?.name ?? ""
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    Text("settingsHub.title".l10n)
                        .font(.system(size: titleSize, weight: .bold))
                        .padding(.top, ConcordTheme.pageTitleTopInset)

                    // 隧道，所有网络共用
                    UpstreamCardSection(header: "settingsHub.tunnel".l10n) {
                        UpstreamNavRow(icon: "bolt.badge.clock", title: "settingsHub.onDemand".l10n) {
                            navPath.append(.onDemand)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "network", title: "DNS") {
                            navPath.append(.dns)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "wifi", title: "settingsHub.network".l10n) {
                            navPath.append(.network)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "house.and.flag", title: "settingsHub.lanAccess".l10n) {
                            navPath.append(.lanAccess)
                        }
                    }

                    // 应用
                    UpstreamCardSection(header: "settingsHub.app".l10n) {
                        UpstreamNavRow(icon: "square.grid.2x2", title: "settingsHub.dashboardCards".l10n) {
                            navPath.append(.dashboardCards)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "paintbrush", title: "tools.theme".l10n) {
                            navPath.append(.theme)
                        }
                        UpstreamDivider()
                        languageRow
                        UpstreamDivider()
                        UpstreamNavRow(icon: "arrow.clockwise.icloud", title: "tools.backup".l10n) {
                            navPath.append(.backup)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "gear", title: "settingsHub.general".l10n) {
                            navPath.append(.generalSettings)
                        }
                    }

                    // 诊断
                    UpstreamCardSection(header: "settingsHub.diagnostics".l10n) {
                        UpstreamNavRow(icon: "stethoscope", title: "settingsHub.coreDiagnostics".l10n) {
                            navPath.append(.coreDiagnostics)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "archivebox", title: "settingsHub.resources".l10n) {
                            navPath.append(.resources)
                        }
                        UpstreamDivider()
                        HubSwitchRow(title: "settingsHub.logCapture".l10n, isOn: settingsStore.openLogs) { newValue in
                            settingsStore.openLogs = newValue
                            settingsStore.save()
                        }
                        if settingsStore.openLogs {
                            UpstreamDivider()
                            UpstreamNavRow(icon: "terminal", title: "tools.logs".l10n) {
                                navPath.append(.logs)
                            }
                        }
                    }

                    // 其他
                    UpstreamCardSection(header: "settingsHub.other".l10n) {
                        UpstreamNavRow(icon: "command", title: "tools.shortcuts".l10n) {
                            navPath.append(.shortcuts)
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "hand.raised", title: "tools.disclaimer".l10n) {
                            navPath.append(.disclaimer)
                        }
                        if settingsStore.developerMode {
                            UpstreamDivider()
                            UpstreamNavRow(icon: "hammer", title: "tools.developer".l10n) {
                                navPath.append(.developer)
                            }
                        }
                        UpstreamDivider()
                        UpstreamNavRow(icon: "info.circle", title: "tools.about".l10n) {
                            navPath.append(.about)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, ConcordTheme.tabBarClearance)
                .id("settingsHubTop")
            }
            .background(ConcordTheme.pageBackground)
            .toolbar(.hidden, for: .navigationBar)
            .onReceive(NotificationCenter.default.publisher(for: .tabReselected)) { note in
                guard let raw = note.object as? Int, raw == AppTab.settings.rawValue else { return }
                withAnimation { proxy.scrollTo("settingsHubTop", anchor: .top) }
            }
            }
            .navigationDestination(for: SettingsHubDestination.self) { destination in
                destinationView(destination)
                    .concordNavBarBackground()
                    .modifier(FullScreenDragBack())
            }
        }
        .onChange(of: navPath.count) { _, count in
            navDepthStore.setDepth(count, forTab: AppTab.settings.rawValue)
        }
        .onAppear {
#if DEBUG && targetEnvironment(simulator)
            // Dev-only simulator preview: `-uiPreviewSettingsPage dns`.
            if navPath.isEmpty, UserDefaults.standard.string(forKey: "uiPreviewSettingsPage") == "dns" {
                navPath = [.dns]
            }
#endif
            navDepthStore.setDepth(navPath.count, forTab: AppTab.settings.rawValue)
        }
    }

    /// 内联语言选择行（与旧 Tools 页同一逻辑：立即切换，不需要重启）。
    private var languageRow: some View {
        Button {} label: {
            // The largest text sizes leave no room for the value beside the title.
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 16))
            layout {
                HStack(spacing: 16) {
                    UpstreamRowIcon(systemName: "character.bubble")
                    Text("tools.language".l10n)
                        .font(.body)
                        .foregroundStyle(Color(.label))
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                languagePicker
                    .frame(minHeight: 24)
                    .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 26 : 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 24, revealDelay: .milliseconds(150)))
    }

    private var languagePicker: some View {
        Picker(selection: $localization.language) {
            ForEach(LocalizationManager.supportedLanguages, id: \.code) { language in
                Text(language.name).tag(language.code)
            }
        } label: {
            HStack(spacing: 4) {
                Text(currentLanguageName)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 14, weight: .semibold))
            }
            .font(.body)
            .foregroundStyle(ConcordTheme.onSurfaceVariant)
        }
        .pickerStyle(.menu)
        .tint(ConcordTheme.onSurfaceVariant)
    }

    @ViewBuilder
    private func destinationView(_ destination: SettingsHubDestination) -> some View {
        switch destination {
        case .onDemand:
            OnDemandView()
        case .dns:
            DnsSettingsView()
        case .network:
            NetworkSettingsView()
        case .lanAccess:
            InboundAccessView()
        case .dashboardCards:
            DashboardCardsView()
        case .theme:
            ThemePickerView()
        case .backup:
            BackupView()
        case .generalSettings:
            SettingsView()
        case .coreDiagnostics:
            CoreDiagnosticsView()
        case .resources:
            ResourcesView()
        case .logs:
            LogsView()
        case .shortcuts:
            ShortcutsView()
        case .about:
            AboutView()
        case .disclaimer:
            SettingsDisclaimerView()
        case .developer:
            DeveloperView()
        }
    }
}

/// 免责声明页原在 ToolsView.swift 内且为 private；这里只读引用其中的文案键，
/// 按原版式重建一个可推入的子页，不修改 ToolsView.swift（整合删除时一并清理）。
private struct SettingsDisclaimerView: View {
    private static var terms: [(String, String)] {
        [
            ("disclaimer.terms.nature.title".l10n, "disclaimer.terms.nature.body".l10n),
            ("disclaimer.terms.usage.title".l10n, "disclaimer.terms.usage.body".l10n),
            ("disclaimer.terms.responsibility.title".l10n, "disclaimer.terms.responsibility.body".l10n),
            ("disclaimer.terms.thirdparty.title".l10n, "disclaimer.terms.thirdparty.body".l10n),
            ("disclaimer.terms.nowarranty.title".l10n, "disclaimer.terms.nowarranty.body".l10n),
            ("disclaimer.terms.liability.title".l10n, "disclaimer.terms.liability.body".l10n),
            ("disclaimer.terms.privacy.title".l10n, "disclaimer.terms.privacy.body".l10n),
            ("disclaimer.terms.license.title".l10n, "disclaimer.terms.license.body".l10n),
            ("disclaimer.terms.changes.title".l10n, "disclaimer.terms.changes.body".l10n),
            ("disclaimer.terms.relation.title".l10n, "disclaimer.terms.relation.body".l10n),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 16) {
                    GavelIcon(size: 28, color: ConcordTheme.accent)
                        .frame(width: 28, height: 28)
                    Text("disclaimer.intro".l10n)
                        .font(.subheadline)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .lineSpacing(4)
                }
                .padding(20)
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                ForEach(Array(SettingsDisclaimerView.terms.enumerated()), id: \.offset) { index, term in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                .frame(width: 28, height: 28)
                                .background(ConcordTheme.cardBackground, in: Circle())
                            Text(term.0)
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(term.1.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, paragraph in
                                Text(paragraph)
                                    .font(.subheadline)
                                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    .lineSpacing(4)
                            }
                        }
                    }
                    .padding(.top, 28)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, ConcordTheme.pushedPageClearance)
        }
        .background(ConcordTheme.pageBackground)
        .upstreamNavBar(title: "tools.disclaimer".l10n)
    }
}

/// 首页卡片编辑：读写新首页 DashboardView 实际使用的同一组 @AppStorage 键。
private struct DashboardCardsView: View {
    @AppStorage("ConcordiOS.dashboard.show.speed") private var showSpeed = true
    @AppStorage("ConcordiOS.dashboard.show.mode") private var showMode = false
    @AppStorage("ConcordiOS.dashboard.show.services") private var showServices = true
    @AppStorage("ConcordiOS.dashboard.show.profile") private var showProfile = true
    @AppStorage("ConcordiOS.dashboard.show.groups") private var showGroups = true
    @AppStorage("ConcordiOS.dashboard.show.stats") private var showStats = true
    @AppStorage("ConcordiOS.dashboard.show.memory") private var showMemory = true
    @AppStorage("ConcordiOS.dashboard.show.usage") private var showUsage = true
    @AppStorage("ConcordiOS.dashboard.show.today") private var showToday = true
    @AppStorage("ConcordiOS.dashboard.show.traffic") private var showTraffic = true
    @AppStorage("ConcordiOS.dashboard.show.intranet") private var showIntranet = true
    @AppStorage("ConcordiOS.dashboard.order") private var orderString = ""

    private static let defaultOrder = [
        "today", "speed", "mode", "traffic", "intranet", "services",
        "profile", "groups", "stats", "memory", "usage",
    ]
    private static let allIDs = defaultOrder

    private func title(_ id: String) -> String {
        switch id {
        case "today": return "home.today.title".l10n
        case "speed": return "dashboard.card.speed".l10n
        case "mode": return "dashboard.card.mode".l10n
        case "traffic": return "dashboard.card.traffic".l10n
        case "intranet": return "settingsHub.card.intranet".l10n
        case "services": return "dashboard.card.services".l10n
        case "profile": return "dashboard.card.profile".l10n
        case "groups": return "dashboard.card.groups".l10n
        case "stats": return "dashboard.stats.title".l10n
        case "memory": return "dashboard.card.memoryTitle".l10n
        case "usage": return "dashboard.card.usageTitle".l10n
        default: return id
        }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        switch id {
        case "today": return $showToday
        case "speed": return $showSpeed
        case "mode": return $showMode
        case "traffic": return $showTraffic
        case "intranet": return $showIntranet
        case "services": return $showServices
        case "profile": return $showProfile
        case "groups": return $showGroups
        case "stats": return $showStats
        case "memory": return $showMemory
        case "usage": return $showUsage
        default: return .constant(true)
        }
    }

    private var ordered: [String] {
        var order = orderString.split(separator: ",").map(String.init).filter { Self.allIDs.contains($0) }
        if order.isEmpty { order = Self.defaultOrder }
        for id in Self.allIDs where !order.contains(id) { order.append(id) }
        return order
    }

    private func move(_ id: String, by offset: Int) {
        var order = ordered
        guard let index = order.firstIndex(of: id) else { return }
        let next = index + offset
        guard order.indices.contains(next) else { return }
        order.swapAt(index, next)
        orderString = order.joined(separator: ",")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                UpstreamCardSection(header: "settingsHub.dashboardCards.show".l10n) {
                    ForEach(Array(Self.defaultOrder.enumerated()), id: \.element) { index, id in
                        if index > 0 { UpstreamDivider(leading: 16) }
                        UpstreamToggleRow(title: title(id), isOn: binding(id))
                    }
                }
                UpstreamCardSection(header: "dashboard.edit.cardOrder".l10n) {
                    ForEach(Array(ordered.enumerated()), id: \.element) { index, id in
                        if index > 0 { UpstreamDivider(leading: 16) }
                        HStack(spacing: 8) {
                            Text(title(id))
                                .font(.body)
                                .foregroundStyle(Color(.label))
                            Spacer()
                            Button { move(id, by: -1) } label: {
                                Image(systemName: "chevron.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(UpstreamTintButtonStyle())
                            .disabled(ordered.first == id)
                            .accessibilityLabel("settingsHub.dashboardCards.moveUp".l10n)
                            Button { move(id, by: 1) } label: {
                                Image(systemName: "chevron.down")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(UpstreamTintButtonStyle())
                            .disabled(ordered.last == id)
                            .accessibilityLabel("settingsHub.dashboardCards.moveDown".l10n)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)
                    }
                }
                Text("dashboard.edit.unremovableNote".l10n)
                    .font(.footnote)
                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                    .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, ConcordTheme.pushedPageClearance)
        }
        .background(ConcordTheme.pageBackground)
        .upstreamNavBar(title: "settingsHub.dashboardCards".l10n)
    }
}

/// 设置入口页的开关行：整行 56pt 可点，视觉沿用系统开关样式。
private struct HubSwitchRow: View {
    let title: String
    let isOn: Bool
    let onChange: (Bool) -> Void

    var body: some View {
        Button {
            onChange(!isOn)
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Color(.label))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Capsule()
                    .fill(isOn ? ConcordTheme.accent : ConcordTheme.toggleTrackOff)
                    .frame(width: 52, height: 32)
                    .overlay(alignment: isOn ? .trailing : .leading) {
                        Circle()
                            .fill(isOn ? Color.white : ConcordTheme.toggleThumbOff)
                            .frame(width: 26, height: 26)
                            .padding(3)
                    }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 24, revealDelay: .milliseconds(150)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(isOn ? "home.state.on".l10n : "home.state.off".l10n))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onChange(!isOn) }
    }
}
