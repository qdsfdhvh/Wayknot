#!/bin/bash
# Dev-only iOS Simulator preview for the app UI.
#
# The real ConcordCore.framework / libconcord_ios_ffi.a are arm64 device
# binaries. This script builds tiny simulator stubs (all concord calls fail
# safely) into build/sim-stub/, builds the Debug app for the simulator with
# command-line search-path overrides (project.pbxproj is untouched), installs
# and launches it in sample-data mode in a headless simulator, and can save a
# screenshot.
#
# Usage:
#   tools/sim-preview.sh [--tab dashboard|proxies|profiles|tools]
#                        [--scene all|ts|wg|off|new] [--dark]
#                        [--screenshot <path>] [--wait <seconds>]
#                        [--device <name>] [--udid <udid>] [--no-build]
#
# The app reads -uiPreviewSample 1 / -uiPreviewTab <name> only in
# #if DEBUG && targetEnvironment(simulator).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DERIVED="$ROOT/build/DerivedData-sim"
STUB="$ROOT/build/sim-stub"
APP="$DERIVED/Build/Products/Debug-iphonesimulator/ConcordiOS.app"
LOG="$ROOT/build/sim-preview-build.log"
BUNDLE_ID="com.qdsfdhvh.wayknot"
DEVICE_NAME="${FLCLASH_PREVIEW_DEVICE:-FlClash Preview}"
TAB="dashboard"
SCENE=""
DARK=0
SCREENSHOT=""
WAIT_SECONDS="3"
UDID="${FLCLASH_PREVIEW_UDID:-}"
DO_BUILD=1

usage() {
    sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --tab) TAB="$2"; shift 2 ;;
        --scene) SCENE="$2"; shift 2 ;;
        --dark) DARK=1; shift ;;
        --screenshot) SCREENSHOT="$2"; shift 2 ;;
        --wait) WAIT_SECONDS="$2"; shift 2 ;;
        --device) DEVICE_NAME="$2"; shift 2 ;;
        --udid) UDID="$2"; shift 2 ;;
        --no-build) DO_BUILD=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# Resolve (or create) the preview simulator without opening Simulator.app.
if [ -z "$UDID" ]; then
    UDID=$(python3 - "$DEVICE_NAME" <<'PY'
import json, subprocess, sys

name = sys.argv[1]

def simctl_json(*args):
    return json.loads(subprocess.check_output(["xcrun", "simctl", *args]))

devices = simctl_json("list", "devices", "available", "-j")
for runtime, items in devices.get("devices", {}).items():
    for device in items:
        if device.get("name") == name and device.get("isAvailable"):
            print(device["udid"])
            sys.exit(0)

runtimes = [r for r in simctl_json("list", "runtimes", "-j").get("runtimes", [])
            if r.get("isAvailable") and r.get("platform") == "iOS"]
if not runtimes:
    sys.exit("no available iOS simulator runtime")
runtimes.sort(key=lambda r: tuple(int(x) for x in r["version"].split(".")), reverse=True)
runtime_id = runtimes[0]["identifier"]

device_types = simctl_json("list", "devicetypes", "-j").get("devicetypes", [])
by_name = {d["name"]: d["identifier"] for d in device_types}
device_type = None
for preferred in ("iPhone 17 Pro", "iPhone 16 Pro", "iPhone 15 Pro", "iPhone 17", "iPhone 16"):
    if preferred in by_name:
        device_type = by_name[preferred]
        break
if device_type is None:
    device_type = next(d["identifier"] for d in device_types if d["name"].startswith("iPhone"))
udid = subprocess.check_output(
    ["xcrun", "simctl", "create", name, device_type, runtime_id]).decode().strip()
print(udid)
PY
)
fi

echo "simulator: $UDID ($DEVICE_NAME)"
xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID" -b >/dev/null

ARCH=$(uname -m)
[ "$ARCH" = "arm64" ] || ARCH="x86_64"

build_stubs() {
    local sdk
    sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
    local fw="$STUB/Frameworks/ConcordCore.framework"
    mkdir -p "$STUB/lib" "$fw"

    cat > "$STUB/ffi_stub.c" <<'EOF'
/* Simulator-only stub for concord_ios_* wrappers (see ConcordFFI.h).
 * Every entry fails safely: the core never starts, no session opens. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef bool (*ConcordIOSDeliver)(void *context, const uint8_t *data, size_t len);
typedef void (*ConcordIOSRelease)(void *context);

int32_t concord_ios_start(void) { return -1; }
uint64_t concord_ios_open_session(ConcordIOSDeliver deliver, void *context,
                                  ConcordIOSRelease release) {
    (void)deliver; (void)context; (void)release; return 0;
}
int32_t concord_ios_send(uint64_t session, const uint8_t *data, size_t len) {
    (void)session; (void)data; (void)len; return 0;
}
void concord_ios_close_session(uint64_t session) { (void)session; }
uint64_t concord_ios_adopt_fd(int32_t fd) { (void)fd; return 0; }
uint64_t concord_ios_packet_channel_open(void) { return 0; }
int32_t concord_ios_packet_write(uint64_t handle, const uint8_t *data, size_t len) {
    (void)handle; (void)data; (void)len; return -1;
}
int32_t concord_ios_packet_read(uint64_t handle, uint8_t *buf, size_t cap) {
    (void)handle; (void)buf; (void)cap; return -1;
}
void concord_ios_packet_channel_close(uint64_t handle) { (void)handle; }
EOF

    cat > "$STUB/core_stub.c" <<'EOF'
/* Simulator-only stub for the Concord C ABI exported by ConcordCore.framework.
 * The FFI stub above does not call these, but keeping them lets the stub
 * framework stand in for the device framework without link errors. */
#include <stddef.h>
#include <stdint.h>

typedef int (*ConcordDeliver)(void *context, uint8_t *data, size_t len);

int concord_start(const void *options) { (void)options; return -1; }
uint64_t concord_open_callback(ConcordDeliver deliver, void *context,
                               void (*release)(void *)) {
    (void)deliver; (void)context; (void)release; return 0;
}
int concord_send(uint64_t session, const uint8_t *data, size_t len) {
    (void)session; (void)data; (void)len; return 0;
}
void concord_close(uint64_t session) { (void)session; }
uint64_t concord_adopt_fd(int fd) { (void)fd; return 0; }
uint64_t concord_packet_channel_open(void) { return 0; }
int concord_packet_write(uint64_t handle, const uint8_t *data, size_t len) {
    (void)handle; (void)data; (void)len; return -1;
}
int concord_packet_read(uint64_t handle, uint8_t *buf, size_t cap) {
    (void)handle; (void)buf; (void)cap; return -1;
}
void concord_packet_channel_close(uint64_t handle) { (void)handle; }
EOF

    cat > "$fw/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>ConcordCore</string>
    <key>CFBundleIdentifier</key><string>com.qdsfdhvh.wayknot.ConcordCore.simstub</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>ConcordCore</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleShortVersionString</key><string>0.0.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>MinimumOSVersion</key><string>17.0</string>
</dict>
</plist>
EOF

    local target="${ARCH}-apple-ios17.0-simulator"
    xcrun clang -target "$target" -isysroot "$sdk" -c "$STUB/ffi_stub.c" -o "$STUB/ffi_stub.o"
    xcrun ar rcs "$STUB/lib/libconcord_ios_ffi.a" "$STUB/ffi_stub.o"
    xcrun clang -dynamiclib -target "$target" -isysroot "$sdk" \
        -install_name @rpath/ConcordCore.framework/ConcordCore \
        "$STUB/core_stub.c" -o "$fw/ConcordCore"
    codesign --force --sign - "$fw" >/dev/null 2>&1
}

if [ "$DO_BUILD" = 1 ]; then
    build_stubs
    xcodebuild -project "$ROOT/ConcordiOS.xcodeproj" \
        -scheme ConcordiOS \
        -jobs 4 \
        -configuration Debug \
        -destination "platform=iOS Simulator,id=$UDID" \
        -derivedDataPath "$DERIVED" \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGN_STYLE=Manual \
        CODE_SIGN_IDENTITY="" \
        ARCHS="$ARCH" ONLY_ACTIVE_ARCH=YES \
        "LIBRARY_SEARCH_PATHS=$STUB/lib" \
        "FRAMEWORK_SEARCH_PATHS=$STUB/Frameworks" \
        build > "$LOG" 2>&1 || {
            echo "simulator build failed; tail of $LOG:" >&2
            tail -60 "$LOG" >&2
            exit 1
        }
fi

if [ ! -d "$APP" ]; then
    echo "missing built app at $APP (run without --no-build first)" >&2
    exit 1
fi

# The Embed Frameworks phase copies the device framework referenced by the
# project file; swap in the simulator stub before installing.
if [ -d "$APP/Frameworks/ConcordCore.framework" ]; then
    rm -rf "$APP/Frameworks/ConcordCore.framework"
    cp -R "$STUB/Frameworks/ConcordCore.framework" "$APP/Frameworks/ConcordCore.framework"
fi
codesign --force --sign - "$APP/Frameworks/ConcordCore.framework" >/dev/null 2>&1
APP_ENTITLEMENTS="$ROOT/ConcordiOS/ConcordiOS.entitlements"
EXT_ENTITLEMENTS="$ROOT/PacketTunnel/PacketTunnel.entitlements"
# Simulator launchd rejects the device-only networkextension / wifi-info
# entitlements (launchd job spawn failed), so project the source
# entitlements down to the simulator-supported App Group key. Both app and
# extension source files are still the source of truth for the group id.
SIM_ENT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/wayknot-sim-ent.XXXXXX")
trap 'rm -rf "$SIM_ENT_DIR"' EXIT
project_sim_entitlements() {
    local src="$1" dest="$2"
    python3 - "$src" "$dest" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    source = plistlib.load(f)
out = {}
if 'com.apple.security.application-groups' in source:
    out['com.apple.security.application-groups'] = source['com.apple.security.application-groups']
if not out.get('com.apple.security.application-groups'):
    sys.exit('source entitlements missing App Group: ' + sys.argv[1])
with open(sys.argv[2], 'wb') as f:
    plistlib.dump(out, f)
PY
}
project_sim_entitlements "$APP_ENTITLEMENTS" "$SIM_ENT_DIR/app.plist"
project_sim_entitlements "$EXT_ENTITLEMENTS" "$SIM_ENT_DIR/ext.plist"
if [ -d "$APP/PlugIns/PacketTunnel.appex" ]; then
    codesign --force --sign - --entitlements "$SIM_ENT_DIR/ext.plist" "$APP/PlugIns/PacketTunnel.appex" >/dev/null 2>&1 || {
        echo "failed to sign PacketTunnel from $EXT_ENTITLEMENTS" >&2; exit 1; }
fi
codesign --force --sign - --entitlements "$SIM_ENT_DIR/app.plist" "$APP" >/dev/null 2>&1 || {
    echo "failed to sign app from $APP_ENTITLEMENTS" >&2; exit 1; }

verify_app_group() {
    local target="$1" label="$2" plist
    plist=$(codesign -d --entitlements :- "$target" 2>/dev/null) || {
        echo "$label: cannot read signed entitlements" >&2; exit 1; }
    printf '%s' "$plist" | python3 -c '
import plistlib, sys
try:
    ent = plistlib.loads(sys.stdin.buffer.read())
except Exception as e:
    print("invalid entitlements plist:", e, file=sys.stderr); sys.exit(1)
groups = ent.get("com.apple.security.application-groups", [])
if "group.com.qdsfdhvh.wayknot" not in groups:
    print("missing App Group entitlement:", groups, file=sys.stderr); sys.exit(1)
' || { echo "$label: App Group entitlement lost after signing" >&2; exit 1; }
    echo "$label: App Group entitlement OK (group.com.qdsfdhvh.wayknot)"
}
verify_app_group "$APP" "app"
if [ -d "$APP/PlugIns/PacketTunnel.appex" ]; then
    verify_app_group "$APP/PlugIns/PacketTunnel.appex" "PacketTunnel"
fi

xcrun simctl install "$UDID" "$APP"
if [ "$DARK" = 1 ]; then
    xcrun simctl ui "$UDID" appearance dark >/dev/null 2>&1 || true
else
    xcrun simctl ui "$UDID" appearance light >/dev/null 2>&1 || true
fi
LAUNCH_ARGS=(-uiPreviewSample 1 -uiPreviewTab "$TAB")
if [ -n "$SCENE" ]; then
    LAUNCH_ARGS+=(-uiPreviewScene "$SCENE")
fi
LAUNCH_ARGS+=(-ConcordiOS.appLanguage zh-Hans -AppleLanguages "(zh-Hans)" -AppleLocale zh_CN)
xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" "${LAUNCH_ARGS[@]}" >/dev/null

if [ -n "$SCREENSHOT" ]; then
    sleep "$WAIT_SECONDS"
    mkdir -p "$(dirname "$SCREENSHOT")"
    xcrun simctl io "$UDID" screenshot "$SCREENSHOT" >/dev/null
    echo "screenshot: $SCREENSHOT"
else
    echo "launched $BUNDLE_ID tab=$TAB on $UDID"
fi
