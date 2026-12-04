#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
prefix="+1557$(printf '%06d' "$((($(date +%s)+$$)%1000000))")"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
numbers="'${prefix}1','${prefix}2','${prefix}3'"
[[ "$(db "SELECT count(*) FROM conversations WHERE address IN ($numbers)")" == 0 ]] || exit 1
cleanup() {
    adb_ shell am force-stop "$PKG"
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ($numbers); DELETE FROM participants WHERE normalized_destination IN ($numbers);" >/dev/null
}
trap cleanup EXIT
check() {
    local body="$1" expected="$2" number="$prefix$3"
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$body" >/dev/null
    wait_for_text "$body" || { echo '[FAIL] draft not loaded'; exit 1; }
    if [[ "$expected" == 1 ]]; then
        if rg -q 'SMS parts' "$TMP/ui.xml"; then echo '[FAIL] single segment shows counter'; exit 1; fi
    else
        wait_for_text "SMS parts · $expected" 3 || { echo "[FAIL] missing $expected-part count"; exit 1; }
    fi
    echo "[PASS] draft needs $expected SMS segment(s)"
}
check "$(printf '%0160d' 0)" 1 1
check "$(printf '%0161d' 0)" 2 2
check "$(python3 -c 'print("漢"*71)')" 2 3
