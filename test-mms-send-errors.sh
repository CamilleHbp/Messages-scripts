#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
TMP=$(mktemp -d "$TMP/mms-errors.XXXXXX")
fail() { echo "[FAIL] $*"; exit 1; }
marker="mmssenderror$(date +%s)$$"
number="+1555${marker: -7}"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cid=''
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    if [[ -n "$cid" ]]; then db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE id=$cid; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null; fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number';")" == 0 ]] || fail 'fixture address already used'
cid=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','MMS error test','$marker',1000); SELECT last_insert_rowid();")
mid=$(db "INSERT INTO conversation_recipients VALUES($cid,'$number'); INSERT INTO messages(conversation_id,body,is_me,timestamp,status,transport) VALUES($cid,'$marker',1,1000,'sending','mms'); SELECT last_insert_rowid();")
probe="$PKG.test/.NotificationActionsProbe"
if ! adb_ shell pm list instrumentation | grep -F "$probe" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
fi
out=$(adb_ shell am instrument -w -e marker "$marker" -e mid "$mid" "$probe")
grep -Fq 'sendError=PASS' <<< "$out" || fail "$out"
echo '[PASS] MMS callback retained the Android result and HTTP status'
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
wait_for_text 'The carrier returned an HTTP error' 5 || fail 'carrier error missing from chat'
xy=$(python3 - "$TMP/ui.xml" "$marker" <<'PYBOUNDS'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1])
parents = {child: parent for parent in root.iter() for child in parent}
node = next(n for n in root.iter('node') if n.get('text') == sys.argv[2])
while node.get('long-clickable') != 'true' and node in parents:
    node = parents[node]
if node.get('long-clickable') != 'true':
    raise ValueError("No selectable message bubble")
left, top, right, bottom = map(int, re.findall(r'\d+', node.get('bounds')))
print(left + 8, (top + bottom) // 2)
PYBOUNDS
)
adb_ shell input motionevent DOWN $xy
sleep 1.4
adb_ shell input motionevent UP $xy
wait_for_text 'Cancel selection' 4 || fail 'could not select the failed bubble'
wait_for_text 'More options' 5 && tap_text 'More options' && wait_for_text 'View details' && tap_text 'View details' || fail 'message details unavailable'
wait_for_text 'HTTP 403' 5 && wait_for_text 'MMS 4' 2 || fail 'technical codes missing from message details'
echo '[PASS] failed group-format text displays carrier reason and persisted diagnostic codes after restart'
