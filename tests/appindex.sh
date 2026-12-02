#!/bin/bash
# Verify LaunchServices-backed DesktopEntries indexing and live updates.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY="${QS_BINARY:-$ROOT/bin/qs}"
PROBE="$ROOT/tests/_probe_appindex.qml"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

fail=0
ok()  { printf '  PASS  %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ipc() { "$BINARY" -p "$1" ipc call "${@:2}" 2>/dev/null | tr -d '\r'; }

DUMMY_DIR="$HOME/Applications"
DUMMY_CREATED_DIR=0
if [ ! -d "$DUMMY_DIR" ]; then
    mkdir -p "$DUMMY_DIR"
    DUMMY_CREATED_DIR=1
fi
DUMMY_APP="$DUMMY_DIR/QsProbeTestApp.app"

pid="$(QS_BINARY="$BINARY" "$ROOT/bin/qs-test" "$PROBE" --shell)" || { bad "appindex probe did not start"; exit 1; }
cleanup() {
    kill "$pid" 2>/dev/null || true
    if [ -d "$DUMMY_APP" ]; then
        "$LSREGISTER" -u "$DUMMY_APP" >/dev/null 2>&1 || true
        rm -rf "$DUMMY_APP"
    fi
    if [ "$DUMMY_CREATED_DIR" = 1 ]; then
        rmdir "$DUMMY_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# Wait for initial queued scan completion
sum=""
for _ in $(seq 1 30); do
    sum="$(ipc "$PROBE" appindex summary)"
    cnt="$(printf '%s' "$sum" | python3 -c 'import sys,json; print(json.load(sys.stdin)["count"])' 2>/dev/null || echo 0)"
    if [ "$cnt" -gt 0 ]; then
        break
    fi
    sleep 0.1
done

python3 - "$sum" <<'PY'
import sys, json, os
data = json.loads(sys.argv[1])
subset = data["subset"]

print(f"indexed count={data['count']}")
assert data["count"] >= 50, f"expected >=50 apps, got {data['count']}"
assert data["nested"] == [], f"nested apps leaked: {data['nested']}"

for bid, expected_name in [
    ("com.apple.Safari", "Safari"),
    ("com.apple.Terminal", "Terminal"),
    ("com.apple.systempreferences", "System Settings"),
    ("dev.kdrag0n.MacVirt", "OrbStack"),
    ("com.vmware.fusion", "VMware Fusion"),
    ("com.microsoft.rdc.macos", "Windows App"),
    ("dev.fasterm.app", "fasterm"),
    ("com.vphone.launchpad", "VPhone Launchpad"),
    ("app.zen-browser.zen", "Zen Browser"),
    ("net.zenprivacy.zen", "Zen"),
]:
    assert bid in subset, f"missing expected bundle id {bid}"
    entry = subset[bid]
    assert entry["name"] == expected_name, f"{bid}: expected {expected_name!r}, got {entry['name']!r}"
    assert entry["icon"].endswith(".app"), f"{bid}: unexpected icon {entry['icon']!r}"
    assert entry["cmd0"] == "/usr/bin/open" and entry["cmd1"] == "-a", f"{bid}: unexpected command {entry}"

# Ensure stale qs-index-apps entries for uninstalled apps do not leak in
app_names = {"com.Jackson.DynamicNotch": "DynamicNotch.app", "com.utmapp.UTM": "UTM.app", "md.obsidian": "Obsidian.app"}
for stale, app_dir in app_names.items():
    if not os.path.exists("/Applications/" + app_dir):
        assert stale not in subset, f"stale qs-index-apps entry {stale} leaked into DesktopEntries"
PY
if [ $? -eq 0 ]; then
    ok "LaunchServices populated DesktopEntries cleanly (including un-mdfind'd apps, no nested/stale entries)"
else
    bad "initial summary verification failed"
fi

# Test byId and heuristicLookup by both bundle id and display name
lk1="$(ipc "$PROBE" appindex lookup "dev.kdrag0n.MacVirt")"
lk2="$(ipc "$PROBE" appindex lookup "OrbStack")"
if printf '%s' "$lk1" | grep -q '"byId":{"id":"dev.kdrag0n.MacVirt"' && printf '%s' "$lk2" | grep -q '"heuristic":{"id":"dev.kdrag0n.MacVirt"'; then
    ok "byId and heuristicLookup resolve both bundle id and display name"
else
    bad "lookup failed: lk1=$lk1 lk2=$lk2"
fi

# Test live install and uninstall detection
mkdir -p "$DUMMY_APP/Contents/MacOS"
cat > "$DUMMY_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>QsProbeTestApp</string>
    <key>CFBundleDisplayName</key><string>QsProbeTestApp</string>
    <key>CFBundleIdentifier</key><string>org.quickshell.probetestapp</string>
    <key>CFBundleExecutable</key><string>QsProbeTestApp</string>
    <key>CFBundlePackageType</key><string>APPL</string>
</dict>
</plist>
PLIST
printf '#!/bin/sh\nexit 0\n' > "$DUMMY_APP/Contents/MacOS/QsProbeTestApp"
chmod +x "$DUMMY_APP/Contents/MacOS/QsProbeTestApp"
"$LSREGISTER" -f "$DUMMY_APP" >/dev/null 2>&1 || true

added=0
for _ in $(seq 1 30); do
    lk="$(ipc "$PROBE" appindex lookup "org.quickshell.probetestapp")"
    if printf '%s' "$lk" | grep -q '"name":"QsProbeTestApp"'; then
        added=1
        break
    fi
    sleep 0.1
done
[ "$added" = 1 ] && ok "live app install detected automatically" || bad "live app install not detected"

"$LSREGISTER" -u "$DUMMY_APP" >/dev/null 2>&1 || true
rm -rf "$DUMMY_APP"

removed=0
for _ in $(seq 1 30); do
    lk="$(ipc "$PROBE" appindex lookup "org.quickshell.probetestapp")"
    if printf '%s' "$lk" | grep -q '"byId":null'; then
        removed=1
        break
    fi
    sleep 0.1
done
[ "$removed" = 1 ] && ok "live app removal detected automatically" || bad "live app removal not detected"

exit $fail
