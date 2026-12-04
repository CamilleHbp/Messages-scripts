#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
if [[ "${1:-}" == storage ]]; then
    probe="$PKG.test/.KeywordTransferProbe"
    if ! adb_ shell pm list instrumentation | grep -F "$probe" >/dev/null; then
        (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
        adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
    fi
    result=$(adb_ shell am instrument -w "$probe")
    if ! grep -F 'keywordTest=PASS' <<< "$result" >/dev/null; then echo "[FAIL] $result"; exit 1; fi
    echo '[PASS] Merged text and JSON documents in Android storage, preserved existing rules, and verified the exported bytes'
    exit 0
fi
TMP=$(mktemp -d "$TMP/keyword-transfer.XXXXXX")
fail() {
    echo "[FAIL] $*"
    if [[ -s "$TMP/ui.xml" ]]; then
        python3 - "$TMP/ui.xml" <<'PYUI'
import sys, xml.etree.ElementTree as ET
print([n.get("text") or n.get("content-desc") for n in ET.parse(sys.argv[1]).iter("node") if n.get("text") or n.get("content-desc")][:45])
PYUI
    fi
    exit 1
}
marker="KeywordFile$(date +%s)$$"
folder="/sdcard/Download/$marker"
prefs="shared_prefs/messages_settings.xml"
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
cleanup() {
    adb_ shell am force-stop "$PKG"
    if [[ "$missing_prefs" == 1 ]]; then
        adb_ shell run-as "$PKG" rm -f "$prefs"
    else
        adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"
    fi
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
    adb_ shell rm -rf "$folder"
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell mkdir -p "$folder"
printf ' LOCAL , winning prize, WINNING PRIZE, ,café' > "$TMP/in.txt"
adb_ push "$TMP/in.txt" "$folder/in.txt" >/dev/null
printf '["sale, today","local"]' > "$TMP/literal.json"
adb_ push "$TMP/literal.json" "$folder/literal.json" >/dev/null

screen_size=$(adb_ shell wm size | tail -1 | tr -d '\r' | sed 's/.*: //')
sw=$((${screen_size%x*} / 2))
sh=${screen_size#*x}
tap_visible() {
    local xy
    xy=$(python3 - "$TMP/ui.xml" "$1" <<'PYTAP'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
parents = {child: parent for parent in root.iter() for child in parent}
target = sys.argv[2].casefold()
for node in reversed(list(root.iter("node"))):
    if target not in [(node.get(k) or "").casefold() for k in ("text","content-desc")]:
        continue
    label = node
    while node.get("clickable") != "true" and node in parents:
        node = parents[node]
    if node.get("clickable") != "true":
        node = label
    if node.get("enabled") == "true":
        x, y, r, b = map(int, re.findall(r'\d+', node.get("bounds")))
        if r > x and b > y:
            print((x+r)//2, (y+b)//2)
            sys.exit(0)
sys.exit(1)
PYTAP
) || return 1
    adb_ shell input tap $xy
    echo "[tap] $1"
}
scroll_to() {
    for _ in {1..12}; do
        if ! dump_ui; then continue; fi
        if grep -F 'text="Wait"' "$TMP/ui.xml" >/dev/null && grep -i 'responding' "$TMP/ui.xml" >/dev/null; then
            tap_visible Wait || true
            continue
        fi
        grep -F "text=\"$1\"" "$TMP/ui.xml" >/dev/null && return 0
        adb_ shell input swipe "$sw" "$((sh*4/5))" "$sw" "$((sh/4))" 450
    done
    return 1
}
configure() {
    adb_ shell am force-stop "$PKG"
    python3 - "$TMP/original.xml" "$1" <<'PY' | adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
for e in list(root):
    if e.get('name') in ('blocked_keywords','use_new_ui'):
        root.remove(e)
ET.SubElement(root,'boolean',name='use_new_ui',value=sys.argv[2])
ET.SubElement(ET.SubElement(root,'set',name='blocked_keywords'),'string').text='local'
print(ET.tostring(root, encoding='unicode'))
PY
    adb_ shell am start -W -f 0x10008000 -n "$ACT" --ez open_settings true >/dev/null
    wait_for_text 'General settings' 12 || fail 'general settings did not load'
    scroll_to 'Advanced settings' && tap_visible 'Advanced settings' || fail 'advanced settings unavailable'
    scroll_to 'Blocked keywords' && tap_visible 'Blocked keywords' || fail 'blocked keyword settings unavailable'
    wait_for_text 'Add keyword' || fail 'blocked keyword editor unavailable'
    wait_for_text 'text="Import"' 2 && wait_for_text 'text="Export"' 2 || fail 'missing keyword file controls'
}
picker_folder() {
    wait_for_text 'Show roots' 6 || fail 'document picker unavailable'
    if grep -F "text=\"$marker\"" "$TMP/ui.xml" >/dev/null && grep -F 'text="in.txt"' "$TMP/ui.xml" >/dev/null; then return; fi
    tap_visible 'Show roots' && wait_for_text Downloads 4 && tap_visible Downloads || fail 'Downloads root unavailable'
    scroll_to "$marker" && tap_visible "$marker" || fail 'fixture folder unavailable'
}
configure true
tap_text Import || fail 'import action unavailable'
picker_folder
wait_for_text in.txt 4 && tap_text in.txt || fail 'fixture file unavailable'
wait_for_text 'winning prize' && wait_for_text 'café' && wait_for_text 'text="local"' || fail 'import failed to merge phrases'
if grep -F 'text="LOCAL"' "$TMP/ui.xml" >/dev/null || grep -F 'text="WINNING PRIZE"' "$TMP/ui.xml" >/dev/null; then fail 'case-only duplicate was imported'; fi
tap_text Export || fail 'export action unavailable'
picker_folder
wait_for_text 'blocked-keywords.txt' && tap_visible Save || fail 'save action unavailable'
for _ in {1..15}; do
    adb_ exec-out cat "$folder/blocked-keywords.txt" > "$TMP/saved.txt" 2>/dev/null || true
    [[ "$(cat "$TMP/saved.txt")" == 'café,local,winning prize' ]] && break
    sleep 1
done
[[ "$(cat "$TMP/saved.txt")" == 'café,local,winning prize' ]] || fail 'export differs from Fossify format'
echo '[PASS] Imported and merged Fossify text through Android Documents and verified the exported bytes'
configure false
tap_text Import && wait_for_text 'Show roots' || fail 'legacy picker unavailable'
for _ in {1..4}; do
    adb_ shell input keyevent BACK
    wait_for_text 'text="local"' 2 && break
done
wait_for_text 'text="local"' || fail 'cancel altered the list'
tap_text Import || fail 'legacy import action unavailable'
picker_folder
wait_for_text literal.json 4 && tap_text literal.json || fail 'JSON file unavailable'
wait_for_text 'sale, today' && wait_for_text 'text="local"' || fail 'literal-comma keyword was not imported intact'
tap_text Export || fail 'legacy export action unavailable'
picker_folder
wait_for_text 'blocked-keywords.json' && tap_visible Save || fail 'JSON save action unavailable'
for _ in {1..15}; do
    adb_ exec-out cat "$folder/blocked-keywords.json" > "$TMP/saved.json" 2>/dev/null || true
    if python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == ["local","sale, today"]' "$TMP/saved.json" 2>/dev/null; then
        echo '[PASS] Legacy settings preserve keywords on cancel and round-trip a literal comma through a JSON file'
        exit 0
    fi
    sleep 1
done
fail 'exported phrases differ from the selected keywords'
