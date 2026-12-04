#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
[[ "$ANDROID_SERIAL" == emulator-* && "$(adb_ shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || exit 1
mode=${1:-transcript}
[[ "$mode" == transcript || "$mode" == shortcut ]] || exit 2
TMP=$(mktemp -d "$TMP/chat-tools.XXXXXX")
fail() { echo "[FAIL] $*"; exit 1; }
marker="Tools$(date +%s)$$"
number="+15557${marker: -6}"
second="+15556${marker: -6}"
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE name='$marker';" >/dev/null
    if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
    elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    rm -rf "$TMP"
}
if [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null; fi
trap cleanup EXIT
adb_ shell am start -W -n "$ACT" >/dev/null
for _ in {1..15}; do [[ "$(db 'SELECT count(*) FROM conversations;' 2>/dev/null)" =~ ^[0-9]+$ ]] && break; sleep 1; done
adb_ shell am force-stop "$PKG"
direct=$(db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$number','$marker','direct',1000); SELECT last_insert_rowid();")
group=$(db "INSERT INTO conversations(address,name,snippet,timestamp,group_title,group_title_custom) VALUES('$number','$marker','group',3000,'Group$marker',1); SELECT last_insert_rowid();")
db "INSERT INTO conversation_recipients VALUES($direct,'$number'),($group,'$number'),($group,'$second');
INSERT INTO messages(conversation_id,body,timestamp,is_me,status,address) VALUES($direct,'Direct$marker',1000,0,'received','$number'),($group,'Earlier$marker',2000,0,'received','$second'),($group,'Later$marker',3000,1,'sent','');"
probe="$PKG.test/.ChosenChatProbe"
if ! adb_ shell pm list instrumentation | grep -F "$probe" >/dev/null; then
    (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
    adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
fi
adb_ shell am instrument -w -e mode "$mode" -e marker "$marker" -e number "$number" -e direct "$direct" -e group "$group" "$probe" > "$TMP/result"
grep -F 'chatTest=PASS' "$TMP/result" >/dev/null || { cat "$TMP/result"; fail "$mode regression"; }
if [[ "$mode" == shortcut ]]; then
    echo '[PASS] Registered only the chosen group, opened its published intent and removed it'
else
    echo '[PASS] System clipboard contains the chronological transcript with speakers and timestamps'
fi
