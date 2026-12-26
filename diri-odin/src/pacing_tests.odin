package diri

import "core:math"
import "core:testing"

// Frame pacing decisions made by the display link (platform_macos.m, diri_pacing_*).
// Regression: with the working spinner animating at 20 Hz, every scroll frame reset the link to
// 20 Hz, so trackpad scroll alternated 8 ms and 25-50 ms frames.

TICK_PAUSE :: 0
TICK_SKIP :: 1
TICK_INPUT :: 2
TICK_ANIM :: 3

@(test)
pacing_scroll_during_ambient_anim_holds_full_rate :: proc(t: ^testing.T) {
	// Frame just rendered for a scroll event; the spinner still wants 20 Hz.
	testing.expect_value(t, diri_pacing_link_fps(false, true, 20, 120, 4.0), 120)
	testing.expect_value(t, diri_pacing_link_fps(false, true, 20, 120, 240.0), 120)
	// Input stream over: back to the spinner's own rate.
	testing.expect_value(t, diri_pacing_link_fps(false, true, 20, 120, 400.0), 20)
	// Full-rate animation runs at the display rate; pending input always does.
	testing.expect_value(t, diri_pacing_link_fps(false, true, 120, 120, 1e9), 120)
	testing.expect_value(t, diri_pacing_link_fps(true, true, 20, 120, 1e9), 120)
	testing.expect_value(t, diri_pacing_link_fps(true, false, 20, 120, 1e9), 120)
	// Idle: pause (0 frames).
	testing.expect_value(t, diri_pacing_link_fps(false, false, 20, 120, 1.0), 0)
	testing.expect_value(t, diri_pacing_link_fps(false, false, 120, 120, 1e9), 0)
}

@(test)
pacing_tick_keeps_spinner_cheap_and_input_immediate :: proc(t: ^testing.T) {
	// Input always renders on the next vsync, even mid ambient period.
	testing.expect_value(t, diri_pacing_on_tick(true, true, 20, 120, 2.0), TICK_INPUT)
	// Link held at 120 Hz with only the spinner animating: skip until 50 ms elapsed.
	testing.expect_value(t, diri_pacing_on_tick(false, true, 20, 120, 8.3), TICK_SKIP)
	testing.expect_value(t, diri_pacing_on_tick(false, true, 20, 120, 41.7), TICK_SKIP)
	testing.expect_value(t, diri_pacing_on_tick(false, true, 20, 120, 46.0), TICK_ANIM)
	testing.expect_value(t, diri_pacing_on_tick(false, true, 20, 120, 50.0), TICK_ANIM)
	// Full-rate animation: every vsync.
	testing.expect_value(t, diri_pacing_on_tick(false, true, 120, 120, 8.3), TICK_ANIM)
	testing.expect_value(t, diri_pacing_on_tick(false, true, 60, 60, 16.6), TICK_ANIM)
	// Nothing wanted: pause.
	testing.expect_value(t, diri_pacing_on_tick(false, false, 20, 120, 100.0), TICK_PAUSE)
}

@(test)
pacing_input_on_slow_link_renders_directly :: proc(t: ^testing.T) {
	// Link at the spinner's 20 Hz: render now instead of waiting up to 50 ms for its tick.
	testing.expect_value(t, diri_pacing_input_delay_ms(20, true, 120, 30.0), 0.0)
	// A frame went out 3 ms ago: wait for the rest of one vsync, never faster than the display.
	d := diri_pacing_input_delay_ms(20, true, 120, 3.0)
	testing.expect(t, d > 5.0 && d < 5.5, "waits out the remaining vsync")
	// Full-rate or paused link: the display link takes it on the next vsync.
	testing.expect(t, diri_pacing_input_delay_ms(120, true, 120, 30.0) < 0, "full-rate link handles input")
	testing.expect(t, diri_pacing_input_delay_ms(20, false, 120, 30.0) < 0, "paused link resumes at full rate")
}

@(test)
pacing_drains_a_full_queue_once :: proc(t: ^testing.T) {
	v :: 1000.0 / 120.0
	testing.expect(t, diri_pacing_drain(7.4, 1.0, v, 5000.0), "a cheap frame blocked on the queue: skip one refresh")
	testing.expect(t, !diri_pacing_drain(0.8, 1.0, v, 5000.0), "the usual short wait")
	testing.expect(t, !diri_pacing_drain(7.4, 9.0, v, 5000.0), "the work doesn't fit: the wait is real")
	testing.expect(t, !diri_pacing_drain(7.4, 1.0, v, 50.0), "not again right away")
}

// Simulates a trackpad scroll stream (event every 8.3 ms) while the spinner animates at 20 Hz,
// driving the same decisions the display link makes, and checks the frame intervals.
@(test)
pacing_sim_scroll_with_spinner_runs_at_display_rate :: proc(t: ^testing.T) {
	vsync: f64 = 1000.0 / 120.0
	link_fps: i32 = 20 // spinner running before the scroll starts
	last_frame: f64 = 0.0
	last_input: f64 = -1e9
	needs := false
	frames := 0
	worst: f64 = 0.0
	next_tick := vsync
	for i in 0 ..< 120 {
		now := f64(i) * vsync + 1.0 // events land mid-vsync
		// Input arrives.
		last_input = now
		needs = true
		delay := diri_pacing_input_delay_ms(link_fps, true, 120, now - last_frame)
		link_fps = 120
		if delay == 0 {
			if frames > 0 do worst = max(worst, now - last_frame)
			last_frame = now; frames += 1; needs = false
			link_fps = diri_pacing_link_fps(needs, true, 20, 120, now - last_input)
		}
		// Display link ticks up to the next event.
		for next_tick <= now + vsync {
			tick := diri_pacing_on_tick(needs, true, 20, 120, next_tick - last_frame)
			if tick == TICK_INPUT || tick == TICK_ANIM {
				if frames > 0 do worst = max(worst, next_tick - last_frame)
				last_frame = next_tick; frames += 1; needs = false
				link_fps = diri_pacing_link_fps(needs, true, 20, 120, next_tick - last_input)
			}
			next_tick += vsync
		}
		testing.expect_value(t, link_fps, 120)
	}
	testing.expect(t, frames >= 118, "one frame per scroll event")
	testing.expect(t, worst <= vsync * 1.6, "no scroll frame waits for the spinner's 50 ms grid")
}

@(test)
pacing_wake_immediate_only_when_idle_and_elapsed :: proc(t: ^testing.T) {
	// Paused link with >= 1 vsync elapsed: submit immediately so first scroll/click doesn't wait a vsync.
	testing.expect(t, diri_pacing_wake_immediate(false, 120, 10.0))
	testing.expect(t, diri_pacing_wake_immediate(false, 60, 20.0))
	// Paused link, but a frame was just rendered < 1 vsync ago: let CADisplayLink pace it.
	testing.expect(t, !diri_pacing_wake_immediate(false, 120, 3.0))
	// Link already running: let CADisplayLink or slow-link delay handle it.
	testing.expect(t, !diri_pacing_wake_immediate(true, 120, 50.0))
}

@(test)
pacing_probe_hz_tracks_monitor_rate :: proc(t: ^testing.T) {
	p: Diri_Hz_Probe
	hz: i32 = 60

	// 3 frames aren't enough to switch yet; the 4th locks onto 240 Hz (239.76 Hz panel = 4.17 ms).
	for i in 0 ..< 3 {
		hz = diri_pacing_probe_hz(&p, 4.17, hz)
		testing.expectf(t, hz == 60, "sample %d should not switch early: got %d", i, hz)
	}
	hz = diri_pacing_probe_hz(&p, 4.17, hz)
	testing.expect_value(t, hz, 240)

	// One hitch frame resets the window without changing the detected rate.
	hz = diri_pacing_probe_hz(&p, 4.17, hz)
	hz = diri_pacing_probe_hz(&p, 12.5, hz)
	hz = diri_pacing_probe_hz(&p, 4.17, hz)
	testing.expect_value(t, hz, 240)

	// Moving the window onto a 60 Hz monitor updates cleanly after 4 steady frames.
	for _ in 0 ..< 4 {
		hz = diri_pacing_probe_hz(&p, 16.67, hz)
	}
	testing.expect_value(t, hz, 60)

	// 144 Hz panel (143.98 Hz = 6.945 ms) snaps to 144 Hz.
	for _ in 0 ..< 4 {
		hz = diri_pacing_probe_hz(&p, 6.945, hz)
	}
	testing.expect_value(t, hz, 144)

	// Out-of-range, NaN, and corrupted sample-count inputs are safely ignored.
	hz = diri_pacing_probe_hz(&p, 1000.0, hz)
	hz = diri_pacing_probe_hz(&p, 0.2, hz)
	hz = diri_pacing_probe_hz(&p, math.nan_f32(), hz)
	testing.expect_value(t, hz, 144)
	p.n = 99
	for _ in 0 ..< 4 {
		hz = diri_pacing_probe_hz(&p, 8.33, hz)
	}
	testing.expect_value(t, hz, 120)
}
