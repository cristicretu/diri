#!/usr/bin/env bash
# Turns a Diri Odin crash or hang report into functions and lines.
#
# usage: scripts/symbolicate.sh <report>      "-" reads standard input
#   a file from ~/.diri-odin/crashes (.crash, .sent, .kept), or
#   the JSON diri-debug prints (`diri-debug timeline <who> --kind crash.report --all --json`), or
#   a batch as the Worker stored it (NDJSON).
# Symbols come from build/symbols, $DIRI_SYMBOLS_DIR or ~/Library/Developer/diri-symbols
# (scripts/dsym.sh; scripts/linux_symbols.sh), found by the build's UUID. A released Linux build's are in
# its run of odin-release.yml (odin-symbols-linux-<arch>), for 90 days. Install llvm on Linux: its
# symbolizer also names the calls the compiler inlined.
set -euo pipefail
[[ $# -eq 1 ]] || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
exec /usr/bin/env python3 -I "$(cd "$(dirname "$0")" && pwd)/symbolicate.py" "$1"
