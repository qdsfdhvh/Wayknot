#!/usr/bin/env python3
"""Queue, cancellation and rollback behaviour with the real NetworkStore, the
real ProfileStore.prepareWireGuardNodes, coordinator and login flow; then puts
each old bug back and checks that its test fails."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'ConcordiOS/Models'


def read(path):
    return (ROOT / path).read_text(encoding='utf-8')


def between(text, start, end):
    begin = text.index(start)
    return text[begin:text.index(end, begin)]


def replace(text, old, new):
    assert text.count(old) == 1, f'{text.count(old)} matches for: {old[:90]}'
    return text.replace(old, new)


store = read('ConcordiOS/Models/NetworkStore.swift')
login = read('ConcordiOS/Models/TailnetLoginFlow.swift')
profile = read('ConcordiOS/Models/ProfileStore.swift')
coordinator = between(read('ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift'),
                      '// MARK: - WIREGUARD APPLY COORDINATOR BEGIN', '// MARK: - WIREGUARD APPLY COORDINATOR END')
prepare = (between(profile, '    private func wireGuardConflictText(', '    private func wireGuardConflictMessage(')
           + between(profile, '    @MainActor\n    func prepareWireGuardNodes(', '    /// Save a WireGuard confirmation draft'))

# The shared stand-ins, with the fake prepare and tunnel swapped for real ones.
stubs = read('tests/NetworkStoreStubs.swift')
stubs = replace(stubs, between(stubs, '    func prepareWireGuardNodes(', 'final class CustomProfileStore'), '''    var client = ConcordClient()
    var activeCustomProfile: Profile? = nil
    var applyWarnings: [String] = []
    var wireGuardConflictWarning: String?
}

''')
stubs = replace(stubs, '    var isActive: Bool\n', '    enum Kind { case url, custom }\n    var kind = Kind.url\n    var isActive: Bool\n')
stubs = replace(stubs, '    static var yaml: String', '    static func writeToSharedConfig() throws -> URL { ConfigStore.sharedFileURL(name: "config.yaml")! }\n    static var yaml: String')
stubs = replace(stubs, '    static let generalSettingsFileName', '    static let configFileName = "config.yaml"\n    static let generalSettingsFileName')
stubs = replace(stubs, 'func configApply(profilePath: String?) async throws -> Int { 0 }', '''struct Applied { var warnings: [String] = [] }
    func configApply(profilePath: String?) async throws -> Applied {
        try await TunnelManager.shared.apply()
        return Applied()
    }''')
stubs = replace(stubs, between(stubs, 'final class TunnelManager {', 'struct Profile {'), '''@MainActor
final class TunnelManager {
    static let shared = TunnelManager()
    @Published var status: Int = 0
    var isTransitioning = false
    var isUserInitiatedStop = false
    var userStopGeneration = 0
    var events: [String] = []
    var startCalls = 0
    var stopSeconds = 0.0
    var applyGate = false
    var applyErrors: [Error] = []
    var startErrors: [Error] = []
    private var up = false
    private var statusRead = true
    private var readFails = false
    /// Like the real one: false until the system has been asked.
    var isRunning: Bool { statusRead && up }

    func reset(running: Bool) {
        up = running; statusRead = true; readFails = false
        events = []; startCalls = 0; stopSeconds = 0; applyGate = false
        applyErrors = []; startErrors = []
    }
    func hideStatusUntilRead(readFails: Bool = false) { statusRead = false; self.readFails = readFails }
    func ensureStatusKnown() async -> Bool {
        if !statusRead, !readFails { statusRead = true }
        return statusRead
    }
    func waitForStableConnection() async {}
    func apply() async throws {
        events.append("apply")
        while applyGate { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !applyErrors.isEmpty { throw applyErrors.removeFirst() }
        guard isRunning else { throw TunnelError.notRunning }
    }
    func start() async throws {
        events.append("start"); startCalls += 1
        if !startErrors.isEmpty { throw startErrors.removeFirst() }
        up = true
    }
    func start(since generation: Int) async throws {
        guard userStopGeneration == generation else { throw TunnelError.startCancelled }
        try await start()
    }
    func mayRestart(since generation: Int) -> Bool { userStopGeneration == generation }
    func stop() async { userStopGeneration += 1; up = false }
    /// The system reports "disconnected" a little after the stop; the real
    /// waiter gives up at once when its task is cancelled.
    func stopForReconnect(willRestart: Bool) async {
        events.append("stop")
        let seconds = stopSeconds
        Task.detached { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            self.up = false
            self.events.append("stopped")
        }
        await TunnelStopWaiter.waitUntilDisconnected(timeout: 2, pollNanoseconds: 5_000_000) { !self.up }
    }
}

''')
stubs += '''
@MainActor
final class WireGuardNotice {
    static let shared = WireGuardNotice()
    func post(warnings: [String]) {}
}

extension ProfileStore {
''' + prepare + '}\n'

FIXED = [MODELS / f'{name}.swift' for name in (
    'JSONValue', 'YamlParser', 'AppIdentity', 'WireGuardInjection', 'Localization',
    'NetworkRouting', 'TailnetDevices', 'TunnelLifecycle')] + [ROOT / 'tests/NetworkQueueTests.swift']

LOCKED = 'await reconcileRouteExclusionsLocked(previous: settingsBefore, client: client)'
# label, test that must fail, {source: [(new code, old code)]}
OLD_BUGS = [
    ('reconnect queued behind itself', 'edit', {'store': [
        (LOCKED, LOCKED.replace('Locked', '')),
        ('current == runningToken {', 'current == runningToken, false {')]}),
    ('old jobs hang again', 'persisted', {'store': [
        (LOCKED, LOCKED.replace('Locked', '')),
        ('current == runningToken {', 'current == runningToken, false {')]}),
    ('no protection against queueing inside an operation', 'reentrant', {'store': [
        ('current == runningToken {', 'current == runningToken, false {')]}),
    ('page cancellation reaches a running operation', 'cancel', {'store': [
        ('            turn.cancel()\n', '            turn.cancel()\n            task.cancel()\n')]}),
    ('given-up operation still runs', 'cancelWaiting', {'store': [
        ('return !cancelled\n', 'return true\n')]}),
    ('rollback uses the state from when it was scheduled', 'rollback', {'coordinator': [
        ('            recordFailure(job, reason: message)\n',
         '            recordFailure(job, reason: message)\n            _ = await networkStore.setEnabled(false, for: .wireguard, client: client)\n')]}),
    ('only one failure is kept', 'retry', {'coordinator': [
        ('failures.removeAll { $0.job.id == job.id }\n        failures.append', 'failures.removeAll()\n        failures.append')]}),
    ('retry does nothing while busy', 'retry', {'coordinator': [
        ('guard failures.contains(where:', 'guard processing == nil, failures.contains(where:')]}),
    ('interrupted job restarts at every launch', 'interrupted', {'coordinator': [
        ('>= Self.maxInterruptedAttempts', '>= 99')]}),
    ('cold launch takes unknown for stopped', 'coldLaunch', {'store': [
        ('guard await control.ensureStatusKnown() else {', 'guard true else {')]}),
    ('login restarts the VPN outside the queue', 'login', {'login': [
        ('try await NetworkStore.shared.runExclusive(label: "Tailscale 登录/设置", operation)', 'try await operation()')]}),
    ('cancelled login still starts the VPN', 'loginCancelled', {'login': [
        ("if !tunnel.isRunning, self?.isActive(id) != true {", 'if false {')]}),
]


def build(directory, name, sources):
    folder = directory / name
    folder.mkdir()
    paths = []
    for key, text in sources.items():
        path = folder / f'{key}.swift'
        path.write_text(text, encoding='utf-8')
        paths.append(str(path))
    # UserDefaults belong to the executable's name, and these run side by
    # side: a shared name lets one overwrite the jobs another is waiting on.
    binary = folder / f'{directory.name}-{name}'
    result = subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', '-suppress-warnings',
                             *map(str, FIXED), *paths, '-o', str(binary)], capture_output=True, text=True)
    assert result.returncode == 0, f'{name}\n{result.stderr}'
    return binary


def execute(binary, arguments, timeout):
    try:
        return subprocess.run([str(binary), *arguments], capture_output=True, text=True, timeout=timeout)
    finally:
        subprocess.run(['defaults', 'delete', binary.name], capture_output=True)
        # `defaults delete` leaves an empty file behind.
        (Path.home() / 'Library/Preferences' / f'{binary.name}.plist').unlink(missing_ok=True)


SOURCES = {'store': store, 'login': login, 'stubs': stubs,
           'coordinator': 'import Foundation\nimport Combine\n' + coordinator}

with tempfile.TemporaryDirectory(prefix='wayknot-queue-') as temporary:
    directory = Path(temporary)

    def check(item):
        index, (label, test, changes) = item
        sources = dict(SOURCES)
        for key, pairs in changes.items():
            for new, old in pairs:
                sources[key] = replace(sources[key], new, old)
        run = execute(build(directory, f'old{index}', sources), [test], timeout=60)
        assert run.returncode != 0, f'old code passes: {label}'
        return f'REVERSE OK ({label}): {run.stderr.strip().splitlines()[-1]}'

    with ThreadPoolExecutor(4) as pool:
        old = pool.map(check, enumerate(OLD_BUGS))
        current = execute(build(directory, 'current', SOURCES), [], timeout=120)
        print(current.stdout + current.stderr, end='')
        assert current.returncode == 0
        for line in old:
            print(line)
