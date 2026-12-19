package diri

import "core:math"
import "core:sync"
import "core:testing"

// ── Looping quads run by Core Animation ──────────────────────────────────────
// The logo that breathes until a reply starts, "•••" while a tagged agent types, the sweep along a
// terminal whose program reports progress: one or a few quads that repeat a short motion. Drawn by
// frames they kept the whole window redrawing, at 20 fps to keep that affordable. Like the working
// mark (ca_marks.odin) they are handed to the window server, which runs them at the display's full
// rate while the app draws nothing. Where that isn't possible (something covers it, or the frame
// moves anyway) the frame applies the same motion, on the same clock.

CA_SPRITES_MAX :: 48
CA_SPRITE_STEPS :: 40

Ca_Motion :: struct {
	opacity, dx, dy: f32,
	angle:           f32, // radians, around its middle
}
Ca_Curve :: proc(u, arg: f32) -> Ca_Motion // u = 0..1 through the cycle

@(private = "file")
Ca_Sprite :: struct {
	q:               i32,
	dl:              uintptr,
	key:             u64,
	period, arg:     f32,
	curve:           Ca_Curve,
	travel:          Rect,
	opacity, dx, dy: [CA_SPRITE_STEPS + 1]f32,
	angle:           [CA_SPRITE_STEPS + 1]f32,
}

Ca_Sprite_Out :: struct { // DiriSprite in platform.h
	x, y, w, h:       f32,
	tx, ty, tw, th:   f32,
	r, g, b, a:       f32,
	radius:           f32,
	u0, v0, u1, v1:   f32,
	clip, fade:       [4]f32,
	key:              u64,
	opacity, dx, dy:  ^f32,
	angle:            ^f32,
	steps, glyph:     i32,
	period:           f32,
}

@(private = "file")
g_ca_sprites: [CA_SPRITES_MAX]Ca_Sprite
g_ca_sprite_count: int
g_ca_sprites_hosted_last: int // tests

// The quad drawn last (at rest, full strength) repeats `curve` every `period` seconds.
// `key` names it across frames; `q0` is the draw list's count before it was drawn.
ca_sprite_record :: proc(dl: ^Draw_List, q0: i32, key: u64, period: f32, curve: Ca_Curve, arg: f32 = 0) {
	if dl.count <= q0 || g_marks_still do return // clipped away, or Reduce Motion
	q := &dl.quads[dl.count - 1]
	if g_ca_sprite_count >= CA_SPRITES_MAX {
		ca_sprite_apply(q, period, curve, arg)
		g_ca_marks_unhosted += 1
		return
	}
	s := &g_ca_sprites[g_ca_sprite_count]
	g_ca_sprite_count += 1
	s.q, s.dl, s.key, s.period, s.curve, s.arg = dl.count - 1, uintptr(dl), key, period, curve, arg
	x0, y0, x1, y1, turns: f32
	for i in 0 ..= CA_SPRITE_STEPS {
		m := curve(f32(i) / CA_SPRITE_STEPS, arg)
		s.opacity[i], s.dx[i], s.dy[i], s.angle[i] = m.opacity, m.dx, m.dy, m.angle
		if m.angle != 0 do turns = 0.21 // a square turned an eighth reaches this much further
		x0, y0, x1, y1 = min(x0, m.dx), min(y0, m.dy), max(x1, m.dx), max(y1, m.dy)
	}
	s.travel = Rect{q.x + x0 - turns * q.w, q.y + y0 - turns * q.h, q.w * (1 + 2 * turns) + x1 - x0, q.h * (1 + 2 * turns) + y1 - y0}
}

@(private = "file")
ca_sprite_apply :: proc(q: ^Quad, period: f32, curve: Ca_Curve, arg: f32) {
	now := g_loader_clock > 0 ? g_loader_clock : g_app.elapsed_sec
	m := curve(f32(math.mod(now, f64(period)) / f64(period)), arg)
	q.a *= m.opacity
	q.x += m.dx
	q.y += m.dy
	if m.angle != 0 && q.kind == 1 do q.kind, q.corner_radius = 1.25, m.angle // shader.metal
}

// ca_marks_moved for sprites: follow the quad onto the tile, scaled, or stay as drawn if it went.
ca_sprites_moved :: proc(dl: ^Draw_List, q0: i32, new_of: []i32, from, to: Rect, s: f32) {
	for &sp in g_ca_sprites[:g_ca_sprite_count] {
		if sp.dl != uintptr(dl) || sp.q < q0 do continue
		k := new_of[sp.q - q0]
		if k < 0 {
			sp.dl = 0
			continue
		}
		sp.q = k
		sp.travel = Rect{to.x + (sp.travel.x - from.x) * s, to.y + (sp.travel.y - from.y) * s, sp.travel.w * s, sp.travel.h * s}
		for i in 0 ..= CA_SPRITE_STEPS {
			sp.dx[i] *= s
			sp.dy[i] *= s
		}
	}
}

// From ca_marks_finish, once everything is drawn.
ca_sprites_finish :: proc(main: ^Draw_List, can_host: bool) {
	out: [CA_SPRITES_MAX]Ca_Sprite_Out
	n := 0
	for &s in g_ca_sprites[:g_ca_sprite_count] {
		if main == nil || s.dl != uintptr(main) do continue
		q := &main.quads[s.q]
		seen := s.travel
		if q.clip_w > 0 && q.clip_h > 0 do seen = rect_intersect(seen, Rect{q.clip_x, q.clip_y, q.clip_w, q.clip_h})
		col := Color{q.r, q.g, q.b, q.a}
		if !can_host || (q.kind != 0 && q.kind != 1) || !ca_uncovered(main, seen, s.q + 1, &col) {
			ca_sprite_apply(q, s.period, s.curve, s.arg)
			g_ca_marks_unhosted += 1
			continue
		}
		out[n] = Ca_Sprite_Out {
			x = q.x, y = q.y, w = q.w, h = q.h, tx = s.travel.x, ty = s.travel.y, tw = s.travel.w, th = s.travel.h,
			r = col[0], g = col[1], b = col[2], a = q.a, radius = q.corner_radius, u0 = q.u0, v0 = q.v0, u1 = q.u1, v1 = q.v1,
			clip = quad_clip(q), fade = quad_fade(q), key = s.key, opacity = &s.opacity[0], dx = &s.dx[0], dy = &s.dy[0], angle = &s.angle[0],
			steps = CA_SPRITE_STEPS, glyph = q.kind == 1 ? 1 : 0, period = s.period,
		}
		n += 1
		q.a = 0
	}
	g_ca_sprites_hosted_last = n
	if !g_ca_marks_force || g_ca_marks_test_view do diri_os_sprites_set(raw_data(out[:]), i32(n))
}

// ── The motions ──────────────────────────────────────────────────────────────

LOGO_BREATH_S :: f32(1.96)
ca_curve_breathe :: proc(u, _: f32) -> Ca_Motion {
	return {opacity = 0.42 + 0.58 * (0.5 + 0.5 * math.sin(u * math.TAU))}
}

// The logo of an agent at work: once a second it turns one notch, after which it looks the same, so the
// loop has no seam (turn_pages.odin). arg = the notch in radians.
LOGO_TURN_S :: f32(1)
ca_curve_turn :: proc(u, arg: f32) -> Ca_Motion {
	t := min(1, u * LOGO_TURN_S / 0.34)
	k := t - 1
	return {opacity = 1, angle = arg * k * k * (2.1 * k + 1.1)} // from one notch behind, a little past it, and to rest
}

TYPING_DOT_S :: f32(1.31)
// arg = the dot's index, plus 10 x its bounce in points.
ca_curve_typing :: proc(u, arg: f32) -> Ca_Motion {
	bounce := math.floor(arg / 10)
	wave := math.sin(u * math.TAU - (arg - bounce * 10) * 0.85)
	return {opacity = 0.35 + 0.61 * (0.5 + 0.5 * wave), dy = -max(0, wave) * bounce}
}

TERM_SWEEP_S :: f32(1.33)
// arg = the terminal's width. The bar rests at its left edge and is 28% of it wide.
ca_curve_sweep :: proc(u, arg: f32) -> Ca_Motion {
	return {opacity = 1, dx = arg * (1.28 * u - 0.28)}
}

@(test)
test_ca_sprites_host_or_draw :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_ca_marks_force = true
	defer g_ca_marks_force = false
	// Moving marks, also on a Mac with Reduce Motion on (CI's are).
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	quads: [16]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = 16}
	dot :: proc(dl: ^Draw_List) {
		q0 := dl.count
		draw_rect(dl, Rect{100, 100, 6, 6}, Color{1, 1, 1, 0.5}, 3)
		ca_sprite_record(dl, q0, 7, TYPING_DOT_S, ca_curve_typing, 30)
	}
	ca_marks_frame_begin()
	dot(&dl)
	testing.expect(t, !ca_marks_finish(&dl), "alone: no frames needed")
	testing.expect_value(t, g_ca_sprites_hosted_last, 1)
	testing.expect_value(t, quads[0].a, f32(0))

	// A menu over it, or a frame that moves anyway: drawn, mid-motion.
	for covered in ([]bool{true, false}) {
		dl.count = 0
		ca_marks_frame_begin()
		dot(&dl)
		if covered do draw_rect(&dl, Rect{90, 90, 40, 40}, Color{0, 0, 0, 1})
		testing.expect(t, ca_marks_finish(&dl, moving = !covered), "needs frames")
		testing.expect_value(t, g_ca_sprites_hosted_last, 0)
		testing.expect(t, quads[0].a > 0.1 && quads[0].a <= 0.5 && quads[0].y <= 100 && quads[0].y >= 97, "drawn where the motion has it")
	}
	// Dimmed behind a dialog: still hosted, in the dimmed colour.
	dl.count = 0
	ca_marks_frame_begin()
	dot(&dl)
	draw_rect(&dl, Rect{0, 0, 800, 600}, Color{0, 0, 0, 0.5})
	testing.expect(t, !ca_marks_finish(&dl), "dimmed: no frames needed")
	col := Color{1, 1, 1, 0.5}
	testing.expect(t, ca_uncovered(&dl, Rect{97, 97, 12, 12}, 1, &col) && abs(col[0] - 0.5) < 0.001 && col[3] == 0.5, "dimmed colour")
	// Every loop meets its own start.
	testing.expect(t, abs(ca_curve_turn(0, 1).angle + 1) < 0.001 && ca_curve_turn(1, 1).angle == 0, "one notch")
	for c in ([]Ca_Curve{ca_curve_breathe, ca_curve_typing}) {
		a, b := c(0, 31), c(1, 31)
		testing.expect(t, abs(a.opacity - b.opacity) < 0.001 && abs(a.dy - b.dy) < 0.01, "no jump")
	}
}
