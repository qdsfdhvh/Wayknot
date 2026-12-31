// Tailscale 网络页：状态、设备、出口节点、设置与浏览器授权登录。
import SwiftUI
import UIKit

struct TailscalePage: View {
    @EnvironmentObject private var client: ConcordClient
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store = NetworkStore.shared
    @ObservedObject private var coordinator = NetworkSwitchCoordinator.shared
    @ObservedObject private var tunnel = TunnelManager.shared
    @StateObject private var loginFlow = TailnetLoginFlow.shared

    @State private var settings = TailnetSettings.load()
    @State private var loadedSettings = TailnetSettings.load()
    @State private var status: ConcordMeshStatus?
    @State private var notice: String?
    @State private var error: String?
    @State private var busy = false
    @State private var restBusy = false
    @State private var pingResults: [String: String] = [:]
    @State private var confirmLogout = false
    @State private var moreExpanded = false
    @State private var offlineExpanded = false
    @State private var expandedPeers: Set<String> = []
    @State private var copiedLink = false

    init() {
#if DEBUG && targetEnvironment(simulator)
        _moreExpanded = State(initialValue: UserDefaults.standard.bool(forKey: "networksPreviewMoreSettings"))
        _offlineExpanded = State(initialValue: UserDefaults.standard.bool(forKey: "networksPreviewOfflineExpanded"))
        if let peer = UserDefaults.standard.string(forKey: "networksPreviewExpandedPeer") {
            _expandedPeers = State(initialValue: [peer])
        }
        if let host = UserDefaults.standard.string(forKey: "networksPreviewHostname") {
            var previewSettings = TailnetSettings.load()
            previewSettings.hostname = host
            _settings = State(initialValue: previewSettings)
            _loadedSettings = State(initialValue: previewSettings)
        }
#endif
    }

    private var previewLoginPhase: TailnetLoginFlow.Phase? {
#if DEBUG && targetEnvironment(simulator)
        guard NetworksPreview.isPreviewSample else { return nil }
        switch NetworksPreview.string("networksPreviewTsPhase")?.lowercased() {
        case "preparing": return .preparing
        case "requesting", "requestinglink": return .requestingLink
        case "waiting", "waitingauthorization": return .waitingAuthorization
        case "windowclosed": return .windowClosed
        case "needsapproval": return .needsApproval
        case "authorized": return .authorized
        case "failed": return .failed("tailnet.login.vpnDisconnected".l10n)
        default: return nil
        }
#else
        return nil
#endif
    }

    private var loginPhase: TailnetLoginFlow.Phase {
        previewLoginPhase ?? loginFlow.phase
    }

    private var displayedLoginURL: String? {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample, previewLoginPhase != nil {
            return NetworksPreview.string("networksPreviewLoginURL") ?? "https://login.tailscale.com/a/preview"
        }
#endif
        return loginFlow.loginURL
    }

    // MARK: State helpers

    private var networkState: NetworkState { store.state(for: .tailscale) }

    private var configured: Bool {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample && NetworksPreview.flag("networksPreviewTsUnconfigured") {
            return false
        }
#endif
        return networkState.isConfigured
    }

    private var vpnConnected: Bool {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample { return networkState.isLive }
#endif
        return tunnel.status == .connected
    }

    private var vpnConnecting: Bool {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample { return false }
#endif
        return tunnel.status == .connecting || tunnel.status == .reasserting
    }

    private var effectiveStatus: ConcordMeshStatus? {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample {
            let base: ConcordMeshStatus?
            switch NetworksPreview.string("networksPreviewTsState")?.lowercased() {
            case "needsapproval", "needsmachineauth":
                base = Self.previewStatus(from: store.meshStatus, state: "needsapproval", login: store.meshStatus?.login ?? ConcordMeshLogin(state: "idle"))
            case "loggedout":
                base = Self.loggedOutStatus(from: store.meshStatus)
            case "failed":
                base = Self.previewStatus(from: store.meshStatus, state: "failed", login: store.meshStatus?.login ?? ConcordMeshLogin(state: "idle"))
            case "needslogin":
                base = Self.loggedOutStatus(from: store.meshStatus)
            case "windowclosed":
                base = Self.loggedOutStatus(from: store.meshStatus)
            default:
                base = store.meshStatus
            }
            return base?.clearingStaleSessionData()
        }
#endif
        guard vpnConnected else { return nil }
        let raw = status
            ?? ((loginFlow.isBusy || loginFlow.phase == .authorized) ? loginFlow.status : nil)
            ?? store.meshStatus
        return raw?.clearingStaleSessionData()
    }

    private var needsApproval: Bool {
        if loginPhase == .needsApproval { return true }
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample, NetworksPreview.string("networksPreviewTsState")?.lowercased() == "needsapproval" {
            return true
        }
#endif
        guard let state = effectiveStatus?.state.lowercased() else { return false }
        return state == "needsapproval" || state == "needsmachineauth"
    }

    private var isLoggedIn: Bool {
        switch loginPhase {
        case .preparing, .requestingLink, .waitingAuthorization, .windowClosed,
             .needsApproval, .failed:
            return false
        case .idle, .authorized:
            break
        }
        if loginPhase == .authorized, effectiveStatus == nil { return true }
        guard let value = effectiveStatus?.deviceListStatus else { return false }
        return value.isLoggedInSession
    }

    private static func realDeviceName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if name == "本机" || name == "networks.tailscale.selfDevice".l10n { return nil }
        return name
    }

    private static func loggedOutStatus(from base: ConcordMeshStatus?) -> ConcordMeshStatus? {
        guard let base else { return nil }
        return ConcordMeshStatus(
            network: base.network,
            state: "needslogin",
            login: ConcordMeshLogin(state: "idle"),
            error: nil,
            name: base.name,
            own: nil,
            exitNode: base.exitNode,
            peers: [])
    }

    private static func previewStatus(from base: ConcordMeshStatus?, state: String,
                                      login: ConcordMeshLogin) -> ConcordMeshStatus? {
        guard let base else { return nil }
        return ConcordMeshStatus(
            network: base.network,
            state: state,
            login: login,
            error: nil,
            name: base.name,
            own: base.own,
            exitNode: base.exitNode,
            peers: base.peers)
    }

    private var visualState: NetworkVisualState {
        let base: NetworkVisualState
        if !configured { base = .unconfigured }
        else if !networkState.isEnabled { base = .disabled }
        else if !vpnConnected { base = vpnConnecting ? .connecting : .vpnOff }
        else if loginPhase == .waitingAuthorization || loginPhase == .windowClosed || loginPhase == .requestingLink || loginPhase == .preparing { base = .notLoggedIn }
        else if needsApproval { base = .notLoggedIn }
        else if isLoggedIn {
            if case .failed = loginPhase { base = .failed } else { base = .connected }
        } else if let value = effectiveStatus, value.state.lowercased() == "failed" { base = .failed }
        else if case .failed = loginPhase { base = .failed }
        else if let value = effectiveStatus, value.state.lowercased() == "failed" { base = .failed }
        else { base = .notLoggedIn }
        return NetworkPresentationRules.switchState(
            base: base, id: .tailscale, isEnabled: networkState.isEnabled,
            pendingID: coordinator.pendingID, pendingValue: coordinator.pendingValue)
    }

    // MARK: Body

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                NetworkHeaderCard(
                    id: .tailscale,
                    isConfigured: configured,
                    isEnabled: networkState.isEnabled,
                    visualState: visualState,
                    store: store,
                    coordinator: coordinator,
                    onSet: { newValue in
                        if newValue && !isLoggedIn && !needsApproval {
                            startBrowserLogin()
                            return
                        }
                        Task { await coordinator.setEnabled(newValue, for: .tailscale, store: store, client: client) }
                    })
                if let error, !error.isEmpty {
                    NetworkMessageBanner(message: error) { self.error = nil }
                }
                if let notice, !notice.isEmpty {
                    NetworkMessageBanner(message: notice) { self.notice = nil }
                }
                content
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, ConcordTheme.tabBarClearance)
        }
        .background(ConcordTheme.pageBackground)
        .refreshable { await refresh() }
        .task {
            reloadSettingsFromDisk()
            while !Task.isCancelled {
                if TunnelManager.shared.isAppForeground {
                    await refresh()
                }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
            }
        }
        .onChange(of: networkState.isEnabled) { _, enabled in
            if settings.enable != enabled { settings.enable = enabled }
            if loadedSettings.enable != enabled { loadedSettings.enable = enabled }
        }
        .onChange(of: networkState.isConfigured) { _, _ in reloadSettingsFromDisk() }
        .onChange(of: loginFlow.phase) { _, phase in
            switch phase {
            case .authorized:
                // 换账号 / 重新登录：先丢掉旧会话的设备，再读取新账号。
                store.clearMeshData()
                status = nil
                pingResults = [:]
                expandedPeers = []
                reloadSettingsFromDisk()
                Task { await refresh() }
            case .preparing, .requestingLink, .waitingAuthorization, .windowClosed,
                 .needsApproval, .failed:
                store.clearMeshData()
                pingResults = [:]
                expandedPeers = []
            case .idle:
                reloadSettingsFromDisk()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            loginFlow.checkNow(client: client)
            Task { await refresh() }
        }
        .confirmationDialog("networks.tailscale.logoutConfirm".l10n, isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("networks.tailscale.logout".l10n, role: .destructive) {
                Task { @MainActor in
                    guard !busy else { return }
                    busy = true
                    defer { busy = false }
                    do {
                        try await client.meshLogout()
                        loginFlow.reset()
                        status = nil
                        pingResults = [:]
                        expandedPeers = []
                        offlineExpanded = false
                        store.clearMeshData()
                        error = nil
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
            Button("common.cancel".l10n, role: .cancel) {}
        }
    }

    @ViewBuilder private var content: some View {
        if !configured {
            if loginPhase != .idle {
                loginProgressCard
            } else {
                NetworkIntroCard(
                    title: "networks.tailscale.notLoggedIn".l10n,
                    message: "networks.tailscale.intro".l10n,
                    actionTitle: "networks.tailscale.start".l10n,
                    action: startBrowserLogin)
            }
            moreSettingsSection
        } else if !networkState.isEnabled {
            NetworkReasonCard(
                icon: "power",
                title: "networks.status.disabled".l10n,
                message: "networks.tailscale.enableHint".l10n)
            moreSettingsSection
        } else if !vpnConnected {
            if loginPhase != .idle {
                loginProgressCard
            } else {
                NetworkReasonCard(
                    icon: "wifi.slash",
                    title: "networks.tailscale.devices".l10n,
                    message: vpnConnecting ? "networks.tailscale.connectingReason".l10n : "networks.tailscale.vpnOffReason".l10n)
            }
            settingsSection
            moreSettingsSection
        } else if needsApproval {
            needsApprovalCard
            moreSettingsSection
        } else if !isLoggedIn {
            // 任何时候只有一张卡片：登录进行中显示进度/失败，否则显示登录入口。
            if loginPhase != .idle {
                loginProgressCard
            } else {
                NetworkIntroCard(
                    title: "networks.tailscale.notLoggedIn".l10n,
                    message: "networks.tailscale.loggedOutHint".l10n,
                    actionTitle: "networks.tailscale.start".l10n,
                    action: startBrowserLogin)
            }
            moreSettingsSection
        } else {
            if loginPhase != .idle { loginProgressCard }
            devicesSection
            exitNodeSection
            settingsSection
            moreSettingsSection
        }
    }

    @ViewBuilder private var needsApprovalCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hourglass")
                    .foregroundStyle(.orange)
                Text("networks.tailscale.login.needsApprovalTitle".l10n)
                    .font(.headline)
                    .foregroundStyle(Color(.label))
            }
            Text("networks.tailscale.login.needsApprovalHint".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                loginFlow.openAdminConsole()
            } label: {
                Text("networks.tailscale.login.openAdmin".l10n)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                loginFlow.cancel()
            } label: {
                Text("networks.tailscale.cancelWait".l10n)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: Devices

    private var deviceCatalog: TailnetDeviceCatalog {
        guard isLoggedIn, let value = effectiveStatus?.deviceListStatus else {
            return TailnetDeviceCatalog(own: nil, onlinePeers: [], offlinePeers: [])
        }
        func input(_ peer: ConcordMeshPeer) -> TailnetDeviceInput {
            TailnetDeviceInput(id: peer.id, name: peer.name, dnsName: peer.dnsName,
                               addrs: peer.addrs, os: peer.os, online: peer.online,
                               exitOption: peer.exitOption, lastSeen: peer.lastSeen,
                               keyExpiry: peer.keyExpiry, routes: peer.routes,
                               rx: peer.rx, tx: peer.tx)
        }
        return TailnetDeviceRules.catalog(own: value.own.map(input),
                                          peers: value.peers.map(input))
    }

    @ViewBuilder private var devicesSection: some View {
        let catalog = deviceCatalog
        let peers = catalog.onlinePeers
        let offline = catalog.offlinePeers
        VStack(alignment: .leading, spacing: 8) {
            NetworkSectionHeader("networks.tailscale.devices".l10n) {
                if effectiveStatus != nil {
                    Text(String(format: "networks.tailscale.onlineCount".l10n, "\(catalog.onlineCount)"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if effectiveStatus == nil {
                loadingCard("networks.tailscale.loadingDevices".l10n)
            } else if catalog.own == nil && peers.isEmpty && offline.isEmpty {
                NetworkReasonCard(
                    icon: "person.2",
                    title: "networks.tailscale.noDevices".l10n,
                    message: "networks.tailscale.noDevicesHint".l10n)
            } else {
                VStack(spacing: 0) {
                    if let own = catalog.own {
                        TailscaleOwnRow(device: own)
                        if !peers.isEmpty || !offline.isEmpty {
                            UpstreamDivider(leading: 37, trailing: 16)
                        }
                    }
                    ForEach(peers) { peer in
                        TailscalePeerRow(
                            peer: peer,
                            expanded: expandedPeers.contains(peer.id),
                            pingResult: pingResults[peer.id],
                            onToggle: { togglePeer(peer.id) },
                            onPing: { ping(peer) },
                            onOpenAdmin: { openURL(TailnetDeviceRules.adminMachinesURL) })
                        if peer.id != peers.last?.id || !offline.isEmpty {
                            UpstreamDivider(leading: 37, trailing: 16)
                        }
                    }
                    if !offline.isEmpty {
                        Button {
                            let animation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
                            withAnimation(animation) { offlineExpanded.toggle() }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "wifi.slash")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(String(format: "networks.tailscale.offlineDevices".l10n, "\(offline.count)"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(.label))
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(offlineExpanded ? 180 : 0))
                            }
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(Text(offlineExpanded ? "networks.more.expanded".l10n : "networks.more.collapsed".l10n))
                        if offlineExpanded {
                            UpstreamDivider(leading: 37, trailing: 16)
                            ForEach(offline) { peer in
                                TailscalePeerRow(
                                    peer: peer,
                                    expanded: expandedPeers.contains(peer.id),
                                    pingResult: pingResults[peer.id],
                                    onToggle: { togglePeer(peer.id) },
                                    onPing: { ping(peer) },
                                    onOpenAdmin: { openURL(TailnetDeviceRules.adminMachinesURL) })
                                if peer.id != offline.last?.id {
                                    UpstreamDivider(leading: 37, trailing: 16)
                                }
                            }
                        }
                    }
                }
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
        }
    }

    private func loadingCard(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func togglePeer(_ id: String) {
        let animation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
        withAnimation(animation) {
            if expandedPeers.contains(id) { expandedPeers.remove(id) } else { expandedPeers.insert(id) }
        }
    }

    private func ping(_ peer: TailnetDevice) {
        run {
            guard let address = peer.addrs.first else {
                throw ConcordClientError.transport("networks.tailscale.pingNoAddress".l10n)
            }
            let result = try await client.meshPing(address)
            // Disco ping: the device answers it even when it refuses every
            // connection, so the result must not read as "services work".
            pingResults[peer.id] = String(
                format: "networks.tailscale.pingResult".l10n,
                Double(result.latencyUs) / 1000,
                result.path,
                result.via) + "\n" + "networks.tailscale.pingServiceHint".l10n
        }
    }

    // MARK: Exit node

    private var exitPeers: [ConcordMeshPeer] {
        guard isLoggedIn else { return [] }
        return (effectiveStatus?.otherPeers ?? []).filter { $0.exitOption }
    }

    private var selectedExitNode: String {
        if !settings.exitNode.isEmpty { return settings.exitNode }
        return effectiveStatus?.exitNode ?? ""
    }

    private func exitValue(for peer: ConcordMeshPeer) -> String {
        peer.addrs.first ?? peer.name
    }

    private func isExitSelected(_ peer: ConcordMeshPeer) -> Bool {
        let value = exitValue(for: peer)
        return selectedExitNode == value || effectiveStatus?.exitNode == peer.id || settings.exitNode == peer.id
    }

    private var exitNoneSelected: Bool {
        selectedExitNode.isEmpty && (effectiveStatus?.exitNode.isEmpty ?? true)
    }

    private var exitSectionDisabled: Bool {
        busy || restBusy || store.isApplying || !vpnConnected
    }

    private var exitNodeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NetworkSectionHeader("networks.tailscale.exitNode".l10n)
            Text("networks.tailscale.exitExplain".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                exitRow(title: "networks.tailscale.exitNone".l10n, selected: exitNoneSelected) {
                    setExitNode("")
                }
                UpstreamDivider(leading: 16, trailing: 16)
                exitRow(title: "networks.tailscale.exitAuto".l10n, selected: selectedExitNode == "auto:any") {
                    setExitNode("auto:any")
                }
                ForEach(exitPeers) { peer in
                    UpstreamDivider(leading: 16, trailing: 16)
                    exitRow(title: peer.name, selected: isExitSelected(peer)) {
                        setExitNode(exitValue(for: peer))
                    }
                }
            }
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            exitRestAction
        }
    }

    private func exitRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(exitSectionDisabled)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    @ViewBuilder private var exitRestAction: some View {
        if !selectedExitNode.isEmpty {
            if store.selectedRest == .network(.tailscale) {
                Text("networks.tailscale.restNow".l10n)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            } else {
                Button {
                    switchRestToTailscale()
                } label: {
                    HStack(spacing: 8) {
                        if restBusy || store.isApplying { ProgressView() }
                        Text("networks.rest.setTo".l10n)
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Color(.systemBackground))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(restBusy || store.isApplying || busy)
            }
        }
    }

    private func switchRestToTailscale() {
        guard !restBusy, !store.isApplying else { return }
        restBusy = true
        Task { @MainActor in
            defer { restBusy = false }
            await store.selectRest(.network(.tailscale), client: client)
        }
    }

    private func setExitNode(_ node: String) {
        guard !busy, !store.isApplying else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await client.meshSetExitNode(node)
                var saved = TailnetSettings.load()
                saved.exitNode = node
                try saved.save()
                settings.exitNode = node
                loadedSettings.exitNode = node
                store.refresh()
                if node.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let fallback = NetworkRouting.tailnetExitClearedFallback(
                       selected: store.selectedRest, effective: store.effectiveRest) {
                    await store.selectRest(fallback, client: client)
                    notice = String(format: "networks.tailscale.exitClearedFallback".l10n, fallbackLabel(fallback))
                } else {
                    notice = nil
                }
                if client.mode == .live, TunnelManager.shared.status == .connected {
                    status = try? await client.meshStatus()
                }
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func fallbackLabel(_ route: RestRoute) -> String {
        switch route {
        case .direct: return "common.direct".l10n
        case .network(.proxy): return "home.network.proxy".l10n
        case .network(.wireguard): return "home.network.wireguard".l10n
        case .network(.tailscale): return "home.network.tailscale".l10n
        default: return "common.direct".l10n
        }
    }

    private func reloadSettingsFromDisk() {
        let latest = TailnetSettings.load()
        settings = latest
        loadedSettings = latest
    }

    // MARK: Settings

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NetworkSectionHeader("networks.tailscale.settings".l10n)
            VStack(spacing: 0) {
                toggleRow("networks.tailscale.acceptRoutes".l10n, isOn: settingBinding(\.acceptRoutes))
                UpstreamDivider(leading: 16, trailing: 16)
                toggleRow("networks.tailscale.allowLAN".l10n, isOn: settingBinding(\.allowLAN))
                if isLoggedIn && vpnConnected {
                    UpstreamDivider(leading: 16, trailing: 16)
                    Button(role: .destructive) {
                        confirmLogout = true
                    } label: {
                        Text("networks.tailscale.logout".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                            .padding(.horizontal, 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || store.isApplying || !vpnConnected)
                }
            }
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
        }
        .tint(ConcordTheme.accent)
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .disabled(busy || store.isApplying)
    }

    private func settingBinding(_ keyPath: WritableKeyPath<TailnetSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                guard !busy, !store.isApplying else { return }
                settings[keyPath: keyPath] = newValue
                applySettings()
            })
    }

    private var moreSettingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                let animation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
                withAnimation(animation) { moreExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("networks.buttons.moreSettings".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(moreExpanded ? 180 : 0))
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(moreExpanded ? "networks.more.expanded".l10n : "networks.more.collapsed".l10n))

            if moreExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    fieldRow("networks.tailscale.hostname".l10n, text: $settings.hostname)
                    if !TailnetDeviceRules.isAllowedHostname(settings.hostname) {
                        Text("networks.tailscale.hostnameInvalid".l10n)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("networks.tailscale.hostnameHint".l10n)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    fieldRow("networks.tailscale.controlURL".l10n, text: $settings.controlURL)
                    fieldRow("networks.tailscale.dialerProxy".l10n, text: $settings.dialerProxy)
                    secureFieldRow("networks.tailscale.authKey".l10n, text: $settings.authKey)
                    Toggle(isOn: $settings.ephemeral) {
                        Text("networks.tailscale.ephemeral".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .tint(ConcordTheme.accent)
                    .frame(minHeight: 44)
                    Button {
                        applySettings()
                    } label: {
                        HStack(spacing: 8) {
                            if busy || store.isApplying { ProgressView() }
                            Text((TunnelManager.shared.status == .connected
                                  ? "networks.tailscale.saveRestart"
                                  : "networks.tailscale.saveApply").l10n)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(Color(.systemBackground))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || store.isApplying || !TailnetDeviceRules.isAllowedHostname(settings.hostname))
                }
                .padding(16)
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .disabled(busy || store.isApplying)
            }
        }
    }

    private func fieldRow(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(title, text: text)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func secureFieldRow(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField(title, text: text)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func applySettings() {
        guard !busy else { return }
        guard TailnetDeviceRules.isAllowedHostname(settings.hostname) else {
            self.error = "networks.tailscale.hostnameInvalid".l10n
            return
        }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let latest = TailnetSettings.load()
                let saved = settings.merging(onto: latest, from: loadedSettings)
                try saved.save()
                settings = saved
                loadedSettings = saved
                store.refresh()
                await store.tailscaleConfigurationChanged(enabled: saved.enable, client: client)
                if client.mode == .live, TunnelManager.shared.status == .connected {
                    status = try? await client.meshStatus()
                }
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Login

    private func startBrowserLogin() {
        error = nil
        loginFlow.start(client: client)
    }

    @ViewBuilder private var loginProgressCard: some View {
        switch loginPhase {
        case .idle:
            EmptyView()
        case .preparing:
            progressCard(text: "networks.tailscale.login.preparing".l10n) {
                loginFlow.cancel()
            }
        case .requestingLink:
            progressCard(text: "networks.tailscale.login.requesting".l10n) {
                loginFlow.cancel()
            }
        case .waitingAuthorization:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("networks.tailscale.login.waiting".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                }
                Text("networks.tailscale.login.waitingHint".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                loginBackupButtons
                Button {
                    loginFlow.cancel()
                } label: {
                    Text("networks.tailscale.cancelWait".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        case .windowClosed:
            VStack(alignment: .leading, spacing: 10) {
                Text("networks.tailscale.login.windowClosedTitle".l10n)
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                Text("networks.tailscale.login.windowClosedHint".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    loginFlow.reopen(client: client)
                } label: {
                    Text(displayedLoginURL == nil
                         ? "networks.tailscale.login.getNewLink".l10n
                         : "networks.tailscale.login.continue".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.systemBackground))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                loginBackupButtons
                Button {
                    loginFlow.cancel()
                } label: {
                    Text("networks.tailscale.cancelWait".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        case .needsApproval:
            needsApprovalCard
        case .authorized:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("networks.tailscale.login.authorized".l10n)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.label))
                Spacer(minLength: 0)
            }
            .padding(16)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Text("networks.tailscale.login.failedTitle".l10n)
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Text("networks.tailscale.login.failedNext".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button {
                        loginFlow.start(client: client)
                    } label: {
                        Text("common.retry".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color(.label), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        loginFlow.cancel()
                    } label: {
                        Text("networks.tailscale.cancelWait".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    @ViewBuilder private var loginBackupButtons: some View {
        if displayedLoginURL != nil {
            VStack(spacing: 8) {
                Button {
                    loginFlow.openInSystemBrowser()
                } label: {
                    Text("networks.tailscale.openAuthInSafari".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    _ = loginFlow.copyLoginLink()
                    copiedLink = true
                } label: {
                    Text(copiedLink ? "common.copied".l10n : "networks.tailscale.login.copyLink".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func progressCard(text: String, onCancel: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProgressView()
                Text(text).font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button(action: onCancel) {
                Text("networks.tailscale.cancelWait".l10n)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: Networking / actions

    @MainActor private func refresh() async {
#if DEBUG && targetEnvironment(simulator)
        if NetworksPreview.isPreviewSample { return }
#endif
        guard client.mode == .live, !busy else { return }
        if loginFlow.isBusy { return }
        guard TunnelManager.shared.status == .connected else {
            status = nil
            return
        }
        do {
            // rc: own node is not a peer; appmem: unchanged status never publishes.
            let latest = (try await client.meshStatus()).excludingOwnPeer()
            if status != latest { status = latest }
            loginFlow.observe(status: latest)
            error = nil
            await store.refreshMesh(client: client)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await action()
                if client.mode == .live, TunnelManager.shared.status == .connected {
                    status = try? await client.meshStatus()
                }
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private static func safeURL(_ value: String) -> URL? {
        guard let url = URL(string: value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else { return nil }
        return url
    }
}

// MARK: - Device row

private struct TailscaleOwnRow: View {
    let device: TailnetDevice

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(Color(.label))
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name.isEmpty ? "networks.tailscale.selfDevice".l10n : device.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("networks.tailscale.thisDevice".l10n)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(.label))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(NetworkUI.controlFill, in: Capsule())
                }
                if !device.addrs.isEmpty {
                    Text(device.addrs.joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text("networks.tailscale.online".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct TailscalePeerRow: View {
    let peer: TailnetDevice
    let expanded: Bool
    let pingResult: String?
    let onToggle: () -> Void
    let onPing: () -> Void
    let onOpenAdmin: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(peer.online ? Color(.label) : Color.clear)
                        .overlay(Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: peer.online ? 0 : 1.5))
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(peer.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detailLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text(statusText)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(accessibilityText))
            .accessibilityHint(Text("networks.tailscale.deviceHint".l10n))

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !peer.dnsName.isEmpty {
                        detailRow("networks.tailscale.dnsName".l10n, peer.dnsName)
                    }
                    if !peer.os.isEmpty {
                        detailRow("networks.tailscale.system".l10n, peer.os)
                    }
                    if !peer.online && peer.lastSeen > 0 {
                        detailRow("networks.tailscale.lastSeen".l10n, Self.lastSeenText(peer.lastSeen))
                    }
                    if peer.keyExpiry > 0 {
                        detailRow("networks.tailscale.keyExpiry".l10n,
                                  Date(timeIntervalSince1970: Double(peer.keyExpiry) / 1000).formatted(date: .abbreviated, time: .omitted))
                    }
                    if !peer.routes.isEmpty {
                        detailRow("networks.tailscale.routes".l10n, peer.routes.joined(separator: ", "))
                    }
                    detailRow("networks.tailscale.traffic".l10n,
                              "↓ \(Self.bytes(peer.rx))  ↑ \(Self.bytes(peer.tx))")
                    if !peer.online && peer.legacyConcordName {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("networks.tailscale.legacyConcordHint".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button(action: onOpenAdmin) {
                                Text("networks.tailscale.openAdmin".l10n)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color(.label))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                                    .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 2)
                    }
                    if let pingResult {
                        Text(pingResult)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if !peer.addrs.isEmpty {
                            actionButton(copied ? "common.copied".l10n : "networks.tailscale.copyAddress".l10n) {
                                UIPasteboard.general.string = peer.addrs.joined(separator: ", ")
                                copied = true
                            }
                        }
                        actionButton("networks.tailscale.ping".l10n, action: onPing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var statusText: String {
        if peer.online { return "networks.tailscale.online".l10n }
        if peer.lastSeen > 0 { return Self.lastSeenText(peer.lastSeen) }
        return "networks.tailscale.offline".l10n
    }

    private static func lastSeenText(_ millis: Int64) -> String {
        let relative = Date(timeIntervalSince1970: Double(millis) / 1000)
            .formatted(.relative(presentation: .named))
        return String(format: "networks.tailscale.lastOnlineAgo".l10n, relative)
    }

    private var detailLine: String {
        var parts: [String] = []
        if !peer.addrs.isEmpty { parts.append(peer.addrs.joined(separator: ", ")) }
        if !peer.os.isEmpty { parts.append(peer.os) }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = [peer.name, statusText]
        if !peer.addrs.isEmpty { parts.append(peer.addrs.joined(separator: ", ")) }
        if !peer.os.isEmpty { parts.append(peer.os) }
        return parts.joined(separator: "，")
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.footnote)
                .foregroundStyle(Color(.label))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.label))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
}
