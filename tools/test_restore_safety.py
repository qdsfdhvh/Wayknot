#!/usr/bin/env python3
"""A restore leaves the complete old or the complete new data, whatever happens in the middle.

The app's real code runs in processes of its own. A small library loaded into them (tests/kill_at.c)
kills the process right before its n-th change to a file, for every such change: while restoring, and
again while the next launch (or the VPN extension) puts the old data back. Then the app is "opened"
and everything it stores is compared. Also: a restore next to other work, a backup without a database,
duplicate IDs, huge JSON, a full disk, and a phone that never restored anything. Made-up data in a temporary folder only.

  --all        also the points that differ only in a half-written temporary file (slower)
  --cases      only the cases that kill nothing
  --old-code   puts the behaviour from before the fix back; every case must then fail"""
import base64
from concurrent.futures import ThreadPoolExecutor
import ctypes
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

import test_backup_restore as backup

ROOT = Path(__file__).resolve().parents[1]
GROUP = 'group-x'
LIBC = ctypes.CDLL(None)
# Foundation writes a file under a name like this first, then renames it.
UNFINISHED = re.compile(r'\.sb-[0-9a-f]{8}-\w{6}$|^\.dat\.nosync')


class Place:
    """One phone: an App Group folder, the app's preferences and a temporary folder."""

    def __init__(self, folder: Path, source: 'Place | None' = None):
        self.folder = folder
        self.end = source.end if source else 1 << 30
        if source:
            if LIBC.clonefile(str(source.folder).encode(), str(folder).encode(), 0):  # the whole tree at once
                subprocess.run(['cp', '-R', str(source.folder), str(folder)], check=True)
        else:
            (folder / 'home/Library/Preferences').mkdir(parents=True)
            (folder / GROUP).mkdir()

    def run(self, *arguments, kill_at: int = 0, count: bool = False, lazy: bool = False):
        home = self.folder / 'home'
        env = {**os.environ, 'HOME': str(home), 'CFFIXED_USER_HOME': str(home), 'TMPDIR': f'{home}/',
               'TEST_CONTAINER': str(self.folder / GROUP), 'TEST_PREFERENCES': str(self.folder / f'{GROUP}.plist'),
               'DYLD_INSERT_LIBRARIES': str(Place.killer)}
        if lazy:
            env['TEST_LAZY'] = '1'
        if kill_at or count:
            env.update(KILL_PATH=GROUP, KILL_AT=str(kill_at))
        if count:
            env['KILL_LOG'] = str(self.folder / 'log')
        result = subprocess.run([str(Place.binary), *map(str, arguments)], env=env, capture_output=True, text=True, timeout=120)
        # How often the stores save after the journal is gone depends on timing.
        if kill_at and not (kill_at > self.end and result.returncode == 0):
            assert result.returncode == -signal.SIGKILL, f'point {kill_at} of {arguments[0]} was not reached: {result.stdout[-300:]} {result.stderr[-300:]}'
        return result

    def points(self, everything: bool) -> list[int]:
        """The numbers of the changes, without the ones that only fill a temporary file."""
        lines = [line.split(' ', 2) for line in (self.folder / 'log').read_text().splitlines()]
        numbers = [int(number) for number, call, path in lines
                   if everything or not (call in ('create', 'write') and UNFINISHED.search(path.rsplit('/', 1)[-1]))]
        # After the journal is gone the stores only save the same values again: every fourth will do.
        end = max(int(number) for number, _, path in lines if 'restore-journal' in path)
        return numbers if everything else [n for n in numbers if n <= end + 1] + [n for n in numbers if n > end + 1][::4]

    def state(self) -> dict:
        """Everything stored, in a form that can be compared."""
        def value(data: bytes):
            try:
                return json.loads(data)
            except ValueError:
                return hashlib.sha256(data).hexdigest()
        base = self.folder / GROUP
        out = {}
        for path in sorted(base.rglob('*')):
            name = str(path.relative_to(base))
            if name == 'restore-journal.lock' or (path.parent == base and UNFINISHED.search(name)):
                continue
            out[name] = 'folder' if path.is_dir() else value(path.read_bytes())
        for key, stored in plistlib.loads((self.folder / f'{GROUP}.plist').read_bytes()).items():
            out[f'preferences/{key}'] = value(stored) if isinstance(stored, bytes) else stored
        # The time of the restore itself, and scripts that nothing uses any more (swept a moment later).
        for script in out.get('mitm/scripts/scripts.json', []):
            script.pop('lastUpdateTime', None)
        used = json.dumps([out.get('mitm/scripts/scripts.json'), out.get('mitm-modules/modules.json')])
        return {name: content for name, content in out.items()
                if not name.startswith('mitm/resources/') or name.rsplit('/', 1)[-1] in used}


def differences(a: dict, b: dict) -> list[str]:
    return [key for key in sorted(a.keys() | b.keys()) if a.get(key) != b.get(key)]


def changed_backup(data: bytes, **changes) -> bytes:
    """The backup with other contents for some of its files; None leaves one out."""
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        entries = {name: archive.read(name) for name in archive.namelist()}
    for name, change in changes.items():
        name = {'database': 'database.sqlite', 'config': 'config.json', 'extras': 'wayknot.json'}[name]
        assert name in entries, name
        entries[name] = change(entries[name]) if change else None
    return backup.zipped({name: content for name, content in entries.items() if content is not None})


def twice(table: str):
    """Every row of the table two times, with the same ID."""
    def change(data: bytes) -> bytes:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'database.sqlite'
            path.write_bytes(data)
            db = sqlite3.connect(path)
            db.execute(f'CREATE TABLE again AS SELECT * FROM "{table}"')
            db.execute('INSERT INTO again SELECT * FROM again')
            db.execute(f'DROP TABLE "{table}"')
            db.execute(f'ALTER TABLE again RENAME TO "{table}"')
            db.commit()
            assert db.execute(f'SELECT count(*) - count(DISTINCT id) FROM "{table}"').fetchone()[0] > 0
            db.close()
            return path.read_bytes()
    return change


def same_node_twice(data: bytes) -> bytes:
    extras = json.loads(data)
    files = extras['files']
    files['custom-proxies.json'] = base64.b64encode(json.dumps(json.loads(base64.b64decode(files['custom-proxies.json'])) * 2).encode()).decode()
    return json.dumps(extras).encode()


def larger(key: str, size: int):
    return lambda data: json.dumps({**json.loads(data), key: 'x' * size}).encode()


class SlowSubscription(BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(1.2)
        body = b'proxies:\n  - {name: downloaded, type: ss, server: 192.0.2.9, port: 1, cipher: aes-128-gcm, password: p}\nrules:\n  - MATCH,DIRECT\n'
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


def before_the_fix(name: str, text: str) -> str:
    """Takes the protections out of the models again, except for the journal, which `killed` leaves out by not using it."""
    def replace(old: str, new: str, count: int | None = None):
        nonlocal text
        assert text.count(old) == count if count else old in text, f'{name}: {old}'
        text = text.replace(old, new)
    if name == 'BackupStore.swift':
        replace('let shared = try profileStore.writeSharedConfigForRestore(backupConfig: backupConfig)', 'let shared = (config: Data(), usable: true)', 1)
        replace('written[ConfigStore.configFileName] = shared.config', '', 1)
        replace('guard data.count <= maxBytes else', 'guard true else', 1)
        replace('guard values <= maxValues else', 'guard values >= 0 else', 1)
    if name == 'NetworkStore.swift':
        replace('try await runExclusive(label: "network.queue.restore"', 'try await notQueued(label: "network.queue.restore"', 1)
        replace('restores == restoreGeneration', 'restores >= 0')
        text += '\n@MainActor private func notQueued(label: String, _ work: () async throws -> Void) async throws { try await work() }\n'
    if name == 'ProfileStore.swift':
        replace('epoch == restoreEpoch', 'epoch >= 0')
    if name == 'FlClashBackup.swift':
        replace('try checkIDs(data)', '', 1)
        replace('if data.hasDatabase {', 'if true {')
        replace('data.hasDatabase ?', 'true ?', 1)
    if name == 'RestoreJournal.swift':
        replace('free < needed {', 'free < 0 {', 1)
        replace('free < Self.reserve / 4 {', 'free < 0 {', 1)
    return text


def build(folder: Path, old_code: bool) -> None:
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    Place.killer = folder / 'kill_at.dylib'
    subprocess.run(['xcrun', 'clang', '-dynamiclib', '-target', f'{platform.machine()}-apple-ios17.0-macabi', '-isysroot', sdk,
                    str(ROOT / 'tests/kill_at.c'), '-o', str(Place.killer)], check=True)
    Place.binary = backup.build(folder, before_the_fix) if old_code else backup.build(folder)


def main() -> None:
    everything, old_code = '--all' in sys.argv, '--old-code' in sys.argv
    with tempfile.TemporaryDirectory(prefix='restore-safety-') as temporary, ThreadPoolExecutor(3) as pool:
        folder = Path(temporary).resolve()
        build(folder, old_code)
        numbers = iter(range(1 << 30))

        def place(source=None) -> Place:
            return Place(folder / f'p{next(numbers)}', source)

        def good(result) -> str:
            assert result.returncode == 0, f'{result.args[1:]}: {result.stdout[-1500:]} {result.stderr[-1500:]}'
            return result.stdout.strip()

        zip_file = folder / 'backup.zip'
        old = place()
        good(old.run('prepare', zip_file))
        old_state = old.state()
        failures: list[str] = []

        def expect(ok: bool, text: str):
            if not ok:
                failures.append(text)
                if len(failures) < 12:
                    print(f'FAIL: {text}', flush=True)

        def launched(phone: Place, wanted: list, what: str) -> str:
            """Opens the app and says which data it shows."""
            shown = good(phone.run('launch')).splitlines()[-1]
            state = phone.state()
            for name, reference in wanted:
                if shown == name and not differences(state, reference):
                    return name
            expect(False, f'{what}: shows {shown}; differs from ' + '; '.join(
                f'{name}: {differences(state, reference)[:6]}' for name, reference in wanted))
            return 'mixed'

        # --- killed at every change ---------------------------------------------------------------
        def killed(strategy: str, lazy: bool, only_some: int) -> None:
            what = f'{strategy}{", settings saved late" if lazy else ""}'
            whole = place(old)
            good(whole.run('restore', zip_file, strategy, count=True, lazy=lazy))
            points = whole.points(everything)
            end = max(int(line.split()[0]) for line in (whole.folder / 'log').read_text().splitlines() if 'restore-journal' in line)
            good(whole.run('launch'))
            new_state = whole.state()
            assert len(differences(old_state, new_state)) > 15
            wanted = [('old', old_state), ('new', new_state)]
            points = points[::only_some]

            def one(point: int) -> tuple[str, bool]:
                phone = place(old)
                phone.end = end
                phone.run('restore', zip_file, strategy, kill_at=point, lazy=lazy)
                mixed = False
                if point in sample:  # what the app would show without looking at the marker
                    mixed = good(place(phone).run('open')).splitlines()[-1].startswith('MIXED')
                if old_code:  # it had nothing that could roll back
                    return '', mixed
                return launched(phone, wanted, f'{what}, killed before change {point}'), mixed

            sample = set(points[::max(1, len(points) // 12)])
            if old_code:
                points = sorted(sample)
            results = list(pool.map(one, points))
            unprotected = sum(mixed for _, mixed in results)
            sides = [side for side, _ in results]
            expect(unprotected >= 3, f'{what}: without the marker the data must be mixed, else this proves nothing ({unprotected})')
            if old_code:
                expect(unprotected == 0, f'{what}: {unprotected} of {len(sample)} kills leave a mixture when a launch does not roll back')
                return
            if 'mixed' in sides:
                return
            turn = sides.index('new') if 'new' in sides else len(sides)
            expect('old' in sides and all(side == 'old' for side in sides[:turn]) and all(side == 'new' for side in sides[turn:]),
                   f'{what}: the old data until the restore counts, then the new')
            print(f'PASS: {what}: killed at {len(points)} points: {sides.count("old")} old, {sides.count("new")} new '
                  f'({unprotected} of {len(sample)} samples mixed without a rollback)', flush=True)

            # --- killed again while rolling back ---
            late = place(old)
            late.run('restore', zip_file, strategy, kill_at=points[turn - 1], lazy=lazy)
            for who in ('recover-app', 'recover-extension'):
                counted = place(late)
                assert good(counted.run(who, count=True, lazy=lazy)).splitlines()[-1] == 'rolledBack'
                if who == 'recover-extension':  # it only has the files
                    files = {k: v for k, v in counted.state().items() if not k.startswith(('preferences/', 'restore-journal'))}
                    expect(files == {k: v for k, v in old_state.items() if not k.startswith('preferences/')},
                           f'{what}: the extension reads the old files')
                again = counted.points(everything)[::only_some]

                def twice_killed(point: int) -> None:
                    phone = place(late)
                    phone.run(who, kill_at=point, lazy=lazy)
                    if point % 5 == 0:  # and a third time, by the other one
                        other = 'recover-extension' if who == 'recover-app' else 'recover-app'
                        subprocess_result = phone.run(other)
                        assert subprocess_result.returncode == 0
                    launched(phone, [('old', old_state)], f'{what}, {who} killed before change {point}')
                list(pool.map(twice_killed, again))
                print(f'PASS: {what}: {who} killed at {len(again)} points, always the old data', flush=True)

        if '--cases' not in sys.argv:
            killed('override', False, 1)
        if not old_code and '--cases' not in sys.argv:
            killed('compatible', False, 10)
            killed('override', True, 10)

        # --- one process, one case ------------------------------------------------------------------
        data = zip_file.read_bytes()
        old_app = backup.zipped(backup.old_backup(True))
        bad = {
            'same-rule-twice': changed_backup(old_app, database=twice('rules')),
            'same-node-twice': changed_backup(old_app, database=twice('custom_proxies')),
            'same-node-twice-in-extras': changed_backup(data, extras=same_node_twice),
            'config-20-mb': changed_backup(data, config=larger('x', 20 << 20)),
            'extras-40-mb': changed_backup(data, extras=larger('x', 40 << 20)),
            'config-3-million-lists': changed_backup(data, config=lambda _: b'{"version":1,"x":[' + b'[],' * 1_000_000 + b'0]}'),
        }
        no_database = folder / 'no-database.zip'
        no_database.write_bytes(changed_backup(old_app, database=None))
        server = ThreadingHTTPServer(('127.0.0.1', 0), SlowSubscription)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cases = [['race-switch', zip_file], ['race-update', zip_file, f'http://127.0.0.1:{server.server_port}/sub'],
                 ['race-queue', zip_file], ['no-database', no_database], ['space', zip_file], ['deletions', zip_file], ['leftovers'],
                 ['never-restored', zip_file], ['no-restore', zip_file, f'http://127.0.0.1:{server.server_port}/sub']]
        # New functions, or cases that were right before: there is nothing to put back.
        not_old = ('deletions', 'leftovers', 'never-restored', 'no-restore')
        for name, content in bad.items():
            (folder / f'{name}.zip').write_bytes(content)
            cases.append(['refuse', folder / f'{name}.zip', 'override' if len(cases) % 2 else 'compatible'])

        def case(arguments):
            return arguments, place(old if arguments[0] != 'leftovers' else None).run(*arguments)
        for arguments, result in pool.map(case, cases):
            name = ' '.join(str(getattr(a, 'stem', a)) for a in arguments[:2])
            if old_code and arguments[0] in not_old:
                continue
            expect(result.returncode == 0, f'{name}: {result.stdout[-700:]} {result.stderr[-500:]}')
            if not result.returncode:
                print(result.stdout.strip().splitlines()[-1], flush=True)
        server.shutdown()

        # --- a restore that is still running is not a killed one -------------------------------------
        if not old_code:
            phone = place(old)
            env = {**os.environ, 'HOME': str(phone.folder / 'home'), 'TMPDIR': f'{phone.folder}/home/',
                   'TEST_CONTAINER': str(phone.folder / GROUP), 'TEST_PREFERENCES': str(phone.folder / f'{GROUP}.plist')}
            running = subprocess.Popen([str(Place.binary), 'hold'], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            assert running.stdout.readline().strip() == 'HOLDING'
            expect(good(phone.run('recover-extension', '1')) == 'busy', 'the extension waits for a running restore and then refuses')
            running.communicate('\n')
            expect(launched(phone, [('old', old_state)], 'after a running restore') == 'old', 'nothing changed')
            print('PASS: the VPN does not start on data that is being restored', flush=True)

            # The copy is damaged: say so, touch nothing.
            whole = place(old)
            good(whole.run('restore', zip_file, 'override', count=True))
            marker = next(int(line.split()[0]) for line in (whole.folder / 'log').read_text().splitlines() if line.endswith('unlink /restore-journal/active'))
            phone = place(old)
            phone.run('restore', zip_file, 'override', kill_at=marker)
            (phone.folder / GROUP / 'restore-journal/old/mesh.json').write_text('{}')
            before = phone.state()
            for who in ('recover-extension', 'recover-app'):
                expect(good(phone.run(who)) == 'damaged' and phone.state() == before, f'{who}: a damaged copy is not used')
            print('PASS: a damaged copy is reported and changes nothing', flush=True)
        if old_code:
            wanted = ('--cases' not in sys.argv) + sum(case[0] not in not_old for case in cases)
            print(f'{len(failures)} of {wanted} cases fail with the old behaviour')
            sys.exit(0 if len(failures) == wanted else 1)
        if failures:
            sys.exit(f'{len(failures)} failures')


if __name__ == '__main__':
    main()
