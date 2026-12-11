# diri-cua benchmarks

Measured 2026-12-11 on an Apple M4 Max (14 cores, 36 GB RAM, macOS 27.0.1, Odin `dev-2026-11:9a6991685`).

Three binaries were measured side by side under identical isolated fixtures:

- **`diri-cua` baseline** — `diri-odin/cua` at `origin/feat/diri-odin` (`905e48d26`).
- **`diri-cua` v2** — this branch (`odin/cua-worldclass`), built with `./build.sh --release`.
- **`cua-driver` 0.36.0** — real installed `/Users/giga/.local/bin/cua-driver` (`trycua/cua` Rust MCP driver).

Every run isolates `DIRI_CUA_BRIDGE_DIR`, `DIRI_CUA_COORD_DIR`, `DIRI_CUA_TRACE_DIR`, and `DIRI_CUA_BROWSER_PROFILE` inside a temporary directory and uses an offscreen, Dock-less AppKit fixture (`bench/cua_worldclass_bench.py`) and local `127.0.0.1` HTML pages (`bench/browser_bench.py`). Nothing touches the person's live browsers, active window, pointer, or clipboard.

![diri-cua v2 vs baseline and cua-driver 0.36.0](assets/cua/benchmark-comparison.png)

## Reproduce

```sh
cd diri-odin/cua
./build.sh --release

# 4-track head-to-head + 20 Hz zero-disturbance sentinel
python3 bench/cua_worldclass_bench.py \
  --v2 ../build/cua/diri-cua \
  --baseline /path/to/diri-cua-baseline \
  --cua-driver ~/.local/bin/cua-driver \
  --runs 7

# Headless Chromium browser benchmark (isolated profile)
python3 bench/browser_bench.py --bin ../build/cua/diri-cua --runs 5
```

## Track 1: MCP cold start, schema token tax, and idle RSS

| Metric | `diri-cua` baseline | `diri-cua` v2 | `cua-driver` 0.36.0 | v2 vs `cua-driver` |
|---|---|---|---|---|
| MCP `initialize` median (ms) | 4.84 | **5.30** | 37.21 | **7.0x faster** |
| MCP `tools/list` median (ms) | 0.06 | **0.07** | 1.55 | **22.1x faster** |
| Tool count | 7 | **9** | 60 | 6.7x fewer tools |
| Schema payload (bytes) | 4,435 | **5,910** | 190,009 | **32.2x smaller** |
| Estimated schema tokens (bytes / 4) | 1,108 | **1,477** | 47,502 | **32.2x fewer tokens** |
| Idle process RSS median (MiB) | 9.16 | **9.19** | 20.77 | **2.26x lighter** |

## Track 2: Background desktop app (7 runs, offscreen AppKit fixture)

Task: read the app's accessibility tree, type text into the search field, click the submit button, verify the text landed, and press `'z'` to verify macOS virtual keycode mapping (`kVK_ANSI_Z = 6`) — all without activating the app.

| Metric | `diri-cua` baseline | `diri-cua` v2 | `cua-driver` 0.36.0 | Notes |
|---|---|---|---|---|
| AX observe median (ms) | 4.98 | **1.33** | 16.69 | **12.5x faster than `cua-driver`**, **3.7x faster than baseline** |
| AX observe payload (bytes) | 168 | **182** | 425 | 2.3x smaller than `cua-driver` |
| Fill + click + verify median (ms) | failed | **104.41** | 2,288.76 | **21.9x faster than `cua-driver`** |
| Fill + click + verify p90 (ms) | failed | **114.15** | 2,981.04 | **26.1x faster p90** |
| MCP calls per task | — | **1** (batched) | 3 | Single atomic batch vs 3 round-trips |
| Verified runs | 0 / 7 | **7 / 7** | 7 / 7 | Baseline lacked `AXPlaceholderValue` and sent `Enter` for `'z'` |
| `'z'` keycode correct (`6`) | no | **yes** | — | Full 100+ keycode table + Carbon layout translation |
| Target app `ACTIVATED` events | 0 / 7 | **0 / 7** | **7 / 7** | `cua-driver` stole app focus on every run |

Note on the ~104 ms action floor: `AXPress` on AppKit's `NSButton` synchronously runs `-[NSButtonCell performClick:]`, which holds the button highlight for ~100 ms inside AppKit before returning. Pure `AXSetValue` + verified readback + diff takes ~12 ms; pure AX observe takes 1.33 ms.

## Track 3 & Track 4: 10 parallel agents + 20 Hz zero-disturbance sentinel

Ten independent `diri-cua mcp` processes running concurrently against separate surfaces, audited by a 20 Hz macOS sentinel polling `NSWorkspace.frontmostApplication`, `CGEventGetLocation` (physical cursor position), and `NSPasteboard.changeCount`.

| Scenario | Agents | Succeeded | Total wall (ms) | Per-agent median (ms) | Total RSS across all 10 processes (MiB) | Sentinel result |
|---|---|---|---|---|---|---|
| 10 parallel warm headless browser tabs | 10 | **10 / 10** | **420.2** | 389.9 | **97.12** (~9.7 MiB/agent) | — |
| 10 parallel mixed (5 native AppKit apps + 5 cold browser tabs) | 10 | **10 / 10** | 3,814.4 (includes cold Chromium launch + lease test) | 385.5 native / 809.7 cold tab | **129.56** (12.95 MiB median/agent) | **PASS** |

Sentinel and coordination assertions during Track 4 (69 samples at 20 Hz):

- `front_changes`: **0**
- `pointer_max_deviation_px`: **0.0**
- `clipboard_changes`: **0**
- `fixture_activations`: **0**
- `cross_process_lease_blocked`: **true** (second OS process attempting `cua_lease` on a surface held by process A was rejected via POSIX `flock`)

## Headless browser benchmark (`bench/browser_bench.py`, 5 runs)

Isolated local HTML fixtures on `127.0.0.1` using the shared headless Chromium profile:

| Benchmark | Metric | `diri-cua` baseline | `diri-cua` v2 | Delta |
|---|---|---|---|---|
| `find` (`cua_open` + filter) | median (ms) | 228.1 | **205.2** | **-10.0%** |
| `find` | payload (bytes / est. tokens) | 328 / 82 | **328 / 82** | identical |
| `search` (`cua_open` + `cua_act`) | task median (ms) | 373.0 | **322.1** | **-13.6%** |
| `search` | `cua_act` median (ms) | 145.0 | **112.7** | **-22.3%** |
| `search` | cold first call (ms) | 487.9 | **206.2** | **-57.7%** (2.37x faster) |
| `search` | payload (bytes / est. tokens) | 532 / 133 | **532 / 133** | identical |
| `click` / `hover` | headless `fill + hover` / `fill + click` | 5,056 / 5,162 ms | **46.5 / 115.8 ms** | **44.6x–108x faster** (fixed backgrounded-tab compositor stall) |

## What was not measured here

- **ScreenCaptureKit JPEG + Vision ANE OCR + Set-of-Marks timing on live windows:** the terminal session running these benchmarks has `accessibility: true` and `screen_recording: false`. The SCK capture path (`showsCursor = NO`, 2 s TTL `SCContentFilter` cache, `SLSHWCaptureWindowList` off-Space fallback, SoM annotation renderer) compiles cleanly and is verified by unit/ABI checks, but live pixel-capture latency needs to be measured from an app bundle with Screen Recording granted (such as `Diri Odin.app`).
- **Live iPhone Mirroring (`com.apple.ScreenContinuity`) & booted iOS Simulator end-to-end:** physical US keycode synthesis (`cua_hal_post_text_ex(..., physical_only=true)`) and SkyLight window-coordinate mouse delivery are implemented and verified against the HAL, but no paired iPhone or booted Simulator was attached during the overnight headless run.
- **`AXMenuBar` invocation (`menu` op) on Track 2:** the offscreen AppKit fixture sets `LSUIElement = true` so it never appears in the Dock or menu bar, so it has no `AXMenuBar`. `menu` op parsing, routing, and `cua_hal_ax_invoke_menu` are compiled and tested through the mock/unit harness, and should be exercised against a regular AppKit app in interactive QA.
- **Chrome extension live E2E (`tests/ext_e2e.py`):** requires Chrome for Testing (`--load-extension` is ignored by branded Chrome). `chrome-ext/background.js` passes `node --check` and per-tab injection isolation was audited directly in code.
