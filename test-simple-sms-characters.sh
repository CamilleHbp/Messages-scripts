#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ]] || fail "requires an emulator"
TMP=$(mktemp -d "$TMP/simple-sms.XXXXXX")
number="+1555$(printf '%07d' "$((RANDOM * 100 + RANDOM))")"
tag="simple$(date +%s)$$"
prefs=shared_prefs/messages_settings.xml
created=false
had_prefs=false
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
adb_ shell am force-stop "$PKG"
if adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/prefs.xml" 2>/dev/null; then had_prefs=true; fi
cleanup() {
    adb_ shell am force-stop "$PKG"
    if $created; then
        adb_ shell "run-as $PKG content delete --uri content://sms --where \"body LIKE '$tag%'\"" >/dev/null 2>&1 || true
        db "DELETE FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE address='$number');
            DELETE FROM conversations WHERE address='$number';" >/dev/null
    fi
    if $had_prefs; then adb_ shell "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/prefs.xml"
    else adb_ shell run-as "$PKG" rm -f "$prefs"; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell run-as "$PKG" mkdir -p shared_prefs

phase() {
    local mode=$1 expected_parts=$2 preference="" original expected encoded label row
    if [[ "$mode" = enabled ]]; then preference='<boolean name="use_simple_characters" value="true"/>'; fi
    adb_ shell am force-stop "$PKG"
    adb_ shell "run-as $PKG sh -c 'cat > $prefs'" <<XML
<map><boolean name="first_import_done" value="true"/>$preference</map>
XML
    if ! $created; then
        adb_ shell am start -W -n "$ACT" >/dev/null
        for _ in {1..30}; do
            if [[ "$(db "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='conversations';" 2>/dev/null)" = 1 ]]; then break; fi
            sleep 1
        done
        [[ "$(db "SELECT count(*) FROM conversations WHERE address='$number';")" = 0 ]] || fail "test number already used"
        created=true
    fi
    original=$(python3 -c 'import sys; print(sys.argv[1] + " “été” " + "x"*150)' "$tag$mode")
    expected="$original"
    if [[ "$mode" = enabled ]]; then expected=$(printf '%s' "$original" | sed 's/“/"/g;s/”/"/g'); fi
    encoded=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1],safe=""))' "$original")
    adb_ shell "am start -W -n $ACT -a android.intent.action.SENDTO -d 'smsto:$number?body=$encoded'" >/dev/null
    wait_for_text "$tag$mode" 4 || fail "$mode: composer did not load the synthetic message"
    label=$(res_string sms_segment_count)
    label=${label//%1\$d/$expected_parts}
    wait_for_text "text=\"$label\"" 3 || fail "$mode: wrong or missing SMS count (expected $label)"
    tap_text "$(res_string icon_send)" || fail "Send missing"
    local hex
    hex=$(printf '%s' "$expected" | od -An -v -tx1 | tr -d ' \n' | tr '[:lower:]' '[:upper:]')
    for _ in {1..10}; do
        row=$(db "SELECT count(*) FROM messages WHERE is_me=1 AND hex(body)='$hex';")
        [[ "$row" = 1 ]] && break
        sleep 1
    done
    [[ "$row" = 1 ]] || fail "$mode: stored outgoing body does not match the SMS count"
    echo "[PASS] $mode: $expected_parts parts and exact outgoing body"
}
phase default 3
phase enabled 2
