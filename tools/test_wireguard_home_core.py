#!/usr/bin/env python3
"""Home NAS over WireGuard through the real core: which imported configs reach
192.168.77.10, before and after the user adds the home subnet, and which
endpoints work. Loopback only (sandboxed); every address, key and rule is made up.

--source PATH takes the Swift side from another source tree.
"""
from pathlib import Path
import argparse
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
import test_three_networks as t3
from wireguard_home import ROOT, block, compile_swift

NAS = '192.168.77.10'
FULL, TUNNEL, HOME = '0.0.0.0/0, ::/0', '10.8.0.0/24', '10.8.0.0/24, 192.168.77.0/24'
PROBE = {'target': NAS, 'ip': NAS, 'port': 80}
# What a subscription with a "local network goes direct" section looks like.
PROFILE_RULES = [
    'DOMAIN-SUFFIX,lan,DIRECT', 'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve', 'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
    'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve', 'DOMAIN-SUFFIX,video.test,PROXY', 'GEOIP,LAN,DIRECT', 'MATCH,PROXY',
]
ADDED_RULES = ['IP-CIDR,192.168.0.0/16,DIRECT']
MODES = [('only WG', False, 'direct'), ('WG + proxy', True, 'proxy'), ('rest through WG', False, 'wireguard')]
SANDBOX = '''(version 1)
(allow default)
(deny network-outbound)
(allow network-outbound (remote ip "localhost:*"))
(allow network-outbound (remote unix-socket))
'''


def case(name, allowed, proxy, rest, works, *, asked=None, probes=None, endpoint='127.0.0.1', **more):
    return dict(name=name, allowed=allowed, proxy=proxy, rest=rest, works=works, asked=asked,
                probes=probes or [PROBE], endpoint=endpoint, **more)


def cases():
    out = []
    # Table 1: AllowedIPs x mode. `works` = the NAS answers through WireGuard and
    # the system sends its address into the tunnel.
    for label, allowed in [('default route', FULL), ('tunnel only', TUNNEL), ('tunnel + home', HOME)]:
        for mode, proxy, rest in MODES:
            has_home = allowed == HOME
            out.append(case(f'{label} | {mode} | as imported', allowed, proxy, rest,
                            has_home or rest == 'wireguard', asked=not has_home))
            if not has_home:
                out.append(case(f'{label} | {mode} | home subnet added', allowed, proxy, rest, True, answer=True))
    # Table 2: one thing changed at a time.
    def wg(name, allowed, works, **more):
        out.append(case(name, allowed, True, 'proxy', works, **more))
    wg('two AllowedIPs lines, home first', '192.168.77.0/24, 10.8.0.0/24', True, split=True)
    wg('two AllowedIPs lines, home last', HOME, True, split=True)
    wg('LAN rule added in the app', HOME, True, added=ADDED_RULES)
    out.append(case('LAN rule added in the app, rest through WG', FULL, False, 'wireguard', True, added=ADDED_RULES))
    wg('two peers, home added to the first', TUNNEL, True, peer2='10.99.0.0/24', answer=True, peer=0)
    wg('two peers, home on the first', HOME, True, peer2='10.99.0.0/24')
    wg('two peers, second without AllowedIPs', HOME, True, peer2='')
    wg('wrong preshared key', HOME, False, psk=True)
    wg('endpoint IPv4 only', HOME, True, endpoint='home4.test')
    wg('endpoint IPv6 only, IPv6 off', HOME, False, endpoint='home6.test', listen='::1', probes=[PROBE, {'dns': 'home6.test'}])
    wg('endpoint IPv6 only, IPv6 on', HOME, True, endpoint='home6.test', listen='::1', ipv6=True)
    wg('home address changes', HOME, True, endpoint='homeflip.test',
       refresh=3, probes=[PROBE, {'flip': True}, {'sleepMs': 3500}, PROBE, {'sleepMs': 3500}, PROBE])
    return out


def build_core(upstream):
    work = t3.WORK / 'home-crate'
    (work / 'src').mkdir(parents=True, exist_ok=True)
    files = {
        'Cargo.toml': (t3.TEMPLATE / 'Cargo.toml.tmpl').read_text(encoding='utf-8').replace('__UPSTREAM_ROOT__', str(upstream)),
        'Cargo.lock': (t3.TEMPLATE / 'Cargo.lock').read_text(encoding='utf-8'),
        'src/main.rs': (ROOT / 'tools/wireguard_home_verify/src/main.rs').read_text(encoding='utf-8'),
    }
    for name, text in files.items():
        text = text.replace('"three-networks-verify"', '"wireguard-home-verify"') if name.startswith('Cargo') else text
        path = work / name
        if not path.exists() or path.read_text(encoding='utf-8') != text:
            path.write_text(text, encoding='utf-8')
    env = {**os.environ, 'CARGO_TARGET_DIR': str(t3.WORK / 'target'), 'CARGO_TERM_COLOR': 'never'}
    subprocess.run(['cargo', 'build', '--offline', '--locked', '--manifest-path', str(work / 'Cargo.toml'), '-j', '4'], check=True, env=env)
    return t3.WORK / 'target/debug/wireguard-home-verify'


def build_fixtures(source, work):
    tunnel = (source / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
    parts = [block(tunnel, name) for name in ('static func composePatch(', 'static func composeApplyParams(')]
    return compile_swift(source, work, ['WireGuardHomeCore.swift'], work / 'fixtures',
                         models=['StashCompat', 'YamlPatch', 'DnsPolicy'],
                         extra='\nenum Tunnel {\n' + '\n'.join(parts) + '\n}\n')


def conf(c, ports):
    lines = [f'AllowedIPs = {x}' for x in (c['allowed'].split(', ') if c.get('split') else [c['allowed']])]
    text = ['[Interface]', f'PrivateKey = {t3.WG_PRIVATE}', 'Address = 10.8.0.2/32', 'DNS = tcp://192.168.77.1', 'MTU = 1420',
            '[Peer]', f'PublicKey = {t3.WG_SERVER_PUBLIC}', *lines, f"Endpoint = {c['endpoint']}:{ports['wg']}", 'PersistentKeepalive = 25']
    if c.get('psk'):
        text.append(f'PresharedKey = {t3.WG_PRIVATE}')
    if 'peer2' in c:
        text += ['[Peer]', f'PublicKey = {t3.b64(t3.x25519(9))}', f"Endpoint = 127.0.0.1:{ports['closed']}"]
        text += [f"AllowedIPs = {c['peer2']}"] if c['peer2'] else []
    return '\n'.join(text) + '\n'


def prepare(c, folder):
    ports = t3.alloc_ports()
    home = folder / 'home'
    home.mkdir(parents=True)
    for file in (ROOT / 'ConcordiOS/Resources/Geo').iterdir():
        (home / file.name).symlink_to(file)
    dns = [f"127.0.0.1:{ports['dns']}"]
    profile = {
        'mixed-port': ports['mixed'], 'mode': 'rule', 'log-level': 'debug', 'ipv6': False,
        'dns': {'enable': True, 'default-nameserver': dns, 'proxy-server-nameserver': dns, 'nameserver': dns},
        'proxies': [{'name': 'good', 'type': 'socks5', 'server': '127.0.0.1', 'port': ports['socks']}],
        'proxy-groups': [{'name': 'PROXY', 'type': 'select', 'proxies': ['good']}],
        'rules': PROFILE_RULES,
    }
    (folder / 'profile.yaml').write_text(yaml_text(profile), encoding='utf-8')
    (folder / 'scenario.json').write_text(json.dumps({
        'name': c['name'], 'ports': ports, 'home': str(home), 'apply': str(folder / 'apply.json'),
        'wgListen': c.get('listen', '127.0.0.1'), 'probes': c['probes']}))
    job = {'conf': conf(c, ports), 'profile': str(folder / 'profile.yaml'), 'source': str(folder / 'source.yaml'),
           'apply': str(folder / 'apply.json'), 'proxy': c['proxy'], 'rest': c['rest'], 'ipv6': c.get('ipv6', False),
           'addedRules': c.get('added', []), 'answer': c.get('answer', False)}
    return {**job, 'peer': c['peer']} if 'peer' in c else job


def yaml_text(value, indent=0):
    """Block YAML with JSON scalars; the app's line-based reader expects blocks."""
    pad, out = ' ' * indent, []
    for key, item in value.items():
        if isinstance(item, dict):
            out.append(f'{pad}{key}:\n' + yaml_text(item, indent + 2))
        elif isinstance(item, list):
            rows = [json.dumps(x) if not isinstance(x, dict) else
                    '{' + ', '.join(f'{k}: {json.dumps(v)}' for k, v in x.items()) + '}' for x in item]
            out.append(f'{pad}{key}:\n' + ''.join(f'{pad}  - {row}\n' for row in rows))
        else:
            out.append(f'{pad}{key}: {json.dumps(item)}\n')
    return ''.join(out)


def shorten_refresh(path, seconds):
    """The app asks for a lookup every 60 s. The core first gets the old address
    from its DNS cache and the new one at the lookup after that, so the real wait
    is two intervals; the case runs with a shorter one. A tree that sets no
    interval is left as it is."""
    text = path.read_text(encoding='utf-8')
    path.write_text(text.replace('"refresh-server-ip-interval":60', f'"refresh-server-ip-interval":{seconds}'), encoding='utf-8')


def run(binary, folder):
    done = None
    try:
        done = subprocess.run(['sandbox-exec', '-f', str(folder.parent / 'loopback.sb'), str(binary), str(folder / 'scenario.json')],
                              capture_output=True, text=True, timeout=150)
        return json.loads(done.stdout.strip().splitlines()[-1])
    except (subprocess.TimeoutExpired, IndexError, ValueError) as error:
        # A core that dies prints nothing; its stderr says why (a port taken, a panic).
        said = f' exit {done.returncode}: {done.stderr[-600:]}' if done else ''
        return {'crash': repr(error)[:300] + said, 'probes': []}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--upstream')
    parser.add_argument('--source', type=Path, default=ROOT)
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()
    binary = build_core(t3.resolve_upstream(args.upstream))
    started = time.time()
    base = Path(tempfile.mkdtemp(prefix='wghome-', dir='/tmp'))
    try:
        fixtures = build_fixtures(args.source.resolve(), base / 'swift')
        (base / 'loopback.sb').write_text(SANDBOX)
        listed = cases()
        folders = [base / str(index) for index in range(len(listed))]
        (base / 'jobs.json').write_text(json.dumps([prepare(c, f) for c, f in zip(listed, folders)]))
        app = json.loads(subprocess.run([str(fixtures), str(base / 'jobs.json')], check=True, capture_output=True).stdout)
        for c, folder in zip(listed, folders):
            if 'refresh' in c:
                shorten_refresh(folder / 'apply.json', c['refresh'])
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
            results = list(pool.map(lambda folder: run(binary, folder), folders))
    finally:
        shutil.rmtree(base, ignore_errors=True)
    failures = 0
    for c, shown, result in zip(listed, app, results):
        answers = [p['r'].get('body') or p['r'].get('error', '') for p in result['probes'] if p['probe'] == NAS]
        reached = bool(answers) and answers[-1] == 'WG-OK'
        problems = []
        if 'crash' in result:
            problems.append(result['crash'])
        if (reached and shown['enters']) != c['works']:
            problems.append(f"NAS reachable should be {c['works']}")
        if c['asked'] is not None and shown['asked'] != c['asked']:
            problems.append(f"asks for the home subnet should be {c['asked']}")
        for probe in result['probes']:
            # What the page's "this endpoint only has IPv6" check relies on.
            if probe['probe'] == 'home6.test' and (probe['r'].get('rcode') != 0 or probe['r'].get('answers')):
                problems.append(f"IPv6-only name: {probe['r']}")
        failures += bool(problems)
        print(f"{'FAIL' if problems else 'ok  '} {c['name']}: tunnel={'yes' if shown['enters'] else 'no'}, "
              f"core={answers[-1] if answers else 'nothing'}{', refused: ' + result['apply'] if result.get('apply') else ''}"
              + (f"  <- {'; '.join(problems)}" if problems else ''))
    print(f"{'FAIL' if failures else 'PASS'}: {len(listed) - failures} of {len(listed)} WireGuard home cases ({time.time() - started:.0f} s)")
    raise SystemExit(1 if failures else 0)


if __name__ == '__main__':
    main()
