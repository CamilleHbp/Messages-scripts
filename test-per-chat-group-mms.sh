#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail

fail() { echo "[FAIL] $*" >&2; exit 1; }
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || fail 'requires a disposable emulator'
if [[ "$(adb_ shell id -u | tr -d '\r')" != 0 ]]; then adb_ root >/dev/null; adb_ wait-for-device; fi
TMP=$(mktemp -d "$TMP/group-mms.XXXXXX")
provider_db=${PROVDB:-/data/data/com.android.providers.telephony/databases/mmssms.db}
provider() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "sqlite3 '$provider_db'" | tr -d '\r'; }
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))"); tag="GroupMms$suffix"
a="+15551$suffix"; b="+15552$suffix"; me=$(adb_ shell content query --uri content://telephony/siminfo --projection number | sed -n 's/.*number=\(+[0-9][0-9]*\).*/\1/p' | head -1)
me=${me:-"+15553$suffix"}
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
adb_ shell am start -W -n "$ACT" >/dev/null
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address IN ('$a','$b')")" == 0 ]] || fail 'test address in use'
cleanup() {
  adb_ shell am force-stop "$PKG"
  for pdu in $(provider "SELECT mid FROM part WHERE text IN ('$tag-reply','$tag-private','$tag-send');"); do
    adb_ shell content delete --uri "content://mms/$pdu" >/dev/null
  done
  adb_ shell "content delete --uri content://sms --where \"body='$tag-default'\"" >/dev/null
  db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$a','$b'); DELETE FROM participants WHERE normalized_destination IN ('$a','$b');" >/dev/null
  if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG"; elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role"; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
adb_ shell am force-stop "$PKG"
private=$(db "INSERT INTO conversations(address,name) VALUES('$a','Private$tag'); SELECT last_insert_rowid();")
group=$(db "INSERT INTO conversations(address,name,group_title,group_title_custom,timestamp) VALUES('$a','Shared$tag','Shared$tag',1,9999999000000); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($private,'$a'),($group,'$a'),($group,'$b');"
pdu=$(provider "INSERT INTO pdu(date,msg_box,m_type,read,sub_id,tr_id) VALUES(strftime('%s','now'),1,132,1,-1,'$tag'); SELECT last_insert_rowid();")
provider "INSERT INTO addr(msg_id,address,type,charset) VALUES($pdu,'$a',137,106),($pdu,'$me',151,106),($pdu,'$b',130,106); INSERT INTO part(mid,ct,text,chset,seq) VALUES($pdu,'text/plain','$tag-reply',106,0);"
direct_pdu=$(provider "INSERT INTO pdu(date,msg_box,m_type,read,sub_id,tr_id) VALUES(strftime('%s','now'),1,132,1,-1,'$tag-private'); SELECT last_insert_rowid();")
provider "INSERT INTO addr(msg_id,address,type,charset) VALUES($direct_pdu,'$a',137,106),($direct_pdu,'$me',151,106); INSERT INTO part(mid,ct,text,chset,seq) VALUES($direct_pdu,'text/plain','$tag-private',106,0);"
open_group() { adb_ shell am start -W -n "$ACT" --el notification_conversation_id "$group" --es open_conversation_address "$a" >/dev/null; }
open_group
for _ in {1..20}; do [[ "$(db "SELECT conversation_id FROM messages WHERE body='$tag-reply' AND sys_id=$pdu;")" == "$group" ]] && break; sleep .5; done
[[ "$(db "SELECT conversation_id FROM messages WHERE body='$tag-reply' AND sys_id=$pdu;")" == "$group" ]] || fail 'reply with group participants was not filed in the group'
[[ "$(db "SELECT conversation_id FROM messages WHERE body='$tag-private' AND sys_id=$direct_pdu;")" == "$private" ]] || fail 'private MMS was filed in a group'
echo '[PASS] sender and Cc membership distinguish the group reply from the private MMS'
[[ "$(db "SELECT group_mms FROM conversations WHERE id=$group;")" == 0 ]] || fail 'new chat did not default to individual SMS'
wait_for_text "$tag-reply" || fail 'group not open'
tap_edittext && type_text "$tag-default" && tap_text Send || fail 'default send control missing'
for _ in {1..90}; do
  recipients=$(db "SELECT json_array_length(NULLIF(recipient_sends,'')) FROM messages WHERE body='$tag-default' AND transport='sms' AND conversation_id=$group;")
  [[ "$recipients" == 2 ]] && break
  sleep .5
done
[[ "$recipients" == 2 ]] || fail 'default group did not submit separate SMS sends'
echo '[PASS] default group text uses separate SMS sends'
adb_ shell am force-stop "$PKG"
open_group
wait_for_text "$tag-default"
tap_text 'More options' && tap_text Details || fail 'group details inaccessible'
wait_for_text 'Group MMS' && tap_text 'Group MMS' || fail 'group MMS option missing'
wait_for_text 'phone numbers' || fail 'no number-sharing disclosure'
tap_text OK
for _ in {1..10}; do [[ "$(db "SELECT group_mms FROM conversations WHERE id=$group;")" == 1 ]] && break; sleep .5; done
[[ "$(db "SELECT group_concat(group_mms,',') FROM (SELECT group_mms FROM conversations WHERE id IN ($private,$group) ORDER BY id);")" == '0,1' ]] || fail 'choice not isolated to selected chat'
adb_ shell am force-stop "$PKG"
open_group
wait_for_text "$tag-reply"
tap_edittext && type_text "$tag-send" && tap_text Send || fail 'send action missing'
for _ in {1..90}; do
  out=$(db "SELECT sys_id FROM messages WHERE conversation_id=$group AND transport='mms' AND body='$tag-send' AND sys_id>0;")
  [[ "$out" =~ ^[0-9]+$ ]] && break
  sleep .5
done
[[ "$out" =~ ^[0-9]+$ ]] || fail 'group text did not reach MMS provider'
[[ "$(provider "SELECT count(DISTINCT address) FROM addr WHERE msg_id=$out AND type=151 AND address IN ('$a','$b');")" == 2 ]] || fail 'group MMS did not include both recipients'
[[ "$(provider "SELECT count(*) FROM part WHERE mid=$out AND ct='text/plain' AND text='$tag-send';")" == 1 ]] || fail 'group MMS text missing'
echo '[PASS] opt-in survives restart and sends one text-only MMS to both group members'
