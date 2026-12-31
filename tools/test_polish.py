#!/usr/bin/env python3
"""Regression checks for the simulator polish pass (VPN-off idle, wording,
localization, full-row hit areas, system error mapping, back-button label)."""
import json, re, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LANGS = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
errs = []

def check(cond, msg):
    if not cond:
        errs.append(msg)

def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')

def catalog():
    return json.loads(read('ConcordiOS/Localizable.xcstrings'))['strings']

# 1. VPN-off is an idle state, not a home-page error.
proxy = read('ConcordiOS/Models/ProxyStore.swift')
check('error.isTunnelNotRunning' in proxy and 'dismissError()' in proxy,
      'ProxyStore must ignore notRunning in background refresh and expose dismissError')
check('error.isTunnelNotRunning' in read('ConcordiOS/Models/DnsStore.swift') and
      'error.isTunnelNotRunning' in read('ConcordiOS/Models/ConnectionStore.swift') and
      'error.isTunnelNotRunning' in read('ConcordiOS/Models/LogStore.swift') and
      'error.isTunnelNotRunning' in read('ConcordiOS/Models/TrafficStore.swift'),
      'all background poll/refresh stores must ignore notRunning')
tm = read('ConcordiOS/Models/TunnelManager.swift')
check('var isTunnelNotRunning: Bool' in tm, 'TunnelManager must define isTunnelNotRunning helper')
dash = read('ConcordiOS/Views/DashboardView.swift')
check('proxyStore.dismissError()' in dash and 'Task.sleep(nanoseconds: 15_000_000_000)' in dash,
      'home error banner must be dismissible and auto-clear')
check('startError = message' in read('ConcordiOS/Models/ProxyStore.swift'),
      'real user-initiated start failures still set startError')

# 2. Old label 仪表盘 is gone from user-facing strings; ContentView mapping kept.
for rel in ['ConcordiOS/Models/TunnelManager.swift', 'ConcordiOS/Views/DnsQueriesView.swift',
            'ConcordiOS/Models/UnifiedImport.swift']:
    check('仪表盘' not in read(rel), f'{rel} still contains 仪表盘')
check('首页' in read('ConcordiOS/Models/UnifiedImport.swift') and '总开关' in read('ConcordiOS/Models/UnifiedImport.swift'),
      'UnifiedImport must say 首页 total switch')
check('"首页", "仪表盘"' in read('ConcordiOS/ContentView.swift'),
      'ContentView legacy tab-name mapping must stay untouched')
cat = catalog()
for k in ['dashboard.edit.editCards', 'dashboard.edit.orderHint', 'tab.dashboard']:
    locs = cat[k]['localizations']
    check(all(l in locs for l in LANGS), f'{k}: missing languages')
    zh = locs['zh-Hans']['stringUnit']['value']
    check('仪表盘' not in zh, f'{k}: zh still says 仪表盘')
    check('首页' in zh, f'{k}: zh should say 首页')

# 3. Localization: target scanner areas clean; new keys have 7 languages and placeholders.
scan = subprocess.run([sys.executable, str(ROOT / 'tools/scan_hardcoded_chinese.py'), '--json'],
                      capture_output=True, text=True, check=True)
scan_data = json.loads(scan.stdout)
check(scan_data['target_total'] == 0,
      f"target UI areas still have {scan_data['target_total']} hardcoded Chinese literals: {scan_data['target']}")

def used_keys(rel):
    return set(re.findall(r'"([A-Za-z0-9_.]+)"\.l10n', read(rel)))

new_rels = ['ConcordiOS/Views/DashboardView.swift', 'ConcordiOS/Views/DashboardSheets.swift',
            'ConcordiOS/Views/Networks/SettingsHubView.swift']
changed_existing = {'common.close', 'common.done', 'common.cancel', 'common.copy',
                    'common.copied', 'common.refresh', 'common.direct', 'common.none',
                    'activity.total', 'dashboard.traffic.download', 'dashboard.traffic.upload',
                    'dashboard.card.traffic', 'dashboard.card.memoryTitle', 'dashboard.card.services',
                    'dashboard.vpn.disabled', 'dashboard.card.groups', 'dashboard.traffic.proxy',
                    'dashboard.edit.editCards', 'dashboard.edit.orderHint'}
home_keys = set()
for rel in new_rels:
    home_keys |= used_keys(rel)
home_keys = {k for k in home_keys if k.startswith('home.') or k in changed_existing}
for k in sorted(home_keys):
    check(k in cat, f'{k}: missing from xcstrings')
    if k not in cat:
        continue
    locs = cat[k].get('localizations', {})
    check(LANGS <= set(locs), f'{k}: missing languages {sorted(LANGS - set(locs))}')
    zh = locs.get('zh-Hans', {}).get('stringUnit', {}).get('value', '')
    want = len(re.findall(r'%@', zh))
    for lang in LANGS:
        val = locs.get(lang, {}).get('stringUnit', {}).get('value', '')
        check(bool(val.strip()), f'{k}/{lang}: empty')
        check(len(re.findall(r'%@', val)) == want, f'{k}/{lang}: placeholder count mismatch')
        check(not re.search(r'[\u4e00-\u9fff]', val) or lang in ('zh-Hans', 'ja'),
              f'{k}/{lang}: still contains Chinese')
for key in ['dashboard.intranet.allowLan', 'dashboard.intranet.port', 'dashboard.vpn.disabled',
            'dashboard.stats.rules', 'dashboard.stats.recentNote', 'home.traffic.uptime',
            'home.traffic.summary', 'home.traffic.trend', 'home.profile.config']:
    check(key in cat and LANGS <= set(cat[key].get('localizations', {})), f'{key}: missing 7-language entry')
check('RelativeDateTimeFormatter' in read('ConcordiOS/Views/DesignSystem.swift') and
      'LocalizationManager.shared.locale' in read('ConcordiOS/Views/DesignSystem.swift'),
      'relative time must use system RelativeDateTimeFormatter with app locale')
check('DateComponentsFormatter' in read('ConcordiOS/Views/DashboardSheets.swift') and
      'LocalizationManager.shared.locale' in read('ConcordiOS/Views/DashboardSheets.swift'),
      'cumulative uptime must use system DateComponentsFormatter with app locale')
check('ConcordRelativeTime.string' in read('ConcordiOS/Views/SettingsView.swift'),
      'SettingsView relative update time must use shared system formatter')
check('小时' not in read('ConcordiOS/Views/DashboardSheets.swift').split('func formatCumulativeUptime', 1)[1].split('}', 1)[0],
      'formatCumulativeUptime still hardcodes Chinese units')

# 4. Full-row hit areas.
ov = read('ConcordiOS/Views/OverrideView.swift')
check(ov.count('.contentShape(Rectangle())') >= 3, 'override rows/options must have full-row contentShape')
sv = read('ConcordiOS/Views/SettingsView.swift')
picker = sv[sv.index('struct UpstreamPickerRow'):sv.index('// MARK: - Shared upstream atoms')]
check('.contentShape(Rectangle())' in picker, 'UpstreamPickerRow label must set full-row contentShape')

# 5. System start errors are translated, raw detail logged; common codes covered.
tl = read('ConcordiOS/Models/TunnelLifecycle.swift')
for token in ['configurationInvalid', 'configurationDisabled', 'connectionFailed',
              'configurationStale', 'configurationReadWriteFailed', 'configurationUnknown',
              'ipcUnavailable', 'configurationFailed', 'rawDescription']:
    check(token in tl, f'TunnelStartFailurePresentation missing {token}')
check(tm.count('failStart(') >= 4 and 'AppCore.recordRepairAttempt' in tm and 'NSLog' in tm,
      'start failure paths must map errors and log the raw error')
for key in ['tunnel.startError.configurationInvalid', 'tunnel.startError.configurationDisabled',
            'tunnel.startError.connectionFailed', 'tunnel.startError.configurationStale',
            'tunnel.startError.configurationReadWriteFailed', 'tunnel.startError.configurationUnknown',
            'tunnel.startError.ipcUnavailable', 'tunnel.startError.configurationFailed',
            'tunnel.startError.generic']:
    locs = cat.get(key, {}).get('localizations', {})
    check(LANGS <= set(locs), f'{key}: missing 7 languages')
# Compile the pure mapping and exercise it in Swift.
swift_test = r'''
import Foundation
@main struct Main {
  static func main() {
func lookup(_ key: String) -> String {
    let table: [String: String] = [
        "tunnel.startError.configurationInvalid": "invalid",
        "tunnel.startError.configurationDisabled": "disabled",
        "tunnel.startError.connectionFailed": "conn",
        "tunnel.startError.configurationStale": "stale",
        "tunnel.startError.configurationReadWriteFailed": "rw",
        "tunnel.startError.configurationUnknown": "unknown",
        "tunnel.startError.ipcUnavailable": "ipc",
        "tunnel.startError.configurationFailed": "config",
        "tunnel.startError.generic": "generic: %@",
    ]
    return table[key] ?? "MISSING:\(key)"
}
func err(_ domain: String, _ code: Int, _ desc: String) -> NSError {
    NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: desc])
}
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 1, "x")) == .configurationInvalid)
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 2, "x")) == .configurationDisabled)
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 3, "x")) == .connectionFailed)
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 4, "x")) == .configurationStale)
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 5, "x")) == .configurationReadWriteFailed)
precondition(TunnelStartFailurePresentation.kind(for: err("NEVPNErrorDomain", 6, "x")) == .configurationUnknown)
precondition(TunnelStartFailurePresentation.kind(for: err("NEConfigurationErrorDomain", 1, "x")) == .configurationFailed)
precondition(TunnelStartFailurePresentation.kind(for: err("NSPOSIXErrorDomain", 1, "IPC failed")) == .ipcUnavailable)
precondition(TunnelStartFailurePresentation.message(for: err("NEVPNErrorDomain", 2, "x"), localize: lookup) == "disabled")
let generic = TunnelStartFailurePresentation.message(for: err("OddDomain", 42, "boom"), localize: lookup)
precondition(generic == "generic: boom", generic)
precondition(TunnelStartFailurePresentation.rawDescription(for: err("NEVPNErrorDomain", 3, "boom")).contains("NEVPNErrorDomain:3"))
print("PASS: tunnel start failure mapping")
  }
}
'''
with tempfile.TemporaryDirectory() as d:
    src = Path(d) / 'Test.swift'
    src.write_text(tl + '\n' + swift_test, encoding='utf-8')
    r = subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(src), '-o', str(Path(d) / 't')],
                       capture_output=True, text=True)
    if r.returncode == 0:
        r = subprocess.run([str(Path(d) / 't')], capture_output=True, text=True)
    check(r.returncode == 0, f'tunnel start mapping swift test failed: {r.stderr or r.stdout}')

# 6. Custom back button has accessibility label.
ds = read('ConcordiOS/Views/DesignSystem.swift')
back = ds[ds.index('struct UpstreamBackButton'):ds.index('// MARK: - MotionDuration')]
check('.accessibilityLabel("common.back".l10n)' in back, 'UpstreamBackButton must have localized accessibility label')
check(LANGS <= set(cat.get('common.back', {}).get('localizations', {})), 'common.back missing 7 languages')

if errs:
    print('FAIL: polish checks:', file=sys.stderr)
    for e in errs:
        print(' -', e, file=sys.stderr)
    sys.exit(1)
print(f"PASS: polish checks; scanner total={scan_data['total']} files={len(scan_data['by_file'])} "
      f"target=0; used home keys={len(home_keys)} all 7 languages")
