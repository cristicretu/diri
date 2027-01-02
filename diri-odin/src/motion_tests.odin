package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Things that move under the pointer or the wheel, through the real app_frame (headless Metal) on the
// made-up sessions of sidebar_close_tests.odin. DIRI_MOTION_PNG=<dir> also writes every frame.

@(private = "file") MT_W :: f32(1100)
@(private = "file") MT_SHORT :: f32(400) // eight sessions scroll
@(private = "file") mt_h: f32

@(private = "file")
mt_frame :: proc(events: ..Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), MT_W, mt_h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
}

@(private = "file")
mt_settle :: proc(n := 40) {for _ in 0 ..< n do mt_frame()}

@(private = "file")
mt_film :: proc(film: string, n: int) {
	if len(g_sc.png) == 0 do return
	_ = os.make_directory_all(fmt.tprintf("%s/%s", g_sc.png, film))
	bg := g_sc.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(fmt.tprintf("%s/%s/%03d.png", g_sc.png, film, n), context.temp_allocator)
	_ = diri_os_headless_render_png(cp, g_sc.qc, MT_W, mt_h, &bg[0])
}

@(private = "file")
mt_geom :: proc() -> Sidebar_Geom {
	lay := compute_shell_layout(MT_W, mt_h, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, mt_h, lay.sidebar_clip_r)
}

@(private = "file")
mt_at :: proc(id: string) -> (x, y: f32) {
	sg := mt_geom()
	r, _ := sidebar_find_agent_rect(&sg, find_agent_idx_by_id(&g_app, id))
	return r.x + 70, r.y + r.h * 0.5
}

// Runs `body` in a window `h` tall, with a scratch HOME and the fixture sessions.
@(private = "file")
mt_run :: proc(t: ^testing.T, name: string, h: f32, body: proc(t: ^testing.T)) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	mt_h = h
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_MOTION_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer {
		g_sc.png = ""
		if has_png do delete(png)
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sb_drag = {}
		g_app.sidebar_scroll = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	g_app.sidebar_scroll = {}
	mt_settle()
	body(t)
}

// Picks session `id` up, carries it by (dx, dy) and lets go.
@(private = "file")
mt_drag :: proc(id: string, dx, dy: f32, film := "", at := 0) {
	x, y := mt_at(id)
	mt_frame(Event{kind = .Mouse_Move, x = x, y = y})
	mt_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	for k in 1 ..= 12 {
		mt_frame(Event{kind = .Mouse_Move, x = x + dx * f32(k) / 12, y = y + dy * f32(k) / 12})
		if len(film) > 0 do mt_film(film, at + k - 1)
	}
	for k in 0 ..< 6 {
		mt_frame(Event{kind = .Mouse_Move, x = x + dx, y = y + dy})
		if len(film) > 0 do mt_film(film, at + 12 + k)
	}
	mt_frame(Event{kind = .Mouse_Up, x = x + dx, y = y + dy})
	if len(film) > 0 do mt_film(film, at + 18)
}

// A row let go above its slot lands in it while the list is scrolled under it: the way there, measured
// in the list, is the one it takes when nothing scrolls.
@(test)
test_a_settling_row_rides_the_scroll :: proc(t: ^testing.T) {
	mt_run(t, "motion-settle", MT_SHORT, proc(t: ^testing.T) {
		gaps: [2][24]f32 // how far above its slot, still and scrolling
		for scrolling, pass in ([2]bool{false, true}) {
			g_app.sidebar_scroll.offset = 0
			mt_settle()
			mt_drag("s-a", 0, -70, scrolling ? "settle" : "")
			testing.expect(t, sb_drag_settling(&g_app.sb_drag), "on its way to its slot")
			sg := mt_geom()
			testing.expect(t, sg.content_h - sg.list_vp_r.h > 60, "the list scrolls")
			idx := g_app.sb_drag.src_idx
			mx, my := sg.list_vp_r.x + 60, sg.list_vp_r.y + sg.list_vp_r.h * 0.5
			for i in 0 ..< len(gaps[0]) {
				if scrolling && i < 5 {
					mt_frame(Event{kind = .Scroll, x = mx, y = my, dy = -12})
				} else {
					mt_frame()
				}
				if scrolling do mt_film("settle", 19 + i)
				if !sb_drag_settling(&g_app.sb_drag) do continue
				sg = mt_geom()
				r, ok := sidebar_find_agent_rect(&sg, idx)
				testing.expect(t, ok)
				gaps[pass][i] = r.y - g_app.sb_drag.cur_y
			}
			testing.expect(t, g_app.sb_drag.phase == nil, "it has landed")
		}
		testing.expect_value(t, g_app.sidebar_scroll.offset, 60)
		testing.expectf(t, gaps[0][0] > 15, "it has some way to go: %v", gaps[0])
		for g, i in gaps[0] do testing.expectf(t, abs(g - gaps[1][i]) < 0.6, "frame %d: %v from its slot, not %v", i, gaps[1][i], g)
	})
}

// The dot in hand is exactly under the pointer in every frame, and over every other dot.
@(test)
test_theme_dot_stays_under_the_pointer :: proc(t: ^testing.T) {
	mt_run(t, "motion-theme", 760, proc(t: ^testing.T) {
		defer {
			g_te.open = false
			g_te.drag_pt = -1
			g_themes.preview_on = false
			themes_bump()
		}
		theme_editor_open(&g_app, -1)
		g_te.seed.count = 3
		g_te.seed.pts[0] = {0.5, 0.45}
		g_te.seed.harmony, g_te.seed.mirror = .Analogous, false
		theme_harmony_apply(&g_te.seed)
		mt_settle()
		g := te_geom(MT_W, mt_h, g_app.locale, false)
		at := g_te.seed.pts[2]
		x0, y0 := g.canvas.x + at[0] * g.canvas.w, g.canvas.y + at[1] * g.canvas.h
		mt_frame(Event{kind = .Mouse_Move, x = x0, y = y0}, Event{kind = .Mouse_Down, x = x0, y = y0, key = Key_Code(1)})
		testing.expect_value(t, g_te.drag_pt, 2)
		ends := [4][2]f32{{x0, y0}, {g.canvas.x + 0.92 * g.canvas.w, y0}, {g.canvas.x + 0.5 * g.canvas.w + 5, g.canvas.y + 0.45 * g.canvas.h + 4}, {}}
		ends[3] = ends[2] // out to the right, back over the accent dot, and held there
		n := 0
		x, y := x0, y0
		for leg in 0 ..< 3 do for k in 1 ..= 14 {
			u := f32(k) / 14
			x, y = ends[leg].x + (ends[leg + 1].x - ends[leg].x) * u, ends[leg].y + (ends[leg + 1].y - ends[leg].y) * u
			mt_frame(Event{kind = .Mouse_Move, x = x, y = y})
			dx, dy := g.canvas.x + g_te.dot_x[2].value * g.canvas.w, g.canvas.y + g_te.dot_y[2].value * g.canvas.h
			testing.expectf(t, abs(dx - x) < 0.05 && abs(dy - y) < 0.05, "move %d: the dot is %v, %v from the pointer", n, dx - x, dy - y)
			mt_film("theme", n)
			n += 1
		}
		mt_frame(Event{kind = .Mouse_Up, x = x, y = y})
		for _ in 0 ..< 18 {
			mt_film("theme", n)
			n += 1
			mt_frame()
		}
		mt_settle()
	})
}

// The next row picked up while one is still landing: the first goes on to its slot, under the second.
@(test)
test_picking_up_another_row_lets_the_first_land :: proc(t: ^testing.T) {
	mt_run(t, "motion-second", MT_SHORT, proc(t: ^testing.T) {
		mt_drag("s-a", 0, -70)
		a := g_app.sb_drag.src_idx
		mt_frame()
		was := g_app.sb_drag.phase.(Sidebar_Drag_Settling).y_sp
		x, y := mt_at("s-c")
		mt_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, Event{kind = .Mouse_Move, x = x, y = y + 12})
		first, second := &g_app.sb_settle, &g_app.sb_drag
		testing.expect(t, sb_drag_active(second) && second.src_idx == find_agent_idx_by_id(&g_app, "s-c"), "the second is in hand")
		testing.expect(t, sb_drag_settling(first) && first.src_idx == a && sb_settling(&g_app, .Agent, a), "the first is still landing")
		now := (first.phase.(Sidebar_Drag_Settling) or_else {}).y_sp
		testing.expectf(t, was.vel != 0 && now.value != was.value && abs(now.target - now.value) < abs(was.target - was.value), "and goes on from where it was: %v, then %v", was, now)
		for _ in 0 ..< 40 do mt_frame()
		testing.expect(t, first.phase == nil, "it has landed")
		testing.expect(t, sb_drag_active(second), "with the second still in hand")
		mt_frame(Event{kind = .Mouse_Up, x = x, y = y + 12})
		mt_settle()
		testing.expect(t, second.phase == nil && first.phase == nil, "nothing left over")
	})
}

// Its project folds up while a row is on its way there: it heads for the project's header instead, and
// the list scrolling meanwhile changes nothing.
@(test)
test_a_settling_row_goes_into_a_folded_project :: proc(t: ^testing.T) {
	mt_run(t, "motion-folded", 300, proc(t: ^testing.T) {
		// Scroll past the space row so s-c starts inside this short viewport.
		g_app.sidebar_scroll.offset = 24 + size_metrics(g_app.size_tier).row_h + 14
		mt_settle()
		mt_drag("s-c", 0, -20)
		testing.expect(t, sb_drag_settling(&g_app.sb_drag))
		g_app.groups[0].collapsed = true
		sbg_mark_dirty(&g_app, false)
		mt_frame()
		seen := 0
		for i in 0 ..< 4 {
			mt_frame(Event{kind = .Scroll, x = 100, y = 150, dy = 6})
			if !sb_drag_settling(&g_app.sb_drag) do break
			sg := mt_geom()
			want := sg.group_hdr_r[0].y + g_app.sidebar_scroll.offset
			testing.expectf(t, abs(g_app.sb_drag.phase.(Sidebar_Drag_Settling).y_sp.target - want) < 0.5, "frame %d: heading for %v, the header is at %v", i, g_app.sb_drag.phase.(Sidebar_Drag_Settling).y_sp.target, want)
			seen += 1
		}
		testing.expectf(t, seen >= 2, "it was still on its way for %d frames", seen)
		mt_settle()
		testing.expect(t, g_app.sb_drag.phase == nil)
	})
}

@(test)
test_theme_dots_draw_back_to_front :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_te is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_te
	defer g_te = saved
	order :: proc(drag, put: int) -> (o: [THEME_MAX_POINTS]int, n: int) {
		g_te = Theme_Editor{drag_pt = drag, put_pt = put + 1}
		g_te.seed.count = 3
		n = len(te_dot_order(o[:]))
		return
	}
	for c in ([?]struct {drag, put: int, want: [3]int}{
		{-1, -1, {2, 1, 0}}, // the accent dot over the rest
		{2, -1, {1, 0, 2}},
		{-1, 2, {1, 0, 2}}, // let go: still in front while it glides
		{1, 2, {0, 2, 1}},
		{2, 2, {1, 0, 2}}, // caught again
		{0, -1, {2, 1, 0}},
	}) {
		o, n := order(c.drag, c.put)
		testing.expectf(t, n == 3 && o[0] == c.want[0] && o[1] == c.want[1] && o[2] == c.want[2], "holding %d, let go of %d: %v", c.drag, c.put, o)
	}
}
