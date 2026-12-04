#!/usr/bin/env bash
# Pass "picker" to exercise replacing and adding photos through Android Photo Picker.
source "$(dirname "$0")/env.sh"
set -euo pipefail
fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
TMP=$(mktemp -d "$TMP/scheduled-edit.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="edit$suffix"
number="+15559$suffix"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'test address already in use'
cleanup() {
    if [[ "${1:-}" == picker ]]; then
        picker=$(adb_ shell cmd package resolve-activity --brief -a android.provider.action.PICK_IMAGES -t 'image/*' | tr -d '\r' | tail -1)
        if [[ "$picker" == org.*/* || "$picker" == com.*/* ]]; then adb_ shell am force-stop "${picker%%/*}"; fi
    fi
    adb_ shell am force-stop "$PKG" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM scheduled_messages WHERE address='$number'; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"; elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    if [[ -n "$uri" ]]; then adb_ shell content delete --uri "$uri" >/dev/null; fi
    rm -rf "$TMP"
}
uri=""
trap 'cleanup "${1:-}"' EXIT
id=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','$mark','$mark',9999999900000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($id,'$number');"
deadline=$((($(date +%s)/60*60+86423)*1000))
row=$(db "INSERT INTO scheduled_messages(address,body,timestamp,conversation_id,sub_id) VALUES('$number','$mark',$deadline,$id,7); SELECT last_insert_rowid();")
for slot in 0 1; do
    png=$(python3 - "$slot" <<'PY'
import struct,sys,zlib
def chunk(tag,b):
    return struct.pack('>I',len(b))+tag+b+struct.pack('>I',zlib.crc32(tag+b))
pixel=(b'\xff\0\0',b'\0\0\xff')[int(sys.argv[1])]
print((b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',1,1,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b'\0'+pixel))+chunk(b'IEND',b'')).hex().upper())
PY
)
    db "INSERT INTO scheduled_photo_chunks VALUES($row,$slot,0,'image/png',X'$png');"
done
open_editor() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
    wait_for_text "$1" || fail 'scheduled chat entry missing'
    for attempt in 1 2 3; do
        tap_text "$1" || continue
        wait_for_text 'Scheduled messages' 3 && break
    done
    if ! wait_for_text 'Edit scheduled message' 4 || ! tap_text 'Edit scheduled message'; then
        python3 - "$TMP/ui.xml" <<'PYUI'
import sys, xml.etree.ElementTree as ET
print([n.get("text") or n.get("content-desc") for n in ET.parse(sys.argv[1]).iter("node") if n.get("text") or n.get("content-desc")])
PYUI
        fail 'missing Edit scheduled message'
    fi
    wait_for_text 'Add photos' || fail 'editor missing'
}
if [[ "${1:-}" == picker ]]; then
    adb_ shell content insert --uri content://media/external/images/media --bind "_display_name:s:$mark.png" --bind mime_type:s:image/png >/dev/null
    media_id=$(adb_ shell "content query --uri content://media/external/images/media --projection _id --where \"_display_name='$mark.png'\"" | sed -nE 's/.*_id=([0-9]+).*/\1/p' | tr -d '\r')
    [[ "$media_id" =~ ^[0-9]+$ ]] || fail 'could not create picker fixture'
    uri="content://media/external/images/media/$media_id"
    python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.argv[1]))' "$png" | adb_ shell -T content write --uri "$uri"
    open_editor "2 photos · $mark"
    tap_text Replace && wait_for_text 'Photo taken' && tap_contains 'Photo taken' || fail 'replacement photo unavailable'
    if wait_for_text 'text="Done"' 1; then tap_text Done || fail 'could not confirm replacement'; fi
    wait_for_text 'Add photos' && tap_text 'Add photos' && wait_for_text 'Photo taken' && tap_contains 'Photo taken' || fail 'cannot add new photo'
    if wait_for_text 'text="Done"' 1; then tap_text Done; else tap_contains Add; fi || fail 'could not confirm picked photo'
    wait_for_text 'Add photos' && tap_text Save || fail 'could not save picked photos'
    for _ in {1..15}; do
        result=$(db "SELECT hex(bytes) FROM scheduled_photo_chunks WHERE schedule_id=$row ORDER BY position,chunk;")
        [[ "$result" == "$(printf '%s\n' "$png" "$png" "$png")" ]] && break
        sleep .3
    done
    [[ "$result" == "$(printf '%s\n' "$png" "$png" "$png")" ]] || fail 'replacement or addition did not persist the picker bytes in order'
    echo '[PASS] Replacing and adding photos through Android Photo Picker persists the new bytes in order.'
    exit 0
fi
open_editor "2 photos · $mark"
tap_text 'Remove photo 1 of 2' && tap_text Cancel || fail 'could not cancel edit'
[[ "$(db "SELECT count(*) FROM scheduled_photo_chunks WHERE schedule_id=$row;")" == 2 ]] || fail 'cancel changed photos'
open_editor "2 photos · $mark"
tap_text 'Remove photo 1 of 2' && tap_edittext || fail 'could not edit album'
adb_ shell input keyevent KEYCODE_MOVE_END
adb_ shell input keyevent KEYCODE_9
adb_ shell input keyevent KEYCODE_BACK
tap_text Save || fail 'save missing'
for _ in {1..15}; do
    result=$(db "SELECT body,sub_id,timestamp,edit_revision FROM scheduled_messages WHERE id=$row;")
    [[ "$result" == "${mark}9|7|$deadline|1" ]] && break
    sleep .3
done
[[ "$result" == "${mark}9|7|$deadline|1" ]] || fail "wrong saved message: $result"
[[ "$(db "SELECT position,hex(bytes) FROM scheduled_photo_chunks WHERE schedule_id=$row;")" == "0|$png" ]] || fail 'retained image was altered or misplaced'
echo '[PASS] Cancel retained the album. Saving changed the caption and removed one photo, preserving remaining bytes, time and SIM.'
open_editor "1 photo · ${mark}9"
tap_text 'Change send time' && tap_text Next && tap_text Schedule && tap_text Save || fail 'could not save edited deadline'
for _ in {1..15}; do
    result=$(db "SELECT timestamp,sub_id,edit_revision FROM scheduled_messages WHERE id=$row;")
    [[ "$result" == "$((deadline/60000*60000))|7|2" ]] && break
    sleep .3
done
[[ "$result" == "$((deadline/60000*60000))|7|2" ]] || fail 'edited time was not persisted'
open_editor "1 photo · ${mark}9"
db "UPDATE scheduled_messages SET body='newer',edit_revision=edit_revision+1 WHERE id=$row;"
tap_text Save && wait_for_text 'This schedule changed.' || fail 'stale edit was accepted'
[[ "$(db "SELECT body FROM scheduled_messages WHERE id=$row;")" == newer ]] || fail 'stale edit overwrote newer data'
open_editor '1 photo · newer'
db "DELETE FROM scheduled_messages WHERE id=$row;"
tap_text Save && wait_for_text 'This message is no longer scheduled.' || fail 'consumed schedule not handled'
[[ "$(db "SELECT count(*) FROM scheduled_messages WHERE id=$row;")" == 0 ]] || fail 'consumed schedule was recreated'
echo '[PASS] Concurrent edits and removed schedules cannot be overwritten or recreated.'
