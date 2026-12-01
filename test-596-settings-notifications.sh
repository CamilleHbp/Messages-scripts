#!/usr/bin/env bash
# #596: the redesigned Settings screen's Notifications row must open the app's
# own notification page, not jump to Android's app-notification settings (which
# is what made settings read as half new UI, half old UI). Back must return to
# the screen the page was opened from, General settings or Advanced settings.
source "$(dirname "$0")/env.sh"
set -uo pipefail

PASS=0; FAIL=0
pass() { printf '[PASS] %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf '[FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }
info() { printf '\n=== %s ===\n' "$1"; }
[[ "$ANDROID_SERIAL" == emulator-* ]] || { printf 'Requires a disposable emulator.\n'; exit 1; }

NOTIF=$(res_string settings_notif_title)
MANAGE=$(res_string settings_notif_manage_channels)
INBOX=$(res_string settings_inbox_title)
ADV=$(res_string settings_advanced_title)
GENERAL=$(res_string settings_general)
DIAG=$(res_string diagnostics_title)
for label in "$NOTIF" "$MANAGE" "$INBOX" "$ADV" "$GENERAL" "$DIAG"; do
    [ -n "$label" ] || { printf 'env.sh: a required string is missing\n'; exit 1; }
done

adb_ root >/dev/null 2>&1; adb_ wait-for-device; sleep 1
cleanup() { adb_ shell am force-stop "$PKG" >/dev/null 2>&1 || true; }
trap cleanup EXIT

focus_pkg() {
    adb_ shell dumpsys window 2>/dev/null | tr -d '\r' \
        | grep -m1 'mCurrentFocus=' | sed -E 's#.*u0 ([^/]+)/.*#\1#'
}

open_settings() {
    adb_ shell am force-stop "$PKG" >/dev/null 2>&1
    sleep 1
    adb_ shell am start -n "$ACT" --ez open_settings true >/dev/null 2>&1
    sleep 5
    dump_ui >/dev/null 2>&1 || true
    if grep -qF 'text="Not now"' "$TMP/ui.xml" 2>/dev/null; then tap_text "Not now"; sleep 2; fi
    wait_for_text "$INBOX" 10
}

open_advanced() {
    open_settings || return 1
    for i in 1 2 3 4 5 6 7 8; do
        dump_ui >/dev/null 2>&1 || continue
        if tap_text "$ADV" >/dev/null 2>&1; then
            sleep 2
            wait_for_text "$DIAG" 8 && return 0
        fi
        adb_ shell input swipe 540 1700 540 800 400 >/dev/null 2>&1
        sleep 1
    done
    return 1
}

info "General settings: Notifications opens the app's own page"
open_settings || { fail 'General settings did not open'; exit 1; }
tap_text "$NOTIF" >/dev/null 2>&1 || { fail 'the Notifications row is missing'; exit 1; }
sleep 3
dump_ui >/dev/null 2>&1 || true
focused=$(focus_pkg)
if [ "$focused" = "$PKG" ]; then
    pass 'the app still owns the screen after tapping Notifications'
else
    fail "Notifications left the app for '${focused:-unknown}'"
fi
if wait_for_text "$MANAGE" 6; then
    pass 'the in-app notification page is showing'
else
    fail 'the in-app notification page did not appear'
fi

info "General settings: Back returns to General settings"
adb_ shell input keyevent 4 >/dev/null 2>&1
sleep 2
dump_ui >/dev/null 2>&1 || true
if grep -qF "text=\"$GENERAL\"" "$TMP/ui.xml" && ! grep -qF "text=\"$MANAGE\"" "$TMP/ui.xml"; then
    pass 'Back landed on General settings'
else
    fail 'Back did not return to General settings'
fi

info "Advanced settings: Notifications opens the same page"
open_advanced || { fail 'Advanced settings did not open'; exit 1; }
tap_text "$NOTIF" >/dev/null 2>&1 || { fail 'the Notifications row is missing in Advanced'; exit 1; }
sleep 3
dump_ui >/dev/null 2>&1 || true
if [ "$(focus_pkg)" = "$PKG" ] && wait_for_text "$MANAGE" 6; then
    pass 'Advanced settings opens the in-app notification page too'
else
    fail 'Advanced settings did not open the in-app notification page'
fi

info "Advanced settings: Back returns to Advanced settings"
adb_ shell input keyevent 4 >/dev/null 2>&1
sleep 2
dump_ui >/dev/null 2>&1 || true
if grep -qF "text=\"$DIAG\"" "$TMP/ui.xml"; then
    pass 'Back landed on Advanced settings'
else
    fail 'Back did not return to Advanced settings'
fi

printf '\n--- %d passed, %d failed ---\n' "$PASS" "$FAIL"
exit $((FAIL > 0))
