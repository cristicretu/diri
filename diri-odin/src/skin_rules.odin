package diri

// Rules a skin sets for the whole window rather than for one control: how round a corner may be
// (`radii.max`) and whether the interface keeps to grays and one accent (`one_accent`). They are
// applied where quads enter the draw list, so every screen follows them without code of its own.

import "core:math"
import "core:sync"
import "core:testing"

Skin_Quad_Rules :: struct {
	on:         bool,
	has_cap:    bool,
	radius_cap: f32,
	one_accent: bool,
	accent:     Color,
}

g_skin_rules: Skin_Quad_Rules // for the frame being drawn; the default skin leaves it off

skin_rules_frame_begin :: proc(th: ^Theme) {
	sp := theme_skin(th)
	g_skin_rules = {
		on         = sp.has_radius_cap || sp.one_accent,
		has_cap    = sp.has_radius_cap,
		radius_cap = sp.radius_cap,
		one_accent = sp.one_accent,
		accent     = sp.accent,
	}
}

skin_one_accent :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).one_accent
}

// Content with colors of its own (a terminal's cells, colors the user picks) draws between these.
skin_own_colors_begin :: #force_inline proc(dl: ^Draw_List) -> (was: bool) {
	was = dl.own_colors
	dl.own_colors = true
	return
}

skin_own_colors_end :: #force_inline proc(dl: ^Draw_List, was: bool) {
	dl.own_colors = was
}

// A circle stays one; anything longer than it is wide gets the skin's corner.
skin_cap_radius :: proc(radius, w, h: f32, cap: f32) -> f32 {
	if radius <= cap do return radius
	if abs(w - h) <= 0.75 && radius >= min(w, h) * 0.5 - 0.75 do return radius
	return cap
}

// Grays pass through. Red, the color errors and destructive actions already use, becomes the accent.
// Everything else keeps its lightness and loses its hue. Weights ramp, so a color fading in never jumps.
skin_accent_color :: proc(c, accent: Color) -> Color {
	hi, lo := max(c[0], c[1], c[2]), min(c[0], c[1], c[2])
	chroma := hi - lo
	if chroma <= 0.09 do return c
	ramp :: proc(a, b, v: f32) -> f32 {
		t := clamp((v - a) / (b - a), 0, 1)
		return t * t * (3 - 2 * t)
	}
	hue: f32 // degrees, -60 ..< 300, so red is one stretch around 0
	switch hi {
	case c[0]: hue = 60 * (c[1] - c[2]) / chroma
	case c[1]: hue = 60 * ((c[2] - c[0]) / chroma + 2)
	case:      hue = 60 * ((c[0] - c[1]) / chroma + 4)
	}
	y := c[0] * 0.299 + c[1] * 0.587 + c[2] * 0.114
	red := (1 - ramp(9, 14, abs(hue))) * ramp(0.2, 0.45, chroma / max(hi, 0.001))
	gray := ramp(0.09, 0.16, chroma)
	out := c
	for i in 0 ..< 3 do out[i] = math.lerp(math.lerp(c[i], y, gray), accent[i], red)
	return out
}

skin_rules_apply :: proc(q: ^Quad, own_colors: bool) {
	r := &g_skin_rules
	// Kinds whose corner_radius is a corner (shader.metal); the others keep an angle or a smear in it.
	if r.has_cap && q.corner_radius > r.radius_cap {
		switch q.kind {
		case 0, 2, 3, 4, 11, 12, 13, 14, BREATH_KIND, EDGE_KIND, VOICE_RIM_KIND, COPY_SHEEN_KIND:
			q.corner_radius = skin_cap_radius(q.corner_radius, q.w, q.h, r.radius_cap)
		}
	}
	if !r.one_accent || own_colors do return
	switch q.kind {
	case 0, 3, 12:
		b := skin_accent_color({q.border_r, q.border_g, q.border_b, q.border_a}, r.accent)
		q.border_r, q.border_g, q.border_b = b[0], b[1], b[2]
	case 13:
		q.border_g = 0 // the beam's saturation (goal_beam.odin)
	}
	switch q.kind {
	case 0, 1, 1.25, 2, 10, 11, BREATH_KIND, EDGE_KIND, 22:
		c := skin_accent_color({q.r, q.g, q.b, q.a}, r.accent)
		q.r, q.g, q.b = c[0], c[1], c[2]
	}
}

// Chart series in a one-accent skin: steps of gray far enough apart to tell from their neighbors.
skin_series_gray :: proc(i: int, th: ^Theme) -> Color {
	steps := [6]f32{1.0, 0.46, 0.80, 0.34, 0.64, 0.54}
	k := steps[((i % 6) + 6) % 6]
	bg := surface_color(th, 1)
	out := th.text
	for j in 0 ..< 3 do out[j] = math.lerp(bg[j], th.text[j], k)
	return out
}

// ── Keycaps (`keycaps`) ──────────────────────────────────────────────────────

// A button on a square cell: a round cap when the button is about as wide as it is tall, the bare
// cell when it carries a label. Colors come from the bevel tokens: hi = lit edge, hi_inner = cap,
// lo_inner = cell, lo = the gap around both.
skin_draw_keycap :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, kind: Skin_Button_Kind, hovered, pressed: bool) {
	sp := theme_skin(th)
	lit := kind == .Primary
	face := lit ? th.text : sp.bevel_hi_inner
	edge := lit ? Color{1, 1, 1, 1} : sp.bevel_hi
	if hovered && !pressed do face = mix_rgb(face, edge, 0.35, face[3])
	if pressed do face = mix_rgb(face, sp.bevel_lo, 0.35, face[3])
	round := kind != .Select_Cap && abs(r.w - r.h) <= (kind == .Toolbar_Icon ? f32(8) : f32(2.5))
	rad := min(sp.control_radius, r.h * 0.5)
	if !round {
		draw_rect(dl, r, sp.bevel_lo, rad)
		cell := lit || hovered || pressed ? face : sp.bevel_lo_inner
		draw_rect(dl, rect_inset(r, 1), cell, max(rad - 1, 0))
		return
	}
	draw_rect(dl, r, sp.bevel_lo, rad)
	draw_rect(dl, rect_inset(r, 1), sp.bevel_lo_inner, max(rad - 1, 0))
	skin_draw_cap(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, (min(r.w, r.h) - 2) * 0.82, face, edge, sp.bevel_lo, pressed)
}

// The cap itself, standing in a dark ring: light from above catches its top edge, and its shadow falls below it.
skin_draw_cap :: proc(dl: ^Draw_List, cx, cy, d: f32, face, edge, gap: Color, pressed: bool = false, cell: Color = {}) {
	r := Rect{cx - d * 0.5, cy - d * 0.5, d, d}
	if cell[3] > 0 { // the cell dips around the cap: its far lip catches the light, then it falls into the dark
		lip := rect_inset(r, -d * 0.15)
		draw_rect(dl, Rect{lip.x, lip.y - 0.75, lip.w, lip.h}, mix_rgb(cell, edge, 0.2, 1), lip.w * 0.5)
		draw_rect(dl, lip, cell, lip.w * 0.5)
		draw_shadow(dl, rect_inset(r, -1), d * 0.5 + 1, d * 0.11, d * 0.03, gap)
		draw_shadow(dl, rect_inset(r, -1), d * 0.5 + 1, d * 0.06, d * 0.03, gap)
	}
	draw_rect(dl, rect_inset(r, -1), gap, d * 0.5 + 1)
	if pressed {
		draw_rect(dl, r, face, d * 0.5)
		return
	}
	draw_shadow(dl, r, d * 0.5, 2.5, 2, gap)
	draw_rect(dl, r, edge, d * 0.5)
	r.y += d >= 18 ? 0.75 : 0.5 // the face, a little lower, leaves the lit edge showing at the top
	draw_rect(dl, r, face, d * 0.5)
}

// Icon color on a skinned button that isn't the lit one.
skin_btn_ink :: #force_inline proc(th: ^Theme, on_light: Color) -> Color {
	return th.dark ? th.text : on_light
}

// Send (or Stop) in a keycap skin is a key beside the writing box, not in it: a square cell in the box's
// bottom right corner, as tall as a box of one line, with the box ending at the gap. `send` is where
// other skins have their button; the cap is as big.
skin_send_cell :: proc(box, send: Rect) -> Rect {
	side := 2 * (box.x + box.w - (send.x + send.w * 0.5))
	return Rect{box.x + box.w - side, box.y + box.h - side, side, side}
}

skin_draw_send_key :: proc(dl: ^Draw_List, box, send: Rect, scale: f32, th: ^Theme, hovered: bool) -> bool {
	sp := theme_skin(th)
	if sp.button_style != .Keycap do return false
	GAP :: f32(1.5)
	cell := skin_send_cell(box, send)
	top := cell.y - box.y > 1 ? GAP : 0
	draw_rect(dl, Rect{cell.x - GAP, cell.y - top, cell.w + GAP, cell.h + top}, sp.bevel_lo, 0)
	draw_rect(dl, cell, sp.bevel_lo_inner, min(sp.control_radius, sp.input_radius), th.border, 1)
	if scale <= 0 do return true // its cap is somewhere else
	face := hovered ? mix_rgb(sp.bevel_hi_inner, sp.bevel_hi, 0.3, 1) : sp.bevel_hi_inner
	skin_draw_cap(dl, send.x + send.w * 0.5, send.y + send.h * 0.5, send.w * scale, face, sp.bevel_hi, sp.bevel_lo, cell = sp.bevel_lo_inner)
	return true
}

// The solid triangle of a play key, pointing where the message goes; `turn` is in radians from up. Turned,
// it stretches: with sides this even it would seem to point three ways.
skin_draw_send_mark :: proc(dl: ^Draw_List, c: [2]f32, ink: Color, turn: f32 = 0) {
	way := [2]f32{math.sin(turn), -math.cos(turn)}
	k := clamp(abs(turn) * 2, 0, 1)
	draw_line_piece(dl, c - way * (4.5 + 1.5 * k), c + way * (6 + 3 * k), 12 - 2.5 * k, 0, 0, 0, 0, ink)
}

skin_send_fg :: #force_inline proc(th: ^Theme, ready: bool) -> Color {
	sp := theme_skin(th)
	return ready ? (sp.one_accent ? sp.accent : th.primary_bg) : th.text_muted
}

skin_draw_keycap_switch :: proc(dl: ^Draw_List, r: Rect, on, hov: bool, th: ^Theme) {
	sp := theme_skin(th)
	draw_rect(dl, r, on ? th.active_fill : sp.bevel_lo_inner, min(sp.control_radius, r.h * 0.5), hov ? th.border_strong : th.border, 1)
	d := r.h - 6
	cx := on ? r.x + r.w - 3 - d * 0.5 : r.x + 3 + d * 0.5
	skin_draw_cap(dl, cx, r.y + r.h * 0.5, d, on ? th.text : sp.bevel_hi_inner, on ? Color{1, 1, 1, 1} : sp.bevel_hi, sp.bevel_lo)
}

// The window's close, minimize and zoom buttons as three small caps.
skin_draw_keycap_orb :: proc(dl: ^Draw_List, cx, cy, d: f32, th: ^Theme, active: bool) {
	sp := theme_skin(th)
	skin_draw_cap(dl, cx, cy, d, active ? th.active_fill : sp.bevel_hi_inner, active ? mix_rgb(th.active_fill, Color{1, 1, 1, 1}, 0.3, 1) : sp.bevel_hi, sp.bevel_lo)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
rules_quad :: proc(rules: Skin_Quad_Rules, q: Quad, own := false) -> Quad {
	was := g_skin_rules
	g_skin_rules = rules
	defer g_skin_rules = was
	buf: [1]Quad
	dl := Draw_List{quads = raw_data(buf[:]), cap = 1, own_colors = own}
	draw_push(&dl, q)
	return buf[0]
}

@(test)
test_skin_rules_cap_corners_but_not_circles :: proc(t: ^testing.T) {
	cap := Skin_Quad_Rules{on = true, has_cap = true, radius_cap = 2}
	testing.expect_value(t, rules_quad(cap, Quad{w = 200, h = 40, corner_radius = 18}).corner_radius, 2)
	testing.expect_value(t, rules_quad(cap, Quad{w = 200, h = 40, corner_radius = 20, kind = 2}).corner_radius, 2)
	testing.expect_value(t, rules_quad(cap, Quad{w = 200, h = 40, corner_radius = 1}).corner_radius, 1)
	testing.expect_value(t, rules_quad(cap, Quad{w = 28, h = 28, corner_radius = 14}).corner_radius, 14)
	testing.expect_value(t, rules_quad(cap, Quad{w = 28, h = 28, corner_radius = 7}).corner_radius, 2)
	testing.expect_value(t, rules_quad(cap, Quad{w = 12, h = 12, corner_radius = 3.1, kind = 1.25}).corner_radius, 3.1) // an angle
	cap.radius_cap = 0 // a skin of right angles
	testing.expect_value(t, rules_quad(cap, Quad{w = 200, h = 40, corner_radius = 18}).corner_radius, 0)
	testing.expect_value(t, rules_quad({}, Quad{w = 200, h = 40, corner_radius = 18}).corner_radius, 18)
}

@(test)
test_skin_rules_one_accent :: proc(t: ^testing.T) {
	accent := rgba_hex(0xFC2D11)
	gray :: proc(c: Color) -> bool { return max(c[0], c[1], c[2]) - min(c[0], c[1], c[2]) < 0.01 }
	near :: proc(a, b: Color) -> bool {
		for i in 0 ..< 3 do if abs(a[i] - b[i]) > 0.06 do return false
		return true
	}
	for hex in ([?]u32{0x60A5FA, 0x4ADE80, 0xF59E0B, 0xD97757, 0x22C55E, 0xA78BFA, 0x2DD4BF}) {
		testing.expectf(t, gray(skin_accent_color(rgba_hex(hex), accent)), "%06X keeps a hue", hex)
	}
	for hex in ([?]u32{0xEF4444, 0xF87171, 0xDC2626, 0xFC2D11}) {
		testing.expectf(t, near(skin_accent_color(rgba_hex(hex), accent), accent), "%06X is not the accent", hex)
	}
	for hex in ([?]u32{0x000000, 0xFFFFFF, 0x5A5F66, 0xB4C0C4, 0x222325}) {
		testing.expect_value(t, skin_accent_color(rgba_hex(hex), accent), rgba_hex(hex))
	}
	rules := Skin_Quad_Rules{on = true, one_accent = true, accent = accent}
	green := Quad{w = 8, h = 8, g = 1, a = 0.5}
	testing.expect_value(t, rules_quad(rules, green).r, rules_quad(rules, green).g)
	testing.expect_value(t, rules_quad(rules, green).a, 0.5)
	testing.expect_value(t, rules_quad(rules, green, own = true).g, 1)
	testing.expect_value(t, rules_quad(rules, green, own = true).r, 0)
}

@(test)
test_skin_light_font_measures_text_again :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // fonts are app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer skin_sync_platform(skin_spec(.Default))
	fit :: proc() -> Text_Fit_Key {return text_fit_key("claude-opus-4-6", 12.5, 90, .Regular)}
	sp := skin_spec(.Default)
	sp.ui_font = "Helvetica Neue"
	skin_sync_platform(sp)
	cut := fit()
	skin_sync_platform(sp)
	testing.expect_value(t, fit(), cut) // the same font: nothing is measured again
	sp.ui_font_light = true
	skin_sync_platform(sp)
	testing.expect(t, fit() != cut, "a label keeps the other weight's cut")
}

@(test)
test_skin_flat_deck_needs_flush_panes_and_a_color :: proc(t: ^testing.T) {
	sp := Skin_Spec{chrome_material = .Flat, flush_sheet = true, owns_palette = true, chrome_bg = rgba_hex(0x222325)}
	testing.expect(t, skin_flat_deck(sp), "a flat skin with its own color has a deck")
	for change in 0 ..< 4 {
		other := sp
		switch change {
		case 0: other.flush_sheet = false
		case 1: other.owns_palette = false
		case 2: other.chrome_bg = {}
		case 3: other.chrome_material = .Classic_Bevel // draws its own
		}
		testing.expectf(t, !skin_flat_deck(other), "change %d still has a deck", change)
	}
	testing.expect(t, !skin_flat_deck(skin_spec(.Default)), "Diri's own look has no deck")
}

@(test)
test_skin_send_cell_is_square_and_clear_of_the_draft :: proc(t: ^testing.T) {
	for tier in ([?]Size_Tier{.Compact, .Default}) {
		btn := composer_btn_h(tier)
		for grow in ([?]f32{0, 60}) {
			g := composer_geom(Rect{100, 200, 640, btn + COMPOSER_PAD * 2 + COMPOSER_META_TOTAL + grow}, tier, 60)
			cell := skin_send_cell(g.box, g.send)
			testing.expect_value(t, cell.w, cell.h)
			testing.expect_value(t, cell.h, btn + COMPOSER_PAD * 2) // a box of one line, however tall this one is
			testing.expect_value(t, cell.x + cell.w, g.box.x + g.box.w)
			testing.expect_value(t, cell.y + cell.h, g.box.y + g.box.h)
			testing.expect(t, g.send.x - COMPOSER_KEY_GAP < cell.x - 2, "the draft runs into the key")
		}
	}
}
