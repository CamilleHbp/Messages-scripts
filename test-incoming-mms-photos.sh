#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
pass() { echo "[PASS] $*"; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
if [[ "$(adb_ shell id -u | tr -d '\r')" != 0 ]]; then
    adb_ root >/dev/null
    adb_ wait-for-device
    [[ "$(adb_ shell id -u | tr -d '\r')" == 0 ]] || fail 'requires a rootable emulator for the MMS provider fixture'
fi
TMP=$(mktemp -d "$TMP/incoming-photos.XXXXXX")
provider_db=${PROVDB:-/data/data/com.android.providers.telephony/databases/mmssms.db}
provider() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "sqlite3 '$provider_db'" | tr -d '\r'; }
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="InboundPhotos$suffix"
source_number="+15554$suffix"
target="+15553$suffix"
saved=""
pdu=""
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    if [[ -n "$saved" ]]; then adb_ shell su 2000 content delete --uri "content://media/external/images/media/$saved" >/dev/null; fi
    if [[ -n "$pdu" ]]; then adb_ shell content delete --uri "content://mms/$pdu" >/dev/null; fi
    for id in $(db "SELECT sys_id FROM messages WHERE body='$mark' AND is_me=1 AND transport='mms' AND sys_id>0;"); do
        adb_ shell content delete --uri "content://mms/$id" >/dev/null
    done
    provider "DELETE FROM threads WHERE recipient_ids IN (SELECT CAST(_id AS TEXT) FROM canonical_addresses WHERE address='$source_number'); DELETE FROM canonical_addresses WHERE address='$source_number';" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$source_number','$target'); DELETE FROM participants WHERE normalized_destination IN ('$source_number','$target');" >/dev/null
    if [[ -n "$role" && "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"; fi
    rm -rf "$TMP"
}
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address IN ('$source_number','$target');")" == 0 ]] || fail 'fixture address already in use'
[[ "$(provider "SELECT count(*) FROM canonical_addresses WHERE address='$source_number';")" == 0 ]] || fail 'fixture sender already in provider'
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am force-stop "$PKG"
provider "BEGIN; INSERT INTO canonical_addresses(address) VALUES('$source_number'); INSERT INTO threads(recipient_ids,date) VALUES(CAST(last_insert_rowid() AS TEXT),strftime('%s','now')*1000); INSERT INTO pdu(thread_id,date,msg_box,m_type,read,sub_id,tr_id) VALUES(last_insert_rowid(),strftime('%s','now'),1,132,1,-1,'$mark'); INSERT INTO addr(msg_id,address,type,charset) SELECT _id,'$source_number',137,106 FROM pdu WHERE tr_id='$mark'; INSERT INTO part(mid,ct,text,chset,seq) SELECT _id,'text/plain','$mark',106,0 FROM pdu WHERE tr_id='$mark'; COMMIT;"
pdu=$(provider "SELECT _id FROM pdu WHERE tr_id='$mark';")
python3 - "$TMP" <<'PY'
import pathlib,struct,sys,zlib
def chunk(tag, data):
    return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
for seq,color in [(1,b'\xff\0\0'),(2,b'\0\0\xff')]:
    raw=(b'\0'+color*160)*120
    pathlib.Path(sys.argv[1],f'{seq}.png').write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',160,120,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))
PY
# Insert out of display order to verify that the provider part sequence wins over its ID.
for seq in 2 1; do
    adb_ shell content insert --uri "content://mms/$pdu/part" --bind ct:s:image/png --bind seq:i:"$seq" --bind cl:s:"$mark-$seq.png" >/dev/null
    part=$(provider "SELECT _id FROM part WHERE mid=$pdu AND seq=$seq;")
    [[ "$part" =~ ^[0-9]+$ ]] || fail "could not create MMS picture $seq"
    adb_ shell -T content write --uri "content://mms/part/$part" < "$TMP/$seq.png"
done
first=$(provider "SELECT _id FROM part WHERE mid=$pdu AND seq=1;")
second=$(provider "SELECT _id FROM part WHERE mid=$pdu AND seq=2;")
# An older cached row may retain a different first photo from the provider’s current sequence.
destination="Forward$mark"
db "INSERT INTO conversations(address,name,timestamp) VALUES('$target','$destination',1001); INSERT INTO conversation_recipients VALUES(last_insert_rowid(),'$target');"
src=$(db "INSERT INTO conversations(address,name,timestamp) VALUES('$source_number','$mark',1000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($src,'$source_number'); INSERT INTO messages(conversation_id,body,timestamp,is_me,status,media_type,media_uri,transport,sys_id) VALUES($src,'$mark'||char(10)||'[MMS: 1 additional/unsupported attachment(s) not displayed]',1000,0,'received','image','content://mms/part/$second','mms',$pdu);"
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$source_number" >/dev/null
wait_for_text "Photo 2 of 2" 4 || fail 'second picture is missing from existing MMS'
wait_for_text "Photo 1 of 2" 4 || fail 'first picture is missing'
[[ "$(db "SELECT body||'|'||photo_part_ids||'|'||media_uri FROM messages WHERE transport='mms' AND sys_id=$pdu;")" == "$mark|$first,$second|content://mms/part/$first" ]] || fail 'caption, sequence or message count changed'
pass 'existing MMS recovers its two pictures in provider sequence with its original caption'
adb_ shell am force-stop "$PKG"
db "DELETE FROM messages WHERE transport='mms' AND sys_id=$pdu;"
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$source_number" >/dev/null
wait_for_text "Photo 2 of 2" 4 || fail 'fresh provider import lost the second picture'
[[ "$(db "SELECT photo_part_ids FROM messages WHERE transport='mms' AND sys_id=$pdu;")" == "$first,$second" ]] || fail 'fresh import did not preserve order'
pass 'fresh MMS import keeps the same ordered pictures on a single message'
tap_text 'Photo 2 of 2' || fail 'second picture cannot open'
wait_for_text 'Save image' || fail 'photo viewer has no save action'
tap_text 'Save image'
for _ in {1..20}; do
    saved=$(adb_ shell "content query --uri content://media/external/images/media --projection _id --where \"_display_name LIKE '$mark%' AND relative_path='Pictures/Messages/'\"" | sed -nE 's/.*_id=([0-9]+).*/\1/p' | tail -1)
    [[ -z "$saved" ]] || break
    sleep 0.3
done
[[ "$saved" =~ ^[0-9]+$ ]] || fail 'could not find saved picture in gallery'
adb_ exec-out content read --uri "content://media/external/images/media/$saved" > "$TMP/saved.png"
cmp "$TMP/2.png" "$TMP/saved.png" || fail 'saved picture differs from the selected blue PNG'
pass 'saving the second picture writes the selected original bytes'
tap_text 'Forward'
wait_for_text 'Search contacts' && tap_text 'Search contacts' && type_text "ForwardInbound" || fail 'forward picker did not open'
wait_for_text "$destination" && tap_text "$destination" || fail 'could not choose destination'
for _ in {1..25}; do
    row=$(db "SELECT id FROM messages WHERE body='$mark' AND is_me=1 AND conversation_id IN (SELECT id FROM conversations WHERE address='$target') LIMIT 1;")
    [[ -n "$row" ]] && adb_ logcat -d -s MmsSender | grep -F "sendMms start id=$row " | grep -F "content://mms/part/$second" >/dev/null && break
    sleep 0.3
done
[[ -n "$row" ]] && adb_ logcat -d -s MmsSender | grep -F "sendMms start id=$row " | grep -F "content://mms/part/$second" >/dev/null || fail 'forward did not hand the selected second photo to the MMS sender'
[[ "$(db "SELECT COUNT(*) FROM messages WHERE is_me=1 AND conversation_id IN (SELECT id FROM conversations WHERE address='$target');")" == 1 ]] || fail 'forward also sent another picture'
pass 'forwarding from the preview sends exactly the selected picture'
