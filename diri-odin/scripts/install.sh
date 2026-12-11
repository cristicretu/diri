#!/usr/bin/env bash
# Builds Diri Odin and installs it without stopping running agents.
#
# The daemon switches to the new build in place first (--daemon-upgrade: same process, same agents,
# same connections). Only then does the app quit, the bundle swap, and the app reopen. A daemon from
# before handoff can't hand its agents over: the script then changes nothing and exits 2.
#
# Env (testing): DIRI_INSTALL_DEST (default /Applications/Diri Odin.app), DIRI_INSTALL_NO_GUI=1
# (don't quit/open the app), DIRI_DAEMON_ARGS (e.g. "--sock <path> --state <path>"),
# DIRI_INSTALL_BUNDLE (the .app to install; default build/Diri Odin.app).
set -euo pipefail
cd "$(dirname "$0")/.."

dest="${DIRI_INSTALL_DEST:-/Applications/Diri Odin.app}"
no_gui="${DIRI_INSTALL_NO_GUI:-}"
read -r -a daemon_args <<< "${DIRI_DAEMON_ARGS:-}"

if [[ -z "${DIRI_INSTALL_SKIP_BUILD:-}" ]]; then
    ./build.sh --release
fi

# 1. Stage the new bundle next to the old one. Nothing running is touched yet.
staging="${dest%.app}.installing.app"
old="${dest%.app}.replaced.app"
rm -rf "${staging}" "${old}"
ditto "${DIRI_INSTALL_BUNDLE:-build/Diri Odin.app}" "${staging}"

# 2. Switch the daemon to the new build first, while the app keeps running. If it can't hand its
#    agents over (a daemon from before handoff, with agents running), stop here: the app, the
#    installed bundle and the daemon stay exactly as they were.
status=0
"${staging}/Contents/MacOS/diri-odin" --daemon-upgrade "${daemon_args[@]+"${daemon_args[@]}"}" || status=$?
if [[ "${status}" -ne 0 ]]; then
    rm -rf "${staging}"
    if [[ "${status}" -eq 2 ]]; then
        echo "Nothing was installed. When they finish, run: DIRI_INSTALL_SKIP_BUILD=1 $0"
        echo "or switch the daemon then with: \"${dest}/Contents/MacOS/diri-odin\" --daemon-upgrade --wait"
    else
        echo "Nothing was installed; the daemon was left as it was."
    fi
    exit "${status}"
fi

# 3. Quit the app, then swap bundles with two renames (never a moment without an app at the path:
#    macOS ends the app's background processes if the bundle is missing when it checks).
if [[ -z "${no_gui}" ]]; then
    osascript -e 'tell application "Diri Odin" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do
        pgrep -fx "${dest}/Contents/MacOS/diri-odin" >/dev/null || break
        sleep 0.1
    done
fi
if [[ -e "${dest}" ]]; then
    mv "${dest}" "${old}" && mv "${staging}" "${dest}"
else
    mv "${staging}" "${dest}"
fi
rm -rf "${old}"

# 4. The daemon runs the staged binary, which now lives at the installed path. Re-exec it from
#    there (same build, agents kept) so a later app install at this path upgrades it on connect.
"${dest}/Contents/MacOS/diri-odin" --daemon-upgrade --force "${daemon_args[@]+"${daemon_args[@]}"}" >/dev/null || \
    echo "The daemon runs the new build; it will move to the installed path on the next upgrade."

# 5. Keep the installed unpacked browser extension in sync when browser setup has already run.
if [[ "${dest}" == "/Applications/Diri Odin.app" && -d "${HOME}/Library/Application Support/Diri Odin/browser-extension" && -d "${dest}/Contents/Resources/cua/browser-extension" ]]; then
    ditto "${dest}/Contents/Resources/cua/browser-extension" "${HOME}/Library/Application Support/Diri Odin/browser-extension"
fi

if [[ -z "${no_gui}" ]]; then
    open "${dest}"
fi
echo "Installed ${dest}"
