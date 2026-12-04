#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }
[[ "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail "requires an emulator"
tag="parts$(date +%s)$$"
number="+1555$(printf '%07d' "$(( ($(date +%s) + $$) % 10000000 ))")"
body="$tag$(printf '%0320d' 0)"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address='$number'")" == 0 ]] || fail "test address already in use"
cleanup() {
  adb_ shell am force-stop "$PKG"
  adb_ shell "content delete --uri content://sms --where \"body='$body'\"" >/dev/null
  db "DELETE FROM message_provider_ids WHERE message_id IN (SELECT id FROM messages WHERE body='$body');
      DELETE FROM messages WHERE body='$body';
      DELETE FROM conversation_recipients WHERE conversation_id IN (SELECT id FROM conversations WHERE address='$number');
      DELETE FROM conversations WHERE address='$number';
      DELETE FROM participants WHERE normalized_destination='$number';" >/dev/null
}
trap cleanup EXIT
adb_ shell am force-stop "$PKG"
adb_ shell am start -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$number" --es sms_body "$body" >/dev/null
wait_for_text "$body" || fail "direct SMS draft missing"
tap_text Send || fail "send control missing"
for attempt in {1..30}; do
  status=$(db "SELECT status FROM messages WHERE body='$body' AND is_me=1 LIMIT 1;")
  [[ "$status" == sent || "$status" == delivered || "$status" == failed ]] && break
  sleep 1
done
[[ "$status" == sent || "$status" == delivered ]] || fail "multipart test SMS ended with status '$status'"
ledger=$(db "SELECT recipient_sends FROM messages WHERE body='$body' AND is_me=1;")
python3 - "$ledger" "$number" <<'PY' || fail "the radio did not confirm every segment for the direct recipient"
import json, sys
try:
    row, = json.loads(sys.argv[1])
    assert row["direct"] and row["address"] == sys.argv[2] and row["attempt"] == 1
    assert row["parts"] >= 3 and sorted(row["sent"]) == list(range(row["parts"]))
    assert not row["failed"]
except (AssertionError, KeyError, ValueError):
    sys.exit(1)
PY
pass "the direct SMS records one successful send callback for each segment"
for attempt in {1..10}; do
  mirrors=$(db "SELECT COUNT(*) FROM message_provider_ids p JOIN messages m ON m.id=p.message_id WHERE m.body='$body' AND p.transport='sms';")
  [[ "$mirrors" == 1 ]] && break
  sleep 1
done
[[ "$mirrors" == 1 ]] || fail "expected exactly one system sent record for the multipart SMS"
provider_rows=$(adb_ shell "content query --uri content://sms/sent --projection _id --where \"body='$body'\"" | tr -d '\r')
[[ "$(grep -c '_id=' <<< "$provider_rows")" == 1 ]] || fail "multipart callbacks wrote duplicate Android Sent entries"
pass "the completed direct SMS is mirrored once"
