#!/usr/bin/env python3
"""Behavior + reverse checks for the stop/rollback/backup/save review fixes."""
import json
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LANGS = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}


def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')


def swift_balance(text, start):
    brace = text.index('{', start)
    depth, i = 1, brace + 1
    while depth:
        if text[i] == '{':
            depth += 1
        elif text[i] == '}':
            depth -= 1
        i += 1
    return text[start:i]


# ---------- shared Swift sources ----------
tunnel_lifecycle = read('ConcordiOS/Models/TunnelLifecycle.swift')
localization = read('ConcordiOS/Models/Localization.swift')
proxy_src = read('ConcordiOS/Models/ProxyStore.swift')
tail_start = proxy_src.index('@MainActor\nenum VPNToggleOutcome')
proxy_tail = proxy_src[tail_start:]
method_start = proxy_src.index('func applyLiveToggleOutcome')
apply_method = swift_balance(proxy_src, method_start)

STOPFIX_STUBS = r'''
import Foundation
enum TunnelError: Error, LocalizedError {
    case startCancelled
    case startFailed(String)
    var errorDescription: String? {
        switch self {
        case .startCancelled: return "cancelled"
        case .startFailed(let m): return m
        }
    }
}
enum FakeStatus { case invalid, known }
@MainActor
final class TunnelManager {
    static let shared = TunnelManager()
    var status = FakeStatus.known
    /// What the system read finds; nil = the system read fails.
    var systemRunning: Bool?
    func ensureStatusKnown() async -> Bool {
        if status == .known { return true }
        guard let systemRunning else { return false }
        status = .known
        isRunning = systemRunning
        return true
    }
    var isRunning = false
    var isTransitioning = false
    var userStopGeneration = 0
    var startCalls = 0
    var stopCalls = 0
    let startGate = AsyncGate(open: false)
    let stopGate = AsyncGate(open: true)
    var stopLeavesRunning = false
    var startThrowsAfterGate: Error?
    func reset() {
        status = .known
        systemRunning = nil
        isRunning = false
        isTransitioning = false
        userStopGeneration = 0
        startCalls = 0
        stopCalls = 0
        startGate.reset(open: false)
        stopGate.reset(open: true)
        stopLeavesRunning = false
        startThrowsAfterGate = nil
    }
    func start() async throws {
        startCalls += 1
        isRunning = true
        if !startGate.open { await startGate.wait() }
        if let error = startThrowsAfterGate {
            startThrowsAfterGate = nil
            throw error
        }
    }
    func stop() async {
        stopCalls += 1
        userStopGeneration += 1
        if !stopGate.open { await stopGate.wait() }
        if !stopLeavesRunning { isRunning = false }
    }
}
'''

APPLY_EXT = '''
@MainActor
extension ProxyStoreOutcomeHarness {
''' + apply_method + '''
}
'''

with tempfile.TemporaryDirectory(prefix='concord-stopfix-') as temporary:
    directory = Path(temporary)

    # Behavior tests for items 1, 2, 5 (pure gates + extracted production controller/outcome).
    def compile_and_run_main(lifecycle_source, tail_source, apply_source, name):
        files = {
            'Stubs.swift': STOPFIX_STUBS,
            'Lifecycle.swift': 'import Foundation\n' + lifecycle_source,
            'Localization.swift': localization,
            'ProxyTail.swift': 'import Foundation\n' + tail_source,
            'ApplyExt.swift': apply_source,
            'Tests.swift': read('tests/StopFixTests.swift'),
        }
        paths = []
        for filename, content in files.items():
            path = directory / f'{name}-{filename}'
            path.write_text(content, encoding='utf-8')
            paths.append(str(path))
        binary = directory / f'{name}-bin'
        subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', *paths, '-o', str(binary)],
                       check=True)
        return subprocess.run([str(binary)], capture_output=True, text=True)

    result = compile_and_run_main(tunnel_lifecycle, proxy_tail, APPLY_EXT, 'main')
    if result.returncode != 0:
        print(result.stdout)
        print(result.stderr)
        raise SystemExit(result.returncode)
    print(result.stdout.strip())

    guard = '        guard await ensureStatusKnown(tunnel) else {'
    assert guard in proxy_tail
    res = compile_and_run_main(tunnel_lifecycle, proxy_tail.replace(guard, '        guard true else {', 1), APPLY_EXT, 'mut-cold')
    assert res.returncode != 0, 'reverse: cold-launch off without reading the status must fail tests'
    print(f'REVERSE OK (cold-launch VPN off): mutated code failed with exit {res.returncode}')

    # ---- Item 1 source wiring + reverse ----
    def check_item1(tm_src):
        begin = tm_src.index('private func handleZombieDetected()')
        end = tm_src.index('private func setFinalZombieError()', begin)
        block = tm_src[begin:end]
        return (
            'ZombieRestartGate.startSucceeded(' in block
            and 'canAutoStart: userStopGeneration == restartGeneration)' in block
            and 'ZombieRestartGate.shouldReportFinalError(cancelled: cancelled)' in block
            and block.count('zombieNotice = nil') >= 2
            and 'case .startCancelled' in block
            and '} else {\n                zombieNotice = nil' in block
        )
    tm = read('ConcordiOS/Models/TunnelManager.swift')
    assert check_item1(tm), 'item1: zombie cancellation must clear notice and only real failure sets final error'
    old_catch = 'if ZombieRestartGate.shouldReportFinalError(cancelled: cancelled) {'
    assert old_catch in tm, 'item1 mutation target missing'
    assert not check_item1(tm.replace(old_catch, 'if true {', 1)), \
        'item1 reverse: unconditional final error must fail check'

    mutated_lifecycle = tunnel_lifecycle.replace(
        'static func shouldReportFinalError(cancelled: Bool) -> Bool {\n        !cancelled',
        'static func shouldReportFinalError(cancelled: Bool) -> Bool {\n        true', 1)
    assert mutated_lifecycle != tunnel_lifecycle, 'item1 helper mutation target missing'
    res = compile_and_run_main(mutated_lifecycle, proxy_tail, APPLY_EXT, 'mut-item1')
    assert res.returncode != 0, 'item1 reverse: cancelling path treated as real failure must fail tests'
    print(f'REVERSE OK (item1 zombie cancel): mutated code failed with exit {res.returncode}')

    # ---- Item 2 controller/source + reverse ----
    intents = read('ConcordiOS/Models/ConcordIntents.swift')
    app = read('ConcordiOS/ConcordiOSApp.swift')
    assert 'VPNPowerController.toggle' in proxy_src and 'VPNPowerController.start()' in intents
    assert 'VPNPowerController.stop()' in intents and 'VPNPowerController.toggle()' in intents
    assert 'VPNPowerController.start()' in app and 'VPNPowerController.stop()' in app
    assert 'VPNPowerController.toggle()' in app
    toggle_intent = intents[intents.index('struct ToggleVPNIntent'):intents.index('enum ConcordModeChoice')]
    assert 'intent.vpn.toggleFailed' in toggle_intent, \
        'item2: Toggle shortcut failure must use toggle wording, not start wording'

    old_perform = '''            // Trust the real tunnel status after the bounded stop wait: a
            // timeout means the VPN is still connected/connecting/reasserting.
            guard !tunnel.isRunning else {
                return .failed("proxy.vpn.stopFailed".l10n)
            }
            return cancellingStart ? .cancelled : .stopped'''
    old_perform_old = '''            if cancellingStart { return .cancelled }
            return tunnel.isRunning ? .failed("proxy.vpn.stopFailed".l10n) : .stopped'''
    assert old_perform in proxy_tail, 'item2 perform mutation target missing'
    assert old_perform_old not in proxy_tail
    old_cancel_branch = '''        case .cancelled:
            // A stop failure handled by the other in-flight caller must
            // survive a late cancelled start return.
            isRunning = tunnelRunning'''
    old_cancel_old = '''        case .cancelled:
            isRunning = false
            lastError = nil
            startError = nil'''
    assert old_cancel_branch in apply_method, 'item2 cancelled branch mutation target missing'
    mutated_tail = proxy_tail.replace(old_perform, old_perform_old, 1)
    mutated_apply = APPLY_EXT.replace(old_cancel_branch, old_cancel_old, 1)
    assert mutated_tail != proxy_tail and mutated_apply != APPLY_EXT
    res = compile_and_run_main(tunnel_lifecycle, mutated_tail, mutated_apply, 'mut-item2')
    assert res.returncode != 0, 'item2 reverse: old stop/cancel behaviour must fail tests'
    print(f'REVERSE OK (item2 stop truth): mutated code failed with exit {res.returncode}')

    # ---- Item 5 Dashboard/ProxyStore wiring + reverse ----
    dashboard = read('ConcordiOS/Views/DashboardView.swift')
    assert '.task(id: proxyStore.errorNoticeRevision)' in dashboard, 'item5: timer keyed by error revision'
    assert 'proxyStore.dismissLastError(ifRevision: revision)' in dashboard
    timer_block = dashboard[dashboard.index('.task(id: proxyStore.errorNoticeRevision)'):]
    timer_block = timer_block[:timer_block.index('\n                        }')]
    assert 'dismissError()' not in timer_block, 'item5: auto-dismiss must not call dismissError'
    dismiss_method = swift_balance(proxy_src, proxy_src.index('func dismissLastError'))
    assert 'startError' not in dismiss_method and 'lastError = nil' in dismiss_method, \
        'item5: auto-dismiss must clear only lastError, never startError'
    mutated_lifecycle = tunnel_lifecycle.replace(
        'guard shown == revision, message != nil else { return false }',
        'guard message != nil else { return false }', 1)
    assert mutated_lifecycle != tunnel_lifecycle, 'item5 helper mutation target missing'
    res = compile_and_run_main(mutated_lifecycle, proxy_tail, APPLY_EXT, 'mut-item5')
    assert res.returncode != 0, 'item5 reverse: old revision-less auto dismiss must fail tests'
    print(f'REVERSE OK (item5 error revision): mutated code failed with exit {res.returncode}')

    # ---- Item 6 OnDemandStore behavior + reverse ----
    ONDEMAND_STUBS = r'''
import Foundation
import Combine
enum ConfigStore {
    static let home = FileManager.default.temporaryDirectory.appendingPathComponent("ondemand-test-\(UUID().uuidString)")
    static func sharedFileURL(name: String) -> URL? { home.appendingPathComponent(name) }
}
@MainActor
final class TunnelManager {
    static let shared = TunnelManager()
    var isRunning = false
    var failNext = false
    var updateCalls = 0
    func updateOnDemandRules(enabled: Bool, excludedSSIDs: [String], directSSIDs: [String] = []) async throws {
        updateCalls += 1
        if failNext {
            failNext = false
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "disk full"])
        }
    }
}
'''
    ondemand = read('ConcordiOS/Models/OnDemandStore.swift')

    def run_ondemand(source, name):
        stub = directory / f'{name}-stubs.swift'
        stub.write_text(ONDEMAND_STUBS, encoding='utf-8')
        src = directory / f'{name}-store.swift'
        src.write_text(source, encoding='utf-8')
        binary = directory / f'{name}-bin'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(stub), str(src), str(ROOT / 'tests/OnDemandFailureTests.swift'),
            '-o', str(binary),
        ], check=True)
        return subprocess.run([str(binary)], capture_output=True, text=True)

    res = run_ondemand(ondemand, 'ondemand')
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr)
        raise SystemExit(res.returncode)
    print(res.stdout.strip())

    reset_block = '''        } catch {
            lastInstalledEnabled = previousInstalledEnabled
            lastInstalledSSIDs = previousInstalledSSIDs
            lastInstalledDirectSSIDs = previousInstalledDirectSSIDs
            applyMessage = "按需规则保存失败：\\(error.localizedDescription)"
            return false
        }'''
    assert reset_block in ondemand, 'item6 catch reset block missing'
    mutated = ondemand.replace(reset_block, '''        } catch {
            applyMessage = "按需规则保存失败：\\(error.localizedDescription)"
            return false
        }''', 1)
    res = run_ondemand(mutated, 'mut-item6')
    assert res.returncode != 0, 'item6 reverse: failed save marking installed must fail tests'
    print(f'REVERSE OK (item6 on-demand failed save): mutated code failed with exit {res.returncode}')

    # ---- Item 7 CustomProxyStore behavior + form wiring + reverse ----
    CUSTOM_STUBS = r'''
import Foundation
final class ConfigStore {
    static let customProxiesFileName = "custom-proxies.json"
    static let rawProxiesFileName = "custom-proxies-raw.json"
    static let filterOverridesFileName = "filter-overrides.json"
    static var home = FileManager.default.temporaryDirectory
    static func sharedFileURL(name: String) -> URL? { home.appendingPathComponent(name) }
}
enum YAMLValue {
    static func proxyItemLines(for definition: JSONValue, indent: Int) -> [String] { [] }
}
enum WireGuardApplyResult: Equatable {
    case success(warnings: [String])
    case failure(String)
}
'''
    custom_sources = [
        'ConcordiOS/Models/JSONValue.swift',
        'ConcordiOS/Models/YamlParser.swift',
        'ConcordiOS/Models/Localization.swift',
        'ConcordiOS/Models/NetworkRouting.swift',
        'ConcordiOS/Models/AppIdentity.swift',
        'ConcordiOS/Models/WireGuardInjection.swift',
    ]

    def run_custom(custom_source, name):
        stub = directory / f'{name}-stubs.swift'
        stub.write_text(CUSTOM_STUBS, encoding='utf-8')
        src = directory / f'{name}-store.swift'
        src.write_text(custom_source, encoding='utf-8')
        binary = directory / f'{name}-bin'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(stub),
            *[str(ROOT / rel) for rel in custom_sources],
            str(src),
            str(ROOT / 'tests/CustomProxySaveFailureTests.swift'),
            '-o', str(binary),
        ], check=True)
        return subprocess.run([str(binary)], capture_output=True, text=True)

    custom = read('ConcordiOS/Models/CustomProxyStore.swift')
    res = run_custom(custom, 'custom')
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr)
        raise SystemExit(res.returncode)
    print(res.stdout.strip())

    save_block = custom[custom.index('    func save() throws {'):custom.index('    /// Append imported node definitions')]
    assert 'try? data.write' not in save_block and 'try data.write(to: url, options: .atomic)' in save_block
    assert 'NotificationCenter.default.post' in save_block
    assert save_block.index('try data.write') < save_block.index('NotificationCenter.default.post')

    proxies_view = read('ConcordiOS/Views/CustomProxiesView.swift')
    save_proxy = proxies_view[proxies_view.index('private func saveProxy'):]
    save_proxy = save_proxy[:save_proxy.index('\n    }\n') + 7]
    assert 'do {\n            try store.save()' in save_proxy or 'do {\n            try store.save()' in proxies_view
    assert 'store.proxies = previousProxies' in proxies_view or 'previousProxies' in proxies_view
    raw_view = proxies_view[proxies_view.index('struct RawProxyEditView'):]
    assert 'var onSave: (JSONValue) -> String?' in raw_view
    assert 'if let error = onSave(.object(dict))' in raw_view and 'return false' in raw_view

    mutated = custom.replace(
        save_block,
        '    func save() throws {\n        NotificationCenter.default.post(name: .customProxyStoreDidChange, object: self)\n    }\n',
        1)
    assert mutated != custom
    res = run_custom(mutated, 'mut-item7')
    assert res.returncode != 0, 'item7 reverse: swallowed write failure must fail tests'
    print(f'REVERSE OK (item7 save failure): mutated code failed with exit {res.returncode}')

# ---------- localization of new copy ----------
catalog = json.loads(read('ConcordiOS/Localizable.xcstrings'))['strings']
for key in ['network.rollbackDidNotApply', 'customProxy.saveFailed', 'intent.vpn.toggleFailed']:
    entry = catalog.get(key)
    assert entry, f'{key}: missing from Localizable.xcstrings'
    locs = entry.get('localizations', {})
    assert LANGS <= set(locs), f'{key}: missing languages {sorted(LANGS - set(locs))}'
    zh = locs['zh-Hans']['stringUnit']['value']
    want = len(re.findall(r'%@', zh))
    for lang in LANGS:
        val = locs[lang]['stringUnit']['value']
        assert val.strip(), f'{key}/{lang}: empty'
        assert len(re.findall(r'%@', val)) == want, f'{key}/{lang}: placeholder mismatch'
print('PASS: stopfix behavior, reverse checks and 7-language copy')
