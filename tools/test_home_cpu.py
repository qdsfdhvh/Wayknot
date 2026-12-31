#!/usr/bin/env python3
"""Home page idle cost: the root never subscribes to per-second stores, and the rail never redraws per frame."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
read = lambda rel: (ROOT / rel).read_text(encoding='utf-8')
app, content = read('ConcordiOS/ConcordiOSApp.swift'), read('ConcordiOS/ContentView.swift')
home = read('ConcordiOS/Views/Networks/HomeNetworksView.swift')
PER_SECOND = ('ConnectionStore', 'DnsStore', 'LogStore', 'EventStore')


def section(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a + len(start))]


def broken(app_src, content_src, home_src):
    bad = []
    root_view = section(content_src, 'struct ContentView: View {', 'var body')
    app_root = section(app_src, 'struct ConcordiOSApp: App {', 'init()')
    for store in PER_SECOND + ('TrafficStore', 'ProxyStore'):
        for wrapper in ('@StateObject', '@ObservedObject'):
            if any(line.strip().startswith(wrapper) and line.rstrip().endswith(': ' + store) for line in app_root.splitlines()):
                bad.append(f'App subscribes to {store}')
    for store in PER_SECOND:
        if any(line.strip().startswith('@EnvironmentObject') and line.rstrip().endswith(': ' + store) for line in root_view.splitlines()):
            bad.append(f'ContentView subscribes to {store}')
    if '.environment(\\.quietStores, quietStores)' not in app_src:
        bad.append('quietStores is not injected')
    rail = section(home_src, 'struct HomeRailLayer: View {', '// MARK: - Small leaves')
    if 'TimelineView' in rail or 'Canvas' in rail:
        bad.append('the rail redraws per frame')
    for need in ('NSProcessInfoPowerStateDidChange', 'reduceMotion: reduceMotion', 'visible: isActive', 'NetworkRateStore.shared.$rates'):
        if need not in rail:
            bad.append(f'the rail ignores {need}')
    return bad


assert broken(app, content, home) == [], broken(app, content, home)
for label, args in {
    'app': (app.replace('@State private var dnsStore: DnsStore', '@StateObject private var dnsStore: DnsStore'), content, home),
    'content': (app, content.replace('    private var dnsStore: DnsStore { quietStores!.dns }', '    @EnvironmentObject private var dnsStore: DnsStore'), home),
    'rail': (app, content, home.replace('HomeRailShapes(items:', 'TimelineView(items:', 1)),
    'power': (app, content, home.replace('NSProcessInfoPowerStateDidChange', 'x')),
}.items():
    assert args != (app, content, home) and broken(*args), f'reverse check passed: {label}'
print('PASS: root subscriptions and rail wiring (4 reverse checks)')

policy = 'import Foundation\n' + section(home, 'enum HomeRailFlow {', '// MARK: - NEVPNStatus bridge')
main = '''
@main struct T { static func main() {
    func ok(_ v: Bool, _ m: String) { if !v { print("FAIL", m); exit(1) } }
    ok(HomeRailFlow.isAllowed(live: true, visible: true, reduceMotion: false, lowPower: false), "normal")
    ok(!HomeRailFlow.isAllowed(live: false, visible: true, reduceMotion: false, lowPower: false), "off")
    ok(!HomeRailFlow.isAllowed(live: true, visible: false, reduceMotion: false, lowPower: false), "hidden")
    ok(!HomeRailFlow.isAllowed(live: true, visible: true, reduceMotion: true, lowPower: false), "reduce motion")
    ok(!HomeRailFlow.isAllowed(live: true, visible: true, reduceMotion: false, lowPower: true), "low power")
    ok(HomeRailFlow.begin(current: ["a"], busy: ["b"]) == ["a", "b"], "a line keeps flowing for the hold")
    ok(HomeRailFlow.begin(current: Set<String>(), busy: []).isEmpty, "no traffic, no flow")
} }
'''
with tempfile.TemporaryDirectory(prefix='wayknot-home-cpu-') as temporary:
    def run(source, name):
        path = Path(temporary) / f'{name}.swift'
        path.write_text(source + main, encoding='utf-8')
        subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(path), '-o', str(path.with_suffix(''))], check=True)
        return subprocess.run([str(path.with_suffix(''))]).returncode
    assert run(policy, 'flow') == 0
    for i, (old, new) in enumerate([(' && !lowPower', ''), (' && !reduceMotion', ''), ('current.union(busy)', 'busy')]):
        assert old in policy and run(policy.replace(old, new), f'm{i}') != 0, f'reverse check passed: {old}'
print('PASS: rail flow policy (3 reverse checks)')
