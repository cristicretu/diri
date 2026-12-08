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

## Environment variables

- `DIRI_CUA_CDP_PORT` — Chrome remote debugging port (default `9222`). Or load `chrome-ext/` as an unpacked extension in `chrome://extensions` to drive tabs without restarting Chrome.
- `DIRI_CUA_S1_MODEL` — Path to a local GGUF model for `cua_run_task` constrained action routing via `llama.cpp`.
- `DIRI_CUA_NO_CURSOR` — Don't draw the agent cursor (and don't start AppKit).
- `DIRI_CUA_LLAMA_LIB` — Optional explicit path to `libllama.dylib` / `libllama.so`.
