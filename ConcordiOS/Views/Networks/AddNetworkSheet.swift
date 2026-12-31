import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Data-driven network catalog
// 以后加 OpenVPN / EasyTier：在 NetworkAddKind 和 NetworkAddCatalog.types 里加一项即可。

enum NetworkAddKind: String, Identifiable, CaseIterable {
    case tailscale
    case wireguard
    case proxy

    var id: String { rawValue }

    var kind: NetworkAttribution.Kind {
        switch self {
        case .tailscale: return .network(.tailscale)
        case .wireguard: return .network(.wireguard)
        case .proxy: return .network(.proxy)
        }
    }

    var titleKey: String {
        switch self {
        case .tailscale: return "home.network.tailscale"
        case .wireguard: return "home.network.wireguard"
        case .proxy: return "home.network.proxy"
        }
    }
}

enum NetworkAddOptionID: String, Identifiable {
    case scan
    case album
    case wireGuardFile
    case wireGuardPaste
    case wireGuardManual
    case proxySubscription
    case proxyFile
    case proxyPaste
    case tailscaleLogin
    case tailscaleAuthKey
    case tailscaleManage

    var id: String { rawValue }
}

struct NetworkAddOption: Identifiable {
    let id: NetworkAddOptionID
    let titleKey: String
    let subtitleKey: String
    let systemImage: String
}

struct NetworkAddTypeEntry: Identifiable {
    let id: NetworkAddKind
    let options: [NetworkAddOption]
}

enum NetworkAddCatalog {
    static let scanOption = NetworkAddOption(
        id: .scan,
        titleKey: "add.scan.title",
        subtitleKey: "add.scan.subtitle",
        systemImage: "qrcode.viewfinder")

    static let types: [NetworkAddTypeEntry] = [
        NetworkAddTypeEntry(id: .tailscale, options: [
            NetworkAddOption(id: .tailscaleLogin, titleKey: "add.tailscale.login",
                             subtitleKey: "add.tailscale.loginHint", systemImage: "safari"),
            NetworkAddOption(id: .tailscaleAuthKey, titleKey: "add.tailscale.authKey",
                             subtitleKey: "add.tailscale.authKeyHint", systemImage: "key"),
        ]),
        NetworkAddTypeEntry(id: .wireguard, options: [
            NetworkAddOption(id: .album, titleKey: "add.wg.album",
                             subtitleKey: "add.wg.albumHint", systemImage: "photo.on.rectangle"),
            NetworkAddOption(id: .wireGuardFile, titleKey: "add.wg.file",
                             subtitleKey: "add.wg.fileHint", systemImage: "doc.badge.plus"),
            NetworkAddOption(id: .wireGuardPaste, titleKey: "add.wg.paste",
                             subtitleKey: "add.wg.pasteHint", systemImage: "doc.on.clipboard"),
            NetworkAddOption(id: .wireGuardManual, titleKey: "add.wg.manual",
                             subtitleKey: "add.wg.manualHint", systemImage: "square.and.pencil"),
        ]),
        NetworkAddTypeEntry(id: .proxy, options: [
            NetworkAddOption(id: .proxySubscription, titleKey: "add.proxy.subscription",
                             subtitleKey: "add.proxy.subscriptionHint", systemImage: "link"),
            NetworkAddOption(id: .proxyFile, titleKey: "add.proxy.file",
                             subtitleKey: "add.proxy.fileHint", systemImage: "doc.badge.plus"),
            NetworkAddOption(id: .proxyPaste, titleKey: "add.proxy.paste",
                             subtitleKey: "add.proxy.pasteHint", systemImage: "doc.on.clipboard"),
        ]),
    ]

    static let tailscaleManageOption = NetworkAddOption(
        id: .tailscaleManage,
        titleKey: "add.tailscale.manage",
        subtitleKey: "add.tailscale.manageHint",
        systemImage: "gearshape")

    /// 数据表解析：Tailscale 已配置时只留「管理」。
    static func options(for entry: NetworkAddTypeEntry, tailscaleConfigured: Bool) -> [NetworkAddOption] {
        if entry.id == .tailscale, tailscaleConfigured {
            return [tailscaleManageOption]
        }
        return entry.options
    }
}

// MARK: - 添加网络面板

/// 所有弹层都由这一个枚举驱动：粘贴解析成功后在同一个 sheet 内切到确认页，
/// 不再 dismiss 后靠 DispatchQueue.asyncAfter 串联第二个 sheet。
enum NetworkAddFlow: Identifiable {
    case paste
    case confirm(WireGuardImport.Draft)
    case unified(text: String, autoImport: Bool)
    case manual(CustomProxy)
    case authKey
    case login

    var id: String {
        switch self {
        case .paste: return "paste"
        case .confirm: return "confirm"
        case .unified: return "unified"
        case .manual: return "manual"
        case .authKey: return "authKey"
        case .login: return "login"
        }
    }
}

struct AddNetworkSheet: View {
    /// 从「WireGuard › 其他方式」等入口打开时，可以把对应类型排到前面/高亮。
    var preferredType: NetworkAddKind? = nil
    /// 从 AppRouter .scan 路由打开时直接进入扫码。
    var initialScan: Bool = false
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var profileStore: ProfileStore
    @EnvironmentObject private var client: ConcordClient
    @ObservedObject private var networkStore = NetworkStore.shared
    @StateObject private var store = CustomProxyStore()

    @State private var showScanner = false
    @State private var pendingScanned: String?
    @State private var flow: NetworkAddFlow?
    @State private var didSaveWireGuard = false
    @State private var showAlbumPicker = false
    @State private var albumItem: PhotosPickerItem?
    @State private var manualSaved = false
    @State private var importedNetwork: NetworkID?
    @State private var errorMessage: String?
    @State private var parseTask: Task<Void, Never>?
    @State private var isParsingConfig = false
    @State private var didAutoScan = false
    @State private var didPreviewAlbum = false

    private var orderedTypes: [NetworkAddTypeEntry] {
        guard let preferredType else { return NetworkAddCatalog.types }
        let head = NetworkAddCatalog.types.filter { $0.id == preferredType }
        let rest = NetworkAddCatalog.types.filter { $0.id != preferredType }
        return head + rest
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("add.subtitle".l10n)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                    scanCard
                    ForEach(orderedTypes) { entry in
                        typeSection(entry)
                    }
                }
                .padding(16)
                .padding(.bottom, 24)
            }
            .background(ConcordTheme.pageBackground.ignoresSafeArea())
            .navigationTitle("add.title".l10n)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("wg.common.close".l10n) { close() }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
            .fullScreenCover(isPresented: $showScanner, onDismiss: consumeScanned) {
                NavigationStack {
                    ScanImportView { code in
                        pendingScanned = code
                    }
                }
            }
            .sheet(item: $flow, onDismiss: {
                if didSaveWireGuard {
                    didSaveWireGuard = false
                    close()
                }
                if let network = importedNetwork {
                    importedNetwork = nil
                    AppRouter.shared.openNetwork(network)
                    close()
                }
                if manualSaved {
                    manualSaved = false
                    AppRouter.shared.openNetwork(.wireguard)
                    close()
                }
            }) { flow in
                switch flow {
                case .paste:
                    WireGuardPasteSheet(
                        profileStore: profileStore,
                        store: store,
                        saveOverride: previewSaveOverride,
                        onSaved: { _ in didSaveWireGuard = true })
                case .confirm(let draft):
                    WireGuardScanConfirmView(
                        draft: draft,
                        profileStore: profileStore,
                        store: store,
                        saveOverride: previewSaveOverride,
                        onSaved: { _ in didSaveWireGuard = true },
                        onCancel: { self.flow = nil })
                case .unified(let text, let autoImport):
                    UnifiedImportView(profileStore: profileStore,
                                      initialText: text,
                                      autoImport: autoImport,
                                      onImported: { importedNetwork = $0 })
                case .manual(let proxy):
                    CustomProxyFormView(proxy: proxy, isNew: true) { saved in
                        let error = await saveManualProxy(saved)
                        if error == nil { manualSaved = true }
                        return error
                    }
                case .authKey:
                    TailscaleAuthKeySheet { key in
                        await saveAuthKey(key)
                    }
                case .login:
                    TailscaleLoginSheet()
                        .environmentObject(client)
                }
            }
            .photosPicker(isPresented: $showAlbumPicker, selection: $albumItem, matching: .images)
            .onChange(of: albumItem) { _, item in
                guard let item else { return }
                Task { await handleAlbumItem(item) }
            }
            .alert("add.error.title".l10n, isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })) {
                Button("wg.common.ok".l10n, role: .cancel) { errorMessage = nil }
                Button("wg.scan.retry".l10n) {
                    errorMessage = nil
                    showScanner = true
                }
            } message: {
                Text(errorMessage ?? "")
            }
            .overlay {
                if isParsingConfig {
                    ZStack {
                        Color.black.opacity(0.18).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("wg.parse.inProgress".l10n)
                                .font(.subheadline)
                            Button("wg.common.cancel".l10n) { cancelParse() }
                                .buttonStyle(UpstreamTintButtonStyle())
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
            .task {
                guard !didAutoScan else { return }
                didAutoScan = true
#if DEBUG && targetEnvironment(simulator)
                let previewMode = UserDefaults.standard.string(forKey: "uiPreviewSheet") ?? ""
                if previewMode == "paste" { flow = .paste }
                if let path = UserDefaults.standard.string(forKey: "uiPreviewFile"), !path.isEmpty {
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let text = try? WireGuardImport.decodeConfigData(data) {
                        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                        beginParse(text, suggestedName: name)
                        return
                    }
                }
#endif
                if initialScan { showScanner = true }
                await handlePreviewAlbumIfNeeded()
            }
        }
    }

    private var previewSaveOverride: ((String, [String]) async -> WireGuardApplyResult)? {
        // Saving is local now; slow/failed apply is simulated by
        // WireGuardApplyCoordinator in DEBUG simulator builds.
        return nil
    }

    private func close() {
        onClose?()
        dismiss()
    }

    /// 模拟器预览：把相册里选到的图片路径传进来，走和 PhotosPicker 一样的识别代码路径。
    private func handlePreviewAlbumIfNeeded() async {
#if DEBUG && targetEnvironment(simulator)
        guard !didPreviewAlbum,
              let path = UserDefaults.standard.string(forKey: "uiPreviewAlbumFile"),
              !path.isEmpty else { return }
        didPreviewAlbum = true
        try? await Task.sleep(for: .milliseconds(600))
        guard let image = UIImage(contentsOfFile: path) else {
            errorMessage = "wg.scan.albumReadFailed".l10n
            return
        }
        guard let code = await QRImageScanner.decodeQR(from: image) else {
            errorMessage = "wg.scan.albumNoQR".l10n
            return
        }
        handleScanned(code)
#endif
    }

    private var scanCard: some View {
        Button {
            showScanner = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("add.scan.title".l10n)
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("add.scan.subtitle".l10n)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                UpstreamChevron()
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(UpstreamInkButtonStyle())
        .accessibilityHint(Text("add.scan.hint".l10n))
    }

    private func typeSection(_ entry: NetworkAddTypeEntry) -> some View {
        let configured = entry.id == .tailscale && networkStore.state(for: .tailscale).isConfigured
        let options = NetworkAddCatalog.options(for: entry, tailscaleConfigured: configured)
        return VStack(alignment: .leading, spacing: 8) {
            NetworkSectionHeader(entry.id.titleKey.l10n)
            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    if index > 0 {
                        Divider()
                            .overlay(NetworkUI.hairline)
                            .padding(.leading, 56)
                            .padding(.trailing, 14)
                    }
                    Button {
                        perform(option.id)
                    } label: {
                        HStack(spacing: 12) {
                            NetworkIconTile(kind: entry.id.kind)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.titleKey.l10n)
                                    .font(.headline)
                                    .foregroundStyle(Color(.label))
                                Text(option.subtitleKey.l10n)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: option.systemImage)
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 44)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(UpstreamInkButtonStyle())
                }
            }
            .background(ConcordTheme.cardBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private func perform(_ id: NetworkAddOptionID) {
        switch id {
        case .scan:
            showScanner = true
        case .album:
            showAlbumPicker = true
        case .wireGuardFile:
            pickFile(wireGuardOnly: true)
        case .wireGuardPaste:
            flow = .paste
        case .wireGuardManual:
            var proxy = CustomProxy()
            proxy.type = "wireguard"
            proxy.udp = true
            flow = .manual(proxy)
        case .proxySubscription, .proxyPaste:
            flow = .unified(text: "", autoImport: false)
        case .proxyFile:
            pickFile(wireGuardOnly: false)
        case .tailscaleLogin:
            flow = .login
        case .tailscaleAuthKey:
            flow = .authKey
        case .tailscaleManage:
            AppRouter.shared.openNetwork(.tailscale)
            close()
        }
    }

    private func consumeScanned() {
        guard let text = pendingScanned else { return }
        pendingScanned = nil
        handleScanned(text)
    }

    private func beginParse(_ text: String, suggestedName: String = "") {
        parseTask?.cancel()
        errorMessage = nil
        isParsingConfig = true
        parseTask = Task { @MainActor in
            defer {
                isParsingConfig = false
                parseTask = nil
            }
            do {
                let draft = try await WireGuardImport.parseDraftOffMain(text, suggestedName: suggestedName)
                guard !Task.isCancelled else { return }
                flow = .confirm(draft)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func cancelParse() {
        parseTask?.cancel()
        parseTask = nil
        isParsingConfig = false
    }

    private func handleScanned(_ text: String) {
        switch WireGuardUILogic.scanTarget(text) {
        case .wireGuardConfig:
            beginParse(text)
        case .wireGuardLink:
            isParsingConfig = true
            Task { @MainActor in
                defer { isParsingConfig = false }
                do {
                    flow = .confirm(try await WireGuardImport.draftForLink(text))
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        case .subscription, .nodeLink:
            flow = .unified(text: text, autoImport: true)
        case .unknown:
            errorMessage = "wg.scan.unknownFormats".l10n
        }
    }

    private func handleAlbumItem(_ item: PhotosPickerItem) async {
        defer { albumItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            errorMessage = "wg.scan.albumReadFailed".l10n
            return
        }
        guard let code = await QRImageScanner.decodeQR(from: image) else {
            errorMessage = "wg.scan.albumNoQR".l10n
            return
        }
        handleScanned(code)
    }

    private func pickFile(wireGuardOnly: Bool) {
        FileImportPresenter.shared.present { url in
            let dataResult = readSecurityScoped(url)
            if let message = dataResult.error {
                errorMessage = message
                return
            }
            if let data = dataResult.data {
                let text: String
                do {
                    text = try WireGuardImport.decodeConfigData(data)
                } catch let error as WireGuardImport.ImportError {
                    errorMessage = error.localizedDescription
                    return
                } catch {
                    errorMessage = "add.file.unreadable".l10n
                    return
                }
                if WireGuardUILogic.scanTarget(text) == .wireGuardConfig {
                    beginParse(text, suggestedName: url.deletingPathExtension().lastPathComponent)
                    return
                }
                if wireGuardOnly {
                    errorMessage = "wg.file.unknownFormats".l10n
                    return
                }
                flow = .unified(text: text, autoImport: true)
            }
        }
    }

    private func readSecurityScoped(_ url: URL) -> (data: Data?, error: String?) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try LocalImportFile.read(at: url)
            return (data, nil)
        } catch let failure as LocalImportFile.Failure {
            switch failure.kind {
            case .tooLarge:
                return (nil, "add.file.tooLarge".l10n)
            case .empty:
                return (nil, "add.file.empty".l10n)
            }
        } catch {
            return (nil, "add.file.readFailed".l10n + "：" + error.localizedDescription)
        }
    }

    private func saveManualProxy(_ proxy: CustomProxy) async -> String? {
        guard proxy.type == "wireguard" else {
            return "wg.page.onlyWireGuard".l10n
        }
        if let problem = CustomProxyStore.validateWireGuardProxy(proxy) {
            return problem
        }
        var saved = proxy
        saved.udp = true
        if let claims = saved.wgClaims {
            let normalized = CustomProxyStore.normalizeWireGuardClaims(claims)
            if let error = normalized.error { return error }
            saved.wgClaims = normalized.claims
        }
        let previous = store.proxies
        if let index = store.proxies.firstIndex(where: { $0.id == saved.id }) {
            store.proxies[index] = saved
        } else {
            store.proxies.append(saved)
        }
        do {
            try store.save()
        } catch {
            store.proxies = previous
            NetworkStore.shared.refreshWireGuardRoutes()
            return String(format: "customProxy.saveFailed".l10n, error.localizedDescription)
        }
        NetworkStore.shared.refreshWireGuardRoutes()
        WireGuardApplyCoordinator.shared.schedule(
            nodeName: saved.name,
            enableAfterSave: true,
            selectRest: false,
            profileStore: profileStore,
            client: client)
        return nil
    }

    private func saveAuthKey(_ key: String) async -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "add.tailscale.authKeyEmpty".l10n }
        var settings = TailnetSettings.load()
        settings.authKey = trimmed
        settings.enable = true
        do {
            try settings.save()
        } catch {
            return "add.tailscale.saveFailed".l10n + "：" + error.localizedDescription
        }
        await networkStore.tailscaleConfigurationChanged(enabled: true, client: client, startIfStopped: true)
        if let message = networkStore.message, !message.isEmpty {
            return message
        }
        AppRouter.shared.openNetwork(.tailscale)
        close()
        return nil
    }
}

// MARK: - 粘贴 WireGuard 配置

struct WireGuardPasteSheet: View {
    let profileStore: ProfileStore
    @ObservedObject var store: CustomProxyStore
    let saveOverride: ((String, [String]) async -> WireGuardApplyResult)?
    let onSaved: ([String]) -> Void

    @State private var text = ""
    @State private var draft: WireGuardImport.Draft?
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var parseTask: Task<Void, Never>?
    @State private var pasteboardHasText = UIPasteboard.general.hasStrings

    var body: some View {
        if let draft {
            // 同一个 sheet 内直接切到确认页，解析成功不再关闭面板再等延时弹第二个 sheet。
            WireGuardScanConfirmView(
                draft: draft,
                profileStore: profileStore,
                store: store,
                saveOverride: saveOverride,
                onSaved: onSaved,
                onCancel: { self.draft = nil })
        } else {
            editor
        }
    }

    private var editor: some View {
        NavigationStack {
            Form {
                Section {
                    // The real system PasteButton, uncovered: iOS checks that the
                    // paste control is actually visible and hit-testable before
                    // authorizing a programmatic paste. No custom label/overlay on
                    // top; only system-supported appearance modifiers below. It is
                    // centered when it does not need the full row, and explicitly
                    // disabled when the pasteboard has no text.
                    PasteButton(payloadType: String.self) { strings in
                        if let pasted = strings.first {
                            text = pasted
                            errorMessage = nil
                        }
                    }
                    .tint(Color(uiColor: .systemBlue))
                    .buttonBorderShape(.roundedRectangle(radius: 14))
                    .labelStyle(.titleAndIcon)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .disabled(!pasteboardHasText)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("wgPasteButton")
                    PasteTextView(text: $text)
                        .frame(minHeight: 200)
                    if isWorking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("wg.parse.inProgress".l10n)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("wg.common.cancel".l10n) { parseTask?.cancel() }
                                .buttonStyle(UpstreamTintButtonStyle())
                        }
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("pasteError")
                    }
                } footer: {
                    Text("wg.paste.hint".l10n)
                }
            }
            .navigationTitle("add.wg.paste".l10n)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("wg.common.cancel".l10n) { dismissSheet() }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        parseTask = Task { await submit() }
                    } label: {
                        if isWorking {
                            ProgressView()
                        } else {
                            Text("add.paste.continue".l10n)
                        }
                    }
                    .buttonStyle(UpstreamBarTextButtonStyle())
                    .disabled(isWorking || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { pasteboardHasText = UIPasteboard.general.hasStrings }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                pasteboardHasText = UIPasteboard.general.hasStrings
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                pasteboardHasText = UIPasteboard.general.hasStrings
            }
            .task {
#if DEBUG && targetEnvironment(simulator)
                guard !isWorking, draft == nil,
                      let path = UserDefaults.standard.string(forKey: "uiPreviewPasteFile"),
                      !path.isEmpty,
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                      let config = try? WireGuardImport.decodeConfigData(data) else { return }
                text = config
                await submit()
#endif
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    private func dismissSheet() { dismiss() }

    private func submit() async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "add.paste.empty".l10n
            return
        }
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }
        do {
            switch WireGuardUILogic.scanTarget(trimmed) {
            case .wireGuardConfig:
                draft = try await WireGuardImport.parseDraftOffMain(trimmed)
            case .wireGuardLink:
                draft = try await WireGuardImport.draftForLink(trimmed)
            default:
                errorMessage = "wg.paste.unknownFormats".l10n
            }
        } catch is CancellationError {
            parseTask = nil
        } catch {
            // 格式错误留在当前面板显示原因，不关闭面板。
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}

/// 关闭智能引号 / 智能破折号 / 自动更正，避免粘贴的 .conf 被键盘替换字符。
struct PasteTextView: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.backgroundColor = .clear
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text { uiView.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let binding: Binding<String>
        init(text: Binding<String>) { binding = text }
        func textViewDidChange(_ textView: UITextView) {
            binding.wrappedValue = textView.text
        }
    }
}

// MARK: - Tailscale Auth Key

struct TailscaleAuthKeySheet: View {
    let onSave: (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var errorMessage: String?
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("add.tailscale.authKeyPlaceholder".l10n, text: $key)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("add.tailscale.authKeyFooter".l10n)
                }
            }
            .navigationTitle("add.tailscale.authKey".l10n)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("wg.common.cancel".l10n) { dismiss() }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("add.tailscale.save".l10n)
                        }
                    }
                    .buttonStyle(UpstreamBarTextButtonStyle())
                    .disabled(isSaving || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() async {
        errorMessage = nil
        isSaving = true
        defer { isSaving = false }
        if let error = await onSave(key) {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}

// MARK: - Tailscale 浏览器登录

struct TailscaleLoginSheet: View {
    @EnvironmentObject private var client: ConcordClient
    @ObservedObject private var flow = TailnetLoginFlow.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var didStart = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    NetworkIconTile(kind: .network(.tailscale), size: .large)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("add.tailscale.login".l10n)
                            .font(.headline)
                        Text(statusText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if flow.isBusy && flow.authorizationURL == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                }
                if flow.phase == .windowClosed {
                    Button {
                        flow.reopen(client: client)
                    } label: {
                        Text("networks.tailscale.login.continue".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                if flow.phase == .needsApproval {
                    Button {
                        flow.openAdminConsole()
                    } label: {
                        Text("networks.tailscale.login.openAdmin".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Color(.label), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                if flow.authorizationURL != nil {
                    Button {
                        flow.openInSystemBrowser()
                    } label: {
                        Text("add.tailscale.openBrowser".l10n)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(.label))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(NetworkUI.controlFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                if case .failed(let message) = flow.phase {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("add.tailscale.retry".l10n) {
                        flow.cancel()
                        flow.start(client: client)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                }
                Spacer()
            }
            .padding(20)
            .background(ConcordTheme.pageBackground.ignoresSafeArea())
            .navigationTitle("add.tailscale.login".l10n)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("wg.common.close".l10n) {
                        flow.cancel()
                        dismiss()
                    }
                    .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
            .task {
                guard !didStart else { return }
                didStart = true
                if flow.phase == .idle || flow.phase == .authorized {
                    flow.start(client: client)
                }
            }
        }
    }

    private var statusText: String {
        switch flow.phase {
        case .idle: return "add.tailscale.statusIdle".l10n
        case .preparing: return "add.tailscale.statusPreparing".l10n
        case .requestingLink: return "add.tailscale.statusRequesting".l10n
        case .waitingAuthorization: return "networks.tailscale.login.waiting".l10n
        case .windowClosed: return "networks.tailscale.login.windowClosedTitle".l10n
        case .needsApproval: return "networks.tailscale.login.needsApprovalTitle".l10n
        case .authorized: return "add.tailscale.statusAuthorized".l10n
        case .failed(let message): return message
        }
    }
}
