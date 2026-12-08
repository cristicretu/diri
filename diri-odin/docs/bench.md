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
| Memory at rest, app (MB) | not measured by ADEMark; 62-102 packaged window, 394-446 real use (PERF.md) | 18 headless synthetic, 61-69 headless on a copy of the owner's state; live 381 at 22 s, 527 at 10 min, of which 199 graphics and a leak growing ~25 MB/min (fixed below, not yet installed) | super.engineering 119 | **Odin loses (live)** |
| Idle CPU (% of one core) | 0.78 (ADEMark) | headless on the owner's state, 60 s after settling: 0 render requests, **0 timed wakes/s (was 1.9/s)**, 0 frames wanting more. Live 14.9 was measured while in use with an agent running (20 fps spinner); a true-idle live number is still to take | super.engineering 0.16 | Odin likely; unverified live |
| Memory per extra thread (MB) | 2.6 (ADEMark, best of field) | 0.07 app; idle threads keep no agent process | Diri 1.0 2.6 | Odin |
| Memory under load, 5 agents (MB) | not measured | not measured (needs 5 real agent processes) | super.engineering 824 | unknown |
| Terminal parse, ascii (MB/s) | 659 (core v2, re-run here) | **218-231** (83 before this pass, 7 originally) | not in ADEMark | **Odin loses** |
| Terminal parse, unicode (MB/s) | 958 (re-run here) | **104** (93 before, 10 originally) | - | **Odin loses** |
| Terminal parse, csi (MB/s) | 289 (re-run here) | **80** (76 before) | - | **Odin loses** |
| Terminal parse, unique_unicode / images / long escapes (MB/s) | 133 / 5,655 / 27,221 (PERF.md, not re-run) | 264 / 751 / 543 | - | Odin wins unique_unicode; loses images, long escapes |
| `cat` 100 MB in a terminal (s) | 0.667 (PERF.md) | **0.95-0.96** real PTY, visible terminal, 120 Hz frames (was 15.4). The PTY itself caps this machine at 0.76 (`script -q /dev/null cat`). Worst frame 8.3 ms, p95 4.6 ms | - | **Odin loses by 0.3 s** |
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

## Fixed in pass 2

5. **`cat` 100 MB: 15.4 s to 0.95 s** (`--bench cat`: real `/bin/cat` in a PTY, the terminal tab
   selected and drawn, frames on a 120 Hz grid with the main run loop serviced between them).
   Two caps were in the way. The frame parsed at most 64 KiB, so output ran at 64 KiB x 120 fps;
   and the PTY was drained on the main queue, so `cat` (1 KiB kernel buffer) stalled whenever the
   main thread was busy. A background serial queue now drains every watched PTY into its buffer
   (`os_unfair_lock`, 4 MiB back-pressure cap as before, buffer freed once drained after a
   burst), and the frame parses for up to 5 ms in 64 KiB slices, shared by all terminals
   (`TERM_PARSE_BUDGET_MS`, `src/terminal_pty_read.odin`), then asks for the next frame. Input
   waits at most one frame. A watched fd is never read directly any more (that would reorder
   bytes against the background drain).
6. **Terminal parse, ascii 83 to 218-231 MB/s.** Printable ASCII runs skip the per-byte state
   machine and are written a row segment at a time, wide-char orphans cleared only at the segment
   edges (`src/terminal_ascii_run.odin`, test `test_ascii_run_matches_per_rune` against the
   per-rune path on 400 random screens). Row blanking and run writes use doubling `memmove`
   fills instead of a loop of 20-byte stores, which was the top self cost of a line feed.
7. **Leak: 4 MiB per retired worker thread, ~105 MB in the live app's first 4 minutes.** `leaks`
   on the live app: 25 to 32 root leaks of 4,210,688 bytes. Reproduced headless with a copy of
   the owner's state (`--bench soak`: 3 leaks in 90 s, 7 in 120 s) and traced under lldb: each
   block is one of core:os's private thread-local scratch arenas (used by `os.get_env`,
   `os.exists`, `os.process_exec`; the leaked block held the cstring `HOME`). Odin threads free
   them at exit, GCD workers never do. Background jobs now run `runtime.run_thread_local_cleaners`
   when they finish (`diri_bg_temp_detach`): 0 leaks in a 120 s soak. Headless footprint is 69 MB
   against 61.5 MB without the fix, because a freed block is re-zeroed when reused; that cost is
   bounded by the number of concurrent jobs, while the leak grew without bound.
8. **Idle wakeups: 1.9/s to 0.** After settling, the only wake left in an idle app with real
   state was the caret blink (lldb on `diri_os_request_render_after`: 57 of 57 from
   `caret_frame_end`). The caret now blinks for 10.6 s after the last input or caret move, then
   stays visible and asks for no frames until the next input (test
   `test_caret_settles_visible_and_stops_waking`).
9. **Wrapped text is cached.** A sample of the live app (5 s, in use) spent most of the frame in
   CoreText under `wrap_text_lines`: it shapes a prefix per word, and text over 128 bytes is not
   in the shaped-line cache. Wrap results are now cached per text, width, size and style on the
   main thread (`src/wrap_cache.odin`). Headless on the owner's state the idle frame goes from
   0.55 to 0.45 ms p50 (1280x800, one thread); the live window is larger and was not re-measured.

## Where Odin still loses, with hypotheses

- **Graphics memory, 199 MB live**, identical across three launches and not growing:
  "owned physical footprint (unmapped) (graphics)", 24 regions of 8 MB plus small ones, none of
  it Odin's own Metal objects (atlases and the quad buffer are the 25 MB mapped IOAccelerator; the
  two 4112x2580 drawables are the 83 MB IOSurface). Headless runs have none of it. Diri 1.0 (GPUI,
  also behind an `NSVisualEffectView`) shows 258 MB in the same category; Ghostty shows 2 MB.
  Hypothesis: the behind-window glass (`NSVisualEffectView`, `HUDWindow` material) over a
  full-window transparent layer, whose compositor buffers are charged to the app. Test: launch
  once with the effect view replaced by an opaque background and compare `footprint`; this
  needs a visible window, so it was not run here.
- **Terminal throughput, 3x behind Diri 1.0 on ascii.** Each line feed still copies a full
  120-cell row (2.4 KB) into scrollback and blanks one; 1.0's cells are 8 bytes against Odin's 20.
  Dropping scrollback entirely only reached 344 MB/s, so the cell size is the limit. Storing
  trimmed scrollback rows was tried and was slower (187 MB/s): the trailing-blank scan and
  resizing pooled rows cost more than the copy saved.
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

# Real PTY `cat` (absolute path; the file is any 100 MB text file):
HOME=/tmp/bench-home ./build/diri-odin --bench cat --state /tmp/states/seeded.json --dir /tmp/cat100.txt
# Idle wakes and leaks on a copy of the real state (never the live ~/.diri-odin):
# hosts.json is left out so the copy does not open SSH links to remote hosts (the numbers above
# were taken with it in, one remote link open).
rsync -a --exclude worktrees --exclude perf --exclude daemon.sock --exclude hosts.json ~/.diri-odin/ /tmp/realhome/.diri-odin/
HOME=/tmp/realhome ./build/diri-odin --bench soak --secs 70 --state /tmp/realhome/.diri-odin/state.json --hold 60 &
leaks <pid printed on stderr>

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
