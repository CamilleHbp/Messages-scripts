#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
TMP=$(mktemp -d "$TMP/shorten.XXXXXX")
number="+15557$(printf '%06d' "$((($(date +%s)+$$)%1000000))")"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
fail() { echo "[FAIL] $*"; exit 1; }
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail 'fixture already exists'
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
cleanup() {
    adb_ shell am force-stop "$PKG"
    adb_ shell "content delete --uri content://sms --where \"address='$number' AND body='$short'\"" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$number'; DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
body=$(python3 -c 'print("ê"*72+"é")')
short=$(python3 -c 'print("e"*72+"é")')
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am force-stop "$PKG"
adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$body" >/dev/null
wait_for_text "$body" || fail 'fixture draft not visible'
wait_for_text "Reduce to 1 SMS" 3 || fail 'no SMS reduction offered'
tap_text 'Reduce to 1 SMS'
wait_for_text "$short" || fail 'exact replacement missing in preview'
tap_text Cancel
wait_for_text "$body" || fail 'cancel changed the draft'
tap_text 'Reduce to 1 SMS'
tap_text 'Use this text'
wait_for_text "$short" || fail 'accepted wording missing'
if grep -F 'Reduce to 1 SMS' "$TMP/ui.xml" >/dev/null; then fail 'single-part draft still offers reduction'; fi
[[ "$(db "SELECT COUNT(*) FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE address='$number');")" == 0 ]] || fail 'preview sent a message'
echo '[PASS] preview and cancel preserve the original, acceptance keeps GSM accents and reduces two parts to one without sending'
tap_text Send || fail 'send action missing'
for _ in {1..100}; do
    stored=$(db "SELECT sys_id FROM messages WHERE body='$short' AND is_me=1 AND transport='sms' AND conversation_id IN (SELECT id FROM conversations WHERE address='$number');")
    [[ "$stored" =~ ^[1-9][0-9]*$ ]] && break
    sleep 1
done
[[ "$stored" =~ ^[1-9][0-9]*$ ]] || fail 'accepted wording did not reach telephony'
adb_ shell content query --uri "content://sms/$stored" --projection body | grep -F "$short" >/dev/null || fail 'provider SMS differs from the preview'
echo '[PASS] Send submits the accepted single-part text to the SMS provider'
