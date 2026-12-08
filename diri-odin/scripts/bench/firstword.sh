#!/bin/bash
# ADEMark A4 (first word) against a private Odin daemon. Never touches ~/.diri-odin or the
# running daemon: own HOME, own socket, own state copy.
#   fake: `claude` is scripts/bench/fakebin/claude (answers at once): the app + daemon path alone.
#   real: the real Claude CLI, pointed at replay_api.py on localhost with a dummy API key: adds the
#         per-turn CLI start that Odin pays on every message. No model, no tokens.
# usage: firstword.sh <diri-odin binary> <work dir> fake|real
set -euo pipefail
B=$1; D=$2; MODE=$3
HERE=$(cd "$(dirname "$0")" && pwd)
rm -rf "$D"; mkdir -p "$D/home" "$D/bin" "$D/arena"
python3 "$HERE/make_states.py" "$D/states" "$D/arena" >/dev/null
cp "$D/states/seeded.json" "$D/state.json"
SOCK="$D/d.sock"
ENVV=(HOME="$D/home" CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1)
if [[ $MODE == fake ]]; then
  PATHV="$HERE/fakebin:/usr/bin:/bin"
else
  ln -s "$(command -v claude)" "$D/bin/claude"
  PATHV="$D/bin:/usr/bin:/bin:$(dirname "$(readlink -f "$(command -v claude)")")"
  PORT=$((20000 + RANDOM % 20000))
  python3 "$HERE/replay_api.py" $PORT "$D/replay.log" & RPID=$!
  ENVV+=(ANTHROPIC_API_KEY=sk-bench-dummy ANTHROPIC_BASE_URL=http://127.0.0.1:$PORT)
  sleep 0.5
fi
env -i "${ENVV[@]}" PATH="$PATHV" "$B" --daemon --sock "$SOCK" --state "$D/state.json" >"$D/daemon.out" 2>&1 & DPID=$!
for _ in $(seq 100); do [[ -S $SOCK ]] && break; sleep 0.05; done
env -i "${ENVV[@]}" PATH="$PATHV" "$B" --bench firstword --sock "$SOCK" --state "$D/state.json" || true
env -i "${ENVV[@]}" PATH="$PATHV" "$B" --daemon-stop --sock "$SOCK" >/dev/null 2>&1 || true
sleep 0.2; kill $DPID 2>/dev/null || true
[[ -n ${RPID:-} ]] && kill $RPID 2>/dev/null || true
[[ -f $D/replay.log ]] && echo "replay requests: $(wc -l < "$D/replay.log")"
exit 0
