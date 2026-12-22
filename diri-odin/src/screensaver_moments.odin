package diri

import "core:math"

// ── The screensaver's moments ────────────────────────────────────────────────
// Every now and then, at no set time, the window shows the ribbon some other way for a few seconds:
// typed out in characters, folded like paper, through reeded glass, round a black hole, or as a long
// exposure. Each has had its turn before one comes back. ribbon_fx.metal draws them from the ribbon's
// own picture. macOS only: elsewhere diri_os_ribbon_fx does nothing and the ribbon just flies on.

SM_FIRST :: [2]f32{9, 18} // seconds until the first, at least and at most
SM_REST :: [2]f32{12, 30} // and between two
SM_SEC :: f32(7) // how long one lasts
SM_IN :: f32(1.5) // of which it takes to come, and to go

Sm_Kind :: enum i32 { // ribbon_fx.metal reads the number
	Letters,
	Folds,
	Glass,
	Hole,
	Exposure,
	Ice, // not one of them: Christmas (screensaver_christmas.odin)
}

SM_KINDS :: int(Sm_Kind.Ice) // that take turns

// Matches DiriRibbonFx in ribbon_fx_bridge.h.
Ribbon_Fx :: struct {
	kind:                Sm_Kind,
	amt:                 f32,
	front_in, front_out: f32,
	t:                   f32,
	x, y:                f32, // Ice: x is its salt
	turn:                f32,
	size:                [2]f32,
}

Sm_State :: struct {
	seed: u64,
	bag:  Sr_Bag,
	kind: Sm_Kind,
	on:   bool,
	t:    f32, // since it began, or until the next
	from: [2]f32, // 0..1 of the window
	way:  f32, // which way the hole drifts
}

// Numbers 0 ..< n in a random order, all of them before any comes again, and never twice in a row.
Sr_Bag :: struct {
	left: [8]u8,
	n:    int,
	last: int, // plus one
}

sr_bag_take :: proc(b: ^Sr_Bag, seed: ^u64, of: int) -> int {
	if b.n == 0 {
		for i in 0 ..< of do b.left[i] = u8(i)
		b.n = of
	}
	i := int(splitmix64(seed) >> 33) % b.n
	if int(b.left[i]) + 1 == b.last && b.n > 1 do i = (i + 1) % b.n
	v := int(b.left[i])
	b.n -= 1
	b.left[i] = b.left[b.n]
	b.last = v + 1
	return v
}

@(private = "file")
sm_between :: proc(s: ^Sm_State, r: [2]f32) -> f32 {
	return r[0] + (r[1] - r[0]) * hash_unit(u32(splitmix64(&s.seed) >> 32))
}

sm_start :: proc(s: ^Sm_State, seed: u64) {
	s^ = {seed = seed ~ 0x5bd1e995}
	s.t = sm_between(s, SM_FIRST)
}

// Moves on by dt. `head` is where the ribbon's front is on the window.
sm_step :: proc(s: ^Sm_State, w, h, dt: f32, head: [2]f32, busy := false) -> (f: Ribbon_Fx, on: bool) {
	if !s.on {
		s.t -= dt
		if s.t > 0 || busy do return
		s.on, s.t = true, 0
		s.kind = Sm_Kind(sr_bag_take(&s.bag, &s.seed, SM_KINDS))
		s.from = {sm_between(s, {0.25, 0.75}), sm_between(s, {0.3, 0.7})}
		s.way = sm_between(s, {0, 1}) < 0.5 ? -1 : 1
	}
	s.t += dt
	if s.t >= SM_SEC {
		s.on, s.t = false, sm_between(s, SM_REST)
		return
	}
	far := math.hypot(w, h) + 200
	k := s.t / SM_SEC
	f = Ribbon_Fx {
		kind      = s.kind,
		amt       = wl_smooth(s.t / SM_IN) * wl_smooth((SM_SEC - s.t) / SM_IN),
		front_in  = far * wl_smooth(s.t / SM_IN),
		front_out = far * wl_smooth((s.t - SM_SEC + SM_IN) / SM_IN),
		t         = s.t,
		x         = s.from.x * w,
		y         = s.from.y * h,
		size      = {w, h},
	}
	at := [2]f32{clamp(head.x, 0, w), clamp(head.y, 0, h)}
	f.turn = math.atan2(at.y - h * 0.5, at.x - w * 0.5)
	#partial switch s.kind {
	case .Folds:
		f.x, f.y = w * 0.5, h * 0.5
	case .Hole: // drifts across, a little of an arc
		f.x = w * (0.5 + s.way * (k - 0.5) * 0.6)
		f.y = h * (0.5 + 0.12 * math.sin(k * math.PI * 2))
	case .Exposure:
		f.x, f.y = w * 0.5, h * 0.42
	}
	return f, true
}
