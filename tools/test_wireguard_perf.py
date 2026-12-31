#!/usr/bin/env python3
"""Measure apply-time injection on a 5000-node / 50000-rule synthetic profile."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='concord-wg-perf-') as temporary:
    binary = Path(temporary) / 'wireguard-perf'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library', '-O',
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'ConcordiOS/Models/StashCompat.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlPatch.swift'),
        str(ROOT / 'tests/WireGuardInjectionPerf.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

# One-shot name snapshot on a realistic 48-node / 13-group / 650-rule profile.
view_source = (ROOT / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8')
pure = view_source[view_source.index('// MARK: - PURE WIREGUARD UI BEGIN') + len('// MARK: - PURE WIREGUARD UI BEGIN'):view_source.index('// MARK: - PURE WIREGUARD UI END')]
with tempfile.TemporaryDirectory(prefix='concord-wg-scan-perf-') as temporary:
    directory = Path(temporary)
    pure_file = directory / 'WireGuardUIPure.swift'
    pure_file.write_text('import Foundation\n' + pure, encoding='utf-8')
    binary = directory / 'wireguard-scan-perf'
    sources = [
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(pure_file),
        str(ROOT / 'tests/WireGuardScanPerf.swift'),
    ]
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', *sources, '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
    # Reverse check: reverting the one-shot analysis to drop existing names
    # must fail the same timing/behavior fixture.
    mutated = (ROOT / 'ConcordiOS/Models/WireGuardInjection.swift').read_text(encoding='utf-8')
    target = 'existingSubscriptionNames: Set(proxies.filter { !$0.isBaked && !$0.name.isEmpty }.map(\\.name)),'
    assert target in mutated, 'missing scan perf mutation target'
    mutated = mutated.replace(target, 'existingSubscriptionNames: [],', 1)
    mutated_file = directory / 'MutatedWireGuardInjection.swift'
    mutated_file.write_text(mutated, encoding='utf-8')
    mutated_sources = [sources[0], sources[1], sources[2], str(mutated_file), sources[4], sources[5]]
    mutated_binary = directory / 'mutated-wireguard-scan-perf'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', *mutated_sources, '-o', str(mutated_binary)], check=True)
    failed = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
    assert failed.returncode != 0, 'reverse check: old name snapshot must fail'
    print(f'REVERSE OK (large config one-shot name snapshot): mutated code failed with exit {failed.returncode}')
