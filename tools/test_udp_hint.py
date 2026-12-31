#!/usr/bin/env python3
"""When the Proxies page says that the network may not support UDP. Runs the production rule and ProxyStore methods."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import json
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RULE = (ROOT / 'ConcordiOS/Models/UdpTimeoutHint.swift').read_text(encoding='utf-8')
PROXY = (ROOT / 'ConcordiOS/Models/ProxyStore.swift').read_text(encoding='utf-8')
VIEW = (ROOT / 'ConcordiOS/Views/ProxiesView.swift').read_text(encoding='utf-8')


def block(signature: str) -> str:
    assert PROXY.count(signature) == 1, signature
    start = PROXY.index(signature)
    end = PROXY.index('{', start) + 1
    depth = 1
    while depth:
        depth += (PROXY[end] == '{') - (PROXY[end] == '}')
        end += 1
    return PROXY[start:end].replace('private ', '')


STORE = '''import Foundation
enum CombineReentrancy { static func withScope(_ name: String, _ work: () -> Void) { work() } }
struct ProxyNode { let name: String; let type: String; var latencyMs: Int32? = nil }
struct ProxyGroup {
    let name: String; let type: String; var nodes: [ProxyNode]
    var selectedNodeName: String? = nil; var testUrl = ""; var fixed: String? = nil
}
''' + '\n'.join(block(s) for s in ('struct LatencyKey: Hashable', 'private struct DelayTarget: Hashable')) + '''
final class Store {
    static let url = "http://test"
    var groups: [ProxyGroup] = []
    var latencies: [String: Int32] = [:]
    var latenciesByURL: [LatencyKey: Int32] = [:]
    var testingGroups: Set<String> = []
    var outdatedDelays: Set<LatencyKey> = []
    var networkChanges = 0
    func effectiveTestURL(for group: ProxyGroup) -> String { Self.url }
''' + '\n'.join(block(s) for s in (
    'func showsUdpHint(for name: String)', 'private static func latencyKey(', 'private func networkChanged()',
    'private func resolveDelayTarget(', 'private func recordLatency(', 'private func clearLatencies(',
    'private func latency(for target: DelayTarget)', 'private func applyLatencies()')) + '\n}\n'

# (mistake, source, old text, new text)
MUTATIONS = [
    ('one working UDP node is ignored', 'Rule', 'guard ms == -1 else { return false }', 'guard ms == -1 else { continue }'),
    ('one timeout is enough', 'Rule', 'timeouts >= 2', 'timeouts >= 1'),
    ('TCP is not looked at', 'Rule', ' && tcpWorks', ''),
    ('shown during a test', 'Store', '!testingGroups.contains(name), ', ''),
    ('a network change is ignored', 'Store', 'outdatedDelays = Set(latenciesByURL.keys)', ''),
    ('new results stay outdated', 'Store', 'outdatedDelays.remove(key)', '_ = key'),
]


def run(directory: Path, label: str, sources: dict) -> subprocess.CompletedProcess:
    work = directory / label
    work.mkdir()
    for name, text in sources.items():
        (work / f'{name}.swift').write_text(text, encoding='utf-8')
    built = subprocess.run(['swiftc', '-Onone', '-swift-version', '5', '-parse-as-library',
                            *[str(work / f'{name}.swift') for name in sources],
                            str(ROOT / 'tests/UdpTimeoutHintTests.swift'), '-o', str(work / 'test')], capture_output=True, text=True)
    assert built.returncode == 0, f'{label}: {built.stderr[-3000:]}'
    return subprocess.run([str(work / 'test')], capture_output=True, text=True, timeout=60)


SOURCES = {'Rule': RULE, 'Store': STORE}


def reverse(directory: Path, index: int) -> str:
    label, name, old, new = MUTATIONS[index]
    assert SOURCES[name].count(old) == 1, f'mutation target: {label}'
    result = run(directory, f'mutant{index}', {**SOURCES, name: SOURCES[name].replace(old, new)})
    failed = [line for line in result.stdout.splitlines() if line.startswith('FAIL')]
    assert result.returncode != 0 and failed, f'reverse check still passes: {label}'
    return f'REVERSE OK ({label}): {failed[0]}'


# A test that was running when the network changed proves nothing, and all three styles show the line.
assert 'if networkChanges != networkAtStart { outdatedDelays.formUnion(targets.map(Self.latencyKey)) }' in PROXY
assert 'networkMonitor.start { [weak self] in self?.networkChanged() }' in PROXY
assert VIEW.count('udpHint(for: group)\n') == 3
text = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']['proxies.udpHint']['localizations']
assert set(text) == {'en', 'es', 'fr', 'ja', 'ko', 'ru', 'zh-Hans'}
assert len({entry['stringUnit']['value'] for entry in text.values()}) == 7

with tempfile.TemporaryDirectory(prefix='wayknot-udp-') as temporary:
    with ThreadPoolExecutor(2) as pool:
        mutants = [pool.submit(reverse, Path(temporary), i) for i in range(len(MUTATIONS))]
        result = run(Path(temporary), 'real', SOURCES)
        print(result.stdout.strip())
        assert result.returncode == 0, result.stderr[-2000:]
        for mutant in mutants:
            print(mutant.result())
print('PASS: the UDP hint appears only with evidence, and goes away with it')
