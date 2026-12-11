#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ]] || fail "requires an emulator"
prefs="shared_prefs/messages_settings.xml"
body="sendNow$(date +%s)$$"
number="+120255501$(printf '%02d' "$((RANDOM % 100))")"
backup=$(mktemp "$TMP/send-now.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
had_prefs=false
created=false
adb_ shell am force-stop "$PKG"
if adb_ exec-out run-as "$PKG" cat "$prefs" > "$backup" 2>/dev/null; then had_prefs=true; fi
cleanup() {
    adb_ shell am force-stop "$PKG"
    if $created; then
        adb_ shell "run-as $PKG content delete --uri content://sms --where \"body='$body'\"" >/dev/null 2>&1 || true
        db "DELETE FROM messages WHERE body='$body';
            DELETE FROM conversations WHERE address='$number' AND NOT EXISTS
                (SELECT 1 FROM messages WHERE conversation_id=conversations.id);" >/dev/null
    fi
    if $had_prefs; then adb_ shell "run-as $PKG sh -c 'cat > $prefs'" < "$backup"
    else adb_ shell run-as "$PKG" rm -f "$prefs"; fi
    rm -f "$backup"
}
trap cleanup EXIT
adb_ shell run-as "$PKG" mkdir -p shared_prefs
adb_ shell "run-as $PKG sh -c 'cat > $prefs'" <<XML
<map><boolean name="first_import_done" value="true"/><boolean name="delayed_sending_enabled" value="true"/><int name="delay_seconds" value="30"/></map>
XML
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT count(*) FROM conversations WHERE address='$number';")" = 0 ]] || fail "test number already used"
created=true
adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$body" >/dev/null
wait_for_text "text=\"$body\"" || fail "composer did not open"
tap_text "$(res_string icon_send)" || fail "Send missing"
started=$SECONDS
tap_text "$(res_string notif_scheduled_send_now)" || fail "Send now missing"
count() { db "SELECT count(*) FROM messages WHERE body='$body' AND is_me=1;"; }
while [[ "$(count)" = 0 && $((SECONDS-started)) -lt 15 ]]; do sleep 1; done
[[ "$(count)" = 1 && $((SECONDS-started)) -lt 20 ]] || fail "message did not dispatch before the delay"
sleep 31
[[ "$(count)" = 1 ]] || fail "timer sent another copy"
echo "[PASS] Send now dispatched once before the deadline"
