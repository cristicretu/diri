package diri

import "core:testing"
import "core:time"

// ── Timed redraws for time labels ────────────────────────────────────────────
// The app draws only on events. A label that reads the clock ("Thinking · 4s", a sidebar row's
// "5m") changes on its own, so the frame that draws it notes when its text next changes and asks
// for one redraw then: once a second for a seconds counter, once a minute for "5m", once an hour
// for "3h". This replaces keeping the window drawing at 20 Hz while an agent works just to move
// a seconds counter. A covered or minimized window gets no timed wakes (platform_macos.m) and
// redraws when it is shown again.

@(private = "file")
g_idle_next_change: i64 // unix second when the earliest label drawn this frame changes; 0 = none

// A label drawn this frame changes at unix second `t`.
idle_label_changes_at :: proc(t: i64) {
	if t <= 0 do return
	if g_idle_next_change == 0 || t < g_idle_next_change do g_idle_next_change = t
}

// A seconds counter drawn this frame ("42s", "1m 12s") changes at the next wall-clock second.
idle_label_tick_seconds :: proc() {
	idle_label_changes_at(diri_now_unix() + 1)
}

// When sbg_age_label(now, ts) next reads differently.
sbg_age_next_change :: proc(now, ts: i64) -> i64 {
	if ts <= 0 do return 0
	d := max(0, now - ts)
	step: i64 = d < 3600 ? 60 : d < 86400 ? 3600 : d < 7 * 86400 ? 86400 : 7 * 86400
	if d < 60 do return ts + 60
	return ts + (d / step + 1) * step
}

idle_ticks_frame_end :: proc() {
	t := g_idle_next_change
	g_idle_next_change = 0
	if t <= 0 do return
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	now_s := now_ms / 1000
	// Coalesce slow relative-age labels (sidebar "1m", "2m", ...) onto a shared minute boundary
	// so N idle threads wake the renderer at most once per minute instead of N staggered times.
	// When unfocused, skip slow age wakes entirely — the window repaints on focus/exposure.
	if t > now_s + 2 {
		if !diri_os_window_is_key() do return
		t = ((t + 59) / 60) * 60
	}
	// A few ms past the boundary so the frame reads the new second.
	diri_os_request_render_after(max(1.0, f64(t * 1000 - now_ms) + 5.0))
}

@(test)
test_sbg_age_next_change_on_label_boundaries :: proc(t: ^testing.T) {
	buf, buf2: [16]u8
	ts := i64(1_800_000_000)
	for d in ([]i64{0, 59, 60, 61, 3599, 3600, 7199, 86399, 86400, 6 * 86400 + 5, 7 * 86400, 20 * 86400}) {
		now := ts + d
		at := sbg_age_next_change(now, ts)
		testing.expectf(t, at > now, "d=%d: next change %d after now %d", d, at, now)
		// Unchanged up to the second before, changed at it.
		testing.expectf(t, sbg_age_label(buf[:], at - 1, ts, .EN) == sbg_age_label(buf2[:], now, ts, .EN), "d=%d: same label until then", d)
		testing.expectf(t, sbg_age_label(buf[:], at, ts, .EN) != sbg_age_label(buf2[:], now, ts, .EN), "d=%d: new label at %d", d, at)
	}
}
