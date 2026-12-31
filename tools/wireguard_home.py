"""Shared by test_wireguard_home.py and test_wireguard_home_core.py: compile the
production WireGuard code of a source tree together with test files."""
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
MODELS = ['JSONValue', 'YamlParser', 'Localization', 'NetworkRouting', 'CustomProxyStore', 'AppIdentity', 'WireGuardInjection']


def block(text, signature):
    start = text.index(signature)
    depth, end = 1, text.index('{', start) + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]


def compile_swift(source, work, tests, output, models=(), extra=''):
    """`source` is the tree under test. A tree older than the home-subnet
    question (no WireGuardHomeSubnet) compiles without WG_HOME, so the cases run
    against it and fail on behaviour, not on a missing name."""
    work.mkdir(parents=True, exist_ok=True)
    stubs = re.search(r"STUBS = '''(.*?)'''", (ROOT / 'tools/test_wireguard_import.py').read_text(encoding='utf-8'), re.S).group(1)
    confirm = (source / 'ConcordiOS/Views/Networks/WireGuardScanConfirmView.swift').read_text(encoding='utf-8')
    pure = confirm.split('// MARK: - PURE WIREGUARD UI BEGIN', 1)[1].split('// MARK: - PURE WIREGUARD UI END', 1)[0]
    (work / 'Stubs.swift').write_text(stubs, encoding='utf-8')
    (work / 'WireGuardUIPure.swift').write_text('import Foundation\n' + pure + extra, encoding='utf-8')
    store = (source / 'ConcordiOS/Models/CustomProxyStore.swift').read_text(encoding='utf-8')
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library', '-suppress-warnings', '-j4',
        *(['-D', 'WG_HOME'] if 'enum WireGuardHomeSubnet' in store else []),
        *(['-D', 'WG_RAW_CHECK'] if 'func rawWireGuardProblem(' in store else []),
        str(work / 'Stubs.swift'), str(work / 'WireGuardUIPure.swift'),
        *[str(source / 'ConcordiOS/Models' / f'{name}.swift') for name in [*MODELS, *models]],
        str(ROOT / 'tests/WireGuardHomeSupport.swift'), *[str(ROOT / 'tests' / name) for name in tests],
        '-o', str(output),
    ], check=True)
    return output
