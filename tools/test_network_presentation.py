#!/usr/bin/env python3
"""Compile the pure network presentation rules and run the table tests."""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def pure_block():
    source = (ROOT / 'ConcordiOS/Views/Networks/NetworksView.swift').read_text(encoding='utf-8')
    begin = source.index('// MARK: - PURE NETWORK PRESENTATION BEGIN')
    end = source.index('// MARK: - PURE NETWORK PRESENTATION END')
    return source[begin:end]


with tempfile.TemporaryDirectory(prefix='concord-network-presentation-') as temporary:
    directory = Path(temporary)
    pure = directory / 'NetworkPresentation.swift'
    pure.write_text('import Foundation\n' + pure_block(), encoding='utf-8')
    binary = directory / 'network-presentation-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(pure),
        str(ROOT / 'tests/NetworkPresentationTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

# Every status key must exist in every language supported by Localizable.xcstrings.
catalog = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
keys = [
    'networks.proxy.notConfigured', 'networks.tailscale.notLoggedIn',
    'networks.tailscale.state.needslogin', 'networks.status.disabled',
    'networks.status.vpnOff', 'networks.status.connecting',
    'networks.tailscale.state.running', 'networks.proxy.status.rule',
    'networks.proxy.status.global', 'networks.proxy.status.direct',
    'networks.status.connected', 'networks.proxy.status.standby',
    'networks.status.enabling', 'networks.status.disabling',
    'networks.status.failed', 'wg.page.statusOn',
]
languages = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
missing = []
for key in keys:
    entry = catalog.get(key)
    if not entry:
        missing.append(key)
        continue
    absent = languages - set(entry.get('localizations', {}))
    if absent:
        missing.append(f"{key} ({','.join(sorted(absent))})")
if missing:
    print('FAIL: missing localization: ' + ', '.join(missing), file=sys.stderr)
    sys.exit(1)
print(f"PASS: network presentation keys translated in {len(languages)} languages ({len(keys)} keys)")
