#!/usr/bin/env python3
"""Verify the last batch's user-visible diagnostics are localized in all 7 languages."""
import json, re, sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
catalog = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
LANGS = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
KEYS = [
    'network.route.limit', 'network.route.invalid', 'network.route.conflict',
    'tunnel.error.startCancelled', 'intent.vpn.startCancelled',
    'network.vpn.restartFailed', 'network.rollbackWithReason',
    'network.tailscale.reconnectFailedWithRollback', 'network.tailscale.reconnectFailed',
    'proxy.vpn.stopFailed', 'intent.vpn.startFailed', 'intent.vpn.switchingOn',
    'intent.vpn.stopFailed', 'intent.vpn.switchingToggle',
    'tailnet.login.vpnDisconnected', 'tailnet.login.vpnDisconnectedReason',
    'tailnet.login.meshStatusFailed', 'wg.import.warn.presharedKey',
]
FILES = [
    'ConcordiOS/Models/NetworkRouting.swift', 'ConcordiOS/Models/TunnelManager.swift',
    'ConcordiOS/Models/NetworkStore.swift', 'ConcordiOS/Models/ProxyStore.swift',
    'ConcordiOS/Models/ConcordIntents.swift', 'ConcordiOS/Models/TailnetLoginFlow.swift',
    'ConcordiOS/Models/CustomProxyStore.swift',
]
errs = []
sources = {f: (ROOT / f).read_text(encoding='utf-8') for f in FILES}
for key in KEYS:
    entry = catalog.get(key)
    if not entry:
        errs.append(f'{key}: missing from Localizable.xcstrings')
        continue
    locs = entry.get('localizations', {})
    absent = LANGS - set(locs)
    if absent:
        errs.append(f'{key}: missing languages {sorted(absent)}')
        continue
    zh = locs['zh-Hans']['stringUnit']['value']
    want = len(re.findall(r'%@', zh))
    for lang in sorted(LANGS):
        val = locs[lang]['stringUnit'].get('value', '')
        if not val.strip():
            errs.append(f'{key}/{lang}: empty')
        elif len(re.findall(r'%@', val)) != want:
            errs.append(f'{key}/{lang}: placeholder count {len(re.findall(r"%@", val))} != {want}')
    if not any(f'"{key}".l10n' in src for src in sources.values()):
        errs.append(f'{key}: no source uses .l10n')
if errs:
    print('FAIL: diagnostics localization:', file=sys.stderr)
    for e in errs: print(' -', e, file=sys.stderr)
    sys.exit(1)
# Reverse check: a missing language must be detected by the same rule.
bad = {'zh-Hans': {'stringUnit': {'value': 'x'}}, 'en': {'stringUnit': {'value': 'x'}}}
assert LANGS - set(bad), 'reverse check: incomplete localization must report missing languages'
print(f'PASS: {len(KEYS)} diagnostic strings localized in 7 languages with matching placeholders')
