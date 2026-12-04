#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
fail() { echo "[FAIL] $*"; exit 1; }
TMP=$(mktemp -d "$TMP/audio.XXXXXX")
provider_db=${PROVDB:-/data/data/com.android.providers.telephony/databases/mmssms.db}
provider() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "sqlite3 '$provider_db'" | tr -d '\r'; }
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
if [[ "$(adb_ shell id -u | tr -d '\r')" != 0 ]]; then adb_ root >/dev/null; adb_ wait-for-device; fi
mark="Audio$(date +%s)$$"
number="+1555$(printf '%07d' "$((($(date +%s)+$$)%10000000))")"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
pdu=""; saved=""
cleanup() {
    adb_ shell am force-stop "$PKG"
    [[ -z "$saved" ]] || adb_ shell su 2000 content delete --uri "content://media/external/downloads/$saved" >/dev/null
    [[ -z "$pdu" ]] || adb_ shell content delete --uri "content://mms/$pdu" >/dev/null
    provider "DELETE FROM threads WHERE recipient_ids IN (SELECT CAST(_id AS TEXT) FROM canonical_addresses WHERE address='$number'); DELETE FROM canonical_addresses WHERE address='$number';" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    rm -rf "$TMP"
}
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number';")" == 0 ]] || fail 'fixture number in use'
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG"
adb_ shell am force-stop "$PKG"
db "INSERT INTO conversations(address,name,timestamp) VALUES('$number','$mark',1000); INSERT INTO conversation_recipients VALUES(last_insert_rowid(),'$number');"
pdu=$(provider "INSERT INTO canonical_addresses(address) VALUES('$number'); INSERT INTO threads(recipient_ids,date) VALUES(CAST(last_insert_rowid() AS TEXT),strftime('%s','now')*1000); INSERT INTO pdu(thread_id,date,msg_box,m_type,read,tr_id) VALUES(last_insert_rowid(),strftime('%s','now'),1,132,1,'$mark'); SELECT last_insert_rowid();")
provider "INSERT INTO addr(msg_id,address,type,charset) VALUES($pdu,'$number',137,106);"
adb_ shell content insert --uri "content://mms/$pdu/part" --bind ct:s:audio/wav --bind seq:i:1 >/dev/null
part=$(provider "SELECT _id FROM part WHERE mid=$pdu AND seq=1;")
python3 - "$TMP/clip.wav" <<'PY'
import sys,wave
with wave.open(sys.argv[1],'wb') as f:
    f.setparams((1,2,8000,0,'NONE',''))
    f.writeframes(bytes(8000*2*45))
PY
adb_ shell -T content write --uri "content://mms/part/$part" < "$TMP/clip.wav"
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
wait_for_text "Play audio 1" 6 || { db "SELECT id,conversation_id,media_type,audio_part_ids FROM messages WHERE sys_id=$pdu AND transport='mms';"; ui_tags | sed -nE 's/.* text="([^"]+)".*/\1/p'; fail 'audio-only MMS has no playback control'; }
tap_text 'Play audio 1'
wait_for_text 'Pause audio 1' 4 || fail 'audio did not start'
tap_text 'Pause audio 1'
wait_for_text 'Play audio 1' 4 || fail 'audio did not pause'
tap_text 'Play audio 1'
wait_for_text 'Pause audio 1' 4 || fail 'audio did not resume'
echo '[PASS] audio-only MMS offers play, pause and resume'
tap_text 'Save audio'
for i in {1..15}; do
    saved=$(adb_ shell su 2000 content query --uri content://media/external/downloads --projection _id:_display_name | sed -nE "s/.*_id=([0-9]+), _display_name=MMS-$part[.].*/\1/p" | tail -1)
    [[ -z "$saved" ]] || break
    sleep 0.4
done
[[ "$saved" =~ ^[0-9]+$ ]] || fail 'no saved download'
adb_ exec-out su 2000 content read --uri "content://media/external/downloads/$saved" > "$TMP/saved.wav"
cmp "$TMP/clip.wav" "$TMP/saved.wav" || fail 'saved audio differs'
echo '[PASS] saved clip is byte-identical to the received MMS part'
