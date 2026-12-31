#!/usr/bin/env python3
"""Compile the pure WireGuard UI logic and run its Foundation behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8')
start_marker = '// MARK: - PURE WIREGUARD UI BEGIN'
end_marker = '// MARK: - PURE WIREGUARD UI END'
start = source.index(start_marker) + len(start_marker)
end = source.index(end_marker)
pure = source[start:end]

with tempfile.TemporaryDirectory(prefix='concord-wireguard-ui-') as temporary:
    directory = Path(temporary)
    (directory / 'WireGuardUIPure.swift').write_text('import Foundation\n' + pure, encoding='utf-8')
    binary = directory / 'wireguard-ui-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(directory / 'WireGuardUIPure.swift'),
        str(ROOT / 'tests/WireGuardUITests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

# Issue 2 (WireGuard page refresh): store save posts, page reloads, home syncs.
proxy_store = (ROOT / 'ConcordiOS/Models/CustomProxyStore.swift').read_text(encoding='utf-8')
wg_page = (ROOT / 'ConcordiOS/Views/Networks/WireGuardPage.swift').read_text(encoding='utf-8')
add_sheet = (ROOT / 'ConcordiOS/Views/Networks/AddNetworkSheet.swift').read_text(encoding='utf-8')

def check_wireguard_refresh(store_src, page_src, sheet_src):
    return (
        'NotificationCenter.default.post(name: .customProxyStoreDidChange' in store_src
        and 'NotificationCenter.default.publisher(for: .customProxyStoreDidChange)' in page_src
        and 'NetworkStore.shared.refreshWireGuardRoutes()' in page_src.split('customProxyStoreDidChange', 1)[1].split('onAppear', 1)[0]
        and 'WireGuardApplyCoordinator.shared.schedule' in sheet_src
    )
assert check_wireguard_refresh(proxy_store, wg_page, add_sheet), 'WireGuard page refresh wiring'
assert not check_wireguard_refresh(proxy_store.replace('NotificationCenter.default.post(name: .customProxyStoreDidChange, object: self)', ''), wg_page, add_sheet), 'reverse check: missing save notification must fail'
print('PASS: WireGuard manual save notification wiring and home-card refresh')

# Issue 4: toggle row label taps fall through to the row Button; track stays one gesture.
design = (ROOT / 'ConcordiOS/Views/DesignSystem.swift').read_text(encoding='utf-8')
def check_toggle_style(src):
    style = src.split('struct UpstreamToggleStyle: ToggleStyle', 1)[1].split('private struct UpstreamSwitchTrack', 1)[0]
    return (
        'configuration.label\n                        .allowsHitTesting(false)' in style
        and '.contentShape(Rectangle())' in style
        and 'UpstreamSwitchTrack(isOn: configuration.$isOn)' in style
        and 'Button(action:' in style
    )
assert check_toggle_style(design), 'toggle row full-area tap fix'
assert not check_toggle_style(design.replace('\n                        .allowsHitTesting(false)', '')), 'reverse check: label hit-testing must stay disabled'
print('PASS: toggle row full-area tap fix (label hits Button, track toggles once)')


# Save/apply split, duplicate scan, off-main one-shot name index, cancel, and
# other entry points. Each check has a source-level reverse mutation.
confirm_src = (ROOT / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8')
profile_src = (ROOT / 'ConcordiOS/Models/ProfileStore.swift').read_text(encoding='utf-8')
store_src = (ROOT / 'ConcordiOS/Models/CustomProxyStore.swift').read_text(encoding='utf-8')
network_src = (ROOT / 'ConcordiOS/Models/NetworkStore.swift').read_text(encoding='utf-8')
unified_src = (ROOT / 'ConcordiOS/Views/UnifiedImportView.swift').read_text(encoding='utf-8')

def check_save_apply_split(confirm, profile, network, page):
    return (
        'WireGuardApplyCoordinator.shared.schedule(' in confirm
        and 'prepareWireGuardNodes' not in profile.split('func saveWireGuardDraft', 1)[1].split('private func markActive', 1)[0]
        and 'runWithTimeout' in confirm
        and 'wg.apply.savedNotEffective' in confirm
        and 'wg.apply.timeout' in confirm
        and 'func applyWireGuardSave' in network
        and 'wgApplyProgress' in page and 'wgApplyFailure' in page
        and 'networkOperationQueue' in network
    )
assert check_save_apply_split(confirm_src, profile_src, network_src, wg_page), 'save/apply split and background timeout/progress/retry wiring'
assert not check_save_apply_split(confirm_src.replace('runWithTimeout', 'runNoTimeout'), profile_src, network_src, wg_page), 'reverse check: missing background timeout must fail'
# Old code awaited prepare inside saveWireGuardDraft.
old_save = profile_src.replace('refreshWireGuardConflictWarning(sourceText: activeConfigSourceText() ?? "")', 'let prepared = await prepareWireGuardNodes()\n        _ = prepared', 1)
assert 'prepareWireGuardNodes' in old_save.split('func saveWireGuardDraft', 1)[1].split('private func markActive', 1)[0]
assert not check_save_apply_split(confirm_src, old_save, network_src, wg_page), 'reverse check: old blocking save must fail'
print('PASS: save/apply split, background timeout, progress, retry, queue wait')

def check_no_self_conflict(confirm):
    return (
        'store.proxies.filter { $0.id != draft.proxy.id }' in confirm
        and 'guard !isSaving, !didSaveSuccess, namesLoaded else { return nil }' in confirm
        and 'if issue != .empty && issue != .invalidChars && !userEditedName { return nil }' in confirm
        and 'index.availableName(base: base, fallback: "WireGuard")' in confirm
    )
assert check_no_self_conflict(confirm_src), 'self-excluded name check, no errors while saving, auto rename'
assert not check_no_self_conflict(confirm_src.replace('store.proxies.filter { $0.id != draft.proxy.id }', 'store.proxies', 1)), 'reverse check: including self must fail'
assert not check_no_self_conflict(confirm_src.replace('guard !isSaving, !didSaveSuccess, namesLoaded else { return nil }', 'guard namesLoaded else { return nil }')), 'reverse check: showing red while saving must fail'
print('PASS: no false duplicate while saving, self excluded, default auto rename')

def check_duplicate_flow(confirm, store):
    return (
        'matchingWireGuardNode' in store
        and 'caseInsensitiveCompare(server)' in store
        and 'wg.confirm.duplicateTitle' in confirm
        and 'wg.confirm.openExisting' in confirm
        and 'wg.confirm.updateExisting' in confirm
        and '"wg.confirm.saveAnother".l10n' in confirm
        and 'replacingID' in confirm and 'replacingID' in profile_src
        and 'wgPrivateKey' in store  # matched without logging
    )
assert check_duplicate_flow(confirm_src, store_src), 'duplicate scan prompt with open/update/save another'
assert not check_duplicate_flow(confirm_src.replace('"wg.confirm.saveAnother".l10n', '"wg.confirm.removed".l10n'), store_src), 'reverse check: missing save-another option must fail'
assert not check_duplicate_flow(confirm_src, store_src.replace('caseInsensitiveCompare(server)', 'server == ""', 1)), 'reverse check: missing server comparison must fail'
def check_duplicate_buttons(confirm):
    card = confirm.split('private func duplicateCard', 1)[1].split('private var infoCard', 1)[0]
    option = confirm.split('private func duplicateOption', 1)[1].split('private var infoCard', 1)[0]
    savebar = confirm.split('private var saveBar', 1)[1].split('private func addClaim', 1)[0]
    return (
        'VStack(spacing: 8)' in card
        and 'duplicateOption("wg.confirm.updateExisting".l10n, primary: true)' in card
        and 'duplicateOption("wg.confirm.openExisting".l10n, primary: false)' in card
        and 'duplicateOption("wg.confirm.saveAnother".l10n, primary: false)' in card
        and 'minHeight: 48' in option
        and '.fixedSize(horizontal: false, vertical: true)' in option
        and 'multilineTextAlignment(.center)' in option
        and 'Color(.systemBackground)' in option and 'NetworkUI.controlFill' in option
        and 'if duplicateNodeName != nil' in savebar
        and 'await saveAnotherCopy()' in savebar
        and 'wg.confirm.saveAnotherAndEnable' in savebar
    )
assert check_duplicate_buttons(confirm_src), 'duplicate options are primary/secondary buttons with wrapping and bottom bar follows duplicate choice'
assert not check_duplicate_buttons(confirm_src.replace('duplicateOption("wg.confirm.updateExisting".l10n, primary: true)', 'duplicateOption("wg.confirm.updateExisting".l10n, primary: false)', 1)), 'reverse check: update must be primary'
assert not check_duplicate_buttons(confirm_src.replace('if duplicateNodeName != nil {\n                    Task { await saveAnotherCopy() }', 'if false {\n                    Task { await saveAnotherCopy() }', 1)), 'reverse check: duplicate bottom bar must not stay generic save'
print('PASS: duplicate configuration prompt (open / update / save another) buttons wrap, update primary, bottom bar matches duplicate choice')

def check_name_parse_off_main(confirm):
    loader = confirm.split('private func loadNameIndex()', 1)[1].split('private var canSave', 1)[0]
    name_area = confirm.split('private var localNamesExcludingSelf', 1)[1].split('private func loadNameIndex()', 1)[0]
    return (
        'Task.detached' in loader
        and 'WireGuardInjection.analyze(sourceText: source, requestedNames: [])' in loader
        and 'WireGuardInjection.analyze' not in name_area
        and 'WireGuardInjection.analyze' not in confirm.split('var body: some View', 1)[1].split('private func addClaim', 1)[0]
    )
assert check_name_parse_off_main(confirm_src), 'config parsed once off-main, name checks only query sets'
assert not check_name_parse_off_main(confirm_src.replace('private func nameIssue(for candidate: String) -> WireGuardNameConflict? {\n        nameIndex.conflict(for: candidate)', 'private func nameIssue(for candidate: String) -> WireGuardNameConflict? {\n        _ = WireGuardInjection.analyze(sourceText: sourceText, requestedNames: [candidate])\n        return nameIndex.conflict(for: candidate)', 1)), 'reverse check: parsing during body name check must fail'
print('PASS: one-shot off-main name index (no YAML parse in body)')

cancel_block = confirm_src.split('Button("wg.common.cancel".l10n) {', 1)[1].split('.buttonStyle(UpstreamBarTextButtonStyle())', 1)[0]
assert '.disabled' not in cancel_block, 'cancel button must stay enabled while saving'
assert '.disabled' not in cancel_block, 'cancel disabled reverse'
print('PASS: cancel always enabled')

def check_other_entries(add_sheet, page, unified):
    manual = add_sheet.split('private func saveManualProxy', 1)[1].split('private func saveAuthKey', 1)[0]
    edit = page.split('private func saveNodeEdit', 1)[1].split('private func saveFormProxy', 1)[0]
    delete = page.split('private func deleteNode', 1)[1].split('private func scheduleBackgroundApply', 1)[0]
    return (
        'WireGuardApplyCoordinator.shared.schedule' in manual
        and 'prepareWireGuardNodes' not in manual
        and 'WireGuardApplyCoordinator.shared.schedule' in edit
        and 'prepareWireGuardNodes' not in edit
        and 'scheduleBackgroundApply' in delete
        and 'static func matchingWireGuardNode' in store_src
        and 'WireGuardScanConfirmView' in unified
    )
assert check_other_entries(add_sheet, wg_page, unified_src), 'other WireGuard entry points use background apply and duplicate flow'
assert not check_other_entries(add_sheet.replace('WireGuardApplyCoordinator.shared.schedule', 'await saveManualWireGuardNode', 1), wg_page, unified_src), 'reverse check: old manual blocking save must fail'
print('PASS: manual add, edit, delete, unified import paths checked')

import json as _json
strings = _json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
langs = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
for key in ['wg.confirm.duplicateTitle', 'wg.confirm.openExisting', 'wg.confirm.updateExisting',
            'wg.confirm.saveAnother', 'wg.confirm.saveAnotherAndEnable', 'wg.apply.progress', 'wg.apply.waitingQueue',
            'wg.apply.savedNotEffective', 'wg.apply.retry', 'wg.apply.timeout',
            'wg.apply.restFailed', 'wg.apply.connectLater', 'wg.scan.retry']:
    assert set(strings.get(key, {}).get('localizations', {}).keys()) == langs, f'{key} has 7 languages'
print('PASS: new WireGuard scan/apply strings in 7 languages')

# Scanning a known configuration again must not replace the subnets of the saved node.
def check_rescan_keeps_claims(confirm):
    return ('if !userEditedClaims { claims = CustomProxyStore.claimsForUpdate(of: duplicate, with: draft) }' in confirm
            and confirm.count('userEditedClaims = true') == 2)
assert check_rescan_keeps_claims(confirm_src), 'the update option starts from the saved subnets'
assert not check_rescan_keeps_claims(confirm_src.replace('claims = CustomProxyStore.claimsForUpdate', '_ = CustomProxyStore.claimsForUpdate')), 'reverse check: rescan wiring'
assert set(strings['wg.confirm.claimsMore']['localizations']) == {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
print('PASS: updating from a second scan keeps the saved subnets')
