package diri

import "core:math"
import "core:math/linalg"
import "core:slice"

// ── The screensaver's ribbon ─────────────────────────────────────────────────
// diri.sh's seven strands (welcome_ribbon.odin: the same colours, d and proportions) as one long
// ribbon flying an endless course in three dimensions, and the camera that watches it.
//
// The course is made a lap at a time. A lap comes in from the right, wanders the window through a
// few random points, leaves over the top, and comes back down as the d of the icon, its tail
// running out to the right, where the next lap starts. Where the ribbon crosses itself it climbs
// over. The camera looks straight down on it, comes down to it on its way out of the wander, rides
// with it into the d, each lap another way (Sr_Ride), and rises again: from up there, what it is
// flying is the d. That stands for a moment, then the ribbon's end pulls out through it.
//
// World units are the d's own path units; x is right, y is up, z is down the window seen from above.
// Everything is a function of how far the ribbon's head has come, in samples SR_DS apart. The
// strands are line pieces (draw_line_piece, shader kind 22), sorted far to near, the same on every
// platform. Fixed storage, no allocation.

SR_DS :: f32(8) // world units between samples of the course
SR_RING :: 4096 // samples kept; a lap is about 1200
SR_LEN :: f32(2700) // how long the ribbon is when nothing holds its end: as long as the d, so the
// wander's last loops are gone from under it just as it is done
SR_SPEED :: f32(430) // world units a second
SR_VIEW_H :: f32(1100) // what a wide window shows from top to bottom, seen from above
SR_VIEW_W :: f32(1080) // and the least any window shows across, so the d fits
SR_PITCH :: f32(78.0 / RIB_N) // between strands
SR_THICK :: SR_PITCH * 0.64
SR_CX :: RIB_CX // the middle of the view from above
SR_CZ :: f32(400)
SR_D_Y :: f32(150) // the d flies level here, over everything the wander left
SR_DIVE :: f32(1250) // how far the ribbon flies while the camera comes down, and goes up
SR_RISE :: f32(1450)
SR_HOLD :: f32(1300) // and with the finished d left standing
SR_TREE_REST :: f32(0.5) // how fast it flies on, out of sight, while a tree stands
SR_LIGHT :: f32(130) // a light running along a strand, as on the site
SR_PIECES :: 12000
SR_BULB :: f32(17) // a light on the tree

// At Christmas every other lap ends in this instead of the d (screensaver_christmas.odin): down from
// the top, side to side and wider each time, a trunk, and out along the ground. Its corners are rounded off.
SR_TREE := [?][2]f32 {
	{640, -700}, {648, -430}, {690, -230}, {690, -100},
	{566, 8}, {566, 88}, {700, 116},
	{842, 112}, {842, 192}, {680, 222},
	{478, 218}, {478, 298}, {700, 330},
	{930, 324}, {930, 404}, {680, 438},
	{390, 430}, {390, 510}, {700, 546},
	{1018, 536}, {1018, 616}, {680, 654},
	{306, 642}, {306, 722}, {490, 768}, {670, 768},
	{694, 890}, {830, 894}, {1100, 890},
	{1700, 880}, {2300, 800},
}

// How the camera rides along. Each has its turn before one comes back.
Sr_Ride :: enum u8 {
	Behind, // third person
	Ahead,  // in front, looking back at it coming
	Around, // from one side round behind to the other, the strands wound into a rope
	Inside, // down the middle, the strands a tube around it
	Aboard, // on top, the strands a road ahead
}

@(private = "file")
Sr_Shot :: struct {
	back:   f32, // where on the ribbon it looks, samples behind the front
	dist:   f32,
	pitch:  f32, // down from level
	follow: f32, // how much of the ribbon's own slope it takes on
	lift:   f32, // of the point it looks at
	fov:    f32,
	lag:    f32, // seconds it is late into a turn
}

@(private = "file")
SR_SHOTS := [Sr_Ride]Sr_Shot {
	.Behind = {-4, 400, 0.40, 0.5, -5, 1.12, 0.34},
	.Ahead  = {12, 215, 0.46, 0, 0, 1.12, 0.45},
	.Around = {16, 300, 0.30, 0, 0, 1.0, 0.45},
	.Inside = {72, 34, 0.02, 1, 0, 1.45, 0.10},
	.Aboard = {34, 70, 0.30, 0.8, 14, 1.30, 0.20},
}

Sr_Lap :: struct {
	ride:                 Sr_Ride,
	start, end:           int, // samples
	dive, rise:           f32, // where the camera sets off, in samples
	tree:                 bool, // it writes the tree, not the d
	art:                  int, // where the d or the tree starts
	hold_from, hold_till: f32, // the ribbon's end waits at the first until its head reaches the second
}

Sr_Sample :: struct {
	p:     [3]f32,
	side:  [3]f32, // across the ribbon, leaning into the turn
	pitch: f32, // between strands here
	up:    [3]f32,
	round: f32, // 0 flat … 1 the strands stand in a ring round the middle
	ring:  f32, // its radius
	wind:  f32, // how far it has turned there
}

Sr_Cam :: struct {
	pos, fwd, right, up: [3]f32,
	focal:               f32, // points
	cx, cy:              f32,
	chase:               f32, // 0 from above … 1 behind the ribbon
}

@(private = "file")
Sr_Piece :: struct {
	a, b:   [2]f32,
	w0, w1: f32,
	z:      f32,
	col:    [3]f32,
	dot:    bool,
}

Sr_State :: struct {
	seed:       u64,
	christmas:  bool,
	view:       [2]f32, // the world the window shows from above
	ring:       [SR_RING]Sr_Sample,
	n:          int, // samples made so far
	carry:      f32, // length since the last sample
	pen:        [2]f32, // where the last lap ended
	laps:       [4]Sr_Lap,
	lap_n:      int,
	head, tail: f32, // samples
	tail_v:     f32,
	ride:       Sr_Ride,
	bag:        Sr_Bag,
	yaw:        f32, // which way the ribbon flies, followed a little late, never wrapped
	yaw_top:    f32, // the turn that is "window up" nearest to it
	lights:     [RIB_N]f32, // samples
	cam:        Sr_Cam,
}

g_sr: Sr_State
@(private = "file")
g_sr_pieces: [SR_PIECES]Sr_Piece
@(private = "file")
g_sr_sums: [2048][3]f64 // a lap added up, to average it
@(private = "file")
g_sr_order: [SR_PIECES]struct {
	z: f32,
	i: i32,
}

@(private = "file")
sr_rand :: proc(s: ^Sr_State) -> f32 {
	return hash_unit(u32(splitmix64(&s.seed) >> 32))
}

sr_view :: proc(w, h: f32) -> [2]f32 {
	aspect := max(w, 1) / max(h, 1)
	vh := max(SR_VIEW_H, SR_VIEW_W / aspect)
	return {vh * aspect, vh}
}

sr_start :: proc(s: ^Sr_State, seed: u64, w, h: f32, christmas := false) {
	s.seed, s.christmas = seed, christmas
	s.view = sr_view(w, h)
	s.n, s.carry, s.lap_n = 0, 0, 0
	s.bag = {}
	s.pen = {SR_CX + s.view.x * 0.5 + 120, 150}
	s.laps = {}
	sr_lap(s, true)
	s.head, s.tail, s.tail_v = 2, 1, 0
	s.yaw, s.yaw_top = -math.PI / 2, 0
	for n in 0 ..< RIB_N do s.lights[n] = -f32(n * 5 % RIB_N) * 60
}

@(private = "file")
Sr_Curves :: struct {
	c: [40][4][2]f32,
	n: int,
}

// The next lap of the course.
@(private = "file")
sr_lap :: proc(s: ^Sr_State, first: bool) {
	half := s.view * 0.5
	tree := s.christmas && s.lap_n % 2 == 0
	way: [12][2]f32
	k := 0
	way[k] = s.pen; k += 1
	if !first { // round, out of sight, and back in further up
		way[k] = {s.pen.x + 240, s.pen.y - 230}; k += 1
		way[k] = {s.pen.x, s.pen.y - 460}; k += 1
	}
	// Wander: each point a good leg from the last, without turning back.
	inset := [2]f32{min(170, half.x * 0.3), 180}
	from := [2]f32{-1, 0}
	turning :: proc(a, b: [2]f32) -> f32 { // 1 straight on … -1 straight back
		return (a.x * b.x + a.y * b.y) / max(math.hypot(a.x, a.y) * math.hypot(b.x, b.y), 1)
	}
	at: [2]f32
	WANDER :: 4
	kept: [WANDER][2]f32
	kept_score := f32(-1e9)
	for _ in 0 ..< 12 { // several wanders; the one whose worst turn is the gentlest
		pts: [WANDER][2]f32
		worst := f32(1e9)
		dir := from
		at = way[k - 1]
		for leg in 0 ..< WANDER {
			best: [2]f32
			best_score := f32(-1e9)
			for _ in 0 ..< 32 {
				q := [2]f32{SR_CX + (sr_rand(s) * 2 - 1) * (half.x - inset.x), SR_CZ + (sr_rand(s) * 2 - 1) * (half.y - inset.y)}
				d := q - at
				score := sr_rand(s) * 0.25 - abs(math.hypot(d.x, d.y) - 620) / 620 - max(0, 0.45 - turning(dir, d)) * 5
				if leg == WANDER - 1 do score -= max(0, 0.45 - turning(d, [2]f32{q.x > 640 ? 1080 : 200, -760} - q)) * 5 // the way out must lie ahead too
				if score > best_score do best, best_score = q, score
			}
			dir = best - at
			at = best
			pts[leg] = best
			worst = min(worst, best_score)
		}
		if worst > kept_score do kept, kept_score = pts, worst
	}
	for q in kept {
		way[k] = q; k += 1
	}
	at = kept[WANDER - 1]
	last_wander := k - 1
	// Out over the top and round into the stem.
	side: f32 = at.x > 640 ? 1 : -1
	way[k] = {640 + side * 440, -760}; k += 1
	way[k] = {640 + side * 220, -985}; k += 1
	way[k] = {640, -700}; k += 1

	cs: Sr_Curves
	dir_at :: proc(way: [][2]f32, i: int) -> [2]f32 {
		if i == 0 do return {len(way) > 9 ? 1 : -1, 0} // out of the last d's tail, or in from the right
		if i == len(way) - 1 do return {0, 1}
		d := way[i + 1] - way[i - 1]
		return d / max(math.hypot(d.x, d.y), 1)
	}
	for i in 0 ..< k - 1 {
		a, b := way[i], way[i + 1]
		h := math.hypot(b.x - a.x, b.y - a.y) * 0.38
		cs.c[cs.n] = {a, a + dir_at(way[:k], i) * h, b - dir_at(way[:k], i + 1) * h, b}
		cs.n += 1
	}
	d_curve := cs.n
	if tree {
		for b, i in SR_TREE[1:] {
			a := SR_TREE[i]
			cs.c[cs.n] = {a, a + (b - a) / 3, a + (b - a) * 2 / 3, b}
			cs.n += 1
		}
	} else {
		for c in RIB_PATH {
			cs.c[cs.n] = c
			cs.n += 1
		}
	}
	s.pen = cs.c[cs.n - 1][3]
	if far := SR_CX + half.x + (tree ? 700 : 320); far > s.pen.x { // a very wide window
		a := s.pen
		s.pen.x = far
		cs.c[cs.n] = {a, a + (s.pen - a) / 3, a + (s.pen - a) * 2 / 3, s.pen}
		cs.n += 1
	}

	lap := Sr_Lap{start = s.n, tree = tree, ride = Sr_Ride(sr_bag_take(&s.bag, &s.seed, len(Sr_Ride)))}
	d0, bowl: int
	prev := cs.c[0][0]
	for i in 0 ..< cs.n {
		c := cs.c[i]
		if i == last_wander - 1 do lap.dive = f32(s.n)
		if i == d_curve do d0 = s.n
		if i == d_curve + 4 do bowl = s.n // up the left of the bowl, about to turn and cross the stem
		SUB :: 480
		for j in 1 ..= SUB {
			t := f32(j) / SUB
			u := 1 - t
			q := c[0] * (u * u * u) + c[1] * (3 * u * u * t) + c[2] * (3 * u * t * t) + c[3] * (t * t * t)
			s.carry += math.hypot(q.x - prev.x, q.y - prev.y)
			prev = q
			if s.carry >= SR_DS {
				s.carry -= SR_DS
				s.ring[s.n % SR_RING].p = {q.x, 0, q.y}
				s.n += 1
			}
		}
	}
	lap.end = s.n
	lap.art = d0
	lap.rise = tree ? f32(d0) + 500 / SR_DS : f32(bowl)
	if lap.ride == .Inside do lap.rise = f32(d0) + SR_SHOTS[.Inside].back // the tube opens into the d there
	lap.hold_from, lap.hold_till = f32(d0), f32(lap.end)
	top := SR_CZ - half.y - 120
	right := SR_CX + half.x
	phase := sr_rand(s) * 7
	d_len := f32(s.n - d0)
	for i in lap.start ..< lap.end {
		q := &s.ring[i % SR_RING]
		x := f32(i - lap.start)
		F := f32(i - d0) / d_len // along the d
		into := wl_smooth(x / 60)
		if F < 0 {
			calm := into * wl_smooth(f32(d0 - i) / 60)
			q.p.y = 24 * (1 + math.sin(x * 0.045 + phase)) * calm + SR_D_Y * wl_smooth(1 - f32(d0 - i) / 130)
			if !first do q.p.y += SR_D_Y * (1 - into)
			q.pitch = SR_PITCH * (1 + calm * (0.45 - 0.45 * math.cos(x * 0.028)))
			if !first do q.pitch += SR_PITCH * 5 * (1 - into) // the last d's fan closing
		} else {
			q.p.y = SR_D_Y
			if tree do q.pitch = SR_PITCH * (1 + 5 * wl_smooth((q.p.x - right - 60) / 600)) // it fans out past the window
			else do q.pitch = SR_PITCH * (1 + 0.25 * (1 - math.cos(clamp((F - 0.24) / 0.34, 0, 1) * 2 * math.PI)) + 5 * wl_smooth((F - 0.6) / 0.3))
			if q.p.z < top && F < 0.4 do lap.hold_from = f32(i)
			if q.p.x < right do lap.hold_till = f32(i) + SR_HOLD / SR_DS
		}
	}
	lap.hold_till = max(lap.hold_till, lap.rise + (SR_RISE + SR_HOLD) / SR_DS) // a narrow window: once the camera is up
	// Round off the bends between the wander's points.
	sr_round_off(s, lap.start, d0, 13)
	if tree do sr_round_off(s, d0, lap.end, 5)
	// Narrower where it turns tightly, so the inside strands never fold over.
	for i in lap.start + 12 ..< (tree ? lap.end - 12 : d0) {
		R := i < d0 ? 12 : 7 // the tree's turns are short
		a, b, c := s.ring[(i - R) % SR_RING].p, s.ring[i % SR_RING].p, s.ring[(i + R) % SR_RING].p
		t0, t1 := b - a, c - b
		turn := abs(math.atan2(t0.x * t1.z - t0.z * t1.x, t0.x * t1.x + t0.z * t1.z))
		room := (i < d0 ? 12 * SR_DS : (linalg.length(t0) + linalg.length(t1)) * 0.5) / max(turn, 0.01) * 0.2
		q := &s.ring[i % SR_RING]
		q.pitch = 1 / math.sqrt(1 / (q.pitch * q.pitch) + 1 / (room * room))
	}
	// Over whatever part of itself it meets, rather than through it.
	REACH :: 40
	for i := lap.start; i < lap.end; i += 1 {
		p := s.ring[i % SR_RING].p
		over := f32(-1)
		for j := i - 50; j > max(i - 620, s.n - SR_RING, 0); j -= 1 {
			o := s.ring[j % SR_RING].p
			if abs(o.x - p.x) < 9 && abs(o.z - p.z) < 9 do if i < d0 || j >= d0 do over = max(over, i < d0 ? min(o.y + 64, SR_D_Y - 45) : o.y + 64)
		}
		if over <= p.y do continue
		lift := over - p.y
		for m in max(i - REACH, lap.start) ..< min(i + REACH, lap.end) {
			s.ring[m % SR_RING].p.y += lift * (0.5 + 0.5 * math.cos(f32(m - i) / REACH * math.PI))
		}
	}
	// Which way is across, leaning into the turns like something flying.
	for i in max(lap.start - 19, 1) ..< lap.end - 1 {
		q := &s.ring[i % SR_RING]
		a, b := s.ring[max(i - 18, s.n - SR_RING, 0) % SR_RING].p, s.ring[min(i + 18, lap.end - 1) % SR_RING].p
		t0, t1 := q.p - a, b - q.p
		f := linalg.normalize0(b - a)
		r := linalg.normalize0([3]f32{-f.z, 0, f.x})
		up := linalg.cross(r, f)
		turn := math.atan2(t0.x * t1.z - t0.z * t1.x, t0.x * t1.x + t0.z * t1.z) // + to the right
		lean := clamp(turn * 0.55, -0.55, 0.55) * (1 - 0.4 * wl_smooth(f32(i - d0 + 60) / 60))
		q.side = r * math.cos(lean) - up * math.sin(lean)
		q.up = up * math.cos(lean) + r * math.sin(lean)
		// The formation it flies in on the way to the d, and is out of before the d shows.
		q.round = 0
		if i >= lap.start && (lap.ride == .Inside || lap.ride == .Around) {
			x := f32(i)
			q.round = wl_smooth((x - lap.dive + 10) / 70) * wl_smooth((f32(d0) + 62 - x) / 60)
			q.ring = lap.ride == .Inside ? 84 : 25
			bend := abs(turn) / (18 * SR_DS) * 1.6 // of the course: a wide tube would fold over inside a tight turn
			q.ring = 1 / math.sqrt(1 / (q.ring * q.ring) + bend * bend)
			q.wind = (x - f32(d0)) * 2 * math.PI / (lap.ride == .Inside ? 300 : 40)
		}
	}
	last := s.ring[(lap.end - 2) % SR_RING]
	s.ring[(lap.end - 1) % SR_RING].side, s.ring[(lap.end - 1) % SR_RING].up, s.ring[(lap.end - 1) % SR_RING].round = last.side, last.up, 0
	if first do s.ring[0].side, s.ring[0].up = s.ring[1].side, s.ring[1].up
	s.laps[s.lap_n % len(s.laps)] = lap
	s.lap_n += 1
}

// Rounds off the corners between two samples, both of which stay where they are.
@(private = "file")
sr_round_off :: proc(s: ^Sr_State, lo, hi, reach: int) {
	if hi - lo >= len(g_sr_sums) do return
	for _ in 0 ..< 3 {
		sum: [3]f64
		for i in lo ..< hi {
			g_sr_sums[i - lo] = sum
			p := s.ring[i % SR_RING].p
			sum += {f64(p.x), f64(p.y), f64(p.z)}
		}
		g_sr_sums[hi - lo] = sum
		for i in lo ..< hi {
			r := min(reach, i - lo, hi - 1 - i) // the ends stay where they are
			m := (g_sr_sums[i + r + 1 - lo] - g_sr_sums[i - r - lo]) / f64(2 * r + 1)
			s.ring[i % SR_RING].p = {f32(m.x), f32(m.y), f32(m.z)}
		}
	}
}

// Where strand n runs at u (samples, fractional).
@(private = "file")
sr_point :: proc(s: ^Sr_State, n: int, u, t: f32) -> [3]f32 {
	i := clamp(int(u), 1, s.n - 3)
	q := u - f32(i)
	at :: proc(s: ^Sr_State, n, i: int, t: f32) -> [3]f32 {
		m := &s.ring[i % SR_RING]
		x := f32(i % SR_RING) * (2 * math.PI / SR_RING) // whole waves to the ring, so no seam where it wraps
		o := f32(n - RIB_N / 2) * m.pitch + math.sin(x * 33 + t * 0.5 + f32(n) * 2.1) * m.pitch * 0.2
		across := m.side * o
		if m.round > 0 {
			a := f32(n) * 2 * math.PI / RIB_N + m.wind
			across = linalg.lerp(across, (m.side * math.cos(a) + m.up * math.sin(a)) * m.ring, m.round)
		}
		p := m.p + across
		p.y += math.sin(x * 24 - t * 0.7 + f32(n) * 1.3) * 5
		return p
	}
	a, b, c, d := at(s, n, i - 1, t), at(s, n, i, t), at(s, n, i + 1, t), at(s, n, i + 2, t)
	return 0.5 * (2 * b + (c - a) * q + (2 * a - 5 * b + 4 * c - d) * (q * q) + (3 * b - a - 3 * c + d) * (q * q * q))
}

@(private = "file")
sr_mid :: proc(s: ^Sr_State, u: f32) -> [3]f32 {
	i := clamp(int(u), 0, s.n - 2)
	return linalg.lerp(s.ring[i % SR_RING].p, s.ring[(i + 1) % SR_RING].p, clamp(u - f32(i), 0, 1))
}

// Moves the ribbon and the camera on by dt.
sr_step :: proc(s: ^Sr_State, w, h, dt: f32) {
	dt := clamp(dt, 0, 0.05)
	s.view = sr_view(w, h) // after a resize; the course follows from the next lap
	pace := 1 + 0.2 * s.cam.chase
	for l in s.laps do if l.tree && s.head > l.hold_till - SR_HOLD / SR_DS && s.head < l.hold_till do pace = SR_TREE_REST
	s.head += SR_SPEED * pace * dt / SR_DS
	if int(s.head) + 400 > s.n do sr_lap(s, false)
	if s.tail > 2 * SR_RING { // count from a ring later: left running all night, a float would run out of digits
		s.n -= SR_RING
		s.head -= SR_RING
		s.tail -= SR_RING
		for &x in s.lights do x -= SR_RING
		for &l in s.laps {
			l.start, l.end, l.art = l.start - SR_RING, l.end - SR_RING, l.art - SR_RING
			l.dive, l.rise = l.dive - SR_RING, l.rise - SR_RING
			l.hold_from, l.hold_till = l.hold_from - SR_RING, l.hold_till - SR_RING
		}
	}

	// The ribbon's end: a length behind, or waiting while the d stands, then catching up.
	want := max(s.head - SR_LEN / SR_DS, 1)
	for l in s.laps {
		if l.end > l.start && s.head < l.hold_till && s.head > f32(l.start) do want = min(want, max(l.hold_from, 1))
	}
	speed := SR_SPEED / SR_DS
	v := clamp((want - s.tail) * 1.6, 0, speed * 2.1)
	s.tail_v += (v - s.tail_v) * ease_k(dt, 0.35)
	s.tail = min(s.tail + s.tail_v * dt, max(want, s.tail))
	for &x, n in s.lights {
		x += speed * 2.2 * dt
		if x > s.head + 60 + f32(n * 3 % RIB_N) * 25 do x = max(s.tail, s.head - 260) - SR_LIGHT / SR_DS
	}

	// Camera.
	k, way: f32 // how far down, and how far through the ride
	for l in s.laps {
		if l.end == l.start || s.head < f32(l.start) || s.head > f32(l.end) do continue
		s.ride = l.ride
		way = clamp((s.head - l.dive) / max(l.rise + SR_RISE / SR_DS - l.dive, 1), 0, 1)
		k = sr_ease((s.head - l.dive) / (SR_DIVE / SR_DS)) * (1 - sr_ease((s.head - l.rise) / (SR_RISE / SR_DS)))
	}
	shot := SR_SHOTS[s.ride]
	at := max(s.head - shot.back, 2)
	head := sr_mid(s, at)
	ahead := sr_mid(s, at + 14) - sr_mid(s, at - 4)
	yaw := math.atan2(ahead.x, -ahead.z)
	s.yaw += sr_wrap(yaw - s.yaw) * ease_k(dt, k == 0 ? 0.34 : shot.lag)
	turn: f32
	#partial switch s.ride {
	case .Ahead:
		turn = math.PI
	case .Around:
		turn = 1.5 * math.cos(way * math.PI)
	}
	if k == 0 {
		s.yaw, s.yaw_top = sr_wrap(s.yaw), 0 // on the way down it turns from window-up
	} else if k > 0.999 {
		s.yaw_top = 2 * math.PI * math.round((s.yaw + turn) / (2 * math.PI)) // on the way back, to the nearest
	}
	s.cam = sr_camera(s, head, ahead, shot, turn, k, w, h)
}

@(private = "file")
sr_wrap :: proc(a: f32) -> f32 {
	return a - 2 * math.PI * math.round(a / (2 * math.PI))
}

@(private = "file")
sr_ease :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return c * c * c * (c * (c * 6 - 15) + 10)
}

// An orbit round a point: from straight above the middle of the view to low behind the ribbon.
@(private = "file")
sr_camera :: proc(s: ^Sr_State, head, ahead: [3]f32, shot: Sr_Shot, turn, k, w, h: f32) -> (c: Sr_Cam) {
	FOV_TOP :: f32(0.80)
	kt := 1 - (1 - k) * (1 - k) // finds the ribbon first, then falls in behind it
	aim := head + [3]f32{0, shot.lift, 0}
	target := linalg.lerp([3]f32{SR_CX, SR_D_Y, SR_CZ}, aim, kt)
	slope := math.atan2(ahead.y, math.hypot(ahead.x, ahead.z))
	yaw := math.lerp(s.yaw_top, s.yaw + turn, k)
	pitch := math.lerp(f32(math.PI / 2), clamp(shot.pitch - slope * shot.follow, -0.4, 0.75), k)
	fov := math.lerp(FOV_TOP, shot.fov, k)
	far := s.view.y * 0.5 / math.tan(FOV_TOP * 0.5)
	dist := math.exp(math.lerp(math.ln(far), math.ln(shot.dist), k))
	sy, cy := math.sin(yaw), math.cos(yaw)
	sp, cp := math.sin(pitch), math.cos(pitch)
	c.fwd = {sy * cp, -sp, -cy * cp}
	c.right = {cy, 0, sy}
	c.up = linalg.cross(c.right, c.fwd)
	roll := clamp(sr_wrap(math.atan2(ahead.x, -ahead.z) - s.yaw) * 0.3, -0.22, 0.22) * k // into the turn
	c.right, c.up = c.right * math.cos(roll) - c.up * math.sin(roll), c.up * math.cos(roll) + c.right * math.sin(roll)
	c.pos = target - c.fwd * dist
	c.focal = h * 0.5 / math.tan(fov * 0.5)
	c.cx, c.cy = w * 0.5, h * 0.5
	c.chase = k
	return
}

@(private = "file")
sr_see :: proc(c: ^Sr_Cam, p: [3]f32) -> [3]f32 { // right, up, away
	d := p - c.pos
	return {linalg.dot(d, c.right), linalg.dot(d, c.up), linalg.dot(d, c.fwd)}
}

// Marks on the ground, a street apart, there only while the camera is down among them: black alone
// can't show how fast it flies.
@(private = "file")
sr_ground :: proc(c: ^Sr_Cam, dl: ^Draw_List, w, h: f32) {
	STEP :: f32(90)
	N :: 22
	show := wl_smooth((c.chase - 0.55) / 0.45)
	if show <= 0.01 do return
	gx, gz := math.floor((c.pos.x + c.fwd.x * 900) / STEP), math.floor((c.pos.z + c.fwd.z * 900) / STEP)
	for i in -N ..= N do for j in -N ..= N {
		v := sr_see(c, {(gx + f32(i)) * STEP, -70, (gz + f32(j)) * STEP})
		if v.z < 40 || v.z > 1900 do continue
		f := c.focal / v.z
		x, y := c.cx + v.x * f, c.cy - v.y * f
		if x < 0 || x > w || y < 0 || y > h do continue
		d := max(3.2 * f, 1)
		a := show * 0.6 * (1 - wl_smooth((v.z - 300) / 1600)) * min(3.2 * f, 1)
		draw_rect(dl, Rect{x - d * 0.5, y - d * 0.5, d, d}, Color{1, 1, 1, a}, d * 0.5)
	}
}

// Where the ribbon's front is on the window, or its middle when that is out of view.
sr_head_on_window :: proc(s: ^Sr_State) -> [2]f32 {
	c := &s.cam
	v := sr_see(c, sr_mid(s, s.head - 8))
	if v.z < 20 do return {c.cx, c.cy}
	return {c.cx + v.x * c.focal / v.z, c.cy - v.y * c.focal / v.z}
}

sr_draw :: proc(s: ^Sr_State, dl: ^Draw_List, w, h, t: f32) {
	NEAR :: f32(14)
	c := &s.cam
	sr_ground(c, dl, w, h)
	count := 0
	put :: proc(count: ^int, p: Sr_Piece) {
		if count^ >= SR_PIECES do return
		g_sr_pieces[count^] = p
		count^ += 1
	}
	for n in 0 ..< RIB_N {
		// The strands race each other a little at the front, and trail off unevenly.
		z := s.head - (22 + 20 * math.sin(t * 0.8 + f32(n) * 1.9)) / SR_DS
		a := s.tail + f32(n * 4 % RIB_N) * 1.6
		if z - a < 1 do continue
		u := a
		pv := sr_see(c, sr_point(s, n, u, t))
		had: bool
		prev: [2]f32 // the last piece's direction
		for u < z {
			// A step a sample long, or shorter where that is a long way on the screen.
			step := f32(1)
			if pv.z < 700 do step = clamp(pv.z * 14 / (c.focal * SR_DS), 0.125, 1)
			if abs(u - s.lights[n]) * SR_DS < SR_LIGHT do step = min(step, 0.25) // its soft ends
			// A power of two, so u / step is exact and u always moves on.
			step = step >= 1 ? 1 : step >= 0.5 ? 0.5 : step >= 0.25 ? 0.25 : 0.125
			nu := min((math.floor(u / step) + 1) * step, z)
			nv := sr_see(c, sr_point(s, n, nu, t))
			v0, v1 := pv, nv
			u0 := u
			u = nu
			pv = nv
			if v0.z < NEAR && v1.z < NEAR {
				had = false
				continue
			}
			if v0.z < NEAR do v0 = linalg.lerp(v0, v1, (NEAR - v0.z) / (v1.z - v0.z))
			else if v1.z < NEAR do v1 = linalg.lerp(v1, v0, (NEAR - v1.z) / (v0.z - v1.z))
			f0, f1 := c.focal / v0.z, c.focal / v1.z
			p0 := [2]f32{c.cx + v0.x * f0, c.cy - v0.y * f0}
			p1 := [2]f32{c.cx + v1.x * f1, c.cy - v1.y * f1}
			w0, w1 := SR_THICK * f0, SR_THICK * f1
			m := max(w0, w1) + 2
			if max(p0.x, p1.x) < -m || min(p0.x, p1.x) > w + m || max(p0.y, p1.y) < -m || min(p0.y, p1.y) > h + m {
				had = false
				continue
			}
			// The site's flat colours; far away, behind the ribbon, they sink into the black.
			mid := (v0.z + v1.z) * 0.5
			dim := 1 - c.chase * 0.82 * wl_smooth((mid - 350) / 1500)
			lit := wl_smooth(1.5 - abs((u0 - s.lights[n]) * SR_DS / SR_LIGHT) * 3)
			col := linalg.lerp(RIB_EMBER[n].rgb, [3]f32{1, 1, 1}, lit) * dim
			if u0 == a do put(&count, {a = p0, w0 = w0, z = mid, col = col, dot = true})
			if u == z do put(&count, {a = p1, w0 = w1, z = v1.z - 0.5, col = col, dot = true})
			// Pieces overlap by what the bend between them would leave open.
			d := p1 - p0
			l := math.hypot(d.x, d.y)
			if l < 0.01 do continue
			d /= l
			bend := had ? math.sqrt(max(0, 2 - 2 * (d.x * prev.x + d.y * prev.y))) : 0
			e := min(bend * w0 * 0.5, w0)
			prev, had = d, true
			put(&count, {a = p0 - d * e, b = p1, w0 = w0, w1 = w1, z = mid, col = col})
		}
	}
	for &l in s.laps do if l.tree && s.head > f32(l.art) && s.tail < f32(l.end) { // the tree's lights
		for i := 0;; i += 1 {
			u, strand, bright := sx_bulb(s, &l, i, t) or_break
			bright *= 1 - wl_smooth(c.chase / 0.35) // only from above: up close they are just discs
			if bright < 0.01 do continue
			v := sr_see(c, sr_point(s, strand, u, t) + {0, 6, 0})
			if v.z < NEAR do continue
			f := c.focal / v.z
			put(&count, {a = {c.cx + v.x * f, c.cy - v.y * f}, w0 = SR_BULB * f * (0.6 + 0.4 * bright), z = v.z - 12, col = linalg.lerp(RIB_EMBER[strand].rgb, [3]f32{1, 0.95, 0.84}, bright), dot = true})
		}
	}
	for i in 0 ..< count do g_sr_order[i] = {g_sr_pieces[i].z, i32(i)}
	slice.sort_by(g_sr_order[:count], proc(a, b: struct {
			z: f32,
			i: i32,
		}) -> bool {
		return a.z != b.z ? a.z > b.z : a.i < b.i
	})
	for o in g_sr_order[:count] {
		p := &g_sr_pieces[o.i]
		col := Color{p.col.r, p.col.g, p.col.b, 1}
		if p.dot do draw_rect(dl, Rect{p.a.x - p.w0 * 0.5, p.a.y - p.w0 * 0.5, p.w0, p.w0}, col, p.w0 * 0.5)
		else do draw_line_piece(dl, p.a, p.b, p.w0, p.w1, 0, 0, 1, col)
	}
}
