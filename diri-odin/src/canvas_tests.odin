package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
near :: proc(a, b: f32, eps: f32 = 1e-3) -> bool {return abs(a - b) <= eps}

@(private = "file")
overlaps :: proc(a, b: Rect) -> bool {
	return a.x < b.x + b.w - 0.01 && b.x < a.x + a.w - 0.01 && a.y < b.y + b.h - 0.01 && b.y < a.y + a.h - 0.01
}

// ── Pure math ────────────────────────────────────────────────────────────────

@(test)
canvas_text_crossfades_over_a_band :: proc(t: ^testing.T) {
	// 13.5 pt body text: all lines far out, all glyphs close in, and a smooth band between.
	testing.expect_value(t, canvas_text_alpha(0.2, 13.5), f32(0))
	testing.expect_value(t, canvas_text_alpha(0.6, 13.5), f32(1))
	prev: f32 = -1
	steps := 0
	for z := f32(0.2); z <= 0.6; z += 0.002 {
		a := canvas_text_alpha(z, 13.5)
		testing.expect(t, a >= prev, "glyphs only fade in as you zoom in")
		testing.expectf(t, a - max(prev, 0) < 0.03, "no step at z %v (%v -> %v)", z, prev, a)
		if a > 0 && a < 1 do steps += 1
		prev = a
	}
	testing.expectf(t, steps > 50, "the crossfade spans a band of zoom, not a threshold (%d steps)", steps)

	// The canvas's own marks give way as a tile becomes the session.
	testing.expect_value(t, canvas_keep(0.5), f32(1))
	testing.expect_value(t, canvas_keep(1), f32(0))
	testing.expect(t, canvas_keep(0.86) > 0 && canvas_keep(0.86) < 1)
}

@(test)
canvas_rubber_band_gives_less_past_the_ends :: proc(t: ^testing.T) {
	lo, hi: f32 = -3, 0
	testing.expect_value(t, canvas_rubber(-1, lo, hi), f32(-1))
	prev := canvas_rubber(-0.001, lo, hi)
	for l := f32(0); l < 3; l += 0.01 {
		r := canvas_rubber(l, lo, hi)
		testing.expect(t, r >= prev && r < hi + CANVAS_BAND, "past the near end it keeps moving, less and less")
		testing.expect(t, r - prev <= 0.0101, "never faster than the fingers")
		prev = r
	}
	testing.expect(t, near(canvas_rubber(hi + 1e-4, lo, hi), hi, 1e-3), "continuous at the edge")
	testing.expect(t, canvas_rubber(-10, lo, hi) > lo - CANVAS_BAND)
}

@(test)
canvas_zoom_keeps_the_point_under_the_cursor :: proc(t: ^testing.T) {
	vp := Rect{260, 10, 1000, 780}
	cam := Canvas_Cam{120, -40, 0.3}
	sx, sy: f32 = 700, 333
	wx, wy := canvas_s2w(cam, vp, sx, sy)
	for f in ([]f32{0.5, 0.9, 1.1, 2}) {
		c2 := canvas_zoom_about(cam, vp, sx, sy, f, 0.02, 1)
		ax, ay := canvas_w2s(c2, vp, wx, wy)
		testing.expectf(t, near(ax, sx) && near(ay, sy), "factor %v moved the anchor to %v,%v", f, ax, ay)
	}
	c3 := canvas_zoom_about(cam, vp, sx, sy, 100, 0.02, 1)
	testing.expect_value(t, c3.z, f32(1))
	ax, ay := canvas_w2s(c3, vp, wx, wy)
	testing.expect(t, near(ax, sx) && near(ay, sy))
}

@(test)
canvas_tile_at_zoom_one_is_the_sheet :: proc(t: ^testing.T) {
	vp := Rect{260, 10, 1000, 780}
	tile := Rect{2160, 1730.4, 1000, 780}
	cam := canvas_cam_on_tile(tile, vp)
	testing.expect_value(t, cam.z, f32(1))
	sr := canvas_rect_w2s(cam, vp, tile)
	testing.expect_value(t, sr, vp)
}

@(test)
canvas_flight_is_one_zoom :: proc(t: ^testing.T) {
	vp := Rect{0, 0, 1000, 700}
	tile := Rect{3240, 1624, 1000, 700}
	a := canvas_cam_fit(Rect{0, 0, 9000, 6000}, vp, 48, 0.7)
	b := canvas_cam_on_tile(tile, vp)
	testing.expect_value(t, canvas_cam_lerp(a, b, 0), a)
	testing.expect_value(t, canvas_cam_lerp(a, b, 1), b)
	px := (b.z * b.x - a.z * a.x) / (b.z - a.z)
	py := (b.z * b.y - a.z * a.y) / (b.z - a.z)
	sx0, sy0 := canvas_w2s(a, vp, px, py)
	prev_z := a.z
	for i in 1 ..< 20 {
		c := canvas_cam_lerp(a, b, f32(i) / 20)
		sx, sy := canvas_w2s(c, vp, px, py)
		testing.expect(t, near(sx, sx0, 0.05) && near(sy, sy0, 0.05), "fixed point drifted")
		testing.expect(t, c.z > prev_z, "zoom rises steadily")
		prev_z = c.z
	}
}

@(test)
canvas_arrow_keys_follow_rows_and_columns :: proc(t: ^testing.T) {
	g := []Rect{
		{0, 0, 10, 10}, {20, 0, 10, 10}, {40, 0, 10, 10},
		{0, 20, 10, 10}, {20, 20, 10, 10}, {40, 20, 10, 10},
	}
	testing.expect_value(t, canvas_neighbor(g, 0, 1, 0), 1)
	testing.expect_value(t, canvas_neighbor(g, 2, 1, 0), -1)
	testing.expect_value(t, canvas_neighbor(g, 1, 0, 1), 4)
	testing.expect_value(t, canvas_neighbor(g, 5, -1, 0), 4)
	testing.expect_value(t, canvas_neighbor(g, -1, 1, 0), 0)
}

@(test)
canvas_small_text_becomes_lines :: proc(t: ^testing.T) {
	src := make([dynamic]Quad, context.temp_allocator)
	defer free_all(context.temp_allocator)
	append(&src, Quad{x = 0, y = 0, w = 100, h = 40, a = 1}) // a bubble
	for i in 0 ..< 12 do append(&src, Quad{kind = 1, x = 10 + f32(i) * 7, y = 10, w = 6, h = 10, r = 1, g = 1, b = 1, a = 1})
	for i in 0 ..< 5 do append(&src, Quad{kind = 1, x = 10 + f32(i) * 7, y = 30, w = 6, h = 10, r = 1, g = 1, b = 1, a = 1})
	append(&src, Quad{kind = 1, x = 200, y = 30, w = 6, h = 10, r = 1, a = 1})
	out := make([dynamic]Quad, context.temp_allocator)
	canvas_lines_from_glyphs(src[:], &out)
	testing.expect_value(t, len(out), 4)
	testing.expect(t, out[1].kind == 0 && near(out[1].x, 10) && near(out[1].x + out[1].w, 10 + 11 * 7 + 6), "one bar per line")
	testing.expect(t, out[1].h < 10 && out[1].a < 1, "a bar is thinner and quieter than the text")
	testing.expect(t, near(out[2].y + out[2].h * 0.5, 35), "in the line's place")
	bars := make([dynamic]Quad, context.temp_allocator)
	canvas_lines_from_glyphs(src[:], &bars, only_bars = true)
	testing.expect_value(t, len(bars), 3)
}

@(test)
canvas_islands_grow_round_from_the_middle :: proc(t: ^testing.T) {
	aspect: f32 = 0.78
	cells: [40][2]f32
	canvas_island_cells(40, aspect, cells[:])
	testing.expect_value(t, cells[0], [2]f32{0, 0})
	prev: f32 = 0
	for c, i in cells {
		r := Rect{c.x, c.y, 1, 1}
		for d in cells[i + 1:] do testing.expect(t, !overlaps(r, Rect{d.x, d.y, 1, 1}), "tiles never overlap")
		dist := c.x * c.x + c.y * aspect * c.y * aspect
		testing.expect(t, dist >= prev - 1e-4, "nearest the middle first")
		prev = dist
	}
	// Rows are not a grid: every other row is shifted half a tile.
	shifted := false
	for c in cells do if abs(c.y) > 0.5 && abs(c.x - math.round(c.x / (1 + CANVAS_GAP_X)) * (1 + CANVAS_GAP_X)) > 0.1 do shifted = true
	testing.expect(t, shifted)

	// A new island finds open water and keeps clear of every tile there.
	taken := make([dynamic]Rect, context.temp_allocator)
	defer free_all(context.temp_allocator)
	for c in cells[:12] do append(&taken, Rect{c.x, c.y, 1, 1})
	more: [7][2]f32
	canvas_island_cells(7, aspect, more[:])
	ox, oy := canvas_place_island(more[:], taken[:], 0, 0, aspect)
	for c in more {
		r := Rect{c.x + ox, c.y + oy, 1, 1}
		for k in taken do testing.expect(t, !overlaps(Rect{r.x - CANVAS_SEA * aspect * 0.9, r.y - CANVAS_SEA * 0.9, 1 + CANVAS_SEA * aspect * 1.8, 1 + CANVAS_SEA * 1.8}, k), "islands keep open water between them")
	}

	// A session joining an island takes a free place next to it.
	x, y := canvas_place_in_island(taken[:], taken[:], aspect)
	nr := Rect{x, y, 1, 1}
	for k in taken do testing.expect(t, !overlaps(nr, k))
	testing.expectf(t, abs(x) < 4 && abs(y) < 4, "near its island: %v,%v", x, y)
}

// ── With an app: places, dragging, gestures ──────────────────────────────────

@(private = "file")
canvas_test_app :: proc(n := 7) -> ^App_State {
	app := new(App_State)
	app.active_agent = -1
	app.group_count = 2
	names := [2]string{"api", "web"}
	for g in 0 ..< 2 {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], names[g])
		app.groups[g].path_len = copy(app.groups[g].path_buf[:], fmt.tprintf("/tmp/canvas-%s", names[g]))
	}
	// 0: no project; 1..3: api; 4..5: web; 6: archived (not on the canvas)
	groups := [8]int{-1, 0, 0, 0, 1, 1, 1, 0}
	app.agent_count = n
	for i in 0 ..< n {
		a := &app.agents[i]
		a.kind = .Terminal
		a.term_slot, a.browser_slot, a.note_slot = -1, -1, -1
		a.group = groups[i]
		a.id_len = copy(a.id_buf[:], fmt.tprintf("t-canvas-%d", i))
		a.title_len = copy(a.title_buf[:], fmt.tprintf("Session %d", i))
		a.sort_ts = i64(1000 - i)
	}
	app.agents[6].archived = true
	return app
}

@(private = "file")
canvas_test_reset :: proc() {
	canvas_close()
	canvas_spots_clear()
	g_canvas.has_saved = false
}

@(test)
canvas_places_stay_put :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	app := canvas_test_app()
	defer free(app)
	sheet := Rect{260, 10, 1000, 780}
	canvas_layout_ensure(app, sheet)
	testing.expect_value(t, g_canvas.n, 6) // the archived session is put away
	testing.expect_value(t, g_canvas.ni, 3)
	before: [8]Rect
	for i in 0 ..< g_canvas.n do before[g_canvas.tiles[i].agent] = g_canvas.tiles[i].r
	for i in 0 ..< g_canvas.n do for j in i + 1 ..< g_canvas.n {
		testing.expect(t, !overlaps(g_canvas.tiles[i].r, g_canvas.tiles[j].r), "tiles never overlap")
	}

	// A new session in "api" joins its island; nothing else moves.
	a7 := &app.agents[7]
	a7^ = app.agents[1]
	a7.id_len = copy(a7.id_buf[:], "t-canvas-7")
	a7.sort_ts = 2000
	app.agent_count = 8
	app.sbg.valid = false
	canvas_layout_ensure(app, sheet)
	testing.expect_value(t, g_canvas.n, 7)
	for i in 0 ..< g_canvas.n {
		ai := g_canvas.tiles[i].agent
		if ai == 7 do continue
		testing.expect_value(t, g_canvas.tiles[i].r, before[ai])
	}
	nr := g_canvas.tiles[canvas_tile_of(7)].r
	for i in 0 ..< g_canvas.n do if g_canvas.tiles[i].agent != 7 do testing.expect(t, !overlaps(nr, g_canvas.tiles[i].r))
	api1 := before[1]
	testing.expectf(t, abs(nr.x - api1.x) < 3 * sheet.w && abs(nr.y - api1.y) < 3 * sheet.h, "near its project: %v vs %v", nr, api1)

	// Places live in layout.json and come back as they were.
	sb := strings.builder_make(context.temp_allocator)
	canvas_write_json(app, &sb)
	text := strings.to_string(sb)
	testing.expect(t, strings.has_prefix(text, `,"canvas":{"tiles":[["`), text)
	testing.expect(t, !strings.contains(text, "t-canvas-6"), "a session not on the plane is not written")
	root, err := json.parse_string(fmt.tprintf("{{%s}}", text[1:]), allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	saved := make([]Canvas_Spot, len(g_canvas.spots), context.temp_allocator)
	copy(saved, g_canvas.spots[:])
	canvas_spots_clear()
	canvas_read_json(root.(json.Object)["canvas"].(json.Object))
	testing.expect_value(t, len(g_canvas.spots), len(saved))
	for &s in saved {
		k := canvas_spot_find(string(s.id[:s.n]))
		testing.expect(t, k >= 0 && near(g_canvas.spots[k].x, s.x) && near(g_canvas.spots[k].y, s.y))
	}
	canvas_layout_ensure(app, sheet)
	back := g_canvas.tiles[canvas_tile_of(7)].r
	testing.expectf(t, near(back.x, nr.x, 0.01) && near(back.y, nr.y, 0.01), "%v vs %v", back, nr)
}

@(test)
canvas_drag_moves_a_tile_and_click_lands :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	app := canvas_test_app()
	defer free(app)
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	app.active_agent = 2
	testing.expect(t, canvas_open_here(app, fr))
	sr := canvas_rect_w2s(g_canvas.cam, sheet, g_canvas.tiles[canvas_tile_of(2)].r)
	testing.expect_value(t, sr, sheet) // opening: the session's tile is exactly the sheet

	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, sheet, 48, 1)
	ti := canvas_tile_of(3)
	r0 := g_canvas.tiles[ti].r
	s0 := canvas_rect_w2s(g_canvas.cam, sheet, r0)
	px, py := s0.x + s0.w * 0.5, s0.y + s0.h * 0.5
	testing.expect(t, rect_contains(fr.area, px, py), "the tile is on screen")
	evs := []Event{{kind = .Mouse_Down, x = px, y = py}, {kind = .Mouse_Move, x = px + 30, y = py + 10}, {kind = .Mouse_Move, x = px + 80, y = py + 40}, {kind = .Mouse_Up, x = px + 80, y = py + 40}}
	for e in evs do testing.expect(t, canvas_event(app, e, fr))
	r1 := g_canvas.tiles[ti].r
	testing.expect(t, near(r1.x - r0.x, 80 / g_canvas.cam.z, 0.05) && near(r1.y - r0.y, 40 / g_canvas.cam.z, 0.05), "the tile follows the pointer")
	testing.expect(t, !g_canvas.anim && app.active_agent == 2, "a drag is not a click")
	k := canvas_spot_find("t-canvas-3")
	testing.expect(t, k >= 0 && near(g_canvas.spots[k].x * g_canvas.tw, r1.x, 0.05), "and stays there")
	canvas_layout_ensure(app, sheet)
	r2 := g_canvas.tiles[canvas_tile_of(3)].r
	testing.expect(t, near(r2.x, r1.x, 0.01) && near(r2.y, r1.y, 0.01), "a new layout keeps it there")

	// A click without moving flies into the tile.
	s1 := canvas_rect_w2s(g_canvas.cam, sheet, r1)
	cx, cy := s1.x + s1.w * 0.5, s1.y + s1.h * 0.5
	app.agents[3].archived = false
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = cx, y = cy}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = cx, y = cy}, fr)
	testing.expect(t, g_canvas.anim && g_canvas.land == 3)
}

@(test)
canvas_momentum_glides_and_stops :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	app := canvas_test_app()
	defer free(app)
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	app.active_agent = 2

	// A fast pinch out: after the fingers lift it carries on, slows, and stops; then nothing.
	for i in 0 ..< 8 {
		ev := Event{kind = .Magnify, x = 700, y = 400, dx = -0.06, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2)}
		testing.expect(t, canvas_event(app, ev, fr))
		_ = canvas_tick(app, 1.0 / 120)
	}
	z_lift := g_canvas.cam.z
	_ = canvas_event(app, Event{kind = .Magnify, x = 700, y = 400, key = Key_Code(CANVAS_MAG_ENDED)}, fr)
	frames := 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 5 && frames < 240, "glides for a moment (%d frames)", frames)
	testing.expectf(t, g_canvas.cam.z < z_lift, "and keeps going the way it went (%v -> %v)", z_lift, g_canvas.cam.z)
	testing.expect(t, !canvas_tick(app, 1.0 / 120), "then no frames")
	testing.expect(t, g_canvas.open)

	// Pinching in past the session stretches a little and lands in a tile.
	for i in 0 ..< 60 {
		ev := Event{kind = .Magnify, x = 760, y = 400, dx = 0.08, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2)}
		_ = canvas_event(app, ev, fr)
		testing.expect(t, g_canvas.cam.z < math.exp(CANVAS_BAND) + 1e-3, "the band holds")
	}
	testing.expect(t, g_canvas.cam.z > 1, "it does give a little")
	_ = canvas_event(app, Event{kind = .Magnify, x = 760, y = 400, key = Key_Code(CANVAS_MAG_ENDED)}, fr)
	for i := 0; canvas_tick(app, 1.0 / 120) && i < 600; i += 1 {}
	testing.expect(t, !g_canvas.open, "landed")

	// A drag pan glides on after the pointer lets go, then stops.
	app.active_agent = 2
	testing.expect(t, canvas_open_here(app, fr))
	g_canvas.cam = canvas_zoom_about(g_canvas.cam, sheet, 760, 400, 0.2, 0.01, 1)
	far_x, far_y: f32 = 1240, 780 // open water at the corner of the window
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = far_x, y = far_y}, fr)
	g_canvas.press_tile = -1
	g_canvas.press_isle = -1
	for i in 1 ..= 6 {
		_ = canvas_event(app, Event{kind = .Mouse_Move, x = far_x - f32(i) * 12, y = far_y}, fr)
		_ = canvas_tick(app, 1.0 / 120)
	}
	testing.expect(t, g_canvas.panning)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = far_x - 72, y = far_y}, fr)
	x0 := g_canvas.cam.x
	frames = 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 5 && frames < 300, "glides (%d frames)", frames)
	testing.expect(t, g_canvas.cam.x > x0, "the way it was thrown")
	testing.expect(t, !canvas_tick(app, 1.0 / 120))
}

@(test)
canvas_open_zoom_out_and_back :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	app := canvas_test_app()
	defer free(app)
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	testing.expect(t, near(fr.area.x, 250) && near(fr.area.w, 1020), "the plane fills the window beside the sidebar")
	app.active_agent = 2

	canvas_key(app, .Out, fr)
	testing.expect(t, g_canvas.open, "the key opens it")
	frames := 0
	for canvas_tick(app, 1.0 / 120) do frames += 1
	testing.expect(t, frames > 20 && frames < 60, "about a third of a second")
	testing.expectf(t, near(g_canvas.cam.z, CANVAS_Z_FIRST), "z %v", g_canvas.cam.z)
	testing.expect(t, !canvas_tick(app, 1.0 / 120), "idle: no frames")

	typed := Event{kind = .Text, text_len = 1}
	typed.text[0] = 'x'
	testing.expect(t, canvas_event(app, typed, fr), "typing on the canvas goes nowhere")
	esc := Event{kind = .Key_Down, key = .Escape}
	testing.expect(t, canvas_event(app, esc, fr))
	last := g_canvas.cam
	for canvas_tick(app, 1.0 / 120) do if g_canvas.open do last = g_canvas.cam
	testing.expect(t, !g_canvas.open, "landed")
	testing.expect_value(t, last.z, f32(1)) // the last canvas frame is the session at zoom 1
	testing.expect_value(t, app.active_agent, 2)
	testing.expect(t, g_canvas.has_saved && near(g_canvas.saved.z, CANVAS_Z_FIRST), "the overview is remembered")
	testing.expect_value(t, len(g_canvas.minis), 0)

	// Pinching in on a session never opens the canvas.
	pin := Event{kind = .Magnify, x = 700, y = 400, dx = 0.2, key = Key_Code(CANVAS_MAG_BEGAN)}
	testing.expect(t, canvas_event(app, pin, fr))
	testing.expect(t, !g_canvas.open)

	canvas_set_saved(1.5, -0.25, 0.3)
	sig := canvas_saved_sig()
	canvas_set_saved(0, 0, math.nan_f32()) // a broken file changes nothing
	testing.expect_value(t, canvas_saved_sig(), sig)
}

// ── Through the real app_frame: no shifts, no pops ───────────────────────────

CANVAS_TW :: f32(1300)
CANVAS_TH :: f32(800)

@(private = "file")
Canvas_Shot :: struct {
	quads: [dynamic]Quad,
}

@(private = "file")
cv_frame :: proc(ev: []Event = nil) -> (wants: bool, quads: []Quad) {
	qcap, qc: i32
	q := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	diri_os_headless_frame_tick()
	// A steady caret: the blink runs on the wall clock, so two frames compared quad for quad could
	// straddle a toggle on a slow runner (a Linux CI flake: 384 vs 383 quads, the caret).
	g_caret.reset_at = caret_clock_now(&g_caret) - CARET_BLINK_STOP_SEC - 1
	wants = app_frame(raw_data(ev), i32(len(ev)), CANVAS_TW, CANVAS_TH, 1.0 / 120, q, qcap, &qc, &bg, &dark, &ime)
	return wants, q[:qc]
}

@(private = "file")
cv_png :: proc(path: string, n: int) -> []u8 {
	bg := [4]f32{0, 0, 0, 1}
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), i32(n), CANVAS_TW, CANVAS_TH, &bg[0])
	data, _ := os.read_entire_file(path, context.allocator) // app_frame frees the temp allocator
	if dbg := os.get_env("CANVAS_TEST_PNG", context.temp_allocator); len(dbg) > 0 do _ = os.write_entire_file(fmt.tprintf("%s/%s", dbg, path[strings.last_index_byte(path, '/') + 1:]), data)
	return data
}

@(private = "file")
same_quads :: proc(a, b: []Quad) -> (same: bool, why: string) {
	if len(a) != len(b) do why = fmt.tprintf("quads: %d vs %d", len(a), len(b))
	for i in 0 ..< min(len(a), len(b)) {
		if a[i] != b[i] {
			// Only the fields that differ (as float indices into Quad), so it fits one log line.
			fa, fb := transmute([size_of(Quad) / 4]f32)a[i], transmute([size_of(Quad) / 4]f32)b[i]
			d := fmt.tprintf("%s; quad %d (kind %v at %v,%v) differs:", why, i, a[i].kind, a[i].x, a[i].y)
			for k in 0 ..< len(fa) do if fa[k] != fb[k] do d = fmt.tprintf("%s [%d] %v/%v", d, k, fa[k], fb[k])
			why = d
			break
		}
	}
	return len(a) == len(b) && mem.compare(slice_bytes(a), slice_bytes(b)) == 0, why
}

@(private = "file")
slice_bytes :: proc(s: []Quad) -> []u8 {
	return ([^]u8)(raw_data(s))[:len(s) * size_of(Quad)]
}

@(test)
canvas_one_object_from_far_out_to_the_session :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/canvas-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	canvas_test_reset()
	defer canvas_test_reset()
	d: Daemon
	store_state_init(&d.state)
	defer {
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	d.state.prefs.onboarding_completed = true
	for g in ([]string{"api", "web"}) {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", home, g))
		append(&d.state.groups, Store_Group{name = strings.clone(g), path = fmt.aprintf("%s/%s", home, g)})
	}
	for i in 0 ..< 9 {
		g := i % 3 == 0 ? "web" : "api"
		id := fmt.aprintf("c-%d", i)
		th := Store_Thread{id = id, title = fmt.aprintf("Fix the ledger rounding %d", i), cwd = fmt.aprintf("%s/%s", home, g), model_id = strings.clone("claude-opus-5-5"), last_provider = strings.clone("claude"), updated_at = i64(100 - i), live_from = -1, steer_ok = true}
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Why does a long invoice drift by a cent?")})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("The rounding happens per line, so long invoices drift by a cent. I changed `sum_lines()` to keep integer cents.\n\n- one\n- two")})
		append(&d.state.threads, th)
	}
	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "c-1"))
	for i := 0; i < 60; i += 1 {
		if wants, _ := cv_frame(); !wants do break
	}
	g_app.mouse_x, g_app.mouse_y = 0, 0

	// 1. The pinch's first canvas frame is the session, pixel for pixel.
	_, q := cv_frame()
	session := make([]Quad, len(q)) // app_frame frees the temp allocator
	defer delete(session)
	copy(session, q)
	png_session := cv_png(fmt.tprintf("%s/session.png", home), len(session))
	mx, my := CANVAS_TW * 0.6, CANVAS_TH * 0.45
	_, q = cv_frame([]Event{{kind = .Magnify, x = mx, y = my, dx = -1e-7, key = Key_Code(CANVAS_MAG_BEGAN)}})
	testing.expect(t, canvas_is_open(), "the pinch opened the canvas")
	if same, why := same_quads(session, q); !same do testing.expectf(t, false, "first canvas frame == session frame (quads): %s", why)
	png_open := cv_png(fmt.tprintf("%s/open.png", home), len(q))
	testing.expect(t, len(png_session) > 0 && string(png_session) == string(png_open), "first canvas frame == session frame (pixels)")

	// 2. A slow zoom out and back: the tile, its name and its content only scale. Watch the session
	// you are in (drawn by itself) and one beside it (its miniature).
	fr := g_canvas.fr
	vp := fr.vp
	live := find_agent_idx_by_id(&g_app, "c-1")
	other := find_agent_idx_by_id(&g_app, "c-2")
	lt := g_canvas.tiles[canvas_tile_of(live)].r
	ccx, ccy := lt.x + lt.w * 0.5, lt.y + lt.h * 0.5
	for watch in ([]int{live, other}) {
		g_canvas.probe = {agent = i32(watch)}
		rel_x, rel_y, lab_x, lab_y: f32
		have_content, have_label := false, false
		prev := Rect{}
		prev_z: f32 = 0
		steps := 0
		for z := f32(1); z > 0.06; z *= 0.985 {
			g_canvas.anim = false
			g_canvas.cam = canvas_cam_centered(ccx, ccy, z, vp)
			_, _ = cv_frame()
			p := g_canvas.probe
			if !testing.expect(t, p.seen, "the watched tile is on the plane") do break
			sr := p.tile
			s := sr.w / vp.w
			testing.expectf(t, near(s, z, 1e-4), "tile scale %v at zoom %v", s, z)
			testing.expect(t, near(sr.h / sr.w, vp.h / vp.w, 1e-4), "the tile keeps the sheet's shape")
			if prev.w > 0 {
				// Corners move one way only, by no more than the zoom step asks.
				dz := prev_z - z
				lim := dz * (abs(lt.x - ccx) + 3 * lt.w) + 0.01
				testing.expectf(t, abs(sr.x - prev.x) <= lim && abs(sr.y - prev.y) <= lim, "corner jumped at z %v: %v -> %v", z, prev, sr)
				testing.expect(t, sr.w < prev.w, "only ever smaller")
			}
			if p.has_content {
				rx, ry := (p.content_x - sr.x) / s, (p.content_y - sr.y) / s
				if !have_content {
					rel_x, rel_y, have_content = rx, ry, true
				} else {
					testing.expectf(t, near(rx, rel_x, 0.05) && near(ry, rel_y, 0.05), "content moved on its tile at z %v: (%v,%v) vs (%v,%v)", z, rx, ry, rel_x, rel_y)
				}
			}
			// The name sits a fixed distance above the tile's corner at every zoom.
			lx, ly := p.label_x - sr.x, p.label_y - sr.y
			if !p.has_label {
				// off the window: nothing drawn
			} else if !have_label {
				lab_x, lab_y, have_label = lx, ly, true
			} else {
				testing.expectf(t, near(lx, lab_x, 0.01) && near(ly, lab_y, 0.01), "name moved at z %v: (%v,%v) vs (%v,%v) watch %d", z, lx, ly, lab_x, lab_y, watch)
			}
			prev, prev_z = sr, z
			steps += 1
		}
		testing.expect(t, have_content, "content was tracked")
		testing.expectf(t, steps > 150, "a slow sweep (%d steps)", steps)
	}
	g_canvas.probe = {agent = -1}

	// 3. Landing: the last frame of the flight is the session, pixel for pixel, as is the next.
	g_canvas.cam = canvas_cam_centered(ccx, ccy, 0.3, vp)
	_, _ = cv_frame()
	sr := canvas_rect_w2s(g_canvas.cam, vp, lt)
	px, py := sr.x + sr.w * 0.5, sr.y + sr.h * 0.5
	_, _ = cv_frame([]Event{{kind = .Mouse_Down, x = px, y = py}, {kind = .Mouse_Up, x = px, y = py}})
	testing.expect(t, g_canvas.anim, "flying in")
	g_app.mouse_x, g_app.mouse_y = 0, 0
	last := make([dynamic]Quad)
	defer delete(last)
	for i := 0; i < 120 && canvas_is_open(); i += 1 {
		_, q = cv_frame()
		if canvas_is_open() {
			clear(&last)
			append(&last, ..q)
		}
	}
	testing.expect(t, !canvas_is_open(), "landed")
	png_last := cv_png(fmt.tprintf("%s/last.png", home), len(last))
	_, q = cv_frame()
	if same, why := same_quads(last[:], q); !same do testing.expectf(t, false, "last fly-in frame == session frame (quads): %s", why)
	png_after := cv_png(fmt.tprintf("%s/after.png", home), len(q))
	testing.expect(t, len(png_last) > 0 && string(png_last) == string(png_after), "last fly-in frame == session frame (pixels)")
	if same, why := same_quads(session, q); !same do testing.expectf(t, false, "and the session is as it was before the pinch: %s", why)
}
