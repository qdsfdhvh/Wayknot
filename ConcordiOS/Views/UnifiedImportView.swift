import SwiftUI

// MARK: - Import from link (FlClash: lib/views/profiles/add.dart
// showNamedUrlsForm -> features/form/named_url_form.dart)
// Upstream shape: a compact bottom sheet (showFormSheet), NOT a
// full-page form — header with ✕ (close) / title / single⇄batch
// toggle / ✓ (submit), then the fields in order: 名称 (optional),
// 链接 (required), age 私钥 (optional). The sheet is presented
// with .formSheetChrome() by ProfilesView. The ✓ submits; on
// success the sheet dismisses (upstream behaviour) — no
// field-clearing + stay-open pattern, no hero card, no clipboard
// auto-fill, no kind chip, no per-line results, no tip text.
// The QR scanner feeds this same form (ProfilesView hands the
// scanned text in with autoImport).

struct UnifiedImportView: View {
    let profileStore: ProfileStore

    @StateObject private var importer: UnifiedImporter
    @StateObject private var wgStore = CustomProxyStore()
    @Environment(\.dismiss) private var dismiss
    @State private var importText = ""
    @State private var profileName = ""
    /// Age secret key (FlClash add.dart withAgeSecretKey: true):
    /// carried into addProfileFromLink so an age-encrypted
    /// subscription imports in one step instead of needing a second
    /// visit to 编辑. Only used for subscription links.
    @State private var ageSecretKey = ""
    /// v0.2.247: upstream named_url_form.dart opens SINGLE with a
    /// toggle to batch — the old default (batch) is reversed.
    @State private var isBatch = false
    /// Shown when the ✓ submit is refused (empty field, invalid
    /// link, no recognisable batch line) or when the import ran
    /// and every line failed (the sheet stays open so the user can
    /// fix the text; importer.summaryText carries the counts).
    @State private var submitError: String?
    /// Text handed in by the QR scanner (ProfilesView): filled into
    /// the field and imported automatically when `autoImport` is set.
    private let initialText: String
    private let autoImport: Bool

    /// Called just before the page closes after a successful import.
    private let onImported: ((NetworkID) -> Void)?

    init(profileStore: ProfileStore, initialText: String = "", autoImport: Bool = false,
         onImported: ((NetworkID) -> Void)? = nil) {
        self.onImported = onImported
        self.profileStore = profileStore
        self.initialText = initialText
        self.autoImport = autoImport
        _importer = StateObject(wrappedValue: UnifiedImporter(profileStore: profileStore))
        _importText = State(initialValue: initialText)
    }

    private var canImport: Bool {
        !importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !importer.isImporting
    }

    /// The existing profile using this exact subscription URL, if
    /// any (FlClash add.dart:60-62 existingUrls — the store also
    /// guards in addFromURL, this surfaces it before downloading).
    /// Single mode only: in batch mode the field holds many lines.
    private var duplicateProfile: Profile? {
        guard !isBatch else { return nil }
        let url = importText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UnifiedImporter.singleItemKind(url) == .subscription else { return nil }
        return profileStore.profiles.first {
            $0.kind == .url && $0.urlString?.trimmingCharacters(in: .whitespaces) == url
        }
    }

    /// Link validation (FlClash add.dart:54-59 urlValidator with
    /// unwrapInstallConfigUrl: must be a URL or share link, else
    /// invalidLinkTip). Single mode only — batch lines are
    /// validated per line by the importer.
    private var linkValidationError: String? {
        guard !isBatch else { return nil }
        let text = importText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              !UnifiedImporter.looksLikeYamlDocument(text),
              !UnifiedImporter.isWireGuardInput(text),
              UnifiedImporter.singleItemKind(text) == .unknown else { return nil }
        return "import.badLink".l10n(zh: "链接无效：不是订阅链接、节点链接或 YAML 配置")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Fields in upstream order: 名称, 链接, age 私钥.
                    nameField
                    linkField
                    ageKeyField
                    if let duplicate = duplicateProfile {
                        Text("import.duplicate".l10n(zh: "该订阅链接已存在（「%@」）：请直接更新该订阅，或先删除它再导入。", duplicate.name))
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let error = submitError ?? linkValidationError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // One-line outcome when the import ran and the
                    // sheet stayed open (everything failed, or the
                    // switch failed after a successful import).
                    // activatedName == nil is exactly "stayed open".
                    if let summary = importer.summaryText,
                       importer.activatedName == nil {
                        Text(summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .navigationTitle(isBatch ? "import.titleBatch".l10n(zh: "批量导入") : "import.title".l10n(zh: "从链接导入"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    UpstreamBarButton(systemName: "xmark", label: "import.close".l10n(zh: "关闭")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // v0.2.192 (C-46): the single ⇄ batch switch
                    // icon (upstream named_url_form.dart:236-260).
                    UpstreamBarButton(systemName: isBatch ? "doc.text" : "list.bullet", label: isBatch ? "import.toSingle".l10n(zh: "切换到单条导入") : "import.toBatch".l10n(zh: "切换到批量导入")) {
                        submitError = nil
                        isBatch.toggle()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    UpstreamBarButton(systemName: "checkmark", label: "import.submit".l10n(zh: "提交")) {
                        Task { await performImport() }
                    }
                    .disabled(!canImport)
                }
            }
            .task {
                if autoImport, !importText.isEmpty {
                    await performImport()
                }
            }
            .sheet(item: $importer.pendingWireGuardDraft) { draft in
                WireGuardScanConfirmView(
                    draft: draft,
                    profileStore: profileStore,
                    store: wgStore,
                    onSaved: { _ in
                        importer.pendingWireGuardDraft = nil
                        onImported?(.wireguard)
                        dismiss()
                    },
                    onCancel: {
                        importer.pendingWireGuardDraft = nil
                    })
                .formSheetChrome()
            }
        }
    }

    // MARK: - Name field (upstream: 名称, optional)

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("import.name".l10n(zh: "名称"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("import.optional".l10n(zh: "可选"), text: $profileName)
                .font(.footnote.weight(.semibold))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 14))
        }
        .concordCard()
    }

    // MARK: - Link field (upstream: 链接, required)

    private var linkField: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("import.link".l10n(zh: "链接"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField(isBatch ? "import.oneLinkPerLine".l10n(zh: "每行一个链接") : "import.required".l10n(zh: "必填"), text: $importText, axis: .vertical)
                    .font(.footnote.weight(.semibold))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .lineLimit(isBatch ? 3...6 : 1...1)
                if !importText.isEmpty {
                    Button {
                        importText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(UpstreamTintButtonStyle())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 14))
        }
        .concordCard()
    }

    // MARK: - Age key field (upstream: age 私钥, optional)

    private var ageKeyField: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("import.ageKey".l10n(zh: "age 私钥"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            SecureField("import.optional".l10n(zh: "可选"), text: $ageSecretKey)
                .font(.footnote.weight(.semibold))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ConcordTheme.softFill, in: RoundedRectangle(cornerRadius: 14))
        }
        .concordCard()
    }

    /// Submit (upstream _handleSubmit): validate first — empty →
    /// "链接不能为空", non-URL/share-link → invalidLinkTip, batch
    /// with no recognisable line → the same tip. Then import
    /// (single mode imports exactly the one link, §4-G) and dismiss
    /// on success, like upstream's form popping with its values.
    /// On failure the sheet stays open with the summary so the user
    /// can fix the text.
    private func performImport() async {
        submitError = nil
        let text = importText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            submitError = "import.linkEmpty".l10n(zh: "链接不能为空")
            return
        }
        if !UnifiedImporter.looksLikeYamlDocument(text) && !UnifiedImporter.isWireGuardInput(text) {
            if isBatch {
                guard UnifiedImporter.nonEmptyLines(text).contains(where: { UnifiedImporter.kind(of: $0) != .unknown }) else {
                    submitError = "import.badLink".l10n(zh: "链接无效：不是订阅链接、节点链接或 YAML 配置")
                    return
                }
            } else if UnifiedImporter.singleItemKind(text) == .unknown {
                submitError = "import.badLink".l10n(zh: "链接无效：不是订阅链接、节点链接或 YAML 配置")
                return
            }
        }
        let key = ageSecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        await importer.importText(importText, name: name.isEmpty ? nil : name, ageSecretKey: key.isEmpty ? nil : key, single: !isBatch)
        // Success = the import switched to the new profile (the old
        // field-clearing condition). A successful import whose switch
        // failed, or an all-failed import, keeps the sheet open with
        // the summary visible.
        if importer.activatedName != nil {
            onImported?(.proxy)
            dismiss()
        }
    }
}
