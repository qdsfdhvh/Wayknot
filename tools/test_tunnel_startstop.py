#!/usr/bin/env python3
"""Runs the extension's real start/stop state machine on a fake clock and a fake core."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCES = {name: (ROOT / path).read_text(encoding='utf-8') for name, path in {
    'Timing': 'ConcordiOS/Models/TunnelTiming.swift',
    'Boot': 'PacketTunnel/TunnelBoot.swift',
    'Supervisor': 'PacketTunnel/TunnelSupervisor.swift'}.items()}
PROVIDER = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')

# (old bug put back, the case that must notice it, file, old text, new text)
MUTATIONS = [
    ('a start is accepted by a process that is leaving', 'stopHangsReused', 'Supervisor',
     'self.locked { if reason != nil { self.exiting = true } }', ''),
    ('the stop is reported before the process is marked', 'startInsideStopAnswer', 'Supervisor',
     '''            self.locked { if reason != nil { self.exiting = true } }
            self.finish(driver: driver, exitReason: reason, report: completion)''',
     '''            self.finish(driver: driver, exitReason: reason, report: completion)
            self.locked { if reason != nil { self.exiting = true } }'''),
    ('the extension waits 8 s for Tailscale', 'slowTailscaleStop', 'Timing',
     'engineStop: TimeInterval = 11', 'engineStop: TimeInterval = 8'),
    ('a slow config.apply counts as stuck after 12 s', 'slowIsNotStuck', 'Boot',
     'self == .trafficReset ? 1 : nil', 'self == .trafficReset ? 1 : self == .configApply ? 12 : nil'),
    ('a slow engine.start counts as stuck after 6 s', 'slowIsNotStuck', 'Boot',
     'self == .trafficReset ? 1 : nil', 'self == .trafficReset ? 1 : self == .engineStart ? 6 : nil'),
    ('the whole start has only 35 s', 'slowIsNotStuck', 'Timing', 'boot: TimeInterval = 45', 'boot: TimeInterval = 35'),
    ('the Geo download has only 20 s', 'timing', 'Timing', 'geoFiles: TimeInterval = 40', 'geoFiles: TimeInterval = 20'),
    ('a stuck start is not recognised', 'stuckThenRestarted', 'Timing', 'return exitedAt >= issuedAt ? .stuck : nil', 'return nil'),
    ('a cancelled boot closes the session under the stop', 'userStopsDuringBoot', 'Supervisor',
     '            guard isActive(id) else { return completion(TunnelBootError.cancelled) }\n            let clean',
     '            guard isActive(id) else { await driver.closeSession(run: id); return completion(TunnelBootError.cancelled) }\n            let clean'),
    ('a slow tun.stop counts as a stuck stop', 'slowTailscaleStop', 'Supervisor',
     'clean = outcome != .timedOut', 'if outcome == .timedOut { clean = false }'),
    ('a late boot step erases the stop reason', 'stopReason', 'Timing',
     'if let same, same.stopReason != nil || same.endedByExtension { return same }', 'if let same, same.endedByExtension { return same }'),
    ('a stop after a failure looks like the user', 'stopReason', 'Timing',
     'if let same, same.stopReason != nil || same.endedByExtension { return same }', 'if let same, same.stopReason != nil { return same }'),
    ('only the error decides about the process', 'timeoutThenOtherError', 'Supervisor',
     'TunnelBootError.isTimeout(error) || !clean ?', 'TunnelBootError.isTimeout(error) ?'),
    ('the start waits for statistics', 'usageHangsAtStart', 'Supervisor',
     '''            completion(nil)
            // 不属于启动：卡住也不影响这次连接，也不会让下一次启动等它。
            Task { await driver.afterStart(run: id) }''',
     '''            await driver.afterStart(run: id)
            completion(nil)'''),
    ('the stop waits for statistics', 'usageHangsAtStop', 'Supervisor',
     'try await self.clock.bounded(limit) { try await current.driver.flushUsage(limit: limit) }',
     'try await current.driver.flushUsage(limit: limit)'),
    ('steps ignore the shared deadline', 'everythingSlow', 'Supervisor',
     'min(step.limit ?? .infinity, end - clock.now)', 'step.limit ?? 60'),
    ('the Geo download is not part of the deadline', 'everythingSlow', 'Supervisor',
     'try? await clock.bounded(geo) { await driver.prepareFiles(limit: TunnelTiming.geoFile) }',
     '_ = geo; await driver.prepareFiles(limit: TunnelTiming.geoFile)'),
    ('a new start does not wait for the old one', 'oldBootCannotTouchNewRun', 'Supervisor',
     'for task in earlier { await task.value }', '_ = earlier'),
    ('an old start counts as current', 'oldBootCannotTouchNewRun', 'Supervisor',
     'locked { active == id }', 'locked { active != nil }'),
    ('a disconnect during a step is ignored', 'userStopsDuringBoot', 'Supervisor',
     'var isCancelled: Bool { !isCurrent() }', 'var isCancelled: Bool { false }'),
    ('a disconnect during the cleanup is ignored', 'userStopsDuringCleanup', 'Supervisor',
     '''            let clean = await cleanUp(current)
            guard isActive(id) else { return completion(TunnelBootError.cancelled) }''',
     '''            let clean = await cleanUp(current)
            locked { active = id }'''),
    ('a second start leaves the first session open', 'startWithoutStop', 'Supervisor',
     'if let left = locked({ open }), await !cleanUp(left) {', 'if false {'),
    ('the app waits 5 s for a stop', 'timing', 'Timing', 'appStop: TimeInterval = 19', 'appStop: TimeInterval = 5'),
    ('the app gives up before the extension', 'timing', 'Timing', 'appStart: TimeInterval = 88', 'appStart: TimeInterval = 50'),
    ('the screen gives up with the app', 'timing', 'Timing', 'uiStart: TimeInterval = 115', 'uiStart: TimeInterval = 75'),
    ('the screen shows off after 8 s', 'timing', 'Timing', 'uiStop: TimeInterval = 22', 'uiStop: TimeInterval = 8'),
    ('the extension may take longer than the app', 'timing', 'Timing', 'extensionStart: TimeInterval = boot + cleanup', 'extensionStart: TimeInterval = 60'),
    ('a refused start is not recognised', 'exitSignal', 'Timing',
     'if record.stage == TunnelStartupDiagnosticRecord.rejectedStage { return .refused }', ''),
]


def build(directory: Path, label: str, sources: dict[str, str]) -> Path:
    paths = []
    for name, text in sources.items():
        path = directory / f'{label}-{name}.swift'
        path.write_text(text, encoding='utf-8')
        paths.append(str(path))
    binary = directory / label
    result = subprocess.run(['swiftc', '-Onone', '-swift-version', '5', '-parse-as-library', *paths,
                             str(ROOT / 'tests/TunnelStartStopTests.swift'), '-o', str(binary)],
                            capture_output=True, text=True)
    assert result.returncode == 0, f'{label}: {result.stderr[-3000:]}'
    return binary


def reverse(directory: Path, index: int) -> str:
    label, case, name, old, new = MUTATIONS[index]
    assert SOURCES[name].count(old) == 1, f'mutation target: {label}'
    binary = build(directory, f'mutant{index}', {**SOURCES, name: SOURCES[name].replace(old, new)})
    try:
        result = subprocess.run([str(binary), case], capture_output=True, text=True, timeout=20)
    except subprocess.TimeoutExpired:
        return f'REVERSE OK ({label}): hangs'
    assert result.returncode != 0, f'reverse check still passes: {label}'
    return f'REVERSE OK ({label}): {result.stdout.strip().splitlines()[-1][:150] if result.stdout.strip() else "crashed"}'


def body(name: str) -> str:
    start = PROVIDER.index(name)
    depth = 0
    for j in range(PROVIDER.index('{', start), len(PROVIDER)):
        depth += {'{': 1, '}': -1}.get(PROVIDER[j], 0)
        if depth == 0:
            return PROVIDER[start:j + 1]
    raise AssertionError(name)


# What the state machine cannot see: the provider really goes through it.
boot, streams = body('func boot(_ run: TunnelBootRun)'), body('private func subscribeToStreams(')
steps = set(re.findall(r'case (\w+) = "', SOURCES['Boot'][:SOURCES['Boot'].index('var limit')]))
assert set(re.findall(r'run\.step\(\.(\w+)\)', boot)) == steps, 'a declared step is not run through run.step'
assert boot.count('sendCoreRequest(') == boot.count('timeoutSeconds: limit'), 'a boot call has its own limit'
assert streams.count('sendCoreRequest(') == streams.count('try left()') == 9, 'the subscriptions share one limit'
for method in ('engine.start', 'tun.start'):
    assert re.search(rf'method: "{method}".*timeoutSeconds: limit, run: run\)', boot), f'{method} could reach the core after the stop'
raw = body('private func sendRawJSONRPC(')
assert raw.index('if run?.isCancelled == true') < raw.index('concord_ios_send('), 'a cancelled start still sends'
stop = body('override func stopTunnel(')
assert stop.index('supervisor.willStop()') < stop.index('stopReason: reason.rawValue') < stop.index('supervisor.stop('), 'the reason is written first'
assert 'id: nextStartupID' in stop, 'a stop belongs to the latest start'
assert 'collectUsage' not in boot and 'usage.' not in boot, 'statistics are not part of the start'
for name in ('override func startTunnel(', 'override func stopTunnel('):
    assert 'Self.supervisor.st' in body(name), name
assert len(re.findall(r'\b_?exit\(', PROVIDER)) == 1, 'only exitProcess ends the process'
print('PASS: the provider goes through the state machine')

receipts = next((path for path in (root / 'upstream/crates/mesh/src/receipts.rs' for root in (ROOT, ROOT.parents[1]))
                 if path.exists()), None)
if receipts is None:
    print('SKIPPED: no upstream checkout, the core\'s Tailscale stop limit was not compared')
else:
    core = re.search(r'STOP_TIMEOUT: Duration = Duration::from_secs\((\d+)\)', receipts.read_text(encoding='utf-8'))
    ours = re.search(r'coreTailscaleStop: TimeInterval = (\d+)', SOURCES['Timing'])
    assert core and ours and core[1] == ours[1], 'the core changed its Tailscale stop limit'
    print('PASS: the core still stops Tailscale within', core[1], 's')

with tempfile.TemporaryDirectory(prefix='wayknot-startstop-') as temporary:
    directory = Path(temporary)
    with ThreadPoolExecutor(3) as pool:
        mutants = [pool.submit(reverse, directory, index) for index in range(len(MUTATIONS))]
        result = subprocess.run([str(build(directory, 'startstop', SOURCES))], capture_output=True, text=True, timeout=30)
        print(result.stdout.strip())
        assert result.returncode == 0, result.stderr[-2000:]
        for mutant in mutants:
            print(mutant.result())
print('PASS: tunnel start and stop')
