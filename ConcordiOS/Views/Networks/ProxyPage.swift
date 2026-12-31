// 代理网络页：出站模式、订阅切换、代理组与节点（复用 ProxiesView）、配置与进阶入口。
import SwiftUI

struct ProxyPage: View {
    @EnvironmentObject private var client: ConcordClient
    @EnvironmentObject private var profileStore: ProfileStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ObservedObject private var customStore = CustomProfileStore.shared
    @ObservedObject private var store = NetworkStore.shared
    @ObservedObject private var coordinator = NetworkSwitchCoordinator.shared
    @ObservedObject private var tunnel = TunnelManager.shared

    @State private var showProfiles = false
    @State private var showAdvanced = false
    @State private var restBusy = false

    // MARK: State helpers

    private var networkState: NetworkState { store.state(for: .proxy) }

    private var vpnConnected: Bool {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample {
            return store.networks.contains { $0.isLive }
        }
#endif
        return tunnel.status == .connected
    }

    private var vpnConnecting: Bool {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample { return false }
#endif
        return tunnel.status == .connecting || tunnel.status == .reasserting
    }

    private var visualState: NetworkVisualState {
        let base: NetworkVisualState
        if !networkState.isConfigured { base = .unconfigured }
        else if !networkState.isEnabled { base = .disabled }
        else if !vpnConnected { base = vpnConnecting ? .connecting : .vpnOff }
        else if store.effectiveRest != .network(.proxy) { base = .standby(restName(store.effectiveRest)) }
        else { base = .connected }
        return NetworkPresentationRules.switchState(
            base: base, id: .proxy, isEnabled: networkState.isEnabled,
            pendingID: coordinator.pendingID, pendingValue: coordinator.pendingValue)
    }

    private func restName(_ route: RestRoute) -> String {
        switch route {
        case .direct: return "networks.rest.direct".l10n
        case .network(let id): return NetworkUI.name(for: .network(id))
        }
    }

    // MARK: Body

    var body: some View {
        Group {
            if !networkState.isConfigured {
                unconfiguredBody
            } else {
                configuredBody
            }
        }
        .background(ConcordTheme.pageBackground)
        .sheet(isPresented: $showProfiles) {
            ProfilesView()
                .presentationDragIndicator(.visible)
                .presentationBackground(ConcordTheme.pageBackground)
        }
        .sheet(isPresented: $showAdvanced) {
            ProxyAdvancedSheet()
        }
    }

    private var unconfiguredBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard
                NetworkIntroCard(
                    title: "networks.proxy.introTitle".l10n,
                    message: "networks.proxy.intro".l10n,
                    actionTitle: "networks.proxy.start".l10n,
                    action: { showProfiles = true })
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, ConcordTheme.tabBarClearance)
        }
    }

    private var configuredBody: some View {
        ProxiesView(embedded: true, embeddedHeader: AnyView(topContent))
    }

    private var headerCard: some View {
        NetworkHeaderCard(
            id: .proxy,
            isConfigured: networkState.isConfigured,
            isEnabled: networkState.isEnabled,
            visualState: visualState,
            proxyMode: settingsStore.mode.rawValue,
            store: store,
            coordinator: coordinator,
            onSet: { newValue in
                Task { await coordinator.setEnabled(newValue, for: .proxy, store: store, client: client) }
            })
    }

    private var topContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerCard
            modeSelector
            if store.effectiveRest != .network(.proxy) {
                restWarningCard
            }
            subscriptionCard
            actionRow
                .id("proxyMidAnchor")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    // MARK: Mode

    private var modeSelector: some View {
        HStack(spacing: 4) {
            ForEach(OutboundMode.allCases) { mode in
                let selected = settingsStore.mode == mode
                Button {
                    selectMode(mode)
                } label: {
                    Text(modeTitle(mode))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? Color(.label) : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(selected ? ConcordTheme.cardBackground : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(store.isApplying)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(NetworkUI.controlFill, in: Capsule())
    }

    private func modeTitle(_ mode: OutboundMode) -> String {
        switch mode {
        case .rule: return "networks.proxy.mode.rule".l10n
        case .global: return "networks.proxy.mode.global".l10n
        case .direct: return "networks.proxy.mode.direct".l10n
        }
    }

    private func selectMode(_ mode: OutboundMode) {
        // Tapping the mode already shown makes it the user's own pick.
        guard settingsStore.mode != mode || !settingsStore.modeChosen, !store.isApplying else { return }
        settingsStore.chooseMode(mode)
        Task { @MainActor in
            await settingsStore.applyGeneralToCore()
        }
    }

    // MARK: Rest route

    private var restWarningCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(String(format: "networks.proxy.restWarning".l10n, restName(store.effectiveRest)))
                    .font(.footnote)
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                switchRestToProxy()
            } label: {
                HStack(spacing: 8) {
                    if restBusy || store.isApplying { ProgressView() }
                    Text("networks.proxy.restAction".l10n)
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(Color(.systemBackground))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color(.label), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(restBusy || store.isApplying || coordinator.isBusy)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func switchRestToProxy() {
        guard !restBusy, !store.isApplying else { return }
        restBusy = true
        Task { @MainActor in
            defer { restBusy = false }
            await store.selectRest(.network(.proxy), client: client)
        }
    }

    // MARK: Subscription

    private var activeProfileName: String? {
        profileStore.activeProfile?.name
    }

    private var activeProfileSubtitle: String? {
        if let profile = profileStore.profiles.first(where: { $0.isActive }) {
            if let usage = profile.subscriptionInfo?.usageLine { return usage }
            if let updated = profile.updatedAt {
                return "\(ConcordRelativeTime.string(since: updated))"
            }
            return nil
        }
        if let id = profileStore.activeCustomProfileID,
           let custom = customStore.profiles.first(where: { $0.id == id }) {
            return ConcordRelativeTime.string(since: custom.updatedAt)
        }
        return nil
    }

    private var profileCount: Int {
        profileStore.profiles.count + customStore.profiles.count
    }

    private var subscriptionCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("networks.proxy.subscription".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if let name = activeProfileName {
                Menu {
                    profileMenuItems
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            if let subtitle = activeProfileSubtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.footnote)
                                    .foregroundStyle(Color(.label).opacity(0.55))
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                            }
                        }
                        Spacer(minLength: 8)
                        if profileCount > 1 {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    }
                    .frame(minHeight: 44)
                    .foregroundStyle(Color(.label))
                    .contentShape(Rectangle())
                }
                .disabled(store.isApplying)
                .tint(Color(.label))
                .accessibilityLabel(Text("\(("networks.proxy.subscription".l10n)): \(name)"))
            } else {
                Button {
                    showProfiles = true
                } label: {
                    HStack {
                        Text("networks.proxy.subscription.none".l10n)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder private var profileMenuItems: some View {
        ForEach(profileStore.profiles) { profile in
            Button {
                Task { @MainActor in await profileStore.activate(profile) }
            } label: {
                if profile.isActive {
                    Label(profile.name, systemImage: "checkmark")
                } else {
                    Text(profile.name)
                }
            }
        }
        ForEach(customStore.profiles) { custom in
            Button {
                Task { @MainActor in await profileStore.activateCustomProfile(custom) }
            } label: {
                if profileStore.activeCustomProfileID == custom.id {
                    Label(custom.name, systemImage: "checkmark")
                } else {
                    Text(custom.name)
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private var actionRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                actionCard(
                    icon: "square.stack.3d.up",
                    title: "networks.proxy.config".l10n,
                    subtitle: "networks.proxy.config.subtitle".l10n,
                    action: { showProfiles = true })
                actionCard(
                    icon: "wrench.and.screwdriver",
                    title: "networks.proxy.advanced".l10n,
                    subtitle: "networks.proxy.advanced.subtitle".l10n,
                    action: { showAdvanced = true })
            }
        } else {
            HStack(spacing: 10) {
                actionCard(
                    icon: "square.stack.3d.up",
                    title: "networks.proxy.config".l10n,
                    subtitle: "networks.proxy.config.subtitle".l10n,
                    action: { showProfiles = true })
                actionCard(
                    icon: "wrench.and.screwdriver",
                    title: "networks.proxy.advanced".l10n,
                    subtitle: "networks.proxy.advanced.subtitle".l10n,
                    action: { showAdvanced = true })
            }
        }
    }

    private func actionCard(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: icon)
                    .font(.body)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Advanced config sheet (reuses AdvancedConfigView and existing pages)

private struct ProxyAdvancedSheet: View {
    @State private var path: [AdvancedConfigDestination] = []

    var body: some View {
        NavigationStack(path: $path) {
            AdvancedConfigView(navigate: { path.append($0) })
                .navigationDestination(for: AdvancedConfigDestination.self) { destination in
                    destinationView(destination)
                        .concordNavBarBackground()
                        .modifier(FullScreenDragBack())
                }
        }
        .presentationDragIndicator(.visible)
        .presentationBackground(ConcordTheme.pageBackground)
    }

    @ViewBuilder private func destinationView(_ destination: AdvancedConfigDestination) -> some View {
        switch destination {
        case .advancedNetwork:
            NetworkSettingsView()
        case .advancedDns:
            DnsSettingsView()
        case .advancedRules:
            AddedRulesView()
        case .advancedScripts:
            ScriptsView()
        case .advancedProxies:
            CustomProxiesView()
        case .advancedProviders:
            ProvidersView()
        case .advancedFilters:
            FiltersView()
        case .iconSets:
            IconSetsView()
        }
    }
}
