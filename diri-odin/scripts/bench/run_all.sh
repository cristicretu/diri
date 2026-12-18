#!/bin/bash
# Runs every Odin bench in docs/bench.md. Headless: no window, never the user's state or daemon.
# usage: scripts/bench/run_all.sh <work dir> [vt payload dir] [--include-real-claude] [--skip-real-firstword]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ODIN_DIR=$(dirname "$(dirname "$HERE")")
W=$1; shift
VT=""
INCLUDE_REAL_CLAUDE=0
SKIP_REAL_FW=0
for arg in "$@"; do
  case "$arg" in
    --include-real-claude) INCLUDE_REAL_CLAUDE=1 ;;
    --skip-real-firstword) SKIP_REAL_FW=1 ;;
    *) [[ -z $VT ]] && VT="$arg" ;;
  esac
done
mkdir -p "$W/home" "$W/tmp" "$W/arena"
B="$W/diri-odin-bench"
(cd "$ODIN_DIR" && ./build.sh >/dev/null && odin build src -o:speed -minimum-os-version:14.0 -out:"$B" \
  -extra-linker-flags:"-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3" 2>&1 | grep -v "duplicate lib" || true)
python3 "$HERE/make_states.py" "$W/states" "$W/arena"
ST=$W/states
run() { HOME="$W/home" TMPDIR="$W/tmp" "$B" --bench "$@"; }
python3 "$HERE/startup.py" "$B" "$ST/seeded.json" "$W/home" 10
run idle --state "$ST/seeded.json"
run newthread --state "$ST/seeded.json"
run long --state "$ST/long.json"
run typing --state "$ST/streams.json"
run memory --state "$ST/seeded.json"
run memory --state "$ST/scale20.json"
"$HERE/firstword.sh" "$B" "$W/fw-fake" fake
if [[ $SKIP_REAL_FW -eq 0 ]]; then
  "$HERE/firstword.sh" "$B" "$W/fw-real" real 2>/dev/null || true
fi
[[ -n $VT ]] && run vt --dir "$VT"
if [[ $INCLUDE_REAL_CLAUDE -eq 1 ]]; then
  # Opt-in read-only scan of ~/.claude to size usage scan on real transcripts:
  "$B" --bench memattr --state "$ST/seeded.json"
else
  HOME="$W/home" TMPDIR="$W/tmp" "$B" --bench memattr --state "$ST/seeded.json"
fi
