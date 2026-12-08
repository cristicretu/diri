# Diri Odin benchmarks

Measured 2026-12-08 on an Apple M4 Max (14 cores, macOS 27.0.1), with other agents building on the
same machine. Diri 1.0 and competitor numbers come from two places:

- **ADEMark** (ademark.dev, repo `zqkra/ademark`), 2nd edition, measured 3 to 5 December 2026 on an
  Apple M5 Pro cloud Mac (macOS 26, 60 Hz display). ADEMark's "Diri" row is Diri 1.0 (Rust + GPUI,
  `/Applications/diri.app`, profile `bench/adapters/profiles/diri.json`). It times keystroke to
  pixel from screen recordings, counts every process the app starts (agents included), and uses a
  replay server instead of the model. Token, build and reliability tracks are left out here.
- **Diri 1.0's own benches** (`diri/PERF.md`, `diri/crates/*/examples`, `benches`). The terminal
  core bench was re-run on this machine; other 1.0 numbers are quoted from PERF.md.

ADEMark itself cannot run here: it needs a dedicated macOS user, sudo, Accessibility and Screen
Recording grants, and visible windows. So the Odin side is a headless harness
(`diri-odin --bench <case>`, `src/bench.odin`) that runs the real `app_frame`, the real client
`delta` path and a real private daemon, without a window. **Odin's timings below are app-side CPU
time and do not include the wait for the next display refresh, GPU time, or compositing.** At
120 Hz the refresh wait adds up to 8.3 ms and present adds one or two refreshes, so Odin's
end-to-end numbers are these plus roughly 8 to 25 ms. Treat "Odin wins" rows as likely, not proven,
until they are measured on screen.

## Results

| Metric | Diri 1.0 | Diri Odin | Best competitor (ADEMark) | Winner |
|---|---|---|---|---|
| Cold start, launch to typing (s) | 3.01 (ADEMark) | 0.053 exec to first frame, headless; window creation not included | super.engineering 1.50 (Bare CLI 0.77) | Odin likely; unverified on screen |
| Relaunch (s) | 0.63 (ADEMark) | same path as cold start, 0.053 headless | super.engineering 0.57 (Bare CLI 0.33) | Odin likely; unverified |
| New thread, action to typing (ms) | 505 (ADEMark) | 0.015 first frame, composer focused 10/10 | Emdash 166 | Odin likely |
| First word, Enter to first token (ms) | 249 (ADEMark) | **95** (real Claude CLI, local replay API); was 3,100 before the MCP fix below. 5.8 with a stand-in CLI | Orca 244 | Odin likely |
| Typing lag p95 while 5 agents stream (ms) | 57 (ADEMark); 2.0-3.3 key-to-GPU headless (PERF.md) | 0.47 key frame p95, 0.40 stream frame p95 | Paseo 45 | Odin likely |
| Long thread, open 2,000 messages (ms) | 141 (ADEMark) | 42 cold, 27 warm (all frames to settled) | super.engineering 59 | Odin likely |
| Long thread, scroll frames over 8.3 ms | not published | 0 of 100 (p95 0.34 ms) | not published | - |
| Memory at rest, app (MB) | not measured by ADEMark; 62-102 packaged window, 394-446 real use (PERF.md) | 14 headless with 5 threads; **790 live** (owner's running app, 2026-12-08) | super.engineering 119 | **Odin loses (live)** |
| Idle CPU (% of one core) | 0.78 (ADEMark) | 0 frames requested when idle headless; **14.9 live** (app) + 2.3 (daemon) over 60 s while in use | super.engineering 0.16 | **Odin loses (live)**; see usage scan fix |
| Memory per extra thread (MB) | 2.6 (ADEMark, best of field) | 0.07 app; idle threads keep no agent process | Diri 1.0 2.6 | Odin |
| Memory under load, 5 agents (MB) | not measured | not measured (needs 5 real agent processes) | super.engineering 824 | unknown |
| Terminal parse, ascii (MB/s) | 659 (core v2, re-run here) | **83** (was 7) | not in ADEMark | **Odin loses** |
| Terminal parse, unicode (MB/s) | 958 (re-run here) | **93** (was 10) | - | **Odin loses** |
| Terminal parse, csi (MB/s) | 289 (re-run here) | **76** (was ~73) | - | **Odin loses** |
| Terminal parse, unique_unicode / images / long escapes (MB/s) | 133 / 5,655 / 27,221 (PERF.md, not re-run) | 264 / 751 / 543 | - | Odin wins unique_unicode; loses images, long escapes |
| `cat` 100 MB in a terminal (s) | 0.667 (PERF.md) | not measured; bounded at about 13 s by the 64 KiB-per-frame parse budget (100 MB / (64 KiB x 120 fps)) | - | **Odin loses** |
| Live frame pacing (owner's perf log, 540 windows of 10 s) | - | interval p50 8.34 ms in the median window, 50 ms in the worst 10 % of windows; CPU work p95 1.67 ms | - | being fixed on odin/perf-scroll |

ADEMark rows not covered: chat locks (C3: Diri 1.0 had 13, best 0), leak rate, agent-killed and
network-cut recovery. They need real agent work and are left for the harness phase.

## Fixed in this pass

1. **First word: 3,100 ms to 95 ms.** The Diri MCP server answered unknown methods
   (`resources/list`, `prompts/list`) with broken JSON: Odin's `fmt` reads `{` as an argument spec,
   so `"error":{"code"` came out as `"error":%!(MISSING CLOSE BRACE)code"`. Claude Code could not
   match the reply and waited about 3 s before its first model request, once per new MCP server
   config, which Odin writes per thread. Same bug broke the project list and message list in the
   MCP tools, the `close_group_threads` client command, and the perf log's `phase_max` field. All
   five format strings now escape the brace. Test: `test_mcp_error_reply_is_valid_json`.
2. **Usage rescan: 3.4-3.9 s to 31-38 ms per run.** The sidebar's "Today" cost line re-read every
   transcript in a 30-day window every 60 s (661 Claude files, 3.8 GB on the owner's machine), about
   6 % of a core forever. It now reads only bytes appended since the last scan (JSONL is
   append-only) and keeps totals and the dedup set; it rescans fully on a new day, a new price
   table, or a file that got shorter. On real data the incremental and full totals match (161
   turns, $22.2044 both). `src/usage_incremental.odin`, test
   `test_usage_incremental_matches_full_scan`.
3. **Terminal parse: ascii 7 to 83 MB/s, unicode 10 to 93, unique_unicode 103 to 264.** Each line
   feed at the bottom copied the whole grid up a row (120x80x20 B = 192 KB) and shifted 2,000
   scrollback headers with `ordered_remove`, plus a malloc/free per row. The screen now scrolls by
   moving a window over a ring eight screens tall; scrollback is trimmed 256 rows at a time and
   evicted rows are reused. `src/terminal_scroll_ring.odin`, tests
   `test_ring_scroll_matches_row_copy`, `test_scrollback_trim_keeps_newest_rows`; all 283 tests pass.
4. **Background job memory goes back to the system.** Freed 4 MiB malloc blocks stay in the
   footprint on macOS 27 (64 freed blocks: 282 MB before and after `free`), and
   `malloc_zone_pressure_relief` released 0 bytes. Worker temp arenas now take their blocks from
   `mmap` and `munmap` them on release: a 256 MB worker arena returned the footprint from 538 MB to
   282 MB. How much of the live app's 394 MB "Malloc Large" this removes is not measured yet.

## Where Odin still loses, with hypotheses

- **Memory at rest, 790 MB live vs 14-36 MB headless.** `footprint` on the live app: 394 MB
  Malloc Large (285 MB of it freed but still dirty), 207 MB unmapped graphics, 83 MB IOSurface,
  25 MB IOAccelerator. Hypotheses: freed large blocks from main-thread work (full-state JSON parses
  on every daemon `state` event, about 413 KB each) and worker arenas (fix 4 covers the latter);
  window drawables at 2056x1290 at 2x plus glyph and image atlases; WKWebView tabs. Next step:
  `footprint` before and after fix 4 in the installed app, then a heap snapshot (`heap -s`) of the
  live process.
- **Idle CPU, 14.9 % live.** The usage rescan was about 5.7 % of it (3.4 s per 60 s); fix 2
  removes that. The rest is unexplained. Hypotheses: the 20 fps ambient animation while any agent
  runs (perf log shows 50 ms-paced continuous frames on the home view), the daemon at 2.3 %, and
  the `state` broadcast plus full re-parse on every send. Measure with the app idle and no agent
  running.
- **Terminal throughput, 8x behind Diri 1.0.** Remaining cost is per byte: `term_put_rune` (wide-char
  checks and a 20-byte cell write per character, against 8 bytes in 1.0's core v2), a byte-at-a-time
  state machine without an ASCII run fast path, and blanking a full row per line feed. Beyond parse
  speed, the app parses on the main thread with a 64 KiB-per-frame budget, which caps output at
  about 7.5 MB/s: a 100 MB `cat` takes about 13 s against 0.67 s in 1.0. Moving the parser off the
  main thread (1.0 parses in the Holder/Engine) removes that cap.
- **Metal setup, 31 ms of the 53 ms headless start**, and the first frame 13 ms (font and glyph
  atlas warm-up). Window creation is not in these numbers; the windowed startup probe
  (`DIRI_BENCH_STARTUP`) needs a visible window and was not run.
- **One `claude -p` process per message.** Fine for first word now (95 ms), but every turn pays the
  CLI start (about 100 ms) and each new thread also starts a second `claude -p` for the title.

## Reproduce

All commands run from `diri-odin/`, headless, on synthetic state. Nothing touches
`~/.diri-odin/state.json` or the running daemon (each case uses its own HOME, socket and state).

```sh
# Everything, Odin side (builds a -o:speed binary into <work dir>):
scripts/bench/run_all.sh /tmp/odin-bench /tmp/vt

# Single cases:
python3 scripts/bench/make_states.py /tmp/states /tmp/arena
HOME=/tmp/bench-home ./build/diri-odin --bench long --state /tmp/states/long.json
HOME=/tmp/bench-home ./build/diri-odin --bench typing --state /tmp/states/streams.json --png /tmp/typing.png
scripts/bench/firstword.sh ./build/diri-odin /tmp/fw real   # real Claude CLI, local replay API, dummy key
scripts/bench/firstword.sh ./build/diri-odin /tmp/fw fake   # stand-in CLI: app + daemon path only
./build/diri-odin --bench memattr --state /tmp/states/seeded.json   # reads ~/.claude, writes nothing

# Live app, read-only (pids from pgrep):
python3 scripts/bench/sample_live.py 60 odin-app=<pid> odin-daemon=<pid>

# Diri 1.0 terminal core, same payloads (from diri/, own target dir):
export CARGO_TARGET_DIR=$PWD/target-bench
DIRI_VT_BENCH_WRITE=/tmp/vt cargo bench -p diri-terminal-state --features bench-verify --bench vt_workloads
cargo build --release -p diri-terminal-state --features core-v2 --example core_v2_bench
CORE_V2_ROUNDS=5 $CARGO_TARGET_DIR/release/examples/core_v2_bench /tmp/vt
HOME=/tmp/bench-home ../diri-odin/build/diri-odin --bench vt --dir /tmp/vt
```

`core_v2_bench` reads only `ascii`, `unicode` and `csi`; the other three 1.0 numbers are from
PERF.md. Both sides use a 120x80 screen, payloads repeated to at least 64 MiB and 64 KiB reads.
Odin keeps 2,000 to 2,255 rows of history, 1.0 up to 150,000 rows in 4 MiB, so Odin does less
history work per byte.
