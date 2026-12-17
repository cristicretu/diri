#!/bin/bash
# Runs every Odin bench in docs/bench.md. Headless: no window, never the user's state or daemon.
# usage: scripts/bench/run_all.sh <work dir> [vt payload dir]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ODIN_DIR=$(dirname "$(dirname "$HERE")")
W=$1; VT=${2:-}
mkdir -p "$W/home" "$W/arena"
B="$W/diri-odin-bench"
(cd "$ODIN_DIR" && ./build.sh >/dev/null && odin build src -o:speed -minimum-os-version:14.0 -out:"$B" \
  -extra-linker-flags:"-framework Cocoa -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework WebKit -framework Speech -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework ImageIO -lsqlite3" 2>&1 | grep -v "duplicate lib" || true)
python3 "$HERE/make_states.py" "$W/states" "$W/arena"
ST=$W/states
run() { HOME="$W/home" "$B" --bench "$@"; }
python3 "$HERE/startup.py" "$B" "$ST/seeded.json" "$W/home" 10
run idle --state "$ST/seeded.json"
run newthread --state "$ST/seeded.json"
run long --state "$ST/long.json"
run typing --state "$ST/streams.json"
run memory --state "$ST/seeded.json"
run memory --state "$ST/scale20.json"
"$HERE/firstword.sh" "$B" "$W/fw-fake" fake
"$HERE/firstword.sh" "$B" "$W/fw-real" real 2>/dev/null
[[ -n $VT ]] && run vt --dir "$VT"
# Reads the real ~/.claude (read-only) to size the usage scan:
"$B" --bench memattr --state "$ST/seeded.json"
