#!/usr/bin/env python3
"""Compile the production WireGuard parser/store and run its Foundation behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

STUBS = '''import Foundation
final class ConfigStore {
    static let customProxiesFileName = "custom-proxies.json"
    static let rawProxiesFileName = "custom-proxies-raw.json"
    static let filterOverridesFileName = "filter-overrides.json"
    static func sharedFileURL(name: String) -> URL? { nil }
}
enum YAMLValue {
    static func proxyItemLines(for definition: JSONValue, indent: Int) -> [String] { [] }
}
enum WireGuardApplyResult: Equatable {
    case success(warnings: [String])
    case failure(String)
}
'''

with tempfile.TemporaryDirectory(prefix='concord-wireguard-tests-') as temporary:
    directory = Path(temporary)
    stubs = directory / 'Stubs.swift'
    stubs.write_text(STUBS, encoding='utf-8')
    binary = directory / 'wireguard-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/CustomProxyStore.swift'),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'tests/WireGuardImportTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

    # Item 8 reverse behavior check: restore the old strict padded standard
    # Base64 validator and verify the same behavior tests fail.
    proxy_source = (ROOT / 'ConcordiOS/Models/CustomProxyStore.swift').read_text(encoding='utf-8')
    old_is_valid = """    static func isValidKey(_ text: String) -> Bool {
        WireGuardInjection.normalizedKey(text) != nil
    }"""
    strict_is_valid = """    static func isValidKey(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = Data(base64Encoded: trimmed) else { return false }
        return data.count == 32
    }"""
    assert old_is_valid in proxy_source, 'missing item8 isValidKey mutation target'
    mutated = proxy_source.replace(old_is_valid, strict_is_valid, 1)
    mutated_file = directory / 'MutatedCustomProxyStore.swift'
    mutated_file.write_text(mutated, encoding='utf-8')
    mutated_binary = directory / 'mutated-wireguard-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(mutated_file),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'tests/WireGuardImportTests.swift'),
        '-o', str(mutated_binary),
    ], check=True)
    result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
    assert result.returncode != 0, 'reverse check failed for item 8 WireGuard key formats'
    print(f'REVERSE OK (item8 WireGuard key formats): mutated code failed behavior tests with exit {result.returncode}')


    # Item 3 reverse behavior check: old strict UTF-8 decoding (UTF-16 BOM
    # rejected as empty, invalid UTF-8 conflated with empty) must fail the
    # same behavior tests.
    utf16_branch = """        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            guard let decoded = String(data: data, encoding: .utf16) else { throw ImportError.notUTF8 }
            text = decoded"""
    assert utf16_branch in proxy_source, 'missing item3 UTF-16 decode mutation target'
    mutated_decode = proxy_source.replace(utf16_branch, """        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            throw ImportError.emptyFile""", 1)
    utf8_guard = "guard let decoded = String(data: data, encoding: .utf8) else { throw ImportError.notUTF8 }"
    assert utf8_guard in mutated_decode, 'missing item3 UTF-8 error mutation target'
    mutated_decode = mutated_decode.replace(utf8_guard, "guard let decoded = String(data: data, encoding: .utf8) else { throw ImportError.emptyFile }", 1)
    mutated_decode_file = directory / 'MutatedDecodeCustomProxyStore.swift'
    mutated_decode_file.write_text(mutated_decode, encoding='utf-8')
    mutated_decode_binary = directory / 'mutated-decode-wireguard-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(mutated_decode_file),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'tests/WireGuardImportTests.swift'),
        '-o', str(mutated_decode_binary),
    ], check=True)
    decode_result = subprocess.run([str(mutated_decode_binary)], capture_output=True, text=True)
    assert decode_result.returncode != 0, 'reverse check failed for item 3 .conf encoding decode'
    print(f'REVERSE OK (item3 .conf encoding decode): mutated code failed behavior tests with exit {decode_result.returncode}')

    # wayknot:// links and the download question: the alert was presented from a
    # background thread, which stops the app.
    gate = '@MainActor\nfinal class DownloadConfirmationGate {'
    assert proxy_source.count(gate) == 1, 'missing confirmation gate mutation target'
    mutated_gate_file = directory / 'MutatedGateCustomProxyStore.swift'
    mutated_gate_file.write_text(proxy_source.replace(gate, 'final class DownloadConfirmationGate {'), encoding='utf-8')
    mutated_gate_binary = directory / 'mutated-gate-wireguard-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library', '-suppress-warnings',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(mutated_gate_file),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'tests/WireGuardImportTests.swift'),
        '-o', str(mutated_gate_binary),
    ], check=True)
    gate_result = subprocess.run([str(mutated_gate_binary)], capture_output=True, text=True)
    assert gate_result.returncode != 0 and 'presented on the main thread' in gate_result.stderr, 'reverse check failed for the alert thread'
    print('REVERSE OK (alert thread): a gate off the main actor fails the behavior test')


# FlClash v1 backup: claims rides as an optional definition key, is in
# formKeys (else it would restore as a raw proxy), and old backups
# without it restore as nil so routing derives from AllowedIPs.
backup_src = (ROOT / 'ConcordiOS/Models/FlClashBackup.swift').read_text(encoding='utf-8')
assert 'if let claims = proxy.wgClaims { definition["claims"] = claims }' in backup_src
assert '"refresh-server-ip-interval", "claims",' in backup_src
assert 'wgClaims: proxyType == "wireguard" && row.definition["claims"] != nil ? FlClashJSON.stringList(row.definition["claims"]) : nil' in backup_src
ssid_src = (ROOT / 'ConcordiOS/Models/SsidDirectStore.swift').read_text(encoding='utf-8')
proxy_src = (ROOT / 'ConcordiOS/Models/CustomProxyStore.swift').read_text(encoding='utf-8')
assert 'NetworkStore.shared.effectiveCoreMode(desired: stored)' in ssid_src, 'SSID restore uses effective mode'
assert 'WireGuardInjection.analyze(sourceText: text, requestedNames: allNames)' in proxy_src, 'validation copy uses same injection analysis'
add_sheet_src = (ROOT / 'ConcordiOS/Views/Networks/AddNetworkSheet.swift').read_text(encoding='utf-8')
assert 'try LocalImportFile.read(at: url)' in add_sheet_src, 'AddNetworkSheet uses bounded reader'
assert 'Data(contentsOf: url)' not in add_sheet_src, 'AddNetworkSheet does not load whole file before size check'
assert 'add.file.tooLarge' in add_sheet_src, 'oversized file reports dedicated message'
import json
strings = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
langs = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
assert set(strings.get('add.file.tooLarge', {}).get('localizations', {}).keys()) == langs, 'add.file.tooLarge has 7 languages'
print('PASS: FlClash backup export/restore handles optional wireguard claims; SSID mode and validation-copy wiring; AddNetworkSheet 1 MB import limit')
