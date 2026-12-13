package diri

import "core:math"
import "core:testing"
import "core:time"

// ── Caret blink ──────────────────────────────────────────────────────────────
// One blink clock for every text caret the app draws (composer, palette, notes, URL bar, terminal
// cursor). Matches NSTextView: visible 530 ms, hidden 530 ms, back to visible on any keystroke,
// click, or caret move, and no caret at all while the window is not key.
//
// Idle cost: the app renders only on events, so a blinking caret asks the platform for exactly one
// redraw at its next toggle (diri_os_request_render_after): ~2 frames per second while it blinks,
// and none once it settles to a steady caret CARET_BLINK_STOP_SEC after the last input.
//
// Callers: caret_frame_begin at the top of app_frame, caret_visible wherever a caret is drawn,
// caret_frame_end once all carets of the frame are drawn.

CARET_ON_SEC :: 0.53
CARET_OFF_SEC :: 0.53
CARET_MAX_PER_FRAME :: 8
// After this long with no input or caret move the caret stops blinking and stays visible, so an
// idle focused window makes no wakeups at all (it was ~1.9 frames/s forever: the only timed wake
// left in an idle app, `diri-odin --bench soak`). Ten whole periods: the stop lands on the start
// of a visible phase, so the last blink wake is the one that shows the caret for good.
CARET_BLINK_STOP_SEC :: 10 * (CARET_ON_SEC + CARET_OFF_SEC)
CARET_EARLY_SEC :: 0.002 // a wake that fires a hair before its toggle still counts as the toggle

Caret_Blink :: struct {
	clock_start:   time.Tick,
	clock_started: bool,
	now:           f64, // seconds on the caret clock, fixed for the whole frame
	reset_at:      f64, // start of the current visible phase
	window_key:    bool,
	rects:         [CARET_MAX_PER_FRAME][4]f32, // carets drawn this frame, in draw order
	prev_rects:    [CARET_MAX_PER_FRAME][4]f32,
	count:         int,
	prev_count:    int,
	blinking:      bool, // a blinking caret was drawn this frame
	wake_at:       f64, // toggle time already handed to the platform (0 = none)
	wakes:         int, // redraw requests issued (tests, perf probes)
}

g_caret: Caret_Blink

// Pure phase: whether the caret shows at `now`, and when that next changes.
caret_phase :: proc(reset_at, now: f64) -> (visible: bool, next_toggle: f64) {
	period :: CARET_ON_SEC + CARET_OFF_SEC
	t := max(0.0, now - reset_at) + CARET_EARLY_SEC
	cycles := math.floor(t / period)
	base := reset_at + cycles * period
	if t - cycles * period < CARET_ON_SEC do return true, base + CARET_ON_SEC
	return false, base + period
}

caret_reset :: proc(cb: ^Caret_Blink) {
	cb.reset_at = cb.now
}

caret_clock_now :: proc(cb: ^Caret_Blink) -> f64 {
	if !cb.clock_started {
		cb.clock_start = time.tick_now()
		cb.clock_started = true
	}
	return time.duration_seconds(time.tick_since(cb.clock_start))
}

// Typing, IME composition and clicks restart the visible phase so input never lands on a hidden caret.
caret_frame_begin_at :: proc(cb: ^Caret_Blink, events: []Event, now: f64, window_key: bool) {
	cb.now = now
	cb.prev_rects = cb.rects
	cb.prev_count = cb.count
	cb.count = 0
	cb.blinking = false
	if window_key && !cb.window_key do caret_reset(cb)
	cb.window_key = window_key
	for ev in events {
		#partial switch ev.kind {
		case .Key_Down, .Text, .IME_Marked, .Mouse_Down, .Right_Mouse_Down:
			caret_reset(cb)
			return
		}
	}
}

caret_frame_begin :: proc(events: []Event) {
	caret_frame_begin_at(&g_caret, events, caret_clock_now(&g_caret), diri_os_window_is_key())
}

// Every caret drawer asks this before drawing. `r` is the caret rect: a caret that appears or moves
// (focus change, arrow keys, terminal output) restarts the visible phase. `blink = false` is a steady
// caret (terminal DECSCUSR steady shapes). `keep_when_inactive` keeps drawing a steady caret while
// the window is not key (terminal cursors); text fields hide theirs like AppKit.
// Set while the session draws shrunk onto its canvas tile (canvas.odin): no caret, nothing blinks.
g_caret_hidden: bool

caret_visible_in :: proc(cb: ^Caret_Blink, r: [4]f32, blink := true, keep_when_inactive := false) -> bool {
	k := cb.count
	cb.count += 1
	if k < CARET_MAX_PER_FRAME {
		if k >= cb.prev_count || cb.prev_rects[k] != r do caret_reset(cb)
		cb.rects[k] = r
	}
	if g_caret_hidden do return false
	if !cb.window_key do return keep_when_inactive
	if !blink do return true
	if cb.now - cb.reset_at + CARET_EARLY_SEC >= CARET_BLINK_STOP_SEC do return true // settled: steady
	cb.blinking = true
	vis, _ := caret_phase(cb.reset_at, cb.now)
	return vis
}

caret_visible :: proc(x, y, w, h: f32, blink := true, keep_when_inactive := false) -> bool {
	return caret_visible_in(&g_caret, {x, y, w, h}, blink, keep_when_inactive)
}

// Seconds until the next blink toggle, or -1 when nothing blinks. Records the wake so a frame that
// re-runs before the toggle (typing, hover) does not queue another redraw for the same boundary.
caret_frame_end_in :: proc(cb: ^Caret_Blink) -> (delay_sec: f64, request: bool) {
	if !cb.blinking {
		cb.wake_at = 0
		return -1, false
	}
	_, next := caret_phase(cb.reset_at, cb.now)
	delay_sec = max(0.001, next - cb.now)
	request = cb.wake_at != next
	if request {
		cb.wake_at = next
		cb.wakes += 1
	}
	return
}

caret_frame_end :: proc() {
	if delay, req := caret_frame_end_in(&g_caret); req {
		diri_os_request_render_after(delay * 1000.0)
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_caret_phase_toggles_every_530ms :: proc(t: ^testing.T) {
	v, nxt := caret_phase(10.0, 10.0)
	testing.expect(t, v)
	testing.expect(t, math.abs(nxt - 10.53) < 1e-9)
	v, nxt = caret_phase(10.0, 10.52)
	testing.expect(t, v)
	v, nxt = caret_phase(10.0, 10.53)
	testing.expect(t, !v)
	v, _ = caret_phase(10.0, 10.5295) // timer fired 0.5 ms early: already the hidden phase
	testing.expect(t, !v)
	testing.expect(t, math.abs(nxt - 11.06) < 1e-9)
	v, nxt = caret_phase(10.0, 11.06)
	testing.expect(t, v)
	testing.expect(t, math.abs(nxt - 11.59) < 1e-9)
	// Clock before reset (never negative phase): visible.
	v, _ = caret_phase(10.0, 9.0)
	testing.expect(t, v)
}

@(test)
test_caret_resets_on_input_and_move :: proc(t: ^testing.T) {
	cb: Caret_Blink
	r := [4]f32{100, 20, 1.5, 18}
	caret_frame_begin_at(&cb, nil, 0.0, true)
	testing.expect(t, caret_visible_in(&cb, r))
	_, _ = caret_frame_end_in(&cb)

	// Idle 0.6 s: hidden.
	caret_frame_begin_at(&cb, nil, 0.6, true)
	testing.expect(t, !caret_visible_in(&cb, r))
	_, _ = caret_frame_end_in(&cb)

	// A keystroke in the hidden phase shows the caret immediately.
	key := [1]Event{Event{kind = .Key_Down}}
	caret_frame_begin_at(&cb, key[:], 0.7, true)
	testing.expect(t, caret_visible_in(&cb, r))
	_, _ = caret_frame_end_in(&cb)

	// Hidden again later, then the caret moves (arrow key, terminal output): visible.
	caret_frame_begin_at(&cb, nil, 1.3, true)
	testing.expect(t, !caret_visible_in(&cb, r))
	_, _ = caret_frame_end_in(&cb)
	caret_frame_begin_at(&cb, nil, 1.31, true)
	testing.expect(t, caret_visible_in(&cb, [4]f32{108, 20, 1.5, 18}))
	_, _ = caret_frame_end_in(&cb)

	// Mouse moves do not reset.
	mv := [1]Event{Event{kind = .Mouse_Move}}
	caret_frame_begin_at(&cb, mv[:], 1.9, true)
	testing.expect(t, !caret_visible_in(&cb, [4]f32{108, 20, 1.5, 18}))
}

@(test)
test_caret_hidden_when_window_not_key :: proc(t: ^testing.T) {
	cb: Caret_Blink
	r := [4]f32{0, 0, 1.5, 18}
	caret_frame_begin_at(&cb, nil, 0.0, false)
	testing.expect(t, !caret_visible_in(&cb, r))
	testing.expect(t, caret_visible_in(&cb, r, keep_when_inactive = true), "terminal keeps a steady cursor")
	_, req := caret_frame_end_in(&cb)
	testing.expect(t, !req, "an inactive window schedules no blink wakes")
	// Becoming key restarts the visible phase.
	caret_frame_begin_at(&cb, nil, 5.8, true)
	testing.expect(t, caret_visible_in(&cb, r))
}

@(test)
test_caret_steady_requests_no_wake :: proc(t: ^testing.T) {
	cb: Caret_Blink
	caret_frame_begin_at(&cb, nil, 0.0, true)
	testing.expect(t, caret_visible_in(&cb, {0, 0, 2, 16}, blink = false))
	_, req := caret_frame_end_in(&cb)
	testing.expect(t, !req)
	// No caret at all: nothing scheduled.
	caret_frame_begin_at(&cb, nil, 0.1, true)
	_, req = caret_frame_end_in(&cb)
	testing.expect(t, !req)
}

// Idle focused field: the only frames are the ones the caret asks for, one per toggle.
@(test)
test_caret_idle_wakes_only_at_toggles :: proc(t: ^testing.T) {
	cb: Caret_Blink
	r := [4]f32{40, 10, 1.5, 18}
	now := 0.0
	frames := 0
	shown := 0
	for now < 10.0 {
		caret_frame_begin_at(&cb, nil, now, true)
		if caret_visible_in(&cb, r) do shown += 1
		frames += 1
		delay, req := caret_frame_end_in(&cb)
		testing.expect(t, req, "each wake frame schedules the next toggle")
		_, boundary := caret_phase(cb.reset_at, now)
		testing.expect(t, math.abs((now + delay) - boundary) < 1e-6, "wake lands on the toggle boundary")
		now += delay
	}
	// 10 s / 0.53 s = ~19 frames: about 2 renders per second, half of them showing the caret.
	testing.expect(t, frames >= 18 && frames <= 20)
	testing.expect(t, shown >= 9 && shown <= 10)

	// Extra frames before the boundary (hover, typing) do not queue duplicate wakes.
	caret_frame_begin_at(&cb, nil, now + 0.01, true)
	_ = caret_visible_in(&cb, r)
	_, _ = caret_frame_end_in(&cb)
	w := cb.wakes
	caret_frame_begin_at(&cb, nil, now + 0.02, true)
	_ = caret_visible_in(&cb, r)
	_, req := caret_frame_end_in(&cb)
	testing.expect(t, !req)
	testing.expect_value(t, cb.wakes, w)
}

// An idle focused field blinks for CARET_BLINK_STOP_SEC, ends visible, then asks for no frames.
@(test)
test_caret_settles_visible_and_stops_waking :: proc(t: ^testing.T) {
	cb: Caret_Blink
	r := [4]f32{40, 10, 1.5, 18}
	now := 0.0
	frames := 0
	last_vis := false
	for frames < 100 {
		caret_frame_begin_at(&cb, nil, now, true)
		last_vis = caret_visible_in(&cb, r)
		frames += 1
		delay, req := caret_frame_end_in(&cb)
		if !req do break
		now += delay
	}
	testing.expect(t, last_vis, "the caret ends visible")
	testing.expect(t, math.abs(now - CARET_BLINK_STOP_SEC) < 1e-6, "the last wake is the stop boundary")
	testing.expect(t, frames >= 19 && frames <= 21)
	// Much later: still steady, still no wake.
	caret_frame_begin_at(&cb, nil, now + 60, true)
	testing.expect(t, caret_visible_in(&cb, r))
	_, req := caret_frame_end_in(&cb)
	testing.expect(t, !req)
	// Typing restarts the blink.
	ev := [1]Event{{kind = .Key_Down}}
	caret_frame_begin_at(&cb, ev[:], now + 61, true)
	_ = caret_visible_in(&cb, r)
	_, req = caret_frame_end_in(&cb)
	testing.expect(t, req)
}
