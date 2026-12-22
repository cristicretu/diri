package diri

import "core:math"

// ── Christmas ────────────────────────────────────────────────────────────────
// From 20 to 26 December, by the computer's own calendar, the window freezes over while the
// screensaver is on, and every other lap the ribbon ends in a Christmas tree instead of the d.
// The ribbon is warm: it melts the tree into the ice, with lights along it. When it leaves, the tree
// stays clear in the ice until that freezes shut, and then the window thaws from the middle out.
//
// The ice is grown, not drawn: a model of a freezing liquid (R. Kobayashi, 1993), a few steps a
// frame on the GPU (ribbon_fx.metal, fx_freeze). macOS only, like the moments; elsewhere it's the
// tree and its lights.

SX_THAW :: f32(3) // seconds
SX_LEFT :: f32(2) // the tree stands in the ice this long after the ribbon has gone
SX_BULB_GAP :: 15 // samples of the course between lights

// Whether the screensaver keeps Christmas at a moment, `offset` seconds east of UTC.
sx_season :: proc(unix, offset: i64) -> bool {
	_, m, d := sched_civil_from_days(sched_floor_div(unix + offset, 86400))
	return m == 12 && d >= 20 && d <= 26
}

Sx_Ice :: struct {
	on:   bool,
	t:    f32, // since it began to freeze
	left: f32, // since the ribbon left the tree
	salt: f32, // how it grows this time
}

// The lap whose tree is being flown to, drawn or left behind.
@(private = "file")
sx_lap :: proc(s: ^Sr_State) -> (lap: Sr_Lap, ok: bool) {
	for l in s.laps do if l.tree && l.end > l.start && s.head >= f32(l.start) && s.tail < f32(l.end) do return l, true
	return
}

// No moment may begin that would still be on when the window freezes.
sx_busy :: proc(s: ^Sr_State, ice: ^Sx_Ice) -> bool {
	if ice.on do return true
	l, ok := sx_lap(s)
	return ok && s.head > l.rise - (SM_SEC + 1) * SR_SPEED * 1.2 / SR_DS
}

sx_step :: proc(ice: ^Sx_Ice, s: ^Sr_State, w, h, dt: f32) -> (f: Ribbon_Fx, on: bool) {
	l, ok := sx_lap(s)
	if !ice.on {
		if !ok || s.head < l.rise || s.head > f32(l.end) do return
		ice^ = {on = true, salt = f32(l.art * 7 % 211 + int(s.seed % 97))}
	}
	ice.t += dt
	if !ok || s.tail > f32(l.art) + 460 do ice.left += dt // its end is out past the trunk
	if ice.left >= SX_LEFT + SX_THAW {
		ice^ = {}
		return
	}
	thaw := clamp((ice.left - SX_LEFT) / SX_THAW, 0, 1)
	return Ribbon_Fx{kind = .Ice, amt = 1 - wl_smooth((thaw - 0.7) / 0.3), front_out = thaw, t = ice.t, x = ice.salt, size = {w, h}}, true
}

// Light number i of the tree: where on the course, on which strand, and how bright. They come on one
// after another behind the ribbon's front.
sx_bulb :: proc(s: ^Sr_State, l: ^Sr_Lap, i: int, t: f32) -> (u: f32, strand: int, bright: f32, ok: bool) {
	u = f32(l.art + 86 + i * SX_BULB_GAP)
	if u >= f32(l.end) || s.ring[int(u) % SR_RING].p.z > 745 do return
	strand = i % 2 == 0 ? 0 : RIB_N - 1
	bright = wl_smooth((s.head - u - 24) / 16) * wl_smooth((u - s.tail - 4) / 12)
	bright *= 0.8 + 0.2 * math.sin(t * (1.1 + 0.37 * f32(i % 5)) + f32(i) * 2.4)
	return u, strand, bright, true
}
