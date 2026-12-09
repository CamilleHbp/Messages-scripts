#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ]] || fail "requires an emulator"
body="lockedSend$(date +%s)$$"
number=5554
prefs="shared_prefs/messages_settings.xml"
backup=$(mktemp "$TMP/delayed-send-locked.XXXXXX")
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
had_prefs=false
conversation=""
created_conversation=false
had_sms_role=$(adb_ shell cmd role get-role-holders android.app.role.SMS | tr -d '\r')
cleanup() {
    adb_ shell input keyevent KEYCODE_WAKEUP
    adb_ shell wm dismiss-keyguard
    adb_ shell am force-stop "$PKG"
    if [[ -n "$conversation" ]]; then
        adb_ shell "run-as $PKG content delete --uri content://sms --where \"body='$body'\"" >/dev/null 2>&1 || true
        db "DELETE FROM messages WHERE body='$body';
            UPDATE conversations SET composer='',draft='' WHERE id=$conversation AND draft='$body';" >/dev/null
        if $created_conversation; then
            db "DELETE FROM conversations WHERE id=$conversation AND NOT EXISTS
                (SELECT 1 FROM messages WHERE conversation_id=$conversation);" >/dev/null
        else
            db "UPDATE conversations SET snippet=$old_snippet,timestamp=$old_timestamp,draft=$old_draft,
                draft_date=$old_draft_date,composer=$old_composer WHERE id=$conversation;" >/dev/null
        fi
    fi
    if $had_prefs; then adb_ shell "run-as $PKG sh -c 'cat > $prefs'" < "$backup"
    else adb_ shell run-as "$PKG" rm -f "$prefs"; fi
    if [[ -n "$had_sms_role" && "$had_sms_role" != "$PKG" ]]; then
        adb_ shell cmd role add-role-holder android.app.role.SMS "$had_sms_role" >/dev/null
    elif [[ -z "$had_sms_role" ]]; then
        adb_ shell cmd role remove-role-holder android.app.role.SMS "$PKG" >/dev/null
    fi
    rm -f "$backup"
}
adb_ shell input keyevent KEYCODE_WAKEUP
adb_ shell wm dismiss-keyguard
adb_ shell am force-stop "$PKG"
if adb_ exec-out run-as "$PKG" cat "$prefs" > "$backup" 2>/dev/null; then had_prefs=true; fi
trap cleanup EXIT
adb_ shell cmd role add-role-holder android.app.role.SMS "$PKG" >/dev/null
bash "$(dirname "$0")/grant-permissions.sh" >/dev/null
adb_ shell am force-stop "$PKG"
adb_ shell run-as "$PKG" mkdir -p shared_prefs
adb_ shell "run-as $PKG sh -c 'cat > $prefs'" <<XML
<map><boolean name="first_import_done" value="true"/><boolean name="delayed_sending_enabled" value="true"/><int name="delay_seconds" value="10"/></map>
XML

seed() {
    adb_ shell am start -W -n "$ACT" >/dev/null
    for attempt in {1..15}; do
        if db 'SELECT count(*) FROM conversations;' >/dev/null 2>&1; then return; fi
        sleep 1
    done
    fail "database did not initialize"
}
seed
conversation=$(db "SELECT id FROM conversations WHERE address='$number' AND deleted_at=0 LIMIT 1;")
if [[ -z "$conversation" ]]; then
    conversation=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','Locked send regression','',1000);
        SELECT last_insert_rowid();")
    created_conversation=true
else
    old_snippet=$(db "SELECT quote(snippet) FROM conversations WHERE id=$conversation;")
    old_timestamp=$(db "SELECT timestamp FROM conversations WHERE id=$conversation;")
    old_draft=$(db "SELECT quote(draft) FROM conversations WHERE id=$conversation;")
    old_draft_date=$(db "SELECT draft_date FROM conversations WHERE id=$conversation;")
    old_composer=$(db "SELECT quote(composer) FROM conversations WHERE id=$conversation;")
    db "UPDATE conversations SET composer='',draft='' WHERE id=$conversation;" >/dev/null
fi

adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$body" >/dev/null
wait_for_text "text=\"$body\"" || fail "could not open the composer"
tap_text Send || fail "could not tap Send"
state=$(db "SELECT json_extract(composer,'$.state') FROM conversations WHERE draft='$body' AND composer<>'';")
[[ "$state" = QUEUED ]] || fail "message did not enter the delayed-send queue"
adb_ shell input keyevent KEYCODE_SLEEP
screen_asleep() { adb_ shell dumpsys power | grep -c 'mWakefulness=Asleep' >/dev/null; }
for attempt in {1..10}; do
    if screen_asleep; then break; fi
    sleep 1
done
screen_asleep || fail "screen did not turn off"

for attempt in {1..30}; do
    status=$(db "SELECT status FROM messages WHERE body='$body' AND is_me=1;")
    [[ "$status" = sent || "$status" = delivered ]] && break
    sleep 1
done
[[ "$status" = sent || "$status" = delivered ]] || fail "SMS did not receive Android's sent callback while locked (status: ${status:-no outgoing row})"
screen_asleep || fail "the screen woke before the assertion"
adb_ shell input keyevent KEYCODE_WAKEUP
adb_ shell wm dismiss-keyguard
adb_ shell am start -W -n "$ACT" >/dev/null
sleep 2
[[ "$(db "SELECT count(*) FROM messages WHERE body='$body' AND is_me=1;")" = 1 ]] || fail "resuming created a duplicate SMS"
[[ "$(db "SELECT count(*) FROM conversations WHERE draft='$body';")" = 0 ]] || fail "sent message remained in the composer"
echo "[PASS] Android acknowledged exactly one delayed SMS while the screen was off"
