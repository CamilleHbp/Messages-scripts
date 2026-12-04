#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
TMP=$(mktemp -d "$TMP/outgoing-mms.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="album$suffix"
number="+15557$suffix"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'test address already in use'
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    for row in $(db "SELECT DISTINCT p.sys_id FROM message_provider_ids p JOIN messages m ON m.id=p.message_id JOIN conversations c ON m.conversation_id=c.id WHERE c.address='$number' AND p.transport='mms'"); do
        adb_ shell content delete --uri "content://mms/$row" >/dev/null
    done
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    adb_ shell run-as "$PKG" rm -f "cache/camera/$mark-1.png" "cache/camera/$mark-2.png"
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"; elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am force-stop "$PKG"
adb_ shell run-as "$PKG" mkdir -p cache/camera
python3 - "$TMP" <<'PY'
import pathlib,struct,sys,zlib
def chunk(tag,b):
    return struct.pack('>I',len(b))+tag+b+struct.pack('>I',zlib.crc32(tag+b))
for n,pixel in [(1,b'\xff\0\0'),(2,b'\0\0\xff')]:
    image=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',8,8,8,2,0,0,0))+chunk(b'IDAT',zlib.compress((b'\0'+pixel*8)*8))+chunk(b'IEND',b'')
    pathlib.Path(sys.argv[1],f'{n}.png').write_bytes(image)
PY
for n in 1 2; do
    adb_ shell -T "run-as $PKG sh -c 'cat > cache/camera/$mark-$n.png'" < "$TMP/$n.png"
done
base="content://$PKG.fileprovider/camera/$mark"
id=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','$mark','$mark',9999999900000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($id,'$number'); UPDATE conversations SET composer=json_object('draft','$mark','media',json_array('$base-1.png','$base-2.png'),'state','DRAFT','deadline',0,'sim',-1) WHERE id=$id;"
open_chat() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
}
open_chat
wait_for_text "Remove photo 2 of 2" || fail 'fixture draft not loaded'
tap_text Send || fail 'composer missing Send'
for _ in {1..35}; do
    attached=$(db "SELECT count(*) FROM messages WHERE conversation_id=$id AND sys_id>0;")
    [[ "$attached" -gt 0 ]] && break
    sleep 1
done
[[ "$attached" -gt 0 ]] || fail 'no carrier submission'
[[ "$(db "SELECT count(*) FROM messages WHERE conversation_id=$id AND is_me=1;")" == 1 ]] || fail 'the photos were sent as separate messages'
row=$(db "SELECT sys_id FROM messages WHERE conversation_id=$id AND body='$mark';")
parts=$(adb_ shell content query --uri "content://mms/$row/part" --projection _id:ct --sort _id | tr -d '\r')
images=$(awk -F'[_=,]' '/ct=image\/png/ {print $3}' <<< "$parts")
[[ $(wc -w <<< "$images") -eq 2 ]] || fail "expected two images on a single carrier row: $parts"
n=0
for part in $images; do
    n=$((n+1))
    adb_ exec-out content read --uri "content://mms/part/$part" > "$TMP/provider-$n.png"
    cmp "$TMP/$n.png" "$TMP/provider-$n.png" || fail "photo $n changed or moved"
done
[[ $(grep -c 'ct=text/plain' <<< "$parts") == 1 ]] || fail 'caption not stored exactly once'
echo '[PASS] one carrier MMS contains the caption and both unmodified photos in order'

# Recreate the saved state produced by an aggregate size rejection. No messages
# may be handed off again until the user explicitly selects separate sends.
db "UPDATE messages SET status='failed',sms_error=-2 WHERE conversation_id=$id;"
open_chat
wait_for_text "Send photos separately" || fail 'missing choice for an oversized MMS'
tap_text "Send photos separately"
for _ in {1..20}; do
    count=$(db "SELECT count(*) FROM messages WHERE conversation_id=$id AND sys_id>0 AND sys_id<>$row;")
    [[ "$count" == 2 ]] && break
    sleep 1
done
[[ "$count" == 2 ]] || fail 'explicit separate-send action did not produce both photos'
[[ "$(db "SELECT count(*) FROM messages WHERE conversation_id=$id AND body='$mark';")" == 1 ]] || fail 'separate sends duplicated the caption'
echo '[PASS] explicit separate sends keep the caption once'
