#!/usr/bin/env python3
"""Compile production routing + WireGuard injection and run the route-fix tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory(prefix='concord-routefix-') as temporary:
    binary = Path(temporary) / 'routefix-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'tests/RouteFixTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

# Source-level integration checks for paths that live in full SwiftUI/model files
# (not independently compilable without the app target):
profile = (ROOT / 'ConcordiOS/Models/ProfileStore.swift').read_text(encoding='utf-8')
store = (ROOT / 'ConcordiOS/Models/NetworkStore.swift').read_text(encoding='utf-8')
form = (ROOT / 'ConcordiOS/Views/CustomProxiesView.swift').read_text(encoding='utf-8')
add_sheet = (ROOT / 'ConcordiOS/Views/Networks/AddNetworkSheet.swift').read_text(encoding='utf-8')
tunnel = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
assert 'func refreshWireGuardRoutes() {' in store and 'refreshWireGuardRoutes() -> Bool' not in store, 'refresh has no guessed return'
assert 'enableAfterSave: true' in (ROOT / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8'), 'confirm save schedules background apply with enable'
assert 'armManualWireGuardEnable' not in form and 'pendingManualWireGuardEnable' not in profile, 'temporary arm marker removed'
assert add_sheet.count('prepareWireGuardNodes()') == 0 and 'enableAfterSave: true' in add_sheet.split('private func saveManualProxy', 1)[1].split('private func saveAuthKey', 1)[0], 'manual AddNetworkSheet save schedules background apply with enable'
assert 'func reconcileRouteExclusions' in store and 'await enqueue' in store, 'reconcile is serialized'
assert 'isUserInitiatedStop' in store and 'reconnectForRouteExclusionsLocked' in store, 'auto reconnect checks user stop and is queue-locked'
assert 'route-exclusions.json' not in store or 'appliedRouteExclusionsFileName' in store, 'applied exclusions baseline used'
assert 'target.proxies.removeAll { $0.id == saved.id }' not in profile, 'apply failure keeps saved WG node'
assert 'activeWireGuardCIDRs' in tunnel and 'effectiveRouteExclusions' in tunnel, 'tunnel uses same exclusion helper'
assert 'capturesIPv6DefaultWhenDisabled' in tunnel, 'tunnel captures IPv6 for WG/TS rest'
assert 'startIfStopped: false' in store, 'network toggles do not start VPN while disconnected'
assert 'networks.goHomeToConnect' in (ROOT / 'ConcordiOS/Views/Networks/WireGuardPage.swift').read_text(encoding='utf-8'), 'home shortcut button exists'
import json
strings = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
langs = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
for key in ['wg.save.enabledConnectToApply', 'networks.goHomeToConnect']:
    assert set(strings.get(key, {}).get('localizations', {}).keys()) == langs, f'{key} has 7 languages'
print('PASS: source integration checks for explicit save-enable, serialized reconnect, applied baseline and UI wiring')
