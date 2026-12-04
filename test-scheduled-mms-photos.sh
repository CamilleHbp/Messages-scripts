#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
TMP=$(mktemp -d "$TMP/scheduled-photos.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="schedphotos$suffix"
number="+15557$suffix"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'test address already in use'
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    for row in $(db "SELECT DISTINCT p.sys_id FROM message_provider_ids p JOIN messages m ON m.id=p.message_id JOIN conversations c ON m.conversation_id=c.id WHERE c.address='$number' AND p.transport='mms'"); do
        adb_ shell content delete --uri "content://mms/$row" >/dev/null
    done
    db "PRAGMA foreign_keys=ON; DELETE FROM scheduled_messages WHERE address='$number'; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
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
sim=$(adb_ shell settings get global multi_sim_sms | tr -d '\r')
if [[ ! "$sim" =~ ^[0-9]+$ ]]; then
    sim=$(adb_ shell "content query --uri content://telephony/siminfo --projection _id:sim_id" | sed -nE 's/.*_id=([0-9]+), sim_id=[0-9]+.*/\1/p' | head -1)
fi
[[ "$sim" =~ ^[0-9]+$ ]] || fail 'requires an active test subscription'
db "INSERT INTO conversation_recipients VALUES($id,'$number');"
seed_draft() {
    db "UPDATE conversations SET composer=json_object('draft','$mark','media',json_array('$base-1.png','$base-2.png'),'state','DRAFT','deadline',0,'sim',$sim) WHERE id=$id;"
}
open_chat() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
}
queue_album() {
    seed_draft
    open_chat
    wait_for_text 'Remove photo 2 of 2' || fail 'photo draft did not open'
    wait_for_text 'Schedule' 2 && tap_text Schedule || fail 'missing Schedule action for an album'
    tap_text Next && tap_text Schedule || fail 'could not confirm schedule'
    for _ in {1..15}; do
        queued=$(db "SELECT id FROM scheduled_messages WHERE conversation_id=$id AND body='$mark';")
        [[ "$queued" =~ ^[0-9]+$ ]] && break
        sleep 1
    done
    [[ "$queued" =~ ^[0-9]+$ ]] || fail 'album was not queued'
    [[ "$(db "SELECT COUNT(DISTINCT position) FROM scheduled_photo_chunks WHERE schedule_id=$queued;")" == 2 ]] || fail 'queued album lost photos'
}
queue_album
wait_for_text "2 photos · $mark" && tap_text "2 photos · $mark" || fail 'scheduled album summary missing'
tap_text 'Cancel scheduled message' && wait_for_text 'Keep scheduled' && tap_text 'Cancel scheduled message' || fail 'could not cancel album'
for _ in {1..10}; do
    [[ "$(db "SELECT COUNT(*) FROM scheduled_messages WHERE id=$queued;")" == 0 ]] && break
    sleep .3
done
[[ "$(db "SELECT COUNT(*) FROM scheduled_photo_chunks WHERE schedule_id=$queued;")" == 0 ]] || fail 'canceled schedule retained attachment bytes'
[[ "$(db "SELECT COUNT(*) FROM messages WHERE conversation_id=$id;")" == 0 ]] || fail 'canceling sent a photo'
echo '[PASS] scheduled album identifies both photos and cancels without sending or retaining their bytes'

queue_album
[[ "$(db "SELECT sub_id FROM scheduled_messages WHERE id=$queued;")" == "$sim" ]] || fail 'schedule lost SIM'
adb_ shell run-as "$PKG" rm -f "cache/camera/$mark-1.png" "cache/camera/$mark-2.png"
db "UPDATE scheduled_messages SET timestamp=1000 WHERE id=$queued;"
# An elapsed deadline after a real reboot exercises BOOT_COMPLETED and the restored alarm.
adb_ reboot
adb_ wait-for-device
for _ in {1..120}; do
    [[ "$(adb_ shell getprop sys.boot_completed | tr -d '\r')" == 1 ]] && break
    sleep 2
done
[[ "$(adb_ shell getprop sys.boot_completed | tr -d '\r')" == 1 ]] || fail 'emulator reboot timed out'
adb_ shell input keyevent KEYCODE_WAKEUP
adb_ shell wm dismiss-keyguard
# Android may queue BOOT_COMPLETED behind other installed applications for several minutes.
for _ in {1..300}; do
    row=$(db "SELECT sys_id FROM messages WHERE conversation_id=$id AND body='$mark' AND sys_id>0;")
    [[ "$row" =~ ^[0-9]+$ ]] && break
    sleep 1
done
[[ "$row" =~ ^[0-9]+$ ]] || fail 'no scheduled MMS handed off after reboot'
[[ "$(db "SELECT sub_id FROM messages WHERE conversation_id=$id AND body='$mark';")" == "$sim" ]] || fail 'outgoing MMS lost scheduled SIM'
[[ "$(db "SELECT COUNT(*) FROM scheduled_messages WHERE id=$queued;")" == 0 ]] || fail 'schedule not consumed'
# Startup re-arms every outstanding schedule. A schedule already claimed must stay consumed.
open_chat
parts=$(adb_ shell content query --uri "content://mms/$row/part" --projection _id:ct --sort _id | tr -d '\r')
images=$(awk -F'[_=,]' '/ct=image\/png/ {print $3}' <<< "$parts")
[[ $(wc -w <<< "$images") -eq 2 ]] || fail 'MMS missing photos'
n=0
for part in $images; do
    n=$((n+1))
    adb_ exec-out content read --uri "content://mms/part/$part" > "$TMP/provider-$n.png"
    cmp "$TMP/$n.png" "$TMP/provider-$n.png" || fail "photo $n changed or moved"
done
[[ "$(grep -c 'ct=text/plain' <<< "$parts")" == 1 ]] || fail 'caption not stored exactly once'
[[ "$(db "SELECT COUNT(*) FROM messages WHERE conversation_id=$id AND body='$mark';")" == 1 ]] || fail 'duplicate message'
echo '[PASS] after source deletion and reboot one MMS retains the scheduled SIM, caption and two original photos in order'
