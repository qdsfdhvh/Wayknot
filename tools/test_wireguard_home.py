#!/usr/bin/env python3
"""Reaching the home network over WireGuard: the subnet question, system routes,
rules, repeated lines, several peers, old data and the wording of the page.

--source PATH runs the same cases against another source tree.
"""
from pathlib import Path
import argparse
import json
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from wireguard_home import ROOT, block, compile_swift

parser = argparse.ArgumentParser()
parser.add_argument('--source', type=Path, default=ROOT)
source = parser.parse_args().source.resolve()
failures = []


def check(ok, name):
    if not ok:
        failures.append(name)


with tempfile.TemporaryDirectory(prefix='wireguard-home-') as temporary:
    binary = compile_swift(source, Path(temporary), ['WireGuardHomeTests.swift'], Path(temporary) / 'tests')
    if subprocess.run([str(binary)]).returncode:
        failures.append('behaviour cases (above)')

read = lambda path: (source / path).read_text(encoding='utf-8')
page = read('ConcordiOS/Views/Networks/WireGuardPage.swift')
confirm = read('ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift')
networks = read('ConcordiOS/Views/Networks/NetworksView.swift')
store = read('ConcordiOS/Models/NetworkStore.swift')
tunnel = read('PacketTunnel/PacketTunnelProvider.swift')

# The app and the extension must compute the same exclusions, or the app would
# reconnect the VPN over a difference that never goes away.
check('rest: plannedRest()' in store, 'the app passes where the rest goes to the exclusions')
check('rest: routing.plan.effectiveRest' in tunnel, 'the extension passes where the rest goes to the exclusions')

# Wording: every key the pages use exists in the seven languages.
strings = json.loads(read('ConcordiOS/Localizable.xcstrings'))['strings']
languages = ['zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru']
used = set(re.findall(r'"(wg\.(?:home|peer)\.[A-Za-z.]+|wg\.page\.(?:statusOn|statusNote|needsIPv6)|wg\.warn\.peerUnused)"',
                      page + confirm + networks + read('ConcordiOS/Models/CustomProxyStore.swift')))
check(len(used) >= 12, f'the pages use the new wording ({len(used)} keys)')
for key in sorted(used):
    units = strings.get(key, {}).get('localizations', {})
    values = [units.get(lang, {}).get('stringUnit', {}).get('value', '') for lang in languages]
    check(all(values), f'{key}: seven languages')
    check(len({tuple(sorted(re.findall(r'%(?:\d\$)?[@d]', v))) for v in values}) == 1, f'{key}: same placeholders')

# The core does not report handshakes, so the page must not claim one.
status = block(networks, 'extension NetworkCardPhase') if 'extension NetworkCardPhase' in networks else networks
check('wg.page.statusOn' in status, 'WireGuard says "on", not "connected"')
check('wg.page.statusNote' in page, 'the page says the status is not a handshake')

check('if let problem = CustomProxyStore.rawWireGuardProblem(' in page, 'the page checks a raw node before saving it')

if failures:
    print('\n'.join(f'FAIL: {name}' for name in failures))
    raise SystemExit(1)
print(f'PASS: home subnet behaviour, wiring and {len(used)} strings in {len(languages)} languages')
