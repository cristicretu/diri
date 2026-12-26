---
title: Benchmarks
description: Measured startup time, typing latency, 120 fps scrolling, memory use, idle CPU, token counts, crash recovery and terminal speed for Diri 2.0 on macOS.
lead: Speed, memory, CPU, token counts and crash recovery measured on an Apple M4 Max with a 120 Hz display.
---

## Summary

All figures below were measured on an Apple M4 Max (14 cores, macOS 27.0.1) with its built-in 120 Hz screen. Linux and Windows numbers are not published yet.

| Metric | Result | How it was measured |
| --- | --- | --- |
| Cold start | `70–85 ms` to first frame; `0.55 s` full echo | `CAMetalDrawable.presentedTime`; on-screen replay echo without `sudo purge` |
| Opening a chat | `20–32 ms` | Key to first frame on screen (about `200 ms` to end of animation) |
| Key to screen | `25 ms` p95; `42.2 ms` p95 while 5 agents stream | `presentedTime` at rest (p50 `21–24 ms`); on-screen replay with 5 streams (p50 `27.4 ms`, 0 frame gaps over 50 ms) |
| Scrolling a 2,000-message chat | `120 fps`, `8.33 ms`, 0 late frames | Built-in 120 Hz screen, alone and while 5 chats stream |
| Resting memory (1600×1000) | `114.5 MB` GUI / `138.0 MB` app + daemon; `0.00 MB` left 20 s after quit | On-screen footprint at rest; daemon exits 20 s after quit when no agents or schedules are active |
| Memory per extra thread | `0.73 MB` | 5 vs 20 seeded threads on screen |
| Idle CPU | `0.144%` of one core | Diri-only on screen (`0.236%` including macOS system XPC helpers) |
| Prompt tokens (real multi-turn task) | `41,415` across 3 requests | Local replay proxy (`chars/4`, Claude CLI 2.1.346; `13,218` for a single hello turn) |
| Mid-turn `kill -9` recovery | Finishes alone in `21 s` | Real Claude CLI against local replay proxy; auto-resumes up to twice per message |
| Terminal parse | `973–1,020 MB/s` ASCII; `527 MB/s` CSI | Headless VT parser throughput |

## How we measure

We use three harnesses, depending on what is being tested:

- **Headless harness (`diri-odin --bench`)**: runs the real frame path, client delta path and a private daemon without a window. Used for VT parser throughput and regression checks.
- **On-screen window harness**: drives a signed window build and reads when each frame reaches the display through `CAMetalDrawable.presentedTime`. Used for launch-to-first-frame, chat open, typing and 120 fps scroll timings.
- **On-screen ADEMark-style replay runs**: drives a separate signed build with `ademark-native` screen capture and deterministic 80 tok/s replay fixtures in an isolated `HOME` directory. Used for cold echo, resting memory, idle CPU, per-thread weight, streaming typing lag and token counts.

## Reading the numbers

- **Active GPU memory**: while frames are actively drawing on macOS, the Metal driver holds roughly 190–225 MB until 1–2 seconds after the last frame. Memory while agents stream is therefore higher than the resting footprint above.
- **Display refresh rate**: on a 120 Hz screen, key-to-glass latency floors around 25 ms (two refreshes). An external 60 Hz display renders at 60 fps.
- **Replay scope**: our on-screen ADEMark-style runs ran on the same M4 Max without `sudo purge` and are not an official ADEMark run on a dedicated macOS user.
- **Platforms**: macOS is the only platform with published numbers so far. Linux and Windows measurements will be added once collected under the same harness.

## Full measurement log

Every raw table, per-round change, and reproduction step lives in [diri-odin/docs/bench.md on GitHub](https://github.com/cristicretu/diri/blob/main/diri-odin/docs/bench.md).
