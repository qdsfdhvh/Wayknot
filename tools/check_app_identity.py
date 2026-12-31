#!/usr/bin/env python3
"""Check Wayknot identity consistency across project, plists, entitlements, code and icons.
Run with --self-test for two negative mutation checks."""
from __future__ import annotations
import copy, json, plistlib, re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXPECTED = {
    "displayName": "Wayknot",
    "appBundleID": "com.qdsfdhvh.wayknot",
    "tunnelBundleID": "com.qdsfdhvh.wayknot.packettunnel",
    "appGroupID": "group.com.qdsfdhvh.wayknot",
    "urlScheme": "wayknot",
    "wireGuardUTType": "com.qdsfdhvh.wayknot.wireguard-config",
    "logSubsystem": "com.qdsfdhvh.wayknot",
    "appCoreQueue": "com.qdsfdhvh.wayknot.appcore",
    "coreQueue": "com.qdsfdhvh.wayknot.core",
    "ssidDirectQueue": "com.qdsfdhvh.wayknot.ssid-direct",
    "backupFileNamePrefix": "Wayknot_backup",
    "legacyBackupFileNamePrefix": "FlClash_backup",
}
OLD_IDS = ["com.qdsfdhvh.concordios", "com.qdsfdhvh.concord.wireguard-config",
           "group.com.qdsfdhvh.concordios"]
FILES = [
    "ConcordiOS/Models/AppIdentity.swift", "ConcordiOS/Info.plist", "PacketTunnel/Info.plist",
    "ConcordiOS/ConcordiOS.entitlements", "PacketTunnel/PacketTunnel.entitlements",
    "ConcordiOS.xcodeproj/project.pbxproj", "ConcordiOS/Models/ConfigStore.swift",
    "ConcordiOS/Models/WireGuardInjection.swift", "ConcordiOS/Models/TunnelManager.swift",
    "ConcordiOS/Models/AppCore.swift", "ConcordiOS/Models/FlClashBackup.swift",
    "PacketTunnel/PacketTunnelProvider.swift", "PacketTunnel/SsidDirectController.swift",
    "ConcordiOS/ConcordiOSApp.swift", "ConcordiOS/Views/ShortcutsView.swift",
    "ConcordiOS/Assets.xcassets/AppIcon.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B1.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B2.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B3.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B5.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B7.appiconset/Contents.json",
    "ConcordiOS/Assets.xcassets/B8.appiconset/Contents.json",
    "design/icons/B/main.svg", "tools/build-app-icons.py",
]

def snapshot() -> dict[str, bytes]:
    return {rel: (ROOT / rel).read_bytes() for rel in FILES}

def validate(files: dict[str, bytes]) -> list[str]:
    errs: list[str] = []
    text = lambda rel: files[rel].decode("utf-8")
    # 1. Swift constants
    ident = dict(re.findall(r'static let (\w+) = "([^"]+)"', text("ConcordiOS/Models/AppIdentity.swift")))
    for k, v in EXPECTED.items():
        if ident.get(k) != v:
            errs.append(f"AppIdentity.{k} expected {v!r}, got {ident.get(k)!r}")
    # 2. Xcode project bundle ids and alternate icon list
    pbx = text("ConcordiOS.xcodeproj/project.pbxproj")
    ids = re.findall(r'PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);', pbx)
    if ids.count(EXPECTED["appBundleID"]) != 2 or ids.count(EXPECTED["tunnelBundleID"]) != 2 or len(ids) != 4:
        errs.append(f"pbxproj PRODUCT_BUNDLE_IDENTIFIER mismatch: {ids}")
    if "ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = (B1, B2, B3, B5, B7, B8);" not in pbx:
        errs.append("pbxproj alternate icon names are not the six B alternates")
    if pbx.count("A11D3A7C0000000000000001") < 2 or pbx.count("A11D3A7C0000000000000002") < 2 or pbx.count("A11D3A7C0000000000000003") < 2:
        errs.append("AppIdentity.swift is not wired into both app and extension targets")
    # 3. Info.plist and entitlements
    app_plist = plistlib.loads(files["ConcordiOS/Info.plist"])
    ext_plist = plistlib.loads(files["PacketTunnel/Info.plist"])
    if app_plist.get("CFBundleIdentifier") != EXPECTED["appBundleID"]:
        errs.append("app Info CFBundleIdentifier mismatch")
    if ext_plist.get("CFBundleIdentifier") != EXPECTED["tunnelBundleID"]:
        errs.append("extension Info CFBundleIdentifier mismatch")
    for label, plist in (("app", app_plist), ("extension", ext_plist)):
        if plist.get("CFBundleDisplayName") != EXPECTED["displayName"] or plist.get("CFBundleName") != EXPECTED["displayName"]:
            errs.append(f"{label} Info display/name is not {EXPECTED['displayName']}")
    schemes = [s for entry in app_plist.get("CFBundleURLTypes", []) for s in entry.get("CFBundleURLSchemes", [])]
    if "wayknot" not in schemes or "concord" in schemes:
        errs.append(f"URL schemes invalid: {schemes}")
    utis = [d.get("UTTypeIdentifier") for d in app_plist.get("UTImportedTypeDeclarations", [])]
    utis += [t for d in app_plist.get("CFBundleDocumentTypes", []) for t in d.get("LSItemContentTypes", [])]
    if EXPECTED["wireGuardUTType"] not in utis or any("concord.wireguard-config" in str(x) for x in utis):
        errs.append(f"UTType identifiers mismatch: {utis}")
    cam = app_plist.get("NSCameraUsageDescription", "")
    if "Wayknot" not in cam or "FlClash" in cam:
        errs.append("camera usage description still uses old name")
    for rel in ("ConcordiOS/ConcordiOS.entitlements", "PacketTunnel/PacketTunnel.entitlements"):
        ent = plistlib.loads(files[rel])
        groups = ent.get("com.apple.security.application-groups", [])
        if groups != [EXPECTED["appGroupID"]]:
            errs.append(f"{rel} App Group mismatch: {groups}")
        if "packet-tunnel-provider" not in ent.get("com.apple.developer.networking.networkextension", []):
            errs.append(f"{rel} missing packet-tunnel-provider")
    # 4. code uses centralized constants, no old identifiers/schemes
    must = {
        "ConcordiOS/Models/ConfigStore.swift": "AppIdentity.appGroupID",
        "ConcordiOS/Models/WireGuardInjection.swift": "AppIdentity.logSubsystem",
        "ConcordiOS/Models/TunnelManager.swift": "AppIdentity.tunnelBundleID",
        "ConcordiOS/Models/AppCore.swift": "AppIdentity.appCoreQueue",
        "PacketTunnel/PacketTunnelProvider.swift": "AppIdentity.coreQueue",
        "PacketTunnel/SsidDirectController.swift": "AppIdentity.ssidDirectQueue",
        "ConcordiOS/ConcordiOSApp.swift": "AppIdentity.urlScheme",
        "ConcordiOS/Views/ShortcutsView.swift": "AppIdentity.urlScheme",
    }
    for rel, needle in must.items():
        if needle not in text(rel):
            errs.append(f"{rel} does not use {needle}")
    for rel in files:
        if not rel.endswith((".swift", ".plist", ".entitlements", ".pbxproj")):
            continue
        body = text(rel)
        for old in OLD_IDS:
            if old in body:
                errs.append(f"{rel} still contains old identifier {old}")
        if rel.endswith(".swift") and rel != "ConcordiOS/Models/AppIdentity.swift":
            if re.search(r'"(?:group\.)?com\.qdsfdhvh\.wayknot', body):
                errs.append(f"{rel} hardcodes new Wayknot identifier outside AppIdentity.swift")
        if "concord://" in body:
            errs.append(f"{rel} still contains concord://")
    # 5. icons
    contents = json.loads(text("ConcordiOS/Assets.xcassets/AppIcon.appiconset/Contents.json"))
    appearances = sorted(a.get("value") for item in contents["images"] for a in item.get("appearances", []))
    if appearances != ["dark", "tinted"] or len(contents["images"]) != 3:
        errs.append("AppIcon set missing dark/tinted variants")
    for name in ("B1", "B2", "B3", "B5", "B7", "B8"):
        if not (ROOT / f"ConcordiOS/Assets.xcassets/{name}.appiconset/Contents.json").exists():
            errs.append(f"missing alternate appiconset {name}")
    for old_dir in ("Dark", "Emerald", "Neon", "Purple", "Sakura", "Sunset", "Titanium"):
        if (ROOT / f"ConcordiOS/Assets.xcassets/{old_dir}.appiconset").exists():
            errs.append(f"old appiconset still present: {old_dir}")
    # 6. backup export uses new prefix, legacy prefix retained
    backup = text("ConcordiOS/Models/FlClashBackup.swift")
    if "AppIdentity.backupFileNamePrefix" not in backup or "FlClash_backup_" in re.findall(r'return "(.*?)"', backup):
        errs.append("backup export filename not switched to Wayknot_backup")
    return errs

def self_test() -> None:
    base = snapshot()
    # 反向检查 1：工程里保留旧 bundle id 必须报错
    bad1 = copy.deepcopy(base)
    bad1["ConcordiOS.xcodeproj/project.pbxproj"] = bad1["ConcordiOS.xcodeproj/project.pbxproj"].replace(
        b"PRODUCT_BUNDLE_IDENTIFIER = com.qdsfdhvh.wayknot;",
        b"PRODUCT_BUNDLE_IDENTIFIER = com.qdsfdhvh.concordios;", 1)
    e1 = validate(bad1)
    assert e1 and any("old identifier" in x or "PRODUCT_BUNDLE_IDENTIFIER" in x for x in e1), e1
    # 反向检查 2：Info.plist 重新注册 concord scheme 必须报错
    bad2 = copy.deepcopy(base)
    bad2["ConcordiOS/Info.plist"] = bad2["ConcordiOS/Info.plist"].replace(b"<string>wayknot</string>", b"<string>concord</string>", 1)
    e2 = validate(bad2)
    assert e2 and any("URL schemes" in x for x in e2), e2
    print("self-test: 2 negative checks passed")

if __name__ == "__main__":
    if "--self-test" in sys.argv:
        self_test()
    errs = validate(snapshot())
    if errs:
        print("identity check FAILED:")
        for e in errs: print(" -", e)
        sys.exit(1)
    print("identity check OK: bundle ids, App Group, URL scheme, UTType, icons, backup prefix consistent")
