#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || exit 1
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
fail() { echo "[FAIL] $*" >&2; exit 1; }
marker="blocked-picture-$(date +%s)-$$"
suffix=$(printf '%06d' "$((($(date +%s) + $$) % 1000000))")
allowed="+16502$suffix"
blocked="+16503$suffix"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address IN ('$allowed','$blocked');")" == 0 ]] || fail "fixture numbers in use"
id=$(db "INSERT INTO conversations(address,name,group_title,group_title_custom,snippet,timestamp) VALUES('$allowed','$marker','$marker',1,'$marker',9999999900000); SELECT last_insert_rowid();")
cleanup() {
    for sys in $(db "SELECT sys_id FROM messages WHERE conversation_id=$id AND sys_id>0;"); do
        adb_ shell content delete --uri "content://mms/$sys" >/dev/null
    done
    db "PRAGMA foreign_keys=ON; DELETE FROM blocked_numbers WHERE number IN ('$allowed','$blocked'); DELETE FROM message_provider_ids WHERE message_id IN (SELECT id FROM messages WHERE conversation_id=$id); DELETE FROM messages WHERE conversation_id=$id; DELETE FROM conversations WHERE id=$id; DELETE FROM participants WHERE normalized_destination IN ('$allowed','$blocked');" >/dev/null
    adb_ shell run-as "$PKG" rm -f "cache/camera/$marker.png"
    if [[ -n "$role" && "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"; fi
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG"
db "INSERT INTO conversation_recipients VALUES($id,'$allowed'),($id,'$blocked'); INSERT INTO blocked_numbers(number,timestamp) VALUES('$blocked',1);"
adb_ shell run-as "$PKG" mkdir -p cache/camera
python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"))' |
    adb_ shell -T "run-as $PKG sh -c 'cat > cache/camera/$marker.png'"
uri="content://$PKG.fileprovider/camera/$marker.png"
mid=$(db "INSERT INTO messages(conversation_id,body,timestamp,is_me,status,media_type,media_uri) VALUES($id,'$marker',1000,1,'failed','image','$uri'); SELECT last_insert_rowid();")
open_group() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" >/dev/null
    wait_for_text "$marker" && tap_contains "$marker" && wait_for_text Retry || fail "could not open failed picture in fixture group"
}
open_group
tap_text Retry || fail "retry control missing"
for i in {1..20}; do
    trace=$(adb_ logcat -d -s MmsSender | grep -F "$marker.png" | grep 'sendMms start' | tail -1 || true)
    [[ -z "$trace" ]] || break
    sleep 0.3
done
[[ "$trace" == *'addrs=1 '* ]] || fail "mixed group must hand exactly one eligible member to the MMS sender: $trace"
echo '[PASS] blocked group member excluded at handoff'
db "INSERT INTO blocked_numbers(number,timestamp) VALUES('$allowed',1); UPDATE messages SET status='failed',sms_error=0,media_uri='$uri' WHERE id=$mid;"
open_group
tap_text Retry || fail "retry control missing after block list changed"
for i in {1..20}; do
    state=$(db "SELECT status || '|' || sms_error FROM messages WHERE conversation_id=$id ORDER BY id DESC LIMIT 1;")
    [[ "$state" != 'failed|-1' ]] || break
    sleep 0.3
done
[[ "$state" == 'failed|-1' ]] || fail "all-blocked group should retain a failed row with a recipient explanation"
[[ $(adb_ logcat -d -s MmsSender | grep -F "$marker.png" | grep -c 'sendMms start') == 1 ]] || fail "all-blocked picture reached transport"
wait_for_text "No unblocked recipients can receive this picture." || fail "blocked-recipients explanation missing"
echo '[PASS] all-blocked group retained a failure reason without calling transport'
