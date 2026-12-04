#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
fixture="$PKG.test/.PortableAttachmentsProbe"
if ! adb_ shell pm list instrumentation | grep -F "$fixture" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
fi
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
out=$(adb_ shell am instrument -w -e marker "portable-rich$(date +%s)$$" "$fixture" | tr -d '\r')
echo "$out"
if ! grep -Fq 'outcomes=passed' <<< "$out"; then echo '[FAIL] portable attachment restore failed'; exit 1; fi
echo '[PASS] private restore and PIN merge recovered both photos, played the audio and video, and opened the original contact after deleting provider files'
