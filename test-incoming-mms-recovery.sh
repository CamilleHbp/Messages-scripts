#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo 'Requires a disposable emulator.'; exit 1; }
fixture="$PKG.test/.NotificationActionsProbe"
if ! adb_ shell pm list instrumentation | grep -F "$fixture" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
fi
TMP=$(mktemp -d "$TMP/incoming-mms.XXXXXX")
marker="mmsrecovery$(date +%s)$$"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am instrument -w -e marker "$marker-cleanup" "$fixture" >/dev/null
    if [[ -z "$role" ]]; then
        adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then
        adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
adb_ shell am instrument -w -e marker "$marker" "$fixture" | tr -d '\r' > "$TMP/result"
cat "$TMP/result"
grep -q 'outcomes=passed' "$TMP/result" || { echo '[FAIL] transient or ambiguous download lost, or permanent response retained'; exit 1; }
echo '[PASS] short unreadable and transient responses preserved; permanent refusal removed; completed row and sender survive repeated callbacks'
id=$(sed -n 's/^INSTRUMENTATION_RESULT: manual=\([0-9][0-9]*\)$/\1/p' "$TMP/result")
[[ "$id" =~ ^[0-9]+$ ]]
adb_ shell am force-stop "$PKG"
adb_ shell am start -W -n "$ACT" >/dev/null
wait_for_text "MMS download needs another attempt." || { echo '[FAIL] no manual retry after process restart'; exit 1; }
tap_text Retry || { echo '[FAIL] missing inbox retry action'; exit 1; }
for _ in {1..20}; do
    if adb_ logcat -d -s MmsDownload | grep -F "download requested for content://mms/$id from http://127.0.0.1/$marker/manual" >/dev/null; then
        echo '[PASS] inbox Retry starts a fresh transfer for the retained announcement'
        exit 0
    fi
    sleep 0.5
done
echo '[FAIL] retry did not dispatch the retained MMS'
exit 1
