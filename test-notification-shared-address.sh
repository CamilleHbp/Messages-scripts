#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || { echo 'Requires an emulator.'; exit 1; }
TMP=$(mktemp -d "$TMP/notification-routing.XXXXXX")
PASS=0; FAIL=0
check() { if "$@"; then echo "[PASS] $*"; PASS=$((PASS+1)); else echo "[FAIL] $*"; FAIL=$((FAIL+1)); fi; }
mark="routing$(date +%s)$$"
a="+1555$(date +%s | tail -c 8)"
b="+1556$(date +%s | tail -c 8)"
sql() { printf '%s\n' ".timeout 5000" "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    adb_ shell content delete --uri content://sms --where "\"body='$mark-private'\"" >/dev/null
    sql "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE name IN ('$mark-group','$mark-direct'); DELETE FROM participants WHERE normalized_destination='$a';" >/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
adb_ shell am start -W -n "$ACT" >/dev/null
sql "INSERT INTO conversations(address,name,group_title) VALUES('$a','$mark-group','$mark-group');"
group=$(sql "SELECT id FROM conversations WHERE name='$mark-group';")
sql "INSERT INTO conversation_recipients VALUES($group,'$a'); INSERT INTO conversation_recipients VALUES($group,'$b');
     INSERT INTO conversations(address,name) VALUES('$a','$mark-direct');"
direct=$(sql "SELECT id FROM conversations WHERE name='$mark-direct';")
sql "INSERT INTO conversation_recipients VALUES($direct,'$a'); INSERT INTO messages(conversation_id,body,timestamp,is_me,status) VALUES($group,'$mark-group-body',1000,0,'received');"
adb_ shell input keyevent KEYCODE_HOME
adb_ emu sms send "$a" "$mark-private" >/dev/null
for _ in $(seq 1 30); do
    [[ "$(sql "SELECT conversation_id FROM messages WHERE body='$mark-private';")" == "$direct" ]] && break
    sleep 1
done
check test "$(sql "SELECT conversation_id FROM messages WHERE body='$mark-private';")" = "$direct"
for _ in $(seq 1 15); do
    adb_ shell dumpsys notification --noredact > "$TMP/shade"
    rg -q "NotificationRecord.*pkg=$PKG .*id=($direct|$group) " "$TMP/shade" && break
    sleep 1
done
check rg -q "NotificationRecord.*pkg=$PKG .*id=$direct " "$TMP/shade"
if rg -q "NotificationRecord.*pkg=$PKG .*id=$group " "$TMP/shade"; then
    echo "[FAIL] private message also notified on group"; FAIL=$((FAIL+1))
else
    echo "[PASS] group received no notification"; PASS=$((PASS+1))
fi
# Explicitly target the older group using the same address as the private chat.
adb_ shell am start -W -n "$ACT" --es open_conversation_address "$a" --el notification_conversation_id "$group" >/dev/null
for _ in 1 2 3; do dump_ui && rg -q "$mark-group-body" "$TMP/ui.xml" && break; done
check rg -q "$mark-group-body" "$TMP/ui.xml"
adb_ shell input keyevent KEYCODE_HOME
sql "UPDATE conversations SET unread_count=1 WHERE id IN ($group,$direct);"
adb_ shell run-as "$PKG" am broadcast --user 0 -a com.anindra.messages.MARK_READ -n "$PKG/.sms.MarkReadReceiver" \
    --es address "$a" --el notification_conversation_id "$direct" --ei notif_id "$direct" >/dev/null
for _ in $(seq 1 10); do
    [[ "$(sql "SELECT unread_count FROM conversations WHERE id=$direct;")" == 0 ]] && break
    sleep 0.3
done
check test "$(sql "SELECT unread_count FROM conversations WHERE id=$direct;")" = 0
check test "$(sql "SELECT unread_count FROM conversations WHERE id=$group;")" = 1
mid=$(sql "SELECT id FROM messages WHERE body='$mark-private';")
adb_ shell run-as "$PKG" am broadcast --user 0 -a com.anindra.messages.NOTIFICATION_DELETE -n "$PKG/.sms.DeleteMessageReceiver" \
    --es address "$a" --el notification_conversation_id "$direct" --el notification_message_id "$mid" --ei notif_id "$direct" >/dev/null
for _ in $(seq 1 10); do
    [[ "$(sql "SELECT deleted_at>0 FROM messages WHERE body='$mark-private';")" == 1 ]] && break
    sleep 0.3
done
check test "$(sql "SELECT deleted_at>0 FROM messages WHERE body='$mark-private';")" = 1
check test "$(sql "SELECT deleted_at FROM messages WHERE body='$mark-group-body';")" = 0
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0))
