import SwiftUI

// MARK: - Backup / restore (Tools / Settings -> 备份与恢复)
// Export: FlClash format (config.json + database.sqlite + the
// profile / script / provider / MITM files), built by
// FlClashExport and shared via ShareLink (隔空投送、存到「文件」、
// 发给自己都行); a real FlClash can restore it directly. Import:
// the restore-option dialog (all / onlyProfiles) comes BEFORE
// the file picker (upstream order); the file is auto-detected —
// config.json present means FlClash format, a manifest.json with
// format concord-ios-backup means the old format, which still
// restores through BackupStore.restore. A corrupt file reports a
// clear error and changes nothing — the message says so.
//
// After a successful restore the stores are reloaded here (profiles
// / settings / MITM modules / theme) and the active profile is
// re-applied live when the tunnel is running.
//
// v0.2.159: sections, order and wording follow upstream
// backup_and_restore.dart (远程 / 本地 / 选项). Kept, restyled
// only: the generate + share export (the iOS equivalent of
// upstream's desktop save-file picker) and the inline WebDAV
// fields (upstream uses a WebDAVForm sheet).

struct BackupView: View {
    @EnvironmentObject private var profileStore: ProfileStore
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var mitmModuleStore: MitmModuleStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var proxyStyleStore: ProxyStyleStore
    @EnvironmentObject private var proxyStore: ProxyStore
    @EnvironmentObject private var ruleStore: RuleStore
    @EnvironmentObject private var dnsStore: DnsStore
    @EnvironmentObject private var trafficStore: TrafficStore
    @EnvironmentObject private var client: ConcordClient
    @EnvironmentObject private var clashProviderStore: ClashProviderStore

    @StateObject private var backupStore = BackupStore()

    @State private var backupURL: URL?
    @State private var showScopeDialog = false
    /// What happens after the restore-options dialog is dismissed:
    /// pick a local file, or restore a file just downloaded from
    /// WebDAV. Upstream (backup_and_restore.dart:94) asks the
    /// restore option BEFORE the file is picked, and there is no
    /// second confirm afterwards — the dialog IS the choice.
    private enum PendingAfterScope {
        case pickFile
        case restoreDownload
    }
    @State private var pendingAfterScope: PendingAfterScope?
    @State private var pickedURL: URL?
    /// A backup that replaces, waiting for the user to see what it deletes.
    private struct PendingReplace: Identifiable {
        let id = UUID()
        let backup: BackupStore.Loaded
        let deletions: [BackupStore.Deletion]
    }
    @State private var pendingReplace: PendingReplace?
    /// What to do once the user has read that the file holds passwords and keys.
    private enum SecretsAction { case create, upload }
    @State private var secretsAction: SecretsAction?
    @State private var message: String?
    @State private var errorMessage: String?
    @State private var restoreScope: BackupStore.RestoreScope = .all
    // WebDAV account (FlClash: 备份与恢复 -> WebDAV 远程备份）.
    // Stored in UserDefaults like the other app settings; FlClash
    // keeps its WebDAV credentials in its own database the same way.
    @AppStorage("ConcordiOS.webdav.url") private var webdavURL = ""
    @AppStorage("ConcordiOS.webdav.username") private var webdavUsername = ""
    @AppStorage("ConcordiOS.webdav.password") private var webdavPassword = ""
    @AppStorage("ConcordiOS.webdav.fileName") private var webdavFileName = "backup.zip"
    @State private var webdavStatus: String?
    /// v0.2.192 (B2): the WebDAV form page (upstream
    /// _showAddWebDAV → WebDAVForm sheet).
    @State private var showWebDAVForm = false
    /// True once an address is saved (upstream `dav == null`
    /// vs set): the account row + edit button + filename row
    /// + remote backup/restore rows only render then; with no
    /// account the section shows the bind row only (B3: no
    /// grey "未配置" dot — upstream shows no indicator at all
    /// without a saved account).
    private var isWebDAVConfigured: Bool {
        !webdavURL.trimmingCharacters(in: .whitespaces).isEmpty
    }
    /// Live WebDAV connectivity (FlClash DAVConnectionController,
    /// a ValueNotifier<bool?>: null = testing spinner, true =
    /// green, false = red). The extra .unconfigured covers the
    /// no-account case — upstream shows no indicator at all
    /// without a saved account; ours shows a grey "未配置" dot.
    /// The manual "测试连接" button is gone (upstream has none):
    /// the indicator re-tests itself whenever the account changes.
    private enum WebDAVConnectionState {
        case unconfigured, testing, connected, failed
    }
    @State private var webdavState: WebDAVConnectionState = .unconfigured
    /// Request-id guard (upstream _requestId): only the newest
    /// test may write the indicator, so a slow earlier ping can
    /// never overwrite a newer result.
    @State private var webdavTestID = 0
    /// The credentials of the last completed test (upstream
    /// _lastProps, file name excluded): unchanged credentials are
    /// not re-pinged.
    @State private var lastTestedWebDAVAccount: WebDAVAccount?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // 远程 (upstream first section,
                // backup_and_restore.dart:162-229): unbound = a
                // no-info row + a tonal 绑定 button opening the
                // WebDAVForm sheet; bound = the account row
                // (username + connection status + indicator) +
                // a tonal 编辑 button + a filename input row
                // (resettable to the default) + plain-text
                // backup / restore rows. No inline fields, no
                // "未配置" dot (B2/B3, v0.2.192).
                UpstreamCardSection(header: "远程") {
                    if !isWebDAVConfigured {
                        HStack(spacing: 16) {
                            UpstreamRowIcon(systemName: "person.crop.circle")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("未绑定")
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                Text("绑定 WebDAV 以使用远程备份")
                                    .font(.subheadline)
                                    .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            }
                            Spacer()
                            // TonalButton (bar size): tonalFill
                            // capsule, 44pt bar height.
                            Button("绑定") { showWebDAVForm = true }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(minHeight: 44)
                                .background(ConcordTheme.tonalFill, in: Capsule())
                                // v0.2.216 P1-10: a TonalButton swells
                                // on press (was Ink).
                                .buttonStyle(UpstreamSwellButtonStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 56)
                    } else {
                        HStack(spacing: 16) {
                            UpstreamRowIcon(systemName: "person.crop.circle")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(webdavUsername.isEmpty ? webdavURL : webdavUsername)
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                // Upstream _DavConnectionIndicator
                                // next to the "连接状态" label: a
                                // 12pt spinner while testing, a
                                // green dot when connected, a red
                                // dot on failure.
                                HStack(spacing: 6) {
                                    Text("连接状态")
                                        .font(.subheadline)
                                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    switch webdavState {
                                    case .unconfigured:
                                        EmptyView()
                                    case .testing:
                                        ProgressView()
                                            .controlSize(.small)
                                    case .connected:
                                        Circle()
                                            .fill(Color.green)
                                            .frame(width: 12, height: 12)
                                    case .failed:
                                        Circle()
                                            .fill(Color.red)
                                            .frame(width: 12, height: 12)
                                    }
                                    switch webdavState {
                                    case .testing:
                                        Text("正在检测…")
                                            .font(.subheadline)
                                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    case .connected:
                                        Text("已连接")
                                            .font(.subheadline)
                                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    case .failed:
                                        Text("连接失败")
                                            .font(.subheadline)
                                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                    case .unconfigured:
                                        EmptyView()
                                    }
                                }
                            }
                            Spacer()
                            Button("编辑") { showWebDAVForm = true }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(.label))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(minHeight: 44)
                                .background(ConcordTheme.tonalFill, in: Capsule())
                                // v0.2.216 P1-10: a TonalButton swells
                                // on press (was Ink) — the bound-state
                                // twin of the 绑定 button above.
                                .buttonStyle(UpstreamSwellButtonStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 56)
                        UpstreamDivider(leading: 16)
                        // Filename input row (upstream
                        // ListItem.input, resetValue =
                        // defaultDavFileName = "backup.zip",
                        // common.dart:433).
                        HStack(spacing: 8) {
                            TextField("备份文件名", text: $webdavFileName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if webdavFileName != "backup.zip" {
                                Button("重置为默认") {
                                    webdavFileName = "backup.zip"
                                }
                                // v0.2.218 P2-6: in-row text button — Tint.
                                .buttonStyle(UpstreamTintButtonStyle())
                                .font(.footnote)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(minHeight: 56)
                        UpstreamDivider(leading: 16)
                        backupActionRow(title: "上传当前备份到 WebDAV") {
                            secretsAction = .upload
                        }
                        .disabled(webdavURL.trimmingCharacters(in: .whitespaces).isEmpty || backupStore.isWorking)
                        UpstreamDivider()
                        backupActionRow(title: "从 WebDAV 下载并恢复") {
                            Task { await downloadFromWebDAV() }
                        }
                        .disabled(webdavURL.trimmingCharacters(in: .whitespaces).isEmpty || backupStore.isWorking)
                    }
                    if let webdavStatus {
                        UpstreamDivider()
                        Text(webdavStatus)
                            .font(.footnote)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                }
                .sheet(isPresented: $showWebDAVForm) {
                    WebDAVFormView(
                        url: $webdavURL,
                        username: $webdavUsername,
                        password: $webdavPassword,
                        isConfigured: isWebDAVConfigured,
                        onSaved: { scheduleWebDAVTest() },
                        onDeleted: {
                            lastTestedWebDAVAccount = nil
                            webdavState = .unconfigured
                            webdavStatus = nil
                        }
                    )
                    .formSheetChrome()
                }

                // 本地 (upstream second section): backup + restore.
                VStack(alignment: .leading, spacing: 12) {
                    UpstreamCardSection(header: "本地") {
                        // v0.2.192 (B4): upstream local rows are
                        // plain-text rows (backup_and_restore.dart
                        // :230-246) — no leading icons. The
                        // generate + share two-step stays (the iOS
                        // equivalent of upstream's desktop
                        // save-file picker).
                        backupActionRow(title: "生成备份文件") {
                            secretsAction = .create
                        }
                        .disabled(backupStore.isWorking)
                        if let backupURL {
                            UpstreamDivider()
                            ShareLink(item: backupURL, preview: SharePreview("Wayknot 备份", image: Image(systemName: "archivebox"))) {
                                HStack(spacing: 16) {
                                    Text("分享备份文件")
                                        .font(.body)
                                        .foregroundStyle(Color(.label))
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(minHeight: 56)
                                .contentShape(Rectangle())
                            }
                            // v0.2.219 (P4 F): upstream's local rows
                            // are ListItem(onTap:) (backup_and_restore
                            // .dart:215-246) — a plain-text row, i.e.
                            // Ink. (ShareLink picks the style up
                            // from the environment like a Button.)
                            .buttonStyle(UpstreamInkButtonStyle())
                            UpstreamDivider()
                            Text("备份文件：\(backupURL.lastPathComponent)" + "\n" + "backup.secrets.short".l10n(zh: "文件里有密码和私钥，请只发给自己。"))
                                .font(.footnote)
                                .foregroundStyle(ConcordTheme.onSurfaceVariant)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                        }
                        UpstreamDivider(leading: 16)
                        backupActionRow(title: "选择备份文件…") {
                            pendingAfterScope = .pickFile
                            showScopeDialog = true
                        }
                        .disabled(backupStore.isWorking)
                    }
                    Text("备份为兼容格式（config.json + database.sqlite + 配置文件），新文件名为 Wayknot_backup_YYYY-MM-DD.zip；仍可恢复旧 App 导出的 FlClash_backup_*.zip。实时快照（流量、连接、日志）和地理数据库不备份，下次打开 App 时会自动重新生成。")
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .padding(.horizontal, 16)
                }

                // 选项 (upstream third section): the restore strategy.
                VStack(alignment: .leading, spacing: 12) {
                    UpstreamCardSection(header: "选项") {
                        Picker("backup.strategy.title".l10n, selection: $backupStore.restoreStrategy) {
                            ForEach(BackupStore.RestoreStrategy.allCases) { strategy in
                                Text(strategy.label).tag(strategy)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(16)
                        UpstreamDivider(leading: 16)
                        Text(backupStore.restoreStrategy.detail)
                            .font(.footnote)
                            .foregroundStyle(ConcordTheme.onSurfaceVariant)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    Text("backup.restore.hint".l10n)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .padding(.horizontal, 16)
                }

                if backupStore.isWorking {
                    ProgressView("正在处理…")
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .padding(.horizontal, 16)
                }
                if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(ConcordTheme.onSurfaceVariant)
                        .padding(.horizontal, 16)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            // v0.2.66: tab-bar clearance for pushed pages.
            .padding(.bottom, ConcordTheme.pushedPageClearance)
        }
        .background(ConcordTheme.pageBackground)
        .upstreamNavBar(title: "备份与恢复")
        // Upstream _pickRestoreOption →
        // dialogs.showCommonDialog<RestoreOption>
        // (RestoreOptionsDialog) (backup_and_restore.dart:94): the
        // all / onlyProfiles choice, BEFORE the file is picked.
        // "仅恢复配置" is upstream's trap in plain words: it still
        // restores all the data (profiles, rules, scripts, MITM
        // modules) and only keeps the current settings.
        .alert("恢复备份", isPresented: $showScopeDialog) {
            Button("取消", role: .cancel) {
                pendingAfterScope = nil
                forgetPickedFile()
            }
            Button("恢复所有数据") {
                restoreScope = .all
                proceedAfterScope()
            }
            Button("仅恢复配置文件") {
                restoreScope = .profilesOnly
                proceedAfterScope()
            }
        } message: {
            Text("恢复所有数据：备份里的配置与设置全部恢复。仅恢复配置文件：备份里的数据全部恢复，但保持当前设置不变。")
        }
        .alert("backup.secrets.title".l10n(zh: "备份里有密码和私钥"), isPresented: Binding(
            get: { secretsAction != nil }, set: { if !$0 { secretsAction = nil } }), presenting: secretsAction) { action in
            Button("common.cancel".l10n, role: .cancel) {}
            Button(action == .upload ? "backup.secrets.upload".l10n(zh: "继续上传") : "backup.secrets.create".l10n(zh: "继续生成")) {
                Task {
                    switch action {
                    case .create: await createBackup()
                    case .upload: await uploadToWebDAV()
                    }
                }
            }
        } message: { _ in
            Text("backup.secrets.message".l10n(zh: "备份文件没有加密，里面有节点密码、WireGuard 私钥和订阅链接。拿到文件的人可以使用你的网络，请自己保管好，不要发给别人。"))
        }
        .sheet(item: $pendingReplace, onDismiss: forgetPickedFile) { pending in
            ReplaceConfirmView(
                deletions: pending.deletions, hasData: pending.backup.hasData, profilesOnly: restoreScope == .profilesOnly
            ) {
                Task { await restore(pending.backup) }
            }
            .formSheetChrome()
        }
        .onAppear {
            if RestoreRecoveryModel.launchOutcome == .rolledBack {
                RestoreRecoveryModel.launchOutcome = .clean
                message = "backup.recovery.rolledBack".l10n(zh: "上一次恢复没有完成，已自动回到恢复前的数据。需要的话请重新恢复。")
            }
        }
        .onDisappear { forgetSharedFile() }
        .task {
            // Live WebDAV indicator (FlClash shows the account state
            // on the page; DAVConnectionController.update runs on
            // page init): ping once on appear when an address is
            // already filled in. Later edits re-test themselves
            // through the debounced scheduleWebDAVTest.
            if !webdavURL.trimmingCharacters(in: .whitespaces).isEmpty {
                await testWebDAV()
            }
        }
    }

    /// One action row: 17pt title, no leading icon (upstream
    /// backup_and_restore.dart:215-246 — the backup / restore
    /// rows are plain-text rows; v0.2.192 B2/B4).
    private func backupActionRow(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(Color(.label))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(UpstreamInkButtonStyle())
    }

    /// v0.2.186: the picked backup file, read through
    /// FileImportPresenter (v0.2.177) — SwiftUI's .fileImporter
    /// orphans its coordinator here, so the pick never fires.
    /// Body is the old fileImporter handler, unchanged.
    private func handlePickedBackupFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            if let url = urls.first {
                pickedURL = url
                // The scope was already chosen in the dialog
                // before the picker opened; restore directly.
                Task { await openBackup() }
            }
        case .failure(let error):
            errorMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    /// Runs after the scope dialog dismisses, so the file picker
    /// is not presented while the dialog is still up.
    private func proceedAfterScope() {
        let pending = pendingAfterScope
        pendingAfterScope = nil
        DispatchQueue.main.async {
            switch pending {
            case .pickFile:
                FileImportPresenter.shared.present { url in
                    handlePickedBackupFile(.success([url]))
                }
            case .restoreDownload:
                Task { await openBackup() }
            case .none:
                break
            }
        }
    }

    private var webdavAccount: WebDAVAccount {
        WebDAVAccount(url: webdavURL, username: webdavUsername, password: webdavPassword, fileName: webdavFileName)
    }

    /// Re-tests the connection ~0.8 s after the last account edit
    /// (upstream calls update() when the saved account changes;
    /// the debounce keeps per-keystroke pings from spamming the
    /// server while the user is still typing). A newer scheduled
    /// test cancels an older one via the request id.
    private func scheduleWebDAVTest() {
        webdavTestID += 1
        let requestID = webdavTestID
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard requestID == webdavTestID else { return }
            await testWebDAV()
        }
    }

    /// Pings the current account and drives the live indicator
    /// (FlClash DAVConnectionController.update): unchanged
    /// credentials (file name excluded) are not re-pinged, and
    /// only the newest test may write the result. @MainActor: the
    /// @State writes after the ping await must land on the main
    /// thread.
    @MainActor
    private func testWebDAV() async {
        let account = webdavAccount
        guard !account.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            webdavState = .unconfigured
            return
        }
        if let tested = lastTestedWebDAVAccount,
           tested.url == account.url,
           tested.username == account.username,
           tested.password == account.password {
            return
        }
        webdavTestID += 1
        let requestID = webdavTestID
        webdavState = .testing
        do {
            try await WebDAVClient(account: account).testConnection()
            guard requestID == webdavTestID else { return }
            lastTestedWebDAVAccount = account
            webdavState = .connected
            webdavStatus = "WebDAV 连接成功"
        } catch {
            guard requestID == webdavTestID else { return }
            lastTestedWebDAVAccount = account
            webdavState = .failed
            webdavStatus = "WebDAV 连接失败：\(error.localizedDescription)"
        }
    }

    /// @MainActor like testWebDAV: the @State writes after the
    /// upload await must land on the main thread.
    @MainActor
    private func uploadToWebDAV() async {
        backupStore.isWorking = true
        defer { backupStore.isWorking = false }
        do {
            guard let context = flClashExportContext() else {
                throw NSError(domain: "ConcordiOS", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "App Group 容器不可用"])
            }
            let url = try await backupStore.createFlClashBackup(context: context)
            defer { BackupFiles.remove(url) }
            let data = try Data(contentsOf: url)
            try await WebDAVClient(account: webdavAccount).upload(data)
            // A successful upload proves the account works.
            lastTestedWebDAVAccount = webdavAccount
            webdavState = .connected
            webdavStatus = "已上传到 WebDAV：\(webdavFileName)"
        } catch {
            webdavStatus = "上传失败：\(error.localizedDescription)"
        }
    }

    /// @MainActor like testWebDAV: the @State writes after the
    /// download await must land on the main thread.
    @MainActor
    private func downloadFromWebDAV() async {
        backupStore.isWorking = true
        defer { backupStore.isWorking = false }
        do {
            let data = try await WebDAVClient(account: webdavAccount).download()
            forgetPickedFile()
            pickedURL = try BackupFiles.write(data, name: "download.zip")
            webdavStatus = "已下载备份，请选择恢复选项"
            // Same order as a local file: the restore dialog first,
            // then the restore itself (via the dialog's choice).
            pendingAfterScope = .restoreDownload
            showScopeDialog = true
        } catch {
            webdavStatus = "下载失败：\(error.localizedDescription)"
        }
    }

    private func createBackup() async {
        backupStore.isWorking = true
        message = nil
        errorMessage = nil
        do {
            guard let context = flClashExportContext() else {
                throw NSError(domain: "ConcordiOS", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "App Group 容器不可用"])
            }
            forgetSharedFile()
            backupURL = try await backupStore.createFlClashBackup(context: context)
            message = "备份已生成（兼容格式），点「分享备份文件」保存或发送。"
        } catch {
            errorMessage = "生成备份失败：\(error.localizedDescription)"
        }
        backupStore.isWorking = false
    }

    private func flClashExportContext() -> FlClashExportContext? {
        FlClashExportContext.current(
            profiles: profileStore.profiles, settings: settingsStore, theme: themeStore,
            proxyStyle: proxyStyleStore, webdav: webdavAccount,
            restoreStrategy: backupStore.restoreStrategy, mitmModuleStore: mitmModuleStore)
    }

    /// The files hold private keys: gone as soon as nothing needs them.
    private func forgetSharedFile() {
        if let backupURL { BackupFiles.remove(backupURL) }
        backupURL = nil
    }

    private func forgetPickedFile() {
        if let pickedURL { BackupFiles.remove(pickedURL) }
        pickedURL = nil
    }

    /// Reads and checks the picked file. Replacing asks once more, with the
    /// list of what it deletes; merging deletes nothing and starts right away.
    @MainActor
    private func openBackup() async {
        guard let pickedURL else { return }
        backupStore.isWorking = true
        message = nil
        errorMessage = nil
        do {
            let backup = try await Task.detached { try BackupStore.load(pickedURL) }.value
            forgetPickedFile()
            if backupStore.restoreStrategy == .override {
                backupStore.isWorking = false
                pendingReplace = PendingReplace(
                    backup: backup, deletions: BackupStore.deletions(by: backup, scope: restoreScope))
            } else {
                await restore(backup)
            }
        } catch {
            forgetPickedFile()
            backupStore.isWorking = false
            errorMessage = "恢复失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func restore(_ backup: BackupStore.Loaded) async {
        backupStore.isWorking = true
        // Leaving the app must not cut the restore short.
        var background = UIBackgroundTaskIdentifier.invalid
        func endBackground() {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "restore") { endBackground() }
        defer {
            backupStore.isWorking = false
            endBackground()
        }
        do {
            message = try await backupStore.restore(
                backup, scope: restoreScope, strategy: backupStore.restoreStrategy,
                stores: BackupStore.Stores(
                    settings: settingsStore, theme: themeStore, proxyStyle: proxyStyleStore,
                    modules: mitmModuleStore, client: client, others: {
                        NamedFilterStore.shared.reload()
                        IconSetStore.shared.reload()
                        clashProviderStore.reload()
                        WireGuardApplyCoordinator.shared.reload()
                    }))
            // The live pages pull from the core, which runs the new data now.
            await proxyStore.refresh()
            await ruleStore.refresh()
            await dnsStore.refresh()
            await trafficStore.refresh()
        } catch {
            errorMessage = "恢复失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - What replacing deletes

/// The second question before a restore that replaces: everything it deletes,
/// by kind and with numbers.
private struct ReplaceConfirmView: View {
    let deletions: [BackupStore.Deletion]
    let hasData: Bool
    let profilesOnly: Bool
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    private func title(_ deletion: BackupStore.Deletion) -> String {
        let count = deletion.names.count
        switch deletion.kind {
        case .profiles: return "backup.replace.profiles".l10n(zh: "订阅（%@ 个）", count)
        case .nodes: return "backup.replace.nodes".l10n(zh: "节点（%@ 个）", count)
        case .rules: return "backup.replace.rules".l10n(zh: "规则（%@ 条）", count)
        case .scripts: return "backup.replace.scripts".l10n(zh: "脚本（%@ 个）", count)
        case .modules: return "backup.replace.modules".l10n(zh: "模块（%@ 个）", count)
        }
    }

    private var explanation: String {
        if !hasData { return "backup.done.settingsOnly".l10n(zh: "这个备份里没有订阅、节点和规则，它们保持原样。") }
        if deletions.isEmpty { return "backup.replace.nothing".l10n(zh: "备份里包含你现有的全部订阅、节点、规则、脚本和模块，不会删除任何一项。") }
        return "backup.replace.message".l10n(zh: "下面这些不在备份里，恢复后会被删除，无法找回。")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(explanation)
                } footer: {
                    Text(profilesOnly ? "backup.replace.footer.data".l10n(zh: "两边都有的，以备份为准。设置保持不变。")
                         : "backup.replace.footer".l10n(zh: "两边都有的，以备份为准。设置也会换成备份里的。"))
                }
                ForEach(deletions) { deletion in
                    Section(title(deletion)) {
                        ForEach(Array(deletion.names.enumerated()), id: \.offset) { _, name in
                            Text(name).lineLimit(2)
                        }
                    }
                }
                Section {
                    Button(role: .destructive) {
                        dismiss()
                        onConfirm()
                    } label: {
                        Text(deletions.isEmpty ? "backup.replace.confirm".l10n(zh: "覆盖并恢复")
                             : "backup.replace.confirmDelete".l10n(zh: "删除这 %@ 项并恢复", deletions.reduce(0) { $0 + $1.names.count }))
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                    }
                }
            }
            .navigationTitle("backup.replace.title".l10n(zh: "确认覆盖"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("common.cancel".l10n) { dismiss() }
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
        }
    }
}

// MARK: - WebDAV form (v0.2.192 B2)

/// Upstream WebDAVForm (backup_and_restore.dart:341+): a form
/// sheet with the address / username / password fields only
/// (the filename lives on the main page, not in the form).
/// Validation mirrors upstream's _issue: the address must be a
/// URL, username and password must be non-empty. Edits stay in
/// local drafts until 保存, so 取消 discards them; 删除 clears
/// the saved account (upstream _delete). Saving re-tests the
/// connection through the caller's onSaved.
private struct WebDAVFormView: View {
    @Binding var url: String
    @Binding var username: String
    @Binding var password: String
    let isConfigured: Bool
    let onSaved: () -> Void
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftURL: String
    @State private var draftUsername: String
    @State private var draftPassword: String
    @State private var showDeleteConfirm = false
    @State private var attempted = false

    init(
        url: Binding<String>,
        username: Binding<String>,
        password: Binding<String>,
        isConfigured: Bool,
        onSaved: @escaping () -> Void,
        onDeleted: @escaping () -> Void
    ) {
        _url = url
        _username = username
        _password = password
        self.isConfigured = isConfigured
        self.onSaved = onSaved
        self.onDeleted = onDeleted
        _draftURL = State(initialValue: url.wrappedValue)
        _draftUsername = State(initialValue: username.wrappedValue)
        _draftPassword = State(initialValue: password.wrappedValue)
    }

    /// Upstream _issue: nil when the form is valid, otherwise
    /// the message for the first bad field.
    private var issue: String? {
        let trimmedURL = draftURL.trimmingCharacters(in: .whitespaces)
        guard !trimmedURL.isEmpty,
              let parsed = URL(string: trimmedURL),
              parsed.scheme != nil, parsed.host != nil else {
            return "请输入有效的 WebDAV 地址，如 https://dav.example.com/backup/"
        }
        guard !draftUsername.isEmpty else { return "用户名不能为空" }
        guard !draftPassword.isEmpty else { return "密码不能为空" }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("WebDAV 地址，如 https://dav.example.com/backup/", text: $draftURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("用户名", text: $draftUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $draftPassword)
                } footer: {
                    if attempted, let issue {
                        Text(issue)
                            .foregroundStyle(.red)
                    }
                }
                if isConfigured {
                    Section {
                        Button("删除 WebDAV 账号", role: .destructive) {
                            showDeleteConfirm = true
                        }
                        // v0.2.218 P2-6: List section row — Ink.
                        .buttonStyle(UpstreamInkButtonStyle())
                    }
                }
            }
            .navigationTitle("WebDAV 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("common.cancel".l10n) { dismiss() }
                        // v0.2.218 P2-6: toolbar text button — Tint.
                        .buttonStyle(UpstreamBarTextButtonStyle())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.save".l10n) {
                        if issue != nil {
                            attempted = true
                            return
                        }
                        url = draftURL
                        username = draftUsername
                        password = draftPassword
                        dismiss()
                        onSaved()
                    }
                    // v0.2.218 P2-6: toolbar text button — Tint.
                    .buttonStyle(UpstreamBarTextButtonStyle())
                }
            }
            .alert("删除这个 WebDAV 账号吗？", isPresented: $showDeleteConfirm) {
                Button("删除", role: .destructive) {
                    url = ""
                    username = ""
                    password = ""
                    dismiss()
                    onDeleted()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}
