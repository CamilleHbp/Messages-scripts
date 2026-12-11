#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo 'Requires an emulator.'; exit 1; }
TMP=$(mktemp -d "$TMP/delivery-labels.XXXXXX")
PASS=0; FAIL=0
mark="delivery$(date +%s)$$"
a="+1555$(date +%s | tail -c 8)"
sql() { printf '%s\n' ".timeout 5000" "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
prefs=shared_prefs/messages_settings.xml
sms_role=$(adb_ shell cmd role get-role-holders android.app.role.SMS | tr -d '\r')
had_prefs=false
adb_ shell am force-stop "$PKG" >/dev/null
if adb_ shell run-as "$PKG" test -f "$prefs"; then
    adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/original.xml"
    had_prefs=true
else
    echo '<map/>' > "$TMP/original.xml"
fi
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    if "$had_prefs"; then
        adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"
    else
        adb_ shell run-as "$PKG" rm -f "$prefs"
    fi
    sql "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE name='$mark';" >/dev/null
    if [[ -z "$sms_role" ]]; then
        adb_ shell cmd role remove-role-holder android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$sms_role" != "$PKG" ]]; then
        adb_ shell cmd role add-role-holder android.app.role.SMS "$sms_role" >/dev/null
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder android.app.role.SMS "$PKG" >/dev/null
adb_ shell run-as "$PKG" mkdir -p shared_prefs
set_style() {
    adb_ shell am force-stop "$PKG" >/dev/null
    python3 - "$TMP/original.xml" "$TMP/seed.xml" "$1" "$2" <<'PYXML'
import sys, xml.etree.ElementTree as ET
xml = ET.parse(sys.argv[1])
for key, value in [('use_new_ui', sys.argv[3]), ('delivery_reports_enabled', sys.argv[4]), ('first_import_done', 'true')]:
    node = xml.find(f"*[@name='{key}']")
    if node is None: node = ET.SubElement(xml.getroot(), 'boolean', name=key)
    node.set('value',value)
xml.write(sys.argv[2], encoding='utf-8')
PYXML
    adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/seed.xml"
}
settings() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell am start -W -n "$ACT" --ez open_settings true >/dev/null
}
switch_value() { adb_ exec-out run-as "$PKG" cat "$prefs" | python3 -c "import sys,xml.etree.ElementTree as E; print(E.parse(sys.stdin).find(\"*[@name='delivery_reports_enabled']\").get('value'))"; }
check_metadata() {
    python3 - "$TMP/ui.xml" "$mark" "$1" <<'PY'
import re, sys, xml.etree.ElementTree as ET
nodes = list(ET.parse(sys.argv[1]).iter('node'))
assert any(n.get('text') == sys.argv[2] for n in nodes), 'fixture missing'
expected = sys.argv[3]
labels = {'Sending…', 'Awaiting delivery report', 'Delivered'}
assert not any(label in n.get('text', '') for n in nodes for label in labels), 'status rendered as text'
icons = [n for n in nodes if n.get('content-desc') in labels]
if expected == 'SMS':
    assert not icons and any('• SMS' in n.get('text', '') for n in nodes), 'expected SMS fallback'
else:
    assert [n.get('content-desc') for n in icons] == [expected], f'expected {expected} icon'
    def bounds(node):
        return list(map(int, re.findall(r'-?\d+', node.get('bounds', ''))))
    x1, y1, x2, y2 = bounds(icons[0])
    times = [bounds(n) for n in nodes if re.match(r'^\d{1,2}:\d{2}', n.get('text', ''))]
    assert any(x2 <= left and top <= (y1+y2)/2 <= bottom for left, top, right, bottom in times), 'icon must precede time on the same line'
PY
}
status_icon() {
    adb_ shell am force-stop "$PKG" >/dev/null
    sql "UPDATE messages SET status='$1',recipient_sends=$3 WHERE conversation_id=$id;"
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$a" >/dev/null
    for _ in {1..5}; do
        if dump_ui && check_metadata "$2"; then
            echo "[PASS] $style chat shows $2"; PASS=$((PASS+1)); return
        fi
        sleep 0.5
    done
    echo "[FAIL] $style chat metadata for $2"; exit 1
}
toggle() {
    settings
    if tap_text 'Delivery reports'; then
        for _ in {1..10}; do
            if [[ "$(switch_value)" == "$1" ]]; then
                echo "[PASS] redesigned settings stores delivery reports = $1"; PASS=$((PASS+1)); return
            fi
            sleep 0.3
        done
    fi
    echo "[FAIL] redesigned settings cannot switch delivery reports to $1"; FAIL=$((FAIL+1))
}
style=redesigned
set_style true false
adb_ shell am start -W -n "$ACT" >/dev/null
id=$(sql "INSERT INTO conversations(address,name,timestamp) VALUES('$a','$mark',1000); SELECT last_insert_rowid();")
sql "INSERT INTO conversation_recipients(conversation_id,address) VALUES($id,'$a');
     INSERT INTO messages(conversation_id,body,timestamp,is_me,status) VALUES($id,'$mark',1000,1,'delivered');"
receipt="json_array(json_object('address','$a','attempt',1,'parts',1,'sent',json_array(0),'delivered',json_array(),'failed',json('false'),'direct',json('true'),'reportsRequested',json('true')))"
toggle true
for style in redesigned legacy; do
    if [[ "$style" == legacy ]]; then set_style false true; fi
    status_icon sending 'Sending…' "''"
    status_icon sent 'Awaiting delivery report' "$receipt"
    status_icon delivered Delivered "''"
    if [[ "$style" == redesigned ]]; then toggle false; else set_style false false; fi
    status_icon delivered SMS "''"
done
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0))
