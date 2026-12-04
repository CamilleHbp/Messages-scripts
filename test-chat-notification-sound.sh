#!/usr/bin/env bash
source "$(dirname "$0")/env.sh"
set -euo pipefail
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
mode="${1:-ui}"
[[ "$mode" == ui || "$mode" == instrumentation ]] || exit 1
TMP=$(mktemp -d "$TMP/chat-sound.XXXXXX")
fail() { echo "[FAIL] $*"; exit 1; }
suffix=$(printf '%06d' "$((($(date +%s)+$$)%1000000))")
num="+15559$suffix"; other="+15558$suffix"; marker="Channel$suffix"
db() { printf '.timeout 5000\n%s\n' "$1" | adb_ shell -T "run-as $PKG sqlite3 databases/messages.db" | tr -d '\r'; }
role=$(adb_ shell cmd role get-role-holders --user 0 android.app.role.SMS | tr -d '\r')
permitted=$(adb_ shell dumpsys package "$PKG" | grep -F 'android.permission.POST_NOTIFICATIONS: granted=true' || true)
prefs=shared_prefs/messages_settings.xml
if ! adb_ shell run-as "$PKG" test -f databases/messages.db; then adb_ shell am start -n "$ACT" >/dev/null; fi
for _ in {1..30}; do
    adb_ shell run-as "$PKG" test -f databases/messages.db && break
    sleep 1
done
adb_ shell am force-stop "$PKG"
if adb_ shell run-as "$PKG" test -f "$prefs"; then
    adb_ exec-out run-as "$PKG" cat "$prefs" > "$TMP/original.xml"
else
    echo '<map/>' > "$TMP/original.xml"
    touch "$TMP/created-prefs"
fi
[[ "$(db "SELECT COUNT(*) FROM conversations WHERE address IN ('$num','$other');")" == 0 ]] || fail 'fixture already exists'
cleanup() {
    adb_ shell am force-stop "$PKG" >/dev/null
    if [[ -f "$TMP/created-prefs" ]]; then adb_ shell run-as "$PKG" rm -f "$prefs"
    else adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'" < "$TMP/original.xml"; fi
    db "PRAGMA foreign_keys=ON; DELETE FROM conversations WHERE address IN ('$num','$other'); DELETE FROM participants WHERE normalized_destination IN ('$num','$other');" >/dev/null
    if [[ "$mode" == ui ]]; then
        if [[ -z "$role" ]]; then adb_ shell cmd role remove-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null
        elif [[ "$role" != "$PKG" ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$role" >/dev/null; fi
    fi
    if [[ -z "$permitted" ]]; then adb_ shell pm revoke "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT
if [[ "$mode" == ui ]]; then adb_ shell cmd role add-role-holder --user 0 android.app.role.SMS "$PKG" >/dev/null; fi
adb_ shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null
adb_ shell run-as "$PKG" mkdir -p shared_prefs
python3 - "$TMP/original.xml" <<'PY' | adb_ shell -T "run-as $PKG sh -c 'cat > $prefs'"
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
for n in list(root):
    if n.get('name') in ('notification_preview','privacy_mode','notifications_enabled'):root.remove(n)
ET.SubElement(root,'boolean',name='notifications_enabled',value='true')
ET.SubElement(root,'boolean',name='privacy_mode',value='true')
print(ET.tostring(root,encoding='unicode'))
PY
create_chat() {
    db "INSERT INTO conversations(address,name,snippet,timestamp) VALUES('$1','$marker','$marker',9999999900000); SELECT last_insert_rowid();"
}
id=$(create_chat "$num"); otherid=$(create_chat "$other")
db "INSERT INTO conversation_recipients VALUES($id,'$num'),($otherid,'$other');"
details() {
    adb_ shell am force-stop "$PKG"
    adb_ shell am start -n "$ACT" --es open_conversation_address "$num" >/dev/null
    wait_for_text 'More options' && tap_text 'More options' && wait_for_text 'Details' && tap_text 'Details' || fail 'cannot open chat details'
    wait_for_text 'Notifications' || fail 'details not visible'
}
verify_channels() {
    local custom="$1" runner="$PKG.test/.ChatChannelProbe"
    if ! adb_ shell pm list instrumentation | grep -F "$runner" >/dev/null; then
        (cd "$PROJECT_DIR" && ./gradlew :app:assembleDebugAndroidTest)
        adb_ install -r "$PROJECT_DIR/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
    fi
    adb_ shell am instrument -w -e chat "$id" -e other "$otherid" -e custom "$custom" -e configure "$configure" -e quiet "$quiet" "$runner" > "$TMP/probe"
    grep -F 'result=PASS' "$TMP/probe" >/dev/null || { cat "$TMP/probe"; fail 'notification routing or privacy assertion failed'; }
}
quiet=false
configure=false
if [[ "$mode" == instrumentation ]]; then
    configure=true
    verify_channels true
    verify_channels false
    echo '[PASS] The app opened the chat channel settings, posted hidden previews on separate channels, honored mute, and reset to app defaults'
    exit 0
fi
details
wait_for_text 'Sound and vibration' 2 && tap_text 'Sound and vibration' || fail 'missing per-chat sound control'
wait_for_text "Conversation $id" 5 || fail 'Android did not open settings for this chat'
quiet=false
if wait_for_text 'text="Silent"' 1; then
    tap_text Silent || fail 'cannot select a silent channel'
    quiet=true
fi
adb_ shell input keyevent BACK
wait_for_text 'Use app notification defaults' || fail 'channel choice was not retained'
adb_ shell input keyevent KEYCODE_HOME
verify_channels true
echo '[PASS] Android posted hidden previews on independent channels, preserved the chosen channel settings, and suppressed the muted chat'
details
tap_text 'Use app notification defaults' || fail 'reset unavailable'
adb_ shell input keyevent KEYCODE_HOME
verify_channels false
echo '[PASS] Reset routes future notifications back to the app channel'
