# diri-cua

Native Odin computer-use engine bundled with Diri Odin. Drives browser tabs, macOS apps, iOS Simulators, and iPhone Mirroring through one MCP server with low memory overhead.

## Build and test

```sh
cd diri-odin/cua
./build.sh          # fast dev build -> ../build/cua/diri-cua
./build.sh --release

odin test src -minimum-os-version:14.0 \
  -extra-linker-flags:"-framework Cocoa -framework ApplicationServices -framework CoreGraphics -framework QuartzCore -framework ScreenCaptureKit -framework Vision -framework ImageIO"
```

The tests run `../build/cua/diri-cua selftest-cursor` and compile `tests/fixture_app.m`, so build first. Nothing they start appears on screen: the fixture is a Dock-less app with an offscreen window, and the cursor selftest uses an offscreen frame. Set `DIRI_CUA_PNG_DIR` to keep the cursor PNGs.

## Background by default

No tool activates an app or raises a window. Reads use accessibility and per-window capture; actions use AX press/set-value, Chrome DevTools, or events posted to the target's pid; `cua_open` opens pages and apps with LaunchServices told not to activate (or as a background Chrome tab). If an app activates itself anyway, the person's previous app is put back and the tool result carries a `foreground` message. Only `cua_open` with `foreground: true` brings an app forward on purpose.

The agent cursor is one click-through, non-activating panel per lane, ordered just above the target window, hidden from screen capture, created on the first action and closed 1.2 s after the last.

## CLI

```sh
../build/cua/diri-cua --version
../build/cua/diri-cua list-tools
../build/cua/diri-cua surfaces
../build/cua/diri-cua observe <surface_id> [tree|diff|vision]
../build/cua/diri-cua bench
../build/cua/diri-cua mcp
```

## Web pages

`cua_open` with a URL opens a tab in a headless Chromium that diri-cua starts with its own profile (never the person's browser, no window or Dock icon) and returns the page as compact text with `@eN` refs; `cua_act` batches steps and waits for loads. The browser is shared by all agents and closes when the last one exits with no pages open.

Benchmark (fixture pages on 127.0.0.1, headless only):

```sh
python3 bench/browser_bench.py --bin ../build/cua/diri-cua            # this build
python3 bench/browser_bench.py --bin old/diri-cua --mode old           # a pre-bridge build
python3 bench/browser_bench.py --agent-browser                         # Vercel agent-browser
```

## Environment variables

- `DIRI_CUA_CDP_PORT` — Attach web tasks to a browser you started with `--remote-debugging-port` instead of the agent browser.
- `DIRI_CUA_BRIDGE_DIR` — Where the browser extension's host socket lives (default `~/Library/Application Support/Diri Odin/browser`). See `chrome-ext/README.md`.
- `DIRI_CUA_LABEL`, `DIRI_CUA_AGENT`, `DIRI_SESSION_ID`, `DIRI_SOCKET` — Set per chat by Diri: the tab group name, the cursor label, the chat that owns the tabs, and where approval cards go.
- `DIRI_CUA_BROWSER` — Chromium-family binary for the agent browser (default: first of Chrome, Chromium, Brave, Edge, Helium, Chrome Canary).
- `DIRI_CUA_BROWSER_PROFILE` — Agent browser profile (default `~/Library/Application Support/Diri Odin/agent-browser`).
- `DIRI_CUA_TRACE_DIR` — Where the local trace goes (default `~/.diri-odin/traces`): one JSON line per tool call (phases, bytes, error code; never page text, typed text or full URLs) in `cua-YYYY-MM-DD.jsonl`, kept 14 days or 50 MB. `DIRI_CUA_TRACE=0` turns it off. Read it with `diri-odin --cua-report [--since 1d] [--thread ID] [--json]`.
- `DIRI_CUA_S1_MODEL` — Path to a local GGUF model for `cua_run_task` constrained action routing via `llama.cpp`.
- `DIRI_CUA_NO_CURSOR` — Don't draw the agent cursor (and don't start AppKit).
- `DIRI_CUA_LLAMA_LIB` — Optional explicit path to `libllama.dylib` / `libllama.so`.
