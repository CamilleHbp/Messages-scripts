#!/usr/bin/env bash
set -euo pipefail
export ADB=${ADB:-$(command -v adb)}
source "$(dirname "$0")/env.sh"
[[ $ANDROID_SERIAL == emulator-5554 && $(adb_ shell getprop ro.kernel.qemu) == 1 ]]
db() { adb_ shell "run-as $PKG sqlite3 databases/messages.db"; }
dump() { adb_ shell 'uiautomator dump /sdcard/inbox.xml >/dev/null && cat /sdcard/inbox.xml'; }
num="+1555$(printf '%07d' "$((RANDOM*100))")"
stop() { adb_ shell am force-stop "$PKG"; }
cleanup() {
 stop
 echo "DELETE FROM messages WHERE conversation_id IN (SELECT id FROM conversations WHERE address LIKE '$num%'); DELETE FROM conversations WHERE address LIKE '$num%';" | db
}
[[ $(echo "SELECT count(*) FROM conversations WHERE address LIKE '$num%';" | db) == 0 ]]
trap cleanup EXIT
stop
python3 - "$num" <<'PY' | db
import sys,time
now=int(time.time()*1000)
names="Maya Theo Nina Ben Iris Lucas Zoe Max Elena Felix Anna Sam Lea Jonas Rosa Louis Ava Oliver Sofia Leo Emma".split()
lines="Meet at the station?|Coffee after work?|Just got home|Sounds good to me|See you on Sunday|Thanks for the photos|I have the tickets|Lunch tomorrow?|The train is on time|Can you call later?|On my way|That was fun|Saturday works|See you there|I found the book|Did you get my note?|Great idea|All sorted|Dinner at seven?|Thanks again|See you soon".split("|")
for i,(name,line) in enumerate(zip(names,lines)):
 a=sys.argv[1]+str(i)
 t=now-i*600000
 print(f"INSERT INTO conversations(address,name,snippet,timestamp,unread_count) VALUES('{a}','{name}','{line}',{t},{[3,2,1,1,1,1][i] if i<6 else 0});")
 history=(lines[3:16]+["Which entrance?","By the clock","Perfect, see you at six"] if not i else [line])
 for j,msg in enumerate(history):
  print(f"INSERT INTO messages(conversation_id,body,timestamp,is_me,status,address) SELECT id,'{msg}',{t-(len(history)-1-j)*90000},{j%2},'received','{a}' FROM conversations WHERE address='{a}';")
PY
adb_ shell am start -n "$ACT" --es open_conversation_address "${num}0"
sleep 7
[[ $(dump) == *'Perfect, see you at six'* ]] || { echo '[FAIL] chat not ready'; exit 1; }
adb_ shell input tap 420 2240
sleep 2
[[ $(adb_ shell dumpsys input_method) == *mInputShown=true* ]] || { echo '[FAIL] keyboard closed'; exit 1; }
xml=$(dump)
[[ $xml == *'Perfect, see you at six'* ]] || { echo '[FAIL] latest message hidden'; exit 1; }
adb_ shell input keyevent BACK
sleep 1
adb_ shell input keyevent BACK
sleep 2
adb_ shell input swipe 500 1800 500 420 520
sleep 2
xml=$(dump)
[[ $xml == *'Jump to newest'* ]] || { echo '[FAIL] missing inbox shortcut'; exit 1; }
read -r x y < <(python3 - "$xml" <<'PY'
import re,sys,xml.etree.ElementTree as ET
button=next(n for n in ET.fromstring(sys.argv[1]).iter() if n.get('content-desc','').startswith('Jump to newest'))
assert re.search(r'[1-6] unread',button.get('content-desc'))
x,y,r,b=map(int,re.findall(r'\d+',button.get('bounds')))
assert x > 800 and y > 320, "expected floating shortcut below toolbar on right"
print((x+r)//2,(y+b)//2)
PY
)
adb_ shell input tap "$x" "$y"
sleep 2
xml=$(dump)
[[ $xml == *'Meet at the station?'* && $xml != *'Jump to newest'* && $xml == *'2 unread'* ]] || { echo '[FAIL] return to inbox top'; exit 1; }
echo '[PASS] keyboard, unread shortcut and return to top'
