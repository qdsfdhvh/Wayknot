#!/usr/bin/env python3
"""Compile the production hub state evaluator and run behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def extract(source: str) -> str:
    start = source.index('enum HomeObservedStatus:')
    end = source.index('// MARK: - NEVPNStatus bridge', start)
    return 'import Foundation\n' + source[start:end]


with tempfile.TemporaryDirectory(prefix='concord-home-state-') as temporary:
    directory = Path(temporary)
    home = (ROOT / 'ConcordiOS/Views/Networks/HomeNetworksView.swift').read_text(encoding='utf-8')
    source = extract(home)
    (directory / 'HomeState.swift').write_text(source, encoding='utf-8')
    binary = directory / 'home-state-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(directory / 'HomeState.swift'),
        str(ROOT / 'ConcordiOS/Models/TunnelTiming.swift'),
        str(ROOT / 'tests/HomeStateTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)
