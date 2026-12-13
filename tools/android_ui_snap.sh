#!/usr/bin/env bash
# Capture the three visible LinkUp tabs from an unlocked Android test device.
set -euo pipefail

watch=false
case "${1:-}" in
    '') ;;
    --watch) watch=true ;;
    *) echo "Usage: $0 [--watch]" >&2; exit 2 ;;
esac

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
output=${LINKUP_SCREENSHOT_DIR:-"$repo/docs/ui-ref/android"}
mkdir -p -- "$output"
adb get-state >/dev/null

capture() {
    local tab tab_lower timestamp point temporary
    adb shell am start -W -n org.linkup.app/.MainActivity >/dev/null || return 1
    timestamp=$(date -u +%Y%m%dT%H%M%SZ)
    for tab in Radar Messages Stages; do
        tab_lower=$(printf '%s' "$tab" | tr '[:upper:]' '[:lower:]')
        adb shell uiautomator dump /data/local/tmp/linkup-ui-snap.xml >/dev/null || return 1
        point=$(adb exec-out cat /data/local/tmp/linkup-ui-snap.xml |
            python3 -c '
import re
import sys
import xml.etree.ElementTree as ET

tab = sys.argv[1]
for node in ET.parse(sys.stdin).iter("node"):
    if node.get("package") != "org.linkup.app" or node.get("clickable") != "true":
        continue
    if tab.casefold() not in {node.get("text", "").casefold(), node.get("content-desc", "").casefold()}:
        continue
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
    if x2 > x1 and y2 > y1:
        print((x1 + x2) // 2, (y1 + y2) // 2)
        break
else:
    sys.exit(f"LinkUp tab not visible: {tab}. Check that the device is unlocked and the parity build is installed.")
' "$tab") || return 1
        read -r x y <<< "$point"
        adb shell input tap "$x" "$y" || return 1
        sleep 1
        temporary=$(mktemp "$output/.snapshot.XXXXXX")
        if adb exec-out screencap -p > "$temporary" && [[ -s "$temporary" ]]; then
            mv -- "$temporary" "$output/${tab_lower}_$timestamp.png"
            printf '%s\n' "$output/${tab_lower}_$timestamp.png"
        else
            rm -f -- "$temporary"
            return 1
        fi
    done
}

if "$watch"; then
    while true; do
        capture || echo "Snapshot run incomplete; retrying in five minutes." >&2
        sleep 300
    done
else
    capture
fi
