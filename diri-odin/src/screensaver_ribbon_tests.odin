package diri

import "core:math"
import "core:math/linalg"
import "core:testing"

// A few minutes of flight at several window shapes: the course never jumps, the camera never does
// either, it comes down behind the ribbon and is back up, window side up, for every d.
@(test)
test_sr_flight_is_smooth_at_every_window_shape :: proc(t: ^testing.T) {
	sr_check_flight(t, false)
}

@(test)
test_sr_flight_is_smooth_at_christmas :: proc(t: ^testing.T) {
	sr_check_flight(t, true)
}

@(private = "file")
sr_check_flight :: proc(t: ^testing.T, christmas: bool) {
	dl_quads := make([]Quad, 16384)
	defer delete(dl_quads)
	s := new(Sr_State)
	defer free(s)
	for size, si in ([5][2]f32{{1280, 800}, {500, 900}, {3440, 900}, {320, 240}, {1728, 1117}}) {
		w, h := size.x, size.y
		sr_start(s, u64(si) * 977 + 3, w, h, christmas)
		was: Sr_Cam
		made := 1
		rides, down := 0, false
		seen: bit_set[Sr_Ride]
		most: i32
		for f in 0 ..< 60 * 150 {
			sr_step(s, w, h, 1.0 / 60)
			if s.n < made do made -= SR_RING // it counts from a ring later
			for ; made < s.n; made += 1 {
				a, b := s.ring[(made - 1) % SR_RING], s.ring[made % SR_RING]
				if !testing.expectf(t, linalg.distance(a.p, b.p) < 14, "%v: the course jumps %v at %d", size, linalg.distance(a.p, b.p), made) do return
				if !testing.expectf(t, linalg.distance(a.side, b.side) < 0.3, "%v: it flips over at %d: %v, %v", size, made, a, b) do return
			}
			c := s.cam
			if f > 0 {
				ok := linalg.dot(c.fwd, was.fwd) > 0.995 && linalg.dot(c.up, was.up) > 0.99 && linalg.distance(c.pos, was.pos) < 60
				if !testing.expectf(t, ok, "%v: the camera jumps at %.2f s", size, f32(f) / 60) do return
			}
			was = c
			if c.chase > 0.999 do down, seen = true, seen + {s.ride}
			if c.chase == 0 {
				if down do rides += 1
				down = false
				if !testing.expect(t, c.up.z < -0.999, "from above, the d stands upright") do return
			}
			if f % 20 == 0 {
				dl := Draw_List{quads = raw_data(dl_quads), cap = i32(len(dl_quads))}
				sr_draw(s, &dl, w, h, f32(f) / 60)
				most = max(most, dl.count)
			}
			testing.expect(t, int(s.tail) > s.n - SR_RING + 2, "its end is still kept")
		}
		testing.expectf(t, rides >= 3, "%v: %d rides in 150 s", size, rides)
		testing.expectf(t, card(seen) == min(rides, len(Sr_Ride)), "%v: %d rides, but only %v", size, rides, seen)
		testing.expectf(t, most > 500 && most < 13000, "%v: %d quads", size, most)
	}
}

// While the d stands, all of it is on the window: from the top edge, round the bowl, to the right.
@(test)
test_sr_the_whole_d_stands :: proc(t: ^testing.T) {
	s := new(Sr_State)
	defer free(s)
	for size in ([3][2]f32{{1280, 800}, {500, 900}, {2560, 1000}}) {
		w, h := size.x, size.y
		sr_start(s, 11, w, h)
		stood: f32
		for _ in 0 ..< 60 * 45 {
			sr_step(s, w, h, 1.0 / 60)
			l := s.laps[0]
			if s.cam.chase > 0 || s.head < l.hold_till - SR_HOLD / SR_DS + 2 || s.head > l.hold_till do continue
			stood += 1.0 / 60
			top := s.ring[int(s.tail) % SR_RING].p
			out := s.ring[int(min(s.head, f32(l.end - 1))) % SR_RING].p
			testing.expectf(t, top.z < SR_CZ - s.view.y * 0.5 && out.x > SR_CX + s.view.x * 0.5, "%v: cut short at %v, %v", size, top, out)
		}
		testing.expectf(t, stood > 2.5 && stood < 4, "%v: it stands for %.1f s", size, stood)
	}
}

// Left on for long it still counts in numbers a float can hold, and every frame ends.
@(test)
test_sr_flies_for_long :: proc(t: ^testing.T) {
	quads := make([]Quad, 16384)
	defer delete(quads)
	s := new(Sr_State)
	defer free(s)
	sr_start(s, 21, 1280, 800)
	for f in 0 ..< 40 * 60 * 20 {
		sr_step(s, 1280, 800, 0.05)
		if f % 1009 == 0 {
			dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			sr_draw(s, &dl, 1280, 800, f32(f) * 0.05)
		}
	}
	testing.expectf(t, s.n < 4 * SR_RING && s.head > s.tail && s.head - s.tail < 1200, "head %v, tail %v of %d", s.head, s.tail, s.n)
}

// The moments come at uneven times, last as long as they should, fade fully in and out, and each has
// its turn before one comes back.
@(test)
test_sr_moments_take_turns_at_random_times :: proc(t: ^testing.T) {
	s: Sm_State
	sm_start(&s, 9)
	was: Sm_Kind
	gap, shortest, longest: f32 = 0, 1000, 0
	seen: [dynamic]Sm_Kind
	defer delete(seen)
	on: bool
	last: f32
	for _ in 0 ..< 60 * 60 * 20 {
		f, now := sm_step(&s, 1280, 800, 1.0 / 60, {-50, 4000})
		if now {
			testing.expect(t, f.amt >= 0 && f.amt <= 1 && f.front_out <= f.front_in && abs(f.amt - last) < 0.03)
			last = f.amt
		}
		if now && !on {
			if len(seen) > 0 {
				testing.expect(t, f.kind != was, "twice in a row")
				shortest, longest = min(shortest, gap), max(longest, gap)
			}
			append(&seen, f.kind)
			was, gap = f.kind, 0
		}
		if on && !now {
			testing.expect(t, last < 0.01, "it ends faded out")
			last = 0
		}
		if !now do gap += 1.0 / 60
		on = now
	}
	testing.expectf(t, shortest > SM_REST[0] - 0.1 && longest < SM_REST[1] + 0.1 && longest - shortest > 10, "%v to %v s apart", shortest, longest)
	for i := 0; i + SM_KINDS <= len(seen); i += SM_KINDS {
		round: bit_set[Sm_Kind]
		for k in seen[i:][:SM_KINDS] do round += {k}
		testing.expect_value(t, card(round), SM_KINDS)
	}
}

// Same clock, same flight; another moment, another one.
@(test)
test_sr_flight_is_repeatable :: proc(t: ^testing.T) {
	a, b, c := new(Sr_State), new(Sr_State), new(Sr_State)
	defer {free(a); free(b); free(c)}
	sr_start(a, 5, 1200, 800)
	sr_start(b, 5, 1200, 800)
	sr_start(c, 6, 1200, 800)
	testing.expect_value(t, a.n, b.n)
	testing.expect(t, a.ring == b.ring, "the same flight twice")
	testing.expect(t, a.ring != c.ring, "another moment, another flight")
	testing.expect(t, !math.is_nan(a.ring[a.n - 1].p.x))
}
