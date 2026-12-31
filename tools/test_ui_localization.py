#!/usr/bin/env python3
"""UI language checks for the main paths, on the real string tables.

* WireGuard errors come out in the picked language (compiled and run).
* Override pages report and apply only after an edit (compiled and run, with a
  reverse check that the old "always apply on leave" code fails).
* Every `.l10n(zh:)` key has Chinese and English text with the same arguments,
  and the Chinese text equals the fallback in the code.
* Every permission text in Info.plist has a Chinese and an English version.
* Navigation bar text buttons use the style that is not cut off on iOS 26.
"""
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'ConcordiOS'
CJK = re.compile('[\u3400-\u9fff]')
ARGUMENT = re.compile(r'%(?:\d+\$)?@')
strings = json.loads((APP / 'Localizable.xcstrings').read_text(encoding='utf-8'))['strings']


def text(table, key, language):
    return table[key]['localizations'][language]['stringUnit']['value']


used = 0
for path in sorted(APP.rglob('*.swift')):
    source = path.read_text(encoding='utf-8')
    for key, fallback in re.findall(r'"([^"\\\n]+)"\.l10n\(zh: "([^"\\\n]*)"', source):
        used += 1
        assert key in strings, f'{path.name}: {key} is missing from Localizable.xcstrings'
        chinese, english = text(strings, key, 'zh-Hans'), text(strings, key, 'en')
        assert chinese == fallback, f'{key}: the code says {fallback!r}, the table says {chinese!r}'
        assert not CJK.search(english), f'{key}: the English text contains Chinese'
        assert sorted(ARGUMENT.findall(chinese)) == sorted(ARGUMENT.findall(english)), f'{key}: arguments differ'
assert used > 150, f'only {used} l10n(zh:) uses found'
print(f'PASS: {used} l10n(zh:) uses have matching Chinese and English text')

info = plistlib.loads((APP / 'Info.plist').read_bytes())
purposes = [key for key in info if key.endswith('UsageDescription')]
table = json.loads((APP / 'InfoPlist.xcstrings').read_text(encoding='utf-8'))['strings']
for key in purposes:
    assert not CJK.search(info[key]) and not CJK.search(text(table, key, 'en')), f'{key}: English text contains Chinese'
    assert CJK.search(text(table, key, 'zh-Hans')), f'{key}: no Chinese text'
assert 'InfoPlist.xcstrings in Resources' in (ROOT / 'ConcordiOS.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
print(f'PASS: {len(purposes)} permission texts in Chinese and English')


def toolbar_items(source):
    for match in re.finditer(r'\bToolbarItem(?:Group)?\(', source):
        start = source.index('{', match.end())
        depth, end = 1, start + 1
        while depth:
            depth += (source[end] == '{') - (source[end] == '}')
            end += 1
        yield source[match.start():end]


checked = 0
for path in sorted((APP / 'Views').rglob('*.swift')):
    for item in toolbar_items(path.read_text(encoding='utf-8')):
        checked += 1
        assert 'UpstreamTintButtonStyle()' not in item, \
            f'{path.name}: use UpstreamBarTextButtonStyle for bar buttons:\n{item[:200]}'
print(f'PASS: {checked} toolbar items checked')


def compile_binary(directory, name, override_store):
    binary = directory / name
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', '-suppress-warnings',
                    *[str(APP / 'Models' / file) for file in (
                        'JSONValue.swift', 'YamlParser.swift', 'Localization.swift', 'NetworkRouting.swift',
                        'CustomProxyStore.swift', 'AppIdentity.swift', 'WireGuardInjection.swift')],
                    str(override_store), str(ROOT / 'tests/UILocalizationTests.swift'), '-o', str(binary)], check=True)
    return binary


with tempfile.TemporaryDirectory(prefix='wayknot-ui-localization-') as temporary:
    directory = Path(temporary)
    subprocess.run(['xcrun', 'xcstringstool', 'compile', str(APP / 'Localizable.xcstrings'),
                    '--output-directory', str(directory)], check=True)
    store = APP / 'Models/OverrideStore.swift'
    guard = 'guard hasUnappliedEdits else {'
    source = store.read_text(encoding='utf-8')
    assert guard in source
    mutated = directory / 'OverrideStore.swift'
    mutated.write_text(source.replace(guard, 'guard true else {'), encoding='utf-8')
    binary = compile_binary(directory, 'ui-localization-tests', store)
    old = compile_binary(directory, 'ui-localization-old', mutated)
    for language in ('en', 'zh-Hans'):
        subprocess.run([str(binary), '-ConcordiOS.appLanguage', language], check=True)
    subprocess.run([str(binary), 'override'], check=True)
    result = subprocess.run([str(old), 'override'], capture_output=True, text=True)
    assert result.returncode != 0 and 'no edit' in result.stdout, 'reverse check: always applying must fail'
    print('REVERSE OK: applying on every leave fails the override test')
