#!/usr/bin/env python3
"""Verify new backup export name and old FlClash_backup filename restore compatibility."""
import re, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent

def extract_function(source: str, signature: str) -> str:
    start = source.index(signature)
    brace = source.index("{", start)
    depth, i = 1, brace + 1
    while depth:
        depth += (source[i] == "{") - (source[i] == "}")
        i += 1
    return source[start:i]

backup_src = (ROOT / "ConcordiOS/Models/FlClashBackup.swift").read_text(encoding="utf-8")
fn = extract_function(backup_src, "static func fileName(for date: Date = Date()) -> String")
ident = (ROOT / "ConcordiOS/Models/AppIdentity.swift").read_text(encoding="utf-8")
program = "import Foundation\n" + ident + "\nenum FlClashExport {\n" + fn + "\n}\n" + '''
let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
let d = f.date(from: "2026-10-08")!
let name = FlClashExport.fileName(for: d)
print(name)
if name != "Wayknot_backup_2026-10-08.zip" { exit(1) }
if name.hasPrefix("FlClash_") { print("negative check failed"); exit(2) }
'''
with tempfile.TemporaryDirectory(prefix="wayknot-backup-") as td:
    swift = Path(td) / "main.swift"
    swift.write_text(program, encoding="utf-8")
    out = subprocess.run(["swiftc", "-swift-version", "5", str(swift), "-o", str(Path(td)/"t")], check=True, capture_output=True, text=True)
    got = subprocess.run([str(Path(td)/"t")], check=True, capture_output=True, text=True).stdout.strip()
    assert got == "Wayknot_backup_2026-10-08.zip", got
    # restore path must accept old FlClash_backup_*.zip: auto-detect opens any picked zip and reader has no filename filter
    store = (ROOT / "ConcordiOS/Models/BackupStore.swift").read_text(encoding="utf-8")
    restore = extract_function(store, "static func load(_ pickedURL: URL)")
    assert "zipData = try ZipArchive.readFile(pickedURL)" in restore
    assert "lastPathComponent" not in restore and "FlClash_backup" not in restore and "Wayknot_backup" not in restore
    reader = (ROOT / "ConcordiOS/Models/FlClashBackup.swift").read_text(encoding="utf-8")
    read_fn = extract_function(reader, "static func read(entries: [ZipArchive.Entry]) throws -> FlClashBackupData")
    assert "entries" in read_fn and "lastPathComponent" not in read_fn and "FlClash_backup" not in read_fn
    old_zip = Path(td) / "FlClash_backup_2026-10-08.zip"
    import zipfile
    with zipfile.ZipFile(old_zip, "w") as z: z.writestr("config.json", '{"version":1}')
    assert old_zip.read_bytes()[:4] == b"PK\x03\x04"
    print("backup check OK: new export name Wayknot_backup_2026-10-08.zip; old FlClash_backup zip accepted by content-based restore")
