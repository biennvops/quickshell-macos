#!/bin/bash
# Verify in-process Quickshell.Cocoa.SystemStatus (Wi-Fi, Ethernet, Bluetooth, net bytes, tray apps)
# spawns zero periodic children.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY="${QS_BINARY:-$ROOT/Quickshell.app/Contents/MacOS/quickshell}"
PROBE="$ROOT/tests/_probe_systemstatus.qml"
LOG=/tmp/qs-test-systemstatus.log

PID="$("$ROOT/bin/qs-test" "$PROBE" --binary "$BINARY" --log "$LOG" --shell)" \
    || { echo "probe failed to start; see $LOG" >&2; exit 1; }
stop() { kill "$PID" 2>/dev/null || true; }
trap stop EXIT

ask() { "$BINARY" -p "$PROBE" ipc call sysstatus "$1" 2>/dev/null | tr -d '\r\n'; }

fail=0
check() {
    if [ "$2" = "1" ]; then printf '  PASS  %s\n' "$1"
    else printf '  FAIL  %s (%s)\n' "$1" "${3:-}"; fail=1; fi
}

sleep 1
st="$(ask status)"
python3 - "$st" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert isinstance(d["wifiOn"], bool)
assert isinstance(d["wifiSsid"], str)
assert isinstance(d["wifiInterface"], str) and len(d["wifiInterface"]) > 0
assert isinstance(d["ethernetConnected"], bool)
assert isinstance(d["bluetoothAvailable"], bool)
assert isinstance(d["bluetoothOn"], bool)
assert isinstance(d["bluetoothDevice"], str)
assert d["netBytes"]["rx"] >= 0 and d["netBytes"]["tx"] >= 0
assert d["trayCount"] >= 2
PY
check "SystemStatus JSON shape and values valid" "$([ $? -eq 0 ] && echo 1 || echo 0)" "$st"

tr="$(ask tray)"
python3 - "$tr" <<'PY'
import json, sys
items = json.loads(sys.argv[1])
ids = {i["id"] for i in items}
assert "com.apple.menubar.peek" in ids
assert "com.apple.controlcenter" in ids
PY
check "listTrayApps includes Menu Bar peek and Control Center" "$([ $? -eq 0 ] && echo 1 || echo 0)"

kids="$("$ROOT/bin/qs-perf" --children "$PID" 5 | awk '/children of/{print $6}')"
check "SystemStatus idle spawns 0 children over 5s" "$([ "${kids:-1}" = "0" ] && echo 1 || echo 0)" "seen=$kids"

exit "$fail"
