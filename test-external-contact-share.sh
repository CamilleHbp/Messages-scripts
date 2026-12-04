#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
TMP=$(mktemp -d "$TMP/contact-share.XXXXXX")
fail() { echo "[FAIL] $*"; exit 1; }
marker="Shared$(date +%s)$$"
contacts=content://com.android.contacts
number="+15557${marker: -6}"
previous="+15556${marker: -6}"
raw=""; mid=""
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
cleanup() {
    [[ -z "$raw" ]] || adb_ shell content delete --uri "$contacts/raw_contacts/$raw" >/dev/null
    [[ -z "$mid" || "$mid" == 0 ]] || adb_ shell content delete --uri "content://mms/$mid" >/dev/null
    adb_ shell am force-stop "$PKG"
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$number','$previous'); DELETE FROM participants WHERE normalized_destination IN ('$number','$previous');" >/dev/null || true
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    rm -rf "$TMP"
}
for action in SEND SEND_MULTIPLE; do
    adb_ shell cmd package query-activities --brief -a "android.intent.action.$action" -t text/x-vcard | grep -F "$PKG/.MainActivity" >/dev/null || fail "Messages missing from Android contact $action targets"
done
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address IN ('$number','$previous');")" == 0 ]] || fail 'fixture already exists'
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell content insert --uri "$contacts/raw_contacts" --bind "sourceid:s:$marker" >/dev/null
raw=$(adb_ shell "content query --uri $contacts/raw_contacts --projection _id --where \"sourceid='$marker'\"" | sed -nE 's/.*_id=([0-9]+).*/\1/p')
[[ "$raw" =~ ^[0-9]+$ ]] || fail 'fixture contact unavailable'
for data in "name $marker" "phone_v2 +15551000001" "phone_v2 +15551000002" "note Private$marker"; do
    read -r type value <<<"$data"
    adb_ shell content insert --uri "$contacts/data" --bind "raw_contact_id:i:$raw" --bind "mimetype:s:vnd.android.cursor.item/$type" --bind "data1:s:$value" >/dev/null
done
cid=$(adb_ shell content query --uri "$contacts/raw_contacts/$raw" --projection contact_id | sed -nE 's/.*contact_id=([0-9]+).*/\1/p')
lookup=$(adb_ shell content query --uri "$contacts/contacts/$cid" --projection lookup | sed -nE 's/.*lookup=(.*)/\1/p' | tr -d '\r')
key=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$lookup")
adb_ shell am start -W -n "$ACT" -a android.intent.action.SENDTO -d "smsto:$previous" --es sms_body "Prior$marker" >/dev/null
wait_for_text "Prior$marker" || fail 'previous chat unavailable'
adb_ shell am start -W -p "$PKG" -a android.intent.action.SEND -t text/x-vcard --grant-read-uri-permission --eu android.intent.extra.STREAM "$contacts/contacts/as_vcard/$key" >/dev/null
wait_for_text 'Enter name or phone number' || fail 'share did not ask for a recipient'
tap_edittext && type_text "$number"
wait_for_text 'Send to' && tap_contains 'Send to' || fail 'recipient unavailable'
wait_for_text "$marker" || fail 'draft preview missing the shared name'
python3 - "$TMP/ui.xml" "$TMP/preview-phones" <<'PYNUM' || fail 'draft preview missing shared phone numbers'
import re, sys, xml.etree.ElementTree as ET
values = [node.get('text', '') for node in ET.parse(sys.argv[1]).iter('node')]
numbers = [v for v in values if re.sub(r'[^0-9]', '', v) in ('15551000001', '15551000002')]
assert len(numbers) == 2 and len(set(numbers)) == 2
with open(sys.argv[2], 'w') as f:
    f.writelines('TEL:' + n + '\n' for n in numbers)
PYNUM
[[ "$(db "SELECT COUNT(*) FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE address IN ('$number','$previous'));")" == 0 ]] || fail 'contact sent before Send'
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address='$previous' AND composer LIKE '%shared-contact-%';")" == 0 ]] || fail 'contact leaked into the previous draft'
adb_ shell content delete --uri "$contacts/raw_contacts/$raw" >/dev/null
raw=""
tap_text Send
for _ in {1..100}; do
    mid=$(db "SELECT sys_id FROM messages WHERE media_type='contact' AND is_me=1 AND conversation_id IN (SELECT id FROM conversations WHERE address='$number') LIMIT 1;")
    [[ "$mid" =~ ^[1-9][0-9]*$ ]] && break
    sleep 1
done
[[ "$mid" =~ ^[1-9][0-9]*$ ]] || fail 'contact MMS was not submitted'
part=$(adb_ shell content query --uri "content://mms/$mid/part" --projection _id:ct | sed -nE 's/.*_id=([0-9]+), ct=text\/(x-)?vcard.*/\1/p')
[[ "$part" =~ ^[0-9]+$ ]] || fail 'missing outgoing contact part'
adb_ exec-out content read --uri "content://mms/part/$part" > "$TMP/shared.vcf"
grep -F "FN:$marker" "$TMP/shared.vcf" >/dev/null || fail 'submitted name differs from preview'
while IFS= read -r line; do grep -F "$line" "$TMP/shared.vcf" >/dev/null || fail 'submitted number differs from preview'; done < "$TMP/preview-phones"
if grep -F "Private$marker" "$TMP/shared.vcf" >/dev/null; then fail 'contact note was included'; fi
echo '[PASS] Android Contacts share opened a recipient picker, previewed both numbers, and submitted only the displayed fields after the source was deleted'
