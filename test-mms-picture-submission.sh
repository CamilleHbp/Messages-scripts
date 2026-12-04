#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo 'Requires a disposable emulator.'; exit 1; }
work=$(mktemp -d "$TMP/picture-mms.XXXXXX")
marker="picture-mms-$(date +%s)-$$"
number="+1555$(date +%s | tail -c 8)"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    local row
    row=$(adb_ shell "run-as $PKG sqlite3 -cmd '.timeout 5000' databases/messages.db \"SELECT sys_id FROM messages WHERE transport='mms' AND sys_id>0 AND conversation_id IN (SELECT id FROM conversations WHERE address='$number') LIMIT 1;\"" | tr -d '\r')
    if [[ "$row" =~ ^[0-9]+$ ]]; then
        adb_ shell content delete --uri "content://mms/$row" >/dev/null
    fi
    adb_ shell "run-as $PKG rm -f cache/camera/$marker.png" >/dev/null
    adb_ shell "run-as $PKG sqlite3 -cmd '.timeout 5000' databases/messages.db \"PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';\"" >/dev/null || true
    if [[ -n "$role" && "$role" != "$PKG" ]]; then
        adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null
    elif [[ -z "$role" ]]; then
        adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    fi
    rm -rf "$work"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
python3 - "$work/image.png" <<'PY'
import struct, sys, zlib
from pathlib import Path

def chunk(tag, data):
    return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data))

width, height = 96, 64
scanlines = (b'\0' + b'\x11\x55\x77' * width) * height
Path(sys.argv[1]).write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
                             + chunk(b'IDAT', zlib.compress(scanlines)) + chunk(b'IEND', b''))
PY
adb_ shell run-as "$PKG" mkdir -p cache/camera
adb_ shell -T "run-as $PKG sh -c 'cat > cache/camera/$marker.png'" < "$work/image.png"
adb_ shell am start -W -n "$ACT" >/dev/null
# A successful callback deletes the staging file. Copy it at close, before that callback.
adb_ shell -T "run-as $PKG sh -s $marker" > "$work/pdu" <<'WATCH' &
fifo=cache/$1.fifo
mkfifo "$fifo" || exit 1
inotifyd - cache:w > "$fifo" &
notifier=$!
trap 'kill "$notifier" 2>/dev/null; rm -f "$fifo"' EXIT
while read -r -t 90 event dir name; do
    case "$name" in
        mms-send-*.dat) cat "$dir/$name"; break ;;
    esac
done < "$fifo"
WATCH
watcher=$!
sleep 1
adb_ shell am start -W -n "$ACT" --es mms_probe "content://$PKG.fileprovider/camera/$marker.png" --es mms_probe_to "$number" >/dev/null
wait "$watcher"
python3 - "$work/pdu" "$work/image.png" "$number" <<'PY'
from pathlib import Path
from io import BytesIO
import sys
import xml.etree.ElementTree as ET

wire, png = (Path(path).read_bytes() for path in sys.argv[1:3])
if not wire.startswith(b'\x8c\x80'):
    sys.exit('[FAIL] No staged M-Send.req captured on the emulator')
stream = BytesIO(wire)

def uintvar():
    result = 0
    while True:
        octet = stream.read(1)[0]
        result = (result << 7) | (octet & 0x7f)
        if octet < 128:
            return result

def field_value():
    first = stream.read(1)[0]
    if first < 32:
        length = uintvar() if first == 31 else first
        return stream.read(length)
    if first >= 128:
        return bytes([first])
    text = bytes([first])
    while (c := stream.read(1)) != b'\0':
        if not c:
            raise ValueError('Unterminated header string')
        text += c
    return text

fields = {}
while True:
    field = stream.read(1)[0]
    fields[field] = field_value()
    if field == 0x84:  # Content-Type is the last message header.
        break

parts = []
for _ in range(uintvar()):
    headers_len, data_len = uintvar(), uintvar()
    parts.append((stream.read(headers_len), stream.read(data_len)))
assert len(parts) == 2 and stream.read() == b'', '[FAIL] expected a two-part picture message'
(smil_headers, smil), (image_headers, image) = parts
image_name = ET.fromstring(smil).find('.//{*}img').get('src').encode()
checks = {}
checks['the send request omits the provider-only message size'] = 0x8e not in fields
checks['headers follow platform submission order'] = list(fields) == [
    0x8c, 0x98, 0x8d, 0x85, 0x89, 0x97, 0x8a, 0x88, 0x8f, 0x86, 0x90, 0x84,
]
checks['the PDU belongs to this synthetic recipient'] = fields[0x97].endswith(sys.argv[3].encode() + b'/TYPE=PLMN\0')
checks['the carrier supplies the sending address'] = fields[0x89] == b'\x81'
checks['image is reachable by its SMIL source'] = b'\x8e' + image_name + b'\0' in image_headers
checks['SMIL has an explicit content location'] = b'\x8esmil.xml\0' in smil_headers
checks['the carrier receives the original size-compliant PNG'] = image == png
for label, passed in checks.items():
    print(('[PASS]' if passed else '[FAIL]'), label)
sys.exit(int(not all(checks.values())))
PY
