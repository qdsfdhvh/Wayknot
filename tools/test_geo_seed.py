#!/usr/bin/env python3
"""Damaged Geo databases are replaced before the core sees them. Runs the production GeoSeed; no network."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCES = {name: (ROOT / path).read_text(encoding='utf-8') for name, path in {
    'Seed': 'ConcordiOS/Models/GeoSeed.swift', 'Timing': 'ConcordiOS/Models/TunnelTiming.swift',
    'Boot': 'PacketTunnel/TunnelBoot.swift'}.items()}

# (old bug put back, file, old text, new text)
MUTATIONS = [
    ('any file that exists is good enough', 'Seed',
     'GeoFileCheck.isUsable(home.appendingPathComponent(fileName))',
     'FileManager.default.fileExists(atPath: home.appendingPathComponent(fileName).path)'),
    ('the extension only looks in its own bundle', 'Seed',
     'return [bundle, bundle.deletingLastPathComponent().deletingLastPathComponent()]', 'return [bundle]'),
    ('GeoSite is not walked', 'Seed', 'isSite ? isGeoSite($0) : isMMDB($0)', 'isSite ? $0.first == 0x0A : isMMDB($0)'),
    ('the search tree is not compared with the file', 'Seed', 'nodes * bits / 4 + 16 <= UInt64(start)', 'nodes > 0'),
    ('the error only says timeout', 'Boot', 'guard !unusableGeo.isEmpty, (error as? TunnelBootError) != .cancelled else { return error }',
     'if true { return error }'),
    ('a Geo timeout keeps the stuck process', 'Boot', 'case .stepTimedOut?, .geoFilesUnusable(_, timedOut: true)?: return true',
     'case .stepTimedOut?: return true'),
]


def run(directory: Path, label: str, sources: dict) -> subprocess.CompletedProcess:
    work = directory / label
    work.mkdir()
    paths = []
    for name, text in sources.items():
        (work / f'{name}.swift').write_text(text, encoding='utf-8')
        paths.append(str(work / f'{name}.swift'))
    built = subprocess.run(['swiftc', '-Onone', '-swift-version', '5', '-parse-as-library', *paths,
                            str(ROOT / 'tests/GeoSeedTests.swift'), '-o', str(work / 'test')], capture_output=True, text=True)
    assert built.returncode == 0, f'{label}: {built.stderr[-3000:]}'
    return subprocess.run([str(work / 'test'), str(ROOT / 'ConcordiOS/Resources/Geo'), str(work)],
                          capture_output=True, text=True, timeout=120)


def reverse(directory: Path, index: int) -> str:
    label, name, old, new = MUTATIONS[index]
    assert SOURCES[name].count(old) == 1, f'mutation target: {label}'
    result = run(directory, f'mutant{index}', {**SOURCES, name: SOURCES[name].replace(old, new)})
    failed = [line for line in result.stdout.splitlines() if line.startswith('FAIL')]
    assert result.returncode != 0 and failed, f'reverse check still passes: {label}'
    return f'REVERSE OK ({label}): {failed[0]}'


provider = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
assert 'throw TunnelBootError.explain(error, unusableGeo: GeoSeed.unusableRequired(in: container))' in provider
prepare = provider[provider.index('func prepareFiles('):provider.index('func afterStart(')]
assert 0 < prepare.find('switch RestoreJournal.recover(') < prepare.index('GeoSeed.ensureGeoFiles('), 'an unfinished restore comes first'

with tempfile.TemporaryDirectory(prefix='wayknot-geo-') as temporary:
    with ThreadPoolExecutor(3) as pool:
        mutants = [pool.submit(reverse, Path(temporary), i) for i in range(len(MUTATIONS))]
        result = run(Path(temporary), 'real', SOURCES)
        print(result.stdout.strip())
        assert result.returncode == 0, result.stderr[-2000:]
        for mutant in mutants:
            print(mutant.result())
print('PASS: damaged Geo files are replaced, and a failure names them')
