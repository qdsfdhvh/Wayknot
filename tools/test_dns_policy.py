#!/usr/bin/env python3
"""The DNS section the app hands to the core: Swift behavior tests, then read by the real core."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

import core_verify

ROOT = Path(__file__).resolve().parents[1]


MODELS = ['JSONValue', 'YamlParser', 'AppIdentity', 'YamlPatch', 'StashCompat', 'DnsPolicy']


def compile_swift(binary: Path, replaced: dict[str, Path] | None = None) -> None:
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        *[str((replaced or {}).get(name, ROOT / f'ConcordiOS/Models/{name}.swift')) for name in MODELS],
        str(ROOT / 'tests/DnsPolicyTests.swift'),
        '-o', str(binary),
    ], check=True)


# Known bugs put back one at a time; the behaviour tests must notice each.
MUTATIONS = [
    ('policy order lost', 'DnsPolicy',
     'if let ordered = value as? OrderedObject { return ordered.entries }', ''),
    ('added Tailscale name beats the user\'s wildcard', 'DnsPolicy',
     '.filter { !isCovered($0, by: known) }', '.filter { !known.contains($0) }'),
    ('bare IPv6 address with a proxy mark', 'DnsPolicy',
     'isIPv6 ? "udp://[\\(parts.address)]" : parts.address', 'parts.address'),
    ('system with a proxy mark', 'DnsPolicy', 'if parts.address == "system" { return server }', ''),
    ('server options dropped', 'DnsPolicy', '(options + ["DIRECT"])', '["DIRECT"]'),
]


def reverse_check(directory: Path, index: int) -> str:
    label, name, old, new = MUTATIONS[index]
    original = (ROOT / f'ConcordiOS/Models/{name}.swift').read_text(encoding='utf-8')
    assert old in original, f'missing mutation target for {label}'
    mutated = directory / f'Mutated{index}{name}.swift'
    mutated.write_text(original.replace(old, new, 1), encoding='utf-8')
    binary = directory / f'mutated-dns-tests-{index}'
    compile_swift(binary, {name: mutated})
    result = subprocess.run([str(binary)], capture_output=True, text=True)
    assert result.returncode != 0, f'reverse check failed for {label}'
    return f'REVERSE OK ({label}): mutated code failed behavior tests with exit {result.returncode}'


def main() -> None:
    with tempfile.TemporaryDirectory(prefix='concord-dns-tests-') as temporary:
        directory = Path(temporary)
        binary = directory / 'dns-tests'
        compile_swift(binary)
        fixtures = directory / 'fixtures.json'
        subprocess.run([str(binary), str(fixtures)], check=True)

        core_verify.verify(fixtures, 'dns-core-verify')

        with ThreadPoolExecutor(max_workers=3) as pool:
            for line in pool.map(lambda index: reverse_check(directory, index), range(len(MUTATIONS))):
                print(line)

    print('PASS: DNS policy Swift + core verification')


if __name__ == '__main__':
    main()
