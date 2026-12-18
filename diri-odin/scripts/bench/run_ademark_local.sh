#!/usr/bin/env bash
# Runs the P0 ADEMark v2 local verification suite against an isolated scratch work directory.
# Headless by default (never opens a window, never reads ~/.diri-odin or ~/.claude).
# Pass --windowed ONLY when running interactively on screen to also build and run Diri Bench.app.
#
# usage:
#   scripts/bench/run_ademark_local.sh <work dir> [--windowed] [--skip-tokens] [--skip-faults]
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <work dir> [--windowed] [--skip-tokens] [--skip-faults]" >&2
    exit 2
fi

HERE=$(cd "$(dirname "$0")" && pwd)
ODIN_DIR=$(dirname "$(dirname "$HERE")")
WORK="$1"; shift
WINDOWED=0
SKIP_TOKENS=0
SKIP_FAULTS=0

for arg in "$@"; do
    case "$arg" in
        --windowed)    WINDOWED=1 ;;
        --skip-tokens) SKIP_TOKENS=1 ;;
        --skip-faults) SKIP_FAULTS=1 ;;
        *) echo "Unknown flag: $arg" >&2; exit 2 ;;
    esac
done

mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
mkdir -p "$WORK/home" "$WORK/tmp" "$WORK/arena"

echo "==> 1/5 Headless performance & memory suite (startup, idle, newthread, long, typing, memory 5 vs 20, firstword)"
"$HERE/run_all.sh" "$WORK/headless" --skip-real-firstword
BIN="$WORK/headless/diri-odin-bench"

echo "==> 2/5 Install weight & binary size"
python3 "$HERE/weight.py" --work "$WORK/weight" --arena "$WORK/arena" --diri "$BIN"

echo "==> 3/5 Orchestration CLI smoke (--orchestrate --dry-run)"
HOME="$WORK/home" TMPDIR="$WORK/tmp" "$BIN" --orchestrate \
    --goal "ADEMark C1 smoke test" \
    --task "Worker slice A" \
    --task "Worker slice B" \
    --cwd "$WORK/arena" \
    --dry-run

if [[ $SKIP_TOKENS -eq 0 ]]; then
    echo "==> 4/5 Token count & MCP tool parity (requires local claude/codex CLI; fake API only)"
    if command -v claude >/dev/null 2>&1; then
        python3 "$HERE/tokens.py" --diri "$BIN" --work "$WORK/tokens" --arena "$WORK/arena" --what b1,b3
        python3 "$HERE/tools_check.py" --diri "$BIN" --work "$WORK/tools" --arena "$WORK/arena"
    else
        echo "  skipped: claude CLI not on PATH"
    fi
else
    echo "==> 4/5 Token count skipped (--skip-tokens)"
fi

if [[ $SKIP_FAULTS -eq 0 ]]; then
    echo "==> 5/5 Fault injection (SIGKILL crash & daemon kill recovery)"
    if command -v claude >/dev/null 2>&1; then
        python3 "$HERE/faults.py" --diri "$BIN" --work "$WORK/faults" --arena "$WORK/arena" --cases kill-agent,kill-daemon
    else
        echo "  skipped: claude CLI not on PATH"
    fi
else
    echo "==> 5/5 Fault injection skipped (--skip-faults)"
fi

if [[ $WINDOWED -eq 1 ]]; then
    echo "==> Real-window macOS harness (Diri Bench.app)"
    APP=$("$HERE/window_app.sh" "$WORK/app" "$ODIN_DIR")
    python3 "$HERE/window.py" \
        --app "$APP" \
        --work "$WORK/win" \
        --arena "$WORK/arena" \
        --cases start,relaunch,rest,covered,new,long,firstword,type,stream,chatlock,perthread \
        --json "$WORK/window-summary.json"
else
    echo ""
    echo "Headless P0 suite finished. To run the real macOS window harness on screen later:"
    echo "  APP=\$($HERE/window_app.sh \"$WORK/app\" \"$ODIN_DIR\")"
    echo "  python3 $HERE/window.py --app \"\$APP\" --work \"$WORK/win\" --arena \"$WORK/arena\" \\"
    echo "    --cases start,relaunch,rest,covered,new,long,firstword,type,stream,chatlock,perthread \\"
    echo "    --json \"$WORK/window-summary.json\""
fi
