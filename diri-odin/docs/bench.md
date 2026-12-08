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
| Terminal parse, ascii (MB/s) | 562 (core v2, re-run in round 3) | **973-1,020** (218-231 in pass 2) | not in ADEMark | **Odin** |
| Terminal parse, unicode (MB/s) | 709 (re-run in round 3) | **485-512** (104 in pass 2) | - | **Odin loses** |
| Terminal parse, csi (MB/s) | 264 (re-run in round 3) | **220-250** (80 in pass 2) | - | **Odin loses, within noise to 17 %** |
| Terminal parse, unique_unicode / images / long escapes (MB/s) | 120 / 5,304 / 25,110 (re-run in round 3) | **1,405-1,517 / 25,439 / 25,428** | - | Odin wins unique_unicode and images; ties long escapes |
| `cat` 100 MB, the app's real path (s) | 0.67-0.82 (catbench, Holder path, 160x50, interleaved) | **0.65-0.75** through the daemon terminal, pane drawn at 120 Hz (was 1.6-3.6). Bare PTY floor here: 0.65-0.70 | - | **Odin wins on logs, ties on plain ascii** |
| Live frame pacing (owner's perf log, 540 windows of 10 s) | - | interval p50 8.34 ms in the median window, 50 ms in the worst 10 % of windows; CPU work p95 1.67 ms | - | being fixed on odin/perf-scroll |

ADEMark rows not covered: chat locks (C3: Diri 1.0 had 13, best 0), leak rate, agent-killed and
network-cut recovery. They need real agent work and are left for the harness phase.

## ADEMark scorecard

ADEMark 2nd edition (ademark.dev, re-read 2026-12-08): tests A1-A12 speed and weight, B1-B4
tokens, C1-C6 orchestration, no overall score. Its harness needs a dedicated macOS user, sudo
(`purge`), a front window, Screen Recording and OCR, so it cannot run here. Odin's column is the
closest headless equivalent from this file; each differs from ADEMark as noted. "Likely" means
Odin's headless number is far enough ahead that the on-screen costs ADEMark adds (8-25 ms of
refresh and present, window creation) would not change the result, but it is not measured on
screen.

| Test | Best competitor | Diri 1.0 | Odin (headless equivalent) | Result |
|---|---|---|---|---|
| A1 cold start (s) | Bare CLI 0.77; super.engineering 1.50 | 3.01 | 0.053 exec to first frame, no window | likely win |
| A2 relaunch (s) | Bare CLI 0.33; super.engineering 0.57 | 0.63 | 0.053, same path | likely win |
| A3 new thread (ms) | Emdash 166 | 505 | 0.015 to a focused composer | likely win |
| A4 first word, total (ms) | Orca 244 | 249 | 95 with the real Claude CLI against a local replay API | likely win |
| A5 app memory at rest (MB) | Zeron 118 | not reported | 17-69 headless; live 381 with 199 MB of window graphics | **lose live** |
| A6 idle CPU, front (%) | super.engineering 0.16 | 0.78 | 0 timed wakes, 0 frames wanting more (headless) | likely win, unmeasured live |
| A6 idle CPU, covered (%) | Bare CLI 0.039 | 0.24 | same as above | likely win, unmeasured live |
| A7 memory under load, p95 (MB) | super.engineering 824 | not reported | not measured (needs 5 real agents) | unknown |
| A8 typing p95 while streaming (ms) | Paseo 45 | 57 | 0.47 key frame p95, app side only | likely win |
| A9 memory left with no sessions (MB) | several at 0 | 56 | idle threads keep no agent process; not measured as ADEMark does | unknown |
| A10 memory per thread (MB) | Diri 1.0 2.6 (best) | 2.6 | 0.07 app side; a terminal thread adds its daemon copy (2.9 MB of full history) | win for chat threads |
| A11 open long thread (ms) | super.engineering 59 | 141 | 42 cold, 27 warm | likely win |
| A11 scroll frames over 33 ms | 2 (bb, Cloudroom) | 3 | 0 of 100 over 8.3 ms | likely win |
| B1 tokens to say hello | Paseo 19.5K | 36.7K | not measured | unknown |
| B2 tool-definition tokens | Cloudroom 7.1K | 18.6K | not measured | unknown |
| B3 tokens for a real prompt | Paseo 67K | 164K | not measured | unknown |
| C1 time to green (min) | Cloudroom 2.8 | not reported | not measured | unknown |
| Terminal `cat` 100 MB (s), not in ADEMark | - | 0.67-0.82 | 0.65-0.75 | win / tie |

What blocks the rest:

- **A5 live memory**: 199 MB is window graphics charged to the app (see "Where Odin still
  loses"); measuring or fixing it needs a visible window.
- **A6 live idle CPU** and **A9**: the installed app is an older build, and this pass installs
  nothing; they need the new build installed and 60 s of a covered, untouched window.
- **B1-B3**: Odin sends each message through `claude -p` with its MCP config; the tokens are what
  Claude Code sends plus Odin's injected tools and prompt. Measuring them needs the replay API to
  log request sizes for a hello, the tool list and ADEMark's real prompt. Not done in this pass.
- **A7, C1**: need real agents doing real work.
- **Ghostty, iTerm, Warp, Terminal.app**: Ghostty and Terminal.app are installed, iTerm and Warp
  are not. None of them can draw without a window on screen, so no comparison was run.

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

## Idle

The installed app (one window, no input) was measured read-only: `top` (its IDLEW column is a
running total since launch, about 1,560 after 30 min, not a rate) and `sample <pid> 5` taken
only when the 5 s sample held no input handler (`keyDown`, mouse, scroll). With the window
focused and nothing running it sat at 0-1 % CPU. The 3-29 % input-free samples had two causes:

| Cause | Seen in the input-free samples | Fix |
|---|---|---|
| `os.process_exec` waits by polling both pipes with a zero timeout in a loop: a background `gh`, `git diff` or `git status` (workspace card, PR tracking, diff pane) spins for as long as the command runs | a worker in `os.pipe_has_data` for 2,886 ms of a 3.2 s sample (29 % CPU) and 1,061 ms of a 5 s one (8.7 %): most of both | `proc_exec` (`src/proc_exec.odin`) blocks in `poll()` and reads 64 KiB at a time; all 23 call sites use it |
| An agent working with no output: the live steps label pulsed, the reply logo breathed and "Thinking · 4s" ran on the 20 Hz animation clock, so the whole window redrew 20 times a second for a counter that changes once a second | the remaining 84-100 ms per 5 s (`onLink` with no input) | steady label and logo; seconds labels ask for one redraw at the next wall-clock second (`src/idle_ticks.odin`). Working marks were already Core Animation |

Sidebar ages ("5m", "3h") now also ask for one redraw when their text turns over, instead of
waiting for an unrelated frame. Nothing else woke an idle window: the caret stops blinking
10.6 s after input, covered windows get no timed wakes.

Method: `src/idle_probe.odin` runs `app_frame` under the window's scheduling rules without a
window: a frame only when the previous one asked for animation, a render request or timed wake
came, or the daemon socket or a PTY had data; focus and occlusion are switches. It counts frames
by trigger, the wakes the app asked for, process and frame-thread CPU, main run loop wakeups and
the kernel's idle/interrupt wakeups (`proc_pid_rusage`).

Fixture (tests `test_idle_app_draws_nothing_once_settled`, `test_idle_working_thread_ticks_once_a_second`:
3 projects, 9 threads, 1280x800, caret settled, 2.5 s counted after 1.5 s):

| | Before frames/s | After frames/s | Frame-thread CPU before → after |
|---|---|---|---|
| idle, focused / unfocused / covered | 0 / 0 / 0 | 0 / 0 / 0 | 0.001 % |
| one thread working on screen, no output | 20.0 | 0.8 (one per second) | 0.320 % → 0.037 % |
| the same, covered | 0 | 0 | 0.001 % |

The headless frame is 0.15 ms; the live window's is about 1-1.5 ms plus presenting, and any
frame keeps the driver's 193 MB alive (round 5), so the live saving is larger than the fixture's.

`proc_exec` against `os.process_exec`, same commands, CPU of the calling thread (-o:speed):

| Command | os.process_exec | proc_exec |
|---|---|---|
| `sleep 1` | 282 ms CPU | 0.5 ms |
| `git log -3000 --stat` (371 KB out, 0.25 s) | 72 ms | 1.6 ms |

A copy of the owner's state with its own daemon (`--bench idlewake`, 20 s per view, after a
10 s settle; hosts.json and events.json left out): before and after both 0-0.15 frames/s,
0-0.4 % CPU, under 0.5 main run loop wakeups/s and under 2 kernel wakeups/s, in all three
views. The idle app with nothing running was already quiet; what remained were the two causes
above, which need a running agent or a background command.

```sh
H=/tmp/realhome   # rsync a copy as in Reproduce, then drop hosts.json, remote-sessions.json, events.json
HOME=$H ./build/diri-odin --daemon --sock $H/d.sock --state $H/.diri-odin/state.json &
HOME=$H ./build/diri-odin --bench idlewake --sock $H/d.sock --state $H/.diri-odin/state.json --secs 20
```

## Round 5: the 199 MB, a spinner Odin doesn't draw, partial redraws

### The 199 MB is held only while frames run

Ghostty showed 2 MB in this category in round 2 because it was idle when measured. Every variant
below shows the same allocation right after one render pass (no window), and all of it
gone 1-1.5 s later (`scripts/bench/metal_driver_mem.m` and the probes listed with it):

| Variant | Right after a pass | 1.5 s idle |
|---|---|---|
| device + queue + texture, no pass | 0 | - |
| one 64x64 clear pass into a private texture | 193 MB | 0.7 MB |
| the same on the "low power" device (an M4 Max has one GPU, so it's the same device) | 193 MB | 0.7 MB |
| a CAMetalLayer drawable, framebufferOnly on, no transaction | 193 MB | 0.6 MB |
| a CAMetalLayer drawable, framebufferOnly off, presentsWithTransaction, no drawable timeout, 3 drawables | 193 MB | 0.6 MB |
| memoryless target, store action don't-care | 193 MB | 0.6 MB |
| a compute pass writing 4112x2580 | 178 MB | - |
| a pass every 0.5 s, 1 s or 2 s | 185-193 MB, never released | - |

No pipeline, shader or texture of ours is involved: the first variant with a pass has none.
Odin's shaders are a precompiled metallib loaded with `newLibraryWithData` (no runtime
compile). No setting brings it under 20 MB while frames run. The only cut is to stop drawing,
so the remaining work is about frames.

### Working marks run in Core Animation

A running agent's sidebar mark (the 3x3 matrix loader) kept the whole window drawing at 20 Hz,
and so kept the 193 MB. Each frame now records where loaders were drawn
(`src/ca_marks.odin`). A loader that nothing later in the frame covers, that sits inside its
clip and outside scroll-edge fades, and that isn't in a frame that is moving anyway (springs,
scrolling) is handed to the window: its quads are made transparent and a nine-dot layer above
the Metal surface runs the same animation (same curve, period and phase clock) in the window
server (`diri_os_marks_set`, `platform_macos.m`). A covered, clipped or moving loader is drawn
by frames as before, and taken over once things settle. A thread's "thinking" state also no
longer keeps frames running when that thread isn't on screen.

An offscreen probe window running the same Core Animation spinner for 5 s used 0.3 ms of the
app's CPU, made 0 context switches and showed no driver memory.

`--bench working` (2 agents running, an idle thread shown, no output):

| Working marks drawn by | Frames/s | Frame CPU/s |
|---|---|---|
| frames (before) | 20 | 0.26 ms |
| Core Animation | **0.3** (the first frame only) | 0.00 ms |

Test: `test_ca_marks_host_uncovered_loaders_only`.

### Partial redraws: measured, not adopted

`--bench partial`, the streaming thread shown, 1,010 quads, a 2560x1600 target:

| | GPU per frame | App CPU per frame |
|---|---|---|
| full redraw | 0.66 ms | 0.045 ms |
| scissor over the streaming reply (60 % x 320 pt) | 0.065 ms | 0.045 ms (unchanged) |

The GPU work drops 10x, but the app's CPU doesn't change: Odin builds the whole draw list every
frame (immediate mode), and that, not the GPU, is the frame's CPU. And a partial frame needs the
rest of the window kept between frames. CAMetalLayer doesn't keep a drawable's contents, so that
means a persistent full-size canvas copied to each drawable: +42 MB at 4112x2580 for about 1 ms
of GPU per streaming frame. With memory the target, it was not built. Every frame, partial or
not, keeps the driver's 193 MB, so it wouldn't help the memory either.

### Where the live app should land (to be measured on the installed build)

| | Before (live) | Expected |
|---|---|---|
| At rest, no agent running | 525 MB | ~200 MB a second after the last frame: 83 MB drawables, 47 MB small malloc, 25 MB Metal objects, the rest code and data |
| Agents running, none on screen | 525 MB, 20 Hz frames | the same ~200 MB, 0 frames |
| An agent streaming into the shown thread | 525 MB | ~400 MB (the driver's 193 MB returns while frames run), at most 60 Hz |

Under 150 MB at rest would need the 83 MB of drawables gone while idle. That isn't possible with
CAMetalLayer, which keeps both drawables while the layer is on screen.

## Round 4: where the live app's 525 MB goes, and CPU while agents stream

The owner's running app (an older build), one window of 2056x1290 pt (4112x2580 px), 2 agents
streaming in background threads: 525-575 MB footprint, 18.6 % CPU. Every bucket was attributed
read-only (`footprint`, `vmmap`, `heap`, `leaks --referenceTree`, `sample`; nothing paused or
signalled) and reproduced offscreen where possible.

| Bucket | Live | What it is | Cut |
|---|---|---|---|
| Unmapped graphics | 199 MB, 35 regions | Not Odin's textures. The GPU driver allocates ~193 MB for any process the moment it encodes its first render or compute pass, and frees it about 1 s after the GPU goes idle. A 30-line Metal program with no window and one 16x16 render pass shows 193 MB in the same category; `MTLDevice.currentAllocatedSize` says 0.9 MB. It does not depend on window size, drawable count, glass, queue depth or pass type, and comes back on the next pass (`scripts/bench/metal_driver_mem.m`). An offscreen window with and without the glass effect view gives the same 199 MB, 35 regions as the live app. | Only by not rendering: the app has to go 1 s without a frame. Below: background streaming no longer draws, so with no agent running the 199 MB is returned after a second. While an agent runs, the sidebar spinner draws at 20 Hz and keeps it. |
| IOSurface | 83 MB, 5 regions | The two CAMetalLayer drawables, 4112x2580 BGRA, 41.7 MB each. `maximumDrawableCount` is already 2, the minimum CAMetalLayer accepts (1 throws). | None this round; see below. |
| Malloc Large | 134 MB, 25 regions | 125 MB is two cached diffs: `leaks --referenceTree` roots 67.2 MB and 58.1 MB at `g_diff_cache` (blocks of 24, 17, 16, 13 and 12 MB: patch text, one 48-byte `Diff_Line` per line, syntax spans). Focusing a thread prefetches its uncommitted, turn and branch diffs so Changes opens at once, and up to 8 results stayed forever. The rest is 8 thread-local core:os scratch arenas of 4 MB (mostly untouched). | **Fixed**: results the Changes view is not showing share a 24 MB budget, least recently used first; the shown one is never dropped. On the live state this frees ~100-125 MB. |
| IOAccelerator | 25 MB | Odin's own shared Metal objects: 16 MB image atlas (2048x2048 RGBA), 4 MB glyph atlas, quad buffer. | Not cut: the image atlas is created on the first image and reused. |

### CPU while agents stream

`sample` on the live app (between bursts) shows only idle waits, so the cause was reproduced
headless with `--bench stream`: two threads receive 40 tokens a second each, frames follow the
window's rules (a frame when the daemon sent something, coalesced to one per 15 ms, plus
animation frames at the rate the last frame asked for).

| Shown thread | Before: frames/s | After: frames/s |
|---|---|---|
| a thread that isn't streaming | 40 (every daemon burst) | **0** (the live app adds the 20 Hz spinner while an agent runs) |
| one of the streaming threads | 46 (37 data + 9 spinner) | 46, at most 60 |

1. **Background streaming no longer draws.** The daemon socket's read source used to wake a full
   frame (layout, draw list, Metal encode, present of the whole 4112x2580 window) for every burst,
   up to ~66 a second, whichever thread the text was for. Now the source runs
   `app_daemon_pump` (`src/client_pump.odin`) on the main thread: it applies the lines to the
   store as the frame did and asks for a frame only when something on screen changed. Text
   streaming into a thread that isn't shown changes nothing there. Every other event (state,
   done, steps, approvals, a lost connection) still draws, as does home. Test:
   `test_poll_flags_only_on_screen_changes`.
2. **Streamed data renders at 60 Hz at most.** A data frame used to raise the display link to
   the display's full 120 Hz like input does. Data frames now ask for 60 Hz and are coalesced to
   one per 16.7 ms. Keys, scroll and pointer still render at the full rate, and so does a
   terminal's echo within 250 ms of a key.
3. **One main-queue wake per burst of render requests** instead of one per request (PTY drain
   and worker threads can ask thousands of times a second).
4. The daemon line reader scanned the receive buffer from the start and shifted it once per
   line (quadratic in a burst); it now scans once and shifts once.

Partial redraws (repainting only the rows that changed) were not done: Odin draws the whole
window as one immediate-mode pass into a `framebufferOnly` drawable, so a partial frame needs
the previous drawable's contents kept and copied. That is the next step for the visible
streaming thread, together with a spinner Core Animation draws on its own, which would let the
app go fully idle (0 frames, and the 199 MB returned) while agents run. Neither the 83 MB of
drawables nor the spinner were changed in this round.

The coordinator's live re-measure on the installed build is the check for all of the above;
nothing here was measured on screen.

## Round 3: 8-byte cells and the real terminal path

Same machine, other agents building. Odin numbers are medians of the payload repeats
(`--bench vt`) or single runs listed as ranges; Diri 1.0 was re-run interleaved with Odin.

### Terminal parse (MB/s, 120x80, 64 KiB reads)

| Workload | Diri 1.0 core v2 | Odin pass 2 | Odin round 3 | |
|---|---|---|---|---|
| ascii | 562 | 218-231 | **973-1,020** | Odin 1.7x |
| unicode | 709 | 104 | **485-512** | 1.0 wins |
| unique_unicode | 120 | 264 | **1,405-1,517** | Odin 12x |
| csi | 264 | 80 | **220-250** | 1.0 wins narrowly |
| images | 5,304 | 751 | **25,439** | Odin 4.8x |
| long_escape_codes | 25,110 | 543 | **25,428** | tie |

What changed:

1. **8-byte cells** (`src/terminal_style.odin`). A cell is a codepoint, a 16-bit style id and 16
   bits of hyperlink id plus the two wide-character halves. Colors, flags and underline live once
   per distinct combination in a per-session style table (16 B entries, open addressing, two
   multiplies per hash; ids no cell uses are reclaimed when the table reaches 65,535). The pen
   stays expanded and is interned only when a cell is written. A scrolled 160-column row is
   1.3 KB instead of 3.2 KB; 2,255 rows of history are 2.9 MB instead of 7.2 MB per terminal
   (computed from the cell size), on each side of the daemon socket.
2. **No per-byte branches on text.** Printable ASCII is found 16 bytes at a time with SIMD and
   stored as 8-byte words; UTF-8 text runs are decoded inline with a 2-bit width table
   (32 KB, below U+20000) instead of range searches; CSI parameters, OSC and DCS bodies are
   copied in bulk up to the next terminator (SIMD scan for BEL, ESC, CAN, SUB); a scrolled row is
   trimmed of trailing blanks with an 8-lane compare before it goes to scrollback.
3. Tests: `test_text_run_matches_per_rune` (600 random screens, sequences split across reads),
   `test_rune_width_table_matches_ranges` (every code point below U+30000),
   `test_style_table_interns_and_reclaims`, `test_short_scrollback_rows_read_as_full_width`. All
   431 tests pass, as do the `dterm_e2e.py` daemon checks.

Unicode still loses: the remaining cost is the per-codepoint width lookup and wide-pair handling
in `term_put_text_run`; 1.0 caches shaped clusters per row. csi is within run-to-run noise on
some runs and 17 % behind on others.

### `cat` 100 MB through the app's real path

Since terminals moved into the daemon (term-persist2), the app no longer reads a PTY: the daemon
reads it, parses its own copy, and forwards the bytes over `<sock>.term`. The bench2 harness
(`--bench cat`) still timed the old in-app PTY, which is why it reported 0.95 s while the app did
1.6-3.6 s. `--bench catd` now times the real path: `/bin/cat <file>` in a daemon terminal (the
daemon's terminal thread runs in the bench process), the pane attached through
`dterm_client_attach` with the platform watch on its socket, selected and drawn by `app_frame`
on a 120 Hz grid, until the pane has parsed the Exit frame, which follows every byte. It also
checks the file's last line is on the pane's screen.

| 100 MB file, 160x50 | Diri 1.0 catbench | Odin before | Odin after |
|---|---|---|---|
| plain ascii lines | 0.67-0.82 s | 1.60 s | **0.68-0.75 s** |
| colored log (biglog) | 0.72-0.85 s | 2.1-3.6 s | **0.65-0.70 s** |

One ascii run of 13 took 2.97 s (the first after a rebuild); it did not repeat.

The gap was in the daemon, not the parse:

- It read 1 KiB per turn of its whole loop (poll of every fd, accept, wake pipe). A macOS PTY
  hands over about 1 KiB per read and `cat` sleeps until that read, so every kilobyte paid a
  full loop. It now stays on a streaming PTY and, after four full reads in a row, sleeps in
  `read()` itself, which the writer wakes directly (C microbenchmark on this Mac: blocking reads
  0.65-0.70 s, poll + read 0.79-0.82 s, GCD read source 0.86-0.88 s). A guard thread interrupts a
  read that waits more than 2 ms (SIGURG, no restart); it sleeps in `pthread_cond_wait` whenever
  nothing streams, so idle wakeups stay at zero (`diri_fd_read_stream`, `src/daemon_posix.c`).
- The daemon's second parse is off the critical path: each kilobyte is parsed right after it is
  read, while `cat` refills the queue, and the app gets 16 KiB Data frames instead of one per
  read. Its CPU cost is the parse itself (ascii about 0.1 s of one core per 100 MB); at rest it
  costs nothing.
- Replies to terminal queries are written nonblocking even while the PTY is in blocking mode, so
  a program that never reads its input cannot wedge the daemon's thread.
- Input stays responsive during a flood: `dterm_e2e.py` measures input-to-PTY p95 1.48 ms during
  `cat` (each streaming turn is capped at 256 KiB).

The in-app PTY path (`--bench cat`, still used when no daemon is running) gets the same streaming
read from a reader thread in `platform_macos.m`: 0.77-0.82 s at 120x40.

### Parser API change (for term-persist and anyone reading cells)

`Term_Cell` no longer has `fg`, `bg`, `ul_color`, `flags` or `ul_style`. Read attributes with
`term_cell_attrs(ts, c)` (a `Term_Style` with the wide flags folded back into `flags`), write
them with `c.style = term_style_intern(ts, style)`, and use `c.wide_lead`, `c.wide_cont` and
`c.link_id` directly. Style ids are per session: moving cells to another session goes through
`term_cell_attrs` and `term_style_intern`, as the dterm snapshot codec now does (its wire format
is unchanged). The pen fields (`pen_fg` and so on) are unchanged.

### Idle CPU and memory

Headless on seeded state, this build against the pre-round-3 build: 0 frames wanting more at
rest, idle frame 0.012 ms p50 both; app footprint with 5 threads 17.42 MB against 17.41 MB.
The installed app is an older build and was not replaced (no installs from this pass), so no new
live number. The 199 MB of graphics memory only exists with a window on screen; it was not
re-measured.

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
- **Terminal parse, unicode and csi** (see round 3).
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

# `cat` through the daemon terminal, the app's real path (absolute path to any 100 MB file):
HOME=/tmp/bench-home ./build/diri-odin --bench catd --state /tmp/states/seeded.json --dir /tmp/cat100.txt
# Old in-app PTY path (used when no daemon runs):
HOME=/tmp/bench-home ./build/diri-odin --bench cat --state /tmp/states/seeded.json --dir /tmp/cat100.txt
# Diri 1.0, same file (from diri/):
DIRI_HOLDER_BIN=$PWD/target-bench/release/diri-holder target-bench/release/examples/catbench /tmp/cat100.txt 160 50 1
# Idle wakes and leaks on a copy of the real state (never the live ~/.diri-odin):
# hosts.json is left out so the copy does not open SSH links to remote hosts (the numbers above
# were taken with it in, one remote link open).
rsync -a --exclude worktrees --exclude perf --exclude daemon.sock --exclude hosts.json ~/.diri-odin/ /tmp/realhome/.diri-odin/
HOME=/tmp/realhome ./build/diri-odin --bench soak --secs 70 --state /tmp/realhome/.diri-odin/state.json --hold 60 &
leaks <pid printed on stderr>

# Frames with agents running off screen, and partial-redraw GPU cost:
HOME=/tmp/bench-home ./build/diri-odin --bench working --state /tmp/states/streams.json
HOME=/tmp/bench-home ./build/diri-odin --bench partial --state /tmp/states/streams.json
# Stream pacing (frames the window would draw while two agents stream):
HOME=/tmp/bench-home ./build/diri-odin --bench stream --state /tmp/states/streams.json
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
