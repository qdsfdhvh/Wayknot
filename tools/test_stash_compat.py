#!/usr/bin/env python3
"""Compile StashCompat + run its Swift behavior tests and upstream core verification."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

import core_verify

ROOT = Path(__file__).resolve().parents[1]


MODELS = ['JSONValue', 'YamlParser', 'AppIdentity', 'YamlPatch', 'StashCompat']


def compile_swift(binary: Path, replaced: dict[str, Path] | None = None) -> None:
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        *[str((replaced or {}).get(name, ROOT / f'ConcordiOS/Models/{name}.swift')) for name in MODELS],
        str(ROOT / 'tests/StashCompatTests.swift'),
        '-o', str(binary),
    ], check=True)


# Known bugs put back one at a time; the behaviour tests must notice each.
MUTATIONS = [
    ('standard field overwritten', 'StashCompat',
     'if isMissingOrEmpty(node["password"]), ', 'if '),
    ('dns follow-rules converted without proxy-server-nameserver', 'StashCompat',
     'guard hasNonEmptyProxyServerNameserver(dns) else {',
     'guard hasNonEmptyProxyServerNameserver(dns) || true else {'),
    ('invalid fingerprint written unchecked', 'StashCompat',
     'if let fingerprint = normalizedFingerprint(written?.value ?? source) {',
     'if let fingerprint = textValue(source) {'),
    ('field in an outside anchor skipped in silence', 'StashCompat',
     '|| tokens.contains(where: { containsASCII(helpers, $0) }) else', 'else'),
    ('result not read back', 'StashCompat',
     'if wrong?.isEmpty == true {', 'if true {'),
    ('apostrophe in plain text opens a quote', 'YamlParser',
     'index == 0 || " \\t[{,:".contains(chars[index - 1])', 'true'),
    ('BOM kept in front of the first key', 'YamlParser',
     'first.unicodeScalars.first == "\\u{FEFF}"', 'first.unicodeScalars.first == "\\u{FEFE}"'),
]


def reverse_check(directory: Path, index: int) -> str:
    label, name, old, new = MUTATIONS[index]
    original = (ROOT / f'ConcordiOS/Models/{name}.swift').read_text(encoding='utf-8')
    assert old in original, f'missing mutation target for {label}'
    mutated = directory / f'Mutated{index}{name}.swift'
    mutated.write_text(original.replace(old, new, 1), encoding='utf-8')
    binary = directory / f'mutated-stash-tests-{index}'
    compile_swift(binary, {name: mutated})
    result = subprocess.run([str(binary)], capture_output=True, text=True)
    assert result.returncode != 0, f'reverse check failed for {label}'
    return f'REVERSE OK ({label}): mutated code failed behavior tests with exit {result.returncode}'


def main() -> None:
    with tempfile.TemporaryDirectory(prefix='concord-stash-tests-') as temporary:
        directory = Path(temporary)
        binary = directory / 'stash-tests'
        compile_swift(binary)
        fixtures = directory / 'fixtures.json'
        subprocess.run([str(binary), str(fixtures)], check=True)

        core_verify.verify(fixtures, 'stash-core-verify')

        with ThreadPoolExecutor(max_workers=3) as pool:
            for line in pool.map(lambda index: reverse_check(directory, index), range(len(MUTATIONS))):
                print(line)

    print('PASS: Stash compatibility Swift + core verification')


if __name__ == '__main__':
    main()
