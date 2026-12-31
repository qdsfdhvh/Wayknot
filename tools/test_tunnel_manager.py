#!/usr/bin/env python3
"""Runs the real TunnelManager, OnDemandStore, TailnetLoginFlow and VPNPowerController against a fake NetworkExtension."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'ConcordiOS/Models'
NAMES = ['AppIdentity', 'TunnelTiming', 'TunnelLifecycle', 'TunnelManager', 'OnDemandStore', 'TailnetLoginFlow', 'TailnetDevices',
         'VPNPowerController']


def source(name: str) -> str:
    if name != 'VPNPowerController':
        return (MODELS / f'{name}.swift').read_text(encoding='utf-8').replace('import NetworkExtension\n', '')
    # The controller lives in ProxyStore.swift, which needs the whole app.
    text = (MODELS / 'ProxyStore.swift').read_text(encoding='utf-8')
    return 'import Foundation\n@MainActor\n' + text[text.index('enum VPNToggleOutcome'):]


# An old bug put back -> the case that must notice it.
MUTATIONS = [
    ('a page that goes away stops the restart', 'restartSurvivesCancel', 'TunnelManager', [(
        '''            try await Task { @MainActor in
                try await self.startTunnel(manual: true, expectedStopGeneration: generation)
            }.value''',
        '            try await self.startTunnel(manual: true, expectedStopGeneration: generation)')]),
    ('On-Demand stays off when the stop did not work', 'rulesReturnWhenStopFails', 'TunnelManager', [(
        'if willRestart, self.isRunning, self.userStop', 'if false, self.isRunning, self.userStop')]),
    ('a failed clear counts as done', 'failedClearIsRetried', 'TunnelManager', [(
        '''            manager.onDemandRules = previousRules
            manager.isOnDemandEnabled = previousEnabled
            managerCache.invalidate()
''', '')]),
    ('a stop creates the configuration again', 'removedInSettings', 'TunnelManager', [
        ('try? await prepare(createIfMissing: false)', 'try? await prepare()'),
        ('try await prepare(createIfMissing: enabled)', 'try await prepare()')]),
    ('a removed configuration still looks connected', 'removedInSettings', 'TunnelManager', [(
        'case .missing: live = .disconnected', 'case .missing: return')]),
    ('a drop in the background is adopted silently', 'droppedInBackground', 'TunnelManager', [(
        'await publishTunnelStatus(old: old, new: live)', 'status = live')]),
    ('an unreadable status counts as known', 'coldLaunch', 'TunnelLifecycle', [(
        '        try? await load()\n        return isKnown()', '        return true')]),
    ('a refused start is a failure', 'refusedByExitingProcess', 'TunnelManager', [(
        'guard let restart = pendingRestart() else { throw', 'guard let restart = pendingRestart(), false else { throw')]),
    ('saving the preferences uses up the start limit', 'slowPreferences', 'TunnelManager', [(
        'attemptDeadline = startIssuedAt', 'attemptDeadline = startAskedAt'), (
        '        startEndedUnexplained = false\n        startWasRetried', '        startAskedAt = now()\n        startEndedUnexplained = false\n        startWasRetried'), (
        '    private var startIssuedAt = Date.distantPast', '    private var startIssuedAt = Date.distantPast, startAskedAt = Date.distantPast')]),
    ('the retry does not wait for the old process', 'refusedByExitingProcess', 'TunnelManager', [(
        'try await sleep(UInt64(TunnelTiming.oldProcessWait * 1_000_000_000))', '')]),
    ('the retry ignores a disconnect', 'userStopsWhileWaitingForOldProcess', 'TunnelManager', [(
        '''1_000_000_000))
        guard userStopGeneration == expectedGeneration else {''',
        '''1_000_000_000))
        guard true else {''')]),
    ('a disconnect in Settings does not count', 'settingsStopDuringLogin', 'TunnelManager', [(
        '        notedStopID = record.id\n', '        notedStopID = record.id; return\n')]),
    ('an end without a reason is tried again', 'endWithoutReason', 'TunnelManager', [(
        'userStopGeneration == generation && !startEndedUnexplained', 'userStopGeneration == generation')]),
    ('a queued start ignores a disconnect in Settings', 'settingsStopBeforeRestart', 'TunnelManager', [(
        '        noteSystemUserStop()\n        return lifecycle.userStopGeneration', '        return lifecycle.userStopGeneration'), (
        '            self.noteSystemUserStop()\n', '')]),
    ('On-Demand undoes Control Center', 'settingsStopWhileConnected', 'TunnelManager', [(
        'guard store.excludedSSIDs.allSatisfy(store.directSSIDs.contains) else { return }', 'guard false else { return }')]),
    ('joining an excluded Wi-Fi switches On-Demand off', 'onDemandDisconnectKeepsRules', 'TunnelManager', [(
        'guard store.excludedSSIDs.allSatisfy(store.directSSIDs.contains) else { return }', '')]),
    ("the app's own stop counts as the user's", 'ownStopIsNotTheUser', 'TunnelManager', [(
        'guard !ownStopIDs.contains(record.id) else { return }', '')]),
    ('the app gives a start 12 s', 'slowStart', 'TunnelTiming', [('boot: TimeInterval = 45', 'boot: TimeInterval = 12')]),
    ('a stuck start is not repeated', 'stuckIsRestartedOnce', 'TunnelTiming', [('return exitedAt >= issuedAt ? .stuck : nil', 'return nil')]),
    ('the login adds a third start', 'stuckIsRestartedOnce', 'TunnelManager', [(
        'mayRestart(since: generation) && !startWasRetried', 'mayRestart(since: generation)')]),
    ('a disconnect in the gap does nothing', 'stopInTheGap', 'VPNPowerController', [(
        'let action = gate.requestStop()',
        'guard tunnel.isRunning || tunnel.isTransitioning || gate.isBusy else { return .stopped }\n        let action = gate.requestStop()')]),
    ('the retry starts beside On-Demand', 'onDemandStartsFirst', 'TunnelManager', [(
        'guard !Self.activeStatuses.contains(manager.connection.status) else {', 'guard true else {')]),
    ('the app waits 5 s for a stop', 'slowStopThenStart', 'TunnelTiming', [(
        'appStop: TimeInterval = 19', 'appStop: TimeInterval = 5')]),
    ('On-Demand stays off after a failed reconnect', 'rulesReturnAfterFailedReconnect', 'OnDemandStore', [(
        'guard whileStopped || TunnelManager', 'guard TunnelManager')]),
    ('repeated status reports run the follow-ups again', 'noStatusLoop', 'TunnelManager', [
        ('guard self.statusEdgeFilter.accept(new.rawValue) else { return }', ''),
        ('            await self.syncOnDemandFromManager()\n            return',
         '            self.managerCache.invalidate()\n            await self.syncOnDemandFromManager()\n            return')]),
    ('time suspended counts against a start', 'connectedWhileSuspended', 'TunnelManager', [(
        'attemptDeadline += lost', '_ = lost')]),
    ('a stale status right after resuming stops the VPN', 'staleStatusAfterSuspension', 'TunnelManager', [(
        'attemptDeadline += lost', '_ = lost')]),
    ('time suspended counts while waiting for a stop', 'suspendedWaitingForStop', 'TunnelManager', [(
        'deadline += lost\n            }\n            status', '_ = lost\n            }\n            status')]),
    ('time suspended counts during a stop', 'suspendedWhileStopping', 'TunnelLifecycle', [(
        'deadline += lost', '_ = lost')]),
    ('a probe cut off by a suspension counts', 'suspendedProbesDoNotCount', 'TunnelManager', [(
        'if !probe.suspended { failures += 1 }', 'failures += 1')]),
]


def compile_tests(directory: Path, label: str, changes: dict[str, list[tuple[str, str]]]) -> Path:
    sources = []
    for name in NAMES:
        text = source(name)
        for old, new in changes.get(name, []):
            assert old in text, f'missing mutation target: {old}'
            text = text.replace(old, new, 1)
        path = directory / f'{label}-{name}.swift'
        path.write_text(text, encoding='utf-8')
        sources.append(str(path))
    binary = directory / label
    result = subprocess.run(['swiftc', '-suppress-warnings', '-swift-version', '5', '-parse-as-library', *sources,
                             str(ROOT / 'tests/TunnelManagerStubs.swift'),
                             str(ROOT / 'tests/TunnelManagerTests.swift'), '-o', str(binary)],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    return binary


def run_case(binary: Path, case: str) -> subprocess.CompletedProcess:
    # UserDefaults belong to the executable's name: one copy per case.
    own = binary.with_name(f'{binary.name}-{case}')
    shutil.copy2(binary, own)
    return subprocess.run([str(own), case], capture_output=True, text=True, timeout=40)


with tempfile.TemporaryDirectory(prefix='tunnel-manager-') as temporary:
    directory = Path(temporary)
    binary = compile_tests(directory, 'tunnel-tests', {})
    cases = subprocess.run([str(binary)], capture_output=True, text=True, check=True).stdout.split()
    with ThreadPoolExecutor(3) as pool:
        for result in pool.map(lambda case: run_case(binary, case), cases):
            assert result.returncode == 0, result.stdout[-2000:] + result.stderr[-2000:]
            print(result.stdout.strip())

        def reverse(item):
            index, (label, case, name, changes) = item
            mutated = compile_tests(directory, f'tunnel-mutated-{index}', {name: changes})
            result = run_case(mutated, case)
            assert result.returncode != 0, f'reverse check still passes: {label}'
            return f'REVERSE OK ({label}): {result.stdout.strip()[:160]}'
        for line in pool.map(reverse, enumerate(MUTATIONS)):
            print(line)

# Restarting must go through the shared judgement: a plain start() after a stop
# forgets that the user disconnected in between.
plain = []
for path in sorted((ROOT / 'ConcordiOS').rglob('*.swift')):
    for number, line in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
        code = line.split('//')[0]
        if re.search(r'(TunnelManager\.shared|tunnelManager|\btunnel|\bcontrol)\.start\(\)', code):
            plain.append((path.name, code.strip()))
assert plain == [('ProxyStore.swift', 'try await tunnel.start()')], f'only the power switch starts without asking: {plain}'
print('PASS: TunnelManager behavior')
