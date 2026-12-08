#!/usr/bin/env bash
# Builds Diri Odin and installs it without stopping running agents.
#
# The app quits and reopens (agents keep running in the daemon). The daemon then switches to the
# new build in place (--daemon-upgrade): same process, same agents, same connections.
# A daemon from before this existed can't hand its agents over; it keeps running and the script
# says how to switch once they finish.
#
# Env (testing): DIRI_INSTALL_DEST (default /Applications/Diri Odin.app), DIRI_INSTALL_NO_GUI=1
# (don't quit/open the app), DIRI_DAEMON_ARGS (e.g. "--sock <path> --state <path>").
set -euo pipefail
cd "$(dirname "$0")/.."

dest="${DIRI_INSTALL_DEST:-/Applications/Diri Odin.app}"
no_gui="${DIRI_INSTALL_NO_GUI:-}"
read -r -a daemon_args <<< "${DIRI_DAEMON_ARGS:-}"

if [[ -z "${DIRI_INSTALL_SKIP_BUILD:-}" ]]; then
    ./build.sh --release
fi

if [[ -z "${no_gui}" ]]; then
    osascript -e 'tell application "Diri Odin" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do
        pgrep -fx "${dest}/Contents/MacOS/diri-odin" >/dev/null || break
        sleep 0.1
    done
fi

# Swap the bundle in one rename so nothing ever runs a half-copied app.
staging="${dest%.app}.installing.app"
rm -rf "${staging}"
ditto "build/Diri Odin.app" "${staging}"
rm -rf "${dest}"
mv "${staging}" "${dest}"

status=0
"${dest}/Contents/MacOS/diri-odin" --daemon-upgrade "${daemon_args[@]+"${daemon_args[@]}"}" || status=$?
if [[ "${status}" -eq 2 ]]; then
    echo "When they finish, run: \"${dest}/Contents/MacOS/diri-odin\" --daemon-upgrade --wait"
elif [[ "${status}" -ne 0 ]]; then
    echo "The daemon was left as it was."
fi

if [[ -z "${no_gui}" ]]; then
    open "${dest}"
fi
echo "Installed ${dest}"
