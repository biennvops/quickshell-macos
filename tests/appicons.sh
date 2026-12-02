#!/bin/bash
# Verify macOS 26+ custom app icon rendering (`Quickshell.Cocoa.AppIcons` + `image://appicon/`).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BINARY="${QS_BINARY:-$ROOT/bin/qs}"
PROBE="$ROOT/tests/_probe_appicons.qml"
OUTDIR="$(mktemp -d /tmp/qs-appicons-test.XXXXXX)"
export QS_APPICONS_OUT="$OUTDIR"

fail=0
ok()  { printf '  PASS  %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ipc() { "$BINARY" -p "$1" ipc call "${@:2}" 2>/dev/null | tr -d '\r'; }

pid="$(QS_BINARY="$BINARY" "$ROOT/bin/qs-test" "$PROBE" --shell)" || { bad "appicons probe did not start"; rm -rf "$OUTDIR"; exit 1; }
cleanup() { kill "$pid" 2>/dev/null || true; rm -rf "$OUTDIR"; }
trap cleanup EXIT

got="$(ipc "$PROBE" appicons check)"
[ "$got" = "ok" ] && ok "AppIcons.supported == true" || bad "AppIcons.supported check == $got"

for name in "/Applications/Safari.app" "Safari" "com.apple.finder"; do
    got="$(ipc "$PROBE" appicons exists "$name")"
    [ "$got" = "true" ] && ok "exists('$name') == true" || bad "exists('$name') == $got"
done

for miss in "" "application-x-executable" "nonexistent-app-xyz-123"; do
    got="$(ipc "$PROBE" appicons exists "$miss")"
    [ "$got" = "false" ] && ok "exists('$miss') == false" || bad "exists('$miss') == $got"
done

r1="$(ipc "$PROBE" appicons setMode default)"
printf '%s' "$r1" | grep -q '"cacheKey":"default"' && ok "mode default -> cacheKey=default" || bad "mode default -> $r1"

r2="$(ipc "$PROBE" appicons setMode dark)"
printf '%s' "$r2" | grep -q '"cacheKey":"dark"' && printf '%s' "$r2" | grep -q '"bumped":true' \
    && ok "mode dark -> cacheKey=dark, revision bumped" || bad "mode dark -> $r2"

ipc "$PROBE" appicons setAppearance dark >/dev/null
r3="$(ipc "$PROBE" appicons setMode clear)"
printf '%s' "$r3" | grep -q '"cacheKey":"clear-1"' && ok "mode clear + dark -> cacheKey=clear-1" || bad "mode clear -> $r3"

r4="$(ipc "$PROBE" appicons setAppearance light)"
printf '%s' "$r4" | grep -q '"cacheKey":"clear-0"' && ok "appearance light -> cacheKey=clear-0" || bad "appearance light -> $r4"

ipc "$PROBE" appicons setMode tinted >/dev/null
r5="$(ipc "$PROBE" appicons setTint '#04feee')"
printf '%s' "$r5" | grep -q '"cacheKey":"tinted-0-04feee"' && ok "mode tinted + #04feee -> cacheKey=tinted-0-04feee" || bad "tinted -> $r5"

for _ in $(seq 1 40); do
    st="$(ipc "$PROBE" appicons renderStatus)"
    if printf '%s' "$st" | grep -q '"doneCount":9'; then
        break
    fi
    sleep 0.1
done

st="$(ipc "$PROBE" appicons renderStatus)"
if printf '%s' "$st" | grep -q '"doneCount":9' && ! printf '%s' "$st" | grep -q '"error":true'; then
    ok "all 9 async image://appicon and image://icon renders succeeded"
else
    bad "async renders failed: $st"
fi

# Confirm all 6 Safari style PNGs exist and have 6 distinct pixel hashes
hashes="$(shasum -a 256 "$OUTDIR"/default.png "$OUTDIR"/dark.png "$OUTDIR"/clearLight.png "$OUTDIR"/clearDark.png "$OUTDIR"/tintedCyan.png "$OUTDIR"/tintedPink.png 2>/dev/null | awk '{print $1}' | sort -u | wc -l | tr -d ' ')"
if [ "$hashes" = "6" ]; then
    ok "all 6 Safari appearance renders produced distinct pixel PNGs"
else
    bad "expected 6 distinct Safari PNGs, got $hashes"
fi

# Confirm Clear Light and Clear Dark are genuinely translucent inside the squircle (not opaque grey)
python3 - "$OUTDIR/default.png" "$OUTDIR/clearLight.png" "$OUTDIR/clearDark.png" <<'PY'
import sys, struct, zlib
def read_alpha_at(path, fx, fy):
    data = open(path, "rb").read()
    pos = 8
    w = h = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos:pos+4])[0]
        ctype = data[pos+4:pos+8]
        chunk = data[pos+8:pos+8+length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h = struct.unpack(">II", chunk[:8])
        elif ctype == b"IDAT":
            idat.extend(chunk)
    raw = zlib.decompress(bytes(idat))
    stride = 1 + w * 4
    rows = bytearray()
    for y in range(h):
        ftype = raw[y * stride]
        row = bytearray(raw[y * stride + 1 : (y + 1) * stride])
        prev = rows[(y - 1) * w * 4 : y * w * 4] if y > 0 else b"\x00" * (w * 4)
        for i in range(len(row)):
            a = row[i - 4] if i >= 4 else 0
            b = prev[i]
            c = prev[i - 4] if i >= 4 else 0
            if ftype == 1: row[i] = (row[i] + a) & 0xff
            elif ftype == 2: row[i] = (row[i] + b) & 0xff
            elif ftype == 3: row[i] = (row[i] + ((a + b) >> 1)) & 0xff
            elif ftype == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xff
        rows.extend(row)
    x, y = int(w * fx), int(h * fy)
    return rows[(y * w + x) * 4 + 3]

a_def = read_alpha_at(sys.argv[1], 0.13, 0.50)
a_cl  = read_alpha_at(sys.argv[2], 0.13, 0.50)
a_cd  = read_alpha_at(sys.argv[3], 0.13, 0.50)
print(f"squircle glass alpha: default={a_def}, clearLight={a_cl}, clearDark={a_cd}")
assert a_def >= 245, f"default should be opaque, got {a_def}"
assert 115 <= a_cl <= 170, f"clearLight should be frosted translucent (~54%), got {a_cl}"
assert 125 <= a_cd <= 185, f"clearDark should be smoked translucent (~60%), got {a_cd}"
PY
if [ $? -eq 0 ]; then
    ok "Clear Light and Clear Dark glass backgrounds are genuinely translucent"
else
    bad "Clear translucency check failed"
fi

exit $fail
