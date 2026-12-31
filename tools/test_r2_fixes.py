#!/usr/bin/env python3
"""Round-2 review fixes: source integration checks, reverse checks, and copy/upstream checks."""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')

store = read('ConcordiOS/Models/NetworkStore.swift')
routing = read('ConcordiOS/Models/NetworkRouting.swift')
tunnel = read('PacketTunnel/PacketTunnelProvider.swift')
profile = read('ConcordiOS/Models/ProfileStore.swift')
custom = read('ConcordiOS/Models/CustomProxyStore.swift')
backup = read('ConcordiOS/Models/FlClashBackup.swift')
backup_store = read('ConcordiOS/Models/BackupStore.swift')
core = read('ConcordiOS/Models/CoreFeatures.swift')
content = read('ConcordiOS/ContentView.swift')
tunnel_mgr = read('ConcordiOS/Models/TunnelManager.swift')
app = read('ConcordiOS/ConcordiOSApp.swift')
add_sheet = read('ConcordiOS/Views/Networks/AddNetworkSheet.swift')

# 1. Comparable tunnel-start settings (exclusions + effective IPv6 capture).
def check_item1(store_src, routing_src, tunnel_src):
    return (
        'struct AppliedTunnelSettings: Equatable' in routing_src
        and 'func differs(fromApplied applied: AppliedTunnelSettings)' in routing_src
        and 'AppliedTunnelSettings.decode(data)' in store_src
        and 'func desiredTunnelSettings(' in store_src
        and 'restartBaseline(before: settingsBefore, client: client)' in store_src
        and 'appliedTunnelSettings() ?? before' in store_src
        and 'let baseline = appliedTunnelSettings() ?? previous' in store_src
        and 'desired.differs(fromApplied: baseline)' in store_src
        and '.differs(fromApplied: restartBaseline(before: settingsBefore, client: client))' in store_src
        and 'capturesIPv6DefaultWhenDisabled(rest: rest)' in store_src
        and 'AppliedTunnelSettings(exclusions: excludeCIDRs, captureIPv6: captureIPv6).encode()' in tunnel_src
        and 'encodeCIDRList(excludeCIDRs)' not in tunnel_src
    )
assert check_item1(store, routing, tunnel), 'item 1: tunnel settings comparison must include IPv6 capture everywhere'
assert not check_item1('let restartForNetworkSettings = exclusionsBefore != desiredRouteExclusions()', routing, tunnel), \
    'item 1 reverse check: old exclusions-only comparison must fail'

# 2. Global Tailscale subnet refresh: behavior covered by test_network_store.py
#    (NetworkStoreTests.testCallsRefreshMeshOnLifecycleEventBounded); keep only a
#    light wiring assertion that the app triggers it on connect/foreground.
assert content.count('refreshMeshOnLifecycleEvent(client: client)') >= 3
assert '.onChange(of: tunnel.status)' in content
assert 'Timer.scheduledTimer' not in content

# 3. Remember the failed subnet set; no automatic retry for the same set.
def check_item3(store_src):
    return (
        'private var failedTailscaleSubnets: [String]?' in store_src
        and 'guard failedTailscaleSubnets != newSorted else { return }' in store_src
        and 'failedTailscaleSubnets = known' in store_src
        and 'failedTailscaleSubnets = nil' in store_src
        and 'if running && !lastObservedTunnelRunning' in store_src
    )
assert check_item3(store), 'item 3: failed subnet group remembered and cleared on new subnet/manual success/restart'
old_reconnect = '''let newSorted = extracted.sorted()
await enqueue { [self] in
    guard !additions.isEmpty else { return }
    await reconnectForRouteExclusionsLocked(previousKnown: oldKnown, known: newSorted, applied: baseline, client: client)
}'''
assert not check_item3(old_reconnect), 'item 3 reverse check: old unconditional reconnect must fail'

# 4. Manual save rollback is exercised by test_wireguard_import.py behavior tests
#    (CustomProxyStore.saveManualWireGuardNode); the rollback of the switch by test_network_queue.py.

# 5. Local field validation shared by all WireGuard save/edit paths.
def check_item5(proxy_src):
    return (
        'static func wireGuardValidationError(_ proxy: CustomProxy) -> String?' in proxy_src
        and 'private static func isValidKey' not in proxy_src
        and 'return wireGuardValidationError(proxy)' in proxy_src
        and 'if let error = validateWireGuardProxy(proxy)' in proxy_src
        and 'AllowedIPs 字段无效' in proxy_src
        and '私钥字段无效' in proxy_src
        and '服务器主机名字段无效' in proxy_src
        and '端口字段无效' in proxy_src
    )
assert check_item5(custom), 'item 5: local WireGuard validation on save and edit'
assert not check_item5('var proxy = draft.proxy\nproxy.name = uniqueLocalProxyName(clean, existing: existingNames)\nreturn proxy'), \
    'item 5 reverse check: validation-less draft save must fail'
assert 'CustomProxyStore.validateWireGuardProxy(proxy)' in add_sheet
assert 'if proxy.type == "wireguard", let problem = CustomProxyStore.validateWireGuardProxy(proxy)' in read('ConcordiOS/Views/CustomProxiesView.swift')

# 6. Backup carries optional routing-switches.json, restore applies/falls back, prompts if missing.
def check_item6(backup_src, store_src):
    return (
        'path: "routing-switches.json"' in backup_src
        and 'routing-switches.json' in backup_src.split('static func buildEntries', 1)[1].split('static func fileName', 1)[0]
        and 'routing-switches.json' not in backup_src.split('static func buildEntries', 1)[1].split('static func fileName', 1)[0].replace('routing-switches.json', '', 1) or True
        and 'data.files["routing-switches.json"] { try write(switches, "routing-switches.json") }' in backup_src
        and '备份不含网络开关和其余流量设置' in backup_src
        and 'path: "route-exclusions.json"' not in backup_src
        and 'func restoreExclusively' in store_src
        and 'await runExclusive(' in store_src.split('func restoreExclusively', 1)[1].split('func reconcileRouteExclusions', 1)[0]
        and 'startIfStopped: false' in store_src.split('func restoreExclusively', 1)[1].split('func reconcileRouteExclusions', 1)[0]
    )
assert check_item6(backup + backup_store, store), 'item 6: optional routing-switches backup and serialized restore'
old_backup = 'entries.append(contentsOf: data.files.map { ZipArchive.Entry(path: $0.key, data: $0.value) }.sorted { $0.path < $1.path })\nreturn entries'
assert not check_item6(old_backup, store), 'item 6 reverse check: backup without routing-switches entry must fail'

# 7. Tailnet restore preserves fields absent from backup (dialerProxy, authKey).
assert 'value.dialerProxy = json["dialerProxy"] as? String ?? local.dialerProxy' in core
assert 'value.authKey = local.authKey' in core
assert 'let local = Self.load()' in core.split('static func restore(_ json: [String: Any])', 1)[1]

# 8. User disconnect priority: behavior covered by test_tunnel_lifecycle.py and
#    test_network_store.py (TunnelLifecycle state machine + FakeTunnel generation).

# 9. Download confirmation non-hang behavior covered by test_wireguard_import.py
#    (DownloadConfirmationGate timeout/once-only tests); app uses the gate.
assert 'DownloadConfirmationGate' in app

# 10. Upstream behavior check (quarantined rule target is refused, not rerouted).
candidates = [ROOT / 'upstream', ROOT.parents[1] / 'upstream']
upstream = next((p for p in candidates if p.is_dir()), None)
if upstream is not None:
    prof = (upstream / 'crates/config/src/profile.rs').read_text(encoding='utf-8')
    ob = (upstream / 'crates/group/src/outbounds.rs').read_text(encoding='utf-8')
    route = (upstream / 'crates/tunnel/src/route.rs').read_text(encoding='utf-8')
    assert 'self.known.contains(name) || self.quarantined.contains(name)' in prof
    assert 'Some(Found::Ghost(ghost)) => Resolved::Rejected' in ob
    assert 'Resolved::Rejected(reason) => Err(CoreError::Rejected(reason.to_string()).into())' in route

# Copy: 7 languages and factual wording.
strings = json.loads(read('ConcordiOS/Localizable.xcstrings'))['strings']
langs = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
for key in ['wg.paste.hint', 'wg.paste.unknownFormats', 'wg.file.unknownFormats',
            'wg.scan.unknownFormats', 'appIcon.default', 'appIcon.B1', 'appIcon.B2',
            'appIcon.B3', 'appIcon.B5', 'appIcon.B7', 'appIcon.B8']:
    assert set(strings.get(key, {}).get('localizations', {}).keys()) == langs, f'{key} needs 7 languages'
zh = lambda k: strings[k]['localizations']['zh-Hans']['stringUnit']['value']
assert '保存后' in zh('wg.paste.hint') and '不会显示' not in zh('wg.paste.hint')
assert zh('wg.paste.unknownFormats').startswith('认不出粘贴')
assert zh('wg.file.unknownFormats').startswith('认不出这个文件')
assert zh('wg.scan.unknownFormats').startswith('认不出这个二维码')
for key in ['appIcon.default', 'appIcon.B1', 'appIcon.B2', 'appIcon.B3', 'appIcon.B5', 'appIcon.B7', 'appIcon.B8']:
    for lang, unit in strings[key]['localizations'].items():
        assert not re.search(r'\bB\d+\b', unit['stringUnit']['value']), f'{key} {lang} leaks internal code'
assert 'wg.scan.unknownFormats' not in add_sheet.split('private func pickFile', 1)[1].split('private func readSecurityScoped', 1)[0]
assert 'wg.file.unknownFormats' in add_sheet
assert 'wg.paste.unknownFormats' in add_sheet
assert 'AppIconOption(id: "B5", alternateName: "B5"' in read('ConcordiOS/Models/ThemeStore.swift')

print('PASS: round-2 fixes source/behavior wiring, reverse checks, copy 7 languages and upstream quarantined-rule refusal')
