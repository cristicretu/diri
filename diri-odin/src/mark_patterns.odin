package diri

import "core:math"
import "core:testing"

// ── The working mark: size, pixel grid and patterns ─────────────────────────
// Nine dots say "an agent is working" in sidebar rows, splits, chat, sub-agent rows, schedules and
// the command palette. All of them draw draw_working_mark, so they share one size (about the row
// icons' height) and the pattern picked in Settings › Appearance. Loaders that mean something else
// (the diff pane refreshing, dictation transcribing) call draw_matrix_loader and keep the wave.
//
// A pattern is a table of brightness keys per dot, built once. Frames interpolate it and Core
// Animation gets the same keys (ca_marks.odin, platform_macos.m mark_build), so a mark handed from
// one to the other never changes shape, and a new pattern needs no platform code.

Mark_Pattern :: enum u8 {
	Wave,
	Ripple,
	Sweep,
	Rain,
	Snake,
	Twinkle,
}

MARK_DOT :: f32(3.0)
MARK_GAP :: f32(1.5)
MARK_DOT_SMALL :: f32(2.0) // the split drag preview, whose text is 9 pt
MARK_GAP_SMALL :: f32(1.0)
MARK_ROUND :: f32(0.36) // corner radius as a share of the dot (platform_macos.m mark_build draws the same)
MARK_FLOOR :: f32(0.18) // brightness of an unlit dot: the grid itself always shows

MARK_STEPS :: 36 // keys per cycle; the last repeats the first

Mark_Keys :: [9][MARK_STEPS + 1]f32

g_mark_pattern: Mark_Pattern // the person's pick; saved with the other settings
g_marks_still: bool // Reduce Motion: marks hold one frame of their pattern
g_marks_still_fixed: bool // tests: g_marks_still stays as the test set it, whatever the Mac's setting

// Seconds per cycle at speed 1.
MARK_PERIOD := [Mark_Pattern]f64 {
	.Wave    = 2.0 * math.PI / 5.2,
	.Ripple  = 1.5,
	.Sweep   = 1.6,
	.Rain    = 1.5,
	.Snake   = 1.6,
	.Twinkle = 2.0,
}

// The moment of the cycle shown under Reduce Motion.
MARK_STILL := [Mark_Pattern]f32 {
	.Wave    = 0.62,
	.Ripple  = 0.33,
	.Sweep   = 0.25,
	.Rain    = 0.00,
	.Snake   = 0.25,
	.Twinkle = 0.25,
}

MARK_ID := [Mark_Pattern]string {
	.Wave    = "wave",
	.Ripple  = "ripple",
	.Sweep   = "sweep",
	.Rain    = "rain",
	.Snake   = "snake",
	.Twinkle = "twinkle",
}

mark_pattern_from_id :: proc(id: string) -> Mark_Pattern {
	for s, p in MARK_ID do if s == id do return p
	return .Wave
}

mark_pattern_name :: proc(p: Mark_Pattern, loc: Locale) -> string {
	switch p {
	case .Wave:    return tr(loc, .Mark_Wave)
	case .Ripple:  return tr(loc, .Mark_Ripple)
	case .Sweep:   return tr(loc, .Mark_Sweep)
	case .Rain:    return tr(loc, .Mark_Rain)
	case .Snake:   return tr(loc, .Mark_Snake)
	case .Twinkle: return tr(loc, .Mark_Twinkle)
	}
	return ""
}

// A dot that lights at `at` (fractions of a cycle): up over `rise`, then down over `fall`.
@(private = "file")
mark_flash :: proc(u, at, rise, fall: f64) -> f64 {
	d := u - at
	d -= math.floor(d)
	if d < fall do return math.smoothstep(0.0, 1.0, 1.0 - d / fall)
	if d > 1.0 - rise do return math.smoothstep(0.0, 1.0, (d - (1.0 - rise)) / rise)
	return 0
}

// Light of dot `i` (row-major) at `u` of the cycle, 0 ..= 1.
@(private = "file")
mark_light :: proc(p: Mark_Pattern, i: int, u: f64) -> f64 {
	row, col := i / 3, i % 3
	switch p {
	case .Wave: // clockwise round the edge, the centre following
		phase := [9]f64{0.0, 0.7, 1.4, 4.9, 2.8, 2.1, 4.2, 3.5, 2.8}
		w := 0.5 + 0.5 * math.sin(2.0 * math.PI * u - phase[i] * 0.85)
		return w * w
	case .Ripple: // centre, then sides, then corners
		ring := abs(row - 1) + abs(col - 1)
		return mark_flash(u, f64(ring) / 3.0, 0.12, 0.50)
	case .Sweep: // an upright bar, side to side
		x := 1.0 - math.cos(2.0 * math.PI * u) // 0 .. 2 .. 0, slowing at each side
		d := max(0.0, 1.0 - abs(f64(col) - x))
		return d * d * (3.0 - 2.0 * d)
	case .Rain: // one drop down each column, out of step
		start := [3]f64{0.0, 2.0 / 3.0, 1.0 / 3.0}
		return mark_flash(u, start[col] + 0.14 * f64(row), 0.08, 0.36)
	case .Snake: // back and forth through every dot
		order := [9]f64{0, 1, 2, 5, 4, 3, 6, 7, 8}
		return mark_flash(u, order[i] / 9.0, 0.08, 0.42)
	case .Twinkle: // scattered, two or three at a time
		order := [9]f64{0, 5, 2, 7, 3, 8, 4, 1, 6}
		return mark_flash(u, order[i] / 9.0, 0.16, 0.30)
	}
	return 0
}

@(private = "file")
mark_tables: [Mark_Pattern]Mark_Keys
@(private = "file", init)
mark_tables_build :: proc "contextless" () {
	context = {}
	for p in Mark_Pattern {
		for i in 0 ..< 9 {
			for k in 0 ..= MARK_STEPS {
				l := mark_light(p, i, f64(k % MARK_STEPS) / f64(MARK_STEPS))
				mark_tables[p][i][k] = MARK_FLOOR + (1.0 - MARK_FLOOR) * f32(l)
			}
		}
	}
}

mark_keys :: proc(p: Mark_Pattern) -> ^Mark_Keys {
	return &mark_tables[p]
}

// Brightness of dot `i` at `u` (0 ..< 1) of the cycle, as Core Animation interpolates it.
mark_level :: proc(p: Mark_Pattern, i: int, u: f32) -> f32 {
	f := clamp(u, 0, 1) * MARK_STEPS
	k := min(int(f), MARK_STEPS - 1)
	a, b := mark_tables[p][i][k], mark_tables[p][i][k + 1]
	return a + (b - a) * (f - f32(k))
}

// Where in the cycle the one loader clock stands (loader_phase, ca_marks.odin).
mark_cycle :: proc(p: Mark_Pattern, elapsed_sec: f64, speed: f32) -> f32 {
	if g_marks_still do return MARK_STILL[p]
	u := f64(loader_phase(elapsed_sec, speed, 2.0 * math.PI / MARK_PERIOD[p])) / (2.0 * math.PI)
	return f32(u - math.floor(u))
}

Mark_Geom :: struct {
	x, y, dot, gap, size: f32,
}

// The grid centred on (cx, cy), moved and sized to whole device pixels: at 1x a dot between pixels
// is a grey smudge, and dots of unequal width read as a smaller, uneven mark.
mark_geom :: proc(cx, cy, dot, gap, px: f32) -> (g: Mark_Geom) {
	s := px > 0 ? px : 2.0
	d := max(1, math.round(dot * s))
	p := max(1, math.round(gap * s))
	total := d * 3 + p * 2
	g.x = math.round(cx * s - total * 0.5) / s
	g.y = math.round(cy * s - total * 0.5) / s
	g.dot = d / s
	g.gap = p / s
	g.size = total / s
	return
}

// The mark for a working agent, in the person's pattern. Hosted by Core Animation when it can be.
draw_working_mark :: proc(dl: ^Draw_List, cx, cy: f32, elapsed_sec: f64, color: Color, speed: f32 = 1.0, small := false) {
	draw_matrix_loader(dl, cx, cy, elapsed_sec, color, small ? MARK_DOT_SMALL : MARK_DOT, small ? MARK_GAP_SMALL : MARK_GAP, speed, g_mark_pattern)
}

// ── Settings › Appearance: every pattern, running ───────────────────────────

MARK_TILE :: f32(28)
MARK_TILE_GAP :: f32(4)

mark_tile_rect :: proc(sel_r: Rect, p: Mark_Pattern) -> Rect {
	n := f32(len(Mark_Pattern))
	x := sel_r.x + sel_r.w - n * MARK_TILE - (n - 1) * MARK_TILE_GAP
	return Rect{x + f32(int(p)) * (MARK_TILE + MARK_TILE_GAP), sel_r.y + (sel_r.h - MARK_TILE) * 0.5, MARK_TILE, MARK_TILE}
}

mark_tiles_draw :: proc(dl: ^Draw_List, app: ^App_State, sel_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	keys := [Mark_Pattern]u64 {
		.Wave    = ca_mark_key_for("mark-tile-wave"),
		.Ripple  = ca_mark_key_for("mark-tile-ripple"),
		.Sweep   = ca_mark_key_for("mark-tile-sweep"),
		.Rain    = ca_mark_key_for("mark-tile-rain"),
		.Snake   = ca_mark_key_for("mark-tile-snake"),
		.Twinkle = ca_mark_key_for("mark-tile-twinkle"),
	}
	defer g_ca_mark_key = 0
	for p in Mark_Pattern {
		r := mark_tile_rect(sel_r, p)
		hov := is_top && rect_contains(r, mx, my)
		sel := p == g_mark_pattern
		if !skin_draw_button(dl, r, 6.0, th, sel ? .Primary : .Secondary, hov, false, -1.0) {
			if sel do draw_rect(dl, r, th.active_fill, 8, th.border_strong, 1)
			else if hov do draw_rect(dl, r, th.hover_fill, 8)
		}
		g_ca_mark_key = keys[p]
		dot_col := (sel && theme_skin(th).button_style != .Flat) ? skin_primary_btn_fg(th) : (sel || hov ? th.text : th.text_secondary)
		draw_matrix_loader(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, app.elapsed_sec, dot_col, MARK_DOT, MARK_GAP, 1.0, p)
		tip(r, mark_pattern_name(p, app.locale), "", 950 + int(p), !is_top)
		if hov do diri_os_set_cursor(i32(Cursor_Kind.Pointer))
	}
}

mark_tiles_click :: proc(app: ^App_State, sel_r: Rect, x, y: f32) -> bool {
	for p in Mark_Pattern {
		if !rect_contains(mark_tile_rect(sel_r, p), x, y) do continue
		apply_settings_select(app, .Working_Mark, int(p))
		return true
	}
	return false
}

@(test)
test_mark_geom_lands_on_pixels :: proc(t: ^testing.T) {
	whole :: proc(v: f32) -> bool {return abs(v - math.round(v)) < 1e-2}
	for px in ([?]f32{1, 2, 1.1, 2.2, 1.4}) { // 1x and 2x displays, and zoomed
		for at in ([?][2]f32{{100, 50}, {100.3, 50.5}, {17.75, 301.2}}) {
			g := mark_geom(at[0], at[1], MARK_DOT, MARK_GAP, px)
			testing.expectf(t, whole(g.x * px) && whole(g.y * px) && whole(g.dot * px) && whole(g.gap * px), "whole pixels at %v", px)
			testing.expectf(t, abs(g.x + g.size * 0.5 - at[0]) <= 0.51 / px + 1e-3, "stays centred at %v", px)
		}
	}
	// As tall as a row's icon, and inside the compact row.
	one, two := mark_geom(100, 100, MARK_DOT, MARK_GAP, 1), mark_geom(100, 100, MARK_DOT, MARK_GAP, 2)
	testing.expect_value(t, one.size, f32(13))
	testing.expect_value(t, two.size, f32(12))
}

@(test)
test_mark_patterns_loop_and_differ :: proc(t: ^testing.T) {
	for p in Mark_Pattern {
		tab := mark_keys(p)
		for i in 0 ..< 9 {
			testing.expect_value(t, tab[i][MARK_STEPS], tab[i][0])
			lo, hi := f32(1), f32(0)
			for v in tab[i] {
				lo, hi = min(lo, v), max(hi, v)
				testing.expect(t, v >= MARK_FLOOR - 1e-4 && v <= 1.0001)
			}
			testing.expectf(t, hi - lo > 0.6, "%v: dot %d moves", p, i)
		}
		// Some dot is bright at every moment, so a glance never finds an idle-looking grid.
		for k in 0 ..< MARK_STEPS {
			top := f32(0)
			for i in 0 ..< 9 do top = max(top, tab[i][k])
			testing.expectf(t, top > 0.55, "%v: dim at key %d (%.2f)", p, k, top)
		}
		for q in Mark_Pattern {
			if q <= p do continue
			d := f32(0)
			other := mark_keys(q)
			for i in 0 ..< 9 do for k in 0 ..< MARK_STEPS do d += abs(tab[i][k] - other[i][k])
			testing.expectf(t, d / (9 * MARK_STEPS) > 0.1, "%v and %v look alike", p, q)
		}
		testing.expect_value(t, mark_pattern_from_id(MARK_ID[p]), p)
	}
	testing.expect_value(t, mark_pattern_from_id(""), Mark_Pattern.Wave)
	testing.expect_value(t, mark_pattern_from_id("from a newer version"), Mark_Pattern.Wave)
}

// Something the agent started is still on (a dev server, a build) and the agent itself is done: the
// working mark at rest, its middle dot lit, like the light on a machine left running. It never moves.
// `was` 0..1: how much of the working mark is still in it, as it settles.
LEFT_ON_QUIET :: f32(0.16)

draw_left_on_mark :: proc(dl: ^Draw_List, cx, cy: f32, color: Color, was: f32) {
	g := mark_geom(cx, cy, MARK_DOT, MARK_GAP, diri_os_pixel_scale())
	for i in 0 ..< 9 {
		r := Rect{g.x + f32(i % 3) * (g.dot + g.gap), g.y + f32(i / 3) * (g.dot + g.gap), g.dot, g.dot}
		lvl := i == 4 ? f32(1) : LEFT_ON_QUIET + (0.8 - LEFT_ON_QUIET) * clamp(was, 0, 1)
		draw_rect(dl, r, Color{color[0], color[1], color[2], color[3] * lvl}, g.dot * MARK_ROUND)
	}
}
