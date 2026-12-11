#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ]] || fail "requires an emulator"
TMP=$(mktemp -d "$TMP/status-icons.XXXXXX")
number="+1555$(printf '%07d' "$((RANDOM * 100 + RANDOM))")"
prefs=shared_prefs/messages_settings.xml
had_prefs=false
created=false
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
adb_ shell am force-stop "$PKG"
if adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/prefs.xml" 2>/dev/null; then had_prefs=true; fi
cleanup() {
    adb_ shell am force-stop "$PKG"
    if $created; then db "DELETE FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE address='$number');
        DELETE FROM conversations WHERE address='$number';" >/dev/null; fi
    if $had_prefs; then adb_ shell "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/prefs.xml"
    else adb_ shell run-as "$PKG" rm -f "$prefs"; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell run-as "$PKG" mkdir -p shared_prefs
adb_ shell "run-as $PKG sh -c 'cat > $prefs'" <<XML
<map><boolean name="first_import_done" value="true"/><boolean name="delivery_reports_enabled" value="true"/></map>
XML
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number';")" = 0 ]] || fail "test number already used"
created=true
stamp=$(($(date +%s)*1000))
db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','Status test','Icon probe',$stamp);
    INSERT INTO messages(conversation_id,body,timestamp,is_me,status) VALUES(last_insert_rowid(),'Icon probe',$stamp,1,'sending');" >/dev/null

verify_icon() {
    local state=$1 label=$2
    adb_ shell am force-stop "$PKG"
    db "UPDATE messages SET status='$state' WHERE conversation_id IN (SELECT id FROM conversations WHERE address='$number');" >/dev/null
    adb_ shell am start -W -n "$ACT" --es open_conversation_address "$number" >/dev/null
    wait_for_text 'text="Icon probe"' 3 || fail "$state probe missing"
    wait_for_text "content-desc=\"$label\"" 3 || fail "$state icon missing"
    local direction=ltr
    if [[ "$(adb_ shell am get-config)" == *ldrtl* ]]; then direction=rtl; fi
    python3 - "$TMP/ui.xml" "$label" "$direction" <<'PY' || fail "$state icon or timestamp misplaced"
import re
import sys
import xml.etree.ElementTree as ET

nodes = list(ET.parse(sys.argv[1]).iter("node"))
icon = next(node for node in nodes if node.get("content-desc") == sys.argv[2])
def bounds(node):
    return tuple(map(int, re.findall(r"\d+", node.get("bounds", ""))))
ix1, iy1, ix2, iy2 = bounds(icon)
for node in nodes:
    label = node.get("text", "")
    if sys.argv[2] in label:
        raise SystemExit("status is still visible as text")
times = [n for n in nodes if re.search(r"\d{1,2}:\d{2}", n.get("text", ""))]
assert any(min(iy2, bounds(n)[3]) > max(iy1, bounds(n)[1]) and
           (0 <= (ix1 - bounds(n)[2] if sys.argv[3] == "rtl" else bounds(n)[0] - ix2) <= 30)
           for n in times), "missing adjacent timestamp"
PY
    echo "[PASS] $state icon precedes the timestamp with a localized accessibility label"
}
verify_icon sending "$(res_string message_status_sending)"
verify_icon delivered "$(res_string status_delivered)"
