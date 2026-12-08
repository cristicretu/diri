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
- `DIRI_CUA_LLAMA_LIB` — Optional explicit path to `libllama.dylib` / `libllama.so`.
