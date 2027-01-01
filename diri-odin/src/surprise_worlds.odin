package diri

import "core:math"
import "core:math/linalg"
import "core:slice"

// The ten things a send can turn into (surprise.odin says when; surprise.shader draws them).
// Each: how it comes, how it is while the message is written, how it takes the words, how it lets them go,
// how it leaves. Points, y down.
//
// `grow` below is how far it has come: 0, 1 while the message travels, 0 again. The composer's own
// pose is always scaled by it, so it starts and ends exactly where it stands.

Sur_Bit :: struct {
	x, y, z, vx, vy, vz: f32,
	r, a, life, ph, top: f32,
	kind:                u8,
}

Sur_Hit :: struct { x, y, a, q: f32 }

Sur_Knot :: struct { x, y, px, py: f32 }

Sur_Seed :: struct { d: [3]f32, on, j: f32 }
Sur_Head :: struct { x, y, r, lum, a, va, ph: f32, home: [2]f32, seeds: [SUR_SEEDS]Sur_Seed }
Sur_Fluff :: struct { p, v, d: [3]f32, L, lum, ph, left: f32, piece: int, s0: [3]f32 }
Sur_Cut :: struct { w, h: f32, letters: int } // the message the words were cut from
Sur_Piece :: struct { x, y, w, h, x0, y0, wait, long, up, side, ph: f32, line: int }

Sur_Leaf_Mode :: enum u8 { Lie, Whirl, Fall, Land }
Sur_Leaf :: struct {
	h, p, v, s0: [3]f32, // its place; where it is, how it goes, where it set off or came down
	hr, r, w, r0: [3]f32, // how it lies there; how it is turned now
	c:           [3]f32,
	kind, curl, size, lum, depth, ph, mound, stray: f32,
	wait, ang, rho, tall, end, t: f32,
	mode:        Sur_Leaf_Mode,
	quat:        [4]f32,
}

Sur_Lamp :: struct { x, y, z, s, v, l, ph, f, b: f32 }

Sur_World :: struct {
	x, y, vx, vy, turn, vturn: f32, // the composer's sway
	done1, done2, done3:       bool, // things that happen once
	hits:                      [10]Sur_Hit,
	hit_n:                     int,
	bits, bits2:               [dynamic]Sur_Bit,
	owed:                      f32,
	last:                      f32,
	u, v:                      [129]f32, // the water's height and speed; the snow's depth
	inf, vinf:                 f32,
	rope, hose:                [20]Sur_Knot,
	roped, hosed:              bool,
	flow, speed:               f32,
	heads:                     [dynamic]Sur_Head,
	fluff:                     [dynamic]Sur_Fluff,
	pieces:                    [dynamic]Sur_Piece,
	leaves:                    [dynamic]Sur_Leaf,
	lamps:                     [dynamic]Sur_Lamp,
	heat, flick, fx:           f32,
	before:                    [2]f32,
	cut:                       Sur_Cut,
	box:                       [2]f32, // where the composer was, last frame
	placed:                    bool,
}

SUR_SEEDS :: 110
SUR_LEAVES :: 1300
SUR_GRASS :: 7000
SUR_BITS_MAX :: 900
TAU32 :: f32(math.TAU)

sur_world_clear :: proc() {
	w := &g_sur.w
	delete(w.bits)
	delete(w.bits2)
	delete(w.heads)
	delete(w.fluff)
	delete(w.pieces)
	delete(w.leaves)
	delete(w.lamps)
	w^ = {}
}

sur_world_frame :: proc(dt: f32) {
	clear_hits()
	w, b := &g_sur.w, g_sur.frame.common.box
	if w.placed && g_sur.on && w.box != b.xy { // on its way down: what floats about it comes along
		d := b.xy - w.box
		for &s in w.bits do s.x, s.y = s.x + d.x, s.y + d.y
		for &s in w.bits2 do s.x, s.y = s.x + d.x, s.y + d.y
		for &h in w.hits do h.x, h.y = h.x + d.x, h.y + d.y
	}
	w.box, w.placed = b.xy, true
	if g_sur.stay && g_sur.typed != g_sur.keys do sur_key()
	g_sur.keys = g_sur.typed
	switch g_sur.kind {
	case .Flood:   sur_flood(dt)
	case .Zero:    sur_zero(dt)
	case .Snow:    sur_snow(dt)
	case .Cloud:   sur_cloud(dt)
	case .Balloon: sur_balloon(min(dt, 1.0 / 40))
	case .Meadow:  sur_meadow(dt)
	case .Falls:   sur_falls(dt)
	case .Seeds:   sur_seeds(dt)
	case .Leaves:  sur_leaves(dt)
	case .Lantern: sur_lantern(dt)
	}
}

// ── Shared ───────────────────────────────────────────────────────────────────

@(private = "file")
Now :: struct {
	b:        Rect, // the composer's box
	sheet:    Rect,
	m:        Rect, // the bubble, where it belongs
	from, to: [2]f32, // the middle of the words, then and there
	age:      f32,
	grow:     f32,
	gone:     f32, // how far it has left
	tm:       Sur_Times,
	clock:    f32,
	held:     f32, // the composer still has the words
	turn:     f32,
}

@(private = "file")
now :: proc() -> (n: Now) {
	c := &g_sur.frame.common
	n.b = {c.box.x, c.box.y, c.box.z, c.box.w}
	n.sheet = {c.sheet.x, c.sheet.y, c.sheet.z, c.sheet.w}
	n.m = g_sur.note
	if g_sur.noted {
		n.from = g_sur.from
		n.from.y += (min(n.from.y, n.b.y - g_sur.down.y - n.m.h * 0.5 - 4) - n.from.y) * sur_smooth(g_sur.lift)
		n.from += (g_sur.start - g_sur.from) * sur_far()
	} else do n.from = {n.b.x + n.b.w * 0.5, n.b.y + n.b.h * 0.5}
	n.to = {n.m.x + n.m.w * 0.5, n.m.y + n.m.h * 0.5}
	n.tm = SUR_TIMES[g_sur.kind]
	n.age = g_sur.t - n.tm.lead
	n.gone = max(g_sur.gone, sur_part(n.age, n.tm.out, n.tm.end - 0.03))
	n.grow = sur_smooth(g_sur.rise) * (1 - sur_smooth(n.gone))
	n.clock = g_sur.clock
	n.held = 1 - sur_smooth(n.age / 0.30)
	return
}

// How much of it is still as on the home: 1 there, 0 once the composer is down.
@(private = "file")
home_part :: proc() -> f32 { return g_sur.stay ? 1 : sur_far() }

// The words lie on the composer until they leave it: they move and turn as it does.
@(private = "file")
ride :: proc(n: ^Now, dx, dy, turn: f32) {
	c := [2]f32{n.b.x + n.b.w * 0.5, n.b.y + n.b.h * 0.5}
	d := n.from - c
	q, s := math.cos(turn), math.sin(turn)
	n.from += ([2]f32{c.x + dx + d.x * q - d.y * s, c.y + dy + d.x * s + d.y * q} - n.from) * n.held
	n.turn = turn * n.held
}

// From where the words were to their bubble. u: 0..1; up: how high it goes over the straight line
@(private = "file")
way :: proc(n: Now, u, up: f32) -> [2]f32 { return n.from + (n.to - n.from) * u - {0, 4 * up * u * (1 - u)} }

@(private = "file")
off :: proc(n: Now, p: [2]f32, z: f32 = 0) -> [3]f32 { return {p.x - n.to.x, p.y - n.to.y, z} }

@(private = "file")
rnd :: proc(a, b: f32) -> f32 { return sur_between(a, b) }
@(private = "file")
sign_of :: proc(x: f32) -> f32 { return x < 0 ? -1 : 1 }

@(private = "file")
spring :: proc(x, v: ^f32, k, drag, dt: f32) {
	v^ += (-x^ * k - v^ * drag) * dt
	x^ += v^ * dt
}

@(private = "file")
hit :: proc(x, y, q: f32) {
	w := &g_sur.w
	w.hits[w.hit_n % len(w.hits)] = {x, y, 0, q}
	w.hit_n += 1
}
@(private = "file")
hits_step :: proc(dt, life: f32) {
	for &h, i in g_sur.w.hits {
		h.a += dt
		if h.a > life do h.q = 0
		g_sur.frame.common.hit[i] = {h.x, h.y, h.a, h.q}
	}
}
@(private = "file")
clear_hits :: proc() { g_sur.frame.common.hit = {} }

@(private = "file")
bit :: proc(list: ^[dynamic]Sur_Bit, b: Sur_Bit) { if len(list) < SUR_BITS_MAX do append(list, b) }

@(private = "file")
over_note :: proc(n: Now, x, y: f32) -> bool { return n.age > n.tm.hit && x > n.m.x && x < n.m.x + n.m.w && y > n.m.y && y < n.m.y + n.m.h }

@(private = "file")
hash :: proc(x, y: i32) -> f32 {
	h := u32(x) * 374761393 + u32(y) * 668265263
	h = (h ~ (h >> 13)) * 1274126177
	return f32((h ~ (h >> 16)) >> 8) / f32(1 << 24)
}
@(private = "file")
noise :: proc(x: f32, y: f32 = 0) -> f32 {
	xi, yi := math.floor(x), math.floor(y)
	u, v := sur_smooth(x - xi), sur_smooth(y - yi)
	a, b := i32(xi), i32(yi)
	return sur_lerp(sur_lerp(hash(a, b), hash(a + 1, b), u), sur_lerp(hash(a, b + 1), hash(a + 1, b + 1), u), v)
}
// Air: turning, without anywhere it comes from or goes to.
@(private = "file")
curl :: proc(x, y, t: f32) -> [2]f32 {
	E :: f32(0.35)
	at :: proc(a, b, t: f32) -> f32 { return noise(a + t * 0.31 + 50, b - t * 0.23 + 90) }
	return {(at(x, y + E, t) - at(x, y - E, t)) / E, -(at(x + E, y, t) - at(x - E, y, t)) / E}
}

@(private = "file")
rgb :: proc(night, day: [3]f32, a: f32) -> [4]f32 {
	c := g_sur.frame.common.day > 0.5 ? day : night
	return {c.x, c.y, c.z, a}
}

// A key on the home, where the caret is.
@(private = "file")
sur_key :: proc() {
	n, w := now(), &g_sur.w
	b := n.b
	x := clamp(g_sur.caret, b.x + 12, b.x + b.w - 12)
	side := (x - b.x - b.w * 0.5) / b.w
	switch g_sur.kind {
	case .Flood:
		water_poke(n, x, 24, 2.6)
		w.vy += 9
		w.vturn += side * 0.03
		if sur_rand() < 0.5 do bubbles(2, x, b.y + b.h + 14, 16, 3)
	case .Zero:
		hit(x, b.y + b.h * 0.5, 0.34)
		w.vturn += side * 0.03
	case .Snow:
		for _ in 0 ..< 3 do bit(&w.bits, {x = x + rnd(-14, 14), y = b.y - 5, vx = rnd(-34, 34), vy = -rnd(30, 90), r = rnd(0.6, 1.5), life = rnd(0.5, 1)})
	case .Cloud:
		hit(x, b.y + b.h + rnd(4, 30), 0.45)
		w.vy += 9
		w.vturn += side * 0.03
	case .Balloon:
		w.vinf += 0.9
		w.vturn += side * 0.03
	case .Meadow:
		w.vy += 10
		if sur_rand() < 0.5 do bit(&w.bits, {x = x + rnd(-30, 30), y = b.y + b.h + rnd(0, 30), vx = rnd(20, 90), vy = -rnd(50, 130), r = rnd(1, 2.3), ph = rnd(0, TAU32), life = rnd(1.2, 2.4)})
	case .Falls:
		falls_burst(n, x, 5, 10, 240)
		w.vy += 14
	case .Seeds:
		for &h in w.heads do h.va += rnd(0.10, 0.34)
	case .Leaves:
		w.vturn += side * 0.16
	case .Lantern:
		w.flick = min(w.flick + 0.22, 0.8)
		w.fx = sur_lerp(w.fx, x, 0.25)
	}
}

// ── Flood ────────────────────────────────────────────────────────────────────
// Water comes up under the box until it floats. It bursts out from under the words and throws them up as
// the message, falls back on the box, which goes under and bobs up again, and drains away.

@(private = "file")
water_poke :: proc(n: Now, x, much, wide: f32) {
	w := &g_sur.w
	m := (x - n.sheet.x) / n.sheet.w * 128
	for i in 1 ..< 128 do w.v[i] += much * math.exp(-math.pow((f32(i) - m) / wide * n.sheet.w / 1280, 2))
}
@(private = "file")
water_at :: proc(n: Now, x: f32) -> f32 {
	i := clamp((x - n.sheet.x) / n.sheet.w, 0, 1) * 128
	k := min(int(i), 127)
	wl := &g_sur.frame.common.wl
	return sur_lerp(wl[k], wl[k + 1], i - f32(k))
}
@(private = "file")
water_splash :: proc(n: Now, x: f32, count: int, force, wide: f32) {
	for _ in 0 ..< count {
		a := rnd(-1, 1)
		bit(&g_sur.w.bits, {x = x + a * wide, y = water_at(n, x + a * wide) - 1, z = sur_rand() < 0.5 ? rnd(-60, -10) : rnd(8, 40), vx = a * force * 0.45 + rnd(-25, 25), vy = -force * (1 - a * a * 0.5) * rnd(0.3, 1.05), r = 0.6 + math.pow(sur_rand(), 3) * 2.2})
	}
}
@(private = "file")
bubbles :: proc(count: int, x, y, wide, r: f32) {
	for _ in 0 ..< count do bit(&g_sur.w.bits2, {x = x + rnd(-wide, wide), y = y + rnd(-6, 30), z = rnd(-60, 30), r = 0.8 + math.pow(sur_rand(), 2.4) * r, ph = rnd(0, 100)})
}

@(private = "file")
sur_flood :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	afloat := sur_smooth((n.grow - 0.75) / 0.25)
	ride(&n, 0, w.y * afloat, w.turn * afloat)
	base := b.y + b.h * 0.985
	sunk := n.sheet.y + n.sheet.h + 26
	mean := sur_lerp(sunk, base, n.grow)
	level :: proc(n: Now, w: ^Sur_World, mean, t: f32) {
		for i in 0 ..< 129 {
			x := f32(i) / 128 * n.sheet.w
			g_sur.frame.common.wl[i] = mean + (math.sin(x * 0.010 + t * 1.2) * 2.0 + math.sin(x * 0.021 - t * 1.7) * 1.2 + math.sin(x * 0.034 + t * 5) * 5 * (1 - n.grow)) - w.u[i]
		}
	}
	if !w.done1 { // the first frame: no height yet for the rest to go by
		w.done1 = true
		level(n, w, mean, t)
		water_poke(n, n.sheet.x + n.sheet.w * 0.2, 160, 9)
	}

	// The jet: it bursts from under the words with the message on top, then drops away beneath it.
	k := sur_part(a, 0.05, n.tm.hit)
	jx := sur_lerp(n.from.x, n.to.x, sur_both(k))
	jy := sur_lerp(n.from.y, n.to.y, 1 - math.pow(1 - k, 2.4)) - 20 * math.sin(math.PI * sur_part(a, 0.34, 1.05))
	fall := math.pow(sur_part(a, n.tm.hit + 0.02, n.tm.hit + 0.52), 2)
	top := sur_lerp(jy + n.m.h * 0.3, base + 10, fall)
	wide := (sur_lerp(15, 30, sur_part(a, 0, 0.3)) + min(n.m.w, 260) * 0.05) * (1 + fall * 0.7)
	rel := a - n.tm.hit
	if a > 0 && a < 0.4 do water_poke(n, n.from.x, 45, 2.4)
	if a > 0.06 && rel < 0.1 {
		for _ in 0 ..< 9 {
			s := rnd(-1, 1)
			bit(&w.bits, {x = jx + s * wide * 1.5, y = top + rnd(-4, 8), z = sur_rand() < 0.6 ? -20 : 20, vx = s * rnd(60, 260), vy = rnd(-230, 30), r = 0.6 + math.pow(sur_rand(), 3) * 2.4})
		}
	} else if rel > 0 && rel < 0.9 {
		if sur_rand() < 0.75 do bit(&w.bits, {x = n.m.x + rnd(12, max(n.m.w - 12, 13)), y = jy + n.m.h * 0.5, z = 10, vy = rnd(0, 20), r = 0.6 + math.pow(sur_rand(), 3) * 1.6})
		if fall < 1 do for _ in 0 ..< 6 do bit(&w.bits, {x = jx + rnd(-1, 1) * wide, y = top + rnd(0, 40), z = -20, vx = rnd(-60, 60), vy = rnd(-40, 200), r = 0.6 + math.pow(sur_rand(), 3) * 2.4})
	}

	// What falls back pushes the box under
	if a >= 1.02 && !w.done2 {
		w.done2 = true
		w.vy = 430
		w.vturn += clamp((n.to.x - b.x - b.w * 0.5) / b.w, -0.4, 0.4) * 2.2
		water_poke(n, n.to.x, -700, 7)
		water_poke(n, n.to.x - 200, 220, 6)
		water_poke(n, n.to.x + 200, 220, 6)
		water_splash(n, n.to.x, 220, 380, 90)
		bubbles(90, n.to.x, base + 24, 150, 7)
	}
	if w.done2 && !w.done3 && a > 1.22 && w.y < 10 {
		w.done3 = true
		for u in ([4]f32{0.08, 0.35, 0.65, 0.92}) {
			water_splash(n, b.x + b.w * u, 34, 210, 60)
			water_poke(n, b.x + b.w * u, 90, 4)
		}
	}
	if sur_rand() < dt * 5 do bubbles(1, rnd(b.x - 80, b.x + b.w + 80), n.sheet.y + n.sheet.h + 6, 40, 4)

	steps := max(int(math.ceil(dt / 0.004)), 1)
	h := dt / f32(steps)
	for _ in 0 ..< steps {
		for i in 1 ..< 128 do w.v[i] += ((w.u[i - 1] + w.u[i + 1] - 2 * w.u[i]) * 2600 - w.u[i] * 14) * h
		e := math.exp(-h * 1.5)
		for i in 1 ..< 128 {
			w.v[i] *= e
			w.u[i] = clamp(w.u[i] + w.v[i] * h, -60, 60)
		}
		w.u[0], w.u[128] = w.u[1], w.u[127]
	}
	level(n, w, mean, t)

	L, Q, M := water_at(n, b.x + b.w * 0.15), water_at(n, b.x + b.w * 0.85), water_at(n, b.x + b.w * 0.5)
	wet: f32 = w.y > 30 ? 34 : 70
	w.vy += (((L + Q + M) / 3 - mean - w.y) * wet - w.vy * (w.y > 30 ? 4.2 : 7)) * dt
	w.y += w.vy * dt
	w.vturn += ((math.atan2(Q - L, b.w * 0.7) - w.turn) * 60 - w.vturn * 6) * dt
	w.turn = clamp(w.turn + w.vturn * dt, -0.10, 0.10)

	keep := 0
	for &s in w.bits2 {
		s.vy = sur_damp(s.vy, 34 + s.r * 17, 0.3, dt)
		s.y -= s.vy * dt
		s.x += math.sin(t * 5 + s.ph) * s.r * 4 * dt
		if s.y > water_at(n, s.x) + s.r && s.y < n.sheet.y + n.sheet.h + 60 {
			w.bits2[keep] = s
			keep += 1
		}
	}
	resize(&w.bits2, keep)
	keep = 0
	for &s in w.bits {
		s.vy += 760 * dt
		s.x += s.vx * dt
		s.y += s.vy * dt
		if !(s.vy > 0 && s.y > water_at(n, s.x) + 3) {
			w.bits[keep] = s
			keep += 1
		}
	}
	resize(&w.bits, keep)

	sur_put(.Flood_Tank, 0)
	drop := rgb({0.75, 0.92, 0.98}, {0.42, 0.72, 0.82}, 0.85)
	for near in 0 ..< 2 {
		first := len(g_sur.inst)
		for s in w.bits do if (s.z > 0) == (near == 1) && !over_note(n, s.x, s.y) do sur_spot(s.x, s.y, s.z, s.r * 1.5, drop)
		if near == 0 {
			sur_spots_end(first, 0.4)
			sur_card(.Flood_Card, false, {0, w.y * afloat, 0}, {0, 0, w.turn * afloat})
			if a > 0 && fall < 1 do sur_put(.Flood_Jet, 1, {0 = {sur_lerp(n.from.x, n.to.x, sur_part(a, 0.1, 0.7) * 0.8), jx, top, wide}, 1 = {0.55 * sur_part(a, n.tm.hit, n.tm.hit + 0.55), 0, 0, 0}})
			rock := a > 0 ? 0.10 * math.sin(a * 15) * math.exp(-a * 2.6) * (1 - sur_part(a, 1.2, 1.4)) : 0
			sur_card(a > 0 && a < n.tm.done ? .Flood_Card : .Card, true, off(n, {jx, jy}), {0, 0, rock + n.turn})
		} else do sur_spots_end(first, 0.4)
	}
	first := len(g_sur.inst)
	for s in w.bits2 do sur_spot(s.x, s.y, s.z, s.r, rgb({0.62, 0.92, 0.96}, {0.95, 1, 1}, 0.9))
	sur_spots_end(first, 1, .Flood_Bub)
}

// ── Zero ─────────────────────────────────────────────────────────────────────

@(private = "file")
sur_zero :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	if a >= 0 && !w.done1 {
		w.done1 = true
		w.vy += 60
		w.vx -= 40
		w.vturn += (n.from.x - b.x - b.w * 0.5) / b.w * -0.3
	}
	dx, dy, turn := (math.sin(t * 0.43) * 5 + w.x) * n.grow, (math.sin(t * 0.61) * 3 + w.y) * n.grow, (w.turn + math.sin(t * 0.37) * 0.010) * n.grow
	ride(&n, dx, dy, turn)
	u := sur_part(a, 0.02, n.tm.hit)
	at := way(n, u * u * (3 - 2 * u), 18)
	budk := 1 - sur_smooth(sur_part(a, 0.02, 0.3)) * (1 - sur_smooth(sur_part(a, n.tm.hit * 0.66, n.tm.hit)))
	size := 1 - 0.16 * math.sin(math.PI * u)
	wob := sur_smooth(sur_part(a, 0, 0.2)) * (1 - sur_part(a, n.tm.hit, n.tm.hit + 0.25) * 0.8)
	neck := a > 0 ? 1 - sur_part(a, 0.05, 0.62) : 0
	bead :: proc(x, y, vx, vy, r: f32) { bit(&g_sur.w.bits, {x = x, y = y, vx = vx, vy = vy, r = r}) }
	if a > 0.62 && !w.done2 { // the neck breaks into beads
		w.done2 = true
		w.vy += 50
		hit(at.x, b.y - 10, 1.3)
		for i in 0 ..< 9 do bead(sur_lerp(at.x, n.from.x, 0.2) + rnd(-8, 8), sur_lerp(b.y - 30, at.y + 30, f32(i) / 9), rnd(-20, 20), rnd(-30, 50), rnd(1.5, 5))
	}
	if a > n.tm.hit + 0.06 && !w.done3 { // the skin snaps
		w.done3 = true
		for i in 0 ..< 70 {
			ang, v := f32(i) / 70 * TAU32, rnd(40, 200)
			bead(n.to.x + math.cos(ang) * (n.m.w * 0.5 + 22), n.to.y + math.sin(ang) * (n.m.h * 0.5 + 18), math.cos(ang) * v, math.sin(ang) * v, 0.8 + math.pow(sur_rand(), 3) * 5)
		}
	}
	hits_step(dt, 1.8)
	spring(&w.turn, &w.vturn, 9, 1.6, dt)
	spring(&w.x, &w.vx, 22, 2.4, dt)
	spring(&w.y, &w.vy, 26, 2.6, dt)
	keep := 0
	cx := b.x + b.w * 0.5
	haste := max(1300, (b.y - n.to.y) * 5.5)
	for &s in w.bits { // they drift home into the water
		s.a += dt
		pull := sur_smooth((s.a - 0.12) / 0.4)
		to := [2]f32{clamp(s.x, b.x + 30, b.x + b.w - 30) * 0.8 + cx * 0.2, b.y + b.h * 0.5}
		d := to - {s.x, s.y}
		d /= max(linalg.length(d), 1)
		e := math.exp(-dt * 1.7)
		s.vx = s.vx * e + d.x * pull * haste * dt
		s.vy = s.vy * e + d.y * pull * haste * dt
		s.x += s.vx * dt
		s.y += s.vy * dt
		if s.a > 0.4 && s.y > b.y - 34 && s.y < b.y + b.h + 60 {
			if s.r > 1.6 && t - w.last > 0.05 {
				w.last = t
				hit(s.x, s.y, clamp(s.r / 7, 0.2, 0.7))
			}
			continue
		}
		w.bits[keep] = s
		keep += 1
	}
	resize(&w.bits, keep)

	k: [8][4]f32
	k[0] = {at.x, at.y, size, wob}
	k[1] = {budk, sur_smooth(sur_part(a, 0, 0.16)), neck, 1 + 1.4 * (a > 0 ? math.exp(-a * 1.4) : 0)}
	k[2] = {dx, dy, turn, n.grow}
	k[3] = {max(a - n.tm.hit, 0) * 900, home_part(), 0, 0}
	// The box itself, under its drop until the drop is there and again while it goes
	if n.grow < 1 do sur_card(.Card, false, {k[2].x, k[2].y, 0}, {0, 0, k[2].z})
	sur_put(.Zero_Blob, 1, k)
	if a <= 0 || a > n.tm.done do sur_card(.Card, true, off(n, a <= 0 ? n.from : n.to), {0, 0, n.turn})
	else if neck <= 0 do sur_put(.Zero_Drop, 1, k)
	first := len(g_sur.inst)
	for s in w.bits do sur_spot(s.x, s.y, 0, s.r * 1.5, rgb({0.62, 0.86, 0.94}, {0.50, 0.76, 0.86}, 0.8))
	sur_spots_end(first, 0.5)
	first = len(g_sur.inst)
	for s in w.bits do if s.r > 2 do sur_spot(s.x - s.r * 0.3, s.y - s.r * 0.35, 1, s.r * 0.45, {1, 1, 1, 0.9})
	sur_spots_end(first, 0)
}

// ── Snow ─────────────────────────────────────────────────────────────────────
// Snow settles on the box, packs round the words, flies, and splats open as the message.

@(private = "file")
snow_rim :: proc(m: Rect, s: f32) -> (p, out: [2]f32) { // a place on the bubble's edge and the way out from it
	d := s * 2 * (m.w + m.h)
	if d < m.w do return {m.x + d, m.y}, {0, -1}
	d -= m.w
	if d < m.h do return {m.x + m.w, m.y + d}, {1, 0}
	d -= m.h
	if d < m.w do return {m.x + m.w - d, m.y + m.h}, {0, 1}
	d -= m.w
	return {m.x, m.y + m.h - d}, {-1, 0}
}

@(private = "file")
sur_snow :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	PUFF, FLAKE, PACK, CLUMP :: u8(0), u8(1), u8(2), u8(3)
	deep :: proc(i: int, wide: f32) -> f32 {
		x := f32(i) / 128 * wide
		ends := sur_smooth((min(x, wide - x) - 6) / 30)
		return 11.5 * (0.40 + 0.80 * math.pow(noise(x * 0.014 + 31), 1.3) + 0.24 * noise(x * 0.055, 9)) * ends
	}
	if !w.done1 {
		w.done1 = true
		for _ in 0 ..< 150 do bit(&w.bits2, {x = rnd(b.x - 180, b.x + b.w + 180), y = rnd(b.y - 330, b.y + 60), vy = rnd(38, 95), r = rnd(0.6, 1.8), a = rnd(0.25, 0.95), ph = rnd(0, TAU32), kind = FLAKE})
	}
	if a < 0 { // it comes down fast
		for i in 0 ..< 129 do w.u[i] = deep(i, b.w) * sur_smooth(g_sur.rise * 1.25 - 0.25 * noise(f32(i) * 0.2, 3))
	} else if !w.done2 {
		w.done2 = true
		for i in 2 ..< 127 { // what lies there goes into the ball, most from near the words
			x := b.x + f32(i) / 128 * b.w
			d := abs(x - n.from.x)
			up := w.u[i] * clamp(1.1 - d / 420, 0.25, 0.9)
			w.u[i] -= up
			for _ in 0 ..< int(up * 1.3 + sur_rand()) do bit(&w.bits2, {x = x + rnd(-3, 3), y = b.y - rnd(0, up), r = rnd(0.6, 1.6), life = d / 420 * 0.07 + rnd(0, 0.05), ph = rnd(-1, 1), kind = PACK})
		}
	}
	u := sur_part(a, 0.18, n.tm.hit)
	dist := linalg.length(n.to - n.from)
	at := way(n, u, clamp(dist * 0.3, 26, 78))
	at.y += 5 * sur_smooth(sur_part(a, 0, 0.18)) * (1 - u)
	r := (17 + min(n.m.w, 300) * 0.035) * (0.3 + 0.7 * sur_smooth(sur_part(a, 0.02, 0.2))) * (1 + 0.35 * math.sin(u * math.PI))
	puff :: proc(x, y, vx, vy, r, life: f32) { bit(&g_sur.w.bits, {x = x, y = y, vx = vx, vy = vy, r = r, life = life}) }
	if a > 0.18 && a < n.tm.hit do for _ in 0 ..< 5 do puff(at.x + rnd(-1, 1) * r * 0.8, at.y + rnd(-1, 1) * r * 0.8, (at.x - w.before.x) * 14 + rnd(-30, 30), (at.y - w.before.y) * 14 + rnd(-30, 30), rnd(0.5, 1.6), rnd(0.6, 1.3))
	w.before = at
	if a >= n.tm.hit && !w.done3 {
		w.done3 = true
		packed := 0
		for q in w.bits2 do if q.kind == FLAKE { // what was packed is the ball now
			w.bits2[packed] = q
			packed += 1
		}
		resize(&w.bits2, packed)
		count := int((n.m.w + n.m.h) / 3.2)
		for i in 0 ..< count do bit(&w.bits2, {x = (f32(i) + rnd(0, 1)) / f32(count), r = 2 + math.pow(noise(f32(i) * 0.35, 17), 1.4) * 13 + rnd(0, 2.5), ph = rnd(-2, 4), vy = rnd(0.55, 1.2), life = rnd(0.25, 0.75), kind = CLUMP})
		for _ in 0 ..< 130 {
			p, o := snow_rim(n.m, sur_rand())
			v := rnd(60, 280)
			puff(p.x, p.y, o.x * v + rnd(-40, 40), o.y * v + rnd(-40, 40), 0.6 + math.pow(sur_rand(), 3) * 2.6, rnd(0.6, 1.5))
		}
	}
	keep := 0
	for &s in w.bits {
		s.a += dt
		slow := math.exp(-dt * (3.4 - min(s.r, 2.6)))
		c := curl(s.x * 0.022, s.y * 0.022, t)
		s.vx = s.vx * slow + c.x * 88 * dt
		s.vy = s.vy * slow + (c.y * 26 + 62 + s.r * 46) * dt
		s.x += s.vx * dt
		s.y += s.vy * dt
		if s.vy > 0 && s.x > b.x + 8 && s.x < b.x + b.w - 8 && s.y >= b.y - 2 && s.y < b.y + 10 { // it lands on the box again
			i := int((s.x - b.x) / b.w * 128)
			w.u[clamp(i, 1, 127)] = min(w.u[clamp(i, 1, 127)] + 0.4 * s.r, 14)
			continue
		}
		if s.a < s.life {
			w.bits[keep] = s
			keep += 1
		}
	}
	resize(&w.bits, keep)
	for i in 1 ..< 128 { // too steep slides
		m := (w.u[i - 1] + w.u[i + 1]) * 0.5
		if a > 0 do w.u[i] += (m - w.u[i]) * min(dt * 9, 1)
	}
	for i in 0 ..< 129 do g_sur.frame.common.wl[i] = w.u[i] * n.grow

	first := len(g_sur.inst)
	pale := proc(a: f32) -> [4]f32 { return rgb({0.93, 0.96, 1}, {0.58, 0.68, 0.84}, a) }
	for &s in w.bits2 do if s.kind == FLAKE {
		s.y += s.vy * dt
		s.x += (math.sin(t * 1.2 + s.ph) * 8 - 10) * dt
		if s.y > b.y - w.u[clamp(int((s.x - b.x) / b.w * 128), 0, 128)] && s.x > b.x && s.x < b.x + b.w || s.y > b.y + 110 do s.y, s.x = b.y - 330, rnd(b.x - 180, b.x + b.w + 180)
		e := sur_smooth((s.y - b.y + 330) / 110) * sur_smooth((b.y + 110 - s.y) / 80)
		sur_spot(s.x, s.y, 0, s.r * 1.5, pale(s.a * e))
	}
	sur_spots_end(first, 0.9, layer = 0)
	sur_card(.Card, false)
	sur_put(.Snow_Bank, 1)

	if a < n.tm.hit {
		if a < 0.16 {
			k := math.pow(sur_part(a, 0, 0.16), 2)
			sur_card(.Card, true, off(n, n.from + (at - n.from) * k), scale = sur_lerp(1, 0.15, k), k2 = {1 - k, -1e6, 0, 0})
		}
		if a > 0 do sur_put(.Snow_Ball, 1, {0 = {at.x, at.y, r, u * 7}, 1 = {sur_smooth(a / 0.10), 0, 0, 0}})
		first = len(g_sur.inst)
		for s in w.bits2 do if s.kind == PACK {
			k := math.pow(sur_part(a, s.life, s.life + 0.12), 2)
			if k < 1 do sur_spot(sur_lerp(s.x, at.x, k) + s.ph * 9 * math.sin(k * math.PI), sur_lerp(s.y, at.y, k) - 26 * math.sin(k * math.PI), 0, s.r * 1.5, pale(0.95))
		}
		sur_spots_end(first, 0.9)
	} else {
		T := a - n.tm.hit
		out := 1 - math.exp(-(T + 0.012) * 40)
		sur_card(.Card, true)
		for pass in 0 ..< 2 { // the snow round it, thick and thin, sagging as it lets go: its shade, then itself
			first = len(g_sur.inst)
			for s in w.bits2 do if s.kind == CLUMP {
				p, o := snow_rim(n.m, s.x)
				g := max(T - s.life, 0)
				rr := s.r * out * (pass == 0 ? 1.06 : 1) * (1 - sur_smooth(g / 0.6))
				if rr < 0.3 do continue
				append(&g_sur.inst, clamp(p.x, n.m.x + 7, n.m.x + n.m.w - 7) + o.x * (7 + s.ph * out), clamp(p.y, n.m.y + 7, n.m.y + n.m.h - 7) + o.y * (7 + s.ph * out) + 230 * g * g * s.vy + (pass == 0 ? 1.6 : 0), rr, 1)
			}
			if c := (len(g_sur.inst) - first) / 4; c > 0 do sur_put(.Snow_Clump, 1, {0 = pass == 0 ? {0.557, 0.647, 0.796, 1} : {0.933, 0.957, 0.992, 1}}, first = first, count = c)
		}
	}
	first = len(g_sur.inst)
	for s in w.bits do if !over_note(n, s.x, s.y) do sur_spot(s.x, s.y, 0, s.r * 1.6, pale(0.92 * (1 - sur_smooth((s.a / s.life - 0.45) / 0.55))))
	sur_spots_end(first, 0.9)
}

// ── Cloud ────────────────────────────────────────────────────────────────────
// A sea of cloud rises under the box; it swells up through it, takes the words along, thins away round
// the message and sinks back.

@(private = "file")
sur_cloud :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	if a >= 0 && !w.done1 {
		w.done1 = true
		w.vy -= 70
		w.vturn -= (n.from.x - b.x - b.w * 0.5) / b.w * 0.4
	}
	if a > 1.6 && !w.done2 {
		w.done2 = true
		w.vy += 120
		w.vturn += 0.2
		for _ in 0 ..< 3 do hit(n.m.x + n.m.w * sur_rand(), b.y + b.h + rnd(20, 60), 0.6)
	}
	if a > 0 && a < 0.4 && t - w.last > 0.07 {
		w.last = t
		hit(n.from.x + rnd(-70, 70), n.from.y + rnd(-10, 40), 0.9)
	}
	hits_step(dt, 1.5)
	spring(&w.y, &w.vy, 20, 3, dt)
	spring(&w.turn, &w.vturn, 16, 2.6, dt)
	dx, dy, turn := math.sin(t * 0.4) * 3 * n.grow, (w.y + math.sin(t * 0.7) * 3.5) * n.grow, (w.turn + math.sin(t * 0.5) * 0.007) * n.grow
	ride(&n, dx, dy, turn)
	// The words' own cloud: it swells under them, climbs, thins, and falls back
	u := sur_part(a, 0.10, n.tm.hit)
	at := way(n, sur_both(u) * 0.6 + sur_smooth(u) * 0.4, 14)
	S := b.y + b.h + 14 + (1 - n.grow) * 190
	fall := sur_smooth(sur_part(a, n.tm.hit + 0.25, n.tm.done))
	k: [8][4]f32
	k[0] = {at.x, sur_lerp(at.y, b.y + b.h + 60, fall), sur_lerp(0.55, 1, sur_smooth(sur_part(a, 0, 0.5))) * (1 - 0.35 * fall), sur_smooth(sur_part(a, 0, 0.26)) * (1 - 0.88 * sur_smooth(sur_part(a, n.tm.hit - 0.35, n.tm.hit + 0.35)))}
	if a >= n.tm.done do k[0].w = 0
	k[1] = {S, sur_smooth(sur_part(a, 0.3, 0.85)), 0, 0}
	sur_put(.Cloud_Sky, 2, k)
	sur_put(.Low, 0, low = 0)
	sur_card(.Card, false, {dx, dy, 0}, {0, 0, turn})
	rock := a > 0 ? 0.05 * math.sin(a * 5) * (1 - sur_part(a, 0.5, n.tm.hit)) : 0
	sur_card(.Card, true, off(n, at), {0, 0, rock + n.turn})
	k[1].z = 1
	sur_put(.Cloud_Sky, 3, k)
	sur_put(.Low, 1, low = 1)
}

// ── Balloon ──────────────────────────────────────────────────────────────────
// The box fills into a foil balloon on a string. Its air goes into the words: they swell out of it as a
// balloon of their own and rise on a hose; then that air runs back down and the box comes to rest.

// A string from a to b (loose: only from a), as long as `long`.
@(private = "file")
hang :: proc(c: []Sur_Knot, a, b: [2]f32, loose: bool, long, dt, g: f32, set: ^bool) {
	if dt <= 0 && set^ do return // it stands still
	n := len(c) - 1
	s := long / f32(n)
	if !set^ {
		set^ = true
		for &p, i in c {
			q := a + (b - a) * (f32(i) / f32(n))
			p = {q.x, q.y, q.x, q.y}
		}
	}
	e := math.exp(-dt * 2.2)
	for &p in c {
		vx, vy := (p.x - p.px) * e, (p.y - p.py) * e
		p.px, p.py = p.x, p.y
		p.x += vx
		p.y += vy + g * dt * dt
	}
	for k in 0 ..< 14 {
		c[0].x, c[0].y = a.x, a.y
		if !loose do c[n].x, c[n].y = b.x, b.y
		for i in 0 ..< n {
			p, q := &c[i], &c[i + 1]
			d := [2]f32{q.x - p.x, q.y - p.y}
			l := max(linalg.length(d), 0.001)
			if l < s && k > 7 do continue
			d *= (l - s) / l * 0.5
			p.x += d.x
			p.y += d.y
			q.x -= d.x
			q.y -= d.y
		}
	}
	c[0].x, c[0].y = a.x, a.y
	if !loose do c[n].x, c[n].y = b.x, b.y
}

@(private = "file")
sur_balloon :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	if a >= 0 && !w.done1 {
		w.done1 = true
		w.vturn += 0.30
	}
	// How full the message is, and where. It swells from the words, climbs, bumps to a stop, then empties
	u := sur_part(a, 0.22, n.tm.hit)
	out := sur_smooth(sur_part(a, 1.35, 2.25))
	at := way(n, 1 - math.pow(1 - sur_smooth(u), 1.5), 0)
	sway := a > 0 ? 1 - sur_smooth(sur_part(a, 0.9, 2.1)) : 0
	at.x += math.sin(a * 2.6) * 9 * sway
	at.y -= 7 * math.sin(math.PI * sur_part(a, n.tm.hit - 0.1, n.tm.hit + 0.5))
	turn := 0.10 * math.sin(a * 4.2) * sway
	full := a > 0 ? sur_smooth(sur_part(a, 0, 0.36)) * (1 + 0.14 * math.sin(a * 17) * math.exp(-a * 3.5)) * (1 - out) : 0
	real := sur_smooth(sur_part(a, 0, 0.12)) * (1 - sur_smooth(sur_part(a, 2.1, 2.42)))

	leave := sur_smooth(max(g_sur.gone, sur_part(a, n.tm.out, n.tm.end - 0.05)))
	limp := a > 0 && a < 1.35
	want := a < 0 ? f32(0.95) : limp ? 0.03 : sur_lerp(0.05, 0.62, out)
	w.vinf += ((want * (1 - leave) - w.inf) * (limp ? 70 : 150) - w.vinf * (limp ? 15 : 11)) * dt
	w.inf = max(w.inf + w.vinf * dt, 0)
	box_real := sur_smooth(g_sur.rise / 0.55) * (1 - leave)
	w.vturn += (-w.turn * 22 - w.vturn * 2.4 + math.sin(t * 0.9) * 0.05) * dt
	w.turn += w.vturn * dt
	w.y = sur_damp(w.y, limp ? 5 : -(w.inf - 0.2) * 24, 0.24, dt)
	hold := n.grow
	p := [2]f32{b.x + b.w * 0.5 + math.sin(t * 0.7) * 3 * hold, b.y + b.h * 0.5 + (w.y + math.sin(t * 1.1) * 2) * hold}
	ang := w.turn * hold
	if a < 0.3 { // the words lie on it until they leave
		was := n.from
		ride(&n, p.x - b.x - b.w * 0.5, p.y - b.y - b.h * 0.5, ang)
		at += (n.from - was) * (1 - sur_smooth(u))
		turn += n.turn
	}
	floor := n.sheet.y + n.sheet.h + 30
	foot := p.y + b.h * 0.5 + w.inf * 12
	hang(w.rope[:], {p.x - math.sin(ang) * 20, foot}, {b.x + b.w * 0.5 + 30, floor}, false, max(floor - foot, 10) * (1.012 + 0.10 * (1 - min(w.inf, 1))), dt, 500, &w.roped)

	segs :: proc(c: []Sur_Knot, wide: proc(u, a: f32) -> f32, a, alpha: f32) {
		at :: proc(c: []Sur_Knot, u: f32) -> [2]f32 { // through the knots, smoothly
			n := len(c) - 1
			f := u * f32(n)
			k := min(int(f), n - 1)
			w := f - f32(k)
			P, A, B, Q := c[max(k - 1, 0)], c[k], c[k + 1], c[min(k + 2, n)]
			cr :: proc(a, b, d, e, w: f32) -> f32 { return b + 0.5 * w * (d - a + w * (2 * a - 5 * b + 4 * d - e + w * (3 * (b - d) + e - a))) }
			return {cr(P.x, A.x, B.x, Q.x, w), cr(P.y, A.y, B.y, Q.y, w)}
		}
		N :: 72
		first := len(g_sur.inst)
		for i in 0 ..< N {
			u0, u1 := f32(i) / N, f32(i + 1) / N
			q0, q1 := at(c, u0), at(c, u1)
			append(&g_sur.inst, q0.x, q0.y, q1.x, q1.y, wide(u0, a), wide(u1, a), alpha, 0)
		}
		sur_put(.Cord, 1, first = first, count = N)
	}
	segs(w.rope[:], proc(u, a: f32) -> f32 { return 1.1 }, a, 0.85 * hold)
	sur_card(.Card, false, {p.x - b.x - b.w * 0.5, p.y - b.y - b.h * 0.5 + w.inf * 11 * hold, 0}, {0, 0, ang}, k2 = {1, b.y + b.h + 1, 0, 0})
	if a > 0.1 && a < n.tm.done {
		top := [2]f32{at.x, at.y + n.m.h * 0.5 + full * 7}
		end := [2]f32{p.x + (clamp(n.from.x, b.x + 20, b.x + b.w - 20) - b.x - b.w * 0.5) * 0.55, p.y - b.h * 0.5 - w.inf * 12 + 2}
		loose := sur_part(a, 2.2, 2.5)
		hang(w.hose[:], end, top, loose > 0, max(linalg.length(top - end) * 1.08 + 5, 16) * (1 - 0.95 * loose), dt, 420, &w.hosed)
		segs(w.hose[:], proc(u, a: f32) -> f32 { // swallows of air on their way down
			g: f32
			for k in 0 ..< 4 {
				s := 1 - sur_part(a, 1.3 + f32(k) * 0.2, 1.75 + f32(k) * 0.2)
				if s > 0 && s < 1 do g += math.exp(-math.pow((u - s) / 0.09, 2))
			}
			return 3.0 + 0.5 * math.sin(u * 60) + g * 6.5
		}, a, 1 - loose)
	}
	skin := [8][4]f32{0 = {p.x, p.y, ang, 1}, 1 = {w.inf, box_real, 0, 0}}
	for r, i in g_sur.pics[:g_sur.pic_n] do skin[2 + i] = r + {g_sur.down.x, g_sur.down.y, 0, 0}
	sur_put(.Foil_Skin, 1, skin)
	if g_sur.noted do sur_put(.Foil_Skin, 1, {0 = {at.x, at.y, turn, 1}, 1 = {full, real, 1, 0}})
}

// ── Meadow ───────────────────────────────────────────────────────────────────
// Grass comes up round the box. A gust goes through it, gets under the words and lifts them off like a
// sheet of paper; it flutters up and settles in the chat.

@(private = "file")
sur_meadow :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	front := b.x - 330 + a * (b.w + 700) / 0.95
	gust := a >= 0 ? sur_smooth(a / 0.15) * (1 - sur_smooth(sur_part(a, 1.0, 1.7))) : 0
	seed :: proc(x, y, vx, vy: f32) { bit(&g_sur.w.bits, {x = x, y = y, vx = vx, vy = vy, r = rnd(1, 2.3), ph = rnd(0, TAU32), life = rnd(1.2, 2.4)}) }
	if a > 0.1 && a < 0.95 {
		for _ in 0 ..< 3 do seed(front + rnd(-90, 40), b.y + rnd(-34, 60), rnd(180, 420), rnd(-210, -50))
		if !w.done1 && front > b.x + 60 {
			w.done1 = true
			w.vturn -= 0.35
			w.vy -= 40
		}
	}
	spring(&w.turn, &w.vturn, 40, 7, dt)
	spring(&w.y, &w.vy, 60, 9, dt)
	ride(&n, 0, w.y * n.grow, w.turn * n.grow)
	keep := 0
	for &s in w.bits {
		s.a += dt
		e := math.exp(-dt * 1.1)
		s.vx = s.vx * e + 26 * dt
		s.vy = s.vy * e + (math.sin(t * 2.4 + s.ph) * 30 + 10) * dt
		s.x += s.vx * dt
		s.y += s.vy * dt
		if s.a < s.life {
			w.bits[keep] = s
			keep += 1
		}
	}
	resize(&w.bits, keep)

	end := b.y + b.h
	far, near := end - 30, n.sheet.y + n.sheet.h + 60
	cut := int(SUR_GRASS * math.pow(clamp((end + 8 - far) / (near - far), 0, 1), 1 / 1.25))
	k: [8][4]f32
	k[0] = {a >= 0 ? front : -9e3, gust, 40, n.grow}
	k[1] = {0, SUR_GRASS, 0, 0}
	sur_put(.Grass, 1, k, verts = i32(cut * 24), strip = false)
	lay :: proc(w: ^Sur_World, n: Now, from: f32) { sur_card(.Card, false, {0, w.y * n.grow, 0}, {0, 0, w.turn * n.grow}, k2 = {1, from, n.grow * (1 - home_part()), 0}) }
	lay(w, n, -1e6)
	k[1].x = f32(cut)
	sur_put(.Grass, 1, k, verts = i32((SUR_GRASS - cut) * 24), strip = false)
	lay(w, n, end + 1)
	if a < 0.16 || a > n.tm.done do sur_card(.Card, true, off(n, a < 0.16 ? n.from : n.to), {0, 0, n.turn})
	else {
		u := sur_part(a, 0.24, n.tm.hit)
		at := way(n, sur_both(u) * 0.5 + sur_smooth(u) * 0.5, 34)
		loose := sur_smooth(sur_part(a, 0.16, 0.5)) * (1 - sur_smooth(sur_part(a, n.tm.hit - 0.4, n.tm.done - 0.05)))
		sur_put(.Sheet, 1, {0 = {at.x + math.sin(u * TAU32) * 26, at.y, 60 * math.sin(math.PI * u), 1}, 1 = {loose * (0.55 * math.sin(a * 5.2) - 0.25), loose * (0.20 * math.sin(a * 3.7 + 0.6)), a * 8.5, loose}}, verts = 48 * 6 * 6, strip = false)
	}
	first := len(g_sur.inst)
	for s in w.bits do if !over_note(n, s.x, s.y) do sur_spot(s.x, s.y, 10, s.r * 1.5, rgb({0.80, 0.88, 0.80}, {0.52, 0.62, 0.42}, sur_smooth(s.a / 0.2) * sur_smooth((s.life - s.a) / 0.6) * 0.75))
	sur_spots_end(first, 0.4)
}

// ── Falls ────────────────────────────────────────────────────────────────────
// A waterfall comes down on the box, slows, hangs still and runs back up with the words; it lets go of
// them in the chat, drops back, and its last water goes by.

@(private = "file")
falls_drop :: proc(x, y, vx, vy, r: f32) { bit(&g_sur.w.bits, {x = x, y = y, vx = vx, vy = vy, r = r, top = y}) }

@(private = "file")
falls_burst :: proc(n: Now, x: f32, count: int, wide, up: f32) {
	for _ in 0 ..< count {
		k := rnd(-1, 1)
		falls_drop(x + k * wide, n.b.y + g_sur.w.y - 1, k * rnd(40, 190), -rnd(0.35, 1) * up * (1 - 0.45 * abs(k)), rnd(0.8, 2.4))
	}
}

@(private = "file")
sur_falls :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	head := n.sheet.y
	reach := max(b.y - head + 200, n.sheet.h)
	// Its first water comes down in the lead, its last goes by at the end: down to here, from here
	low := head - 90 + math.pow(min(g_sur.rise / 0.9, 1), 1.6) * (reach + 260)
	high := head - 200 + math.pow(max(g_sur.gone, sur_part(a, n.tm.out, n.tm.end - 0.2)), 1.5) * (reach + 420)
	if low > b.y && !w.done1 {
		w.done1 = true
		falls_burst(n, b.x + b.w * 0.5, 90, b.w * 0.45, 360)
		w.vy += 120
	}
	// How fast the water falls: 1 as usual, 0 hanging, below 0 on its way back up
	S :: sur_smooth
	P :: sur_part
	w.speed = a < 0 ? 1 : 1 - S(P(a, 0, 0.22)) - 1.7 * S(P(a, 0.22, 0.6)) + 1.7 * S(P(a, 1.02, 1.3)) + 1.15 * S(P(a, 1.34, 1.7)) - 0.15 * S(P(a, 1.9, 2.4))
	flow := w.speed * dt
	w.flow += flow
	hits_step(dt, 0.7)
	ride(&n, 0, w.y * n.grow, w.turn * n.grow)
	u := sur_part(a, 0.26, n.tm.hit)
	rise := u * u * (3 - 2 * u) * 0.75 + (1 - (1 - u) * (1 - u)) * 0.25
	at := way(n, rise, 14)
	top := b.y + w.y
	drop := sur_part(a, 1.36, 1.72)
	jet := [4]f32{at.x, sur_lerp(at.y + n.m.h * 0.5 - 4, top, drop * drop), n.m.w * 0.5 + 16, sur_smooth(sur_part(a, 0.16, 0.42)) * (1 - sur_smooth(sur_part(a, 1.70, 1.80)))}
	if a > 0.3 && a < 1.3 do for _ in 0 ..< 4 {
		s: f32 = sur_rand() < 0.5 ? -1 : 1
		falls_drop(at.x + s * (n.m.w * 0.5 + rnd(-6, 14)), at.y + rnd(-0.5, 0.5) * n.m.h, s * rnd(20, 120), rnd(-60, 60), rnd(0.8, 2))
	}
	if a >= 1.70 && !w.done2 {
		w.done2 = true
		falls_burst(n, at.x, 110, n.m.w * 0.5, 560)
		for i in -2 ..= 2 do hit(at.x + f32(i) * n.m.w * 0.2, top, 1.3)
		w.vy += 170
		w.vturn += 0.35
	}
	if w.speed > 0.15 && low > b.y && high < b.y {
		w.owed += dt * 330 * w.speed
		for ; w.owed > 1; w.owed -= 1 do falls_drop(b.x + rnd(6, b.w - 6), top - 1, rnd(-70, 70), -rnd(40, 260), rnd(0.6, 1.5))
	}
	keep := 0
	for &p in w.bits {
		p.a += abs(flow) + dt * 0.12
		p.vy += 900 * flow
		p.x += p.vx * flow
		p.y += p.vy * flow
		if w.speed < 0 do p.y += w.speed * 170 * dt
		if p.a < 1.1 && p.y < p.top + 7 && p.y > n.sheet.y {
			w.bits[keep] = p
			keep += 1
		}
	}
	resize(&w.bits, keep)
	w.vy += (noise(t * 6) - 0.5) * 130 * max(w.speed, 0) * dt
	spring(&w.y, &w.vy, 210, 13, dt)
	w.vturn += (noise(t * 3, 9) - 0.5) * 0.35 * dt
	spring(&w.turn, &w.vturn, 90, 8, dt)

	k: [8][4]f32
	k[0] = {w.flow + 40, w.speed, w.y, sur_smooth(sur_part(a, 1.36, 1.46))}
	k[1] = jet
	k[2] = {low, high, home_part(), 0}
	k[3] = {g_sur.title.x, g_sur.title.y, g_sur.title.w, g_sur.title.h}
	sur_put(.Falls_Water, 0, k)
	under := low > b.y && high < b.y ? n.grow : 0
	sur_card(.Falls_Card, false, {0, w.y * n.grow, 0}, {0, 0, w.turn * n.grow}, k2 = {under, w.flow + 40, 0, 0})
	wet := sur_smooth(sur_part(a, 0.12, 0.4)) * (1 - sur_smooth(sur_part(a, n.tm.hit, n.tm.done)))
	bob := 5 * math.sin(math.PI * sur_part(a, n.tm.hit - 0.05, n.tm.hit + 0.3))
	sur_card(wet > 0 ? .Falls_Card : .Card, true, off(n, at - {0, bob}), {0.12 * wet * math.sin(a * 9), 0, wet * 0.05 * math.sin(a * 7) + n.turn}, k2 = wet > 0 ? {wet, w.flow + 40, 0, 0} : {1, -1e6, 0, 0})
	first := len(g_sur.inst)
	for p in w.bits do if !over_note(n, p.x, p.y) {
		s := 0.018 * w.speed
		append(&g_sur.inst, p.x, p.y, p.vx * s, p.vy * s, p.r, sur_smooth(p.a / 0.05) * sur_smooth((1.1 - p.a) / 0.5) * sur_smooth((p.top + 7 - p.y) / 9) * 0.9, 0, 0)
	}
	if c := (len(g_sur.inst) - first) / 8; c > 0 do sur_put(.Spray, 1, first = first, count = c)
}

// ── Seeds ────────────────────────────────────────────────────────────────────
// Dandelion clocks come up round the box. A breath goes through, and seeds take off with a piece of the
// words hanging from each; the words close up into the message and the seeds drift away.

// The words, cut into at most 44 pieces along their letters. br: the bubble; the text starts at (tx, ty).
sur_cut_words :: proc(quads: []Quad, br: Rect, tx, ty, lh: f32) {
	Letter :: struct { x0, x1: f32, line: int }
	is_letter :: proc(q: Quad) -> bool { return q.kind < 1.5 || q.kind > 2.5 && q.kind < 3.5 } // text, what it stands on (a picture's number), colour emoji
	count := 0
	for q in quads do if is_letter(q) do count += 1
	w := &g_sur.w
	if cut := (Sur_Cut{br.w, br.h, count}); cut == w.cut do return
	else do w.cut = cut
	if count == 0 do return
	// As they stand, left to right: words that run the other way come in theirs
	letters := make([]Letter, count, context.temp_allocator)
	count = 0
	for q in quads do if is_letter(q) {
		letters[count] = {q.x - 1, q.x + q.w + 1, max(int((q.y + q.h * 0.5 - ty) / lh), 0)}
		count += 1
	}
	slice.sort_by(letters, proc(a, b: Letter) -> bool { return a.line != b.line ? a.line < b.line : a.x0 + a.x1 < b.x0 + b.x1 })
	each := max((count + 43) / 44, 1)
	n := 0
	p := &w.pieces
	old := make([]Sur_Piece, len(p), context.temp_allocator)
	copy(old, p[:])
	clear(p)
	for l in letters {
		last: ^Sur_Piece = len(p) > 0 ? &p[len(p) - 1] : nil
		fresh := last == nil || last.line != l.line
		// A mark over a letter goes with it
		on_it := !fresh && l.x1 - max(l.x0, last.x) > 0 && min(last.x + last.w, l.x1) - max(last.x, l.x0) > 0.5 * min(l.x1 - l.x0, last.w)
		if fresh || n >= each && !on_it {
			append(p, Sur_Piece{x = l.x0, y = ty + f32(l.line) * lh, w = l.x1 - l.x0, h = lh, line = l.line, ph = rnd(0, TAU32)})
			n = 1
			continue
		}
		x1 := max(last.x + last.w, l.x1)
		last.x = min(last.x, l.x0)
		last.w = x1 - last.x
		n += on_it ? 0 : 1
	}
	for &c, i in p { // pieces next to each other share the gap, so nothing is drawn twice
		if i + 1 >= len(p) || p[i + 1].line != c.line do continue
		mid := (c.x + c.w + p[i + 1].x) * 0.5
		right := p[i + 1].x + p[i + 1].w
		c.w = mid - c.x
		p[i + 1].x, p[i + 1].w = mid, right - mid
	}
	lines := 1
	for c in p do lines = max(lines, c.line + 1)
	b := g_sur.frame.common.box
	for &c, i in p {
		c.x -= br.x // from the bubble's corner: the chat may move under way
		c.y -= br.y
		mid := [2]f32{c.x + c.w * 0.5, c.y + c.h * 0.5}
		c.x0 = g_sur.from.x + mid.x - br.w * 0.5
		c.y0 = g_sur.from.y + mid.y - br.h * 0.5
		c.wait = 0.03 + 0.26 * clamp(1 - (c.x0 - b.x) / max(b.z, 1), 0, 1) + rnd(0, 0.03)
		c.long = rnd(1.02, 1.06)
		c.up = 34 + (34 * noise(f32(i) * 0.35, 5) + rnd(0, 6)) / f32(lines)
		c.side = (mid.x - br.w * 0.5) * clamp(130 / br.w, 0.12, 0.45) - 16 + rnd(-1.5, 1.5)
		if i < len(old) do c.wait, c.long, c.up, c.ph = old[i].wait, old[i].long, old[i].up, old[i].ph // the window's width changed: they go on from where they are
	}
	for &s in w.fluff do if s.piece >= len(p) do s.piece, s.left = -1, 1
}

@(private = "file")
piece_at :: proc(n: Now, c: Sur_Piece, i, lines: int) -> (x, y, r, u, a: f32) {
	a = n.age - c.wait
	u = clamp(a / c.long, 0, 1)
	e := u < 1 ? sur_lerp(sur_both(u), sur_smooth(u), 0.6) : 1
	k := math.sin(math.PI * e)
	x = sur_lerp(c.x0 + n.from.x - g_sur.from.x, n.m.x + c.x + c.w * 0.5, e) + k * (c.side + math.sin(a * 5 + f32(i) * 0.5) * 3)
	y = sur_lerp(c.y0 + n.from.y - g_sur.from.y, n.m.y + c.y + c.h * 0.5, e) - k * c.up + math.sin(a * 4 + f32(i) * 0.6) * 7 / f32(lines) * k
	r = math.sin(a * 4.6 + c.ph) * 0.34 / f32(lines) * k
	return
}

@(private = "file")
sur_seeds :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	if !w.done1 {
		w.done1 = true
		SPOTS := [6][4]f32{{-0.74, -34, 84, 0.74}, {-0.40, -104, 58, 0.55}, {1.06, 4, 90, 0.74}, {0.20, -12, 46, 0.42}, {-1.12, 30, 60, 0.55}, {-0.92, -150, 34, 0.32}}
		HOME := [6][2]f32{{-0.80, -26}, {-0.56, -128}, {1.06, 4}, {0.62, -92}, {-1.16, 34}, {-0.98, -176}} // clear of the title
		G := f32(math.PI) * (3 - math.sqrt(f32(5)))
		for s, i in SPOTS {
			append(&w.heads, Sur_Head{x = s.x, y = s.y, r = s.z, lum = s.w, ph = rnd(0, TAU32), home = HOME[i]})
			for &d, j in w.heads[i].seeds {
				v := 1 - 2 * (f32(j) + 0.5) / SUR_SEEDS
				k, A := math.sqrt(1 - v * v), f32(j) * G + f32(i)
				d = {{k * math.cos(A), v, k * math.sin(A)}, 1, rnd(0.93, 1.05)}
			}
		}
	}
	wide := min(b.w * 0.5 + 40, n.sheet.w * 0.5 - 20)
	small: f32 = n.sheet.w < 760 ? 0.72 : 0.9
	spot :: proc(n: Now, h: Sur_Head, wide, small: f32) -> [3]f32 {
		p := [2]f32{h.x, h.y} + (h.home - [2]f32{h.x, h.y}) * sur_smooth(home_part())
		return {n.b.x + n.b.w * 0.5 + p.x * wide + h.a * 90, n.b.y + p.y * small + abs(h.a) * 14 + (1 - n.grow) * 260, h.r * small}
	}
	seed_at :: proc(h: Sur_Head, s: Sur_Seed, at: [3]f32, t: f32) -> (p, d: [3]f32, L: f32) {
		c, q := math.cos(h.a), math.sin(h.a)
		v := math.sin(t * 0.5 + h.ph) * 0.12
		x, z := s.d.x * math.cos(v) + s.d.z * math.sin(v), s.d.z * math.cos(v) - s.d.x * math.sin(v)
		d = {x * c - s.d.y * q, x * q + s.d.y * c, z}
		k := at.z * 0.11
		return {at.x + d.x * k, at.y + d.y * k, d.z * k}, d, at.z * 0.60 * s.j
	}
	take :: proc(n: Now, x, wide, small, t: f32) -> (f: Sur_Fluff, ok: bool) { // the loosest seed near x
		w := &g_sur.w
		best: ^Sur_Seed
		head: ^Sur_Head
		q := f32(1e9)
		for &h in w.heads {
			at := spot(n, h, wide, small)
			for _ in 0 ..< 10 {
				s := &h.seeds[min(int(sur_rand() * SUR_SEEDS), SUR_SEEDS - 1)]
				if s.on < 1 do continue
				c := abs(at.x + s.d.x * at.z - x) + s.d.y * 60 - s.d.z * 30 + rnd(0, 60)
				if c < q do q, best, head = c, s, &h
			}
		}
		if best == nil do return
		p, d, L := seed_at(head^, best^, spot(n, head^, wide, small), t)
		best.on = 0
		return {p = p, s0 = p, d = d, L = L, lum = head.lum, ph = rnd(0, TAU32), piece = -1, left = rnd(1.0, 1.8)}, true
	}
	lines := 1
	for c in w.pieces do lines = max(lines, c.line + 1)
	if g_sur.noted && g_sur.t > n.tm.lead * 0.55 && !w.done2 { // one for every piece of the words comes over
		w.done2 = true
		for c, i in w.pieces do if f, ok := take(n, c.x0, wide, small, t); ok {
			f.piece = i
			append(&w.fluff, f)
		}
	}
	breath := a >= 0 ? math.sin(math.PI * sur_part(a, 0, 1.1)) : 0
	for &h, i in w.heads {
		h.va += (-h.a * 26 - h.va * 2.6 + math.sin(t * 0.8 + h.ph) * 0.10 + (noise(t * 0.7, f32(i) * 7) - 0.5) * 0.5 + breath * 5.2) * dt
		h.a = clamp(h.a + h.va * dt, -0.5, 0.5)
	}
	if breath > 0.3 && sur_rand() < dt * 30 do if f, ok := take(n, b.x + rnd(0, b.w), wide, small, t); ok {
		f.v = {rnd(60, 190), -rnd(20, 90), 0}
		append(&w.fluff, f)
	}
	keep := 0
	for &s in w.fluff {
		to := [3]f32{0.14 * math.sin(t * 1.3 + s.ph), -1, 0.25}
		if s.piece >= 0 {
			x, y, r, u, pa := piece_at(n, w.pieces[s.piece], s.piece, lines)
			come := sur_smooth(sur_part(g_sur.t, n.tm.lead * 0.55, n.tm.lead + w.pieces[s.piece].wait + 0.12))
			was := s.p
			s.p = {sur_lerp(s.s0.x, x - r * 8, come), sur_lerp(s.s0.y, y - 9, come) - 40 * math.sin(math.PI * come) * (1 - come), sur_damp(s.p.z, 4, 0.2, dt)}
			s.v = s.v + ((s.p - was) / max(dt, 0.001) - s.v) * 0.3
			s.L = sur_damp(s.L, 30, 0.2, dt)
			to = {-r * 0.9 + clamp(s.v.x / 900, -0.4, 0.4), -1, 0.40}
			if u >= 1 && pa > 0 { // set down: it lets go
				s.piece = -1
				s.v = {rnd(10, 90), -rnd(28, 58), 0}
				s.left = rnd(0.7, 1.3)
			}
		} else {
			s.left -= dt
			e := math.exp(-dt * 1.6)
			c := curl(s.p.x * 0.006, s.p.y * 0.006, t)
			s.v.x = s.v.x * e + (c.x * 60 + 30 + breath * 130) * dt
			s.v.y = s.v.y * e + (c.y * 60 - 34) * dt
			s.p += s.v * dt
			to.x += clamp(s.v.x / 260, -0.5, 0.5)
			if s.left <= 0 do continue
		}
		s.d += (to - s.d) * (1 - math.exp(-dt * 7))
		w.fluff[keep] = s
		keep += 1
	}
	resize(&w.fluff, keep)

	pack :: proc(lum, open: f32) -> f32 { return math.round(clamp(lum, 0, 1) * 64) + clamp(open, 0, 1) * 0.985 }
	put_seed :: proc(p, d: [3]f32, L, lum, open: f32) { append(&g_sur.inst, p.x, p.y, p.z, L, d.x, d.y, d.z, pack(lum, open)) }
	order := [6]int{5, 3, 1, 4, 0, 2} // the dim, far ones first
	for i in order {
		h := &w.heads[i]
		at := spot(n, h^, wide, small)
		sur_put(.Stem, 1, {0 = {at.x, at.y, at.z / 80 * 1.1, h.a * -60}, 1 = {b.x + b.w * 0.5 + (at.x - b.x - b.w * 0.5) * 0.86, max(b.y + 330, n.sheet.y + n.sheet.h + 40), 0, 0}}, verts = 42)
		gone := 0
		for side in 0 ..< 2 {
			first := len(g_sur.inst)
			for s in h.seeds {
				if s.on <= 0 {
					gone += side
					continue
				}
				p, d, L := seed_at(h^, s, at, t)
				if (d.z >= 0) != (side == 1) do continue
				e := 1 - abs(d.z)
				put_seed(p, d, L, h.lum * (side == 1 ? 0.34 + 0.62 * e : 0.20 + 0.45 * e), 0.80)
			}
			if c := (len(g_sur.inst) - first) / 8; c > 0 do sur_put(.Seed, 1, verts = 42, strip = false, first = first, count = c)
			if side == 0 do sur_put(.Core, 1, {0 = {at.x, at.y, at.z * 0.115, 0.4 + f32(gone) / SUR_SEEDS}})
		}
	}
	sur_card(.Card, false)
	if !g_sur.noted {
		// nothing is written yet
	} else if a >= n.tm.done || len(w.pieces) == 0 do sur_card(.Card, true, off(n, a >= n.tm.done ? n.to : way(n, sur_smooth(sur_part(a, 0, n.tm.hit)), 20)))
	else {
		come := sur_smooth(sur_part(a, 0.80, 1.45))
		if come > 0 do sur_card(.Plate, true, {0, (1 - sur_smooth(sur_part(a, 0.75, 1.4))) * 6, 0}, k2 = {come, 0, 0, 0})
		first := len(g_sur.inst)
		for c, i in w.pieces {
			x, y, r, u, _ := piece_at(n, c, i, lines)
			append(&g_sur.inst, n.m.x + c.x, n.m.y + c.y, c.w, c.h, x, y, r, 1 + 0.10 * math.sin(math.PI * u))
		}
		sur_put(.Word, 1, first = first, count = len(w.pieces))
	}
	first := len(g_sur.inst)
	for s in w.fluff do put_seed(s.p, s.d, s.L, sur_smooth(s.left / 0.5) * (0.55 + 0.4 * s.lum), 0.92)
	if c := (len(g_sur.inst) - first) / 8; c > 0 do sur_put(.Seed, 1, verts = 42, strip = false, first = first, count = c)
}

// ── Leaves ───────────────────────────────────────────────────────────────────
// Leaves heap up round the box. A whirlwind stands up on it, lifts the words out and carries them round to
// the chat; there it runs out of breath, and every leaf flutters back.

@(private = "file")
euler_quat :: proc(r: [3]f32) -> [4]f32 {
	a, b, c := math.cos(r.x * 0.5), math.cos(r.y * 0.5), math.cos(r.z * 0.5)
	d, e, f := math.sin(r.x * 0.5), math.sin(r.y * 0.5), math.sin(r.z * 0.5)
	return {d * b * c + a * e * f, a * e * c - d * b * f, a * b * f + d * e * c, a * b * c - d * e * f}
}

// The heap reaches from the composer to the foot of the sheet, wherever the composer is.
@(private = "file")
leaf_y :: proc(n: Now, l: Sur_Leaf) -> f32 { return sur_lerp(n.b.y + 14 - l.mound, n.sheet.y + n.sheet.h + 30, math.pow(l.depth, 1.35)) + l.stray }

@(private = "file")
sur_leaves :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	FALL := [7][3]f32{{0.56, 0.075, 0.035}, {0.74, 0.17, 0.045}, {0.86, 0.33, 0.05}, {0.84, 0.50, 0.10}, {0.62, 0.33, 0.10}, {0.34, 0.17, 0.08}, {0.66, 0.11, 0.04}}
	KINDS := [6]f32{0, 0, 1, 1, 2, 3}
	if !w.done1 {
		w.done1 = true
		reserve(&w.leaves, SUR_LEAVES)
		for i in 0 ..< SUR_LEAVES {
			d := (f32(i) + sur_rand()) / SUR_LEAVES
			l: Sur_Leaf
			l.stray = rnd(-5, 5)
			x := n.sheet.x + rnd(-0.03, 1.03) * n.sheet.w
			k := abs(x - b.x - b.w * 0.5)
			mound := 24 * math.exp(-math.pow(k / (b.w * 0.62), 2)) + 14 * noise(x * 0.013, 3)
			l.depth, l.mound = d, mound
			l.h = {x, leaf_y(n, l), 0}
			l.size = sur_lerp(14, 27, math.pow(d, 0.8)) * rnd(0.75, 1.25)
			mid := math.exp(-math.pow(k / (n.sheet.w * 0.46), 2))
			under := sur_smooth((b.w * 0.5 + 12 - k) / 30) * sur_smooth((b.y + b.h + 62 - l.h.y) / 34)
			l.lum = sur_lerp(0.25 + 0.75 * mid, 1, g_sur.frame.common.day) * (1 - 0.40 * sur_smooth((d - 0.45) / 0.55)) * (1 - under * sur_lerp(0.66, 0.40, g_sur.frame.common.day)) * sur_lerp(0.72, 1, sur_smooth(d / 0.12))
			l.c = FALL[min(int(sur_rand() * 7), 6)] * rnd(0.55, 1.12)
			l.kind = KINDS[min(int(sur_rand() * 6), 5)]
			l.curl, l.ph = rnd(-0.75, 0.75), rnd(0, TAU32)
			l.hr = {rnd(0.25, 1.1), rnd(-0.45, 0.45), rnd(0, TAU32)}
			l.quat = euler_quat(l.hr)
			append(&w.leaves, l)
		}
	}
	if g_sur.on && sur_far() > 0 && !w.done2 do for &l in w.leaves do l.h.y = leaf_y(n, l)
	sink := (1 - n.grow) * (n.sheet.y + n.sheet.h - b.y + 70) // they come up from below, and go again
	u := sur_part(a, 0.22, n.tm.hit)
	at := way(n, sur_lerp(sur_both(u), sur_smooth(u), 0.65), 26)
	at.x += math.sin(u * TAU32 * 1.1) * 20 * (1 - u)
	if a >= 0 && !w.done2 {
		w.done2 = true
		w.vturn += 0.3
		taken := 0
		for &l, i in w.leaves {
			if taken >= 250 do break
			if i % 5 < 2 || abs(l.h.x - n.from.x) > n.m.w * 0.5 + 230 || l.h.y > b.y + b.h + 110 || sur_rand() < 0.2 do continue
			taken += 1
			l.mode = .Whirl
			l.p, l.s0, l.r = l.h, l.h, l.hr
			l.wait = 0.02 + 0.45 * min(math.hypot(l.h.x - n.from.x, l.h.y - b.y) / (n.m.w * 0.5 + 210), 1) + rnd(0, 0.08)
			l.ang, l.rho = rnd(0, TAU32), rnd(0.72, 1.12)
			l.tall = taken % 5 < 3 ? rnd(-0.21, 0.21) : math.pow(rnd(0.2, 1), 1.2)
			l.end = n.tm.hit - 0.12 + rnd(0, 0.42)
			l.w = {rnd(3, 9) * (sur_rand() < 0.5 ? -1 : 1), rnd(3, 9) * (sur_rand() < 0.5 ? -1 : 1), rnd(-4, 4)}
		}
	}
	for &l in w.leaves {
		if l.mode == .Lie do continue
		l.r += l.w * dt
		if l.mode == .Whirl {
			if a > l.end {
				l.mode, l.t = .Fall, 0
				l.v = {clamp(l.v.x * 0.42, -320, 320), clamp(l.v.y * 0.42, -200, 60), rnd(10, 60)}
				l.w = {rnd(-7, 7), rnd(-7, 7), rnd(-5, 5)}
				continue
			}
			la := a - l.wait
			if la < 0 {
				l.r = l.hr
				continue
			}
			k, s := sur_smooth(la / 0.34), max(l.tall, 0)
			R := (n.m.w * 0.46 + 70) * l.rho * (1 - 0.72 * s) * (0.75 + 0.25 * k)
			l.ang += (6.2 + 5 * s) * (1 - 0.45 * sur_smooth(sur_part(a, 1.1, 1.6))) * dt
			z := math.sin(l.ang) * min(R, 190)
			base := min(b.y + 4, at.y + 260)
			cy := sur_lerp(at.y, base, s) + (l.tall < 0.22 ? sign_of(l.tall) * (n.m.h * 0.5 + 6 + 14 * max(z / 190, 0)) + l.tall * 160 : 0)
			X := sur_lerp(at.x, n.from.x * 0.35 + at.x * 0.65, s) + math.cos(l.ang) * R
			Y := cy + math.sin(l.ang * 0.5 + l.ph) * 6
			was := l.p
			l.p = {sur_lerp(l.s0.x, X, k), sur_lerp(l.s0.y, Y, k) - math.sin(math.PI * min(k, 1)) * 12, z * k}
			l.v = (l.p - was) / max(dt, 0.001)
		} else if l.mode == .Fall {
			l.t += dt
			left := max(l.h.y - l.p.y, 0)
			down := clamp((b.y - n.to.y) / 1.0, 200, 460)
			eta := max(left / down, 0.18)
			sway := math.sin(t * 3.1 + l.ph) * 90 * min(left / 90, 1)
			l.v.y += (down - l.v.y) * 2.4 * dt
			l.v.x += (((l.h.x - l.p.x) / eta) * sur_smooth(l.t / 0.5) + sway - l.v.x) * min(3.4 * dt * (1 + 3 / (1 + left * 0.08)), 1)
			l.p.z = sur_damp(l.p.z, 6 + left * 0.2, 0.4, dt)
			l.p.x += l.v.x * dt
			l.p.y += l.v.y * dt
			if l.p.y >= l.h.y && l.v.y > 0 {
				l.mode, l.t = .Land, 0
				l.s0 = {l.p.x, l.h.y, 0}
				for i in 0 ..< 3 do l.r0[i] = l.hr[i] + math.mod(math.mod(l.r[i] - l.hr[i] + math.PI, TAU32) + TAU32, TAU32) - math.PI
				l.w = {}
			}
		}
		if l.mode == .Land {
			l.t += dt
			k := sur_smooth(l.t / 0.34)
			l.p = {sur_lerp(l.s0.x, l.h.x, k), sur_lerp(l.s0.y, l.h.y, k), sur_damp(l.p.z, 0, 0.1, dt)}
			l.r = l.r0 + (l.hr - l.r0) * k
			if l.t > 0.34 do l.mode = .Lie
		}
	}
	if a > 0 && a < 1.2 && sur_rand() < dt * 60 do bit(&w.bits, {x = at.x + rnd(-0.5, 0.5) * n.m.w, y = at.y + 30, vx = rnd(-30, 30), vy = -rnd(10, 90), r = rnd(0.8, 1.9), life = rnd(0.6, 1.4)})
	keep := 0
	for &p in w.bits {
		p.a += dt
		p.x += p.vx * dt
		p.y += p.vy * dt
		if p.a < p.life {
			w.bits[keep] = p
			keep += 1
		}
	}
	resize(&w.bits, keep)
	spring(&w.turn, &w.vturn, 90, 8, dt)

	// Lying, then the ones behind the message, the composer, the message, and those in front, but not of the words
	put :: proc(l: Sur_Leaf, sink: f32, a: f32) {
		still := l.mode == .Lie || l.mode == .Whirl && a < l.wait
		up: f32 = still ? 0 : l.mode == .Land ? 1 - sur_smooth(l.t / 0.34) : 1
		p, q := still ? l.h : l.p, still ? l.quat : euler_quat(l.r)
		lum := sur_lerp(l.lum, max(l.lum, 0.95), up)
		size := l.mode == .Whirl ? sur_lerp(l.size, 16, up) : l.size * (1 + 0.35 * home_part()) // on the home as many of them cover more than half the sheet
		append(&g_sur.inst, p.x, p.y + sink, still ? 0 : p.z, size, q[0], q[1], q[2], q[3], l.c.x * lum, l.c.y * lum, l.c.z * lum, l.kind, l.curl, still || l.mode == .Land ? 0.62 : 0, 0, 0)
	}
	clear_of :: proc(l: Sur_Leaf, x, y, w, h: f32) -> bool { return abs(l.p.x - x) > w * 0.5 + 14 || abs(l.p.y - y) > h * 0.5 + 13 }
	leaves :: proc(first: int) { if c := (len(g_sur.inst) - first) / 16; c > 0 do sur_put(.Leaf, 1, verts = 102, strip = false, first = first, count = c) }
	front :: proc(l: Sur_Leaf, n: Now, at: [2]f32) -> bool {
		return l.mode == .Whirl && n.age >= l.wait && l.p.z > 0 && clear_of(l, at.x, at.y, n.m.w, n.m.h) && clear_of(l, n.b.x + n.b.w * 0.5, n.b.y + n.b.h * 0.5 + 16, n.b.w, n.b.h + 32)
	}
	for pass in 0 ..< 2 {
		first := len(g_sur.inst)
		for l in w.leaves {
			lies := l.mode == .Lie || l.mode == .Land || l.mode == .Whirl && a < l.wait
			if lies == (pass == 0) && !front(l, n, at) do put(l, sink, a)
		}
		leaves(first)
	}
	sur_card(.Card, false, {}, {0, 0, w.turn * 0.25 * n.grow}, k2 = {1, -1e6, n.grow * (1 - home_part()), 0})
	k := sur_smooth(sur_part(a, 0.12, 0.5)) * (1 - sur_smooth(sur_part(a, n.tm.hit - 0.35, n.tm.hit + 0.25)))
	sur_card(k > 0 ? .Leaf_Note : .Card, true, off(n, at, 30 * k), {0.22 * k * math.sin(a * 5.1), 0.62 * k * math.sin(a * 4.3), 0.13 * k * math.sin(a * 5.7 + 0.8)})
	first := len(g_sur.inst)
	for l in w.leaves do if front(l, n, at) do put(l, sink, a)
	leaves(first)
	first = len(g_sur.inst)
	for p in w.bits do if p.y < b.y - 2 && !over_note(n, p.x, p.y) do sur_spot(p.x, p.y, 12, p.r * 1.4, {0.95, 0.66, 0.36, 0.55 * sur_smooth(p.a / 0.1) * sur_smooth((p.life - p.a) / 0.5)})
	sur_spots_end(first, 0.3)
}

// ── Lantern ──────────────────────────────────────────────────────────────────
// A flame is lit behind the box. It goes into the words: their sheet fills out into a lantern and climbs to
// the chat among others. There it burns down, and its last sparks fall back to the box.

@(private = "file")
sur_lantern :: proc(dt: f32) {
	n, w := now(), &g_sur.w
	b, a, t := n.b, n.age, n.clock
	FLY, FALLING :: u8(0), u8(1)
	if !w.done1 {
		w.done1 = true
		w.fx = n.from.x
		for i in 0 ..< 70 {
			z := math.pow(f32(i) / 70, 2.1)
			append(&w.lamps, Sur_Lamp{x = n.sheet.x + rnd(-0.04, 1.04) * n.sheet.w, y = n.sheet.y + rnd(0.05, 1.25) * n.sheet.h, z = z, s = sur_lerp(2.6, 17, z), v = sur_lerp(14, 46, z), l = rnd(0.42, 0.86) * sur_lerp(0.75, 1, z), ph = rnd(0, TAU32), f = rnd(0, TAU32), b = z > 0.72 ? 0.10 : z < 0.1 ? 0.12 : 0.02})
		}
	}
	gone := a > 0.05 && !w.done3 // the flame is with the words
	w.heat = sur_damp(w.heat, gone ? 0.02 : 0.72, gone ? 0.13 : 0.18, dt)
	w.flick *= math.exp(-dt * 3.2)
	if a >= 0 && !w.done2 {
		w.done2 = true
		for i in 0 ..< 6 do append(&w.lamps, Sur_Lamp{x = b.x + b.w * (f32(i) + rnd(0.2, 0.8)) / 6, y = b.y + 12, z = -(0.25 + f32(i) * 0.07 + rnd(0, 0.1)), s = rnd(9, 14), v = rnd(60, 90), l = 0.95, ph = rnd(0, TAU32), f = rnd(0, TAU32), b = 0.02})
	}
	u := sur_part(a, 0.24, n.tm.hit)
	at := way(n, sur_lerp(sur_smooth(u), sur_both(u), 0.45), 18)
	fill, down := sur_smooth(sur_part(a, 0.12, 0.62)), sur_smooth(sur_part(a, 1.62, 2.4))
	sway := math.sin(math.PI * min(u * 1.02, 1))
	at += {math.sin(a * 3.1) * 11 * sway, -6 * math.sin(math.PI * sur_part(a, n.tm.hit - 0.1, n.tm.hit + 0.6))}
	turn := 0.075 * math.sin(a * 3.9 + 0.4) * min(fill, 1 - down) * (0.35 + 0.65 * sway)
	flame := sur_smooth(sur_part(a, 0.04, 0.34)) * (1 - down)
	full := fill * (1 - sur_smooth(sur_part(a, 1.75, 2.42)))
	if a > 0.3 && a < 1.5 && sur_rand() < dt * 34 do bit(&w.bits, {x = at.x + rnd(-0.3, 0.3) * n.m.w, y = at.y + n.m.h * 0.5 + 36, vx = rnd(-20, 20), vy = rnd(10, 60), r = rnd(0.8, 1.6), life = rnd(0.6, 1.2), ph = rnd(0, TAU32), kind = FLY})
	if a > 1.72 && w.before.x == 0 { // its last sparks
		w.before.x = 1
		for _ in 0 ..< 26 do bit(&w.bits, {x = n.to.x + rnd(-0.36, 0.36) * n.m.w, y = n.m.y + n.m.h + rnd(4, 26), vx = rnd(-16, 16), vy = rnd(30, 90), r = rnd(1, 2.1), a = -rnd(0, 0.18), life = 1.4, ph = rnd(0, TAU32), kind = FALLING})
	}
	keep := 0
	for &s in w.bits {
		s.a += dt
		if s.a >= 0 {
			if s.kind == FALLING {
				s.vy += max(420, (b.y - n.to.y) * 3.7) * dt // down in three quarters of a second
				if s.y > b.y && s.y < b.y + b.h && s.x > b.x && s.x < b.x + b.w {
					w.flick = min(w.flick + 0.07, 0.8)
					if !w.done3 {
						w.done3 = true
						w.fx = s.x
						w.vy += 26
					}
					continue
				}
			} else {
				s.vx += math.sin(t * 5 + s.ph) * 60 * dt
				s.vy = s.vy * math.exp(-dt * 1.2) - 16 * dt
			}
			s.x += s.vx * dt
			s.y += s.vy * dt
		}
		if s.a < s.life {
			w.bits[keep] = s
			keep += 1
		}
	}
	resize(&w.bits, keep)
	spring(&w.y, &w.vy, 46, 7, dt)

	first := len(g_sur.inst)
	for &l in w.lamps {
		show := f32(1)
		if l.z < 0 { // not let go yet
			l.z += dt
			if l.z < 0 do continue
			l.z = 0.5
			l.f += 100 // from the box
		}
		if l.f >= 90 {
			l.ph += dt * 0.9
			l.b = min(l.b + dt * 0.02, 0.1)
			show = sur_smooth((l.b - 0.02) / 0.006)
		}
		l.y -= l.v * dt
		if g_sur.stay && l.f < 90 && l.y < n.sheet.y - 30 do l.y += n.sheet.h * 1.1 + 30 // the sky stays as full for as long as the home is there
		x := l.x + math.sin(t * 0.6 + l.ph) * 10 * (0.3 + l.z)
		hush := 1 - 0.82 * sur_smooth((b.w * 0.5 + 20 - abs(x - b.x - b.w * 0.5)) / 40) * sur_smooth((34 - abs(l.y - b.y - b.h - 14)) / 24)
		beat := 0.93 + 0.07 * math.sin(t * 7 + l.ph * 5) * math.sin(t * 3.1 + l.ph)
		if l.y < b.y - 150 do hush = 1 - 0.75 * sur_smooth((b.w * 0.5 + 24 - abs(x - b.x - b.w * 0.5)) / 60) * sur_smooth((b.y - 150 - l.y) / 60) // nor over the chat's words
		if home := home_part(); home > 0 { // nor behind the home's title
			q := g_sur.title
			hush *= 1 - 0.9 * home * sur_smooth((q.w * 0.5 + 40 - abs(x - q.x - q.w * 0.5)) / 30) * sur_smooth((q.h * 0.5 + 56 - abs(l.y - q.y - q.h * 0.5 + 12)) / 30)
		}
		append(&g_sur.inst, x, l.y, l.s * (0.5 + 0.5 * show), l.l * hush * beat * show, l.b, 0.09 * math.sin(t * 0.7 + l.ph), l.f, 0)
	}
	if c := (len(g_sur.inst) - first) / 8; c > 0 do sur_put(.Lamp, 0, first = first, count = c)
	fire := (w.heat * (0.95 + 0.05 * math.sin(t * 9) * math.sin(t * 4.3)) + w.flick * 0.34 * min(w.heat * 3, 1)) * n.grow
	k2 := [4]f32{w.fx, fire, sur_lerp(b.w * 0.30, 120, clamp(w.flick, 0, 1)), 0}
	sur_put(.Lamp_Halo, 1, {2 = k2})
	sur_card(.Lamp_Box, false, {0, w.y * n.grow, 0}, k2 = k2)
	if a <= 0 || a >= n.tm.done do sur_card(.Card, true, off(n, a <= 0 ? n.from : n.to))
	else do sur_put(.Lamp_Note, 1, {0 = {at.x, at.y, turn, 0}, 2 = {flame, full, 0.95 + 0.05 * math.sin(t * 11) * math.sin(t * 5.3), 0}})
	first = len(g_sur.inst)
	for s in w.bits do if s.a > 0 && !over_note(n, s.x, s.y) {
		al := sur_smooth(s.a / 0.08) * (s.kind == FALLING ? 1 : sur_smooth((s.life - s.a) / 0.5))
		sur_spot(s.x, s.y, 14, s.r * 2.2, rgb({1, 0.62, 0.26}, {0.96, 0.52, 0.16}, al))
		sur_spot(s.x, s.y, 14, s.r * 7, rgb({1, 0.42, 0.12}, {1, 0.60, 0.26}, al * 0.16))
	}
	sur_spots_end(first, 0.1)
}
