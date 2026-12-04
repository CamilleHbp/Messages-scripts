#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
runner="$PKG.test/.NotificationActionsProbe"
if ! adb_ shell pm list instrumentation | grep -F "$runner" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
fi
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
restore() {
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
}
trap restore EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
out=$(adb_ shell am instrument -w -e marker "mmsfilter$(date +%s)$$" "$runner")
if ! grep -Fq 'filter=PASS' <<< "$out"; then echo "[FAIL] $out"; exit 1; fi
echo '[PASS] sender and caption filters retained MMS pictures quietly, allowed normal delivery, and survived resync'
