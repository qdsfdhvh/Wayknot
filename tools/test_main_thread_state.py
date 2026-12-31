#!/usr/bin/env python3
"""State that pages observe, and alerts, change on the main thread only.

An async function that belongs to no actor runs on a background thread, also when
the main actor calls it. This reads the sources and reports such functions of
ObservableObject classes that write @Published state (directly or through a plain
method), presents of UIKit, and changes to shared stores."""
from pathlib import Path
import re

APP = Path(__file__).resolve().parents[1] / 'ConcordiOS'
TYPE = re.compile(r'^((?:[ \t]*@\w+(?:\([^)\n]*\))?[ \t\n]+)*)[ \t]*(?:(?:public|final|private|fileprivate) )*'
                  r'(class|struct|enum|actor|extension) ([\w.]+)([^{\n]*)\{', re.M)
UI = re.compile(r'UIAlertController\(|\.present\(|UIApplication\.shared')
WRITE = r'(?:\[[^\]\n]*\]|\.\w+)*\s*(?:[+-]?=(?!=)|\.(?:append|insert|remove\w*)\()'


def block(text: str, start: int) -> tuple[int, int]:
    opening = text.index('{', start)
    depth = 0
    for index in range(opening, len(text)):
        depth += (text[index] == '{') - (text[index] == '}')
        if depth == 0:
            return opening, index
    return opening, len(text)


def on_main(body: str, position: int) -> bool:
    """Inside MainActor.run, a @MainActor task or DispatchQueue.main."""
    openings = []
    for index, char in enumerate(body[:position]):
        if char == '{':
            line_end = body.find('\n', index)
            openings.append(body[body.rfind('\n', 0, index) + 1:line_end if line_end > 0 else None])
        elif char == '}' and openings:
            openings.pop()
    return any('MainActor' in line or 'DispatchQueue.main' in line for line in openings)


def functions(text: str, start: int, end: int):
    for match in re.finditer(r'\bfunc (\w+)', text[start:end]):
        at = start + match.start()
        try:
            opening, closing = block(text, at)
        except ValueError:
            continue
        attributes = text[text.rfind('\n\n', 0, at) + 1:at].split('}')[-1]
        yield match.group(1), at, '@MainActor' in attributes, ' async' in text[at:opening], text[opening:closing]


def problems(sources: dict[str, str]) -> list[str]:
    sources = {name: re.sub(r'//[^\n]*', '', text) for name, text in sources.items()}
    found, stores, bodies = [], {}, []
    for name, text in sources.items():
        types = [(match, *block(text, match.end() - 1)) for match in TYPE.finditer(text)]
        for match, start, end in types:
            if match.group(2) == 'class' and 'ObservableObject' in match.group(4) and '@MainActor' not in match.group(1):
                published = set(re.findall(r'@Published\s+(?:(?:private|fileprivate|private\(set\))\s+)*var\s+(\w+)', text[start:end]))
                stores[match.group(3)] = (published, list(functions(text, start, end)), name)
        for function in functions(text, 0, len(text)):
            around = [match for match, start, end in types if start < function[1] < end]
            isolated = function[2] or any('@MainActor' in match.group(1) or match.group(2) == 'actor'
                                          or re.search(r'\b(View|ViewModifier|App)\b', match.group(4)) for match in around)
            if function[3] and not isolated:
                bodies.append((name, function))
    writers = {}
    for store, (published, members, _) in stores.items():
        def writes(body: str) -> set[str]:
            return {field for field in published for hit in re.finditer(r'(?<![\w.])(?:self\??\.)?' + field + WRITE, body)
                    if not re.search(r'\b(?:let|var) ' + field + r'\b', body[:hit.end()]) and not on_main(body, hit.start())}
        direct = {member for member, _, main, waits, body in members if not main and not waits
                  and (writes(body) or 'objectWillChange.send' in body)}
        writers[store] = direct
        for member, _, main, waits, body in members:
            if main or not waits:
                continue
            calls = {f'{call}()' for call in direct for hit in re.finditer(r'(?<![\w.])(?:self\.)?' + call + r'\(', body)
                     if not on_main(body, hit.start())}
            for what in sorted(writes(body) | calls):
                found.append(f'{store}.{member}: {what}')
    for name, (function, _, _, _, body) in bodies:
        if any(not on_main(body, hit.start()) for hit in UI.finditer(body)):
            found.append(f'{name} {function}: shows something')
        shared = dict(re.findall(r'let (\w+) = (\w+)\.shared\b', body))
        for hit in re.finditer(r'\b(\w+)(\.shared)?\.(\w+)\(', body):
            store = hit.group(1) if hit.group(2) else shared.get(hit.group(1))
            if hit.group(3) in writers.get(store, ()) and not on_main(body, hit.start()):
                found.append(f'{name} {function}: {store}.{hit.group(3)}()')
    return sorted(set(found))


sources = {str(path.relative_to(APP)): path.read_text(encoding='utf-8') for path in APP.rglob('*.swift')}
assert not problems(sources), 'changed off the main thread:\n' + '\n'.join(problems(sources))
print(f'PASS: {len(sources)} files change observed state on the main thread')

for path, new, old, expected in [
    ('Models/TunnelManager.swift', '    @MainActor\n    private func waitForStableStatus(', '    private func waitForStableStatus(', 'TunnelManager.waitForStableStatus'),
    ('Models/ClashProviderStore.swift', '    @MainActor\n    func downloadContent(', '    func downloadContent(', 'ClashProviderStore.downloadContent'),
    ('Models/MitmModuleStore.swift', 'await MainActor.run { [written] in', 'do {', 'MitmModuleStore.materializeInlineResourcesForEnabledModules'),
    ('Models/FlClashBackup.swift', '    @MainActor\n    private static func applyRows(\n        _ data: FlClashBackupData,\n        extras: BackupExtras?,\n        strategy: BackupStore.RestoreStrategy,\n        container: URL) throws -> Outcome {\n', '    private static func applyRows(\n        _ data: FlClashBackupData,\n        extras: BackupExtras?,\n        strategy: BackupStore.RestoreStrategy,\n        container: URL) async throws -> Outcome {\n', 'OverrideStore.replaceScope()'),
    ('ConcordiOSApp.swift', '@MainActor\nenum WireGuardDownloadPrompt', 'enum WireGuardDownloadPrompt', 'shows something'),
]:
    assert sources[path].count(new) == 1, path
    reported = problems({**sources, path: sources[path].replace(new, old)})
    assert any(expected in line for line in reported), f'reverse check: {expected} not in {reported}'
    print(f'REVERSE OK ({expected})')
