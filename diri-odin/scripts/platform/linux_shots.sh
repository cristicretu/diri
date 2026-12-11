#!/usr/bin/env bash
# Runs the built Linux app on a virtual display, uses it, and takes pictures of the real window.
# usage: linux_shots.sh OUT_DIR   (needs Xvfb openbox xdotool imagemagick xclip)
set -euo pipefail
cd "$(dirname "$0")/../.."
app="$PWD/build/linux/diri-odin"; out="$(mkdir -p "$1" && cd "$1" && pwd)"
tmp="$(mktemp -d)"; fails=0
export LC_ALL=C.UTF-8 XDG_CURRENT_DESKTOP="${DESKTOP_NAME:-X-Generic}"

screen() { # WxH scale
    stop_screen
    export DISPLAY=:97; [[ "$2" == 1 ]] && unset GDK_SCALE || export GDK_SCALE="$2"
    Xvfb :97 -screen 0 "$1x24" +extension GLX >"$tmp/xvfb.log" 2>&1 & xpid=$!
    for _ in $(seq 50); do xdotool getdisplaygeometry >/dev/null 2>&1 && break; sleep 0.1; done
    openbox >"$tmp/openbox.log" 2>&1 & wpid=$!
    sleep 1
}
stop_screen() { [[ -n "${wpid:-}" ]] && kill "$wpid" 2>/dev/null; [[ -n "${xpid:-}" ]] && kill "$xpid" 2>/dev/null && wait "$xpid" 2>/dev/null; wpid=; xpid=; rm -f /tmp/.X97-lock; return 0; }
start() { # name side theme
    export HOME="$tmp/$1"; mkdir -p "$HOME"
    python3 scripts/platform/seed_demo.py "$HOME" --side "$2" --theme "$3"
    "$app" >"$out/$1.log" 2>&1 & pid=$!
    win=
    for _ in $(seq 150); do
        win="$(xdotool search --onlyvisible --pid "$pid" 2>/dev/null | tail -1 || true)"
        [[ -n "$win" ]] && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    [[ -n "$win" ]] || { echo "FAIL $1: no window"; tail -20 "$out/$1.log"; fails=$((fails + 1)); return 1; }
    xdotool windowfocus "$win" || true
    park; sleep 3
}
park() { local x y; eval "$(xdotool getwindowgeometry --shell "$win" | grep -E '^(X|Y|WIDTH|HEIGHT)=')"; xdotool mousemove $((X + WIDTH / 2)) $((Y + HEIGHT - 4)); }
shot() { import -window "$win" "$out/$1.png"; echo "shot $1 $(identify -format '%wx%h' "$out/$1.png")"; }
at() { xdotool mousemove --window "$win" "$1" "$2"; sleep "${3:-0.4}"; }
daemon() { pgrep -f -- "$app --daemon.*" || true; }
stop() { # closing the window ends the app; the daemon stays until we end it by its own pid
    xdotool windowclose "$win" 2>/dev/null || true; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    for d in $(daemon); do kill "$d"; done
    sleep 0.5
}
trap 'stop_screen; rm -rf "$tmp"' EXIT

screen 1280x800 1
for theme in dark light; do
    for side in left right; do
        start "linux-$side-$theme" "$side" "$theme" || continue
        shot "linux-$side-$theme"
        if [[ "$theme" == dark ]]; then
            W="$(xdotool getwindowgeometry --shell "$win" | sed -n 's/^WIDTH=//p')"
            at $((W - 24)) 20; shot "linux-$side-$theme-close-hover"; park
            xdotool key --window "$win" ctrl+b; sleep 1; shot "linux-$side-$theme-closed"
        else
            xdotool key --window "$win" ctrl+b; sleep 1; shot "linux-$side-$theme-closed"
        fi
        stop
    done
done
echo "$fails failed"; exit "$fails"
