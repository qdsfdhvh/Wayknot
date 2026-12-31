#!/usr/bin/env python3
"""DNS from a FlClash backup follows its overrideDns switch, with the app's real restore code."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'ConcordiOS/Models'


def block(text: str, signature: str) -> str:
    start = text.index(signature)
    end, depth = text.index('{', start) + 1, 1
    while depth:
        depth += {'{': 1, '}': -1}.get(text[end], 0)
        end += 1
    return text[start:end]


backup = (MODELS / 'FlClashBackup.swift').read_text(encoding='utf-8')
settings = (MODELS / 'SettingsStore.swift').read_text(encoding='utf-8')
fields = [line.replace('@Published ', '') for line in re.findall(r'^    @Published var dns\w+: .*= .*$', settings, re.M)]
assert len(fields) > 25
stubs = '''import Foundation
final class SettingsStore {
    var appendSystemDns = false
    var dnsSourcePreference = "auto"
''' + '\n'.join(fields) + '\n' + block(settings, 'func buildDnsDictionary()') + '\n' + block(
    settings, 'static func isValidIPv4CIDR(') + '''
}
enum ConnectionStore { static func systemDnsServers() -> [String]? { ["192.0.2.99:53"] } }
'''


def program(source: str) -> str:
    return (stubs + block(source, 'enum FlClashJSON {') + '\nenum FlClashConfigApply {\n' + '\n'.join(
        block(source, f'private static {name}').replace('private ', '', 1)
        for name in ['func restoreDns(', 'var untouchedDns', 'func applyDns(']) + '\n}\n' + TEST)


TEST = r'''
func check(_ ok: Bool, _ message: String) { if !ok { print("FAIL: \(message)"); exit(1) } }
let profile = "dns:\n  nameserver: [192.0.2.53]\n"
let backupDns: [String: Any] = ["enable": true, "nameserver": ["192.0.2.1", "192.0.2.2"], "ipv6": true,
                                "nameserver-policy": ["a.test": "192.0.2.3"]]
/// Restores over an app whose DNS was changed before, and returns what the core gets.
func restore(_ top: [String: Any], patch extra: [String: Any] = [:]) -> (source: String, servers: [String], settings: SettingsStore) {
    let settings = SettingsStore()
    settings.dnsNameserver = "192.0.2.77"
    settings.dnsFallback = ["192.0.2.78"]
    settings.appendSystemDns = true
    let patch = ["dns": backupDns].merging(extra) { $1 }
    FlClashConfigApply.restoreDns(top.merging(["patchClashConfig": patch]) { $1 }, patch: patch, settings: settings)
    let result = DnsPolicy.effective(profileText: profile, appDns: settings.buildDnsDictionary(),
                                     preference: settings.dnsSourcePreference, moduleNetwork: nil, overrides: nil,
                                     listen: "", cacheMaxSize: nil)
    return (result.source, result.dns["nameserver"] as? [String] ?? [], settings)
}
let off = restore(["overrideDns": false])
check(off.source == "profile" && off.servers == ["192.0.2.53"], "off: the profile's own DNS: \(off)")
off.settings.appendSystemDns = false
check(!DnsPolicy.appDnsCustomized(off.settings.buildDnsDictionary()), "off: as if the app's DNS was never changed")
check(off.settings.dnsFallback.isEmpty && off.settings.dnsNameserverPolicy.isEmpty, "off: nothing left over")
let on = restore(["overrideDns": true])
check(on.source == "app" && Array(on.servers.prefix(2)) == ["192.0.2.1", "192.0.2.2"], "on: the backup's DNS: \(on)")
check(on.settings.dnsNameserverPolicy == ["a.test": "192.0.2.3"] && on.settings.dnsFallback.isEmpty, "on: only the backup's")
let onUnchanged = SettingsStore()
FlClashConfigApply.restoreDns(["overrideDns": true], patch: ["dns": DnsPolicy.defaultAppDns], settings: onUnchanged)
check(onUnchanged.dnsSourcePreference == "app", "on: also when its DNS looks like the default")
let newer = restore([:], patch: ["dns-override-keys": [String]()])
check(newer.source == "profile", "newer FlClash without overridden keys: off")
let own = restore([:], patch: ["dns-override-keys": [String](), "tun": ["device": "Wayknot"]])
check(own.source == "app" && own.servers.first == "192.0.2.1", "an older backup of this app keeps its DNS: \(own)")
print("PASS: backup DNS follows overrideDns")
'''


def run(directory: Path, name: str, source: str) -> subprocess.CompletedProcess:
    folder = directory / name
    folder.mkdir()
    main = folder / 'main.swift'
    main.write_text(program(source), encoding='utf-8')
    binary = folder / 'tests'
    subprocess.run(['swiftc', '-swift-version', '5', str(main),
                    *[str(MODELS / f'{model}.swift') for model in
                      ['JSONValue', 'YamlParser', 'AppIdentity', 'YamlPatch', 'StashCompat', 'DnsPolicy']],
                    '-o', str(binary)], check=True)
    return subprocess.run([str(binary)], capture_output=True, text=True)


with tempfile.TemporaryDirectory(prefix='backup-dns-') as temporary:
    result = run(Path(temporary), 'real', backup)
    assert result.returncode == 0, result.stdout + result.stderr
    print(result.stdout.strip())
    old = 'var override = FlClashJSON.bool(config["overrideDns"])'
    assert old in backup
    result = run(Path(temporary), 'mutated', backup.replace(old, 'var override: Bool? = nil'))
    assert result.returncode != 0, 'reverse check: ignoring overrideDns must fail'
    print('REVERSE OK (overrideDns ignored):', result.stdout.strip()[:120])
assert 'restoreDns(config, patch: patch, settings: settings)' in backup
assert '"overrideDns": overridesDns' in backup
