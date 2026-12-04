#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
if [[ "${1:-}" == storage ]]; then
    probe="$PKG.test/.BlockedNumberFileProbe"
    if ! adb_ shell pm list instrumentation | grep -F "$probe" >/dev/null; then
        (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
        adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
    fi
    result=$(adb_ shell am instrument -w "$probe")
    if ! grep -F 'blockedFileTest=PASS' <<< "$result" >/dev/null; then echo "[FAIL] $result"; exit 1; fi
    echo '[PASS] Android document round trip, idempotent import, canonical blocking and unblocking'
    exit 0
fi
TMP=$(mktemp -d "$TMP/number-transfer.XXXXXX")
fail() { echo "[FAIL] $*"; exit 1; }
marker="NumberFile$(date +%s)$$"
folder="/sdcard/Download/$marker"
prefs="shared_prefs/messages_settings.xml"
digits=$(printf '%07d' "$(( ( $(date +%s) + $$ ) % 10000000 ))")
existing="+1415$digits"
number="+1212$digits"
formatted="+1 (212) ${digits:0:3}-${digits:3}"
database() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
if [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG"; fi
adb_ shell am start -W -f 0x10008000 -n "$ACT" >/dev/null
adb_ shell am force-stop "$PKG"
if ! adb_ shell run-as "$PKG" test -f "$prefs"; then
    adb_ shell run-as "$PKG" mkdir -p shared_prefs
    echo '<map />' > "$TMP/original.xml"
    missing_prefs=1
else
    adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/original.xml"
    missing_prefs=0
fi
seeded=0
cleanup() {
    adb_ shell am force-stop "$PKG"
    if [[ "$missing_prefs" == 1 ]]; then
        adb_ shell run-as "$PKG" rm -f "$prefs"
    else
        adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"
    fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    if [[ "$seeded" == 1 ]]; then
        database "DELETE FROM blocked_numbers WHERE number IN ('$existing','$number'); DELETE FROM conversations WHERE name='$marker';" >/dev/null
    fi
    adb_ shell rm -rf "$folder"
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell mkdir -p "$folder"
if [[ "$(database "SELECT count(*) FROM blocked_numbers WHERE number IN ('$existing','$number');")" != 0 ]]; then
    echo '[FAIL] Synthetic fixture collision'; exit 1
fi
seeded=1
database "INSERT INTO blocked_numbers(number,timestamp) VALUES('$existing',1); INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$formatted','$marker','',1);" >/dev/null
printf '%s,%s,%s' "$formatted" "$number" "$existing" > "$TMP/in.txt"
adb_ push "$TMP/in.txt" "$folder/in.txt" >/dev/null
adb_ shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file://$folder/in.txt" >/dev/null
source "$(dirname "$0")/blocklist-test-env.sh"
open_row() {
    local label="$1" y
    scroll_to "$label" || return 1
    y=$(python3 - "$TMP/ui.xml" "$label" <<'PYROW'
import re,sys,xml.etree.ElementTree as ET
node = next(n for n in ET.parse(sys.argv[1]).iter('node') if n.get('text') == sys.argv[2])
print(re.findall(r'\d+', node.get('bounds'))[3])
PYROW
)
    if (( y > sh * 9 / 10 )); then
        adb_ shell input swipe "$sw" "$((sh * 3 / 4))" "$sw" "$((sh / 2))" 400
        wait_for_text "text=\"$label\"" 4 || return 1
    fi
    tap_visible "$label"
}
configure() {
    adb_ shell am force-stop "$PKG"
    python3 - "$TMP/original.xml" "$1" <<'PY' | adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
for e in list(root):
    if e.get('name') == 'use_new_ui':
        root.remove(e)
ET.SubElement(root,'boolean',name='use_new_ui',value=sys.argv[2])
print(ET.tostring(root, encoding='unicode'))
PY
    adb_ shell am start -W -f 0x10008000 -n "$ACT" --ez open_settings true >/dev/null
    wait_for_text 'General settings' 12 || fail 'general settings did not load'
    if [[ "$1" == true ]]; then
        open_row 'Inbox settings' || fail 'Inbox settings unavailable'
        open_row 'Number blocking' || fail 'Blocked numbers unavailable'
    else
        open_row 'Blocked numbers' || fail 'Legacy blocked numbers unavailable'
    fi
    if ! wait_for_text 'text="Import"' 5; then
        python3 - "$TMP/ui.xml" <<'PYDIAG'
import sys,xml.etree.ElementTree as ET
names = {'Inbox settings','General settings','Blocked numbers','Number blocking','Unblock','Close','Trash', 'Delete', 'Spam & blocked'}
print([(n.get('text'), n.get('bounds')) for n in ET.parse(sys.argv[1]).iter('node') if n.get('text') in names])
PYDIAG
        fail 'missing blocked number file controls'
    fi
    wait_for_text 'text="Export"' 3 || fail 'missing Export action'

}
configure true
tap_text Import || fail 'import action unavailable'
picker_folder
wait_for_text 'text="in.txt"' 10 && tap_visible in.txt || fail 'file unavailable'
for _ in {1..15}; do
    [[ "$(database "SELECT count(*) FROM blocked_numbers WHERE number IN ('$number','$existing');")" == 2 ]] && break
    sleep 1
done
[[ "$(database "SELECT count(*) FROM blocked_numbers WHERE number IN ('$formatted','$number','$existing');")" == 2 ]] || fail 'merge lost, duplicated, or failed to add an entry'
[[ "$(database "SELECT blocked FROM conversations WHERE name='$marker';")" == 1 ]] || fail 'equivalent conversation was not blocked'
echo '[PASS] Import merged formatted numbers and blocked the existing chat'
configure false
tap_text Export || fail 'legacy export unavailable'
picker_folder
extension=txt
if [[ "$(database "SELECT count(*) FROM blocked_numbers WHERE instr(number, ',') > 0;")" != 0 ]]; then extension=json; fi
wait_for_text "blocked-numbers.$extension" && tap_visible Save || fail 'save unavailable'
for _ in {1..15}; do
    adb_ exec-out cat "$folder/blocked-numbers.$extension" > "$TMP/export.txt" 2>/dev/null || true
    if python3 - "$TMP/export.txt" "$extension" "$number" "$existing" <<'PYFILE'
import json, sys
try:
    with open(sys.argv[1]) as fp:
        entries = json.load(fp) if sys.argv[2] == 'json' else fp.read().split(',')
    sys.exit(0 if all(entries.count(n) == 1 for n in sys.argv[3:]) else 1)
except (ValueError, OSError):
    sys.exit(1)
PYFILE
    then echo '[PASS] Legacy settings exported both numbers once'; exit 0; fi
    sleep 1
done
fail 'export did not contain both numbers'
