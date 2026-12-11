#!/usr/bin/env bash
# "Diri Update Dev.app" end to end, with no visible window: a pretend update, Restart, the app
# quits and reopens, and the same agent process is still working. The app runs in a sandbox that
# refuses the person's real Diri, Claude and Codex folders and reports every attempt to reach them.
set -uo pipefail
cd "$(dirname "$0")/.."
exe="${PWD}/build/updatedev/Diri Update Dev.app/Contents/MacOS/diri-odin"
real="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')"
home="$(mktemp -d /private/tmp/diri-upd-e2e.XXXX)"
export DIRI_OFFSCREEN=1 DIRI_UPDATE_DEV_HOME="${home}"
began="$(date '+%Y-%m-%d %H:%M:%S')"
bad=0
check() { if [[ "$2" == "$3" ]]; then echo "ok    $1"; else echo "FAIL  $1: got '$2', want '$3'"; bad=1; fi; }
app_pid() { pgrep -fx "${exe}" | head -1; }
agent_pid() { pgrep -f "${home}/.local/bin/claude.*--include-partial-messages" | head -1; }
daemon_pid() { lsof -t "${home}/.diri-odin/daemon.sock" 2>/dev/null | while read -r p; do ps -o args= -p "$p" | grep -q -- --daemon && echo "$p"; done | head -1; }
wait_for() { for _ in $(seq 1 150); do eval "$1" && return 0; sleep 0.1; done; return 1; }

if [[ -n "$(app_pid)" ]]; then echo "Diri Update Dev is open: quit it first"; exit 2; fi
cat > "${home}/deny.sb" <<SB
(version 1)
(allow default)
(deny file-read* file-write* network-outbound (with send-signal SIGKILL)
  (subpath "${real}/.diri-odin") (subpath "${real}/.diri") (subpath "${real}/.claude") (subpath "${real}/.codex")
  (subpath "${real}/Library/Application Support/Dirijor") (subpath "${real}/Applications") (literal "${real}/.claude.json"))
SB
/usr/bin/sandbox-exec -f "${home}/deny.sb" /bin/cat "${real}/.claude.json" >/dev/null 2>&1 && { echo "FAIL  the sandbox doesn't hold"; exit 1; }
/usr/bin/sandbox-exec -f "${home}/deny.sb" "${exe}" >"${home}/app.log" 2>&1 &

wait_for '[[ -n "$(agent_pid)" ]]'; agent="$(agent_pid)"; first="$(app_pid)"; daemon="$(daemon_pid)"
echo "app ${first}, daemon ${daemon}, agent ${agent}"
check "the made-up agent works" "$([[ -n "${agent}" ]] && echo yes)" yes
touch "${home}/click-restart"
# Only a frame looks for the click: the pretend update at 2 s, then whatever the agent prints.
wait_for '[[ -n "$(app_pid)" && "$(app_pid)" != "${first}" ]]'
second="$(app_pid)"
check "Restart quits and reopens the app" "$([[ -n "${second}" && "${second}" != "${first}" ]] && echo yes)" yes
sleep 4
check "the same agent is still working" "$(agent_pid)" "${agent}"
check "the same daemon" "$(daemon_pid)" "${daemon}"
check "the reopened app stays up, unrefused" "$(app_pid)" "${second}"
check "the reopened app knew it was a restart" "$(grep -c restarting "${home}/.diri-odin/update.json")" 0
check "no launchd job" "$(launchctl list | grep -c updatedev)" 0
names="$(lsof -p "${second},${daemon},${agent}" 2>/dev/null | grep -E "${real}/(\.diri-odin|\.diri|\.claude|\.codex|Applications|Library/Application Support/Dirijor)" || true)"
check "no file of the real home is open" "${names}" ""

kill "${second}" 2>/dev/null; "${exe}" --daemon-stop --force >/dev/null 2>&1; sleep 0.5
sleep 1
check "nothing is left running" "$(pgrep -f "${home}" | wc -l | tr -d " ")" 0
denied="$(log show --style compact --start "${began}" --predicate 'sender == "Sandbox" AND eventMessage CONTAINS "deny" AND eventMessage CONTAINS "diri-odin("' 2>/dev/null | grep "${real}/" | grep -v "Sandbox: cat" || true)"
check "it never tried to" "${denied}" ""
if [[ ${bad} == 0 ]]; then rm -rf "${home}"; echo "all good"; else echo "left in ${home}"; fi
exit ${bad}
