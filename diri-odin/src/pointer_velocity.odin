package diri

import "core:math"
import "core:testing"

// How fast the fingers were moving when they let go. Measured over the last 100 ms of samples, each
// at the time its event happened: distance over time, so a 60 Hz mouse and a 240 Hz pen that move
// alike read alike, whatever the frames between them did. A hand that stopped before lifting reads 0.

VEL_SAMPLES  :: 20
VEL_WINDOW_S :: 0.1
VEL_MIN_S    :: 1.0 / 120 // a first sample and a release closer than this say nothing about speed

Pointer_Velocity :: struct {
	x, y: [VEL_SAMPLES]f32,
	t:    [VEL_SAMPLES]f64,
	next: int, // where the next sample goes
	n:    int,
}

// Starts a gesture over. Its first sample is where the pointer went down, or the first move that a
// trackpad gesture reports.
vel_reset :: proc(v: ^Pointer_Velocity) {
	v.next, v.n = 0, 0
}

vel_push :: proc(v: ^Pointer_Velocity, x, y: f32, t: f64) {
	v.x[v.next], v.y[v.next], v.t[v.next] = x, y, t
	v.next = (v.next + 1) % VEL_SAMPLES
	v.n = min(v.n + 1, VEL_SAMPLES)
}

// Units per second at `now`, the release event's own time.
vel_at :: proc(v: ^Pointer_Velocity, now: f64) -> (vx, vy: f32) {
	if v.n < 2 do return
	last := (v.next + VEL_SAMPLES - 1) % VEL_SAMPLES
	i, back := last, 0
	for back < v.n - 1 && now - v.t[i] <= VEL_WINDOW_S {
		i = (i + VEL_SAMPLES - 1) % VEL_SAMPLES
		back += 1
	}
	if back == 0 do return // the newest sample is older than the window: they had stopped
	dt := f32(max(now - v.t[i], VEL_MIN_S))
	return (v.x[last] - v.x[i]) / dt, (v.y[last] - v.y[i]) / dt
}

@(test)
test_pointer_velocity_is_the_same_at_every_sample_rate :: proc(t: ^testing.T) {
	// 900 pt/s right, 300 pt/s up, for half a second, after 30 days of uptime.
	for hz in ([]int{60, 120, 240}) {
		v: Pointer_Velocity
		t0 := 30.0 * 86400
		n := hz / 2
		for k in 0 ..= n do vel_push(&v, 100 + 900 * f32(k) / f32(hz), 500 - 300 * f32(k) / f32(hz), t0 + f64(k) / f64(hz))
		vx, vy := vel_at(&v, t0 + f64(n) / f64(hz))
		testing.expectf(t, abs(vx - 900) < 9 && abs(vy + 300) < 3, "%d Hz: %v %v", hz, vx, vy)
	}
}

@(test)
test_pointer_velocity_edges :: proc(t: ^testing.T) {
	v: Pointer_Velocity
	vx, vy := vel_at(&v, 5)
	testing.expect(t, vx == 0 && vy == 0, "no samples")
	vel_push(&v, 10, 10, 5)
	vx, _ = vel_at(&v, 5)
	testing.expect(t, vx == 0, "one sample")
	vel_push(&v, 20, 10, 5)
	vx, _ = vel_at(&v, 5)
	testing.expect(t, !math.is_inf(vx) && vx <= 10.0 * 120 + 1, "no time between them: bounded")

	// A fast drag, then a hold of 150 ms before letting go: they had stopped.
	vel_reset(&v)
	for k in 0 ..< 12 do vel_push(&v, f32(k) * 20, 0, 1 + f64(k) / 120)
	vx, _ = vel_at(&v, 1 + 11.0 / 120 + 0.15)
	testing.expect_value(t, vx, 0)

	// Slow then fast: only the last tenth of a second counts.
	vel_reset(&v)
	x: f32
	for k in 0 ..< 60 {
		if k > 0 do x += k < 40 ? 1 : 10
		vel_push(&v, x, 0, 1 + f64(k) / 120)
	}
	vx, _ = vel_at(&v, 1 + 59.0 / 120)
	testing.expectf(t, abs(vx - 1200) < 1, "%v", vx)

	// One late event does not swing it: the same motion, one sample 6 ms off.
	vel_reset(&v)
	for k in 0 ..= 30 {
		at := 1 + f64(k) / 120
		vel_push(&v, f32(k) * 5, 0, k == 25 ? at + 0.006 : at)
	}
	vx, _ = vel_at(&v, 1 + 30.0 / 120)
	testing.expectf(t, abs(vx - 600) < 6, "%v", vx)
}
