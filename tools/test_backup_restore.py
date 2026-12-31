#!/usr/bin/env python3
"""Back up, change everything, restore, compare — with the app's real code, built for Mac Catalyst.

Also restores a hand-made old FlClash backup and refuses damaged ones. Everything runs in a
temporary home and a temporary App Group folder; all data is made up."""
from concurrent.futures import ThreadPoolExecutor
import io
import json
import os
from pathlib import Path
import platform
import re
import sqlite3
import struct
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'ConcordiOS/Models'
STUB = '''#include "ConcordFFI.h"
int32_t concord_ios_start(void) { return -1; }
uint64_t concord_ios_open_session(ConcordIOSDeliver d, void *c, ConcordIOSRelease r) { return 0; }
int32_t concord_ios_send(uint64_t s, const uint8_t *d, size_t l) { return 0; }
void concord_ios_close_session(uint64_t s) {}
'''


def build(folder: Path, edit=lambda name, text: text) -> Path:
    """The tests with the app's models; `edit` may change a model, for reverse checks."""
    sources = folder / 'src'
    sources.mkdir()
    for model in MODELS.glob('*.swift'):
        text = edit(model.name, model.read_text(encoding='utf-8'))
        if model.name == 'NetworkStore.swift':
            assert text.count('static let shared = NetworkStore()') == 1
            text = text.replace('static let shared = NetworkStore()', 'static let shared = NetworkStore(tunnelControl: FakeTunnel.shared)')
        text = text.replace('containerURL(forSecurityApplicationGroupIdentifier:', 'testContainer(group:').replace('FileManager.default.temporaryDirectory', 'FileManager.default.testTemporary')
        text = text.replace('files.temporaryDirectory', 'files.testTemporary')
        (sources / model.name).write_text(text.replace('UserDefaults.standard', 'testDefaults'), encoding='utf-8')
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    target = f'{platform.machine()}-apple-ios17.0-macabi'
    objects = []
    (folder / 'stub.c').write_text(STUB, encoding='utf-8')
    for source in [folder / 'stub.c', MODELS / 'MainThreadStackWalk.c']:
        objects.append(folder / f'{source.stem}.o')
        subprocess.run(['xcrun', 'clang', '-w', '-target', target, '-isysroot', sdk, '-I', str(ROOT / 'ConcordiOS'),
                        '-c', str(source), '-o', str(objects[-1])], check=True)
    support = f'{sdk}/System/iOSSupport'
    binary = folder / 'backup-tests'
    result = subprocess.run(
        ['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library', '-wmo', '-num-threads', '4', '-suppress-warnings', '-target', target, '-sdk', sdk,
         '-Fsystem', f'{support}/System/Library/Frameworks', '-I', f'{support}/usr/lib/swift', '-L', f'{support}/usr/lib/swift',
         '-import-objc-header', str(ROOT / 'ConcordiOS/ConcordFFI.h'), '-module-name', 'BackupTests',
         *map(str, sorted(sources.glob('*.swift'))), str(ROOT / 'tests/BackupRestoreTests.swift'), str(ROOT / 'tests/RestoreSafetyTests.swift'), *map(str, objects),
         '-lsqlite3', '-o', str(binary)], capture_output=True, text=True)
    if result.returncode:
        sys.exit('\n'.join(line for line in result.stderr.splitlines() if '.swift:' in line and 'error:' in line)[:6000] or result.stderr[-3000:])
    return binary


def zipped(entries: dict, method=zipfile.ZIP_DEFLATED) -> bytes:
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w', method) as archive:
        for name, data in entries.items():
            archive.writestr(name, data)
    return out.getvalue()


def old_backup(override_dns: bool) -> dict:
    """What the old FlClash app writes: its config, its database, a profile file."""
    source = (MODELS / 'FlClashBackup.swift').read_text(encoding='utf-8')
    ddl = source.split('enum FlClashDDL {', 1)[1].split('// MARK: - Decoded snapshot', 1)[0]
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / 'database.sqlite'
        db = sqlite3.connect(path)
        for statement in re.findall(r'"""\s*(CREATE TABLE.*?)\s*"""', ddl, re.S):
            db.execute(statement)

        def insert(table: str, **values):
            """Fill the columns a row must have with something neutral."""
            row = {column[1]: 0 if column[2] == 'INTEGER' else '' for column in db.execute(f'PRAGMA table_info("{table}")')
                   if column[3] and column[4] is None}
            row.update(values)
            db.execute('INSERT INTO "%s" (%s) VALUES (%s)' % (
                table, ','.join(f'"{key}"' for key in row), ','.join('?' * len(row))), list(row.values()))

        insert('profiles', id=7001, type='url', label='Old phone', url='https://old.example.org/sub', extend_type='standard',
               auto_update=1, auto_update_duration_millis=86400000, selected_map='{}', unfold_set='[]')
        insert('rules', id=7101, rule_action='DOMAIN', content='old.example.org', rule_target='DIRECT')
        insert('custom_proxies', id=7201, definition=json.dumps(
            {'name': 'old-ss', 'type': 'ss', 'server': '192.0.2.20', 'port': 8388, 'cipher': 'aes-128-gcm', 'password': 'p'}))
        db.execute('PRAGMA user_version = 27')
        db.commit()
        db.close()
        database = path.read_bytes()
    config = {'version': 1, 'currentProfileId': 7001, 'overrideDns': override_dns,
              'tailscale': {'enable': False, 'hostname': 'old-phone'},
              'appSettingProps': {'dashboardWidgets': ['networkSpeed', 'outboundMode']},
              'patchClashConfig': {'mixed-port': 7890, 'mode': 'rule',
                                   'dns': {'enable': True, 'nameserver': ['192.0.2.111'], 'enhanced-mode': 'fake-ip'}}}
    return {'config.json': json.dumps(config), 'database.sqlite': database,
            'profiles/7001.yaml': 'proxies:\n  - {name: old-node, type: ss, server: 192.0.2.21, port: 1, cipher: aes-128-gcm, password: p}\nrules:\n  - MATCH,DIRECT\n'}


def bad_files(folder: Path) -> None:
    good = old_backup(True)
    whole = zipped(good)
    own = {'manifest.json': json.dumps({'format': 'concord-ios-backup', 'version': 1, 'appVersion': '1', 'createdAt': 0,
                                        'files': ['config.yaml']}),
           'userdefaults.json': json.dumps({'values': {}, 'stringKeys': []}), 'config.yaml': 'rules: []\n'}
    # A database whose table pages are garbage, in a zip that is itself fine.
    database = bytearray(good['database.sqlite'])
    database[4096:] = b'\xff' * (len(database) - 4096)
    bomb = bytearray(zipped({**good, 'profiles/7001.yaml': b'\0' * 1000}))
    at = bomb.rindex(b'PK\x01\x02', 0, bomb.rindex(b'profiles/7001.yaml'))
    bomb[at + 24:at + 28] = struct.pack('<I', 0xF0000000)  # claims 4 GB
    files = {
        'empty.zip': b'',
        'not-a-zip.zip': b'this is a text file, not a backup\n' * 40,
        'truncated.zip': whole[:len(whole) // 2],
        'truncated-end.zip': whole[:-30],
        'no-manifest.zip': zipped({'profiles/7001.yaml': good['profiles/7001.yaml']}),
        'config-damaged.zip': zipped({**good, 'config.json': good['config.json'][:-40]}),
        'config-not-an-object.zip': zipped({**good, 'config.json': '[1, 2]'}),
        'newer-version.zip': zipped({**good, 'config.json': '{"version": 99}'}),
        'database-damaged.zip': zipped({**good, 'database.sqlite': bytes(database)}),
        'database-empty.zip': zipped({**good, 'database.sqlite': b''}),
        'outside-path.zip': zipped({**good, '../../outside.yaml': 'x'}),
        'outside-path-backslash.zip': zipped({**good, '..\\..\\outside.yaml': 'x'}),
        'outside-path-absolute.zip': zipped({**good, '/tmp/outside.yaml': 'x'}),
        'own-outside-path.zip': zipped({**own, '../outside.yaml': 'x'}),
        'own-manifest-damaged.zip': zipped({**own, 'manifest.json': '{"format":'}),
        'own-missing-file.zip': zipped({k: v for k, v in own.items() if k != 'config.yaml'}),
        'claims-4-gb.zip': bytes(bomb),
        'unpacks-to-500-mb.zip': zipped({**good, 'profiles/7001.yaml': b'\0' * (500 << 20)}),
    }
    for name, data in files.items():
        (folder / name).write_bytes(data)
    with open(folder / 'too-large.zip', 'wb') as large:  # sparse: takes no disk space
        large.truncate(1 << 30)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix='backup-restore-') as temporary:
        folder = Path(temporary).resolve()
        binary = build(folder)
        (folder / 'bad').mkdir()
        bad_files(folder / 'bad')
        for state in ['on', 'off']:
            (folder / f'old-{state}.zip').write_bytes(zipped(old_backup(state == 'on')))
        cases = [['roundtrip', str(folder / 'own.zip')], ['foreign', str(folder / 'old-on.zip'), 'on'], ['foreign', str(folder / 'old-off.zip'), 'off'],
                 ['bad', str(folder / 'bad')], ['halfway'], ['mode']]
        if len(sys.argv) > 1:
            cases = [case for case in cases if case[0] in sys.argv[1:]]

        def run(case):
            place = Path(tempfile.mkdtemp(dir=folder))
            home, group = place / 'home', place / 'group'
            for path in [home / 'Library/Preferences', group]:
                path.mkdir(parents=True)
            result = subprocess.run([str(binary), *case], text=True, capture_output=True, timeout=300, env={
                **os.environ, 'HOME': str(home), 'CFFIXED_USER_HOME': str(home), 'TMPDIR': f'{home}/', 'TEST_CONTAINER': str(group)})
            if case[0] == 'roundtrip' and not result.returncode:
                print(result.stdout.strip())
                return run(['newphone', case[1]])
            return case, result

        failed = False
        with ThreadPoolExecutor(3) as pool:
            for case, result in pool.map(run, cases):
                print(result.stdout.strip())
                if result.returncode:
                    print(f'{case[0]} failed ({result.returncode})\n{result.stderr[-1500:]}')
                    failed = True
        assert not (folder / 'outside.yaml').exists() and not Path('/tmp/outside.yaml').exists()
        if failed:
            sys.exit(1)


def check_texts() -> None:
    # The page explains the option that is selected, under the name it has there, in every language.
    strings = json.loads((ROOT / 'ConcordiOS/Localizable.xcstrings').read_text(encoding='utf-8'))['strings']
    view = (ROOT / 'ConcordiOS/Views/BackupView.swift').read_text(encoding='utf-8')
    assert view.count('Text(backupStore.restoreStrategy.detail)') == 1 and 'restoreStrategy == .compatible' not in view, 'one explanation'
    assert 'Text("backup.restore.hint".l10n)' in view

    def text(key: str, language: str) -> str:
        return strings[key]['localizations'][language]['stringUnit']['value']


    for language in ('zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'):
        names = [text(f'backup.strategy.{key}', language) for key in ('merge', 'replace')]
        for key, name in zip(('merge', 'replace'), names):
            assert text(f'backup.strategy.{key}.detail', language).startswith(name), f'{language}: {key} is explained as itself'
        assert names[0] in text('backup.restore.hint', language) and names[0] != names[1], language
    print('PASS: restore options and their explanations match in 7 languages')


if __name__ == '__main__':
    main()
    check_texts()
