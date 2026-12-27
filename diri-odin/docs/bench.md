# Diri Odin benchmarks

Measured 2026-12-08 on an Apple M4 Max (14 cores, macOS 27.0.1), with other agents building on the
same machine. Diri 1.0 and other apps' numbers come from two places:

- **ADEMark** (ademark.dev, repo `zqkra/ademark`), 2nd edition, measured 3 to 5 December 2026 on an
  Apple M5 Pro cloud Mac (macOS 26, 60 Hz display). ADEMark's "Diri" row is Diri 1.0 (Rust + GPUI,
  `/Applications/diri.app`, profile `bench/adapters/profiles/diri.json`). It times keystroke to
  pixel from screen recordings, counts every process the app starts (agents included), and uses a
  replay server instead of the model. Tokens and reliability are under "Tokens" and "When an agent
  or the app stops" (2026-12-11).
- **Diri 1.0's own benches** (`diri/PERF.md`, `diri/crates/*/examples`, `benches`, at the `v0.12.0` tag). The terminal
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

| Metric | Diri 1.0 | Diri Odin | Best other app (ADEMark) | Winner |
|---|---|---|---|---|
| Cold start, launch to typing (s) | 3.01 (ADEMark) | 0.053 exec to first frame, headless; window creation not included | 1.50 (Bare CLI 0.77) | Odin likely; unverified on screen |
| Relaunch (s) | 0.63 (ADEMark) | same path as cold start, 0.053 headless | 0.57 (Bare CLI 0.33) | Odin likely; unverified |
| New thread, action to typing (ms) | 505 (ADEMark) | 0.015 first frame, composer focused 10/10 | 166 | Odin likely |
| First word, Enter to first token (ms) | 249 (ADEMark) | **95** (real Claude CLI, local replay API); was 3,100 before the MCP fix below. 5.8 with a stand-in CLI | 244 | Odin likely |
| Typing lag p95 while 5 agents stream (ms) | 57 (ADEMark); 2.0-3.3 key-to-GPU headless (PERF.md) | 0.47 key frame p95, 0.40 stream frame p95 | 45 | Odin likely |
| Long thread, open 2,000 messages (ms) | 141 (ADEMark) | 42 cold, 27 warm (all frames to settled) | 59 | Odin likely |
| Long thread, scroll frames over 8.3 ms | not published | 0 of 100 (p95 0.34 ms) | not published | - |
| Memory at rest, app (MB) | not measured by ADEMark; 62-102 packaged window, 394-446 real use (PERF.md) | 18 headless synthetic, 61-69 headless on a copy of the owner's state; live 381 at 22 s, 527 at 10 min, of which 199 graphics and a leak growing ~25 MB/min (fixed below, not yet installed) | 119 | **Odin loses (live)** |
| Idle CPU (% of one core) | 0.78 (ADEMark) | headless on the owner's state, 60 s after settling: 0 render requests, **0 timed wakes/s (was 1.9/s)**, 0 frames wanting more. Live 14.9 was measured while in use with an agent running (20 fps spinner); a true-idle live number is still to take | 0.16 | Odin likely; unverified live |
| Memory per extra thread (MB) | 2.6 (ADEMark, best of field) | 0.07 app; idle threads keep no agent process | Diri 1.0 2.6 | Odin |
| Memory under load, 5 agents (MB) | not measured | not measured (needs 5 real agent processes) | 824 | unknown |
| Terminal parse, ascii (MB/s) | 562 (core v2, re-run in round 3) | **973-1,020** (218-231 in pass 2) | not in ADEMark | **Odin** |
| Terminal parse, unicode (MB/s) | 709 (re-run in round 3) | **485-512** (104 in pass 2) | - | **Odin loses** |
| Terminal parse, csi (MB/s) | 264 (re-run in round 3) | **220-250** (80 in pass 2) | - | **Odin loses, within noise to 17 %** |
| Terminal parse, unique_unicode / images / long escapes (MB/s) | 120 / 5,304 / 25,110 (re-run in round 3) | **1,405-1,517 / 25,439 / 25,428** | - | Odin wins unique_unicode and images; ties long escapes |
| `cat` 100 MB, the app's real path (s) | 0.67-0.82 (catbench, Holder path, 160x50, interleaved) | **0.65-0.75** through the daemon terminal, pane drawn at 120 Hz (was 1.6-3.6). Bare PTY floor here: 0.65-0.70 | - | **Odin wins on logs, ties on plain ascii** |
| Live frame pacing (owner's perf log, 540 windows of 10 s) | - | interval p50 8.34 ms in the median window, 50 ms in the worst 10 % of windows; CPU work p95 1.67 ms | - | being fixed on odin/perf-scroll |

This table is from 2026-12-08. "ADEMark scorecard" below is newer and covers every ADEMark test.

## Memory and CPU with 205 chats (2026-12-22)

The owner's app (2.0.17, one 2056x1290 pt window, 205 chats, three working) had a footprint of 679 MB and a
peak of 984 MB. Read-only `footprint`, `heap`, `leaks --referenceTree` and `sample`, with the
release's own symbols, named what this round cut. M4 Max, headless, built `-o:speed`:

| | Before | After |
|---|---|---|
| Image atlas, one icon drawn by the GPU, 3 s at rest | 95.7 MB | 35.2 MB |
| App on a private daemon, 5 MB state of 205 chats (5 paired runs) | 55-57 MB | 47-48 MB |
| `--bench stream`, streaming chat, 205 chats, main-thread CPU (6 interleaved runs) | 21.8 ms/s | 13.1 ms/s |
| `--bench hotpath`, still frame, 40 / 200 / 800 sessions | 0.041 / 0.106 / 0.345 ms | 0.038 / 0.059 / 0.133 ms |

- The Mac's image atlas was 4096x4096 (64 MB) from the first image. It starts at 1024 and doubles
  when full, as on Linux and Windows. An atlas that fills still reaches 64 MB.
- The window's scratch arena takes pages, as the daemon's does: `malloc` kept every freed block.
- The daemon client's receive buffer (16 MB live, grown by the first snapshot) is let go once read.
- A closed Changes pane no longer pins a diff past the 24 MB budget (diff_cache_budget.odin).
- The read-aloud tracker held 128 chats. With more, every chat missed on every frame and moved
  12 KB, and no reply was ever read aloud.

Not cut: about 225 MB of GPU driver memory while frames run (round 5) and 83 MB of drawables. The
saving on the owner's live window is not measured yet.

## On screen (2026-12-11)

`scripts/bench/window.py` drives "Diri Bench.app", a separate copy with a real window, and times each
frame by when the display showed it (`CAMetalDrawable.presentedTime`). M4 Max, built-in 120 Hz screen,
other agents running. These are not ADEMark's method (screen recordings on another Mac), so no verdict
below changes to "proven".

| On the built-in 120 Hz screen | Result |
|---|---|
| Process start to the first frame handed to the display | 70-85 ms |
| Key to the display showing the letter, p50 / p95 | 21-24 / 25 ms; 24 / 29 ms with five chats streaming |
| Scrolling a 2,000-message chat | 120 fps, every interval 8.33 ms |
| Scrolling while five chats stream | 120 fps, every interval 8.33 ms |
| A tour of 28 real chats: open each, scroll both ways (3,400 frames) | 12-14 late frames; app work over 8.3 ms in about one frame |
| Opening a chat, key to first frame / to the end of its animation | 20-32 / about 200 ms |
| Sidebar, palette, settings and split animations | 120 fps |
| Resizing the window | about 1 ms of app work per frame |
| At rest | 0 frames, 0.01-0.06 % of a core, 128-132 MB |
| Five chats streaming, one on screen | 17 frames/s (as often as text arrives), 4-5 % of a core, 350-360 MB |
| A chat waiting for its reply / 12 of them | 1 frame/s, 0.2-0.3 % of a core |
| The same 12 with the palette open | 0.2-0.6 % of a core (13 % when the marks were drawn by frames) |
| A hidden terminal printing 50 lines a second | 2.5-5 frames/s (was 31) |

What to know when reading them:

- About 25 ms from key to glass is the floor for a composited window here: a frame started at a refresh
  shows two refreshes later. A third drawable and presenting inside a transaction didn't lower it.
- While anything draws, the footprint reads 320-360 MB. About 190 MB of that is the Metal driver's: an
  app that draws one rectangle reads 235 MB too, until two seconds after its last frame.
- An external 60 Hz monitor shows 60 fps whatever the app does.
- macOS gives no presented time for the first frame of a launch or after a long rest, nor for frames of
  a window being resized. A picture of the window shows those frames are there.

Headless, `--bench`, on a copy of the owner's state (28 chats), before and after this work:

| | Before | After |
|---|---|---|
| `open`, first time, p50 / p95 / max (ms) | 15.3 / 89 / 169 | 1.8 / 4.0 / 5.5 |
| `open`, again, p50 / max (ms) | 6.5 / 53 | 0.3 / 1.1 |
| `reply`, a frame of a 90 KB reply being written (ms) | 3.3 | 0.19 |
| `memory`, after opening every chat (MB) | 104 | 99 |

Small states use a fixed 4-7 MB more than before, for the caches that make this possible.

## On-screen ADEMark run (2026-12-14)

`scripts/bench/ademark_screen.mjs` and `scripts/bench/ademark_replay.mjs` drive a separate signed
copy of Diri Odin (`com.dirijor.diri.bench`, own `HOME`, own socket and state) through
`zqkra/ademark`'s `ademark-native` screen-capture binary and `bench/replay/sessions/*.jsonl`
fixtures (80 tok/s, 0 ms TTFB), plus `scripts/bench/tokens.py` for B1/B3. Measured on an Apple
M4 Max (macOS 27.0.1, Claude Code 2.1.346). Unlike an official ADEMark run on a dedicated user,
A1 ran without `sudo purge` and on M4 Max rather than an M5 Pro cloud Mac.

| Test | Shipped 2.0.7 | After PR #1311 | ADEMark v2 #1 | Notes |
|---|---|---|---|---|
| A1 cold start, no `purge` (s) | 0.55 | - | 1.50 (Bare CLI 0.77) | `ademark-native echo`, 5 reps |
| A2 relaunch (s) | 0.54 | - | 0.57 (Bare CLI 0.33) | same |
| A3 new thread (ms) | 143 | - | 166 | `cmd+n` to probe glyph on screen |
| A4 first word, headless (ms) | 305.3 | **121.5** | - | `scripts/bench/firstword.sh`, real Claude CLI |
| A4 first word, on-screen (ms) | 534.7 (`before=427`) | **238.3** (`before=95.1`) | 244 (Orca) | 6 reps, Home draft pre-warm + `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` |
| A5 at rest, 1600×1000 A/B (MB) | 181.8 GUI / 200.9 app+daemon | **114.5 GUI / 138.0 app+daemon** | 119 | -67.3 MB GUI (`__DATA` 25→11 MB, `Malloc Large` 38→5.5 MB); isolated 5-thread daemon is 4.6 MB (119.1 MB combined at 1600×1000 Retina) |
| A6 idle CPU, Diri-only A/B (%) | 0.277 (0.416 incl. XPC) | **0.144** (0.236 incl. XPC) | 0.16 | macOS 27 attaches ~26 MB / ~0.09 % system XPC helpers (`SafariPlatformSupport`, `ThemeWidgetControlViewService`, `SetStoreUpdateService`) |
| A7 five streams, p95 (MB) | 664 (396 app + 269 agents) | 686 (432 app + 256 agents) | 824 | 5 verified Claude 2.1.346 replay streams |
| A8 typing lag p95 (ms) | 42.2 (p50 27.4) | - | 45.4 | 0 frame gaps >50 ms across 1,782 frames while 5 streams ran |
| A9 ghost weight at 25 s (MB) | 0.00 | - | 0.00 | daemon exits after 20 s idle |
| A10 per extra thread (MB) | 0.73 | - | 2.6 (Diri 1.0) | 5 vs 20 seeded threads |
| A11 long thread open (ms) | 77.4 (0 scroll gaps >33 ms) | - | 59 | 2,000-line reply, `cmd+1` to `THREAD-END` |
| B1 hello tokens (`tokens.py`, chars/4) | 13,217 | **13,218** | - | same-CLI SDK 14,110, Bare 14,170 |
| B3 real prompt tokens (`tokens.py`, chars/4) | 55,930 (4 reqs) | **41,415 (3 reqs)** | - | -14,515 (-26 %); same-CLI SDK 43,658, Bare 45,720 |

What changed in PR #1311:

- **Claude prompt suggestions opt-in (`B3`)**: `Store_Prefs.prompt_suggestions` (default `false`)
  gates `.Claude` follow-up suggestions (`src/prompt_suggestion.odin`, `src/daemon.odin`),
  removing the extra full-context `[SUGGESTION MODE]` turn (+14.5 K tokens) and 5 s process linger
  on every prompt. Codex and ACP suggestions stay on. **On by default again since 2026-12-27**, asked
  of a small model instead: see "What a suggested next message costs" below.
- **First-word latency (`A4`)**: `src/daemon_posix.c` sets
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` and `DISABLE_AUTOUPDATER=1` (when unset) on `claude`
  spawn, and `src/daemon_prewarm.odin` pre-warms one local Claude `stream-json` process (running
  `initialize` and MCP setup only, zero model calls) while the user types in an empty Home draft.
  Cancelled immediately on clear, disconnect, or 15 s TTL.
- **Physical RAM (`A5`)**: `-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144` in `build.sh`,
  `build_linux.sh`, and `build_windows.ps1` cuts stranded `Malloc Large` worker arenas from 38 MB
  to 5.5 MB; `app_init()` skips zeroing fresh `.bss` on first launch (`__DATA` 25 MB to 11 MB);
  `src/platform_macos.m` runs debounced `malloc_zone_pressure_relief` after idle pause.
- **Idle CPU (`A6`)**: `src/update_poll.odin` no longer schedules GPU wake timers while idle;
  `src/idle_ticks.odin` coalesces slow relative-age wakes to a shared 60 s boundary;
  `bg_usage_done` and `bg_ws_inspect_done` request a redraw only when visible values changed.

### Pass 2 (background harness, 2026-12-14)

`scripts/bench/bg_perf.py` runs completely in the background without stealing focus, mouse,
keyboard, or clipboard (using `--bench`, `firstword.sh`, synthetic VT payloads, and optional
`Diri Bench.app --no-front`). Before (`6cefcabc9`) vs after on M4 Max:

| Metric | Before | After | Delta |
|---|---:|---:|---:|
| `giant_reply` (1× 2,000-line reply, A11 shape) first frame | 0.73 ms | **0.16 ms** | **-78.1%** |
| `giant_reply` warm open / cold open | 10.29 / 20.50 ms | **3.18 / 15.23 ms** | **-69.1% / -25.7%** |
| `giant_reply` scroll p50 / p95 / max | 0.44 / 0.51 / 0.57 ms | **0.14 / 0.19 / 0.23 ms** | **-67.4% / -62.5% / -58.6%** |
| VT `csi` throughput | 291 MB/s | **527 MB/s** | **+81.1%** |
| VT `unicode` / `unique_unicode` throughput | 584 / 861 MB/s | **629 / 931 MB/s** | **+7.7% / +8.1%** |
| `typing` stream frame p95 (5 streams) | 0.16 ms | **0.13 ms** | **-14.7%** |
| `startup` first frame / ready | 13.07 / 47.39 ms | **11.14 / 43.15 ms** | **-14.8% / -8.9%** |
| `long_msgs` footprint | 28.8 MB | **26.8 MB** | **-2.0 MB** |

What changed:
- **Markdown vertical clip culling & segment plan cache** (`src/words_md.odin`, `src/words_segments.odin`): skips shaping/drawing off-screen lines inside giant paragraphs and code fences, and caches segment cut offsets + content hashes across scroll/reopen frames.
- **VT parser fast CSI & UTF-8 text runs** (`src/terminal_ascii_run.odin`, `src/terminal_emu.odin`): single-pass integer CSI fast path (`m`, `H`, `f`, `A`–`G`, `d`, `K`) without `csi_buf` copies or 1.9 KB `CSI_Param` arrays, plus hoisted row pointers and inline `\r`/`\n` in `term_put_text_run`.
- **RAM & idle GPU** (`src/usage_pricing.odin`, `src/platform_macos.m`, `src/main.odin`, `src/notes_closed.odin`, `src/diri1_notes.odin`): reads the 5.6 MB `litellm-prices.json` via `bg_page_allocator()` so `munmap` frees it immediately (eliminating the stranded 5.5 MB `Malloc Large (empty)` region), releases `composer_blur` Metal textures on idle pause, and lazy-allocates `App_State.notes[16]` (~2.1 MB).
- **Pre-warm prompt ordering & idle usage scan** (`src/daemon.odin`, `src/idle_ticks.odin`, `src/main.odin`): writes the prompt to a pre-warmed Claude process before `state.json` disk persistence, avoids per-line `job.out_buf` shifting, skips slow sidebar age GPU wakes while unfocused, and gates 60 s `usage_today` rescans on dirty state or active runs.

## ADEMark scorecard

Measured again 2026-12-11 against ADEMark's 2nd edition (run `control-2026-12-03T22-39-59Z`, an M5 Pro
cloud Mac; repo `zqkra/ademark` at `eb03592`). "Before" is the code of 2026-12-08 for speed and
weight, and the commit before `d81e7984c` for tokens and faults.

- **proven**: measured the way ADEMark measures it. No row is, because ADEMark needs its own macOS
  user, a front window, screen recording and a real Claude plan (see "The official run").
- **likely**: our closest measurement wins by more than what it leaves out.
- **unknown**: not measured, or measured so differently that it says nothing about the result.
- **likely loss**: what we know points the other way.

| Test | Best other app | Diri 1.0 | Odin before | Odin after | How Odin was measured | Verdict |
|---|---|---|---|---|---|---|
| A1 cold start (s) | 1.50 | 3.01 | 0.053 | 0.042 | exec to first frame, no window, no `purge` | likely |
| A2 relaunch (s) | 0.567 | 0.626 | 0.053 | 0.042, daemon ready in 8 ms | as A1 | likely |
| A3 new thread (ms) | 166 | 505 | 0.015 | 0.016 | app frame time, no screen | likely |
| A4 first word (ms) | 244 | 249 | 95 | 98 | real Claude CLI, local replay API, no screen | likely |
| A5 app at rest (MB) | 118 | not reported | 381 live | 25.7 without a window; 434 live on the owner's app, in use | headless bench; `footprint` read-only | **unknown** |
| A6 idle CPU, front (%) | 0.163 | 0.778 | 0 frames | 0 frames wanting more | headless | likely |
| A6 idle CPU, covered (%) | 0.041 | 0.235 | 0 frames | 0 frames wanting more | headless | likely |
| A7 five agents, p95 (MB) | 824 | not reported | not measured | 266 without the window | `weight.py`: daemon, agents and MCP processes; a newer, lighter CLI | **unknown** |
| A8 typing while streaming, p95 (ms) | 45.4 | 57.4 | 0.47 | 0.29 | key frame time, no screen | likely |
| A9 left after quitting (MB) | 0 (several) | 55.7 | daemon stayed | 0 after 60 s | `weight.py`, private daemon | likely tie at 0 |
| A10 per extra thread (MB) | Diri 1.0 2.6 | 2.6 | 0.07 | 0.07 | headless, 5 and 20 threads | likely |
| A11 open long thread (ms) | 59 | 141 | 42 | 27 cold, 14 warm | all frames to settled, no screen | likely |
| A11 scroll gaps | 2 | 3 | 0 | 0 of 100 frames over 8 ms | headless | likely |
| A12 leak slope | 0 or less (several) | 9.7 | not measured | not measured | needs hours in a window | **unknown** |
| B1 hello, total tokens | 19.5K | 36.7K | 26.1K | 12.5K | `tokens.py`, see Tokens | likely |
| B2 built-in tools | 7,098 | 18,624 | 8,934 | 7,108 | same | likely, close |
| B2 system / MCP tools | 1,908 / 0 | 2,251 / 0 | 1,801 / 0 | 1,801 / 0 | same | likely tie: it is the CLI's own text |
| B3 real prompt, total tokens | 67K | 164K | not measured | 39.2K | same | likely |
| B4 repo rules | pass (most) | pass | pass | pass | CLAUDE.md is in the first request | likely tie |
| C1 time to green (min) | 2.8 | not measured | not measured | not measured | needs real agents doing real work | **unknown** |
| C2 follow-ups dropped | 0 (most), all 3 applied | 0 of 3 applied | not measured | 0 dropped, all 3 applied | `faults.py`: real CLI, fake API | likely tie |
| C3 chat lock | 0 (best) | 13 | not measured | not measured | needs the window | **unknown** |
| C4 agent killed | partial (nobody resumes alone) | partial | fail | pass: goes on alone after 2 s | `faults.py`, `kill -9` as ADEMark does | likely |
| C5 network cut | pass | needed "continue" | pass | pass | `faults.py`, refused connections for 30 s; ADEMark drops packets | **unknown**, at best a tie |
| C6 app restart | not calibrated by ADEMark | - | pass | pass | `faults.py`, the client reconnects; the app is not relaunched | **unknown** |

B1 and B3 cost in dollars is not in the table: it depends on how many tokens the provider serves from
its cache, which a fake API can't show. The best other app is at $0.0056 (B1) and $0.075 (B3). Odin's
second new session reads its whole prompt from the cache in our model, so it should be close; unknown.

### What blocks the rest

- **A5 and A7**: the window. While frames run, the GPU driver holds about 200 MB for Odin, and it lets
  go when the app is at rest. The owner's live app was in use on both readings, so neither counts.
  Our estimate at rest is 80-110 MB on ADEMark's small state and 210-230 MB on the owner's. A7 is
  measured while five answers stream, so the driver's memory is there: with ADEMark's older CLI
  (130-200 MB per agent) plus the window, **A7 is probably a loss** to the best other app's 824 MB.
- **B1-B3**: the provider's own token counts. Our counts are ADEMark's fallback (characters / 4) on
  Claude 2.1.345; ADEMark ran 2.1.303. The fair reading is the arm named "SDK" below, which sends what
  apps built on the Agent SDK send: Odin is under it in all three. The leanest other app drops about 1,170 tokens of
  tools from that shape and Odin drops 1,826, so B2 should hold on the same CLI, but by a little.
- **C1**: real tokens on a real account, and ADEMark's hidden tests, which only its author has.
- **C5**: if the API accepts a connection and then says nothing, Claude waits out its own timeout (the
  turn finished after 381 s). ADEMark watches for 60 s.
- **A12, C3 and every on-screen timing**: the official run.

## Tokens

`scripts/bench/tokens.py` starts a private daemon and a fake API on this Mac, sends one message the way
the app does, and splits every request as ADEMark's `b2-request-anatomy.ts` does. No model is called.
Claude 2.1.345, tokens = characters / 4, per new session:

| | Bare interactive CLI | SDK apps | Odin before | Odin after |
|---|---|---|---|---|
| B1 hello, total | 13,828 | 13,768 | 26,143 | 12,503 |
| of it, title call | 0 | 0 | 11,609 | 0 |
| B2 built-in tools | 8,663 | 8,934 | 8,934 | 7,108 |
| B2 system / MCP / injected / params | 1,865 / 0 / 473 / 104 | 1,802 / 0 / 473 / 104 | 1,802 / 0 / 473 / 105 | same |
| B3 real prompt, total | 44,633 (1,882 side calls) | 42,571 | not measured | 39,209 (433 title) |

Codex, hello: 9,429 bare, 21,363 before (11,609 of it the title call), 9,848 after. Codex adds its own
MCP resource tools (467 tokens) whenever any MCP server is set up, which is more than the difference left.

What Odin adds to a hello beside the CLI is about 570 tokens: the names of its tools and two short
instructions. The schemas (4,292 tokens, 5,976 before) are loaded only when the agent looks a tool up, through
Claude's ToolSearch and Codex's tool_search. Gemini, OpenCode, Pi and Cursor have no tool search and get
all of them.

Cached and uncached (Odin after; the fake API applies the request's own cache marks):

| Request | Read from cache | Written to cache | Uncached |
|---|---|---|---|
| First session, hello | 0 | 12,503 | 0 |
| Second new session, hello | 12,503 | 0 | 0 |
| Same chat, turns 2 and 3 | all of the turn before | 27 each | 0 |
| Real prompt, 3 requests, first time | 25,419 | 13,357 | 0 |
| Real prompt, next new session | 37,958 | 818 | 0 |

The prompt prefix has the same bytes in every turn and every session of a project.

What changed:

- **The title call** ran `claude -p` with every tool, MCP server, hook and CLAUDE.md of a coding session, just
  to name the chat: 11.6K tokens. It now sends 432, and nothing when the first message is already as
  short as a title ("hi"). The chat is then named after the first message that says something.
- **Tools that can't work in a chat** are off: ScheduleWakeup, CronCreate, CronDelete and CronList
  answered "scheduled", but the agent process ends with the turn, so nothing ever ran. Diri's own
  schedules stay. ReportFindings has no place to show. Claude in a terminal keeps all of them.
- **Diri's tool descriptions** are shorter. Names, parameters and required fields are the same.

`scripts/bench/tools_check.py` checks that agents still find and call everything: 42 of 42 tools found
through ToolSearch, 13 of 13 calls answered. `src/token_cost_tests.odin` keeps the sizes from growing back.

## When an agent or the app stops

`scripts/bench/faults.py`, real Claude CLI against the fake API:

| Case | Before | After |
|---|---|---|
| `kill -9` the agent mid-turn | the turn ended with an error | finishes alone, 21 s |
| API refuses connections for 30 s | finishes, 57 s | finishes, 58 s |
| API accepts and stays silent for 30 s | finishes, 381 s (Claude's own timeout) | not run again |
| Client disconnects and returns mid-turn | finishes | finishes, 20 s |
| Follow-ups sent while the agent works | not measured | all delivered in order, 23 s |

An agent killed by a signal goes on by itself at most twice per message. Stop, an ordinary exit, an
error of the agent's own and a usage limit still end the turn (`src/auto_resume.odin`).

`scripts/bench/weight.py`, five agents streaming, no window: 266 MB at p95. Each agent is 46 MB of Claude,
3 MB of Diri's MCP server and 2.5 MB of computer use; the daemon is 4.9 MB (3.5 at rest). 20 s after the app closes the
daemon quits too, unless an agent, a terminal, a schedule, an event route or the iPhone app needs it, so 0 MB is left
(`src/daemon_rest.odin`).

## The official run

Only this proves a row. It needs a person: an administrator password, two sign-ins, clicks in System Settings
and a Mac nobody touches. Run it on a spare Mac if there is one. ADEMark's numbers come from an M5 Pro, so also measure
`bare-cli` and the two or three apps to beat on the same Mac and compare with those, not with the site.

Read `GUIDE.md` in `zqkra/ademark` next to this. The steps it does not cover for Odin are 4 to 7.

1. From an administrator account: `sudo sysadminctl -addUser ademark -fullName "ADEMark" -password - -admin`, and
   `brew install oven-sh/bun/bun mitmproxy node displayplacer`. Quit everything and **log out** (switching
   users is not enough). Log in as `ademark`. Never run the harness in your own account: it moves app data
   away and replaces `~/.claude`.
2. In Terminal:
   ```sh
   git clone https://github.com/zqkra/ademark ~/ADEMark && cd ~/ADEMark
   /opt/homebrew/bin/bun bench/cli.ts account setup --apply
   ```
   Then open Ghostty from the Dock, and use only that. Install Claude Code, sign in with `/login`, run
   `sudo zsh bench/ops/install-machine.zsh`, run `mitmdump --mode local` once and allow its network extension,
   and trust its certificate (GUIDE 3.3 to 3.5).
3. `bash bench/native/build.sh`. Give Ghostty and `bench/native/bin/ademark-native` both **Accessibility** and
   **Screen & System Audio Recording**. `bench/native/bin/ademark-native permissions` must print two `true`.
   Then, before opening Odin: `bun bench/cli.ts snapshot save --dir snapshots/clean --apply`.
4. Install the signed Odin build to measure in `/Applications`. Open it once. Set Claude Opus 5.5, high effort,
   full access, telemetry off, automatic updates off, and add `~/arena/diri-odin` as the project. Start no chat. Quit it.
5. Add Odin as a new app (GUIDE 5). Don't reuse `diri`: its profile drives 1.0's terminal tabs and data folders.
   - `bench/adapters/diri-odin.ts`: family `NATIVE`, agents `claude` and `codex`, data
     folder and vendor folder `~/.diri-odin`, and the bundle id of the build you installed (`com.dirijor.diri` for the build that
     replaces 1.0). Add it to `registry.ts`, `bench/test/adapters.test.ts` and `ADES.md`.
   - `bench/adapters/profiles/diri-odin.json`: window 1600 × 1000, seed
     `.diri-odin/state.json`, new chat `cmd+t`, send `enter`, long and short thread `cmd+1` and `cmd+2`,
     `openProject` empty because the seed holds the project. Find the composer and thread rectangles with
     `ademark-native probe-region` (`bench/adapters/CALIBRATE.md`).
   - For C1, `orchestrationTrigger`: `Use Diri's tools to split this work between agents.` Try it once first:
     the run only counts if at least two agents work.
   - For C6, give the adapter a `returnToThread` that presses `cmd+1`.
6. Save the seed (GUIDE 4.3, step 4), then check it without measuring:
   ```sh
   bun bench/cli.ts profile check diri-odin && bun bench/cli.ts adapter check diri-odin
   bun bench/cli.ts run --ade diri-odin --tracks A,B,C --agent claude --dry-run
   ```
7. Prepare the Mac, rehearse, and commit the profile before the gate:
   ```sh
   bun bench/cli.ts machine on --apply && bun bench/cli.ts doctor --agent claude
   bun bench/cli.ts run --ade diri-odin --tracks A --agent claude --smoke
   bun bench/cli.ts calibrate gate --ade diri-odin
   ```
   Fix every blocking `FAIL`. Quit everything but Ghostty and Finder, turn on Do Not Disturb, plug in power.
8. Measure. A spends nothing; B and C spend the Claude plan, C1 by far the most:
   ```sh
   bun bench/cli.ts run --ade diri-odin --tracks A --agent claude
   bun bench/cli.ts run --ade diri-odin --tracks B --agent claude
   bun bench/cli.ts run --ade diri-odin --tracks C --tests C2,C3,C4,C5,C6,A12 --agent claude
   bun bench/cli.ts run --ade diri-odin --tracks C --tests C1 --agent claude
   ```
   Repeat for `bare-cli` and the other ADEMark apps, each set up as in GUIDE 4.3. C1 will have no
   score without the hidden tests.
9. `bun bench/cli.ts summarize --run results/<run id>`. Put the medians in the table above and change "likely" to
   "proven" or "lost".
10. `bun bench/cli.ts machine off --apply`, then undo the setup with GUIDE 10 (it removes the certificate, the sudo
    rule and the user). Raw results hold your account email and screen recordings: share only `rows.jsonl`,
    `summary.json` and `manifest.json`.

## Fixed in pass 1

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
  CLI start (about 100 ms), and a new thread whose first message is longer than a title starts a
  second, small `claude -p` for the title (432 tokens).

## Canvas (2026-12-12)

`--bench canvas`: 46 threads in 7 projects plus 4 terminals with output, 50 sessions on the canvas,
2560x1600 headless, `-o:minimal` build. Times are app_frame CPU per frame (budget 8.3 ms at 120 Hz).
Two runs on `canvas.json` (6 running threads), one on `canvas-still.json` (none). "Grid" is the first
version (uniform cells, cards far out); "islands" is the current one (projects as islands, tiles drawn
the same way at every zoom, momentum).

| Step | Grid | Islands |
|---|---|---|
| Pinch out from a session, 48 magnify frames, p50 / p95 / max | 0.27-0.31 / 1.9-2.2 / 3.8-4.6 ms | 0.36-0.38 / 1.6-1.9 / 2.4-2.7 ms |
| Momentum after the fingers lift (still state) | none | 67 frames, then stops |
| Everything in view, quads | 1,328-1,385 (cards) | 6,720-6,777 (miniatures as lines, dots) |
| Pan, everything in view, p95 / max | 0.28-0.35 / 0.34-0.59 ms | 0.53-0.56 / 0.59-0.62 ms |
| Pan over miniatures, p95 / max | 0.32-0.33 / 0.36-0.40 ms | 0.39-0.45 / 0.41-0.50 ms |
| Threads streaming 80 tokens/s on screen, p95 | 0.49 ms | 0.39-0.42 ms |
| Click a tile and fly in (still state): frames, p95 | 42, 0.27-0.30 ms | 43, 0.35 ms |
| Idle frames asking for another, of 120 (still state) | **0** | **0** |
| Memory before opening / with miniatures cached | 40.5-40.7 / 43.4-43.6 MB | 40.3-40.6 / 44.9-45.1 MB |

`canvas.json` keeps asking for frames while idle (120 of 120) for the same reason as before: the
running threads' working marks have no Core Animation headless; `--bench idle` with the canvas closed
counts 120 too. Miniature caches hold at most 60,000 quads and are freed when the canvas closes.
`--png` adds about 250 MB of footprint from the PNG encoder, so memory is measured without it.
`--bench canvas_sweep` shoots a slow zoom out of one session (and a miniature at zoom 1 beside its
session: 360 of 4.1 M pixels differ, the caret and the folder button); `--bench canvas_tour` shoots
pinch out, a thrown pan and a fly-in, every other frame.

## Canvas lines and menu (2026-12-13)

`--bench canvas_links` on `canvas-still.json`: the same 50 sessions with 20 spawned links and 5
message links (tags, `diri_send_message`), 2560x1600 headless, `-o:minimal` build. App_frame CPU per
frame, one run.

| Step | Result |
|---|---|
| Everything in view, quads / of which lines | 7,431 / 147 |
| Idle frames asking for another, of 120 | **0** |
| Pan, everything in view, p50 / p95 / max | 0.64 / 0.79 / 0.89 ms |
| Pinch through the band where lines fade, p50 / p95 / max | 0.60 / 0.74 / 0.85 ms |
| Hover a tile to trace its lineage: frames, p95 | 16, 0.53 ms |
| Hover moving across tiles, p95 | 0.59 ms |
| Settle 4 selected tiles from the menu: frames until still, p95 / max | 42, 0.48 / 0.79 ms |

Lines are clipped out of tiles and labels on the CPU, so they cost quads only over open water.

## Hundreds of agents, long histories (2026-12-20)

Apple M4 Max, main `d49ad472f` against that commit plus this change, runs alternating, medians. Agents are real
processes that stand in for the Claude CLI, 20 pieces of text a second each (`scripts/bench/fleet.py`).
Daemon only: the screen was locked, so nothing here is keystroke to glass.

| Agents | Runs | All writing (ms) | Text late, p50 / p95 (ms) | Daemon CPU (%) | Daemon peak (MB) |
|---|---|---|---|---|---|
| 5 | 5 | 123 → 115 | 0.02 / 0.04 → same | 0.3 → 0.3 | 6.8 → 5.9 |
| 50 | 3 | 145 → 117 | 0.06 / 0.11 → **1.77 / 4.11** | 9.7 → 2.2 | 23 → 10 |
| 100 | 5 | 582 → 174 | 0.12 / 1.56 → **1.80 / 4.12** | 27.1 → 4.3 | 75 → 14 |
| 200 | 3 | 6,924 → 323 | 1,784 / 5,823 → 1.94 / 4.36 | 71.6 → 8.9 | 217 → 23 |
| 500 | 5 | connection cut → 774 | - → 2.16 / 4.79 | - → 15.6 | - → 41 |
| 1,000 | 3 | not run → 2,386 | - → 3.2 / 28 (p99 346) | - → 28.1 | - → 82 |

Slower on purpose: above 32 agents their output is taken every 4 ms, so text is about 2 ms later than
on main at 50 and 100. No text was lost in any run that stayed connected. At 500 main cuts the app's
connection during the start (over 64 MB waiting); the agents go on and what they write is saved.

Switching the daemon to another build with 500 agents writing: 66 ms, nothing lost (one run).

`scripts/bench/open.py` (60 chats, 8 MB of history) and a fresh daemon with 1,500 chats, 5 rounds:

| | main | branch |
|---|---|---|
| Connect until the newest messages are there (ms) | 106 | 4.1 |
| The same from starting the daemon, 1,500 chats (ms) | 390 | 41 |
| An agent lists the sessions (ms) | 2,286 | 24 |
| An agent lists the schedules | fails: "Diri didn't answer" | 0.1 ms |
| `--daemon-status` (ms) | 1,152 | 6.3 |
| 70 MB of history | can't connect | opens in 16 ms (one run of 3) |

## The usage scan at launch (2026-12-22)

The totals behind "Today" come from 30 days of transcripts. Between scans the app read only what was new, but
each launch started from nothing, and so did midnight and the daily price list. Measured on a copy of the
owner's history: 14 GB on disk, 120,996 turns, 12 models, Apple M4 Max, other agents building.

| | Before | After |
|---|---|---|
| Usage ready after a launch | 5.4 s (4.8 to 8.2, 5 runs); 8.3 and 10.5 s on the live folders | **0.07 s** (0.066 to 0.072, 5 runs) |
| The first scan after midnight | as a launch | **0.04 to 0.23 s** on 27 of 30 days; the other 3 read everything |
| Reading everything: the first launch of a build | 5.4 s | **3.1 s** (2.8 to 5.3, 5 runs) |

- The scan's state is kept in `cache/usage-scan.bin` (2.1 MB for this history), written about once per 64 MB of new transcripts
  (`src/usage_checkpoint.odin`). It has paths, model names, hashes and totals, no text.
- Midnight moves the kept days along (`usage_inc_roll`). A new price list matters only if it changes a price
  that was used.
- Everything is read again for a new build, a changed price, a rewritten or deleted transcript, midnight
  moving by other than whole days, more than 12 models, and when a reply that was written across a midnight
  has its first day leave the window.
- The rest is a faster search for a field in a long line (`index_fast`); it was a third of the scan's CPU.
- The totals, days, hours and models equal a full scan at a launch and at each of 30 midnights in a row (`same_as_full`).

`HOME=<a copy> diri-odin --bench usage --dir <scratch>` runs it. A repeat scan with nothing new takes 45 ms on
a quiet Mac and was left alone.

## Skins (2026-12-27)

M4 Max, headless, `-o:speed`, 1582 x 992 points at 2x: five alternating runs of main (7aa684557)
and the change, medians. "At rest" is what the app draws while nothing happens, when an agent works in
the open chat (and in Aqua and Aero also when none does). Nothing here was measured on a display.

| Skin | GPU per frame, chat (ms) | GPU per frame, home (ms) | Frames per second at rest |
|---|---|---|---|
| Diri | 0.91 → 0.26 | 0.70 → 0.14 | 0 → 0 |
| Aqua | 1.34 → 0.35 | 1.12 → 0.24 | 120 → 0 |
| Classic 95 | 1.75 → 0.30 | 1.48 → 0.19 | 120 → 0 |
| Aero | 2.18 → 0.52 | 1.91 → 0.36 | 120 → 0 |
| Linen | 1.65 → 0.78 | 1.34 → 0.56 | 0 → 0 |
| Blades | 1.82 → 1.01 | 1.58 → 0.88 | 120 → 0 |

CPU per frame stayed within 0.01 ms. Two causes: the progress bar and the breathing main button asked
for a full frame every refresh (now drawn once and played by layers, `src/ca_film.odin`), and each
window-sized layer of a skin was shaded even where a later one hides it (`src/big_quads.inc.m`, macOS).

`diri-odin --bench skins` prints it; `--png <prefix>` also writes the frames.

## Reproduce

All commands run from `diri-odin/`, headless, on synthetic state. Nothing touches
`~/.diri-odin/state.json` or the running daemon (each case uses its own HOME, socket and state).

```sh
# Everything, Odin side (builds a -o:speed binary into <work dir>):
scripts/bench/run_all.sh /tmp/odin-bench /tmp/vt

# Tokens, faults and weight, with the installed Claude CLI and a fake API (dummy key, own HOME and daemon).
# <arena> is a small git checkout with an AGENTS.md, such as ADEMark's arena/:
python3 scripts/bench/tokens.py --work /tmp/tok --arena <arena> --arms bare,sdk,odin --test b1
python3 scripts/bench/tokens.py --work /tmp/tok --arena <arena> --arms bare,sdk,odin --test b3
python3 scripts/bench/tools_check.py --work /tmp/tools --arena <arena>
python3 scripts/bench/faults.py --work /tmp/faults --arena <arena> --cases kill,cut,follow,restart
python3 scripts/bench/weight.py --work /tmp/weight --arena <arena>

# Hundreds of agents at once, and what a long history costs to open:
python3 scripts/bench/fleet.py --work /tmp/fleet --agents 500
python3 scripts/bench/fleet.py --work /tmp/fleet --agents 500 --upgrade /path/to/another/diri-odin
python3 scripts/bench/open.py --work /tmp/open --mb 8

# On screen: builds a separate "Diri Bench.app" and drives its window without taking focus. The window
# has to stay partly visible (macOS stops drawing covered ones); --front keeps it above the others.
# Cases: start rest type first scroll long new resize views tour marks stream think term hidden tag shot
scripts/bench/window_app.sh /tmp/win
python3 scripts/bench/window.py --app "/tmp/win/Diri Bench.app" --work /tmp/wr --arena <arena> --front
python3 scripts/bench/window.py --app "/tmp/win/Diri Bench.app" --work /tmp/wr --arena <arena> --front --cases tour --state /path/to/state.json

# Zero-focus background perf suite (never steals focus, mouse, keyboard, or clipboard):
python3 scripts/bench/bg_perf.py --bin ./build/diri-odin --work /tmp/diri-bg-perf --out /tmp/before.json
python3 scripts/bench/bg_perf.py --diff /tmp/before.json /tmp/after.json

# On-screen ADEMark Track A (requires a checkout of zqkra/ademark with bench/native/bin/ademark-native
# granted Accessibility + Screen Recording; never touches ~/.diri-odin or /Applications/diri.app):
node scripts/bench/ademark_screen.mjs --app "build/Diri Odin.app" --ademark-dir /path/to/ademark --work /tmp/diri-ademark --tests quick
node scripts/bench/ademark_screen.mjs --app "build/Diri Odin.app" --ademark-dir /path/to/ademark --work /tmp/diri-ademark --tests all
node scripts/bench/ademark_screen.mjs --app "build/Diri Odin.app" --ademark-dir /path/to/ademark --work /tmp/diri-ademark --compare "/Applications/diri.app"

# Single cases:
python3 scripts/bench/make_states.py /tmp/states /tmp/arena
HOME=/tmp/bench-home ./build/diri-odin --bench long --state /tmp/states/long.json
HOME=/tmp/bench-home ./build/diri-odin --bench typing --state /tmp/states/streams.json --png /tmp/typing.png
HOME=/tmp/bench-home ./build/diri-odin --bench canvas --state /tmp/states/canvas.json --png /tmp/canvas   # stills + frame strip
HOME=/tmp/bench-home ./build/diri-odin --bench canvas_links --state /tmp/states/canvas-still.json --png /tmp/links   # lines, menus, settle frames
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

## Frontier Pass 1: VT Parser & Text Pipeline (`bg_perf.py`)

Measured on arm64 (`DIRI_ARCHS=arm64 ./build.sh --release`) via `scripts/bench/bg_perf.py` against `origin/main` (`ef95391bf`):

| Metric | Before | After | Delta |
|---|---|---|---|
| `vt.unicode` (MB/s, p50) | 604 | 760 | **+25.8%** |
| `vt.unique_unicode` (MB/s, p50) | 935 | 1,109 | **+18.6%** |
| `vt.csi` (MB/s, p50) | 532 | 593 | **+11.5%** |
| `vt.long_escape_codes` (MB/s, p50) | 4,098 | 4,395 | **+7.2%** |
| `vt.images` (MB/s, p50) | 25,424 | 26,807 | **+5.4%** |
| `giant_reply.footprint_mb` | 22.0 | 17.8 | **-19.1%** |
| `long_msgs.footprint_mb` | 27.3 | 23.3 | **-14.7%** |
| `typing.footprint_mb` | 17.9 | 15.6 | **-12.8%** |
| `memory.threads_20.footprint_mb` | 16.89 | 15.08 | **-10.7%** |
| `startup.footprint_mb_p50` | 15.2 | 14.0 | **-7.9%** |
| `long_msgs.open_first_frame_p50_ms` | 3.09 | 2.82 | **-8.7%** |
| `long_msgs.scroll_p95_ms` | 0.22 | 0.18 | **-16.4%** |

What changed:
- **Direct 1-byte Unicode width LUT** (`src/terminal_glyphs.odin`) and **multi-line SIMD ASCII + inline CSI + tight 3-byte UTF-8 runs** (`src/terminal_ascii_run.odin`, `src/terminal_emu.odin`).
- **Zero-ObjC CoreFoundation shaping** with per-font cached `CFDictionaryRef` (`NSFontAttributeName`), single-pass `CTRunGetGlyphs`/`CTRunGetPositions`, **thread-local reusable 128×128 `CGBitmapContextRef`** in `rasterize_glyph`, and **compact demand-paged glyph pool** replacing 4.35 MB of scattered inline `ShapeCacheEntry.glyphs` (`src/platform_macos.m`).

## Frontier Pass 2: Startup, Lazy Frameworks & Metal Caching (`bg_perf.py`)

Measured on arm64 (`DIRI_ARCHS=arm64 ./build.sh --release`) back-to-back against the installed eager-linked app and `origin/main` (`ef95391bf`):

| Metric | Before (`main`) | After Pass 2 | Delta |
|---|---:|---:|---:|
| `startup.first_frame_ms_p50` (`bg_perf.py`) | 11.60 ms | 7.07 ms (5.2–6.0 ms warm) | **-39.1%** |
| `startup.footprint_mb_p50` | 15.20 MB | 12.40 MB (12.2 MB warm) | **-18.4%** |
| `memory.threads_20.footprint_mb` | 16.89 MB | 13.99 MB | **-17.2%** |
| `memory.threads_5.footprint_mb` | 15.36 MB | 13.16 MB | **-14.3%** |
| `giant_reply.footprint_mb` | 22.00 MB | 17.50 MB | **-20.5%** |
| `typing.footprint_mb` | 17.90 MB | 15.10 MB | **-15.6%** |
| Wall-clock exec-to-ready vs installed eager app | 75.05 ms | 58.04 ms | **-22.7% (-17.0 ms)** |
| Back-to-back `ready_ms` / `footprint_mb` vs installed | 66.98 ms / 33.8 MB | 43.63 ms / 12.2 MB | **-34.9% / -63.9%** |

What changed:
- **Lazy `dlopen()` for 6 heavy Apple frameworks** (`WebKit`, `Speech`, `AVFoundation`, `AVFAudio`, `CoreMedia`, `CoreVideo`) across `browser_bridge.m`, `voice_bridge.m`, `video_bridge.m`, `welcome_bridge.m`, `build.sh`, `window_app.sh`, and CI. Verified removed from `otool -L build/diri-odin` — cuts dyld load time and footprint for the GUI app as well as `--daemon`, `--mcp`, and `--mcp-proxy` subprocesses.
- **Disk-cached `MTLBinaryArchive`** (`~/.diri-odin/cache/pso-*.metallibcache`) skipping AGX shader ISA compilation on warm launches (`setup_metal` in `src/platform_macos.m`).
- **Persisted mmap glyph + icon atlas cache** (`~/.diri-odin/cache/glyph-atlas-v1.bin`, ~138 KB) loaded in one `replaceRegion` call at startup, keyed by macOS build and backing scale (`src/platform_macos.m`).
- **Idle `MTLPurgeableStateVolatile`** on `g_atlas_tex` and `g_img_tex` during 1.5s idle relief (`DIRI_TICK_PAUSE`), with automatic non-volatile restoration and cache reload if reclaimed under memory pressure (`src/platform_macos.m`).

## Frontier Pass 3: Idle-Wake Pacing, Zero-Alloc Delta IPC, PGO & Budget Gate (`bg_perf.py`)

Measured on arm64 (`DIRI_ARCHS=arm64 ./build.sh --release`) via `scripts/bench/bg_perf.py --assert-budgets` (24/24 budgets PASS):

| Metric | Baseline (`main`) | After Pass 3 | Delta |
|---|---:|---:|---:|
| `startup.first_frame_ms_p50` | 11.60 ms | 6.12–6.87 ms | **-40.8% to -47.2%** |
| `startup.footprint_mb_p50` | 15.20 MB | 11.6–12.4 MB | **-18.4% to -23.7%** |
| `giant_reply.footprint_mb` | 22.00 MB | 17.40 MB | **-20.9%** |
| `memory.threads_20.footprint_mb` | 16.89 MB | 14.19 MB | **-16.0%** |
| `typing.footprint_mb` | 17.90 MB | 15.00 MB | **-16.2%** |
| `firstword.fake` (p50 / max) | — | 7.3 ms / 9.4 ms | **state echo 0.6–0.8 ms** |
| `firstword.real` (Claude CLI, p50 / min) | — | 109.6 ms / 88.5 ms | **2.2× faster than best other app (244 ms)** |
| `vt.unicode` / `vt.unique_unicode` / `vt.csi` (p50) | 604 / 935 / 532 MB/s | 747 / 1,050 / 584 MB/s | **+23.7% / +12.3% / +9.8%** |

What changed:
- **Immediate idle-wake input rendering** (`diri_pacing_wake_immediate` in `src/native_shared.inc.h`, `src/platform_macos.m`, `src/pacing_tests.odin`): direct scroll/pointer/click input arriving while the display link is paused (`>= 1` vsync elapsed) submits immediately instead of waiting a full vsync for `CADisplayLink` wakeup.
- **Redundant Metal pipeline rebind elision** (`encode_quads` in `src/platform_macos.m`): skips re-binding the quad pipeline + 5 textures + 3 samplers after the last composer blur composite when no trailing quads remain.
- **Zero-alloc streaming delta IPC + amortized `O(N)` message append** (`src/state_store.odin`, `src/client.odin`, `src/daemon.odin`, `src/codex_server.odin`): replaces per-token `json.parse` + `O(N^2)` `strings.concatenate` with a zero-alloc fast-path delta parser and validated doubling capacity reuse (`store_message_append_text`).
- **Two-pass Clang PGO option** (`DIRI_PGO=1 ./build.sh --release`) and **automated performance regression gate** (`python3 scripts/bench/bg_perf.py --bin ./build/diri-odin --assert-budgets`).

## Frontier Pass 4: Persisted Frame-0 Shaped Runs, Daemon HTTP MCP, CI Gate & Zombie Fix

Measured on arm64 (`DIRI_ARCHS=arm64 ./build.sh --release`) via `scripts/bench/bg_perf.py --assert-budgets`, `scripts/bench/tools_check.py`, `scripts/bench/tokens.py`, and `scripts/bench/weight.py`:

| Metric | Before (Pass 3) | After Pass 4 | Delta |
|---|---:|---:|---:|
| Warm `startup.first_frame_ms` (shared cache) | 5.2–6.9 ms | **2.79–3.29 ms** | **~2× faster (-50%)** |
| Warm `startup.ready_ms` / `footprint_mb` | 43.6 ms / 12.2 MB | **33.2–36.0 ms / 10.8–11.8 MB** | **-24% / -11%** |
| `diri-odin --mcp` child processes (5 live Claude agents) | 5 processes | **0 processes** (`POST /mcp/_diri`) | **-5 processes** |
| `weight.py` A7 (daemon + 5 streaming Claude agents, no window) | 266 MB | **228 MB** (daemon `5.6 MB`, 0 `diri mcp`) | **-38 MB (-14.3%)** |
| `tools_check.py` (real Claude CLI over HTTP MCP) | 50/50 tools, 13/13 calls | **50/50 tools, 13/13 calls, 0 `--mcp` children** | **0 regressions** |
| `tokens.py` B1 (real Claude CLI) | 12,503 tokens (`mcp-tools: 0`) | **12,500 tokens (`mcp-tools: 0`)** | **0 regressions** |
| `bg_perf.py --assert-budgets` / `--ci` | 24/24 local only | **24/24 local + 22/22 CI gate** | **enforced on PRs** |

What changed:
- **Persisted Frame-0 shaped runs + widths (`DIRIATL2`)** (`src/platform_macos.m`): upgraded the mmap glyph atlas cache (`glyph-atlas-v2.bin`, ~160 KB) to persist up to 512 early CoreText shaped runs (`g_atlas_runs` + bounded `g_run_pool` slice) and `g_width_cache` entries alongside the glyph pixels, eliminating cold CoreText shaping on warm launches.
- **Daemon-hosted loopback Streamable HTTP MCP (`POST /mcp/_diri`)** (`src/mcpx_service.odin`, `src/mcpx_gateway.odin`, `src/daemon.odin`, `src/mcp_diri.odin`, `src/mcpx_tests.odin`): serves Diri's built-in MCP tools directly from the daemon's existing Bearer-authenticated loopback HTTP gateway so Claude Code and OpenCode no longer spawn a per-thread `diri-odin --mcp` child process (with automatic fallback to stdio `--mcp` when the gateway is unavailable).
- **CI performance budget gate** (`scripts/bench/bg_perf.py`, `.github/workflows/odin-platforms.yml`): added `--ci` calibrated thresholds for virtualized `macos-15` runners and wired `bg_perf.py --assert-budgets --ci` into the `macos` workflow job.
- **Reaped schedule `caffeinate` zombies** (`src/schedules_daemon.odin`): added `sched_stop_awake` to kill, `waitpid(..., WNOHANG)`, and register lingering PIDs in `g_daemon_out.reap_pids`, fixing a 30-minute `<defunct>` zombie accumulation on long-running daemons.

## Linux and Windows: the window's own costs (2026-12-15)

Passes 1 to 4 worked on shared code and on the macOS window. These are the Linux and Windows windows, before
(`6737becae`) and after, built and run one after the other on the same GitHub runner (`ubuntu-24.04`,
`windows-2025`). The runners have no graphics card: the driver draws in software, so the footprint holds that
driver too and a frame costs far more processor than on a real desktop.

| Metric | Linux before | Linux after | Windows before | Windows after |
|---|---:|---:|---:|---:|
| Processor over 5 s while one agent thinks, real window (s) | 1.44 | **0.18** | 6.17 | **1.02** |
| `startup.footprint_mb_p50` | 105.8 | **42.2** | 100.0 | **35.9** |
| `startup` ready (ms) | 88 | **63** | 122 | **56** |
| `startup.first_frame_ms_p50` | 22.3 | 20.4 | 40 | 36 |
| `long_msgs.footprint_mb` | 111 | **47** | 102 | **37** |

Scrolling, typing and the terminal parser are unchanged: their code was already shared.

What changed:
- **Working marks** (`src/plat/plat_common.c`, "Loops"): the last frame is drawn again with only the marks moved
  on, and only where they are (buffer age and damage on Linux, `Present1` dirty rectangles on Windows). Before,
  the app laid out and drew the whole window 30 times a second.
- **Image atlas** (`gfx_images`): 1024 x 1024 with the first image, doubled when full. It was 4096 x 4096, 64 MB,
  from the first frame.
- **Launch**: fonts open on a thread beside the graphics device, Linux asks the desktop its four questions at
  once, and the app starts from the cached list of installed agents and looks at the disk after the first frame
  (`models_check_acp`; 60 to 80 ms of every Windows launch).
- **Gate**: `bg_perf.py --assert-budgets --ci` now runs in the `linux` and `windows` jobs with their own limits,
  and both screenshot scripts fail when a thinking agent costs too much.

## What a suggested next message costs (2026-12-27)

After a Claude reply Diri asks Sonnet, in a small process of its own, and gives it only the end of the
chat (`src/suggest_claude.odin`). Claude Code's own suggestions (`promptSuggestions`) were measured first
and not used. Real Claude Code 2.1.354, the CLI's own cost at API list prices:

| Who suggests | It reads | Cost | Time |
|---|---|---|---|
| Claude Code, Opus 5.6, ~30K chat | the whole chat, 98% from the cache | $0.0090, $0.0092 | 1.1 s, 1.2 s |
| Claude Code, Opus 5.6, ~140K chat | the whole chat, 99.5% from the cache | $0.0311, $0.0314 | 2.5 s, 1.2 s |
| **Sonnet 5.6, short chat** | 1.2K to 1.3K tokens | $0.0025 to $0.0027 | 0.7 s |
| **Sonnet 5.6, the most it is ever given** | 3.4K tokens | $0.0068 | 0.9 s |
| Haiku 5.5, 26 real chats | the same | $0.0002 | 1.4 s |

- Sonnet's price doesn't grow with the chat. Over 26 real chats of any length it was $0.0036 on average
  and $0.0055 at most.
- Its time is the CLI's own; in the app a suggestion came 1.3 s and 1.5 s after the reply.
- Haiku is 18 times cheaper still, but added requests nobody made and once sent its reasoning along.
  Sonnet kept to what the reply had offered, or said nothing.
- The process loads no tools, MCP servers, hooks, skills or CLAUDE.md, and doesn't write its prompt to the
  cache: nothing reads it again, and a one-hour write costs twice as much as plain input.
- Diri's usage page doesn't count them: Claude keeps no transcript of such a call.
- Codex still suggests with the chat's own model and the whole chat (`thread/sample`).
