# diri-cua

Native Odin computer-use engine bundled with Diri Odin. Drives browser tabs, Linux desktop windows, macOS apps (AppKit, SwiftUI, Electron/Chromium, off-Space windows, sheets/dialogs), iOS Simulators, and iPhone Mirroring through one 9-tool MCP server with ~9 MiB idle RSS and zero paid cloud model dependencies.

## Build and test

```sh
cd diri-odin/cua
./build.sh          # fast dev build -> ../build/cua/diri-cua
./build.sh --release

odin test src -minimum-os-version:14.0 \
  -extra-linker-flags:"-framework Cocoa -framework ApplicationServices -framework CoreGraphics -framework QuartzCore -framework Metal -framework ScreenCaptureKit -framework Vision -framework ImageIO -framework Carbon -framework UniformTypeIdentifiers -framework AVFoundation -framework CoreMedia -framework CoreVideo"
```

The tests run `../build/cua/diri-cua selftest-cursor` and compile `tests/fixture_app.m`, so build first. Nothing they start appears on screen: the fixture is a Dock-less app with an offscreen window, and the cursor selftest uses an offscreen frame. Set `DIRI_CUA_PNG_DIR` to keep the cursor PNGs.

`DIRI_CUA_TEST_RECORD=1 python3 tests/record_e2e.py` records a small Mac app and checks the video (motion, sheets, a replaced window). It is opt-in: its window opens on the desktop, behind every other window, and it needs Screen Recording, Accessibility and ffmpeg.

## Linux desktop control

Run `./build.sh` and `./build.sh --test` from this directory. The Linux shim compiles the JPEG encoder bundled with Odin. Hyprland and Sway use the compositor and Wayland sockets directly. Window discovery, screenshots, typing and pointer actions need no external programs. If the Hyprland IPC socket is unavailable, the helper tries `hyprctl`. Optional clipboard paste uses `wl-copy` and `wl-paste`. AT-SPI support uses Python with PyGObject and Atspi.

- **Hyprland** can capture a window behind another window or on a hidden workspace. With a standard US first layout, shortcuts, and ASCII text to a window that can't be seen, go to the requested native window without moving the focus, even when another layout is active. Text for a visible window is typed in one short visit to it, so fields that complete what is typed get it right. Other text, XWayland keys and clipboard paste require a visible window and may briefly change focus.
- **Sway** captures the visible region of a window on one display. Keep it clear of panels and other windows. Keyboard input temporarily focuses the target by container ID.
- **Pointer actions** use the shared cursor. They require a visible workspace and reject known overlaps. Hyprland checks the cursor position and tries to restore the previous cursor and focus. When a panel might intercept input, a focus change caused by pointer motion can confirm the point is reachable. If that check is inconclusive, choose another point. Sway restores focus but cannot report the previous cursor position. Avoid moving the mouse during an action.
- **Elements** are listed only when the desktop's accessibility service is on (`NO_AT_BRIDGE=1` and `GTK_A11Y=none` turn it off for GTK apps). GTK 4 reports wrong places for its elements, so they can be pressed and filled by name, but not right-clicked, dragged or hovered; use a screenshot and coordinates for that.
- **Several agents** take turns: an action, or a run of them in one `cua_act`, holds `$XDG_RUNTIME_DIR/diri-cua-seat.lock` until the focus and the pointer are back. A paste holds it from reading the clipboard to restoring it.
- **X11 apps and games** (through XWayland) get slower input, about 0.1 s a click, and 0.2 s more when the window first gets the focus: SDL drops a press that comes right after the focus, and games look at the pointer once a frame. `tests/linux_x11_game.c` stands in for one. A click by coordinates is reported as sent, not confirmed.
- **Speed:** steps that follow each other in one `cua_act` share a single visit to the window, so batch them. When a window's controls can't be read, the reply says so instead of running text recognition on it (0.2 to 2 s); ask for `screenshot:true`, or read the window with `cua_observe`. A screenshot after actions is taken once the window has stopped changing, at most 0.25 s later, so a `wait` step is needed only for something that loads. Opening such a window returns its picture.
- **Opening apps:** `cua_open` finds an app as the desktop's menu does, by its name in any language, its program, or what it is for ("browser", "files", "терминал"), and returns its window, also when the app was already running. A file or address without an app goes to its default app.
- **The agent's cursor** (Hyprland) shows where an agent works: a small arrow with a soft light in the agent's colour, and a ring on each click. It takes no input, isn't in the agent's screenshots, and leaves 6 s after the last action. `DIRI_CUA_NO_CURSOR=1` turns it off. The browser extension draws the same arrow in agent tabs, without the edge light it has on macOS.
- **Shortcuts** map Cmd to Ctrl and Cmd+Up/Down to Ctrl+Home/End. Ctrl+W and Ctrl+Q have the same ownership checks as Cmd+W and Cmd+Q.
- **Browsers** installed as a Snap are left out of the setup: a Snap can't start Diri's native messaging host. `browser-repair`, which runs at launch, moves the host on when an update leaves the old copy in a folder of its own (Nix, AppImage).
- **`confirm: true`** on a click is refused, because there is nothing to show the question with; ask the person in the chat.
- **Permissions** report desktop capabilities. A headless browser can still work when both desktop permissions are false.

Run the standalone checks with a scratch home:

```sh
cc -O2 -Wall -Wextra -Ishims tests/linux_routes_test.c -o /tmp/linux_routes_test -lm -lpthread
HOME="$(mktemp -d)" /tmp/linux_routes_test
```

For real input tests, use a disposable nested compositor with a private runtime directory under `/tmp`. Inside its client environment, run `DIRI_CUA_NESTED=1 python3 tests/linux_wayland_e2e.py`. The script documents the required variables, checks the output, starts and closes its own `wev` window, and removes its temporary files. Discard the test session afterwards.

## Background by default on macOS

No tool activates an app, raises a window, moves the person's physical mouse cursor, or switches tabs in the person's browser.

- **Reads:** batched `AXUIElementCopyMultipleAttributeValues` (two-phase secure-field guard that never reads `AXValue` on password fields), O(1) per-window lookup, ScreenCaptureKit per-window JPEG capture (`showsCursor = NO`, cached `SCContentFilter`), SkyLight `SLSHWCaptureWindowList` off-Space capture fallback, and Apple Vision ANE OCR for canvas/custom-drawn windows.
- **Actions:** AX-first (`AXPress`, `AXOpen`, `AXShowMenu`, `AXSetValue` with readback verification, `AXScrollBar`, `AXScrollToVisible`, `AXMenuBar`), Chrome DevTools / extension DOM dispatch, or SkyLight `SLEventPostToPid` with explicit window coordinates and macOS 15+ keyboard authentication messages. Physical US keycodes are synthesized for iPhone Mirroring (`com.apple.ScreenContinuity`) and iOS Simulator.
- **Focus & typing protection:** event-driven `NSWorkspaceDidActivateApplicationNotification` focus watch restores the person's previous app only if it changed without recent user HID activity; a HID typing-quiet gate pauses background key injection while the person is actively typing. Only `cua_open` with `foreground: true` activates an app on purpose.
- **Cross-process coordination:** OS-kernel POSIX `flock` leases under `DIRI_CUA_COORD_DIR` enforce exclusive per-surface ownership, serialize per-PID background mutations, and coordinate shared headless Chromium startup/shutdown across parallel agents.

The agent cursor is one click-through, non-activating panel per lane, ordered just above the target window, hidden from screen capture, animated along a Cubic Bezier arc with minimum-jerk easing, banking tilt, click squish, and subtle target highlight, created on the first action and closed 1.2 s after the last.

While an agent holds a window, a light runs along that window's edge in the agent's colour (`shims/cua_rim.metal`, borrowed from the welcome wave's rim): it spreads in from the first action, drifts slowly while the agent acts, rests 8 s after the last action (no frames drawn), and fades out with the cursor when the agent lets go. It draws only a band along the edges (four small Metal layers), about 0.26 ms of GPU per frame on a full-screen Retina window at 30 fps, and its GPU state exists only while a lane is on screen. Reduce Motion keeps it still. The browser extension draws the same light inside agent tabs (`pageCursor` in `chrome-ext/background.js`); `python3 tests/rim_page_render.py --out DIR` renders it in headless Chrome and checks it leaves nothing behind.

## MCP tools (9 total)

- `cua_open` — Open a URL (in a background browser tab) or desktop app (without activating).
- `cua_act` — Batch actions (`click`, `double_click`, `right_click`, `hover`, `drag`, `fill`, `clear`, `select`, `type`, `key`, `scroll`, `scroll_to`, `menu`, `wait`, `wait_for`, `navigate`, `focus`). Supports `@ref`, semantic `{role, name, nth}`, or `x, y` (normalized, or page pixels in a browser tab; `coord_space: "screenshot"` takes pixels of the last screenshot).
- `cua_repl` — Persistent JS REPL (Apple `JavaScriptCore` on macOS) exposing Playwright-style `page` (`goto`, `locator`, `getByRole`, `click`, `fill`, `evaluate`, `snapshot`, `setViewportSize`) and desktop `computer` (`open`, `surfaces`, `observe`, `click`, `fill`, `key`, `menu`, `batch`) APIs. Variables survive across turns and error recovery.
- `cua_observe` — Read a surface as `diff`, `tree`, `vision` (hybrid AX + OCR), or `screenshot` (optional `annotate: true` for Set-of-Marks `@ref` boxes, `interactive_only: true`, `find` filter).
- `cua_find` — Filter matching elements on a surface without dumping the full tree.
- `cua_close` — Close an agent-owned browser tab or app window cleanly.
- `cua_list_surfaces` — List open windows (including sheets and off-Space windows), browser tabs, iPhone Mirroring, and booted iOS Simulators.
- `cua_lease` — Acquire or release an exclusive cross-process lease on a surface.
- `cua_run_task` — Deterministic local System-0 form batching (plus optional local `llama.cpp` System-1 GBNF routing).
- `check_permissions` — Report Accessibility, Screen Recording, SkyLight availability, and process RSS.

## CLI

```sh
../build/cua/diri-cua --version
../build/cua/diri-cua list-tools
../build/cua/diri-cua surfaces
../build/cua/diri-cua observe <surface_id> [tree|diff|vision|screenshot]
../build/cua/diri-cua bench
../build/cua/diri-cua mcp
```

## Web pages

`cua_open` with a URL opens a background tab in the person's Chromium browser when the Diri extension is connected (only agent-owned tabs receive the lightweight cursor/timer hooks; in the person's own tabs the timer check returns before touching the page), or in a shared headless Chromium with its own profile otherwise. The browser is shared across parallel agents via `flock` refcounting and closes when the last agent exits with no pages left.

Benchmarks (isolated local fixtures on `127.0.0.1` + offscreen AppKit fixture, never touching live browsers):

```sh
python3 bench/browser_bench.py --bin ../build/cua/diri-cua
python3 bench/cua_worldclass_bench.py --v2 ../build/cua/diri-cua --baseline /path/to/baseline --cua-driver ~/.local/bin/cua-driver
python3 bench/cua_driver_bench.py --bin ../build/cua/diri-cua --trials 5
```

See `../docs/cua-bench.md` for measured numbers and methodology.

## Environment variables

- `DIRI_CUA_CDP_PORT` — Attach web tasks to a browser started with `--remote-debugging-port` instead of the headless agent browser.
- `DIRI_CUA_BRIDGE_DIR` — Where the browser extension's native host socket lives (default `~/Library/Application Support/Diri Odin/browser`, on Linux `$XDG_RUNTIME_DIR/diri-odin/browser`). See `chrome-ext/README.md`.
- `DIRI_CUA_COORD_DIR` — Where cross-process `flock` lease and browser refcount locks live (default `~/Library/Application Support/Diri Odin/cua-coord`, on Linux `$XDG_RUNTIME_DIR/diri-odin/cua-coord`).
- `DIRI_CUA_LABEL`, `DIRI_CUA_AGENT`, `DIRI_SESSION_ID`, `DIRI_SOCKET` — Set per chat by Diri (Claude, Codex, Gemini/ACP, and TUI sessions): the tab group name, cursor label, owning chat id, and approval socket.
- `DIRI_CUA_BROWSER` — Chromium-family binary for the agent browser (default: first of Chrome, Chromium, Brave, Edge, Helium, Chrome Canary).
- `DIRI_CUA_BROWSER_PROFILE` — Agent browser profile (default `~/Library/Application Support/Diri Odin/agent-browser`, on Linux `~/.local/share/diri-odin/agent-browser`).
- `DIRI_CUA_TRACE_DIR` — Where the local trace goes (default `~/.diri-odin/traces`): one JSON line per tool call (phases, bytes, app, delivery method, focus-steal status, error code; never page text, typed text, or full URLs) in `cua-YYYY-MM-DD.jsonl`, kept 14 days or 50 MB. `DIRI_CUA_TRACE=0` turns it off. Read it with `diri-odin --cua-report [--since 1d] [--thread ID] [--json]`.
- `DIRI_CUA_S1_MODEL` — Path to a local GGUF model for `cua_run_task` constrained action routing via `llama.cpp`.
- `DIRI_CUA_NO_CURSOR` — Don't draw the agent cursor (and don't start AppKit).
- `DIRI_CUA_NO_RIM` — Keep the agent cursor but don't draw the edge light (macOS).
- `DIRI_CUA_LLAMA_LIB` — Optional explicit path to `libllama.dylib` / `libllama.so`.
