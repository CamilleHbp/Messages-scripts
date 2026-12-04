#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
fail() {
    echo "[FAIL] $*"
    if test -r "$TMP/ui.xml"; then
        python3 - "$TMP/ui.xml" <<'PYUI'
import sys, xml.etree.ElementTree as ET
print([n.get("text") or n.get("content-desc") for n in ET.parse(sys.argv[1]).iter("node") if n.get("text") or n.get("content-desc")])
PYUI
    fi
    exit 1
}
TMP=$(mktemp -d "$TMP/rich-mms.XXXXXX")
provider_db=${PROVDB:-/data/data/com.android.providers.telephony/databases/mmssms.db}
provider() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "sqlite3 '$provider_db'" | tr -d '\r'; }
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
if [[ "$(adb_ shell id -u | tr -d '\r')" != 0 ]]; then adb_ root >/dev/null; adb_ wait-for-device; fi
mark="RichMms$(date +%s)$$"
number="+1555$(printf '%07d' "$((($(date +%s)+$$)%10000000))")"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
pdu=""; saved=""; raw=""; sent=""
cleanup() {
    adb_ shell am force-stop "$PKG"
    [[ -z "$raw" ]] || adb_ shell content delete --uri "content://com.android.contacts/raw_contacts/$raw" >/dev/null
    [[ -z "$sent" ]] || adb_ shell content delete --uri "content://mms/$sent" >/dev/null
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
ffmpeg -nostdin -loglevel error -f lavfi -i color=c=blue:s=96x64:d=60 -c:v mpeg4 -threads 1 "$TMP/clip.mp4"
printf 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Test Contact %s\r\nTEL;TYPE=CELL:+15551230001\r\nTEL;TYPE=WORK:+15551230002\r\nEND:VCARD\r\n' "$mark" > "$TMP/person.vcf"
adb_ shell content insert --uri "content://mms/$pdu/part" --bind ct:s:video/mp4 --bind seq:i:0 >/dev/null
video=$(provider "SELECT _id FROM part WHERE mid=$pdu AND seq=0;")
path=$(provider "SELECT _data FROM part WHERE _id=$video;")
[[ "$path" =~ ^/data/(user(_de)?/0|data)/com.android.providers.telephony/app_parts/[[:alnum:]_.-]+$ ]] || fail 'provider did not allocate a video file'
adb_ shell -T "cat > '$path'" < "$TMP/clip.mp4"
adb_ exec-out cat "$path" > "$TMP/provider.mp4"
cmp "$TMP/clip.mp4" "$TMP/provider.mp4" || fail 'video fixture did not reach provider storage'
cardhex=$(od -An -tx1 -v "$TMP/person.vcf" | tr -d ' \n')
provider "INSERT INTO part(mid,ct,text,chset,seq) VALUES($pdu,'text/x-vcard',CAST(X'$cardhex' AS TEXT),106,1);"
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
missing=0
wait_for_text "Test Contact $mark" 3 || { echo '[FAIL] missing contact card preview'; missing=1; }
wait_for_text 'Play video' 2 || { echo '[FAIL] missing video playback control'; missing=1; }
[[ "$missing" == 0 ]] || exit 1
wait_for_text '+15551230002' 3 || fail 'missing second number'
tap_text 'Add to contacts'
wait_for_text 'Save' 5 || fail 'contact editor did not open'
python3 - "$TMP/ui.xml" <<'PYEDITOR' || fail 'editor did not receive both phone numbers'
import sys, xml.etree.ElementTree as ET
fields = ["".join(c for c in n.get("text", "") if c.isdigit()) for n in ET.parse(sys.argv[1]).iter("node")]
assert any(n.endswith("5551230001") for n in fields) and any(n.endswith("5551230002") for n in fields), fields
PYEDITOR
adb_ shell input keyevent BACK
if wait_for_text 'Discard' 1; then tap_text 'Discard'; fi
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
echo '[PASS] received card shows the name and both numbers and opens the contact editor'
wait_for_text 'Play video' 4 || fail 'video playback unavailable'
tap_text 'Play video'
wait_for_text 'Pause video' 5 || fail 'video did not start'
tap_text 'Pause video'
wait_for_text 'Resume video' 3 || fail 'video did not pause'
tap_text 'Resume video'
wait_for_text 'Pause video' 3 || fail 'video did not resume'
tap_text 'Close'
tap_text 'Save video'
for i in {1..15}; do
    saved=$(adb_ shell su 2000 content query --uri content://media/external/downloads --projection _id:_display_name | sed -nE "s/.*_id=([0-9]+), _display_name=MMS-$video[.].*/\1/p" | tail -1)
    [[ -z "$saved" ]] || break
    sleep 0.4
done
[[ "$saved" =~ ^[0-9]+$ ]] || fail 'video did not save'
adb_ exec-out su 2000 content read --uri "content://media/external/downloads/$saved" > "$TMP/saved.mp4"
cmp "$TMP/clip.mp4" "$TMP/saved.mp4" || fail 'video bytes changed'
echo '[PASS] incoming video plays, pauses, resumes and saves byte-for-byte'
adb_ shell am force-stop "$PKG"
db "UPDATE messages SET rich_parts=NULL,media_type='text',body='[MMS: 2 additional/unsupported attachment(s) not displayed]' WHERE transport='mms' AND sys_id=$pdu;" >/dev/null
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
wait_for_text "Test Contact $mark" 5 && wait_for_text 'Play video' 3 || fail 'pre-upgrade MMS did not recover its old attachments'
[[ "$(db "SELECT COUNT(*) FROM messages WHERE transport='mms' AND sys_id=$pdu;")" == 1 ]] || fail 'upgrade duplicated the MMS'
echo '[PASS] cached unsupported MMS is recovered on restart without creating a duplicate'

name="Send$mark"
contacts=content://com.android.contacts
adb_ shell content insert --uri "$contacts/raw_contacts" --bind "sourceid:s:$name" >/dev/null
raw=$(adb_ shell "content query --uri $contacts/raw_contacts --projection _id --where \"sourceid='$name'\"" | sed -nE 's/.*_id=([0-9]+).*/\1/p' | tail -1)
[[ "$raw" =~ ^[0-9]+$ ]] || fail 'could not seed synthetic contact'
adb_ shell content insert --uri "$contacts/data" --bind "raw_contact_id:i:$raw" --bind mimetype:s:vnd.android.cursor.item/name --bind "data1:s:$name" >/dev/null
adb_ shell content insert --uri "$contacts/data" --bind "raw_contact_id:i:$raw" --bind mimetype:s:vnd.android.cursor.item/phone_v2 --bind data1:s:+15551230003 >/dev/null
tap_text 'Attach'
tap_text 'Contact card'
wait_for_text "$name" 5 || fail 'contact picker did not list the synthetic contact'
tap_text "$name"
if wait_for_text 'Done' 1; then tap_text 'Done'; fi
wait_for_text 'Remove contact card' 5 || fail 'selected contact not attached'
tap_text 'Send'
for i in {1..95}; do
    sent=$(db "SELECT sys_id FROM messages WHERE is_me=1 AND media_type='contact' AND sys_id>0 AND conversation_id IN (SELECT id FROM conversations WHERE address='$number') LIMIT 1;")
    [[ "$sent" =~ ^[0-9]+$ ]] && break
    sleep .5
done
[[ "$sent" =~ ^[0-9]+$ ]] || fail 'no contact MMS carrier handoff'
card=$(provider "SELECT _id FROM part WHERE mid=$sent AND lower(ct) IN ('text/vcard','text/x-vcard');")
[[ "$card" =~ ^[0-9]+$ ]] || fail 'missing outgoing vCard part on provider row'
adb_ exec-out content read --uri "content://mms/part/$card" > "$TMP/sent.vcf"
grep -Fq "FN:$name" "$TMP/sent.vcf" && grep -Fq 'TEL:+15551230003' "$TMP/sent.vcf" || fail 'outgoing contact bytes differ'
echo '[PASS] contact picker selection sends the chosen name and number as a vCard MMS'
