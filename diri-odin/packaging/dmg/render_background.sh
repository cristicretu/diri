#!/usr/bin/env bash
# Renders background.html into background.png (640x400) and background@2x.png (1280x800) with
# headless Chrome. Run it after editing background.html and commit both PNGs; packaging only
# reads the PNGs, so releases don't need Chrome.
set -euo pipefail
cd "$(dirname "$0")"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
"${CHROME}" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=2 \
    --window-size=640,400 --screenshot="${PWD}/background@2x.png" "file://${PWD}/background.html" 2>/dev/null
sips -z 400 640 background@2x.png --out background.png >/dev/null
sips -s dpiWidth 144 -s dpiHeight 144 background@2x.png >/dev/null
