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
		a.data = Terminal_Data{}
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
	g_canvas.saved = nil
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
	testing.expect(t, !canvas_flying() && app.active_agent == 2, "a drag is not a click")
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
	f, flying := g_canvas.mode.(Canvas_Flight)
	testing.expect(t, flying && f.land == 3)
}

// Dragged half over another tile and let go, a tile stays in front; the next one picked up goes over it.
@(test)
canvas_tile_let_go_stays_in_front :: proc(t: ^testing.T) {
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
	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, sheet, 48, 1)
	mid :: proc(sheet: Rect, i: int) -> (f32, f32) {
		r := canvas_rect_w2s(g_canvas.cam, sheet, g_canvas.tiles[i].r)
		return r.x + r.w * 0.5, r.y + r.h * 0.5
	}
	band :: proc(app: ^App_State, i: int) -> Canvas_Band {
		b: [MAX_AGENTS]Canvas_Band
		canvas_tile_bands(app, b[:])
		return b[i]
	}
	a, b := canvas_tile_of(1), canvas_tile_of(3)
	if a > b do a, b = b, a // a draws under b when nothing moved
	ax, ay := mid(sheet, a)
	bx, by := mid(sheet, b)
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = ax, y = ay}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = bx, y = by}, fr)
	testing.expect_value(t, band(app, a), Canvas_Band.Dragged)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = bx, y = by}, fr)
	testing.expect(t, band(app, a) == .Put_Down && band(app, b) == .Rest, "let go, it stays in front")

	// A press where they overlap takes the one in front.
	x, y := mid(sheet, a)
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = x, y = y}, fr)
	press, pressed := g_canvas.pointer.(Canvas_Press)
	on, on_tile := press.on.(Canvas_Tile_Idx)
	testing.expect(t, pressed && on_tile && int(on) == a)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = ax, y = ay}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = ax, y = ay}, fr)

	// The other one moves: it is the one in front now.
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = bx, y = by}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = bx + 40, y = by}, fr)
	testing.expect(t, band(app, b) == .Dragged && band(app, a) == .Put_Down, "in hand, over put down, over the rest")
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = bx + 40, y = by}, fr)
	testing.expect(t, band(app, b) == .Put_Down && band(app, a) == .Rest)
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
		ev := Event{kind = .Magnify, x = 700, y = 400, dx = -0.06, key = Key_Code(i == 0 ? CANVAS_MAG_BEGAN : 2), timestamp_s = 1 + f64(i) / 120}
		testing.expect(t, canvas_event(app, ev, fr))
		_ = canvas_tick(app, 1.0 / 120)
	}
	z_lift := g_canvas.cam.z
	_ = canvas_event(app, Event{kind = .Magnify, x = 700, y = 400, key = Key_Code(CANVAS_MAG_ENDED), timestamp_s = 1 + 8.0 / 120}, fr)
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
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = far_x, y = far_y, timestamp_s = 2}, fr)
	if p, ok := &g_canvas.pointer.(Canvas_Press); ok do p.on = nil
	for i in 1 ..= 6 {
		_ = canvas_event(app, Event{kind = .Mouse_Move, x = far_x - f32(i) * 12, y = far_y, timestamp_s = 2 + f64(i) / 120}, fr)
		_ = canvas_tick(app, 1.0 / 120)
	}
	_, panning := g_canvas.pointer.(Canvas_Pan)
	testing.expect(t, panning)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = far_x - 84, y = far_y, timestamp_s = 2 + 7.0 / 120}, fr)
	thrown, gliding := g_canvas.mode.(Canvas_Glide)
	testing.expectf(t, gliding && abs(thrown.vx + 1440) < 1, "as fast as it was thrown: 12 pt every 1/120 s (%v)", thrown.vx)
	x0 := g_canvas.cam.x
	frames = 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 5 && frames < 300, "glides (%d frames)", frames)
	testing.expect(t, g_canvas.cam.x > x0, "the way it was thrown")
	testing.expect(t, !canvas_tick(app, 1.0 / 120))
}

// One thing moves the camera at a time, and one thing is under the pointer.
@(test)
canvas_modes_replace_each_other :: proc(t: ^testing.T) {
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
	testing.expect(t, canvas_open_here(app, fr) && g_canvas.mode == nil && g_canvas.pointer == nil)

	// Flying, then two fingers: the pinch has it. Lifted, the next frame has it glide; a click's flight ends that.
	canvas_key(app, .All, fr)
	testing.expect(t, canvas_flying())
	_ = canvas_event(app, Event{kind = .Magnify, x = 700, y = 400, dx = -0.06, key = Key_Code(CANVAS_MAG_BEGAN)}, fr)
	_, pinching := g_canvas.mode.(Canvas_Pinch)
	testing.expect(t, pinching && !canvas_flying(), "the fingers take over from the flight")
	for _ in 0 ..< 6 {
		_ = canvas_tick(app, 1.0 / 120)
		_ = canvas_event(app, Event{kind = .Magnify, x = 700, y = 400, dx = -0.06, key = Key_Code(2)}, fr)
	}
	_ = canvas_event(app, Event{kind = .Magnify, x = 700, y = 400, key = Key_Code(CANVAS_MAG_ENDED)}, fr)
	_, lifted := g_canvas.mode.(Canvas_Lifted)
	testing.expect(t, lifted)
	_ = canvas_tick(app, 1.0 / 120)
	_, gliding := g_canvas.mode.(Canvas_Glide)
	testing.expect(t, gliding)
	canvas_key(app, .All, fr)
	testing.expect(t, canvas_flying(), "a key's flight ends the glide")

	// Landed is the last word: what arrives before the next frame can't keep the canvas open.
	g_canvas.mode = Canvas_Landed{}
	canvas_set_mode(Canvas_Glide{vx = 100})
	_, landed := g_canvas.mode.(Canvas_Landed)
	testing.expect(t, landed)
	_ = canvas_tick(app, 1.0 / 120)
	testing.expect(t, !g_canvas.open && g_canvas.mode == nil)

	// A right click while the plane is being dragged: the drag is over, and nothing is thrown.
	testing.expect(t, canvas_open_here(app, fr))
	pan := Canvas_Pan{last_x = 700, last_y = 400}
	for i in 0 ..= 6 do vel_push(&pan.vel, 610 + f32(i) * 15, 400, 5 + f64(i) / 60)
	g_canvas.pointer = pan
	_ = canvas_event(app, Event{kind = .Right_Mouse_Down, x = 700, y = 400}, fr)
	testing.expect(t, g_canvas.pointer == nil && g_canvas.mode == nil)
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
	saved, has_saved := g_canvas.saved.?
	testing.expect(t, has_saved && near(saved.z, CANVAS_Z_FIRST), "the overview is remembered")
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
	g_caret.reset_at = diri_os_media_time() - CARET_BLINK_STOP_SEC - 1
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
		th := Store_Thread{id = id, title = fmt.aprintf("Fix the ledger rounding %d", i), cwd = fmt.aprintf("%s/%s", home, g), model_id = strings.clone("claude-opus-5-5"), last_provider = .Claude, updated_at = i64(100 - i), live_from = -1, steer_ok = true}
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
			g_canvas.mode = nil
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
	testing.expect(t, canvas_flying(), "flying in")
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

// ── Lines between tiles, and acting on tiles ─────────────────────────────────

@(test)
canvas_link_routes_leave_and_enter_at_edges :: proc(t: ^testing.T) {
	a := Rect{0, 0, 10, 8}
	// The next row: bottom edge to top edge.
	p0, c1, c2, p3 := canvas_link_route(a, Rect{0, 12, 10, 8})
	testing.expect_value(t, p0, [2]f32{5, 8})
	testing.expect_value(t, p3, [2]f32{5, 12})
	testing.expect(t, c1.y > p0.y && c2.y < p3.y, "leaves downwards, arrives from above")
	// A child down and to the right: its line leaves right of centre and arrives left of centre.
	p0, _, _, p3 = canvas_link_route(a, Rect{24, 12, 10, 8})
	testing.expect(t, p0.y == 8 && p0.x > 5 && p0.x <= 8, "on the bottom edge, toward it")
	testing.expect(t, p3.y == 12 && p3.x < 29 && p3.x >= 26)
	// The row above: the other way round.
	p0, _, _, p3 = canvas_link_route(a, Rect{0, -12, 10, 8})
	testing.expect_value(t, p0, [2]f32{5, 0})
	testing.expect_value(t, p3, [2]f32{5, -4})
	// A neighbour: side to side.
	p0, _, _, p3 = canvas_link_route(a, Rect{12, 0, 10, 8})
	testing.expect_value(t, p0, [2]f32{10, 4})
	testing.expect_value(t, p3, [2]f32{12, 4})
	// Further along the row: an arc through the gap above, never down through the row.
	p0, c1, c2, p3 = canvas_link_route(a, Rect{36, 0, 10, 8})
	testing.expect_value(t, p0, [2]f32{5, 0})
	testing.expect_value(t, p3, [2]f32{41, 0})
	testing.expect(t, c1.y < 0 && c2.y < 0 && c1.y >= -8 * 0.3 - 1e-4, "the arc stays in the gap")
	// Far out the lines are whole; where text is readable they are gone.
	testing.expect_value(t, canvas_links_alpha(0.1), f32(1))
	testing.expect_value(t, canvas_links_alpha(0.8), f32(0))
}

@(private = "file")
link_between :: proc(a, b: int) -> (kind: Canvas_Link_Kind, ok: bool) {
	ta, tb := i32(canvas_tile_of(a)), i32(canvas_tile_of(b))
	for k in 0 ..< g_links.n {
		lk := g_links.list[k]
		if (lk.from == ta && lk.to == tb) || (lk.from == tb && lk.to == ta) do return lk.kind, true
	}
	return {}, false
}

@(private = "file")
set_parent :: proc(app: ^App_State, child: int, parent: string) {
	a := &app.agents[child]
	a.parent_id_len = copy(a.parent_id_buf[:], parent)
}

@(test)
canvas_links_show_who_started_and_wrote_to_whom :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	app := canvas_test_app()
	defer free(app)
	defer {store_state_destroy(&app.client.state); app.client.has_state = false}
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)

	// 1 started 2, 2 started 3; 6 (archived, no tile) started 5. 4 tagged 1; 3 sent 5 a message; 2
	// also sent 3 one (already its parent: one line).
	set_parent(app, 2, "t-canvas-1")
	set_parent(app, 3, "t-canvas-2")
	set_parent(app, 5, "t-canvas-6")
	store_state_init(&app.client.state)
	app.client.has_state = true
	th4 := Store_Thread{id = strings.clone("t-canvas-4"), live_from = -1}
	append(&th4.messages, Store_Message{mention = Message_Mention_Info{child_thread_id = strings.clone("t-canvas-1"), is_cross_agent = true}})
	append(&app.client.state.threads, th4)
	append(&app.client.state.threads, Store_Thread{id = strings.clone("t-canvas-5"), turn_by = strings.clone("t-canvas-3"), live_from = -1})
	append(&app.client.state.threads, Store_Thread{id = strings.clone("t-canvas-3"), turn_by = strings.clone("t-canvas-2"), live_from = -1})

	app.active_agent = 1
	testing.expect(t, canvas_open_here(app, fr))
	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, sheet, 48, 1)
	app.mouse_x, app.mouse_y = -100, -100
	frames := 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expect_value(t, g_links.n, 4)
	k, ok := link_between(1, 2)
	testing.expect(t, ok && k == .Spawned, "1 started 2")
	k, ok = link_between(2, 3)
	testing.expect(t, ok && k == .Spawned, "2 started 3, and its message is not a second line")
	k, ok = link_between(4, 1)
	testing.expect(t, ok && k == .Message, "4 tagged 1")
	k, ok = link_between(3, 5)
	testing.expect(t, ok && k == .Message, "3 wrote to 5")
	for i in 0 ..< g_links.n {
		lk := g_links.list[i]
		if lk.kind == .Spawned do testing.expect(t, int(g_canvas.tiles[lk.from].agent) < int(g_canvas.tiles[lk.to].agent), "a spawn line runs parent → child")
		testing.expect_value(t, lk.grow, f32(1)) // there when the canvas opened: drawn whole
	}
	testing.expect(t, !canvas_tick(app, 1.0 / 120), "idle: no frames")

	// Drawn: under the tiles, only far out.
	buf := make([]Quad, 8192)
	defer delete(buf)
	dl := Draw_List{quads = raw_data(buf), cap = i32(len(buf)), clip = Rect{0, 0, 1270, 800}}
	th := theme_build(.Neutral, true, false)
	canvas_links_draw(&dl, app, &th, g_canvas.fr, 1)
	testing.expect(t, g_links.stat_quads > 4, "lines are drawn far out")
	for q in buf[:dl.count] do testing.expect(t, q.kind == 22)
	saved_cam := g_canvas.cam
	g_canvas.cam.z = 0.9
	dl.count = 0
	canvas_links_draw(&dl, app, &th, g_canvas.fr, 1)
	testing.expect_value(t, dl.count, 0) // close up: no lines over the text
	g_canvas.cam = saved_cam

	// Hovering 2: its lineage (1, 2, 3) stands out; 4 and 5 step back.
	t2 := g_canvas.tiles[canvas_tile_of(2)].r
	s2 := canvas_rect_w2s(g_canvas.cam, sheet, t2)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = s2.x + s2.w * 0.5, y = s2.y + s2.h * 0.5}, fr)
	frames = 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 5 && frames < 30, "a short fade (%d frames)", frames)
	for ai in ([]int{1, 2, 3}) do testing.expect_value(t, canvas_links_tile_dim(canvas_tile_of(ai)), f32(0))
	for ai in ([]int{4, 5}) do testing.expect(t, canvas_links_tile_dim(canvas_tile_of(ai)) > 0.99)
	k1, _ := link_between(1, 2)
	_ = k1
	lit, unlit := 0, 0
	for i in 0 ..< g_links.n do if g_links.list[i].lit {lit += 1} else {unlit += 1}
	testing.expect_value(t, lit, 2)
	testing.expect_value(t, unlit, 2)
	// A tile with no lines dims nothing.
	t0 := g_canvas.tiles[canvas_tile_of(0)].r
	s0 := canvas_rect_w2s(g_canvas.cam, sheet, t0)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = s0.x + 5, y = s0.y + 5}, fr)
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expect_value(t, g_links.trace, f32(0))

	// A tag sent while the canvas is open draws its line in once, then nothing moves.
	append(&app.client.state.threads[0].messages, Store_Message{mention = Message_Mention_Info{child_thread_id = strings.clone("t-canvas-0"), is_cross_agent = true}})
	testing.expect(t, canvas_tick(app, 1.0 / 120))
	k, ok = link_between(4, 0)
	testing.expect(t, ok && k == .Message)
	frames = 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 50 && frames < 90, "drawn in over about half a second (%d frames)", frames)
	for i in 0 ..< g_links.n do testing.expect_value(t, g_links.list[i].grow, f32(1))

	// A dragged tile takes its lines with it.
	before := g_canvas.tiles[canvas_tile_of(3)].r
	s3 := canvas_rect_w2s(g_canvas.cam, sheet, before)
	px, py := s3.x + s3.w * 0.5, s3.y + s3.h * 0.5
	for e in ([]Event{{kind = .Mouse_Down, x = px, y = py}, {kind = .Mouse_Move, x = px + 60, y = py}, {kind = .Mouse_Move, x = px + 120, y = py + 30}}) do _ = canvas_event(app, e, fr)
	p0a, _, _, p3a := canvas_link_route(g_canvas.tiles[canvas_tile_of(2)].r, g_canvas.tiles[canvas_tile_of(3)].r)
	moved := g_canvas.tiles[canvas_tile_of(3)].r
	testing.expect(t, moved.x > before.x)
	testing.expect(t, near(p3a.x, moved.x + moved.w * 0.5, 0.01) || near(p3a.y, moved.y + moved.h * 0.5, 0.01), "the line ends on the moved tile")
	_ = p0a
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = px + 120, y = py + 30}, fr)
}

@(private = "file")
tile_center :: proc(ai: int) -> (x, y: f32) {
	r := canvas_rect_w2s(g_canvas.cam, g_canvas.fr.vp, g_canvas.tiles[canvas_tile_of(ai)].r)
	return r.x + r.w * 0.5, r.y + r.h * 0.5
}

@(private = "file")
has_item :: proc(items: []Ctx_Menu_Item, act: Ctx_Action, label := "") -> bool {
	for it in items do if it.action == act && (len(label) == 0 || it.label == label) do return true
	return false
}

@(test)
canvas_menu_and_selection_act_like_the_sidebar :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	defer {for s in g_canvas.collapsed do delete(s); clear(&g_canvas.collapsed)}
	app := canvas_test_app()
	defer free(app)
	defer sbsel_clear(app)
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	app.active_agent = 1
	testing.expect(t, canvas_open_here(app, fr))
	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, sheet, 48, 1)
	for canvas_tick(app, 1.0 / 120) {}
	items: [CTX_MENU_MAX]Ctx_Menu_Item

	// ⌘A, ⌫: five or more ask first, and nothing has moved until that is answered.
	_ = canvas_event(app, Event{kind = .Key_Down, key = .A, mods = MOD_CMD}, fr)
	testing.expect_value(t, canvas_sel_count(app), 6)
	_ = canvas_event(app, Event{kind = .Key_Down, key = .Backspace}, fr)
	testing.expect(t, sbc_confirm_on_top(app) && app.sbc.settle && app.sbc.ids_n == 6)
	for ai in 0 ..< 6 do testing.expectf(t, !sbg_settled_now(app, ai), "%d still there", ai)
	testing.expect(t, sbc_confirm_key(app, Event{kind = .Key_Down, key = .Escape}))
	testing.expect(t, !sbc_confirm_on_top(app))
	testing.expect_value(t, canvas_sel_count(app), 6)
	sbsel_clear(app)

	// ⇧-click adds a tile to the selection (and takes it out again); nothing lands.
	x, y := tile_center(3)
	for _ in 0 ..< 3 {
		_ = canvas_event(app, Event{kind = .Mouse_Down, x = x, y = y, mods = MOD_SHIFT}, fr)
		_ = canvas_event(app, Event{kind = .Mouse_Up, x = x, y = y, mods = MOD_SHIFT}, fr)
	}
	testing.expect(t, !canvas_flying(), "a ⇧-click does not fly")
	testing.expect(t, sbsel_has(app, "t-canvas-3") && app.sbsel.count == 1)
	for ai in ([]int{1, 4}) {
		x, y = tile_center(ai)
		_ = canvas_event(app, Event{kind = .Mouse_Down, x = x, y = y, mods = MOD_SHIFT}, fr)
		_ = canvas_event(app, Event{kind = .Mouse_Up, x = x, y = y, mods = MOD_SHIFT}, fr)
	}
	testing.expect_value(t, canvas_sel_count(app), 3)

	// Right-click on one of them: the sidebar's bulk menu for all three.
	x, y = tile_center(3)
	testing.expect(t, canvas_event(app, Event{kind = .Right_Mouse_Down, x = x, y = y}, fr))
	testing.expect(t, canvas_take_menu(), "a menu was asked for")
	testing.expect_value(t, app.ctx_menu.target_kind, Ctx_Target_Kind.Agent)
	n := build_ctx_menu_items(app, &items)
	testing.expect(t, has_item(items[:n], .Settle_Session, "Settle 3 sessions"))
	testing.expect(t, has_item(items[:n], .Close_Session, "Close 3 sessions"))

	// ⌘K offers the same items, by name.
	cmds: [48]Cmd_Entry
	app.ctx_menu = {}
	app.sbsel.ctx_bulk = false
	cn := canvas_cmd_append(app, "settle", &cmds, 0)
	testing.expect(t, cn == 1 && cmds[0].kind == .Canvas_Action && cmds[0].label == "Settle 3 sessions")

	// Settling them from the menu: they leave the plane and fade where they were; nothing else moves.
	before: [8]Rect
	for i in 0 ..< g_canvas.n do before[g_canvas.tiles[i].agent] = g_canvas.tiles[i].r
	x, y = tile_center(3)
	_ = canvas_event(app, Event{kind = .Right_Mouse_Down, x = x, y = y}, fr)
	_ = canvas_take_menu()
	n = build_ctx_menu_items(app, &items)
	execute_ctx_action(app, .Settle_Session)
	for ai in ([]int{1, 3, 4}) do testing.expectf(t, sbg_settled_now(app, ai), "%d settled", ai)
	testing.expect_value(t, app.sbsel.count, 0)
	sbg_ensure(app, {})
	_ = canvas_tick(app, 1.0 / 120)
	testing.expect_value(t, g_canvas.n, 3)
	testing.expect_value(t, g_canvas.nghost, 3)
	for i in 0 ..< g_canvas.n do testing.expect_value(t, g_canvas.tiles[i].r, before[g_canvas.tiles[i].agent])
	testing.expect(t, g_canvas.open && !canvas_flying(), "the camera stays")
	frames := 0
	for canvas_tick(app, 1.0 / 120) && frames < 600 do frames += 1
	testing.expectf(t, frames > 20 && frames < 40, "the gaps fade in a quarter second (%d frames)", frames)
	testing.expect_value(t, g_canvas.nghost, 0)

	// A single tile's menu is its row's menu.
	x, y = tile_center(5)
	_ = canvas_event(app, Event{kind = .Right_Mouse_Down, x = x, y = y}, fr)
	_ = canvas_take_menu()
	testing.expect_value(t, app.ctx_menu.target_idx, 5)
	n = build_ctx_menu_items(app, &items)
	testing.expect(t, has_item(items[:n], .Rename_Session) && has_item(items[:n], .Settle_Session, "Settle") && has_item(items[:n], .Close_Session, "Close session"))
	app.ctx_menu = {}

	// ⇧-drag over open water selects what the rectangle touches.
	b := canvas_rect_w2s(g_canvas.cam, sheet, g_canvas.bounds)
	sx, sy := b.x + b.w + 10, b.y + b.h + 10
	testing.expect_value(t, canvas_hit(sx, sy), -1)
	ex, ey := tile_center(5)
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = sx, y = sy, mods = MOD_SHIFT}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = (sx + ex) * 0.5, y = (sy + ey) * 0.5, mods = MOD_SHIFT}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Move, x = ex, y = ey, mods = MOD_SHIFT}, fr)
	testing.expect(t, canvas_lassoing())
	lr := Rect{min(sx, ex), min(sy, ey), abs(ex - sx), abs(ey - sy)}
	want := 0
	for i in 0 ..< g_canvas.n {
		hit := rect_intersect(canvas_rect_w2s(g_canvas.cam, sheet, g_canvas.tiles[i].r), lr)
		on := hit.w > 0 && hit.h > 0
		if on do want += 1
		testing.expect_value(t, canvas_tile_selected(app, i), on)
	}
	testing.expect(t, want >= 1)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = ex, y = ey, mods = MOD_SHIFT}, fr)
	testing.expect(t, !canvas_lassoing() && g_canvas.open && !canvas_flying())
	// Esc clears the selection before it leaves the canvas.
	_ = canvas_event(app, Event{kind = .Key_Down, key = .Escape}, fr)
	testing.expect_value(t, app.sbsel.count, 0)
	testing.expect(t, g_canvas.open)

	// ⌫ settles the chosen tile.
	g_canvas.cam = canvas_cam_fit(g_canvas.bounds, sheet, 48, 1)
	x, y = tile_center(0)
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = x, y = y, mods = MOD_SHIFT}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = x, y = y, mods = MOD_SHIFT}, fr)
	_ = canvas_event(app, Event{kind = .Key_Down, key = .Backspace}, fr)
	testing.expect(t, sbg_settled_now(app, 0))

	// An island's menu: a new session there, settle what is done, collapse.
	sbg_ensure(app, {})
	for i := 0; canvas_tick(app, 1.0 / 120) && i < 600; i += 1 {}
	wi := -1
	for ii in 0 ..< g_canvas.ni do if g_canvas.islands[ii].group == 1 do wi = ii
	testing.expect(t, wi >= 0)
	nr, _ := canvas_isle_name_rect(app, wi)
	_ = canvas_event(app, Event{kind = .Right_Mouse_Down, x = nr.x + 4, y = nr.y + nr.h * 0.5}, fr)
	testing.expect(t, canvas_take_menu())
	testing.expect_value(t, app.ctx_menu.target_kind, Ctx_Target_Kind.Island)
	testing.expect_value(t, app.ctx_menu.target_idx, 1)
	n = build_ctx_menu_items(app, &items)
	testing.expect(t, has_item(items[:n], .New_Session) && has_item(items[:n], .Settle_Done, "Settle all done") && has_item(items[:n], .Collapse_Island, "Collapse"))
	web := 0
	for i in 0 ..< g_canvas.n do if g_canvas.tiles[i].group == 1 do web += 1
	keep_r := g_canvas.tiles[canvas_tile_of(2)].r
	execute_ctx_action(app, .Collapse_Island)
	_ = canvas_tick(app, 1.0 / 120)
	for i in 0 ..< g_canvas.n do testing.expect(t, g_canvas.tiles[i].group != 1, "a collapsed island shows only its name")
	testing.expectf(t, g_canvas.nghost == web, "ghosts %v web %d n %d", g_canvas.ghosts[:g_canvas.nghost], web, g_canvas.n)
	testing.expect_value(t, g_canvas.tiles[canvas_tile_of(2)].r, keep_r)
	sb := strings.builder_make(context.temp_allocator)
	canvas_write_json(app, &sb)
	testing.expect(t, strings.contains(strings.to_string(sb), `"collapsed":["/tmp/canvas-web"]`), strings.to_string(sb))
	// Its name opens it again.
	nr, _ = canvas_isle_name_rect(app, wi)
	_ = canvas_event(app, Event{kind = .Mouse_Down, x = nr.x + 4, y = nr.y + nr.h * 0.5}, fr)
	_ = canvas_event(app, Event{kind = .Mouse_Up, x = nr.x + 4, y = nr.y + nr.h * 0.5}, fr)
	_ = canvas_tick(app, 1.0 / 120)
	web2 := 0
	for i in 0 ..< g_canvas.n do if g_canvas.tiles[i].group == 1 do web2 += 1
	testing.expect_value(t, web2, web)

	// A session made active by an action here is not flown to.
	g_canvas.quiet = true
	app.active_agent = 2
	_ = canvas_tick(app, 1.0 / 120)
	testing.expect(t, g_canvas.open && !canvas_flying(), "the camera stays")
}

// The session drawn small on its tile hands its loaders to Core Animation (ca_marks.odin) by index
// into the frame's quads. canvas_place_live drops and compacts those quads; the loaders must follow
// them onto the tile. They used to keep the full-size place and an index that now named another
// quad, or one past the frame: layers over the plane at the session's full size, on every still frame.
@(test)
canvas_live_loaders_follow_their_tile :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	canvas_test_reset()
	defer canvas_test_reset()
	g_ca_marks_force = true
	defer g_ca_marks_force = false
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	app := canvas_test_app()
	defer free(app)
	app.active_agent = 2
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	testing.expect(t, canvas_open_here(app, fr))
	lt := canvas_tile_of(2)
	tr := g_canvas.tiles[lt].r
	g_canvas.cam = canvas_cam_centered(tr.x + tr.w * 0.5, tr.y + tr.h * 0.5, 0.25, fr.vp)
	g_canvas.live_tile = i32(lt)
	sr := canvas_rect_w2s(g_canvas.cam, fr.vp, tr)
	s := sr.w / sheet.w

	quads: [512]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = 512}
	white := Color{1, 1, 1, 1}
	ca_marks_frame_begin()
	// The session: text off to the side (dropped: outside the plane), then a loader and a dot.
	draw_rect(&dl, Rect{-5000, 400, 20, 20}, white)
	draw_rect(&dl, Rect{-5000, 440, 20, 20}, white)
	draw_matrix_loader(&dl, 700, 500, 0, white)
	q0 := dl.count
	draw_rect(&dl, Rect{760, 497, 6, 6}, white, 3)
	ca_sprite_record(&dl, q0, 9, TYPING_DOT_S, ca_curve_typing, 30)
	dot0 := g_ca_marks[0].dot
	canvas_place_live(&dl, 0, app)

	testing.expect_value(t, g_ca_mark_count, 1)
	m := g_ca_marks[0]
	testing.expect_value(t, m.q0, 0) // the two dropped quads before it are gone
	testing.expect(t, near(m.cx, sr.x + (700 - sheet.x) * s) && near(m.cy, sr.y + (500 - sheet.y) * s), "the loader is on the tile")
	testing.expect(t, near(m.dot, dot0 * s), "and as small as the tile")
	for qi in m.q0 ..< m.q1 do testing.expect(t, rect_contains(sr, dl.quads[qi].x, dl.quads[qi].y), "its own quads")

	testing.expect(t, !ca_marks_finish(&dl), "hosted where it is: no frames")
	testing.expect_value(t, g_ca_mark_hosted_last, 1)
	testing.expect_value(t, g_ca_sprites_hosted_last, 1)
	dot := dl.quads[dl.count - 1]
	testing.expect(t, dot.a == 0 && near(dot.x, sr.x + (760 - sheet.x) * s), "the dot it hid is its own, moved")

	// The tile out of view: every quad of the session goes, and nothing is hosted for it.
	ca_marks_frame_begin()
	dl.count = 0
	draw_matrix_loader(&dl, 700, 500, 0, white)
	q0 = dl.count
	draw_rect(&dl, Rect{760, 497, 6, 6}, white, 3)
	ca_sprite_record(&dl, q0, 9, TYPING_DOT_S, ca_curve_typing, 30)
	g_canvas.live_tile = -1
	canvas_place_live(&dl, 0, app)
	testing.expect_value(t, dl.count, 0)
	testing.expect(t, !ca_marks_finish(&dl))
	testing.expect_value(t, g_ca_mark_hosted_last, 0)
	testing.expect_value(t, g_ca_sprites_hosted_last, 0)
}
