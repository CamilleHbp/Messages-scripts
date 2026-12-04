#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
TMP=$(mktemp -d "$TMP/small-retry.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="retry$suffix"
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
import pathlib,random,struct,sys,zlib
def chunk(tag,b):
    return struct.pack('>I',len(b))+tag+b+struct.pack('>I',zlib.crc32(tag+b))
for n in (1,2):
    rng=random.Random(n)
    data=b''.join(b'\0'+bytes(rng.randrange(256) for _ in range(160*3)) for _ in range(160))
    image=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',160,160,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(data))+chunk(b'IEND',b'')
    pathlib.Path(sys.argv[1],f'{n}.png').write_bytes(image)
PY
for n in 1 2; do
    adb_ shell -T "run-as $PKG sh -c 'cat > cache/camera/$mark-$n.png'" < "$TMP/$n.png"
done
base="content://$PKG.fileprovider/camera/$mark"
id=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','$mark','$mark',9999999900000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($id,'$number'),($id,'+15550109998'); UPDATE conversations SET composer=json_object('draft','$mark','media',json_array('$base-1.png','$base-2.png'),'state','DRAFT','deadline',0,'sim',-1) WHERE id=$id;"
open_chat() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
}
test_album_retry() {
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
    original=$(db "SELECT id||'|'||sub_id||'|'||photo_uris FROM messages WHERE conversation_id=$id;")
    # A recipient added since the failure must not receive the older message.
    db "INSERT INTO conversation_recipients VALUES($id,'+15550109997'); UPDATE messages SET status='failed',sms_error=4,mms_http_status=413 WHERE conversation_id=$id;"
    open_chat
    wait_for_text "Retry with smaller photos" 4 || fail 'missing smaller-photo retry'
    tap_text "Retry with smaller photos"
    for _ in {1..25}; do
        updated=$(db "SELECT sys_id FROM messages WHERE conversation_id=$id AND body='$mark';")
        [[ "$updated" =~ ^[0-9]+$ && "$updated" != "$row" && "$updated" != 0 ]] && break
        sleep 1
    done
    [[ "$updated" != "$row" && "$updated" != 0 ]] || fail 'smaller retry did not submit'
    [[ "$(db "SELECT id||'|'||sub_id||'|'||photo_uris FROM messages WHERE conversation_id=$id;")" == "$original" ]] || fail 'album, SIM or original references changed'
    parts() { adb_ shell content query --uri "content://mms/$1/part" --projection _id:ct --sort _id | tr -d '\r'; }
    addresses() { adb_ shell content query --uri "content://mms/$1/addr" --projection address:type | sed -n 's/.*address=\([^,]*\), type=151.*/\1/p' | sort; }
    [[ "$(addresses "$updated")" == "$(printf '%s\n' "$number" '+15550109998' | sort)" ]] || fail 'retry sent to changed membership'
    newparts=$(parts "$updated")
    [[ $(grep -c 'ct=image/' <<< "$newparts") == 2 ]] || fail 'retry lost album parts'
    [[ $(grep -c 'ct=text/plain' <<< "$newparts") == 1 ]] || fail 'retry lost caption'
    caption=$(adb_ shell content query --uri "content://mms/$updated/part" --projection ct:text)
    grep -Fq "ct=text/plain, text=$mark" <<< "$caption" || fail 'retry changed the caption'
    sim_for_row() { adb_ shell content query --uri "content://mms/$1" --projection sub_id | sed -n 's/.*sub_id=//p' | tr -d '\r'; }
    [[ "$(sim_for_row "$updated")" == "$(sim_for_row "$row")" ]] || fail 'retry changed the carrier subscription'
    for which in "$row" "$updated"; do
        n=0
        for part in $(parts "$which" | awk -F'[_=,]' '/ct=image\// {print $3}'); do
            n=$((n+1))
            adb_ exec-out content read --uri "content://mms/part/$part" > "$TMP/$which-$n"
        done
    done
    for n in 1 2; do
        [[ -s "$TMP/$updated-$n" && $(wc -c < "$TMP/$updated-$n") -lt $(wc -c < "$TMP/$row-$n") ]] || fail "photo $n was not smaller"
        adb_ exec-out run-as "$PKG" cat "cache/camera/$mark-$n.png" > "$TMP/original-$n"
        cmp "$TMP/$n.png" "$TMP/original-$n" || fail "original photo $n changed"
    done
    echo '[PASS] smaller retry submitted two smaller photos together, preserving recipients, caption, SIM and originals'
}

if [[ "${1:-}" == --legacy-only ]]; then
    db "UPDATE conversations SET composer='' WHERE id=$id;"
else
    test_album_retry
fi

# A failed group created by an older app may have neither a snapshot nor an
# outbox row. A retry must ask the user to select recipients in a new message.
prior_rows=$(db "SELECT count(*) FROM messages WHERE conversation_id=$id;")
db "INSERT INTO messages(conversation_id,body,is_me,timestamp,status,transport,media_type,media_uri,photo_uris) VALUES($id,'legacy-$mark',1,9999999900100,'failed','mms','image','$base-1.png',json_array('$base-1.png'));"
# The previously submitted emulator MMS may also have failed. Scope this tap
# to the new message by temporarily marking the synthetic first row sent.
db "UPDATE messages SET status='sent' WHERE conversation_id=$id AND body='$mark';"
open_chat
wait_for_text "legacy-$mark" 5 || fail 'legacy group fixture not visible'
wait_for_text "Retry with smaller photos" 5 && tap_text "Retry with smaller photos" || fail 'legacy retry not available'
wait_for_text "Original recipients unavailable" 5 || fail 'legacy group recipients were guessed'
[[ "$(db "SELECT sys_id FROM messages WHERE conversation_id=$id AND body='legacy-$mark';")" == 0 ]] || fail 'legacy retry reached the carrier'
echo '[PASS] legacy local-only group retry requires choosing recipients again'
db "UPDATE messages SET status='failed',sms_error=-2,photo_uris=json_array('$base-1.png','$base-2.png') WHERE conversation_id=$id AND body='legacy-$mark';"
open_chat
wait_for_text "Send photos separately" 5 && tap_text "Send photos separately" || fail 'legacy split action not available'
wait_for_text "Original recipients unavailable" 5 || fail 'legacy split guessed recipients'
[[ "$(db "SELECT count(*) FROM messages WHERE conversation_id=$id;")" == "$((prior_rows + 1))" ]] || fail 'legacy split created extra sends'
echo '[PASS] splitting an older group album also preserves the recipient boundary'
