#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
TMP=$(mktemp -d "$TMP/screen-sender.XXXXXX")
scratch="$TMP"
prefs=shared_prefs/messages_settings.xml
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
mark="screen$suffix"
unknown="+15551$suffix"
known="+15552$suffix"
contacts=content://com.android.contacts
raw=""; pdu=""
fail() { echo "[FAIL] $*"; exit 1; }
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
provider() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "sqlite3 /data/data/com.android.providers.telephony/databases/mmssms.db" | tr -d '\r'; }
if [[ "$(adb_ shell id -u | tr -d '\r')" != 0 ]]; then adb_ root >/dev/null; adb_ wait-for-device; fi
mode=${1:-instrumentation}
runner="$PKG.test/.ScreenedSmsProbe"
case "$mode" in
    instrumentation)
        if ! adb_ shell pm list instrumentation | grep -F "$runner" >/dev/null; then
            (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
            adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
        fi ;;
    radio)
        for _ in {1..45}; do
            sim=$(adb_ shell getprop gsm.sim.state | tr -d '\r')
            [[ "$sim" =~ (READY|LOADED) ]] && break
            sleep 1
        done
        [[ "$sim" =~ (READY|LOADED) ]] || fail 'emulated SIM is not ready' ;;
    *) fail 'expected instrumentation or radio' ;;
esac
probe() {
    local output
    output=$(adb_ shell am instrument -w "$@" "$runner")
    grep -F 'screening=PASS' <<< "$output" >/dev/null || fail "$output"
}
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
read_contacts=$(adb_ shell dumpsys package "$PKG" | grep -F 'android.permission.READ_CONTACTS: granted=true' || true)
appop=$(adb_ shell cmd appops get "$PKG" READ_CONTACTS | sed -nE 's/.*READ_CONTACTS: ([a-z]+).*/\1/p' | head -1)
has_schema() { [[ "$(db "SELECT COUNT(*) FROM sqlite_master WHERE name='conversations';" 2>/dev/null)" == 1 ]]; }
if ! has_schema; then
    adb_ shell am start -n "$ACT" >/dev/null
    for _ in {1..60}; do has_schema && break; sleep 1; done
    has_schema || fail 'could not initialize the app database'
fi
adb_ shell am force-stop "$PKG"
had_prefs=false
if adb_ shell run-as "$PKG" test -f "$prefs"; then
    adb_ exec-out run-as "$PKG" cat "$prefs" > "$scratch/old.xml"
    had_prefs=true
else
    printf '<map/>\n' > "$scratch/old.xml"
    adb_ shell run-as "$PKG" mkdir -p shared_prefs
fi
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address IN ('$unknown','$known')")" == 0 ]] || fail 'fixture already exists'
cleanup() {
    adb_ shell am force-stop "$PKG"
    if [[ "$had_prefs" == true ]]; then adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$scratch/old.xml"
    else adb_ shell run-as "$PKG" rm -f "$prefs"; fi
    [[ -z "$raw" ]] || adb_ shell content delete --uri "$contacts/raw_contacts/$raw" >/dev/null
    [[ -z "$pdu" ]] || adb_ shell content delete --uri "content://mms/$pdu" >/dev/null
    adb_ shell "content delete --uri content://sms --where \"body LIKE '$mark%'\"" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$unknown','$known'); DELETE FROM participants WHERE normalized_destination IN ('$unknown','$known');" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    if [[ -z "$read_contacts" ]]; then adb_ shell pm revoke "$PKG" android.permission.READ_CONTACTS >/dev/null 2>&1 || true
    else adb_ shell pm grant "$PKG" android.permission.READ_CONTACTS; fi
    adb_ shell cmd appops set "$PKG" READ_CONTACTS "${appop:-default}"
    rm -rf "$scratch"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell pm grant "$PKG" android.permission.READ_CONTACTS
adb_ shell cmd appops set "$PKG" READ_CONTACTS allow
python3 - "$scratch/old.xml" <<'PY' | adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
import sys, xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
for n in list(root):
    if n.get('name') == 'screen_unknown_senders':root.remove(n)
ET.SubElement(root,'boolean',name='screen_unknown_senders',value='true')
print(ET.tostring(root, encoding='unicode'))
PY
if [[ "$mode" == radio ]]; then
    adb_ shell am start -n "$ACT" >/dev/null
    adb_ shell input keyevent KEYCODE_HOME
fi
receive() {
    if [[ "$mode" == radio ]]; then adb_ emu sms send "$1" "$2" >/dev/null
    else probe -e action sms -e number "$1" -e body "$2"; fi
    for _ in {1..35}; do
        result=$(db "SELECT CASE WHEN m.deleted_at>0 THEN m.blocked_reason ELSE 'inbox' END FROM messages m WHERE m.body='$2';")
        if [[ -n "$result" ]]; then [[ "$result" == "$3" ]] || fail "expected $3 for $2, got $result"; return 0; fi
        sleep 1
    done
    fail "no incoming SMS for $2"
}
receive "$unknown" "${mark}unknown" unknown_sender
[[ "$(db "SELECT unread_count FROM conversations WHERE address='$unknown'")" == 0 ]] || fail 'screened SMS increased unread count'
adb_ shell content insert --uri "$contacts/raw_contacts" --bind "sourceid:s:$mark" >/dev/null
raw=$(adb_ shell "content query --uri $contacts/raw_contacts --projection _id --where \"sourceid='$mark'\"" | sed -nE 's/.*_id=([0-9]+).*/\1/p')
[[ "$raw" =~ ^[0-9]+$ ]] || fail 'contact missing'
adb_ shell content insert --uri "$contacts/data" --bind "raw_contact_id:i:$raw" --bind mimetype:s:vnd.android.cursor.item/phone_v2 --bind "data1:s:$known" >/dev/null
receive "$known" "${mark}known" inbox
echo '[PASS] Unknown SMS was filed quietly and a saved contact reached the inbox'
adb_ shell am force-stop "$PKG"
pdu=$(provider "INSERT INTO pdu(date,msg_box,m_type,read,tr_id) VALUES(strftime('%s','now'),1,132,0,'$mark'); SELECT last_insert_rowid();")
provider "INSERT INTO addr(msg_id,address,type,charset) VALUES($pdu,'$unknown',137,106); INSERT INTO part(mid,ct,text,chset,seq) VALUES($pdu,'text/plain','${mark}photo',106,0);"
adb_ shell content insert --uri "content://mms/$pdu/part" --bind ct:s:image/png --bind seq:i:1 >/dev/null
part=$(provider "SELECT _id FROM part WHERE mid=$pdu AND ct='image/png';")
if [[ "$mode" == instrumentation ]]; then
    probe -e action import
    probe -e action import
else
    adb_ shell am start -n "$ACT" >/dev/null
fi
for _ in {1..35}; do
    result=$(db "SELECT blocked_reason,deleted_at>0,media_uri FROM messages WHERE transport='mms' AND sys_id=$pdu;")
    [[ -n "$result" ]] && break
    sleep 1
done
[[ "$result" == "unknown_sender|1|content://mms/part/$part" ]] || fail "MMS picture not parked: $result"
[[ "$(db "SELECT unread_count FROM conversations WHERE address='$unknown'")" == 0 ]] || fail 'screened MMS increased unread count'
echo '[PASS] Unknown MMS retained its provider picture in Spam & blocked'
adb_ shell pm revoke "$PKG" android.permission.READ_CONTACTS
adb_ shell dumpsys package "$PKG" | grep -F 'android.permission.READ_CONTACTS: granted=false' >/dev/null || fail 'Contacts permission still granted'
if [[ "$mode" == radio ]]; then adb_ shell input keyevent KEYCODE_HOME; fi
receive "$unknown" "${mark}denied" inbox
echo '[PASS] SMS reached the inbox when Android denied Contacts access'

if [[ "$mode" == instrumentation ]]; then
    mid=$(db "SELECT id FROM messages WHERE transport='mms' AND sys_id=$pdu AND deleted_at>0;")
    probe -e action restore -e message "$mid"
else
adb_ shell am force-stop "$PKG"
adb_ shell am start -W -n "$ACT" --ez open_settings true >/dev/null
for _ in {1..9}; do
    dump_ui
    if grep -Fq 'Spam &amp; Blocked' "$TMP/ui.xml"; then break; fi
    adb_ shell input swipe 540 1700 540 900 300
done
tap_contains 'Spam &amp; Blocked' && wait_for_text 'Messages' && tap_text 'Messages' || fail 'Spam & blocked unavailable'
wait_for_text "${mark}photo" || fail 'screened MMS absent from recovery folder'
xy=$(python3 - "$TMP/ui.xml" "${mark}photo" <<'PYUI'
import sys,re,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1])
parents={child:p for p in root.iter() for child in p}
node=next(n for n in root.iter('node') if sys.argv[2] in n.get('text',''))
while not any(n.get('content-desc')=='Undo' for n in node.iter('node')):
    node=parents[node]
control=next(n for n in node.iter('node') if n.get('content-desc')=='Undo')
left,top,right,bottom=map(int,re.findall(r'\d+',control.get('bounds')))
print((left+right)//2,(top+bottom)//2)
PYUI
)
adb_ shell input tap $xy
fi
for _ in {1..15}; do
    restored=$(db "SELECT deleted_at,blocked_reason,media_uri FROM messages WHERE transport='mms' AND sys_id=$pdu;")
    [[ "$restored" == "0||content://mms/part/$part" ]] && break
    sleep 1
done
[[ "$restored" == "0||content://mms/part/$part" ]] || fail 'restore lost the picture or kept the message hidden'
echo '[PASS] Restoring the screened MMS returned the original message and picture to the chat'
