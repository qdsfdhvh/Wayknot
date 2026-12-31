#!/usr/bin/env python3
"""Compile the production Foundation routing/attribution code and run its behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def block(text, signature):
    start = text.index(signature)
    depth, end = 1, text.index('{', start) + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]


with tempfile.TemporaryDirectory(prefix='concord-network-routing-') as temporary:
    directory = Path(temporary)
    binary = directory / 'network-routing-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'tests/NetworkRoutingTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

    rate_binary = directory / 'network-rate-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRateStore.swift'),
        str(ROOT / 'tests/NetworkRateStoreTests.swift'),
        '-o', str(rate_binary),
    ], check=True)
    subprocess.run([str(rate_binary)], check=True)

    # Item 3 reverse behavior check: restore the old "keep raw entries" loop
    # and verify the behavior tests fail.
    routing = (ROOT / 'ConcordiOS/Models/NetworkRouting.swift').read_text(encoding='utf-8')
    old_block = r"""            guard let normalized = normalizedUserExclusionCIDR(text) else {
                warnings.append(String(format: "network.route.invalid".l10n, text))
                continue
            }
            if seen.insert(normalized).inserted { out.append(normalized) }"""
    mutated_block = """            let key = parseBlock(text)?.text ?? text
            if seen.insert(key).inserted { out.append(text) }"""
    assert old_block in routing, 'missing item3 mutation target'
    mutated = routing.replace(old_block, mutated_block, 1)
    mutated_file = directory / 'MutatedNetworkRouting.swift'
    mutated_file.write_text(mutated, encoding='utf-8')
    mutated_binary = directory / 'mutated-routing-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(mutated_file),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'tests/NetworkRoutingTests.swift'),
        '-o', str(mutated_binary),
    ], check=True)
    result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
    assert result.returncode != 0, 'reverse check failed for item 3 exclusion normalization'
    print(f'REVERSE OK (item3 exclusion normalization): mutated code failed behavior tests with exit {result.returncode}')

    # Reverse check: without the sign-in rules the behavior tests fail.
    login_line = '            let (login, controlServer) = tailscaleLoginRules(input)\n'
    assert login_line in routing, 'missing Tailscale login mutation target'
    mutated_file.write_text(routing.replace(login_line, '            let (login, controlServer) = ([String](), [String]())\n', 1), encoding='utf-8')
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(mutated_file),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'tests/NetworkRoutingTests.swift'),
        '-o', str(mutated_binary),
    ], check=True)
    result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
    assert result.returncode != 0, 'reverse check failed for the Tailscale login rules'
    print(f'REVERSE OK (Tailscale login direct): mutated code failed behavior tests with exit {result.returncode}')

    # App and extension both look at the profile's own rules.
    app = (ROOT / 'ConcordiOS/Models/AppCore.swift').read_text(encoding='utf-8')
    tunnel = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
    assert 'profilePath: configURL.path)\n            if let mode = NetworkRouting.applyMode(plan: routing.mode' in app, 'app plan reads the profile rules'
    overlay = block(tunnel, 'private func buildApplyOverlay(')
    assert 'overlay["mode"] = mode\n        }\n        return overlay' in overlay and 'NetworkRouting.applyMode(' in overlay, \
        'every config.apply of the extension carries the picked mode'
    assert 'general.removeValue(forKey: NetworkRouting.modeChosenKey)' in tunnel, 'the app-side mark does not go to the core'
    assert 'injectableNodeNames: injectableNodeNames, profilePath: profilePath)' in tunnel, 'extension plan reads the profile rules'
    # The mode shortcut, really run: after every switch traffic must follow the chosen mode.
    intents = (ROOT / 'ConcordiOS/Models/ConcordIntents.swift').read_text(encoding='utf-8')
    settings = (ROOT / 'ConcordiOS/Models/SettingsStore.swift').read_text(encoding='utf-8')

    def run_shortcut(source, name, settings=settings):
        work = directory / name
        work.mkdir()
        (work / 'Stubs.swift').write_text((ROOT / 'tests/NetworkStoreStubs.swift').read_text(encoding='utf-8'), encoding='utf-8')
        (work / 'Shortcut.swift').write_text('\n'.join([
            'import AppIntents', 'import Foundation',
            block(settings, 'enum OutboundMode:'),
            'enum SettingsStore {\n    static func persistMode(_ mode: OutboundMode) { writeGeneralJSONMode(mode) }',
            block(settings, 'private static func writeGeneralJSONMode('), '}',
            block(source, 'enum ConcordModeChoice:'), block(source, 'struct SetOutboundModeIntent:')]), encoding='utf-8')
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library', '-suppress-warnings',
            str(work / 'Stubs.swift'), str(work / 'Shortcut.swift'),
            *[str(ROOT / f'ConcordiOS/Models/{model}.swift') for model in [
                'JSONValue', 'YamlParser', 'AppIdentity', 'WireGuardInjection', 'Localization',
                'NetworkRouting', 'TailnetDevices', 'TailnetLoginFlow', 'NetworkStore']],
            str(ROOT / 'tests/ModeShortcutTests.swift'), '-o', str(work / 'tests'),
        ], check=True)
        return subprocess.run([str(work / 'tests')], capture_output=True, text=True, timeout=60)

    result = run_shortcut(intents, 'shortcut')
    print(result.stdout + result.stderr, end='')
    assert result.returncode == 0, 'mode shortcut'
    # Reverse check: the rules not sent, or the pick not recorded (build 10), is caught.
    mark = '        general[NetworkRouting.modeChosenKey] = true\n'
    for label, old, new in [('rules not sent', 'if resendRules {', 'if false {'), ('pick not recorded', mark, '')]:
        assert old in intents + settings, f'missing shortcut mutation target: {label}'
        result = run_shortcut(intents.replace(old, new, 1), label.replace(' ', '-'), settings.replace(old, new, 1))
        assert result.returncode != 0, f'reverse check failed for the shortcut: {label}'
        print(f'REVERSE OK (shortcut, {label}): {result.stderr.strip()}')

    view = (ROOT / 'ConcordiOS/Views/NetworkSettingsView.swift').read_text(encoding='utf-8')
    assert 'NetworkRouting.normalizedUserExclusionCIDR(value) != nil' in view, 'settings view uses shared exclusion parser'

