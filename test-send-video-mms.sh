#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
fail() {
    echo "[FAIL] $*"
    [[ ! -s "$TMP/ui.xml" ]] || python3 - "$TMP/ui.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
print([(x.get('text') or x.get('content-desc')) for x in ET.parse(sys.argv[1]).iter('node') if x.get('text') or x.get('content-desc')][:50])
PY
    exit 1
}
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
TMP=$(mktemp -d "$TMP/video-mms.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
mark="VideoMms$(date +%s)$$"
number="+15557${mark: -6}"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
sent=""; fixture=""; retained=""; chat=""
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    [[ -z "$fixture" ]] || adb_ shell content delete --uri "$fixture" >/dev/null
    [[ -z "$sent" ]] || adb_ shell content delete --uri "content://mms/$sent" >/dev/null
    [[ -z "$chat" ]] || db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE id=$chat; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    [[ ! "$retained" =~ ^mms-video-[a-zA-Z0-9._-]+$ ]] || adb_ shell run-as "$PKG" rm -f "files/composer-media/$retained" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am start -W -f 0x10008000 -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'fixture address already exists'
chat=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','$mark','$mark',1000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($chat,'$number');"
ffmpeg -nostdin -loglevel error -f lavfi -i color=c=blue:s=96x64:d=2 -c:v mpeg4 -threads 1 "$TMP/clip.mp4"
install_fixture() {
    local file="$1" id
    adb_ shell content insert --uri content://media/external/video/media --bind "_display_name:s:$mark.mp4" --bind mime_type:s:video/mp4 >/dev/null
    id=$(adb_ shell "content query --uri content://media/external/video/media --projection _id --where \"_display_name='$mark.mp4'\"" | tr -d '\r' | sed -nE 's/.*_id=([0-9]+).*/\1/p')
    [[ "$id" =~ ^[0-9]+$ ]] || fail 'video fixture unavailable'
    fixture="content://media/external/video/media/$id"
    adb_ shell -T content write --uri "$fixture" < "$file"
}
pick() {
    wait_for_text 'content-desc="Attach"' && tap_text Attach || fail 'missing Attach'
    wait_for_text 'text="Video"' 3 && tap_text Video || fail 'video picker action unavailable'
    wait_for_text 'Video taken' 3 && tap_contains 'Video taken' || {
        wait_for_text 'Video recorded' 2 && tap_contains 'Video recorded' || fail 'Android picker video unavailable'
    }
    if wait_for_text 'text="Done"' 1; then tap_text Done; fi
}
adb_ shell am force-stop "$PKG"
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
install_fixture "$TMP/clip.mp4"
pick
wait_for_text 'Remove video' || fail 'selected video did not enter the composer'
retained=$(db "SELECT composer FROM conversations WHERE id=$chat;" | python3 -c 'import json,sys; print(json.load(sys.stdin)["media"][0].split("/")[-1])')
[[ "$retained" =~ ^mms-video-[a-zA-Z0-9._-]+$ ]] || fail 'draft lacks a retained video'
adb_ exec-out run-as "$PKG" cat "files/composer-media/$retained" > "$TMP/draft.mp4"
cmp "$TMP/clip.mp4" "$TMP/draft.mp4" || fail 'picker selected another clip'
adb_ shell content delete --uri "$fixture" >/dev/null
fixture=""
tap_text Send || fail 'missing send action'
for _ in {1..65}; do
    sent=$(db "SELECT sys_id FROM messages WHERE conversation_id=$chat AND is_me=1 AND transport='mms' AND media_type='video' AND sys_id>0;")
    [[ "$sent" =~ ^[0-9]+$ ]] && break
    sleep .5
done
[[ "$sent" =~ ^[0-9]+$ ]] || fail 'missing MMS provider handoff'
part=$(adb_ shell content query --uri "content://mms/$sent/part" --projection _id:ct | tr -d '\r' | sed -nE 's/.*_id=([0-9]+), ct=video\/mp4.*/\1/p')
[[ "$part" =~ ^[0-9]+$ ]] || fail 'carrier handoff lacks a video/mp4 part'
adb_ exec-out content read --uri "content://mms/part/$part" > "$TMP/provider.mp4"
cmp "$TMP/clip.mp4" "$TMP/provider.mp4" || fail 'video bytes changed'
wait_for_text 'Play video' || fail 'outgoing bubble lost its playable attachment'
echo '[PASS] Selected a video in Android Photo Picker, removed its source, and verified the outgoing MMS provider bytes and playable bubble'
cp "$TMP/clip.mp4" "$TMP/large.mp4"
dd if=/dev/zero bs=1048576 count=12 >> "$TMP/large.mp4" 2>/dev/null
install_fixture "$TMP/large.mp4"
pick
wait_for_text 'content-desc="Attach"' || fail 'picker did not return to chat'
if wait_for_text 'Remove video' 2; then fail 'oversized video was attached'; fi
[[ "$(db "SELECT count(*) FROM messages WHERE conversation_id=$chat AND is_me=1;")" == 1 ]] || fail 'oversized selection created an outgoing message'
echo '[PASS] Oversized selection leaves the composer and outgoing message count unchanged'
