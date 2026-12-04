#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo '[FAIL] requires a disposable emulator'; exit 1; }
db() { adb_ shell "run-as $PKG sqlite3 -cmd '.timeout 5000' databases/messages.db \"$1\"" | tr -d '\r'; }
fail() { echo "[FAIL] $1"; exit 1; }
suffix=$(printf '%06d' "$(( ($(date +%s) + $$) % 1000000 ))")
marker="FwdGroup$suffix"
source_number="+15551$suffix"
primary="+15552$suffix"
second="+15553$suffix"
name="Family$marker"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    local linked transport row
    linked=$(db "SELECT sys_transport,sys_id FROM (SELECT transport AS sys_transport,sys_id FROM messages WHERE body IN ('$marker-text','$marker-photo') UNION SELECT p.transport,p.sys_id FROM message_provider_ids p JOIN messages m ON m.id=p.message_id WHERE m.body IN ('$marker-text','$marker-photo')) WHERE sys_id>0;") || true
    while IFS='|' read -r transport row; do
        [[ "$transport" =~ ^(sms|mms)$ && "$row" =~ ^[0-9]+$ ]] || continue
        adb_ shell content delete --uri "content://$transport/$row" </dev/null >/dev/null
    done <<< "$linked"
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$source_number','$primary','$second'); DELETE FROM participants WHERE normalized_destination IN ('$source_number','$primary','$second');" >/dev/null
    adb_ shell run-as "$PKG" rm -f "cache/camera/$marker.png"
    if [[ -n "$role" && "$role" != "$PKG" ]]; then
        adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null
    elif [[ -z "$role" ]]; then
        adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    fi
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am force-stop "$PKG"
adb_ shell run-as "$PKG" mkdir -p cache/camera
python3 -c "import base64,sys;sys.stdout.buffer.write(base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC'))" |
    adb_ shell -T "run-as $PKG sh -c 'cat > cache/camera/$marker.png'"
uri="content://$PKG.fileprovider/camera/$marker.png"
source_id=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES ('$source_number','Source$marker','$marker',9999999900000); SELECT last_insert_rowid();")
private_id=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES ('$primary','Private$marker','',9999999900001); SELECT last_insert_rowid();")
group_id=$(db "INSERT INTO conversations(address,name,group_title,group_title_custom,snippet,timestamp) VALUES ('$primary','Private$marker','$name',1,'',9999999900002); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients(conversation_id,address) VALUES ($group_id,'$primary'),($group_id,'$second'); INSERT INTO messages(conversation_id,body,timestamp,is_me,status) VALUES ($source_id,'$marker-text',1000,0,'received'); INSERT INTO messages(conversation_id,body,timestamp,is_me,status,media_type,media_uri) VALUES ($source_id,'$marker-photo',2000,0,'received','image','$uri');"
adb_ shell am start -n "$ACT" --es open_conversation_address "$source_number" >/dev/null
wait_for_text "$marker-text"
pos=$(center_of "$marker-text")
adb_ shell input swipe $pos $pos 700
wait_for_text Forward
tap_text "$marker-photo"
tap_text Forward
tap_text 'Search contacts'
type_text "$name"
wait_for_text "$name" 4 || fail 'group missing from forwarding search'
wait_for_text '2 people' 3 || fail 'group recipient count missing'
tap_text '2 people'
for attempt in {1..20}; do
    recipients=$(db "SELECT group_concat(address,'|') FROM (SELECT json_extract(e.value,'$.address') AS address FROM messages m,json_each(NULLIF(m.recipient_sends,'')) e WHERE m.conversation_id=$group_id AND m.body='$marker-text' ORDER BY address);")
    mid=$(db "SELECT id FROM messages WHERE conversation_id=$group_id AND body='$marker-photo';")
    [[ "$recipients" == "$primary|$second" && -n "$mid" ]] && break
    sleep 1
done
[[ "$recipients" == "$primary|$second" ]] || fail 'group SMS did not reach both recipients'
[[ -n "$mid" ]] || fail 'photo missing from destination group'
adb_ logcat -d -s MmsSender | grep -E "sendMms start id=$mid .*addrs=2 .*media=.*$marker.png" >/dev/null || fail 'group MMS omitted a recipient'
[[ "$(db "SELECT count(*) FROM messages WHERE conversation_id=$private_id AND body IN ('$marker-text','$marker-photo');")" == 0 ]] || fail 'forward leaked into private chat'
echo '[PASS] forwarded text and picture went to both group members in the selected thread'
