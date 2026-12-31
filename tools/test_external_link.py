#!/usr/bin/env python3
"""wayknot:// links ask the user first; the way around it for device tests stays closed elsewhere."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory(prefix='external-link-tests-') as temporary:
    binary = Path(temporary) / 'tests'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library',
                    str(ROOT / 'ConcordiOS/Models/ExternalLink.swift'),
                    str(ROOT / 'tests/ExternalLinkTests.swift'), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

    source = (ROOT / 'ConcordiOS/Models/ExternalLink.swift').read_text(encoding='utf-8')
    for index, (label, old, new) in enumerate([
        ('a link that arrives before the screen is dropped', 'if outcome != .notShown { return outcome }', 'return outcome'),
        ('a toggle follows the status at the answer', 'return outcome == .answered(true) ? shown : nil',
         'return outcome == .answered(true) ? ExternalLink.shown(action, vpnIsOn: await vpnIsOn()) : nil'),
        ('two questions at once', 'await withCheckedContinuation { waiting.append($0) }', ''),
    ]):
        assert source.count(old) == 1, label
        path = Path(temporary) / f'mutant{index}.swift'
        path.write_text(source.replace(old, new), encoding='utf-8')
        mutant = Path(temporary) / f'mutant{index}'
        subprocess.run(['swiftc', '-suppress-warnings', '-swift-version', '5', '-parse-as-library', str(path),
                        str(ROOT / 'tests/ExternalLinkTests.swift'), '-o', str(mutant)], check=True)
        assert subprocess.run([str(mutant)], capture_output=True, timeout=30).returncode != 0, f'reverse check still passes: {label}'
        print(f'REVERSE OK ({label})')

# The app has to go through the decision above; nothing else may read the link.
app = (ROOT / 'ConcordiOS/ConcordiOSApp.swift').read_text(encoding='utf-8')
handler = app[app.index('private func handleOpenURL('):app.index('private func run(_ action: ExternalLink.Action)')]
assert 'ExternalLink.decide(url' in handler
assert 'if let agreed = await WireGuardDownloadPrompt.confirm(action) { await run(agreed) }' in handler, 'runs what was shown'
assert 'VPNPowerController' not in handler and 'settingsStore' not in handler
print('PASS: external link checks')
