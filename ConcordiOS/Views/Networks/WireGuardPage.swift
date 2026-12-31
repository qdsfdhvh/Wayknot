import SwiftUI

// MARK: - 外部打开 WireGuard 链接 / .conf 文件的待确认队列

@MainActor
final class WireGuardPendingImport: ObservableObject {
    static let shared = WireGuardPendingImport()

    @Published var draft: WireGuardImport.Draft?
    @Published var errorMessage: String?

    private init() {}

    func receive(url: URL) async {
        if url.isFileURL {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let text = try WireGuardImport.readConfigFile(at: url)
                let name = url.deletingPathExtension().lastPathComponent
                draft = try await WireGuardImport.parseDraftOffMain(text, suggestedName: name)
            } catch let error as WireGuardImport.ImportError {
                errorMessage = error.localizedDescription
            } catch {
                errorMessage = "wg.page.openFileFailed".l10n + "：" + error.localizedDescription
            }
            return
        }
        do {
            draft = try await WireGuardImport.draftForLink(url.absoluteString)
        } catch let error as WireGuardImport.ImportError {
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - WireGuard 页

struct WireGuardPage: View {
    /// 由网络页框架接管弹层时使用；nil 时页面自己弹出。
    var onAddNetwork: (() -> Void)?
    var onScan: (() -> Void)?

    init(onAddNetwork: (() -> Void)? = nil, onScan: (() -> Void)? = nil) {
        self.onAddNetwork = onAddNetwork
        self.onScan = onScan
    }

    @EnvironmentObject private var profileStore: ProfileStore
    @EnvironmentObject private var client: ConcordClient
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @ObservedObject private var networkStore = NetworkStore.shared
    @ObservedObject private var coordinator = NetworkSwitchCoordinator.shared
    @ObservedObject private var notice = WireGuardNotice.shared
    @ObservedObject private var applyCoordinator = WireGuardApplyCoordinator.shared
    @ObservedObject private var pendingImport = WireGuardPendingImport.shared
    @StateObject private var store = CustomProxyStore()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var busyNodeID: String?
    @State private var message: String?
    @State private var showAddSheet = false
    @State private var showScanner = false
    @State private var pendingScanned: String?
    @State private var unifiedInitial = ""
    @State private var unifiedAutoImport = false
    @State private var showUnifiedImport = false
    @State private var confirmDraft: WireGuardImport.Draft?
    @State private var editSheet: NodeEditSheetItem?
    @State private var editingProxy: CustomProxy?
    @State private var editingRaw: WGRawEditItem?
    @State private var pendingDelete: WGNodeRow?
    @State private var didPreviewSetup = false
    @State private var isParsingScanned = false
    /// Nodes that take over no home subnet and were not told that is fine, by row id.
    @State private var homeQuestions: [String: WireGuardHomeNode] = [:]
    /// Endpoint names without an IPv4 address while IPv6 is off.
    @State private var serversNeedingIPv6: Set<String> = []

    private var wgState: NetworkState {
        networkStore.state(for: .wireguard)
    }

    private var nodes: [WGNodeRow] {
#if DEBUG && targetEnvironment(simulator)
        if let mode = UserDefaults.standard.string(forKey: "uiPreviewWG")?.lowercased() {
            switch mode {
            case "empty": return []
            case "unavailable", "nodes", "enabling": return WGPreview.fixtureNodes()
            default: break
            }
        }
#endif
        var out: [WGNodeRow] = []
        let summaries = Dictionary(networkStore.wireGuardNodes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for proxy in store.proxies where proxy.type == "wireguard" && !proxy.name.isEmpty {
            let summary = summaries[proxy.name]
            let allowed = summary?.allowedIPs ?? Self.allowedIPs(of: proxy)
            let claims = summary?.claims ?? proxy.effectiveWireGuardClaims
            let endpoint = summary?.endpoint.isEmpty == false
                ? summary!.endpoint
                : (proxy.server.isEmpty ? "\(proxy.port)" : "\(proxy.server):\(proxy.port)")
            out.append(WGNodeRow(id: "form-\(proxy.id)", name: proxy.name,
                                 endpoint: endpoint, claims: claims, allowedIPs: allowed,
                                 source: .form(proxy.id)))
        }
        for (index, raw) in store.rawProxies.enumerated() {
            guard case .object(let dict) = raw,
                  dict["type"]?.stringValue == "wireguard",
                  let name = dict["name"]?.stringValue, !name.isEmpty else { continue }
            let summary = summaries[name]
            var allowed: [String] = []
            if let arr = dict["allowed-ips"]?.arrayValue {
                allowed.append(contentsOf: arr.compactMap { $0.stringValue })
            }
            if let peers = dict["peers"]?.arrayValue {
                for peer in peers {
                    if let arr = peer.objectValue?["allowed-ips"]?.arrayValue {
                        allowed.append(contentsOf: arr.compactMap { $0.stringValue })
                    }
                }
            }
            if allowed.isEmpty, dict["ip"]?.stringValue?.isEmpty == false { allowed.append("0.0.0.0/0") }
            if allowed.isEmpty, dict["ipv6"]?.stringValue?.isEmpty == false { allowed.append("::/0") }
            let server = dict["server"]?.stringValue ?? ""
            var port = ""
            if case .int(let value)? = dict["port"] { port = String(value) }
            if case .double(let value)? = dict["port"] { port = String(Int(value)) }
            let endpoint = summary?.endpoint.isEmpty == false
                ? summary!.endpoint
                : (server.isEmpty ? port : (port.isEmpty ? server : "\(server):\(port)"))
            let explicitClaims = dict["claims"]?.arrayValue?.compactMap { $0.stringValue }
            let claims = summary?.claims
                ?? explicitClaims
                ?? WireGuardImport.nonDefaultAllowedIPs(allowed)
            out.append(WGNodeRow(id: "raw-\(index)", name: name, endpoint: endpoint,
                                 claims: claims, allowedIPs: allowed, source: .raw(index)))
        }
        return out
    }

    private static func allowedIPs(of proxy: CustomProxy) -> [String] {
        var ips = proxy.wgAllowedIps
        for peer in proxy.wireGuardExtraPeers {
            for ip in peer.allowedIps where !ips.contains(ip) { ips.append(ip) }
        }
        if ips.isEmpty {
            if !proxy.wgIp.isEmpty { ips.append("0.0.0.0/0") }
            if !proxy.wgIpv6.isEmpty { ips.append("::/0") }
        }
        return ips
    }

    private func unavailableReason(for name: String) -> String? {
#if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.string(forKey: "uiPreviewWG")?.lowercased() == "unavailable",
           name == "公司" {
            return "与代理组重名，请重命名其中一个"
        }
#endif
        return networkStore.wireGuardUnavailableReasons[name]
    }

    private var isSelectedRestNode: (WGNodeRow) -> Bool {
        { node in
            networkStore.selectedRest == .network(.wireguard) && networkStore.restNode == node.name
        }
    }

    private var effectiveDynamicType: DynamicTypeSize {
#if DEBUG && targetEnvironment(simulator)
        if let raw = UserDefaults.standard.string(forKey: "uiPreviewDynamicType")?.lowercased() {
            switch raw {
            case "accessibility1": return .accessibility1
            case "accessibility2": return .accessibility2
            case "accessibility3": return .accessibility3
            case "accessibility4": return .accessibility4
            case "accessibility5": return .accessibility5
            case "xxlarge": return .xxLarge
            case "xxxlarge": return .xxxLarge
            default: break
            }
        }
#endif
        return dynamicTypeSize
    }

    var body: some View {
        pageContent
            .dynamicTypeSize(effectiveDynamicType)
            .sheet(isPresented: $showAddSheet) { addSheet }
            .sheet(isPresented: $showUnifiedImport) { unifiedSheet }
            .fullScreenCover(isPresented: $showScanner, onDismiss: consumePendingScanned) { scannerCover }
            .sheet(item: $confirmDraft) { draft in confirmSheet(draft) }
            .sheet(item: $editSheet) { item in editSheetView(item) }
            .sheet(item: $editingProxy) { proxy in proxySheet(proxy) }
            .sheet(item: $editingRaw) { item in rawSheet(item) }
            .alert(String(format: "wg.page.deleteTitle".l10n, pendingDelete?.name ?? ""),
                   isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } })) {
                Button("wg.common.delete".l10n, role: .destructive) {
                    let target = pendingDelete
                    pendingDelete = nil
                    if let target { Task { await deleteNode(target) } }
                }
                Button("wg.common.cancel".l10n, role: .cancel) { pendingDelete = nil }
            } message: {
                Text("wg.page.deleteMessage".l10n)
            }
            .alert("wg.page.openFailed".l10n, isPresented: Binding(
                get: { pendingImport.errorMessage != nil },
                set: { if !$0 { pendingImport.errorMessage = nil } })) {
                Button("wg.common.ok".l10n, role: .cancel) { pendingImport.errorMessage = nil }
            } message: {
                Text(pendingImport.errorMessage ?? "")
            }
            .onChange(of: pendingImport.draft?.id) { _, _ in
                if let draft = pendingImport.draft {
                    pendingImport.draft = nil
                    confirmDraft = draft
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .customProxyStoreDidChange)) { _ in
                // AddNetworkSheet (presented by NetworksView, not this page)
                // writes through its own CustomProxyStore instance; reload
                // this page's copy and NetworkStore's home-card nodes now.
                store.load()
                NetworkStore.shared.refreshWireGuardRoutes()
            }
            .onReceive(store.$proxies.combineLatest(store.$rawProxies)) { proxies, rawProxies in
                homeQuestions = Self.homeQuestions(proxies: proxies, rawProxies: rawProxies)
            }
            .task(id: endpointCheckID) { await checkEndpoints() }
            .onAppear {
                store.load()
                networkStore.refresh()
            }
            .onChange(of: showAddSheet) { _, shown in
                if !shown {
                    store.load()
                    networkStore.refresh()
                }
            }
            .onChange(of: showUnifiedImport) { _, shown in
                if !shown {
                    store.load()
                    networkStore.refresh()
                }
            }
            .onChange(of: showScanner) { _, shown in
                if !shown {
                    store.load()
                    networkStore.refresh()
                }
            }
            .overlay {
                if isParsingScanned {
                    ZStack {
                        Color.black.opacity(0.18).ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("wg.parse.inProgress".l10n)
                                .font(.subheadline)
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
            .task {
                consumePendingImport()
                applyPreviewIfNeeded()
                networkStore.refresh()
                applyCoordinator.resume(profileStore: profileStore, client: client)
            }
    }

    private var pageContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard
                if !nodes.isEmpty { trafficCard }
                applyStatusBanner
                noticeBanner
                nodeSection
                if wgState.isLive { footnote("wg.page.statusNote".l10n) }
                footnote("wg.page.defaultRouteNote".l10n)
                if let wgMessage = networkStore.message, !wgMessage.isEmpty {
                    messageBanner(wgMessage, isError: true)
                }
                if let message, !message.isEmpty {
                    messageBanner(message, isError: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(ConcordTheme.pageBackground.ignoresSafeArea())
    }

    @ViewBuilder
    private var applyStatusBanner: some View {
        if let progress = applyCoordinator.progress {
            HStack(alignment: .center, spacing: 10) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("wg.apply.progress".l10n)
                        .font(.subheadline.weight(.semibold))
                    if case .queued(let ahead) = progress.stage {
                        Text(String(format: "wg.apply.waitingQueue".l10n, ahead ?? "wg.apply.networkOperation".l10n))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityIdentifier("wgApplyProgress")
        }
        ForEach(applyCoordinator.failures, id: \.job.id) { failure in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "「\(failure.job.nodeName)」\(failure.message)")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("wg.apply.retry".l10n) {
                        applyCoordinator.retry(failure)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                    Button("wg.apply.dismiss".l10n) {
                        applyCoordinator.dismissFailure(failure)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                }
                .font(.footnote.weight(.semibold))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityIdentifier("wgApplyFailure")
        }
    }

    private var addSheet: some View {
        AddNetworkSheet(preferredType: .wireguard)
    }

    private var unifiedSheet: some View {
        UnifiedImportView(profileStore: profileStore,
                          initialText: unifiedInitial,
                          autoImport: unifiedAutoImport)
    }

    private var scannerCover: some View {
        NavigationStack {
            ScanImportView { code in pendingScanned = code }
        }
    }

    private func confirmSheet(_ draft: WireGuardImport.Draft) -> some View {
        WireGuardScanConfirmView(
            draft: draft,
            profileStore: profileStore,
            store: store,
            saveOverride: previewSaveOverride,
            onSaved: { _ in confirmDraft = nil },
            onCancel: { confirmDraft = nil })
    }

    private func editSheetView(_ item: NodeEditSheetItem) -> some View {
        WireGuardNodeEditSheet(
            mode: item.mode,
            initialName: item.node.name,
            initialClaims: item.mode == .home
                ? [homeNode(of: item.node)?.suggestion].compactMap { $0 }
                : item.node.claims,
            servers: homeNode(of: item.node)?.servers ?? [],
            onSave: { newName, claimsText, peer in
                await saveNodeEdit(item: item, newName: newName, claimsText: claimsText, peer: peer)
            })
    }

    private func proxySheet(_ proxy: CustomProxy) -> some View {
        CustomProxyFormView(
            proxy: proxy,
            isNew: false,
            onSave: { saved in await saveFormProxy(saved) })
    }

    @ViewBuilder
    private func rawSheet(_ item: WGRawEditItem) -> some View {
        if store.rawProxies.indices.contains(item.index) {
            RawProxyEditView(
                definition: store.rawProxies[item.index],
                onSave: { saved -> String? in
                    guard store.rawProxies.indices.contains(item.index) else { return nil }
                    let previous = store.rawProxies[item.index]
                    store.rawProxies[item.index] = saved
                    do {
                        try store.save()
                    } catch {
                        store.rawProxies[item.index] = previous
                        let failure = String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
                        message = failure
                        return failure
                    }
                    Task { await applyAfterEdit() }
                    return nil
                },
                onDelete: {
                    guard store.rawProxies.indices.contains(item.index) else { return }
                    let previous = store.rawProxies
                    store.rawProxies.remove(at: item.index)
                    do {
                        try store.save()
                    } catch {
                        store.rawProxies = previous
                        message = String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
                        return
                    }
                    Task { await applyAfterEdit() }
                })
        }
    }

    // MARK: Header

    private var isAccessibilityLayout: Bool {
        effectiveDynamicType.isAccessibilitySize
    }

    private var headerVisualState: NetworkVisualState {
        let base: NetworkVisualState
        if nodes.isEmpty { base = .unconfigured }
        else if !wgState.isEnabled { base = .disabled }
        else if wgState.isLive { base = .connected }
        else if !wgState.isConfigured { base = .unavailable }
        else { base = .vpnOff }
        return NetworkPresentationRules.switchState(
            base: base,
            id: .wireguard,
            isEnabled: !nodes.isEmpty && wgState.isEnabled,
            pendingID: coordinator.pendingID,
            pendingValue: coordinator.pendingValue)
    }

    private var headerCard: some View {
        NetworkHeaderCard(
            id: .wireguard,
            isConfigured: !nodes.isEmpty,
            isEnabled: !nodes.isEmpty && wgState.isEnabled,
            visualState: headerVisualState,
            store: networkStore,
            coordinator: coordinator,
            onSet: { newValue in
                guard nodes.count > 0, !networkStore.isApplying, !coordinator.isBusy else { return }
                message = nil
                Task { @MainActor in
                    await coordinator.setEnabled(newValue, for: .wireguard, store: networkStore, client: client)
                    if let msg = networkStore.message, !msg.isEmpty { message = msg }
                }
            })
    }

    // MARK: Traffic summary

    private var trafficSummary: WireGuardUILogic.TrafficSummary {
        let sources = nodes.map { node in
            WireGuardUILogic.TrafficSource(
                name: node.name,
                claims: node.claims,
                isUnavailable: unavailableReason(for: node.name) != nil)
        }
        return WireGuardUILogic.trafficSummary(
            isEnabled: wgState.isEnabled,
            isLive: wgState.isLive,
            sources: sources,
            restGoesToWireGuard: networkStore.effectiveRest == .network(.wireguard))
    }

    private var displayedRest: RestRoute {
        NetworkRestText.route(
            effective: networkStore.effectiveRest,
            selected: networkStore.selectedRest,
            isLive: wgState.isLive)
    }

    private var trafficCard: some View {
        let summary = trafficSummary
        return VStack(alignment: .leading, spacing: 10) {
            Text("wg.page.trafficTitle".l10n)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if let reason = summary.inactiveReason {
                Text(inactiveTrafficText(reason))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if summary.claims.isEmpty && !summary.takesRest {
                Text("wg.page.noClaims".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                NetworkFlexLayout(spacing: 8) {
                    ForEach(summary.claims, id: \.self) { claim in
                        NetworkClaimChip(text: claim)
                    }
                    if summary.takesRest {
                        NetworkClaimChip(
                            text: "wg.page.restChip".l10n,
                            kind: .network(.wireguard),
                            isEmphasized: true)
                    }
                }
            }
            Button {
                openRestRouteSelector()
            } label: {
                Group {
                    if isAccessibilityLayout {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("home.rest.titleRow".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                NetworkGlyph(kind: NetworkUI.descriptor(for: effectiveRestKind).glyph)
                                    .foregroundStyle(wgState.isLive
                                                     ? NetworkUI.adaptiveColor(for: effectiveRestKind)
                                                     : NetworkUI.inactiveRail)
                                    .frame(width: 16, height: 16)
                                Text(NetworkRestText.destinationText(
                                    effective: networkStore.effectiveRest,
                                    selected: networkStore.selectedRest,
                                    isLive: wgState.isLive,
                                    restNode: networkStore.restNode))
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color(.label))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                if isSelectingRest { ProgressView() } else { UpstreamChevron() }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text("home.rest.titleRow".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            NetworkGlyph(kind: NetworkUI.descriptor(for: effectiveRestKind).glyph)
                                .foregroundStyle(wgState.isLive
                                                 ? NetworkUI.adaptiveColor(for: effectiveRestKind)
                                                 : NetworkUI.inactiveRail)
                                .frame(width: 16, height: 16)
                            Text(NetworkRestText.destinationText(
                                effective: networkStore.effectiveRest,
                                selected: networkStore.selectedRest,
                                isLive: wgState.isLive,
                                restNode: networkStore.restNode))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            if isSelectingRest { ProgressView() } else { UpstreamChevron() }
                        }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSelectingRest)
            if networkStore.selectedRest == .network(.wireguard),
               networkStore.effectiveRest != .network(.wireguard) {
                Text("wg.page.restFallback".l10n + "：" + restFallbackReason)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func inactiveTrafficText(_ reason: WireGuardUILogic.TrafficSummary.InactiveReason) -> String {
        switch reason {
        case .disabled: return "wg.page.trafficDisabled".l10n
        case .notConnected: return "wg.page.trafficNotConnected".l10n
        case .noActiveClaims: return "wg.page.trafficNoClaims".l10n
        }
    }

    private var isSelectingRest: Bool { busyNodeID == "__rest__" }

    private var effectiveRestKind: NetworkAttribution.Kind {
        switch displayedRest {
        case .network(let id): return .network(id)
        case .direct: return .direct
        }
    }

    private var restFallbackReason: String {
        if let reason = networkStore.wireGuardUnavailableReasons[networkStore.restNode ?? ""] {
            return reason
        }
        if let reason = wgState.unavailableReason { return reason }
        return "wg.page.statusUnavailable".l10n
    }

    private func openRestRouteSelector() {
        // 简易切换：WireGuard 页只负责把当前可选节点列出；完整面板在其余流量入口。
        AppRouter.shared.openRestRoute()
    }

    // MARK: Banners

    @ViewBuilder
    private var noticeBanner: some View {
        if let text = notice.message, !text.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                messageBanner(text, isError: false, dismiss: { notice.clear() })
                if notice.showsHomeShortcut {
                    Button("networks.goHomeToConnect".l10n) {
                        notice.clear()
                        AppRouter.shared.selectTab(.home)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                }
            }
        }
    }

    private func messageBanner(_ text: String, isError: Bool, dismiss: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .red : .secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .foregroundStyle(isError ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("wg.common.close".l10n))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, dismiss == nil ? 10 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Nodes

    @ViewBuilder
    private var nodeSection: some View {
        if nodes.isEmpty {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 8) {
                NetworkSectionHeader("wg.page.nodes".l10n) {
                    Button {
                        addNode()
                    } label: {
                        Image(systemName: "plus")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                    .accessibilityLabel(Text("wg.page.addNode".l10n))
                }
                VStack(spacing: 0) {
                    ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            Divider()
                                .overlay(NetworkUI.hairline)
                                .padding(.leading, 16)
                                .padding(.trailing, 16)
                        }
                        nodeRow(node)
                    }
                }
                .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("wg.page.emptyTitle".l10n)
                .font(.headline)
            Text("wg.page.emptyBody".l10n)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    scanNode()
                } label: {
                    Text("wg.page.scanImport".l10n)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(.systemBackground))
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(Color(.label), in: RoundedRectangle(cornerRadius: 23, style: .continuous))
                }
                .buttonStyle(.plain)
                Button {
                    addNode()
                } label: {
                    Text("wg.page.otherMethods".l10n)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func nodeRow(_ node: WGNodeRow) -> some View {
        let reason = unavailableReason(for: node.name)
        let selectedRest = isSelectedRestNode(node)
        let latency = positiveLatency(for: node.name)
        let canTakeRest = WireGuardUILogic.canTakeRest(allowedIPs: node.allowedIPs)
        return VStack(alignment: .leading, spacing: 8) {
            if isAccessibilityLayout {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        NetworkFlexLayout(spacing: 8) {
                            Text(node.name)
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                                .fixedSize(horizontal: false, vertical: true)
                            if selectedRest {
                                NetworkClaimChip(text: "wg.page.restChip".l10n,
                                                 kind: .network(.wireguard),
                                                 isEmphasized: true)
                            }
                        }
                        Spacer(minLength: 0)
                        if busyNodeID == node.id {
                            ProgressView()
                                .frame(width: 44, height: 44)
                        } else {
                            nodeMenu(node, reason: reason, selectedRest: selectedRest, canTakeRest: canTakeRest)
                        }
                    }
                    if !node.endpoint.isEmpty {
                        Text(node.endpoint)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let latency {
                        Text("\(latency) ms")
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(Text(String(format: "wg.page.latency".l10n, latency)))
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(node.name)
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                                .fixedSize(horizontal: false, vertical: true)
                            if selectedRest {
                                NetworkClaimChip(text: "wg.page.restChip".l10n,
                                                 kind: .network(.wireguard),
                                                 isEmphasized: true)
                            }
                        }
                        if !node.endpoint.isEmpty {
                            Text(node.endpoint)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    if let latency {
                        Text("\(latency) ms")
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .accessibilityLabel(Text(String(format: "wg.page.latency".l10n, latency)))
                    }
                    if busyNodeID == node.id {
                        ProgressView()
                            .frame(width: 44, height: 44)
                    } else {
                        nodeMenu(node, reason: reason, selectedRest: selectedRest, canTakeRest: canTakeRest)
                    }
                }
            }
            if !node.claims.isEmpty {
                NetworkFlexLayout(spacing: 6) {
                    ForEach(node.claims, id: \.self) { claim in
                        NetworkClaimChip(text: claim)
                    }
                }
            }
            if let question = homeQuestions[node.id], !(selectedRest && canTakeRest
                && networkStore.effectiveRest == .network(.wireguard)) {
                homeSubnetHint(node, question)
            }
            if let server = ipv6OnlyServer(of: node) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(String(format: "wg.page.needsIPv6".l10n, server))
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let reason {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("wg.page.rename".l10n) {
                        beginRename(node)
                    }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .buttonStyle(UpstreamTintButtonStyle())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func homeSubnetHint(_ node: WGNodeRow, _ question: WireGuardHomeNode) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("wg.home.missing".l10n)
                .font(.footnote)
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
            NetworkFlexLayout(spacing: 16) {
                Button {
                    editSheet = NodeEditSheetItem(id: node.id + "-home", node: node, mode: .home)
                } label: {
                    Text("wg.home.addShort".l10n)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 44)
                }
                .buttonStyle(UpstreamTintButtonStyle())
                .accessibilityIdentifier("wgHomeSubnetAdd")
                Button {
                    dismissHomeQuestion(node)
                } label: {
                    Text("wg.home.skip".l10n)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("wgHomeSubnetSkip")
            }
            .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Home subnet

    private static func homeQuestions(proxies: [CustomProxy], rawProxies: [JSONValue]) -> [String: WireGuardHomeNode] {
        var out: [String: WireGuardHomeNode] = [:]
        for proxy in proxies where proxy.type == "wireguard" {
            let node = WireGuardHomeNode(proxy)
            if node.needsQuestion { out["form-\(proxy.id)"] = node }
        }
        for (index, raw) in rawProxies.enumerated() {
            guard case .object(let dict) = raw, dict["type"]?.stringValue == "wireguard" else { continue }
            let node = WireGuardHomeNode(raw: dict)
            if node.needsQuestion { out["raw-\(index)"] = node }
        }
        return out
    }

    private func homeNode(of node: WGNodeRow) -> WireGuardHomeNode? {
        switch node.source {
        case .form(let id):
            return store.proxies.first(where: { $0.id == id }).map { WireGuardHomeNode($0) }
        case .raw(let index):
            guard store.rawProxies.indices.contains(index),
                  case .object(let dict) = store.rawProxies[index] else { return nil }
            return WireGuardHomeNode(raw: dict)
        case .preview:
            return nil
        }
    }

    /// Only the question goes away; the node and the VPN stay as they are.
    private func dismissHomeQuestion(_ node: WGNodeRow) {
        let previousProxies = store.proxies
        let previousRaw = store.rawProxies
        switch node.source {
        case .form(let id):
            guard let index = store.proxies.firstIndex(where: { $0.id == id }) else { return }
            store.proxies[index].wgHomeSubnetDismissed = true
        case .raw(let index):
            guard store.rawProxies.indices.contains(index),
                  case .object(var dict) = store.rawProxies[index] else { return }
            dict[WireGuardInjection.homeSubnetDismissedKey] = .bool(true)
            store.rawProxies[index] = .object(dict)
        case .preview:
            return
        }
        do {
            try store.save()
        } catch {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            message = String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
        }
    }

    // MARK: Endpoint without IPv4

    private func endpointNames(of node: WGNodeRow) -> [String] {
        let servers: [String]
        switch node.source {
        case .form(let id):
            guard let proxy = store.proxies.first(where: { $0.id == id }) else { return [] }
            servers = [proxy.server] + proxy.wireGuardExtraPeers.map(\.server)
        case .raw(let index):
            guard store.rawProxies.indices.contains(index),
                  case .object(let dict) = store.rawProxies[index] else { return [] }
            let peers = dict["peers"]?.arrayValue?.compactMap(\.objectValue) ?? []
            servers = (peers.isEmpty ? [dict] : peers).compactMap { $0["server"]?.stringValue }
        case .preview:
            return []
        }
        return servers.compactMap(WireGuardUILogic.endpointName)
    }

    private func ipv6OnlyServer(of node: WGNodeRow) -> String? {
        guard !settingsStore.ipv6, !serversNeedingIPv6.isEmpty else { return nil }
        return endpointNames(of: node).first(where: serversNeedingIPv6.contains)
    }

    /// Changes when the answer may change: the names, IPv6, or which core answers.
    private var endpointCheckID: String {
        guard !settingsStore.ipv6 else { return "" }
        return (Set(nodes.flatMap(endpointNames)).sorted() + [TunnelManager.shared.isRunning ? "vpn" : "app"]).joined(separator: "\n")
    }

    private func checkEndpoints() async {
        serversNeedingIPv6 = []
        guard !settingsStore.ipv6 else { return }
        var found = Set<String>()
        for name in Set(nodes.flatMap(endpointNames)).sorted() {
            let answer = TunnelManager.shared.isRunning
                ? try? await client.dnsQuery(name: name, qtype: 1)
                : try? await AppCore.shared.dnsQuery(name: name, qtype: 1)
            guard !Task.isCancelled else { return }
            if let answer, WireGuardUILogic.endpointNeedsIPv6(
                ipv6Enabled: settingsStore.ipv6, rcode: answer.rcode, answerTypes: answer.answers.map(\.rtype)) {
                found.insert(name)
            }
        }
        serversNeedingIPv6 = found
    }

    private func positiveLatency(for name: String) -> Int? {
        guard let value = proxyStore.latencies[name], value > 0 else { return nil }
        return Int(value)
    }

    private func nodeMenu(_ node: WGNodeRow, reason: String?, selectedRest: Bool, canTakeRest: Bool) -> some View {
        Menu {
            Button {
                beginRename(node)
            } label: {
                Label("wg.page.rename".l10n, systemImage: "pencil")
            }
            Button {
                beginClaimsEdit(node)
            } label: {
                Label("wg.page.editClaims".l10n, systemImage: "network")
            }
            Button {
                editFull(node)
            } label: {
                Label("wg.page.editConfig".l10n, systemImage: "slider.horizontal.3")
            }
            if canTakeRest && !selectedRest {
                Button {
                    setRestNode(node)
                } label: {
                    Label("wg.page.setRest".l10n, systemImage: "arrow.triangle.branch")
                }
            }
            Divider()
            Button(role: .destructive) {
                pendingDelete = node
            } label: {
                Label("wg.common.delete".l10n, systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(Color(.label).opacity(0.65))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .tint(Color(.label).opacity(0.65))
        .accessibilityLabel(Text(String(format: "wg.page.nodeActions".l10n, node.name)))
    }

    private func footnote(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    // MARK: Actions

    private func addNode() {
        if let onAddNetwork { onAddNetwork() } else { showAddSheet = true }
    }

    private func scanNode() {
        if let onScan { onScan() } else { showScanner = true }
    }

    private func consumePendingScanned() {
        guard let text = pendingScanned else { return }
        pendingScanned = nil
        switch WireGuardUILogic.scanTarget(text) {
        case .wireGuardConfig:
            isParsingScanned = true
            Task { @MainActor in
                defer { isParsingScanned = false }
                do {
                    confirmDraft = try await WireGuardImport.parseDraftOffMain(text)
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                }
            }
        case .wireGuardLink:
            isParsingScanned = true
            Task { @MainActor in
                defer { isParsingScanned = false }
                do {
                    confirmDraft = try await WireGuardImport.draftForLink(text)
                } catch {
                    message = error.localizedDescription
                }
            }
        case .subscription, .nodeLink:
            unifiedInitial = text
            unifiedAutoImport = true
            showUnifiedImport = true
        case .unknown:
            message = "wg.scan.unknownFormats".l10n
        }
    }

    private func setRestNode(_ node: WGNodeRow) {
        guard busyNodeID == nil else { return }
        busyNodeID = node.id
        message = nil
        Task { @MainActor in
            await networkStore.selectRest(.network(.wireguard), node: node.name, client: client)
            busyNodeID = nil
            if let msg = networkStore.message, !msg.isEmpty {
                message = msg
            }
        }
    }

    private func beginRename(_ node: WGNodeRow) {
        editSheet = NodeEditSheetItem(id: node.id + "-rename", node: node, mode: .rename)
    }

    private func beginClaimsEdit(_ node: WGNodeRow) {
        editSheet = NodeEditSheetItem(id: node.id + "-claims", node: node, mode: .claims)
    }

    private func editFull(_ node: WGNodeRow) {
        switch node.source {
        case .form(let id):
            if let proxy = store.proxies.first(where: { $0.id == id }) {
                editingProxy = proxy
            } else {
                message = "wg.page.nodeMissing".l10n
            }
        case .raw(let index):
            if store.rawProxies.indices.contains(index) {
                editingRaw = WGRawEditItem(index: index)
            } else {
                message = "wg.page.nodeMissing".l10n
            }
        case .preview:
            message = "wg.page.previewReadOnly".l10n
        }
    }

    private func saveNodeEdit(item: NodeEditSheetItem, newName: String, claimsText: String, peer: Int?) async -> String? {
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return "wg.page.nameEmpty".l10n }
        guard NetworkRouting.validNodeName(cleanName) else { return "wg.name.invalidChars".l10n }
        guard !WireGuardInjection.isBuiltinOutboundName(cleanName) else {
            return String(format: "wg.page.nameBuiltin".l10n, cleanName)
        }
        let otherNames = Set(nodes.filter { $0.id != item.node.id }.map(\.name))
        guard !otherNames.contains(cleanName) else {
            return String(format: "wg.page.nameDuplicate".l10n, cleanName)
        }
        let rawClaims = claimsText
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" || $0 == ";" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let normalized = CustomProxyStore.normalizeWireGuardClaims(rawClaims)
        if let error = normalized.error { return error }
        var claims = normalized.claims
        var peers: [[String]] = []
        var dismissesQuestion = false
        if let node = homeNode(of: item.node) {
            peers = node.peers
            let known = CustomProxyStore.normalizeWireGuardClaims(node.claims).claims ?? []
            var added = Set(claims ?? []).subtracting(known)
            if item.mode == .home {
                guard let entered = claims else { return "wg.claim.empty".l10n(zh: "接管网段不能为空") }
                // An answer the check does not recognise still ends the question.
                dismissesQuestion = !WireGuardHomeSubnet.hasHome(claims: entered, addresses: node.addresses)
                if peer != nil { added.formUnion(entered) }
                claims = entered.filter { !known.contains($0) } + known
            }
            if item.mode != .rename {
                guard let assigned = WireGuardHomeSubnet.assigning(
                    Dictionary(uniqueKeysWithValues: added.map { ($0, peer) }), peers: peers) else {
                    return "wg.peer.choose".l10n
                }
                peers = assigned
            }
        }
        let previousProxies = store.proxies
        let previousRaw = store.rawProxies

        switch item.node.source {
        case .form(let id):
            guard let index = store.proxies.firstIndex(where: { $0.id == id }) else {
                return "wg.page.nodeMissing".l10n
            }
            var proxy = store.proxies[index]
            proxy.name = cleanName
            // Cleared on import and still empty: stays that way.
            proxy.wgClaims = claims ?? (proxy.wgClaims == [] ? [] : nil)
            WireGuardHomeSubnet.setPeers(peers, on: &proxy)
            if dismissesQuestion { proxy.wgHomeSubnetDismissed = true }
            if let problem = CustomProxyStore.validateWireGuardProxy(proxy) {
                return problem
            }
            store.proxies[index] = proxy
        case .raw(let index):
            guard store.rawProxies.indices.contains(index),
                  case .object(var dict) = store.rawProxies[index] else {
                return "wg.page.nodeMissing".l10n
            }
            dict["name"] = .string(cleanName)
            if let claims {
                dict["claims"] = .array(claims.map { .string($0) })
            } else {
                dict.removeValue(forKey: "claims")
            }
            WireGuardHomeSubnet.setPeers(peers, onRaw: &dict)
            if dismissesQuestion { dict[WireGuardInjection.homeSubnetDismissedKey] = .bool(true) }
            if let problem = CustomProxyStore.rawWireGuardProblem(.object(dict), replacing: store.rawProxies[index]) { return problem }
            store.rawProxies[index] = .object(dict)
        case .preview:
            return "wg.page.previewReadOnly".l10n
        }
        do {
            try store.save()
        } catch {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            return String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
        }
        WireGuardApplyCoordinator.shared.schedule(
            nodeName: cleanName,
            enableAfterSave: false,
            selectRest: false,
            profileStore: profileStore,
            client: client)
        NetworkStore.shared.refreshWireGuardRoutes()
        return nil
    }

    private func saveFormProxy(_ saved: CustomProxy) async -> String? {
        guard saved.type == "wireguard" else { return "wg.page.onlyWireGuard".l10n }
        if let problem = CustomProxyStore.validateWireGuardProxy(saved) {
            return problem
        }
        var proxy = saved
        proxy.udp = true
        if let claims = proxy.wgClaims {
            let normalized = CustomProxyStore.normalizeWireGuardClaims(claims)
            if let error = normalized.error { return error }
            proxy.wgClaims = normalized.claims ?? (claims.isEmpty ? [] : nil)
        }
        let previousProxies = store.proxies
        let previousRaw = store.rawProxies
        if let index = store.proxies.firstIndex(where: { $0.id == proxy.id }) {
            store.proxies[index] = proxy
        } else {
            store.proxies.append(proxy)
        }
        do {
            try store.save()
        } catch {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            return String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
        }
        WireGuardApplyCoordinator.shared.schedule(
            nodeName: proxy.name,
            enableAfterSave: false,
            selectRest: false,
            profileStore: profileStore,
            client: client)
        return nil
    }

    private func deleteNode(_ node: WGNodeRow) async {
        guard busyNodeID == nil else { return }
        busyNodeID = node.id
        defer { busyNodeID = nil }
        let previousProxies = store.proxies
        let previousRaw = store.rawProxies
        switch node.source {
        case .form(let id):
            store.proxies.removeAll { $0.id == id }
        case .raw(let index):
            if store.rawProxies.indices.contains(index) {
                store.rawProxies.remove(at: index)
            }
        case .preview:
            return
        }
        do {
            try store.save()
        } catch {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            message = String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
            return
        }
        scheduleBackgroundApply(nodeName: node.name)
    }

    private func scheduleBackgroundApply(nodeName: String) {
        WireGuardApplyCoordinator.shared.schedule(
            nodeName: nodeName,
            enableAfterSave: false,
            selectRest: false,
            profileStore: profileStore,
            client: client)
        NetworkStore.shared.refreshWireGuardRoutes()
    }

    private func applyAfterEdit() async {
        scheduleBackgroundApply(nodeName: store.proxies.first?.name ?? "WireGuard")
    }

    private func consumePendingImport() {
        if let draft = pendingImport.draft {
            pendingImport.draft = nil
            confirmDraft = draft
        }
    }

    // MARK: Preview hooks

    private var previewSaveOverride: ((String, [String]) async -> WireGuardApplyResult)? {
        // Saving is local now; slow/failed apply is simulated by
        // WireGuardApplyCoordinator in DEBUG simulator builds.
        return nil
    }

    private func applyPreviewIfNeeded() {
#if DEBUG && targetEnvironment(simulator)
        guard !didPreviewSetup else { return }
        didPreviewSetup = true
        let mode = UserDefaults.standard.string(forKey: "uiPreviewWG")?.lowercased() ?? ""
        if mode == "nodes" || mode == "unavailable" || mode == "enabling" {
            if proxyStore.latencies["家里"] == nil { proxyStore.latencies["家里"] = 18 }
            if proxyStore.latencies["公司"] == nil { proxyStore.latencies["公司"] = 31 }
        }
        if mode == "enabling" {
            coordinator.beginPreviewPending(id: .wireguard, value: true)
        }
        let sheet = UserDefaults.standard.string(forKey: "uiPreviewSheet") ?? ""
        switch sheet {
        case "add":
            showAddSheet = true
        case "scan":
            showScanner = true
        case "confirm", "confirm-normal", "confirm-default",
             "confirm-conflict", "confirm-saving", "confirm-fail", "confirm-duplicate",
             "confirm-home", "confirm-home-blank", "confirm-peers":
            if sheet == "confirm-conflict" {
                var existing = CustomProxy()
                existing.name = "办公室"
                existing.type = "wireguard"
                if !store.proxies.contains(where: { $0.name == existing.name }) {
                    store.proxies.append(existing)
                }
            }
            confirmDraft = WGPreview.draft(for: sheet)
        default:
            break
        }
#endif
    }
}

// MARK: - Supporting types

struct WGNodeRow: Identifiable {
    enum Source: Equatable {
        case form(String)
        case raw(Int)
        case preview
    }

    let id: String
    let name: String
    let endpoint: String
    let claims: [String]
    let allowedIPs: [String]
    let source: Source
}

private struct WGRawEditItem: Identifiable {
    let index: Int
    var id: Int { index }
}

enum WireGuardNodeEditMode: String {
    case rename
    case claims
    /// Add the home subnet from the hint on the node.
    case home
}

struct NodeEditSheetItem: Identifiable {
    let id: String
    let node: WGNodeRow
    let mode: WireGuardNodeEditMode
}

struct WireGuardNodeEditSheet: View {
    let mode: WireGuardNodeEditMode
    /// Endpoints of the node's peers; with several, a new subnet needs one of them.
    let servers: [String]
    let onSave: (String, String, Int?) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var claimsText: String
    @State private var selectedPeer: Int?
    private let initialClaimsText: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(mode: WireGuardNodeEditMode,
         initialName: String,
         initialClaims: [String],
         servers: [String] = [],
         onSave: @escaping (String, String, Int?) async -> String?) {
        self.mode = mode
        self.servers = servers
        initialClaimsText = initialClaims.joined(separator: ", ")
        self.onSave = onSave
        _name = State(initialValue: initialName)
        _claimsText = State(initialValue: initialClaims.joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            Form {
                if mode == .rename {
                    Section {
                        TextField("wg.page.name".l10n, text: $name)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } footer: {
                        Text("wg.page.renameHint".l10n)
                    }
                } else {
                    Section {
                        TextField((mode == .home ? "wg.home.placeholder" : "wg.page.claimsPlaceholder").l10n, text: $claimsText, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } footer: {
                        if mode == .home {
                            Text("wg.home.hint".l10n
                                 + (!initialClaimsText.isEmpty && claimsText == initialClaimsText
                                    ? "\n" + "wg.home.prefilled".l10n : ""))
                        } else {
                            Text("wg.page.claimsHint".l10n)
                        }
                    }
                    if servers.count > 1, mode == .home || claimsText != initialClaimsText {
                        Section {
                            WireGuardPeerPicker(servers: servers, selection: $selectedPeer)
                        }
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("wg.common.cancel".l10n) { dismiss() }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isSaving { ProgressView() } else { Text("wg.page.save".l10n) }
                    }
                    .buttonStyle(UpstreamBarTextButtonStyle())
                    .disabled(isSaving || (mode == .rename && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .disabled(isSaving)
        }
    }

    private var title: String {
        switch mode {
        case .rename: return "wg.page.rename".l10n
        case .claims: return "wg.page.editClaims".l10n
        case .home: return "wg.home.title".l10n
        }
    }

    private func save() async {
        errorMessage = nil
        isSaving = true
        defer { isSaving = false }
        if let error = await onSave(name, claimsText, selectedPeer) {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}

// MARK: - 预览数据（仅模拟器 DEBUG）

#if DEBUG && targetEnvironment(simulator)
enum WGPreview {
    private static let privateKey = String(repeating: "A", count: 43) + "="
    private static let publicKey = String(repeating: "B", count: 43) + "="
    private static let presharedKey = String(repeating: "C", count: 43) + "="

    static func fixtureNodes() -> [WGNodeRow] {
        [
            WGNodeRow(id: "preview-home", name: "家里",
                      endpoint: "home.example.com:51820",
                      claims: ["10.8.0.0/24"],
                      allowedIPs: ["10.8.0.0/24", "0.0.0.0/0", "::/0"],
                      source: .preview),
            WGNodeRow(id: "preview-office", name: "公司",
                      endpoint: "vpn.example.com:51820",
                      claims: ["10.20.0.0/16"],
                      allowedIPs: ["10.20.0.0/16", "0.0.0.0/0"],
                      source: .preview),
        ]
    }

    static func draft(for mode: String) -> WireGuardImport.Draft? {
        let claims: String
        switch mode {
        case "confirm-default", "confirm-saving", "confirm-fail", "confirm-home", "confirm-home-blank":
            claims = "AllowedIPs = 0.0.0.0/0, ::/0"
        default:
            claims = "AllowedIPs = 10.9.0.0/24"
        }
        let config = """
        [Interface]
        PrivateKey = \(privateKey)
        Address = 10.9.0.2/32
        DNS = \(mode == "confirm-home" || mode == "confirm-peers" ? "192.168.50.1" : mode == "confirm-home-blank" ? "1.1.1.1" : "10.9.0.1")

        [Peer]
        PublicKey = \(publicKey)
        PresharedKey = \(presharedKey)
        Endpoint = router.example.com:51820
        \(claims)
        \(mode == "confirm-peers" ? "\n[Peer]\nPublicKey = \(presharedKey)\nEndpoint = office.example.com:51820\nAllowedIPs = 203.0.113.0/24" : "")
        """
        return try? WireGuardImport.parseDraft(config, suggestedName: mode == "confirm-conflict" ? "办公室" : "办公室")
    }
}
#endif
