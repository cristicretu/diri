# diri-cua

Native Odin computer-use engine bundled with Diri Odin. Drives browser tabs, macOS apps (AppKit, SwiftUI, Electron/Chromium, off-Space windows, sheets/dialogs), iOS Simulators, and iPhone Mirroring through one 9-tool MCP server with ~9 MiB idle RSS and zero paid cloud model dependencies.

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

## Background by default

No tool activates an app, raises a window, moves the person's physical mouse cursor, or switches tabs in the person's browser.

- **Reads:** batched `AXUIElementCopyMultipleAttributeValues` (two-phase secure-field guard that never reads `AXValue` on password fields), O(1) per-window lookup, ScreenCaptureKit per-window JPEG capture (`showsCursor = NO`, cached `SCContentFilter`), SkyLight `SLSHWCaptureWindowList` off-Space capture fallback, and Apple Vision ANE OCR for canvas/custom-drawn windows.
- **Actions:** AX-first (`AXPress`, `AXOpen`, `AXShowMenu`, `AXSetValue` with readback verification, `AXScrollBar`, `AXScrollToVisible`, `AXMenuBar`), Chrome DevTools / extension DOM dispatch, or SkyLight `SLEventPostToPid` with explicit window coordinates and macOS 15+ keyboard authentication messages. Physical US keycodes are synthesized for iPhone Mirroring (`com.apple.ScreenContinuity`) and iOS Simulator.
- **Focus & typing protection:** event-driven `NSWorkspaceDidActivateApplicationNotification` focus watch restores the person's previous app only if it changed without recent user HID activity; a HID typing-quiet gate pauses background key injection while the person is actively typing. Only `cua_open` with `foreground: true` activates an app on purpose.
- **Cross-process coordination:** OS-kernel POSIX `flock` leases under `DIRI_CUA_COORD_DIR` enforce exclusive per-surface ownership, serialize per-PID background mutations, and coordinate shared headless Chromium startup/shutdown across parallel agents.

The agent cursor is one click-through, non-activating panel per lane, ordered just above the target window, hidden from screen capture, animated along a Cubic Bezier arc with minimum-jerk easing, banking tilt, click squish, and subtle target highlight, created on the first action and closed 1.2 s after the last.

While an agent holds a window, a light runs along that window's edge in the agent's colour (`shims/cua_rim.metal`, borrowed from the welcome wave's rim): it spreads in from the first action, drifts slowly while the agent acts, rests 8 s after the last action (no frames drawn), and fades out with the cursor when the agent lets go. It draws only a band along the edges (four small Metal layers), about 0.26 ms of GPU per frame on a full-screen Retina window at 30 fps, and its GPU state exists only while a lane is on screen. Reduce Motion keeps it still. The browser extension draws the same light inside agent tabs (`pageCursor` in `chrome-ext/background.js`); `python3 tests/rim_page_render.py --out DIR` renders it in headless Chrome and checks it leaves nothing behind.

## MCP tools (9 total)

- `cua_open` — Open a URL (in a background browser tab) or macOS app (without activating).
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
- `DIRI_CUA_BRIDGE_DIR` — Where the browser extension's native host socket lives (default `~/Library/Application Support/Diri Odin/browser`). See `chrome-ext/README.md`.
- `DIRI_CUA_COORD_DIR` — Where cross-process `flock` lease and browser refcount locks live (default `~/Library/Application Support/Diri Odin/cua-coord`).
- `DIRI_CUA_LABEL`, `DIRI_CUA_AGENT`, `DIRI_SESSION_ID`, `DIRI_SOCKET` — Set per chat by Diri (Claude, Codex, Gemini/ACP, and TUI sessions): the tab group name, cursor label, owning chat id, and approval socket.
- `DIRI_CUA_BROWSER` — Chromium-family binary for the agent browser (default: first of Chrome, Chromium, Brave, Edge, Helium, Chrome Canary).
- `DIRI_CUA_BROWSER_PROFILE` — Agent browser profile (default `~/Library/Application Support/Diri Odin/agent-browser`).
- `DIRI_CUA_TRACE_DIR` — Where the local trace goes (default `~/.diri-odin/traces`): one JSON line per tool call (phases, bytes, app, delivery method, focus-steal status, error code; never page text, typed text, or full URLs) in `cua-YYYY-MM-DD.jsonl`, kept 14 days or 50 MB. `DIRI_CUA_TRACE=0` turns it off. Read it with `diri-odin --cua-report [--since 1d] [--thread ID] [--json]`.
- `DIRI_CUA_S1_MODEL` — Path to a local GGUF model for `cua_run_task` constrained action routing via `llama.cpp`.
- `DIRI_CUA_NO_CURSOR` — Don't draw the agent cursor (and don't start AppKit).
- `DIRI_CUA_NO_RIM` — Keep the agent cursor but don't draw the edge light.
- `DIRI_CUA_LLAMA_LIB` — Optional explicit path to `libllama.dylib` / `libllama.so`.
