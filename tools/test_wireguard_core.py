#!/usr/bin/env python3
"""Compile the real Swift injection patch generator and run its patches
through the upstream Rust compose + full validate_config path on macOS.

Usage: python3 tools/test_wireguard_core.py [--upstream PATH]
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / 'tools' / 'wireguard_core_verify'


def resolve_upstream(arg: str | None) -> Path:
    candidates = []
    if arg:
        candidates.append(Path(arg))
    if os.environ.get('UPSTREAM_DIR'):
        candidates.append(Path(os.environ['UPSTREAM_DIR']))
    candidates.extend([
        ROOT / 'upstream',
        ROOT.parent / 'upstream',
        ROOT.parents[1] / 'upstream',
    ])
    for path in candidates:
        if (path / 'crates' / 'engine' / 'Cargo.toml').is_file():
            return path.resolve()
    raise SystemExit('upstream checkout not found; pass --upstream PATH')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream')
    args = parser.parse_args()
    upstream = resolve_upstream(args.upstream)

    work = ROOT / 'build' / 'wg-core-verify'
    work.mkdir(parents=True, exist_ok=True)

    fixtures = work / 'fixtures.json'
    fixture_binary = work / 'wireguard-core-fixtures'
    swift_sources = [
        ROOT / 'ConcordiOS' / 'Models' / 'JSONValue.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'YamlParser.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'MinimalConfig.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'AppIdentity.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'WireGuardInjection.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'Localization.swift',
        ROOT / 'ConcordiOS' / 'Models' / 'NetworkRouting.swift',
        ROOT / 'tests' / 'WireGuardCoreFixtures.swift',
    ]
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        *[str(path) for path in swift_sources],
        '-o', str(fixture_binary),
    ], check=True)
    subprocess.run([str(fixture_binary), str(fixtures)], check=True)

    crate = work / 'crate'
    if crate.exists():
        shutil.rmtree(crate)
    (crate / 'src').mkdir(parents=True)
    template_manifest = (TEMPLATE / 'Cargo.toml.tmpl').read_text(encoding='utf-8')
    manifest = template_manifest.replace('__UPSTREAM_ROOT__', str(upstream).replace('\\', '/'))
    (crate / 'Cargo.toml').write_text(manifest, encoding='utf-8')
    shutil.copy2(TEMPLATE / 'src' / 'main.rs', crate / 'src' / 'main.rs')
    lock = TEMPLATE / 'Cargo.lock'
    if not lock.is_file():
        raise SystemExit(f'missing verifier lockfile: {lock}')
    shutil.copy2(lock, crate / 'Cargo.lock')

    env = os.environ.copy()
    env['CARGO_TARGET_DIR'] = str(ROOT / 'build' / 'wg-core-verify-target')
    env.setdefault('CARGO_TERM_COLOR', 'never')
    subprocess.run([
        'cargo', 'run', '--locked', '--manifest-path', str(crate / 'Cargo.toml'),
        '--', str(fixtures),
    ], check=True, env=env)


if __name__ == '__main__':
    main()
