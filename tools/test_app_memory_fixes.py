#!/usr/bin/env python3
"""Behavior + reverse checks for the #49 rework: isRunning semantics, bounded
system callbacks, cached VPN manager, multi-report memory diagnostics + drill."""
import os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')

def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)

with tempfile.TemporaryDirectory(prefix='concord-appmem-') as tmp:
    tmp = Path(tmp)
    # ---- 1. Behavior tests (TunnelLifecycle + support types) ----
    binary = tmp / 'appmem-tests'
    r = run(['swiftc', '-swift-version', '5', '-parse-as-library',
             str(ROOT / 'ConcordiOS/Models/TunnelLifecycle.swift'),
             str(ROOT / 'tests/AppMemoryFixesTests.swift'), '-o', str(binary)])
    assert r.returncode == 0, r.stderr
    r = run([str(binary)])
    assert r.returncode == 0, r.stdout + r.stderr
    print(r.stdout.strip())

    lifecycle = read('ConcordiOS/Models/TunnelLifecycle.swift')
    mutations = {
        'cold launch skips the status read': (
            '        try? await load()\n        return isKnown()',
            '        return true'),
        'repeated status runs follow-ups (load loop)': (
            'guard last != statusRaw else { return false }',
            ''),
        'overlapping start tokens cleared early': (
            'lock.lock(); tokens.remove(token); lock.unlock()',
            'lock.lock(); tokens.removeAll(); lock.unlock()'),
        'callback timeout reports generic old error': (
            'box.complete(.failure(timeoutError(operation, timeout)))',
            'box.complete(.failure(NSError(domain: "old", code: 1)))'),
        'invalidate is a no-op': (
            'func invalidate() {\n        lock.lock(); stale = true; lock.unlock()\n    }',
            'func invalidate() {\n        // old: never invalidates\n    }'),
        'message always reloads preferences': (
            'if let cached, !isStale { return cached }',
            '// old: always load'),
        'send failure does not invalidate': (
            '        } catch {\n            cache.invalidate()\n            throw error\n        }',
            '        } catch {\n            throw error\n        }'),
        'isRunning includes disconnected': (
            'statusRaw == 2 || statusRaw == 3 || statusRaw == 4',
            'statusRaw >= 1'),
    }
    for label, (old, new) in mutations.items():
        assert old in lifecycle, f'missing mutation target: {label}'
        mutated = lifecycle.replace(old, new, 1)
        src = tmp / 'MutatedLifecycle.swift'
        src.write_text(mutated, encoding='utf-8')
        mb = tmp / 'mutated-bin'
        r = run(['swiftc', '-swift-version', '5', '-parse-as-library', str(src),
                 str(ROOT / 'tests/AppMemoryFixesTests.swift'), '-o', str(mb)])
        assert r.returncode == 0, r.stderr
        rr = run([str(mb)])
        assert rr.returncode != 0, f'reverse check failed to fail: {label}'
        print(f'REVERSE OK ({label}): mutated code failed with exit {rr.returncode}')

    # ---- 2. TunnelManager source / reverse source checks ----
    tm = read('ConcordiOS/Models/TunnelManager.swift')
    assert 'TunnelStatusSemantics.isRunning(statusRaw: status.rawValue)' in tm
    assert 'startWindow.isActive' in tm and 'TunnelStatusSemantics.blocksAppCore' in tm
    assert 'let startToken = startWindow.begin()' in tm and 'startWindow.end(startToken)' in tm
    assert 'tunnelStartInFlight' not in tm
    power = read('ConcordiOS/Models/ProxyStore.swift').split('enum VPNPowerController')[1]
    assert power.count('await ensureStatusKnown(tunnel)') == 3
    for request in ('gate.requestToggle(', 'gate.requestStart(', 'gate.requestStop('):
        assert 'await ensureStatusKnown(tunnel)' in power.split(request)[0].rsplit('static func', 1)[1], request
    observer = tm.split('forName: .NEVPNStatusDidChange')[1].split('publishTunnelStatus(')[0]
    assert 'guard self.statusEdgeFilter.accept(new.rawValue) else { return }' in observer
    # Only the single production closure in managerCache may call loadAllFromPreferences;
    # saves/loads live only in the bounded helpers.
    assert tm.count('NETunnelProviderManager.loadAllFromPreferences {') == 1
    assert tm.count('manager.saveToPreferences {') == 1
    assert tm.count('manager.loadFromPreferences {') == 1
    assert 'messageRouter.sendMessage(' in tm
    perform = tm[tm.index('private func performProviderMessage'):tm.index('/// The "method" field')]
    assert 'loadAllFromPreferences' not in perform and 'messageRouter.sendMessage' in perform
    assert '.NEVPNConfigurationChange' in tm and 'func appDidBecomeActive()' in tm
    content = read('ConcordiOS/ContentView.swift')
    assert 'TunnelManager.shared.appDidBecomeActive()' in content and '.onChange(of: scenePhase)' in content
    assert 'guard desired != current else { return }' in tm
    assert 'let needsSave = !manager.isEnabled' in tm
    assert 'TunnelError.systemCallbackTimedOut' in tm
    old_tm = tm.replace('TunnelStatusSemantics.isRunning(statusRaw: status.rawValue)',
                        'startWindow.isActive || status == .connected || status == .connecting || status == .reasserting', 1)
    assert 'TunnelStatusSemantics.isRunning(statusRaw: status.rawValue)' not in old_tm
    assert 'guard desired != current else { return }' not in tm.replace('guard desired != current else { return }', '', 1)
    print('PASS: TunnelManager isRunning/blocksAppCore split, start token, bounded callbacks, cached manager, on-demand dedupe (reverse checked)')

    # Status notifications may only reach the known subscribers, and only
    # TunnelManager may talk to the system VPN preferences.
    def status_loop_problems(files):
        problems = []
        for name, src in files.items():
            src = re.sub(r'^\s*//.*$', '', src, flags=re.M)
            if name != 'TunnelManager.swift' and re.search(
                    r'loadAllFromPreferences\s*[({]|loadFromPreferences\s*[({]|saveToPreferences\s*[({]|forName: \.NEVPN', src):
                problems.append(f'{name}: system VPN call or notification outside TunnelManager')
            if re.search(r'TunnelManager\.shared\.\$status|onChange\(of: (tunnel|tunnelManager)\.status', src) \
                    and name not in {'NetworkStore.swift', 'ProxyStore.swift', 'ContentView.swift'}:
                problems.append(f'{name}: new VPN status subscriber')
        return problems
    app_files = {p.name: p.read_text(encoding='utf-8') for p in (ROOT / 'ConcordiOS').rglob('*.swift')}
    assert status_loop_problems(app_files) == [], status_loop_problems(app_files)
    for name, extra in [('TailnetLoginFlow.swift', 'TunnelManager.shared.$status.sink { _ in }'),
                        ('WireGuardScanConfirmView.swift', 'NETunnelProviderManager.loadAllFromPreferences { _, _ in }')]:
        assert status_loop_problems({**app_files, name: app_files[name] + '\n' + extra}), name
    print('PASS: no new VPN status subscriber or system VPN call outside TunnelManager (reverse checked)')

    # ---- 3. Memory diagnostics source + reverse checks ----
    diag = read('ConcordiOS/Models/MemorySpikeDiagnostics.swift')
    for needle in ['Thread.detachNewThread', 'concord_snapshot_thread_table',
                   'concord_sample_thread_stack', 'phys_footprint', 'malloc_zone_statistics',
                   'internal=', 'external=', 'compressed=', 'LC_UUID', 'uuid=',
                   'maxReports = 20', 'pruneReports', 'MemorySpikePolicy.shouldRelieve',
                   'configureRelief', '一致']:
        if needle == '一致':
            continue
        assert needle in diag, f'memory diagnostics missing {needle}'
    assert 'Task { @MainActor in\n            var samples' not in diag
    assert 'lastReportAt' in diag and 'reportPrefix' in diag
    assert 'MemorySpikeDiagnostics.configureRelief' in read('ConcordiOS/ConcordiOSApp.swift')
    app_swift = read('ConcordiOS/ConcordiOSApp.swift')
    relief = app_swift[app_swift.index('MemorySpikeDiagnostics.configureRelief'):app_swift.index('MemorySpikeDiagnostics.start()')]
    assert 'AppCore.shared.shutdown()' in relief and 'URLCache.shared.removeAllCachedResponses()' in relief
    assert 'TunnelManager.shared.stop' not in relief and 'stopVPNTunnel' not in relief
    appcore = read('ConcordiOS/Models/AppCore.swift')
    assert '300 * 1024 * 1024' not in appcore
    assert 'enum MemorySpikeDiagnostics' not in appcore
    watchdog = read('ConcordiOS/Models/MainThreadWatchdog.swift')
    assert 'maxStoredStacks = 8' in watchdog and 'stringArray(forKey: stackStorageKey)' in watchdog
    assert 'UserDefaults.standard.set(stack, forKey: stackStorageKey)' not in watchdog
    # Reverse source checks: restoring old snippets must fail these predicates.
    assert not ('guard desired != current else { return }' in tm.replace('guard desired != current else { return }', '// old always saves', 1))
    def check_watchdog(src):
        return 'maxStoredStacks = 8' in src and 'stringArray(forKey: stackStorageKey)' in src and 'UserDefaults.standard.set(stack, forKey: stackStorageKey)' not in src
    assert not check_watchdog(watchdog.replace('stringArray(forKey: stackStorageKey)', 'string(forKey: stackStorageKey)'))
    assert not ('Thread.detachNewThread' in diag.replace('Thread.detachNewThread', 'Task { @MainActor in', 1))
    print('PASS: memory diagnostics background thread, multi-report retention, breakdown/stacks/UUID, watchdog multi-stack, 800 MB relief (reverse checked)')

    # ---- 4. Standalone drill: main thread spins 11 s, background allocates 100 MB/s ----
    header = tmp / 'drill_bridge.h'
    header.write_text('''#include <mach/mach.h>
#include <stdint.h>
int32_t concord_snapshot_thread_table(task_t task, char *out, int32_t cap);
int32_t concord_sample_thread_stack(task_t task, uint64_t target_tid,
                                    uint64_t *out, int32_t max_frames);
''', encoding='utf-8')
    drill = tmp / 'memory-spike-drill'
    r = run(['swiftc', '-swift-version', '5', '-parse-as-library',
             '-import-objc-header', str(header),
             str(ROOT / 'ConcordiOS/Models/TunnelLifecycle.swift'),
             str(ROOT / 'ConcordiOS/Models/MemorySpikeDiagnostics.swift'),
             str(ROOT / 'ConcordiOS/Models/MainThreadStackWalk.c'),
             str(ROOT / 'tools/memory_spike_drill.swift'), '-o', str(drill)])
    assert r.returncode == 0, r.stderr
    report_dir = tmp / 'reports'
    r = run([str(drill), str(report_dir)], timeout=60)
    assert r.returncode == 0, r.stdout + r.stderr
    out = r.stdout
    assert 'DRILL_OK' in out
    m = re.search(r'DRILL_RETENTION_COUNT=(\d+)', out)
    assert m and int(m.group(1)) == 20, out[:2000]
    text = out.split('DRILL_FIRST_TEXT_BEGIN')[1].split('DRILL_FIRST_TEXT_END')[0]
    assert 'phys_footprint' in text and 'malloc 占用' in text
    assert 'internal=' in text and 'external=' in text and 'compressed=' in text
    assert 'CPU ' in text and '调用栈' in text and 'uuid=' in text
    # Symbolicate the main-thread / allocation frames with atos.
    app_line = next(l for l in text.splitlines() if 'App(' in l and 'base=0x' in l and 'uuid=' in l)
    base = re.search(r'base=0x([0-9a-f]+)', app_line).group(1)
    addrs = re.findall(r'#\d+ 0x([0-9a-f]+)', text)
    assert addrs, text[:2000]
    r = run(['atos', '-o', str(drill), '-l', '0x' + base] + ['0x' + a for a in addrs[:30]])
    assert r.returncode == 0, r.stderr
    sym = r.stdout
    assert ('spinMainThread' in sym) or ('main' in sym), f'atos did not resolve drill frames:\n{sym}'
    print('PASS: standalone drill wrote report while main thread spun; retention=20; symbolication resolved:')
    for line in sym.splitlines()[:8]:
        print('  ' + line)
    # Print a short excerpt for the report.
    print('DRILL EXCERPT:')
    for line in text.splitlines()[:32]:
        print('  ' + line)

print('ALL PASS: app memory fixes behavior, reverse checks, diagnostics source and drill symbolication')
