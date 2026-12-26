package diri

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private = "file")
WIN :: [2]f32{1280, 800}
@(private = "file")
AT :: [2]f32{1032, 317}

@(test)
sling_test_a_click_is_not_a_pull :: proc(t: ^testing.T) {
	for d in ([][2]f32{{0, 0}, {3, 2}, {-6, 6}, {SLING_DRAG, 0}}) {
		off, tension, pulled := sling_pull(d, AT, WIN, 16)
		testing.expect(t, off == {} && tension == 0 && pulled == 0)
	}
	off, tension, _ := sling_pull({-SLING_DRAG - 1, 0}, AT, WIN, 16)
	testing.expect(t, off.x < 0 && off.x > -1 && tension > 0, "comes off its place without a jump")
}

@(test)
sling_test_pull_tightens_and_stops :: proc(t: ^testing.T) {
	dir := linalg.normalize([2]f32{-3, 2})
	last, step := f32(0), f32(1e6)
	for d := SLING_DRAG + 20; d < 2000; d += 20 {
		off, tension, _ := sling_pull(dir * d, AT, WIN, 16)
		l := linalg.length(off)
		testing.expect(t, l >= last - 1e-3 && l <= SLING_MAX + 1e-3 && tension <= 1)
		testing.expect(t, l - last <= step + 1e-3, "each point of the hand moves it less than the one before")
		testing.expect(t, l < 0.5 || linalg.dot(off / l, dir) > 0.999, "it goes the way the hand goes")
		if d > SLING_DRAG + 20 do step = l - last
		last = l
	}
	testing.expect(t, last > SLING_MAX * 0.98)
	// Near the bottom of the window it stays in the window.
	off, tension, _ := sling_pull({0, 900}, {1030, 745}, WIN, 16)
	testing.expect(t, 745 + off.y + 16 <= WIN.y && tension > 0.99)
}

@(test)
sling_test_flight_comes_off_the_walls :: proc(t: ^testing.T) {
	Case :: struct {pull: [2]f32, wall: [2]f32}
	for c in ([]Case{{{-200, 60}, {-1, 0}}, {{220, 40}, {1, 0}}, {{10, 220}, {0, 1}}}) {
		off, tension, _ := sling_pull(c.pull, AT, WIN, 16)
		f := sling_flight(AT, off, tension, WIN, {250, 40})
		testing.expect(t, f.on && f.leg_n >= 2)
		b := f.legs[1]
		testing.expect_value(t, b.wall, c.wall)
		// What it had into the wall it has out of it, less what the wall keeps; the rest goes on.
		e := b.t - f.legs[0].t
		into := f.legs[0].v + {0, f.g * e}
		a := c.wall.x != 0 ? 0 : 1
		testing.expect(t, abs(b.v[a] + into[a] * SLING_KEEP) < 1)
		testing.expect(t, abs(b.v[1 - a] - into[1 - a] * 0.94) < 1)
		// No gap in its way, and never past a wall.
		p0, _ := sling_air_at(&f, b.t - 1e-4)
		p1, _ := sling_air_at(&f, b.t + 1e-4)
		testing.expect(t, linalg.length(p1 - p0) < 2)
		for i in 0 ..= 200 {
			p, _ := sling_air_at(&f, f.air * f32(i) / 200)
			testing.expect(t, p.x >= f.half.x - 2 && p.x <= WIN.x - f.half.x + 2 && p.y >= f.half.y - 2 && p.y <= WIN.y - f.half.y + 2)
		}
	}
	// A light pull falls short of the far wall.
	off, tension, _ := sling_pull({26, 0}, AT, WIN, 16)
	f := sling_flight(AT, off, tension, WIN, {250, 40})
	testing.expect_value(t, f.leg_n, 1)
}

@(test)
sling_test_flight_goes_the_way_it_is_aimed :: proc(t: ^testing.T) {
	for i in 0 ..< 32 {
		a := f32(i) / 32 * math.TAU
		off, tension, _ := sling_pull({math.cos(a), math.sin(a)} * 160, AT, WIN, 16)
		f := sling_flight(AT, off, tension, WIN, {250, 40})
		testing.expect(t, linalg.dot(linalg.normalize(f.legs[0].v), linalg.normalize(off)) < -0.999)
	}
}

@(test)
sling_test_flight_settles_in_its_bubble :: proc(t: ^testing.T) {
	to := [2]f32{950, 80}
	for pull in ([][2]f32{{-200, 60}, {220, 40}, {10, 220}, {-20, -160}}) {
		off, tension, _ := sling_pull(pull, AT, WIN, 16)
		f := sling_flight(AT, off, tension, WIN, {250, 40})
		p, home := sling_at(&f, 0, to)
		testing.expect(t, linalg.length(p - AT - off) < 0.01 && home == 0, "from where it was let go")
		p, home = sling_at(&f, sling_dur(&f), to)
		testing.expect(t, linalg.length(p - to) < 0.05 && home == 1)
		was, _ := sling_at(&f, 0, to)
		last: f32
		for i in 1 ..= 600 {
			p, _ = sling_at(&f, sling_dur(&f) * f32(i) / 600, to)
			last = linalg.length(p - was)
			testing.expect(t, last < 24, "no jumps")
			was = p
		}
		testing.expect(t, last < 0.05, "at rest when it lands")
		testing.expect(t, sling_dur(&f) < 1.1)
	}
}

@(test)
sling_test_a_wall_squashes_it :: proc(t: ^testing.T) {
	f := Sling_Flight{win = WIN}
	testing.expect_value(t, sling_squash(&f, {600, 400}, {100, 16}), [2]f32{1, 1})
	sq := sling_squash(&f, {WIN.x - 70, 400}, {100, 16})
	testing.expect(t, abs(sq.x - 0.7) < 0.001 && sq.y > 1)
}
