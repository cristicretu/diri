package diri

import "core:math"
import "core:testing"

// Springs and eases over different frame rates (fluid_system.odin), and the hashes (pseudo_random.odin).

@(private = "file")
Curve :: struct {name: string, duration, bounce: f32}

// One of each kind, and two a hair either side of critical, where the closed form divides by almost nothing.
@(private = "file")
CURVES := [?]Curve{
	{"critical", 0.16, 0},
	{"swings", 0.38, 0.12},
	{"swings a lot", 0.5, 0.6},
	{"creeps", 0.2, -0.5},
	{"creeps slowly", 0.3, -3},
	{"almost critical, swinging", 0.3, 0.0011},
	{"almost critical, creeping", 0.3, -0.0011},
}

// Runs `s` for `seconds` in frames of 1/hz. eps 0: never called finished, so only the curve is compared.
@(private = "file")
run :: proc(s: Spring, c: Curve, seconds, hz: f32) -> Spring {
	s := s
	for _ in 0 ..< int(math.round(seconds * hz)) do _ = spring_step(&s, 1 / hz, c.duration, c.bounce, eps = 0)
	return s
}

@(private = "file")
same :: proc(t: ^testing.T, a, b: Spring, what: string, name: string, loc := #caller_location) {
	// The speed runs to dozens of units a second, so it gets its own scale.
	testing.expectf(t, abs(a.value - b.value) < 2e-5 && abs(a.vel - b.vel) < 1e-3, "%s, %s: %v %v, not %v %v", name, what, a.value, a.vel, b.value, b.vel, loc = loc)
}

@(test)
test_spring_is_the_same_at_any_frame_rate :: proc(t: ^testing.T) {
	for c in CURVES do for v0 in ([3]f32{0, 12, -12}) {
		start := Spring{value = 0, target = 1, vel = v0}
		want := run(start, c, 0.4, 60)
		same(t, run(start, c, 0.4, 30), want, "30 Hz", c.name)
		same(t, run(start, c, 0.4, 120), want, "120 Hz", c.name)
		same(t, run(start, c, 0.4, 240), want, "240 Hz", c.name)

		// 100 ms of frames, one 200 ms hitch, 100 ms of frames.
		hitch := run(start, c, 0.1, 60)
		_ = spring_step(&hitch, 0.2, c.duration, c.bounce, eps = 0)
		hitch = run(hitch, c, 0.1, 60)
		same(t, hitch, want, "a 200 ms hitch", c.name)

		// And no steady rate at all.
		ragged := start
		for dt in ([?]f32{0.004, 0.051, 0.0005, 0.12, 0.0167, 0.0083, 0.0995, 0.1}) do _ = spring_step(&ragged, dt, c.duration, c.bounce, eps = 0)
		same(t, ragged, want, "ragged frames", c.name)
	}
}

// Against the equation itself, in steps far too small to matter.
@(test)
test_spring_solves_the_equation :: proc(t: ^testing.T) {
	for c in CURVES {
		om, ze := spring_params(c.duration, c.bounce)
		omega, zeta := f64(om), f64(ze)
		d, v: f64 = -1, 5
		h := 1e-6
		for _ in 0 ..< 150_000 { // midpoint rule
			a := -omega * omega * d - 2 * zeta * omega * v
			dm, vm := d + v * h / 2, v + a * h / 2
			d += vm * h
			v += (-omega * omega * dm - 2 * zeta * omega * vm) * h
		}
		gd, gv := spring_solve(-1, 5, omega, zeta, 0.15)
		testing.expectf(t, abs(gd - d) < 1e-6 && abs(gv - v) < 1e-4, "%s: %v %v, not %v %v", c.name, gd, gv, d, v)
	}
}

@(test)
test_spring_keeps_its_speed_when_turned_round :: proc(t: ^testing.T) {
	for c in CURVES {
		s := Spring{value = 0, target = 1}
		_ = spring_step(&s, 0.04, c.duration, c.bounce)
		before := s
		testing.expect(t, before.vel > 1, "it is on its way")
		s.target = 0
		_ = spring_step(&s, 1e-5, c.duration, c.bounce)
		testing.expectf(t, abs(s.vel - before.vel) < abs(before.vel) * 0.01, "%s: %v became %v", c.name, before.vel, s.vel)
		testing.expectf(t, abs(s.value - before.value) < 1e-3, "%s: and it doesn't jump", c.name)
	}
	// The zoom view opens with a bounce and closes without: the curve changes as well as the target.
	s := Spring{value = 0, target = 1}
	_ = spring_step(&s, 0.08, 0.38, 0.12)
	v := s.vel
	top := s.value
	s.target = 0
	_ = spring_step(&s, 1e-5, 0.38, 0)
	testing.expectf(t, abs(s.vel - v) < v * 0.01, "%v became %v", v, s.vel)
	_ = spring_step(&s, 1.0 / 120, 0.38, 0)
	testing.expect(t, s.value > top, "it carries on a little before it turns")
}

// Opacities and widths: however often a plain spring is turned round, it stays between its targets.
@(test)
test_spring_without_bounce_stays_between_its_targets :: proc(t: ^testing.T) {
	seed: u64 = 7
	s := spring_init(0)
	for _ in 0 ..< 20_000 {
		if splitmix64(&seed) % 9 == 0 do s.target = 1 - s.target
		_ = spring_step(&s, hash_unit(u32(splitmix64(&seed) >> 32)) * 0.05, 0.16)
		if !testing.expectf(t, s.value >= 0 && s.value <= 1, "left for %v", s.value) do return
	}
}

@(test)
test_spring_comes_to_rest :: proc(t: ^testing.T) {
	// 300 points across a window, in points: there in about its duration, with no tail of frames behind it.
	count :: proc(hz, from, to, duration, eps: f32) -> (seconds: f32, s: Spring) {
		s = Spring{value = from, target = to}
		n := 1
		for spring_step(&s, 1 / hz, duration, eps = eps) && n < 10_000 do n += 1
		return f32(n) / hz, s
	}
	for hz in ([4]f32{30, 60, 120, 240}) {
		sec, s := count(hz, 100, 400, 0.16, SPRING_EPS_PX)
		testing.expectf(t, sec > 0.12 && sec < 0.2 + 1 / hz, "%v Hz: %v s", hz, sec)
		testing.expect(t, s.value == 400 && s.vel == 0, "exactly there")
		sec, s = count(hz, 0, 1, 0.16, SPRING_EPS)
		testing.expectf(t, sec > 0.12 && sec < 0.25 + 1 / hz, "%v Hz, 0 to 1: %v s", hz, sec)
		testing.expect(t, s.value == 1 && s.vel == 0)
	}
	// Passing through the target at speed is not arriving.
	s := Spring{value = 1, target = 1, vel = 10}
	testing.expect(t, spring_step(&s, 1.0 / 120, 0.38, 0.12) && s.value > 1, "it goes through")
	// At rest: no frames, no change. No time: no change either, but still going.
	s = spring_init(0.25)
	testing.expect(t, !spring_step(&s, 1.0 / 60) && s == spring_init(0.25))
	s.target = 1
	testing.expect(t, spring_step(&s, 0) && s.value == 0.25 && s.vel == 0)
	// A window that slept: far past the end, in one go.
	for c in CURVES {
		s = Spring{value = 0, target = 1, vel = 40}
		testing.expectf(t, !spring_step(&s, 60, c.duration, c.bounce) && s == spring_init(1), "%s: %v", c.name, s)
	}
}

// ── Eases ────────────────────────────────────────────────────────────────────

@(test)
test_eases_are_the_same_at_any_frame_rate :: proc(t: ^testing.T) {
	ease :: proc(hz: f32) -> (x: f32) {
		for _ in 0 ..< int(hz / 5) do x += (1 - x) * ease_k(1 / hz, 0.1)
		return
	}
	for hz in ([4]f32{30, 60, 120, 240}) do testing.expectf(t, abs(ease(hz) - (1 - math.exp(f32(-2)))) < 1e-4, "%v Hz: %v", hz, ease(hz))
	testing.expect(t, ease_k(0, 0.1) == 0 && ease_k(-1, 0.1) == 0 && ease_k(60, 0.1) == 1)

	// What is inside a dragged card trails a hand going 600 points a second by the same amount.
	lag :: proc(hz: f32) -> (l: f32) {
		for _ in 0 ..< int(hz / 5) do _ = lag_step(&l, 600 / hz, 1 / hz, 100)
		return
	}
	at60 := lag(60)
	testing.expect(t, at60 < -3, "behind it")
	for hz in ([3]f32{30, 120, 240}) do testing.expectf(t, abs(lag(hz) - at60) < 0.01, "%v Hz: %v, not %v", hz, lag(hz), at60)
	l := at60
	n := 0
	for lag_step(&l, 0, 1.0 / 60, 100) && n < 100 do n += 1
	testing.expect(t, l == 0 && n < 20, "and catches up when it stops")
}

@(test)
test_canvas_throw_is_the_same_at_any_frame_rate :: proc(t: ^testing.T) {
	// A hand going 900 points a second, reported by a 60 Hz and a 120 Hz pointer.
	speed :: proc(hz: f32) -> f32 {
		v: Pointer_Velocity
		n := int(hz / 5)
		for k in 0 ..= n do vel_push(&v, 900 * f32(k) / hz, 0, 1 + f64(k) / f64(hz))
		vx, _ := vel_at(&v, 1 + f64(n) / f64(hz))
		return vx
	}
	for hz in ([4]f32{30, 60, 120, 240}) do testing.expectf(t, abs(speed(hz) - 900) < 1, "%v Hz: %v", hz, speed(hz))
	// Let go, it covers the same ground.
	coast :: proc(hz: f32) -> (x, v: f32) {
		v = 900
		for _ in 0 ..< int(hz / 5) {
			by: f32
			by, v = canvas_coast(v, 1 / hz, 0.3)
			x += by
		}
		return
	}
	x60, v60 := coast(60)
	for hz in ([3]f32{30, 120, 240}) {
		x, v := coast(hz)
		testing.expectf(t, abs(x - x60) < 0.05 && abs(v - v60) < 0.05, "%v Hz: %v %v, not %v %v", hz, x, v, x60, v60)
	}
}

@(test)
test_voice_bars_are_the_same_at_any_frame_rate :: proc(t: ^testing.T) {
	bars :: proc(hz: f32, on: bool) -> (out: [VOICE_WAVEFORM_BARS]f32) {
		v := new(Voice_State, context.temp_allocator)
		v.stt_phase = .Listening
		if !on do v.stt_waveform_bars = 0.8
		for _ in 0 ..< int(hz / 20) do _, _, _ = voice_apply_stt_frame(v, 1 / hz, on, on ? 0.8 : 0, "", false, false)
		return v.stt_waveform_bars
	}
	defer free_all(context.temp_allocator)
	for hz in ([2]f32{120, 240}) {
		down60, down := bars(60, false), bars(hz, false)
		up60, up := bars(60, true), bars(hz, true)
		for i in 0 ..< VOICE_WAVEFORM_BARS {
			testing.expectf(t, abs(down[i] - down60[i]) < 1e-3, "%v Hz, falling: %v, not %v", hz, down[i], down60[i])
			testing.expectf(t, abs(up[i] - up60[i]) < 0.03, "%v Hz, rising: %v, not %v", hz, up[i], up60[i]) // the level itself moves between frames
		}
	}
	testing.expect(t, bars(60, false)[0] > 0 && bars(60, false)[0] < 0.4, "they fall, not vanish")
}

// ── Hashes ───────────────────────────────────────────────────────────────────

// The expected numbers were worked out apart from the app. The shaders run the same integer steps.
@(test)
test_hashes_are_repeatable :: proc(t: ^testing.T) {
	for p in ([5][2]u32{{0, 0}, {1, 0x688990c0}, {2, 0xd1132181}, {12345, 0x912efcf7}, {0xffffffff, 0x6768824a}}) do testing.expect_value(t, hash_u32(p[0]), p[1])
	testing.expect_value(t, hash_mix(1, 2, 3), u32(0xb99e8bf8))
	testing.expect_value(t, hash_mix(2, 1, 3), u32(0xe97a8a75)) // the order counts
	testing.expect(t, hash_unit(0) == 0 && hash_unit(0xffffffff) < 1)
	state: u64 = 1234567 // the reference sequence of SplitMix64
	for want in ([5]u64{6457827717110365317, 3203168211198807973, 9817491932198370423, 4593380528125082431, 16408922859458223821}) do testing.expect_value(t, splitmix64(&state), want)

	// Neighbours share nothing: ten equal bins of 0 ..< 1 fill evenly from whole numbers in a row.
	bins: [10]int
	for i in 0 ..< 10_000 do bins[int(hash_unit(hash_u32(u32(i))) * 10)] += 1
	for n, i in bins do testing.expectf(t, n > 880 && n < 1120, "bin %d holds %d", i, n)
}

@(test)
test_sound_detune_is_repeatable_and_small :: proc(t: ^testing.T) {
	for want, i in ([4]f32{0.99725047, 1.00950094, 0.9948373, 1.01048753}) do testing.expectf(t, abs(wl_sfx_detune(u32(i + 1)) - want) < 1e-6, "sound %d: %v", i + 1, wl_sfx_detune(u32(i + 1)))
	for n in u32(0) ..< 1000 do testing.expect(t, abs(wl_sfx_detune(n) - 1) <= 0.01501 && wl_sfx_detune(n) != wl_sfx_detune(n + 1))
}

// Same clock, same start; the corner it starts in says nothing about the way it sets off.
@(test)
test_screensaver_start_is_repeatable_and_even :: proc(t: ^testing.T) {
	seen: [4][4]int // quarter of the screen it starts in, way it goes
	for i in 0 ..< 4000 {
		a, b: Screensaver
		a.fake_clock, b.fake_clock = true, true
		now := f64(i) * 0.137
		ss_start(&a, now, 1200, 800)
		ss_start(&b, now, 1200, 800)
		if !testing.expect(t, a.pos == b.pos && a.vel == b.vel, "the same start twice") do return
		room := ss_room(1200, 800)
		q := (a.pos[0] > room[0] / 2 ? 1 : 0) + (a.pos[1] > room[1] / 2 ? 2 : 0)
		seen[q][(a.vel[0] > 0 ? 1 : 0) + (a.vel[1] > 0 ? 2 : 0)] += 1
	}
	for row, q in seen do for n, d in row do testing.expectf(t, n > 180 && n < 320, "quarter %d, way %d: %d times, not about 250", q, d, n)
}
