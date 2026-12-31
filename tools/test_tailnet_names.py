#!/usr/bin/env python3
"""Short Tailscale device names: which search domain the VPN sets, and what the ping result says."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import json
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / 'PacketTunnel/TailnetSearchDomain.swift').read_text(encoding='utf-8')
PROVIDER = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
PAGE = (ROOT / 'ConcordiOS/Views/Networks/TailscalePage.swift').read_text(encoding='utf-8')
LANGUAGES = {'en', 'es', 'fr', 'ja', 'ko', 'ru', 'zh-Hans'}

# Bugs put in one at a time; the behaviour tests must notice each.
MUTATIONS = [
    ('no search domain at all, as before', 'return [suffix]', 'return nil'),
    ('set with Tailscale off', 'dnsHijack, isEnabled(mesh),', 'dnsHijack,'),
    ('set with DNS hijacking off', 'dnsHijack, isEnabled(mesh),', 'isEnabled(mesh),'),
    ('the core is not asked (logout, account, MagicDNS)',
     '(held ?? []).contains(where: { normalized($0) == suffix })', 'held != [""]'),
    ('logout keeps the record', '            return .clear\n        default:', '            return .keep\n        default:'),
    ('a stopped VPN forgets the suffix', 'default:\n            return .keep', 'default:\n            return .clear'),
    ('root dot kept', 'if name.hasSuffix(".") { name.removeLast() }', ''),
    ('capitals kept', '.lowercased()\n        if name', '\n        if name'),
    ('single label accepted', 'labels.count >= 2', 'labels.count >= 1'),
    ('bad characters accepted', 'labels.allSatisfy(isLabel)', 'true'),
    ('switching Tailscale off keeps the record', 'if mesh != nil, !TailnetSearchDomain.isEnabled(mesh) {', 'if false {'),
]


def run(directory: Path, name: str, source: str) -> subprocess.CompletedProcess:
    file = directory / f'{name}.swift'
    file.write_text(source, encoding='utf-8')
    binary = directory / name
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', '-module-name', 'TailnetNames',
                    str(file), str(ROOT / 'tests/TailnetNamesTests.swift'), '-o', str(binary)], check=True)
    return subprocess.run([str(binary)], capture_output=True, text=True)


def check_wiring(provider: str) -> None:
    block = provider[provider.index('if tun.dnsHijack {'):]
    block = block[:block.index('let staleFds')]
    assert 'dns.searchDomains = TailnetSearchDomainStore' in block, 'the tunnel sets no search domain'
    assert block.index('dns.searchDomains') < block.index('settings.dnsSettings = dns')
    assert not re.search(r'\.matchDomains\s*=', provider), 'matchDomains would limit the tunnel DNS to some domains'
    assert provider.count('self.setTunnelNetworkSettings(settings)') == 1, 'settings are applied once per connection'
    assert provider.count('noteTailnetSuffix(') == 3, 'the mesh snapshot and its events are both recorded'


def check_ping(page: str, strings: dict) -> None:
    ping = page[page.index('private func ping('):]
    ping = ping[:ping.index('// MARK:')]
    assert 'networks.tailscale.pingResult' in ping and 'networks.tailscale.pingServiceHint' in ping
    for key in ('networks.tailscale.pingResult', 'networks.tailscale.pingServiceHint'):
        texts = {lang: item['stringUnit']['value'] for lang, item in strings[key]['localizations'].items()}
        assert set(texts) == LANGUAGES, key
        for lang, text in texts.items():
            found = re.findall(r'%(?:\.1f|@)', text)
            assert found == (['%.1f', '%@', '%@'] if key.endswith('pingResult') else []), (key, lang)
            assert re.match(r'\w', text), f'{key} {lang}: says in words what the number means'


def must_fail(label: str, check, *arguments) -> None:
    try:
        check(*arguments)
    except (AssertionError, KeyError, ValueError):
        print(f'REVERSE OK ({label})')
        return
    raise AssertionError(f'reverse check failed: {label}')


def main() -> None:
    with tempfile.TemporaryDirectory(prefix='wayknot-names-') as temporary:
        directory = Path(temporary)
        good = run(directory, 'good', SOURCE)
        assert good.returncode == 0, good.stderr
        print(good.stdout.strip())

        def reverse(index: int) -> str:
            label, old, new = MUTATIONS[index]
            assert SOURCE.count(old) == 1, label
            result = run(directory, f'mutated{index}', SOURCE.replace(old, new))
            assert result.returncode == 1 and 'FAILED' in result.stderr, f'reverse check failed: {label}'
            return f'REVERSE OK ({label}): {result.stderr.strip()}'

        with ThreadPoolExecutor(max_workers=3) as pool:
            for line in pool.map(reverse, range(len(MUTATIONS))):
                print(line)

    strings = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
    check_wiring(PROVIDER)
    check_ping(PAGE, strings)
    must_fail('only DNS servers set', check_wiring,
              re.sub(r'            dns\.searchDomains = .*\n.*\n', '', PROVIDER))
    must_fail('split DNS', check_wiring, PROVIDER.replace(
        'settings.dnsSettings = dns\n', 'dns.matchDomains = dns.searchDomains\n settings.dnsSettings = dns\n'))
    must_fail('latency only', check_ping, PAGE.replace(' + "\\n" + "networks.tailscale.pingServiceHint".l10n', ''), strings)
    bare = json.loads(json.dumps(strings))
    bare['networks.tailscale.pingResult']['localizations']['en']['stringUnit']['value'] = '%.1f ms · %@ · %@'
    must_fail('a bare number', check_ping, PAGE, bare)
    print('PASS: tailnet names and ping result')


if __name__ == '__main__':
    main()
