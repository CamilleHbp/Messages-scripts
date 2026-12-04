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
adb_ shell am start -W -n "$ACT" >/dev/null
adb_ shell am force-stop "$PKG" >/dev/null
adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/original.xml"
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"
    sql "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE name='$mark';" >/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
python3 - "$TMP/original.xml" "$TMP/seed.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
xml = ET.parse(sys.argv[1])
for key, value in [('use_new_ui','true'),('delivery_reports_enabled','false')]:
    node = xml.find(f"*[@name='{key}']")
    if node is None: node = ET.SubElement(xml.getroot(), 'boolean', name=key)
    node.set('value',value)
xml.write(sys.argv[2], encoding='utf-8')
PY
adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/seed.xml"
settings() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell am start -W -n "$ACT" --ez open_settings true >/dev/null
}
switch_value() { adb_ exec-out run-as "$PKG" cat "$prefs" | python3 -c "import sys,xml.etree.ElementTree as E; print(E.parse(sys.stdin).find(\"*[@name='delivery_reports_enabled']\").get('value'))"; }
status_label() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$a" >/dev/null
    for _ in 1 2 3; do
        dump_ui && rg -q "• $1" "$TMP/ui.xml" && { echo "[PASS] chat shows $1"; PASS=$((PASS+1)); return; }
    done
    echo "[FAIL] chat missing $1"; FAIL=$((FAIL+1))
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
sql "INSERT INTO conversations(address,name,timestamp) VALUES('$a','$mark',1000);
     INSERT INTO conversation_recipients VALUES(last_insert_rowid(),'$a');
     INSERT INTO messages(conversation_id,body,timestamp,is_me,status) SELECT id,'$mark',1000,1,'delivered' FROM conversations WHERE name='$mark';"
toggle true
status_label Delivered
toggle false
status_label SMS
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0))
