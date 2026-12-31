#!/usr/bin/env python3
"""The groups and nodes the app shows while the VPN is off, and what it writes into a profile,
for lists at column 0, lists in line with their key, and the other ways to write the same YAML.

With a FILE argument: only counts what the app reads from that profile, and times it."""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'ConcordiOS/Models'


def between(text: str, start: str, end: str) -> str:
    return text[text.index(start):text.index(end, text.index(start))]


profile = (MODELS / 'ProfileStore.swift').read_text(encoding='utf-8')
extend = (MODELS / 'ExtendConfigStore.swift').read_text(encoding='utf-8')
modules = (MODELS / 'MitmModuleStore.swift').read_text(encoding='utf-8')

STUBS = '''import Foundation
final class ConfigStore {
    static let appGroupID = "group.invalid"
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
struct Profile { let url: URL }
final class ProfileStore {
    func fileURL(for profile: Profile) -> URL? { profile.url }
''' + between(profile, '    func localNodeNames(for', '    // MARK: - Rule-set repair') + between(
    profile, '    private static func orphanProfileDisplayName(', '    // MARK: Persistence').replace('private ', '', 1) + '''}
enum ExtendConfigStore {
''' + between(extend, '    static let profileRulesBegin', '    // MARK: - Script mode') + '''}
final class MitmModuleStore {
''' + between(modules, '    private func scanRuleProviders(', '    private func yamlUnquote(').replace('private ', '', 1) + between(
    modules, '    private func yamlUnquote(', '\n    }\n') + '''
    }
}
'''

with tempfile.TemporaryDirectory(prefix='concord-local-groups-') as temporary:
    stubs = Path(temporary) / 'Stubs.swift'
    stubs.write_text(STUBS, encoding='utf-8')
    binary = Path(temporary) / 'local-groups-tests'
    subprocess.run([
        'swiftc', *(['-O'] if sys.argv[1:] else []), '-swift-version', '5', '-parse-as-library', '-suppress-warnings', str(stubs),
        *[str(MODELS / f'{name}.swift') for name in [
            'JSONValue', 'YamlParser', 'YamlPatch', 'StashCompat', 'Localization', 'NetworkRouting',
            'CustomProxyStore', 'AppIdentity', 'WireGuardInjection']],
        str(ROOT / 'tests/LocalProxyGroupsTests.swift'), '-o', str(binary),
    ], check=True)
    sys.exit(subprocess.run([str(binary), *sys.argv[1:2]]).returncode)
