#!/usr/bin/env python3
"""Timing of the background WireGuard apply coordinator, with a store that answers on cue.

The queue, the rollback and the retry are tested with the real NetworkStore in test_network_queue.py."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8')
start_marker = '// MARK: - WIREGUARD APPLY COORDINATOR BEGIN'
end_marker = '// MARK: - WIREGUARD APPLY COORDINATOR END'
assert start_marker in source and end_marker in source, 'coordinator markers missing'
coordinator = source[source.index(start_marker) + len(start_marker):source.index(end_marker)]

STUBS = r'''import Foundation
import Combine

enum WireGuardApplyResult: Equatable {
    case success(warnings: [String])
    case failure(String)
}

extension String {
    var l10n: String {
        switch self {
        case "wg.apply.savedNotEffective": return "saved: %@"
        case "wg.apply.timeout": return "timeout"
        default: return self
        }
    }
}

@MainActor final class ProfileStoreBase {}
@MainActor final class ClientBase {}
@MainActor class WireGuardNoticeBase { func post(warnings: [String]) {} }
@MainActor final class WireGuardNoticeStub: WireGuardNoticeBase {
    static let shared = WireGuardNoticeStub()
    var posted: [[String]] = []
    override func post(warnings: [String]) { posted.append(warnings) }
}
@MainActor class NetworkStoreBase {
    var networkOperationQueue: [String] { [] }
    func applyWireGuardSave(nodeName: String, enableAfterSave: Bool, selectRest: Bool,
                            profileStore: ProfileStoreBase,
                            client: ClientBase,
                            onStart: @escaping @MainActor () -> Void = {}) async -> WireGuardApplyResult {
        .success(warnings: [])
    }
}
typealias ProfileStore = ProfileStoreBase
typealias ConcordClient = ClientBase
typealias WireGuardNotice = WireGuardNoticeStub
typealias NetworkStore = StubNetworkStore

@MainActor
final class StubNetworkStore: NetworkStoreBase {
    static let shared = StubNetworkStore()
    var calls = 0
    var started = 0
    var delay: TimeInterval = 0
    var onStartDelay: TimeInterval = 0
    var result: WireGuardApplyResult = .success(warnings: [])
    override func applyWireGuardSave(nodeName: String, enableAfterSave: Bool, selectRest: Bool,
                                     profileStore: ProfileStoreBase,
                                     client: ClientBase,
                                     onStart: @escaping @MainActor () -> Void = {}) async -> WireGuardApplyResult {
        calls += 1
        if onStartDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(onStartDelay * 1_000_000_000)) }
        if Task.isCancelled { return .failure("wg.apply.timeout".l10n) }
        started += 1
        onStart()
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return result
    }
}
'''

TEST = r'''import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@MainActor
func waitFor(_ description: String, timeout: TimeInterval = 1.5, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    expect(condition(), "timed out waiting for \(description)")
}

@main
struct WireGuardApplyCoordinatorTests {
    @MainActor
    static func main() async {
        UserDefaults.standard.removeObject(forKey: WireGuardApplyCoordinator.storageKey)
        defer { UserDefaults.standard.removeObject(forKey: WireGuardApplyCoordinator.storageKey) }
        let store = StubNetworkStore.shared
        let notice = WireGuardNotice.shared
        let profile = ProfileStoreBase()
        let client = ClientBase()

        // 1. Timeout while an already-started slow restart keeps running; later success wins.
        store.delay = 0.25
        store.onStartDelay = 0
        store.result = .success(warnings: ["late ok"])
        let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 0.06)
        coordinator.schedule(nodeName: "wg-scan", enableAfterSave: true, selectRest: false,
                             profileStore: profile, client: client)
        await waitFor("timeout failure while restart runs") { coordinator.failures.first != nil }
        expect(coordinator.failures.first?.message.contains("timeout") == true,
               "timeout message shown: \(coordinator.failures.first?.message ?? "nil")")
        expect(store.started == 1, "apply operation started once")
        await waitFor("late success clears timeout failure") {
            coordinator.failures.first == nil && coordinator.progress == nil
                && notice.posted.last == ["late ok"]
        }

        // 2. Timeout while not started (queued): cancel before start, no side effects.
        UserDefaults.standard.removeObject(forKey: WireGuardApplyCoordinator.storageKey)
        store.calls = 0; store.started = 0;
        store.onStartDelay = 0.20
        store.result = .success(warnings: ["should not run"])
        let queued = WireGuardApplyCoordinator(timeoutSeconds: 0.05)
        queued.schedule(nodeName: "wg-queued", enableAfterSave: true, selectRest: false,
                             profileStore: profile, client: client)
        await waitFor("queued timeout") { queued.failures.first != nil }
        await waitFor("queued operation returns") { store.calls == 1 }
        try? await Task.sleep(nanoseconds: 300_000_000)
        expect(store.started == 0, "operation cancelled before onStart: started=\(store.started)")
        expect(queued.failures.first?.message.contains("timeout") == true,
               "queued timeout kept: \(queued.failures.first?.message ?? "nil")")
        expect(!notice.posted.contains(["should not run"]), "cancelled operation did not succeed")

        // 3. Timeout while started, operation later fails: actual failure reported, reported.
        UserDefaults.standard.removeObject(forKey: WireGuardApplyCoordinator.storageKey)
        store.calls = 0; store.started = 0;
        store.onStartDelay = 0; store.delay = 0.20
        store.result = .failure("core rejected")
        let failing = WireGuardApplyCoordinator(timeoutSeconds: 0.05)
        failing.schedule(nodeName: "wg-fail", enableAfterSave: true, selectRest: false,
                             profileStore: profile, client: client)
        await waitFor("timeout failure first") { failing.failures.first != nil }
        await waitFor("actual failure replaces timeout") {
            failing.failures.first?.message.contains("core rejected") == true && failing.progress == nil
        }

        print("PASS: timeout does not fight in-flight restart; late success wins, queued cancels, real failure is reported")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='concord-wg-coordinator-') as temporary:
    directory = Path(temporary)
    (directory / 'Stubs.swift').write_text(STUBS, encoding='utf-8')
    (directory / 'Coordinator.swift').write_text('import Foundation\nimport Combine\n' + coordinator, encoding='utf-8')
    (directory / 'Tests.swift').write_text(TEST, encoding='utf-8')
    binary = directory / 'coordinator-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(directory / 'Stubs.swift'),
        str(directory / 'Coordinator.swift'),
        str(directory / 'Tests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)
