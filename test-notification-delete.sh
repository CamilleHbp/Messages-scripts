#!/usr/bin/env bash
# The notification action moves its displayed incoming message to Trash.
source "$(dirname "$0")/env.sh"

PASS=0; FAIL=0
ok()  { echo "[PASS] $1"; PASS=$((PASS + 1)); }
bad() { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }

[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
MARK="notifdel$(date +%s)$$"
NUM="+1555$(printf '%07d' "$(( ($(date +%s) + $$) % 10000000 ))")"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
sql() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
[[ "$(sql "SELECT COUNT(*) FROM conversations WHERE address='$NUM'")" == 0 ]] || exit 1

cleanup() {
    adb_ shell content delete --uri content://sms --where "\"body='$MARK hello'\"" >/dev/null
    sql "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address='$NUM'; DELETE FROM participants WHERE normalized_destination='$NUM';" >/dev/null
    if [[ "$role" != "$PKG" ]]; then
        adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
        [[ -z "$role" ]] || adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null
    fi
}
trap cleanup EXIT

adb_ shell cmd role add-role-holder android.app.role.SMS "$PKG" >/dev/null 2>&1
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null
adb_ shell pm grant "$PKG" android.permission.RECEIVE_SMS 2>/dev/null

info "Post a notification for an incoming message"
adb_ shell am force-stop "$PKG"; sleep 1
adb_ shell am start -W -n "$ACT" >/dev/null 2>&1
adb_ shell input keyevent KEYCODE_HOME
for _ in $(seq 1 3); do
    adb_ emu sms send "$NUM" "$MARK hello" >/dev/null 2>&1
    for _ in $(seq 1 10); do
        [ "$(sql "SELECT COUNT(*) FROM messages WHERE body LIKE '%$MARK%';")" = "1" ] && break 2
        sleep 1
    done
done
MSG_ID=$(sql "SELECT id FROM messages WHERE body LIKE '%$MARK%';")
CONVO_ID=$(sql "SELECT id FROM conversations WHERE address='$NUM';")
if [ -n "$MSG_ID" ]; then ok "incoming message stored (id=$MSG_ID)"; else bad "message never arrived"; exit 1; fi

info "The notification carries a Delete action"
if adb_ shell "dumpsys notification --noredact" 2>/dev/null | tr -d '\r' \
        | awk -v pkg="$PKG" '/NotificationRecord/ {blk = ($0 ~ pkg)} blk' \
        | grep -q '"Delete"'; then
    ok "notification exposes a Delete action"
else
    bad "no Delete action on the notification"
fi

info "Invoke the action: move the message to Trash"
adb_ shell run-as "$PKG" am broadcast --user 0 -n "$PKG/.sms.DeleteMessageReceiver" \
    -a com.anindra.messages.NOTIFICATION_DELETE \
    --es address "$NUM" --el notification_conversation_id "$CONVO_ID" --el notification_message_id "$MSG_ID" --ei notif_id "$CONVO_ID" >/dev/null 2>&1
for _ in $(seq 1 10); do
    DELETED_AT=$(sql "SELECT deleted_at FROM messages WHERE id=$MSG_ID;")
    [ -n "$DELETED_AT" ] && [ "$DELETED_AT" != "0" ] && break
    sleep 1
done
if [ -n "$DELETED_AT" ] && [ "$DELETED_AT" != "0" ]; then
    ok "message moved to Trash (deleted_at=$DELETED_AT)"
else
    bad "message not trashed (deleted_at=${DELETED_AT:-none})"
fi
if [ "$(sql "SELECT COUNT(*) FROM messages WHERE id=$MSG_ID;")" = "1" ]; then
    ok "message row kept, so it is recoverable from Trash"
else
    bad "message row purged instead of trashed"
fi

info "Results: $PASS passed, $FAIL failed"
exit $((FAIL > 0))
