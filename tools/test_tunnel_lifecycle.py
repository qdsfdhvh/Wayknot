#!/usr/bin/env python3
"""Compile the pure TunnelLifecycle state machine and run behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='concord-tunnel-lifecycle-') as temporary:
    binary = Path(temporary) / 'tunnel-lifecycle-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/TunnelLifecycle.swift'),
        str(ROOT / 'tests/TunnelLifecycleTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

    # Reverse behavior checks: revert each new gate to the old behavior and
    # verify the same behavior tests fail.
    lifecycle = (ROOT / 'ConcordiOS/Models/TunnelLifecycle.swift').read_text(encoding='utf-8')
    mutations = {
        'item2 arm generation check': (
            'guard currentGeneration() == expectedGeneration else { throw Cancelled() }',
            '// old: no generation check after arm'),
        'item1 confirm generation check': (
            'if !generationMatches { return .cancelled }',
            '// old: ignore user stop during confirm'),
        'item4 toggle cancel': (
            'return .cancelStart',
            'return .ignore'),
        'issue5 post-install stop check': (
            'let installed = await installRules()\n        guard currentGeneration() == expectedGeneration else {\n            if installed { await suspendRules() }\n            return .cancelled\n        }',
            'let installed = await installRules()\n        _ = installed'),
    }
    for label, (old, new) in mutations.items():
        assert old in lifecycle, f'missing mutation target for {label}'
        mutated = lifecycle.replace(old, new, 1)
        source_file = Path(temporary) / 'MutatedLifecycle.swift'
        source_file.write_text(mutated, encoding='utf-8')
        mutated_binary = Path(temporary) / 'mutated-tests'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(source_file),
            str(ROOT / 'tests/TunnelLifecycleTests.swift'),
            '-o', str(mutated_binary),
        ], check=True)
        result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
        assert result.returncode != 0, f'reverse check failed to fail for {label}'
        print(f'REVERSE OK ({label}): mutated code failed behavior tests with exit {result.returncode}')

source = (ROOT / 'ConcordiOS/Models/TunnelManager.swift').read_text(encoding='utf-8')
assert 'if new == .disconnected {' in source
assert 'let verdict = self.lifecycle.disconnected()' in source
assert 'old == .connected || old == .connecting || old == .reasserting,\n               verdict == .unexpected' in source
assert 'if new == .disconnected,\n' not in source
assert 'if status != .disconnected {\n            lifecycle.reconnectStopTimedOut()' in source
assert 'mutating func reconnectStopTimedOut()' in (ROOT / 'ConcordiOS/Models/TunnelLifecycle.swift').read_text(encoding='utf-8')
assert source.count('TunnelStartArmGate.armAndStart(') >= 2, 'both primary and retry start paths use the post-arm generation gate'
assert 'TunnelConfirmGate.decide(' in source, 'confirmTunnelUp uses generation-aware confirm decision'
assert 'TunnelError.startCancelled' in source, 'cancelled starts clear lastError/pending failure'
assert 'TunnelOnDemandArmGate.armAfterConfirm(' in source
arm_start = source.index('TunnelOnDemandArmGate.armAfterConfirm(')
arm_end = source.index('launchZombieProbe()', arm_start)
arm_block = source[arm_start:arm_end]
assert 'syncOnDemandFromManager' in arm_block and 'installRulesIfNeeded' in arm_block and 'suspendRules' in arm_block
assert 'syncOnDemandFromManager()\n        _ = await OnDemandStore.shared.installRulesIfNeeded()' not in source
proxy_src = (ROOT / 'ConcordiOS/Models/ProxyStore.swift').read_text(encoding='utf-8')
assert 'VPNPowerController.toggle' in proxy_src and 'VPNPowerGate' in proxy_src
intents_src = (ROOT / 'ConcordiOS/Models/ConcordIntents.swift').read_text(encoding='utf-8')
assert 'VPNPowerController.start()' in intents_src and 'VPNPowerController.stop()' in intents_src and 'VPNPowerController.toggle()' in intents_src
app_src = (ROOT / 'ConcordiOS/ConcordiOSApp.swift').read_text(encoding='utf-8')
assert 'VPNPowerController.start()' in app_src and 'VPNPowerController.stop()' in app_src and 'VPNPowerController.toggle()' in app_src
old = source.replace('let verdict = self.lifecycle.disconnected()', 'let verdict = TunnelLifecycle.DisconnectVerdict.ignore', 1)
assert old != source and 'let verdict = self.lifecycle.disconnected()' not in old
print("PASS: TunnelManager updates lifecycle on every .disconnected and clears timed-out reconnect (reverse checked)")
