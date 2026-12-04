#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
scratch=$(mktemp -d "$TMP/notification-preview.XXXXXX")
number="+15557$(printf '%06d' "$((($(date +%s)+$$)%1000000))")"
marker="Preview$(date +%s)$$"
prefs=shared_prefs/messages_settings.xml
python3 - "$scratch/photo.png" <<'PYIMAGE'
import pathlib,struct,sys,zlib
def chunk(tag, data):
    return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
pixels=(b'\0'+b'\xff\x80\0'*8)*8
pathlib.Path(sys.argv[1]).write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',8,8,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(pixels))+chunk(b'IEND',b''))
PYIMAGE
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
permitted=$(adb_ shell dumpsys package "$PKG" | grep -F 'android.permission.POST_NOTIFICATIONS: granted=true' || true)
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
posted_record() {
    adb_ shell dumpsys notification --noredact | tr -d '\r' | awk -v id="$1" -v pkg="$PKG" '
                /^  (Snoozed notifications|Enqueued Notification|Notification listeners|Historical notifications)/{exit}
                /NotificationRecord\(/{show=index($0,"pkg="pkg" ") && $0 ~ ("id="id" ")}
                show { print }' || true
}
fail() { echo "[FAIL] $*"; exit 1; }
adb_ shell am start -W -n "$ACT" >/dev/null
adb_ shell am force-stop "$PKG"
adb_ exec-out run-as "$PKG" cat "$prefs" > "$scratch/old.xml"
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'fixture already exists'
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$scratch/old.xml"
    adb_ shell "content delete --uri content://sms --where \"address='$number' AND body LIKE '$marker%'\"" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    if [[ -z "$permitted" ]]; then adb_ shell pm revoke "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true; fi
    if [[ -f "$scratch/images" ]]; then
        while read -r path; do adb_ shell run-as "$PKG" rm -f "$path" >/dev/null; done < "$scratch/images"
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null
for mode in legacy SENDER HIDDEN FULL; do
    adb_ shell am force-stop "$PKG"
    python3 - "$scratch/old.xml" "$mode" <<'PY' | adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
for n in list(root):
    if n.get('name') in ('notification_preview','privacy_mode','notifications_enabled'):root.remove(n)
ET.SubElement(root,'boolean',name='notifications_enabled',value='true')
ET.SubElement(root,'boolean',name='privacy_mode',value='true' if sys.argv[2]=='legacy' else 'false')
if sys.argv[2]!='legacy':ET.SubElement(root,'string',name='notification_preview').text=sys.argv[2]
print(ET.tostring(root,encoding='unicode'))
PY
    adb_ shell am start -W -n "$ACT" >/dev/null
    adb_ shell input keyevent KEYCODE_HOME
    : > "$scratch/record"
    if [[ "$mode" != legacy ]]; then
        image="cache/$marker-$mode.png"
        source="file:///data/user/0/$PKG/$image"
        digest=$(python3 -c 'import sys,functools;print(functools.reduce(lambda h,c:(31*h+ord(c))%2**32,sys.argv[1],0))' "$source")
        prepared="cache/notif/n_$digest.jpg"
        printf '%s\n' "$image" "$prepared" >> "$scratch/images"
        adb_ shell -T "run-as $PKG sh -c 'cat > $image'" < "$scratch/photo.png"
        db "UPDATE messages SET media_type='image',media_uri='$source' WHERE id=(SELECT MAX(id) FROM messages WHERE conversation_id=$cid); UPDATE conversations SET unread_count=4 WHERE id=$cid;" >/dev/null
    fi
    adb_ emu sms send "$number" "$marker$mode" >/dev/null
    for _ in {1..45}; do
        cid=$(db "SELECT conversation_id FROM messages WHERE body='$marker$mode' LIMIT 1;")
        if [[ "$cid" =~ ^[0-9]+$ ]]; then
            posted_record "$cid" > "$scratch/record"
            grep -q "notification_message_id" "$scratch/record" && break
        fi
        sleep 1
    done
    [[ -s "$scratch/record" ]] && grep -q "notification_message_id" "$scratch/record" || fail "notification missing in $mode"
    if [[ "$mode" == FULL ]]; then
        adb_ shell run-as "$PKG" test -s "$prepared" || fail 'full preview lost its unread picture'
    elif [[ "$mode" != legacy ]] && adb_ shell run-as "$PKG" test -s "$prepared"; then
        fail "$mode published an unread MMS picture to System UI"
    fi
    case "$mode" in
      FULL) grep -F "$marker$mode" "$scratch/record" >/dev/null && grep -F 'MessagingStyle' "$scratch/record" >/dev/null || fail 'full preview lost history' ;;
      *) if grep -F "$marker" "$scratch/record" >/dev/null || grep -Eq 'MessagingStyle|android\.messages=|content://[^ ]*/notif/' "$scratch/record"; then fail "$mode notification includes message history"; fi
         if [[ "$mode" == SENDER ]]; then grep -F "$number" "$scratch/record" >/dev/null || fail 'sender missing'
         elif grep -F "$number" "$scratch/record" >/dev/null; then fail 'hidden notification exposes sender'; fi ;;
    esac
    echo "[PASS] Android posted the expected $mode notification contents"
done

adb_ shell am start -W -n "$ACT" --ez privacy_mode true >/dev/null
for _ in {1..15}; do
    posted_record "$cid" > "$scratch/record"
    [[ ! -s "$scratch/record" ]] && break
    sleep 1
done
[[ ! -s "$scratch/record" ]] || fail 'tightening privacy left the previous full notification visible'
echo '[PASS] Enabling privacy dismisses a previously published full preview'
