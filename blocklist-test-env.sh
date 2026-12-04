#!/usr/bin/env bash
screen_size=$(adb_ shell wm size | tail -1 | tr -d '\r' | sed 's/.*: //')
sw=$((${screen_size%x*} / 2))
sh=${screen_size#*x}
tap_visible() {
    local xy
    xy=$(python3 - "$TMP/ui.xml" "$1" <<'PYTAP'
import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
parents = {child: parent for parent in root.iter() for child in parent}
target = sys.argv[2].casefold()
for node in reversed(list(root.iter("node"))):
    if target not in [(node.get(k) or "").casefold() for k in ("text","content-desc")]:
        continue
    label = node
    while node.get("clickable") != "true" and node in parents:
        node = parents[node]
    if node.get("clickable") != "true":
        node = label
    if node.get("enabled") == "true":
        x, y, r, b = map(int, re.findall(r'\d+', node.get("bounds")))
        if r > x and b > y:
            print((x+r)//2, (y+b)//2)
            sys.exit(0)
sys.exit(1)
PYTAP
) || return 1
    adb_ shell input tap $xy
    echo "[tap] $1"
}
scroll_to() {
    for _ in {1..12}; do
        if ! dump_ui; then continue; fi
        if grep -F 'text="Wait"' "$TMP/ui.xml" >/dev/null && grep -i 'responding' "$TMP/ui.xml" >/dev/null; then
            tap_visible Wait || true
            continue
        fi
        grep -F "text=\"$1\"" "$TMP/ui.xml" >/dev/null && return 0
        adb_ shell input swipe "$sw" "$((sh*4/5))" "$sw" "$((sh/4))" 450
    done
    return 1
}
picker_folder() {
    wait_for_text 'Show roots' 6 || fail 'document picker unavailable'
    if grep -F "text=\"$marker\"" "$TMP/ui.xml" >/dev/null && grep -F 'text="in.txt"' "$TMP/ui.xml" >/dev/null; then return; fi
    tap_visible 'Show roots' && wait_for_text Downloads 4 && tap_visible Downloads || fail 'Downloads root unavailable'
    scroll_to "$marker" && tap_visible "$marker" || fail 'fixture folder unavailable'
}
