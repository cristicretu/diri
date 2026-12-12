package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"

@(private = "file")
near :: proc(a, b: f32, eps: f32 = 1e-3) -> bool {return abs(a - b) <= eps}

@(test)
canvas_semantic_levels :: proc(t: ^testing.T) {
	testing.expect_value(t, canvas_level(0.05), Canvas_Level.Card)
	testing.expect_value(t, canvas_level(CANVAS_Z_CARD - 0.001), Canvas_Level.Card)
	testing.expect_value(t, canvas_level(CANVAS_Z_CARD), Canvas_Level.Mini)
	testing.expect_value(t, canvas_level(0.9), Canvas_Level.Mini)
	testing.expect_value(t, canvas_level(1), Canvas_Level.Live)

	// Cards and miniatures crossfade around the threshold, and only there.
	testing.expect_value(t, canvas_mini_alpha(0.1), f32(0))
	testing.expect_value(t, canvas_mini_alpha(0.5), f32(1))
	testing.expect(t, near(canvas_mini_alpha(CANVAS_Z_CARD), 0.5))
	prev: f32 = -1
	for z := f32(0.1); z < 0.3; z += 0.005 {
		a := canvas_mini_alpha(z)
		testing.expect(t, a >= prev, "the miniature only fades in as you zoom in")
		prev = a
	}

	// 13.5 pt text is read at 0.45 and drawn as lines at 0.3.
	testing.expect(t, canvas_text_legible(0.45, 13.5))
	testing.expect(t, !canvas_text_legible(0.3, 13.5))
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
		testing.expect(t, near(c2.z, cam.z * f))
	}
	// Clamped at both ends, the anchor still holds.
	c3 := canvas_zoom_about(cam, vp, sx, sy, 100, 0.02, 1)
	testing.expect_value(t, c3.z, f32(1))
	ax, ay := canvas_w2s(c3, vp, wx, wy)
	testing.expect(t, near(ax, sx) && near(ay, sy))
	c4 := canvas_zoom_about(cam, vp, sx, sy, 0.0001, 0.02, 1)
	testing.expect_value(t, c4.z, f32(0.02))
}

@(test)
canvas_tile_at_zoom_one_is_the_sheet :: proc(t: ^testing.T) {
	vp := Rect{260, 10, 1000, 780}
	tile := Rect{2160, 1730.4, 1000, 780}
	cam := canvas_cam_on_tile(tile, vp)
	testing.expect(t, near(cam.z, 1))
	sr := canvas_rect_w2s(cam, vp, tile)
	testing.expect(t, near(sr.x, vp.x) && near(sr.y, vp.y) && near(sr.w, vp.w) && near(sr.h, vp.h))
}

@(test)
canvas_flight_is_one_zoom :: proc(t: ^testing.T) {
	vp := Rect{0, 0, 1000, 700}
	tile := Rect{3240, 1624, 1000, 700}
	a := canvas_cam_fit(Rect{0, 0, 9000, 6000}, vp, 48, 0.7)
	b := canvas_cam_on_tile(tile, vp)
	testing.expect_value(t, canvas_cam_lerp(a, b, 0), a)
	testing.expect_value(t, canvas_cam_lerp(a, b, 1), b)
	// The point both cameras show at the same place never moves on screen during the flight.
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
	// The tile grows into the sheet without ever leaving it behind: its screen rect only grows.
	prev_w: f32 = 0
	for i in 0 ..= 20 {
		sr := canvas_rect_w2s(canvas_cam_lerp(a, b, canvas_ease(f32(i) / 20)), vp, tile)
		testing.expect(t, sr.w >= prev_w - 1e-3)
		prev_w = sr.w
	}
	// A pure pan (same zoom) slides in a straight line.
	p := canvas_cam_lerp(Canvas_Cam{0, 0, 0.3}, Canvas_Cam{100, 50, 0.3}, 0.5)
	testing.expect(t, near(p.x, 50) && near(p.y, 25) && near(p.z, 0.3))
	testing.expect_value(t, canvas_ease(0), f32(0))
	testing.expect_value(t, canvas_ease(1), f32(1))
}

@(private = "file")
overlaps :: proc(a, b: Rect) -> bool {
	return a.x < b.x + b.w - 0.01 && b.x < a.x + a.w - 0.01 && a.y < b.y + b.h - 0.01 && b.y < a.y + a.h - 0.01
}

@(private = "file")
inside :: proc(a, b: Rect) -> bool {
	return a.x >= b.x - 0.01 && a.y >= b.y - 0.01 && a.x + a.w <= b.x + b.w + 0.01 && a.y + a.h <= b.y + b.h + 0.01
}

@(test)
canvas_pack_groups_by_project :: proc(t: ^testing.T) {
	tw, th: f32 = 1000, 700
	counts := []int{3, 0, 12, 1, 7, 5, 2, 9, 4, 5}
	total := 0
	for n in counts do total += n
	blocks := make([]Rect, len(counts), context.temp_allocator)
	tiles := make([]Rect, total, context.temp_allocator)
	defer free_all(context.temp_allocator)
	b := canvas_pack(counts, tw, th, blocks, tiles)

	testing.expect_value(t, blocks[1], Rect{}) // a project with nothing listed takes no room
	ti := 0
	for n, bi in counts {
		cols := canvas_block_cols(n)
		for k in 0 ..< n {
			r := tiles[ti + k]
			testing.expect(t, r.w == tw && r.h == th, "every tile is a sheet")
			testing.expect(t, inside(r, blocks[bi]), "tiles stay in their project's block")
			testing.expect(t, inside(r, b))
			if k > 0 && k % cols != 0 { // next to its left neighbour, one gap apart
				testing.expect(t, near(r.x - (tiles[ti + k - 1].x + tw), tw * CANVAS_GAP_X))
			}
		}
		if n > 0 {
			rows := (n + cols - 1) / cols
			testing.expect(t, cols >= rows && cols - rows <= 1, "a project is a near-square grid")
		}
		ti += n
	}
	for i in 0 ..< len(tiles) do for j in i + 1 ..< len(tiles) {
		testing.expect(t, !overlaps(tiles[i], tiles[j]), "tiles never overlap")
	}
	for i in 0 ..< len(blocks) do for j in i + 1 ..< len(blocks) {
		if blocks[i].w > 0 && blocks[j].w > 0 do testing.expect(t, !overlaps(blocks[i], blocks[j]), "projects never overlap")
	}
	// The plane has about the window's shape, so everything fits at a useful zoom.
	shape := (b.w / b.h) / (tw / th)
	testing.expectf(t, shape > 0.5 && shape < 2.2, "plane shape %v", shape)
	// 52 sessions in 10 projects fit a 1000 x 700 sheet with cards wide enough for a status and a name.
	fit := canvas_cam_fit(b, Rect{0, 0, tw, th}, 48, 1)
	testing.expectf(t, fit.z * tw >= 75, "a card is %v points wide at fit", fit.z * tw)

	// One session: one tile at the origin.
	one := []int{1}
	bl: [1]Rect
	tl: [1]Rect
	b1 := canvas_pack(one, tw, th, bl[:], tl[:])
	testing.expect_value(t, tl[0], Rect{0, 0, tw, th})
	testing.expect_value(t, b1, Rect{0, 0, tw, th})
}

@(test)
canvas_arrow_keys_follow_rows_and_columns :: proc(t: ^testing.T) {
	// 3 x 2 grid
	g := []Rect{
		{0, 0, 10, 10}, {20, 0, 10, 10}, {40, 0, 10, 10},
		{0, 20, 10, 10}, {20, 20, 10, 10}, {40, 20, 10, 10},
	}
	testing.expect_value(t, canvas_neighbor(g, 0, 1, 0), 1)
	testing.expect_value(t, canvas_neighbor(g, 1, 1, 0), 2)
	testing.expect_value(t, canvas_neighbor(g, 2, 1, 0), -1) // the edge stays put
	testing.expect_value(t, canvas_neighbor(g, 1, 0, 1), 4)
	testing.expect_value(t, canvas_neighbor(g, 5, -1, 0), 4)
	testing.expect_value(t, canvas_neighbor(g, 4, 0, -1), 1)
	testing.expect_value(t, canvas_neighbor(g, -1, 1, 0), 0)
}

@(test)
canvas_small_text_becomes_lines :: proc(t: ^testing.T) {
	src := make([dynamic]Quad, context.temp_allocator)
	defer free_all(context.temp_allocator)
	append(&src, Quad{x = 0, y = 0, w = 100, h = 40, a = 1}) // a bubble
	for i in 0 ..< 12 { // "hello world!" on one line
		append(&src, Quad{kind = 1, x = 10 + f32(i) * 7, y = 10, w = 6, h = 10, r = 1, g = 1, b = 1, a = 1})
	}
	for i in 0 ..< 5 { // next line
		append(&src, Quad{kind = 1, x = 10 + f32(i) * 7, y = 30, w = 6, h = 10, r = 1, g = 1, b = 1, a = 1})
	}
	append(&src, Quad{kind = 1, x = 200, y = 30, w = 6, h = 10, r = 1, a = 1}) // other colour, far away
	out := make([dynamic]Quad, context.temp_allocator)
	canvas_lines_from_glyphs(src[:], &out)
	testing.expect_value(t, len(out), 4)
	testing.expect_value(t, out[0].kind, f32(0))
	testing.expect(t, out[1].kind == 0 && near(out[1].x, 10) && near(out[1].x + out[1].w, 10 + 11 * 7 + 6), "one bar per line")
	testing.expect(t, out[1].h < 10 && out[1].a < 1, "a bar is thinner and quieter than the text")
	testing.expect(t, near(out[2].y + out[2].h * 0.5, 35))
	testing.expect(t, out[3].r == 1 && out[3].g == 0)
}

// ── With an app: layout, opening, keys, pinch ─────────────────────────────────

@(private = "file")
canvas_test_app :: proc() -> ^App_State {
	app := new(App_State)
	app.active_agent = -1
	app.group_count = 2
	names := [2]string{"api", "web"}
	for g in 0 ..< 2 {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], names[g])
		app.groups[g].path_len = copy(app.groups[g].path_buf[:], fmt.tprintf("/tmp/canvas-%s", names[g]))
	}
	// 0: no project; 1..3: api; 4..5: web; 6: archived (not on the canvas)
	groups := [7]int{-1, 0, 0, 0, 1, 1, 1}
	app.agent_count = 7
	for i in 0 ..< 7 {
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

@(test)
canvas_open_zoom_out_and_back :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	home := test_home_save()
	defer test_home_restore(home)
	scratch := fmt.aprintf("%s/diri-canvas-test-%d", os.get_env("TMPDIR", context.temp_allocator), os.get_pid())
	defer delete(scratch)
	_ = os.make_directory(scratch)
	os.set_env("HOME", scratch)
	defer free_all(context.temp_allocator)
	defer canvas_close()
	canvas_close()
	g_canvas.has_saved = false

	app := canvas_test_app()
	defer free(app)
	sheet := Rect{260, 10, 1000, 780}
	fr := canvas_frame_make(sheet, Rect{0, 0, 250, 800}, 1270, 800, 40, 30, 300)
	testing.expect(t, near(fr.area.x, 250) && near(fr.area.w, 1020), "the plane fills the window beside the sidebar")

	canvas_layout_ensure(app, sheet)
	testing.expect_value(t, g_canvas.n, 6) // the archived session is put away, not on the plane
	testing.expect_value(t, g_canvas.nb, 3)
	testing.expect_value(t, g_canvas.blocks[0].group, i32(-1)) // no project first, as in the sidebar
	testing.expect_value(t, g_canvas.blocks[1].group, i32(0))
	testing.expect_value(t, g_canvas.blocks[2].group, i32(1))
	for i in 0 ..< g_canvas.n {
		ti := &g_canvas.tiles[i]
		testing.expect_value(t, ti.group, i32(app.agents[ti.agent].group))
		testing.expect(t, inside(ti.r, g_canvas.blocks[ti.group + 1].r))
	}

	// Opening puts the session's tile exactly over the sheet.
	app.active_agent = 2
	testing.expect(t, canvas_open_here(app, fr))
	t2 := canvas_tile_of(2)
	sr := canvas_rect_w2s(g_canvas.cam, sheet, g_canvas.tiles[t2].r)
	testing.expect(t, near(sr.x, sheet.x) && near(sr.w, sheet.w) && near(sr.h, sheet.h))

	// ⌥⌘- flies out to the overview zoom; nothing else asks for frames once it is there.
	canvas_close()
	canvas_key(app, .Out, fr)
	testing.expect(t, g_canvas.open, "the key opens it")
	frames := 0
	for canvas_tick(app, 1.0 / 120) do frames += 1
	testing.expect(t, frames > 20 && frames < 60, "about a third of a second")
	testing.expectf(t, near(g_canvas.cam.z, CANVAS_Z_FIRST), "z %v", g_canvas.cam.z)
	testing.expect(t, !canvas_tick(app, 1.0 / 120), "idle: no frames")
	testing.expect(t, g_canvas.open)

	// Arrow keys move the selection along the grid; Esc flies back into where you came from.
	right := Event{kind = .Key_Down, key = .Right}
	testing.expect(t, canvas_event(app, right, fr))
	testing.expect_value(t, string(g_canvas.sel_id[:g_canvas.sel_len]), "t-canvas-2") // the right edge
	left := Event{kind = .Key_Down, key = .Left}
	testing.expect(t, canvas_event(app, left, fr))
	testing.expect_value(t, string(g_canvas.sel_id[:g_canvas.sel_len]), "t-canvas-1")
	typed := Event{kind = .Text, text_len = 1}
	typed.text[0] = 'x'
	testing.expect(t, canvas_event(app, typed, fr), "typing on the canvas goes nowhere")
	esc := Event{kind = .Key_Down, key = .Escape}
	testing.expect(t, canvas_event(app, esc, fr))
	for canvas_tick(app, 1.0 / 120) {}
	testing.expect(t, !g_canvas.open, "landed")
	testing.expect_value(t, app.active_agent, 2)
	testing.expect(t, g_canvas.has_saved && near(g_canvas.saved.z, CANVAS_Z_FIRST), "the overview is remembered")
	testing.expect_value(t, len(g_canvas.minis), 0) // everything is let go

	// Pinch out a little and let go: back into the session.
	pinch := Event{kind = .Magnify, x = 700, y = 400, dx = -0.1, key = Key_Code(CANVAS_MAG_BEGAN)}
	testing.expect(t, canvas_event(app, pinch, fr))
	testing.expect(t, g_canvas.open && g_canvas.cam.z < 1)
	pinch.key = Key_Code(CANVAS_MAG_ENDED)
	pinch.dx = 0
	_ = canvas_event(app, pinch, fr)
	for canvas_tick(app, 1.0 / 120) {}
	testing.expect(t, !g_canvas.open, "a small pinch springs back")

	// Pinch out far and let go: the canvas stays; pinch back in over another tile and it opens.
	pinch = Event{kind = .Magnify, x = 700, y = 400, dx = -0.5, key = Key_Code(CANVAS_MAG_BEGAN)}
	_ = canvas_event(app, pinch, fr)
	for _ in 0 ..< 3 {
		pinch.key = Key_Code(2)
		_ = canvas_event(app, pinch, fr)
	}
	pinch.key = Key_Code(CANVAS_MAG_ENDED)
	pinch.dx = 0
	_ = canvas_event(app, pinch, fr)
	testing.expect(t, g_canvas.open && !g_canvas.anim, "far out it stays")
	testing.expect(t, g_canvas.cam.z < CANVAS_Z_LAND)

	// Pinching in on a session never opens the canvas.
	canvas_close()
	pin := Event{kind = .Magnify, x = 700, y = 400, dx = 0.2, key = Key_Code(CANVAS_MAG_BEGAN)}
	testing.expect(t, canvas_event(app, pin, fr))
	testing.expect(t, !g_canvas.open)

	// Remembered view survives a relaunch through layout.json.
	g_canvas.saved = Canvas_Cam{1.5, -0.25, 0.3}
	g_canvas.has_saved = true
	sig := canvas_saved_sig()
	g_canvas.has_saved = false
	canvas_set_saved(1.5, -0.25, 0.3)
	testing.expect_value(t, canvas_saved_sig(), sig)
	canvas_set_saved(0, 0, math.nan_f32()) // a broken file changes nothing
	testing.expect(t, near(g_canvas.saved.z, 0.3))
}
