#!/bin/bash
# lcd-hmi — verified in AppPlayer. Prerequisites: tools/appplayer.py header.
set -euo pipefail
cd "$(dirname "$0")"
echo "   [build] panel_firmware (C)"
( cd panel_firmware && cc -O2 -o panel_firmware panel_firmware.c -lm )
echo "   [analyze] bridge_server"
( cd bridge_server && dart pub get >/dev/null && dart analyze | tail -1 )
echo "   [player] open in AppPlayer, drive it, capture"
rm -f captures/*.png
python3 verify.py
COUNT=$(ls captures/*.png | wc -l | tr -d ' ')
[ "$COUNT" -eq 3 ] || { echo "   expected 3 captures, got $COUNT"; exit 1; }
