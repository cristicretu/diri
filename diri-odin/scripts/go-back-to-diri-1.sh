#!/bin/sh
# Goes back from Diri 2 to Diri 1.0, with your sessions. If Diri won't open, run this in Terminal:
#
#   sh /Applications/diri.app/Contents/Resources/go-back-to-diri-1.sh
#
# It needs no password, and it is safe to run again if it was interrupted. Agents that Diri 2
# started are stopped and can be resumed in Diri 1.0. Agents still running since Diri 1.0 are left
# alone.
#
# options: --app <path>    the installed app (default: the one this file is in, then /Applications)
#          --for <pid>     started by Settings: waits for that process to leave, and asks nothing
#
# What it does (docs/cutover.md, "Going back"): makes sure there is a Diri 1.0 to go back to, stops
# Diri 2, has it write down its sessions, then swaps the two apps by renaming. Nothing of either
# app's data is deleted.
#
# For tests only: GO_BACK_FEED (another list of releases), GO_BACK_NO_OPEN=1 (open nothing, leave
# launchd alone), GO_BACK_NO_GATEKEEPER=1 (a build that isn't notarized), GO_BACK_STOP_AT=<step>
# (dies there, as if interrupted).
set -u

ID=com.dirijor.diri
TEAM=A56RVNJ69X
FEED="${GO_BACK_FEED:-https://github.com/cristicretu/diri/releases/latest/download/appcast.json}"
SECURE="--proto =https"
[ -n "${GO_BACK_FEED:-}" ] && SECURE=""
DATA="${HOME}/.diri-odin"
WORK="${DATA}/go-back"

app=""
for_pid=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app) app="${2:?}"; shift 2 ;;
        --for) for_pid="${2:?}"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -z "${app}" ]; then
    case "$0" in
        */Contents/Resources/*) app="$(cd "$(dirname "$0")/../.." && pwd -P)" ;;
    esac
    case "${app}" in
        *.app) ;;
        *) app=/Applications/diri.app
           [ -e "${app}" ] || [ -e "${app}.diri-previous" ] || app="${HOME}/Applications/diri.app" ;;
    esac
fi
prev="${app}.diri-previous" # Diri 1.0, where its updater left it
next="${app}.diri-one"      # Diri 1.0, downloaded
aside="${app}.diri-two"     # Diri 2, while the two change places

umask 077
mkdir -p "${WORK}" || { echo "Couldn't write to ${DATA}." >&2; exit 1; }

# The app bundle is renamed below, and a shell reads its script as it goes: run from a copy.
if [ "${GO_BACK_COPY:-}" != 1 ]; then
    cp "$0" "${WORK}/run.sh.new" && mv -f "${WORK}/run.sh.new" "${WORK}/run.sh" || { echo "Couldn't write to ${DATA}." >&2; exit 1; }
    GO_BACK_COPY=1
    export GO_BACK_COPY
    if [ -n "${for_pid}" ]; then exec /bin/sh "${WORK}/run.sh" --app "${app}" --for "${for_pid}"; fi
    exec /bin/sh "${WORK}/run.sh" --app "${app}"
fi

# Settings reads this file: "ready" means quit now.
state() { printf '%s\n' "$1" >"${WORK}/status.new" && mv -f "${WORK}/status.new" "${WORK}/status"; }
reopen() { [ -n "${GO_BACK_NO_OPEN:-}" ] || /usr/bin/open "${app}"; }
fail() { # code, words
    state "failed $1"
    echo "$2" >&2
    [ "$1" = late ] && [ -n "${for_pid}" ] && reopen
    exit 1
}
at() { [ "${GO_BACK_STOP_AT:-}" != "$1" ] || kill -9 $$; }
key() { /usr/bin/plutil -extract "$2" raw -o - "$1/Contents/Info.plist" 2>/dev/null; }
is_one() { [ "$(key "$1" CFBundleIdentifier)" = "${ID}" ] && [ "$(key "$1" CFBundleExecutable)" = diri ]; }
is_two() { [ "$(key "$1" CFBundleExecutable)" = diri-odin ]; }
genuine() {
    /usr/bin/codesign --verify --deep --strict \
        -R="identifier \"${ID}\" and anchor apple generic and certificate leaf[subject.OU] = ${TEAM}" "$1" 2>/dev/null
}

# One at a time. A lock left by a run that died is taken over.
# This person's processes with exactly this command line.
running() { /usr/bin/pgrep -a -x -f -U "$(id -u)" "$(printf '%s' "$1" | sed 's/[][\\.*^$(){}?+|]/\\&/g')"; }
if ! mkdir "${WORK}/lock" 2>/dev/null; then
    other="$(cat "${WORK}/lock/pid" 2>/dev/null)"
    if [ -n "${other}" ] && kill -0 "${other}" 2>/dev/null && /usr/bin/pgrep -a -f 'run\.sh' | grep -qx "${other}"; then
        echo "Already going back." >&2
        exit 1
    fi
    mkdir -p "${WORK}/lock"
fi
echo $$ >"${WORK}/lock/pid"
trap 'rm -rf "${WORK}/lock"' EXIT
trap 'exit 1' HUP INT TERM
state working

# ── An interrupted run: finish the renames first ─────────────────────────────
if [ ! -e "${app}" ]; then
    for one in "${next}" "${prev}"; do
        if is_one "${one}" && genuine "${one}"; then mv "${one}" "${app}"; break; fi
    done
    [ -e "${app}" ] || { is_two "${aside}" && mv "${aside}" "${app}"; }
    [ -e "${app}" ] || { is_two "${prev}" && mv "${prev}" "${app}"; }
fi
[ -e "${app}" ] || fail none "There is no Diri at ${app}. Add --app and the path to it."

done_back=""
if is_one "${app}"; then
    done_back=1
elif ! is_two "${app}"; then
    fail none "${app} is not Diri."
fi

# ── A Diri 1.0 to go back to ─────────────────────────────────────────────────
one=""
if [ -z "${done_back}" ]; then
    if is_one "${prev}" && genuine "${prev}"; then
        one="${prev}"
    elif is_one "${next}" && genuine "${next}"; then
        one="${next}"
    else
        echo "Downloading Diri 1.0…"
        rm -rf "${next}" "${WORK}/get"
        mkdir -p "${WORK}/get"
        # shellcheck disable=SC2086
        /usr/bin/curl -fsSL ${SECURE} --connect-timeout 20 -o "${WORK}/get/feed.json" "${FEED}" || fail offline "Couldn't download Diri 1.0. Check the connection and try again."
        row() { /usr/bin/plutil -extract "releases.$1.$2" raw -o - "${WORK}/get/feed.json" 2>/dev/null; }
        n=0 best="" best_n=""
        while v="$(row "${n}" version)" && [ -n "${v}" ]; do
            case "${v}" in
                0.[0-9].* | 0.1[01].*) ;; # older than the first one that takes sessions back
                0.* | 1.*) if [ -z "${best}" ] || [ "$(printf '%s\n%s\n' "${best}" "${v}" | sort -V | tail -1)" = "${v}" ]; then best="${v}" best_n="${n}"; fi ;;
            esac
            n=$((n + 1))
        done
        [ -n "${best}" ] || fail offline "Couldn't find a Diri 1.0 to download."
        # shellcheck disable=SC2086
        /usr/bin/curl -fsSL ${SECURE} --connect-timeout 20 -o "${WORK}/get/one.zip" "$(row "${best_n}" url)" || fail offline "Couldn't download Diri 1.0. Check the connection and try again."
        [ "$(/usr/bin/shasum -a 256 "${WORK}/get/one.zip" | cut -d' ' -f1)" = "$(row "${best_n}" sha256)" ] || fail offline "The download of Diri 1.0 was damaged. Try again."
        /usr/bin/ditto -xk "${WORK}/get/one.zip" "${WORK}/get/app" || fail disk "Couldn't unpack Diri 1.0. Is the disk full?"
        is_one "${WORK}/get/app/diri.app" && genuine "${WORK}/get/app/diri.app" || fail offline "The download is not Diri 1.0."
        [ -n "${GO_BACK_NO_GATEKEEPER:-}" ] || /usr/sbin/spctl --assess --type execute "${WORK}/get/app/diri.app" 2>/dev/null || fail offline "macOS doesn't accept the download of Diri 1.0."
        # Beside the app, so the swap is a rename. A half copy never has a valid signature.
        /usr/bin/ditto "${WORK}/get/app/diri.app" "${next}" && genuine "${next}" || { rm -rf "${next}"; fail disk "Couldn't copy Diri 1.0 next to ${app}. Is the disk full?"; }
        rm -rf "${WORK}/get"
        one="${next}"
    fi
    # Only renames from here on, so check that this folder allows them.
    [ -w "$(dirname "${app}")" ] || fail disk "$(dirname "${app}") can't be changed from this account."
fi

# ── Stop Diri 2 ──────────────────────────────────────────────────────────────
# An update of Diri 2 that waits for the app to quit would put it back.
drop_update() {
    [ -z "${GO_BACK_NO_OPEN:-}" ] || return 0
    for job in updater progress; do /bin/launchctl bootout "gui/$(id -u)/${ID}-sparkle-${job}" 2>/dev/null; done
    return 0
}
# The windows of the app at ${app}: its executable without arguments.
windows() { running "${app}/Contents/MacOS/diri-odin"; }
gone() { # pid, tenths of a second
    i=0
    while kill -0 "$1" 2>/dev/null; do
        i=$((i + 1))
        [ "${i}" -le "$2" ] || return 1
        sleep 0.1
    done
}

if [ -z "${done_back}" ]; then
    drop_update
    at ready
    state ready
    if [ -n "${for_pid}" ]; then
        gone "${for_pid}" 1200 || fail open "Diri didn't quit."
        drop_update
    else
        for p in $(windows); do
            kill "${p}" 2>/dev/null
            gone "${p}" 100 || kill -9 "${p}" 2>/dev/null
        done
    fi
    at quit
fi

sock="${DATA}/daemon.sock"
bin=""
for a in "${app}" "${prev}" "${aside}" "$(dirname "${app}")/Diri Odin.app"; do is_two "${a}" && { bin="${a}/Contents/MacOS/diri-odin"; break; }; done

# Runs Diri 2 without a window, for at most $1 seconds: it may be what is broken.
two() {
    secs="$1"; shift
    [ -n "${bin}" ] || return 1
    "${bin}" "$@" >>"${WORK}/two.log" 2>&1 </dev/null &
    c=$!
    gone "${c}" $((secs * 10)) || { kill -9 "${c}" 2>/dev/null; wait "${c}" 2>/dev/null; return 1; }
    wait "${c}"
}
: >"${WORK}/two.log"
two 10 --daemon-stop --force
# Still there (it hangs, or the app is too broken to ask it): the one holding this very socket.
# -a matters: without it lsof lists every process with any socket, other people's daemons included.
if [ -S "${sock}" ]; then
    for p in $(/usr/sbin/lsof -t -a -U "${sock}" 2>/dev/null); do
        /usr/bin/pgrep -a -f 'diri-odin.* --daemon( |$)' | grep -qx "${p}" || continue
        kill "${p}" 2>/dev/null
        gone "${p}" 100 || kill -9 "${p}" 2>/dev/null
    done
fi
at stopped

# ── What Diri 1.0 will list ──────────────────────────────────────────────────
two 60 --hand-back
code=$?
if [ "${code}" -eq 2 ]; then
    fail late "Diri 2 is still open somewhere. Quit it and try again."
elif [ "${code}" -ne 0 ]; then
    # Diri 2 can't say. Give Diri 1.0 the list from the last time it could, under a new name so it
    # is read once more (the same sessions are never added twice), or an empty one: either makes
    # Diri 1.0 turn its schedules back on.
    echo "Diri 2 couldn't write down its sessions, so Diri 1.0 gets them as they were when it last closed."
    list="${DATA}/hand-back.json"
    new="$(/usr/bin/uuidgen | tr 'A-F' 'a-f')"
    if [ -s "${list}" ] && /usr/bin/plutil -convert json -o /dev/null "${list}" 2>/dev/null; then
        sed "1s/\"id\":\"[^\"]*\"/\"id\":\"${new}\"/" "${list}" >"${list}.new"
    else
        printf '{"version":1,"id":"%s","writtenAt":%s000,"sessions":[],"schedulesOff":[]}\n' "${new}" "$(date +%s)" >"${list}.new"
    fi && mv -f "${list}.new" "${list}" || fail late "Couldn't write to ${DATA}. Is the disk full?"
fi
at written

# ── The two change places, by renaming only ──────────────────────────────────
if [ -z "${done_back}" ]; then
    rm -rf "${aside}"
    mv "${app}" "${aside}" || fail late "Couldn't rename ${app}. If macOS asked or complained, allow Terminal in System Settings > Privacy & Security > App Management, then run this again."
    at middle
    if ! mv "${one}" "${app}"; then
        mv "${aside}" "${app}"
        fail late "Couldn't put Diri 1.0 in place. Nothing was changed."
    fi
fi
at swapped
# Diri 2 takes the place Diri 1.0 cleans up by itself once it has run.
if is_two "${aside}"; then
    rm -rf "${prev}"
    mv "${aside}" "${prev}" || echo "Diri 2 was left at ${aside}. You can put it in the Trash."
fi

state "done"
echo "Diri $(key "${app}" CFBundleShortVersionString) is back."
if [ -n "$(running "${app}/Contents/MacOS/diri")" ]; then echo "Quit Diri and open it again to see the sessions from Diri 2."; else reopen; fi
exit 0
