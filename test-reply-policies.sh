#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || exit 1
mode=${1:-both}
case "$mode" in archive|transport|button|both) ;; *) exit 2 ;; esac
runner="$PKG.test/.ReplyPoliciesProbe"
if ! adb_ shell pm list instrumentation | grep -F "$runner" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
fi
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
restore() {
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
}
trap restore EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
for feature in archive transport button; do
    [[ "$mode" == both || "$feature" == "$mode" ]] || continue
    if [[ "$feature" == button ]]; then
        adb_ shell input keyevent WAKEUP
        adb_ shell wm dismiss-keyguard
        adb_ shell am start -W -n "$ACT" >/dev/null
    fi
    number=$(printf '+15559%06d' "$((($(date +%s)+RANDOM)%1000000))")
    result=$(adb_ shell am instrument -w -e mode "$feature" -e number "$number" "$runner")
    grep -Fq 'replyPolicyTest=PASS' <<< "$result" || { echo "[FAIL] $feature: $result"; exit 1; }
    echo "[PASS] $feature"
done
