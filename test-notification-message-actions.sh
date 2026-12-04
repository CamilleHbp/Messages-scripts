#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo '[FAIL] requires a disposable emulator'; exit 1; }
runner="$PKG.test/.NotificationActionsProbe"
if ! adb_ shell pm list instrumentation | grep -F "$runner" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
fi
work=$(mktemp -d "$TMP/actions.XXXXXX")
marker="actions$(date +%s)$$"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
sql() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell content delete --uri content://sms --where "\"body LIKE '$marker%'\"" >/dev/null
    if [[ -f "$work/numbers" ]]; then
        while read -r n; do
            sql "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$n'; DELETE FROM participants WHERE normalized_destination='$n';" >/dev/null
        done < "$work/numbers"
    fi
    if [[ "$role" != "$PKG" ]]; then
        adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
        [[ -z "$role" ]] || adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null
    fi
    rm -rf "$work"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
adb_ shell am start -W -n "$ACT" >/dev/null
adb_ shell input keyevent KEYCODE_HOME
flag() {
    for _ in {1..120}; do
        adb_ shell run-as "$PKG" test -f "files/$1" && return 0
        kill -0 "$pid" 2>/dev/null || return 1
        sleep 0.25
    done
    return 1
}
FAIL=0
for mode in delete reply; do
    tag="$marker-$mode"
    number="+1555$(printf '%07d' "$(( ( $(date +%s) + $$ + RANDOM ) % 10000000 ))")"
    [[ "$(sql "SELECT COUNT(*) FROM conversations WHERE address='$number'")" == 0 ]] || exit 1
    echo "$number" >> "$work/numbers"
    adb_ shell am instrument -w -e marker "$tag" -e mode "$mode" "$runner" > "$work/$mode" &
    pid=$!
    if flag "$tag-ready"; then adb_ emu sms send "$number" "$tag-first" >/dev/null; fi
    if [[ "$mode" == delete ]] && flag "$tag-captured"; then adb_ emu sms send "$number" "$tag-second" >/dev/null; fi
    wait "$pid" || true
    if grep -Fq 'result=PASS' "$work/$mode"; then
        if [[ "$mode" == delete ]]; then
            echo '[PASS] the original Delete action trashes only its message and preserves the newer notification'
        else
            echo '[PASS] inline reply uses the receiving SIM and honors an explicit per-chat SIM override'
        fi
    else
        cat "$work/$mode"
        echo "[FAIL] notification $mode"
        FAIL=$((FAIL+1))
    fi
done
exit $((FAIL > 0))
