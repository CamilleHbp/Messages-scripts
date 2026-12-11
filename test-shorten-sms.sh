#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || { echo '[FAIL] requires an emulator'; exit 1; }
TMP=$(mktemp -d "$TMP/shorten.XXXXXX")
number="+15557$(printf '%06d' "$((($(date +%s)+$$)%1000000))")"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
PASS=0
pass() { echo "[PASS] $*"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $*"; exit 1; }
body=$(python3 -c 'print("ê"*72+"é")')
short=$(python3 -c 'print("e"*72+"é")')
prefs="shared_prefs/messages_settings.xml"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell am force-stop "$PKG"
had_prefs=false
if adb_ shell run-as "$PKG" test -f "$prefs"; then
    adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/original.xml"
    had_prefs=true
fi
cleanup() {
    adb_ shell am force-stop "$PKG"
    if [[ "${owns_fixture:-false}" == true ]]; then
        local sys_id
        for sys_id in $(db "SELECT sys_id FROM messages WHERE sys_id>0 AND is_me=1 AND transport='sms' AND conversation_id IN (SELECT id FROM conversations WHERE address='$number');"); do
            adb_ shell content delete --uri "content://sms/$sys_id" >/dev/null
        done
        db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    fi
    if "$had_prefs"; then
        adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"
    else
        adb_ shell run-as "$PKG" rm -f "$prefs"
    fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell run-as "$PKG" mkdir -p shared_prefs
echo '<map><boolean name="first_import_done" value="true"/><boolean name="use_new_ui" value="true"/></map>' |
    adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address='$number';")" == 0 ]] || fail 'fixture already exists'
owns_fixture=true

send_case() {
    local draft="$1" expected="$2" parts="$3" stored provider
    local loaded=false
    for _ in {1..3}; do
        adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$draft" >/dev/null
        if wait_for_text "text=\"$draft\"" 3; then loaded=true; break; fi
    done
    "$loaded" || fail 'fixture draft not visible'
    python3 - "$TMP/ui.xml" "$draft" "$parts" <<'PY' || fail 'incorrect composer state'
import sys, xml.etree.ElementTree as ET
nodes = list(ET.parse(sys.argv[1]).iter('node'))
assert any(n.get('class') == 'android.widget.EditText' and n.get('text') == sys.argv[2] for n in nodes), 'editor changed the original wording'
labels = [n.get('text', '') for n in nodes]
assert not any('Reduce to ' in text or 'Use this text' in text for text in labels), 'manual shortening prompt still visible'
counts = [text for text in labels if text.startswith('SMS parts')]
assert counts == ([] if sys.argv[3] == '1' else ['SMS parts · ' + sys.argv[3]]), counts
PY
    tap_text Send || fail 'send action missing'
    for _ in {1..60}; do
        stored=$(db "SELECT sys_id FROM messages WHERE body='$expected' AND status IN ('sent','delivered')
                     AND json_extract(recipient_sends,'\$[0].parts')=$parts
                     AND json_array_length(recipient_sends,'\$[0].sent')=$parts AND is_me=1 AND transport='sms'
                     AND conversation_id IN (SELECT id FROM conversations WHERE address='$number');")
        [[ "$stored" =~ ^[1-9][0-9]*$ ]] && break
        sleep 1
    done
    [[ "$stored" =~ ^[1-9][0-9]*$ ]] || fail "radio did not acknowledge $parts part(s) for the expected text"
    provider=$(adb_ shell content query --uri "content://sms/$stored" --projection body | tr -d '\r')
    [[ "$provider" == "Row: 0 body=$expected" ]] || fail 'system SMS body differs from the submitted text'
    pass "original input stays editable, composer and radio agree on $parts part(s), and the SMS provider stores the expected text"
}

send_case "$body" "$body" 2
source "$(dirname "$0")/blocklist-test-env.sh"
adb_ shell am force-stop "$PKG"
adb_ shell am start -W -n "$ACT" --ez open_settings true >/dev/null
scroll_to 'Advanced settings' && tap_visible 'Advanced settings' || fail 'advanced settings unavailable'
scroll_to 'Use simple characters' && tap_visible 'Use simple characters' || fail 'simple characters switch unavailable'
for _ in {1..10}; do
    if adb_ exec-out run-as "$PKG" cat "$prefs" | grep -F 'name="use_simple_characters" value="true"' >/dev/null; then break; fi
    sleep 0.3
done
adb_ exec-out run-as "$PKG" cat "$prefs" | grep -F 'name="use_simple_characters" value="true"' >/dev/null || fail 'switch did not enable simple characters'
pass 'simple characters are off by default and persist when enabled from Advanced settings'
send_case "$body" "$short" 1
send_case "$(python3 -c 'print("ê"*180+"é")')" "$(python3 -c 'print("e"*180+"é")')" 2
printf '%d passed, 0 failed\n' "$PASS"
