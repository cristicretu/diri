#!/usr/bin/env bash
# Runs the built Linux app on a virtual display, uses it, and takes pictures of the real window.
# usage: linux_shots.sh OUT_DIR [looks|use|surprises]   all of them when none is named (needs Xvfb openbox xdotool imagemagick xclip)
set -euo pipefail
cd "$(dirname "$0")/../.."
app="$PWD/build/linux/diri-odin"; out="$(mkdir -p "$1" && cd "$1" && pwd)"; part="${2:-}"
if [[ -z "$part" ]]; then # how it looks, and using it, each on a display of its own
    "$PWD/scripts/platform/linux_shots.sh" "$out" looks & looks=$!
    "$PWD/scripts/platform/linux_shots.sh" "$out" use & use=$!
    bad=0; wait "$looks" || bad=1; wait "$use" || bad=1
    "$PWD/scripts/platform/linux_shots.sh" "$out" surprises || bad=1 # by itself: drawn by the processor, it slows the others down
    exit "$bad"
fi
n=97; [[ "$part" == looks ]] || n=98
tmp="$(mktemp -d)"; fails=0
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME
export LC_ALL=C.UTF-8 XDG_CURRENT_DESKTOP="${DESKTOP_NAME:-X-Generic}"

screen() { # WxH scale
    stop_screen
    export DISPLAY=:$n; [[ "$2" == 1 ]] && unset GDK_SCALE || export GDK_SCALE="$2"
    Xvfb ":$n" -screen 0 "$1x24" +extension GLX >"$tmp/xvfb.log" 2>&1 & xpid=$!
    for _ in $(seq 50); do xdotool getdisplaygeometry >/dev/null 2>&1 && break; sleep 0.1; done
    openbox >"$tmp/openbox.log" 2>&1 & wpid=$!
    sleep 1
}
stop_screen() { [[ -n "${wpid:-}" ]] && kill "$wpid" 2>/dev/null; [[ -n "${xpid:-}" ]] && kill "$xpid" 2>/dev/null && wait "$xpid" 2>/dev/null; wpid=; xpid=; rm -f "/tmp/.X$n-lock"; return 0; }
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
daemon() { local d; for d in $(pgrep -f -- "$app --daemon.*" || true); do if tr '\0' '\n' 2>/dev/null <"/proc/$d/environ" | grep -qxF "HOME=$HOME"; then echo "$d"; fi; done; } # this window's, not the other display's
stop() { # closing the window ends the app; the daemon stays until we end it by its own pid
    xdotool windowclose "$win" 2>/dev/null || true; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    for d in $(daemon); do kill "$d"; done
    sleep 0.5
}
trap 'stop_screen; rm -rf "$tmp"' EXIT

check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
geom() { xdotool getwindowgeometry --shell "$win" | grep -E '^(X|Y|WIDTH|HEIGHT)=' | tr '\n' ' '; }
ticks() { awk '{print $14 + $15}' "/proc/$pid/stat"; }

screen 1280x800 1
if [[ "$part" == surprises ]]; then
# What a new chat's first message can turn into (src/surprise.odin): one in the window, then all ten.
DIRI_SURPRISE=flood start linux-surprise left dark && {
    xdotool key --window "$win" ctrl+n; sleep 1; xdotool type --window "$win" --delay 60 "Shorten the intro"; sleep 1.5; xdotool key --window "$win" Return
    wet=0; for i in 1 2 3 4 5 6 7 8; do sleep 0.25; shot "linux-surprise-$i"; [[ "$(convert "$out/linux-surprise-$i.png" -gravity South -crop 200x6+0+4 +repage -scale 1x1! -format '%[fx:b>r+0.1]' info:)" == 1 ]] && wet=1; done
    check "a surprise plays in the window" '[[ "$wet" == 1 ]]'
    sleep 6; shot linux-surprise-after; stop
}
check "all ten surprises play" 'DIRI_SURPRISE=all "$app" --render-surprise "$out/surprises" all 1x >"$out/surprises.log" 2>&1'; rm -rf "$out/surprises/home"
elif [[ "$part" == looks ]]; then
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

# The model's name and the permission in the composer, opened; then in a narrow window.
for theme in dark light; do
    start "linux-picker-$theme" left "$theme" || continue
    at 400 690; xdotool click 1; sleep 1; shot "linux-picker-$theme"
    for key in Up Up Right Right Right Right Right; do xdotool key --window "$win" "$key"; sleep 0.1; done; sleep 0.5; shot "linux-picker-$theme-sonnet"
    xdotool key --window "$win" Return; sleep 1; shot "linux-picker-$theme-taken"
    check "the picker takes a model" 'grep -q "claude-sonnet-5-5" "$HOME/.diri-odin/state.json"'
    at 520 690; xdotool click 1; sleep 1; shot "linux-permissions-$theme"; xdotool key --window "$win" Escape; sleep 0.5
    xdotool windowsize --sync "$win" 760 720; sleep 1; at 335 690; xdotool click 1; sleep 1; shot "linux-picker-$theme-narrow"
    stop
done

# A desktop with its buttons on the left, and a 2x screen.
export GSETTINGS_BACKEND=keyfile DESKTOP_WAS="$XDG_CURRENT_DESKTOP" XDG_CURRENT_DESKTOP=GNOME
for side in left right; do
    mkdir -p "$tmp/linux-buttons-left-$side/.config/glib-2.0/settings"
    printf "[org/gnome/desktop/wm/preferences]\nbutton-layout='close,minimize,maximize:'\n" > "$tmp/linux-buttons-left-$side/.config/glib-2.0/settings/keyfile"
    start "linux-buttons-left-$side" "$side" dark || continue
    shot "linux-buttons-left-$side"; xdotool key --window "$win" ctrl+b; sleep 1; shot "linux-buttons-left-$side-closed"; stop
done
unset GSETTINGS_BACKEND; XDG_CURRENT_DESKTOP="$DESKTOP_WAS"
screen 2560x1600 2
start linux-2x right dark && { shot linux-2x; stop; }

else
# Using it: a message and its answer, the palette, a terminal, paste, and the window's own gestures.
if start linux-working left dark; then # an agent that thinks: only its marks move
    xdotool key --window "$win" ctrl+n; sleep 1; xdotool type --window "$win" --delay 12 "Take your time"; xdotool key --window "$win" Return; sleep 5; park; sleep 2
    a="$(ticks)"; sleep 5; b="$(ticks)"; echo "working: $((b - a)) hundredths of a second of processor in 5 s"
    shot linux-working; sleep 0.3; shot linux-working-later
    check "the working marks move" '! cmp -s <(convert "$out/linux-working.png" rgb:-) <(convert "$out/linux-working-later.png" rgb:-)'
    check "a working agent costs little" '((b - a <= 60))'
    stop
fi
if start linux-use left dark; then
    sleep 12; a="$(ticks)"; sleep 5; b="$(ticks)"; echo "idle: $((b - a)) hundredths of a second of processor in 5 s, $(awk '/VmRSS/{print int($2 / 1024)}' "/proc/$pid/status") MB"
    check "idle costs nothing" '((b - a <= 10))'
    xdotool key --window "$win" ctrl+n; sleep 1; shot linux-new
    xdotool type --window "$win" --delay 12 "Shorten the pricing page intro"; sleep 0.5; shot linux-typed
    xdotool key --window "$win" Return; sleep 5; shot linux-reply
    check "the message and its answer are saved" 'grep -rqs "Shorten the pricing page intro" "$HOME/.diri-odin"'
    xdotool key --window "$win" ctrl+r; sleep 0.5; xdotool type --window "$win" --delay 12 "Pricing intro"; shot linux-rename; xdotool key --window "$win" Return; sleep 1.5
    check "Ctrl+R renames the session" 'grep -rqs "Pricing intro" "$HOME/.diri-odin"'
    xdotool key --window "$win" ctrl+Down; sleep 1; at 100 220; xdotool click 2; sleep 1; park; sleep 1; shot linux-next-session # and the row below it, closed with the middle button
    xdotool key --window "$win" ctrl+Up; sleep 1
    xdotool key --window "$win" ctrl+k; sleep 1; shot linux-palette; xdotool key --window "$win" Escape; sleep 0.5
    xdotool key --window "$win" ctrl+comma; sleep 1; shot linux-settings
    n=0; for y in 108 216 252 288 324 360; do n=$((n + 1)); at 140 "$y" 0.2; xdotool click 1; sleep 0.8; shot "linux-settings-$n"; done
    park; xdotool key --window "$win" Escape; sleep 0.5
    xdotool key --window "$win" ctrl+j; sleep 3
    xdotool type --window "$win" --delay 12 'echo typed-$((40+2)) > "$HOME/term.txt"; uname -s'; xdotool key --window "$win" Return; sleep 1
    check "a terminal runs what is typed" '[[ "$(cat "$HOME/term.txt" 2>/dev/null)" == typed-42 ]]'
    printf 'echo pasted > "$HOME/paste.txt"' | xclip -selection clipboard -i
    xdotool key --window "$win" ctrl+shift+v; sleep 1; xdotool key --window "$win" Return; sleep 1
    check "Ctrl+Shift+V pastes into it" '[[ "$(cat "$HOME/paste.txt" 2>/dev/null)" == pasted ]]'
    xdotool type --window "$win" 'sleep 60'; xdotool key --window "$win" Return; sleep 0.5; xdotool key --window "$win" ctrl+c; sleep 0.5
    xdotool type --window "$win" 'touch "$HOME/interrupted"'; xdotool key --window "$win" Return; sleep 1
    check "Ctrl+C reaches the program" '[[ -f "$HOME/interrupted" ]]'
    shot linux-terminal
    # Beside the name of the chat's pane, and clear of the folder button that shows once the pane is focused.
    before="$(geom)"; at 500 20; xdotool click --repeat 2 --delay 80 1; sleep 1; max="$(geom)"
    check "double click on the title bar maximizes" '[[ "$before" != "$max" && "$max" == *"WIDTH=1280 "* ]]'; shot linux-maximized
    at 500 20; xdotool click --repeat 2 --delay 80 1; sleep 1; check "and restores" '[[ "$(geom)" == "$before" ]]'
    at 500 20; xdotool mousedown 1; for d in 4 12 24 40; do xdotool mousemove_relative -- -"$d" "$d"; sleep 0.05; done; xdotool mouseup 1; sleep 1
    check "dragging the title bar moves the window" '[[ "$(geom)" != "$before" ]]'
    moved="$(geom)"; eval "$moved"; at $((WIDTH - 1)) $((HEIGHT - 1)); xdotool mousedown 1; xdotool mousemove_relative -- -60 -40; sleep 0.2; xdotool mouseup 1; sleep 1
    check "dragging the corner resizes it" '[[ "$(geom)" != "$moved" ]]'
    eval "$(geom)"; at $((WIDTH - 20)) 22; xdotool click 1; sleep 2
    check "the close button closes it" '! xdotool getwindowname "$win" >/dev/null 2>&1 || ! kill -0 "$pid" 2>/dev/null'
    stop
fi

# Two raw pictures alike to the eye: no value more than 2 of 255 apart. A mark moving behind the blur shifts it by 1.
alike() { python3 -c 'import sys
a, b = [open(p, "rb").read() for p in sys.argv[1:]]
sys.exit(not a or len(a) != len(b) or max(abs(x - y) for x, y in zip(a, b)) > 2)' "$1" "$2"; }

# The blur a graphics card gets, here in software: behind the names, and a page under the composer and the header.
for theme in dark light; do
    DIRI_BLUR=1 start "linux-blur-$theme" left "$theme" || continue
    at 400 690; xdotool click 1; sleep 1; shot "linux-blur-$theme-picker"; xdotool key --window "$win" Escape; sleep 0.5
    at 520 690; xdotool click 1; sleep 1; shot "linux-blur-$theme-permissions"; xdotool key --window "$win" Escape; sleep 0.5
    xdotool windowsize --sync "$win" 900 520; sleep 1; at 560 250; xdotool click 4; sleep 1; shot "linux-blur-$theme-scrolled"
    if [[ "$theme" == dark ]]; then # only the marks are drawn again, over the same blur
        xdotool windowsize --sync "$win" 1080 720; xdotool key --window "$win" ctrl+n; sleep 1; xdotool type --window "$win" --delay 12 "Take your time"; xdotool key --window "$win" Return; sleep 3
        at 400 690; xdotool click 1; sleep 2; shot "linux-blur-working"; sleep 0.3; shot "linux-blur-working-later"
        check "the marks move beside the blur" '! cmp -s <(convert "$out/linux-blur-working.png" rgb:-) <(convert "$out/linux-blur-working-later.png" rgb:-)'
        check "the blur stays as it was" 'alike <(convert "$out/linux-blur-working.png" -crop 500x400+300+60 rgb:-) <(convert "$out/linux-blur-working-later.png" -crop 500x400+300+60 rgb:-)'
    fi
    stop
done

fi
echo "$fails failed"; exit "$fails"
