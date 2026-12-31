#!/usr/bin/env python3
"""Compile NetworkStore with small Foundation stubs and run its mutation/rollback tests."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

STUBS = (ROOT / 'tests/NetworkStoreStubs.swift').read_text(encoding='utf-8')

with tempfile.TemporaryDirectory(prefix='concord-network-store-') as temporary:
    directory = Path(temporary)
    stubs = directory / 'Stubs.swift'
    stubs.write_text(STUBS, encoding='utf-8')
    binary = directory / 'network-store-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(stubs),
        str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
        str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
        str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
        str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/TailnetDevices.swift'),
        str(ROOT / 'ConcordiOS/Models/TailnetLoginFlow.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkStore.swift'),
        str(ROOT / 'tests/NetworkStoreTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

    # Reverse behavior checks for items 3 and 4: restore each old bug and
    # verify the same behavior tests fail.
    store_source = (ROOT / 'ConcordiOS/Models/NetworkStore.swift').read_text(encoding='utf-8')
    mutations = [
        ('item3 real failure mistaken for cancel',
         '''            if isUserStopCancellation(error, control: control, generation: stopGeneration) {
                // Only a real cancellation (user stop) keeps the new setting''',
         '''            if control.userStopGeneration != stopGeneration {
                // old bug: generation change hid real failures'''),
        ('item3 rollback restart after user stop',
         '''                        } else if mayRestart {
                            // Never start the VPN again for a rollback after
                            // the user already disconnected.
                            try await control.start(since: stopGeneration)''',
         '''                        } else {
                            try await control.start()'''),
        ('item3 cancelled rollback reported as success/message',
         '''            if rollbackCancelled {
                let combined = String(format: "network.rollbackDidNotApply".l10n, original)''',
         '''            if false {
                let combined = String(format: "network.rollbackDidNotApply".l10n, original)'''),
        ('item4 backup restore keeps the old connection',
         'control: control, restartForMesh: true, startIfStopped: false)',
         'control: control, restartForMesh: false, startIfStopped: false)'),
        ('hot apply user stop + tunnel unavailable not cancelled',
         '''                if control.userStopGeneration != hotGeneration,
                   control.isTunnelUnavailable(error) {
                    throw NetworkTunnelControlError.userStopCancelled
                }
                throw NetworkStoreError.applyFailed(error.localizedDescription)''',
         '                throw NetworkStoreError.applyFailed(error.localizedDescription)'),
        ('core rejection treated as user cancel',
         'return control.userStopGeneration != generation && control.isTunnelUnavailable(error)',
         'return control.userStopGeneration != generation'),
        ('unchanged mesh refresh republishes everything (old code)',
         '''                let meshChanged = meshStatus != latest
                if meshChanged { meshStatus = latest }
                if knownChanged || meshChanged { rebuildStates() }''',
         '''                meshStatus = latest
                rebuildStates()'''),
        ('unchanged mesh refresh still queues and publishes labels',
         'if meshStatus == latest,', 'if false, meshStatus == latest,'),
        ('answer from before logout restores old devices',
         """.clearingStaleSessionData()
            guard session == meshSession else { return }""", '.clearingStaleSessionData()'),
        ('rollback brings back cleared devices',
         'if snapshot.meshSession == meshSession { meshStatus = snapshot.meshStatus }',
         'meshStatus = snapshot.meshStatus'),
    ]
    def reverse_check(item):
        index, (label, old, new) = item
        assert old in store_source, f'missing mutation target for {label}'
        mutated = store_source.replace(old, new, 1)
        if label.startswith('answer from before logout'):
            # The same check inside the queue would hide the missing one.
            mutated = mutated.replace('guard session == meshSession else { return }\n                let oldKnown', 'let oldKnown', 1)
        if label.startswith('unchanged mesh refresh republishes'):
            mutated = mutated.replace('if meshStatus == latest,', 'if false, meshStatus == latest,', 1)
        mutated_file = directory / f'MutatedNetworkStore{index}.swift'
        mutated_file.write_text(mutated, encoding='utf-8')
        mutated_binary = directory / f'mutated-network-store-tests-{index}'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(stubs),
            str(ROOT / 'ConcordiOS/Models/JSONValue.swift'),
            str(ROOT / 'ConcordiOS/Models/YamlParser.swift'),
            str(ROOT / 'ConcordiOS/Models/AppIdentity.swift'),
            str(ROOT / 'ConcordiOS/Models/WireGuardInjection.swift'),
            str(ROOT / 'ConcordiOS/Models/Localization.swift'),
            str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
            str(ROOT / 'ConcordiOS/Models/TailnetDevices.swift'),
            str(ROOT / 'ConcordiOS/Models/TailnetLoginFlow.swift'),
            str(mutated_file),
            str(ROOT / 'tests/NetworkStoreTests.swift'),
            '-o', str(mutated_binary),
        ], check=True)
        result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
        assert result.returncode != 0, f'reverse check failed for {label}'
        return (f'REVERSE OK ({label}): mutated code failed behavior tests with exit {result.returncode}')
    with ThreadPoolExecutor(4) as pool:
        for line in pool.map(reverse_check, enumerate(mutations)):
            print(line)

    # The four catch paths must classify cancellation by error, not by generation.
    for signature, next_marker in [
        ('func tailscaleConfigurationChanged(', '// MARK: Routing plan'),
        ('private func applyMutation(', '/// Returns true when the tunnel'),
        ('private func reconcileRouteExclusionsLocked(', '/// Must only be called from inside'),
        ('private func reconnectForRouteExclusionsLocked(', 'private func tunnelControl('),
    ]:
        block = store_source[store_source.index(signature):store_source.index(next_marker, store_source.index(signature))]
        assert 'isUserStopCancellation(error' in block, f'{signature} must classify cancellation by error + generation'
        assert 'userStoppedBeforeRollback' in block or 'userStopGeneration != stopGeneration' not in block, \
            f'{signature} must not decide rollback by generation alone'
    assert 'control.userStopGeneration != hotGeneration,\n                   control.isTunnelUnavailable(error)' in store_source
    assert 'catch let error as TunnelError' in store_source and 'NetworkTunnelControlError.tunnelUnavailable' in store_source
    assert 'catch let error as URLError' in store_source
    print('PASS: cancellation classification covers all four catch paths + hot-apply typed translation')

    # App-memory regression guards (2026-12-30 2.9 GB incident):
    # the tunnel start window must block AppCore, full app cores must
    # shut down on connecting/reasserting/connected, local-proxy probe
    # sessions must be shared, and the 300 MB / 5 s diagnostic wired.
    tunnel_src = (ROOT / 'ConcordiOS/Models/TunnelManager.swift').read_text(encoding='utf-8')
    appcore_src = (ROOT / 'ConcordiOS/Models/AppCore.swift').read_text(encoding='utf-8')
    traffic_src = (ROOT / 'ConcordiOS/Models/TrafficStore.swift').read_text(encoding='utf-8')
    controller_src = (ROOT / 'ConcordiOS/Models/TunnelController.swift').read_text(encoding='utf-8')
    app_src = (ROOT / 'ConcordiOS/ConcordiOSApp.swift').read_text(encoding='utf-8')
    log_src = (ROOT / 'ConcordiOS/Models/LogStore.swift').read_text(encoding='utf-8')
    assert 'startWindow.begin()' in tunnel_src and 'var blocksAppCore' in tunnel_src
    assert 'guard !TunnelManager.shared.blocksAppCore else' in appcore_src
    assert 'if new == .connecting || new == .reasserting' in tunnel_src
    assert 'AppCore.shared.isRunning && !AppCore.shared.isBareSession' in tunnel_src
    assert 'private static let outboundProxySession: URLSession' in traffic_src
    assert 'let proxySession = URLSession(configuration' not in traffic_src
    assert 'private static let loopbackSession = makeSession' in controller_src
    assert 'try await makeSession(timeoutSeconds:' not in controller_src and 'let session = URLSession(configuration: config)' not in traffic_src
    assert 'MemorySpikeDiagnostics.configureContext' in app_src and 'MemorySpikeDiagnostics.start()' in app_src
    assert '300 * 1024 * 1024' not in appcore_src and 'recordMemorySpikeDiagnostic' in appcore_src
    assert 'MemorySpikeDiagnostics.lastText()' in log_src
    print('PASS: app-memory guards (start-window AppCore block, shared sessions, spike diagnostic)')
