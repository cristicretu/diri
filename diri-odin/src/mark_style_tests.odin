package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// PNGs of working rows in the sidebar, drawn by the app's own code (made-up sessions):
//   odin test ... -define:MARK_PNG_OUT=<dir> -define:MARK_PNG_SCALE=1|2 -define:MARK_PNG_TAG=after
MARK_PNG_OUT :: #config(MARK_PNG_OUT, "")
MARK_PNG_SCALE :: #config(MARK_PNG_SCALE, 2)
MARK_PNG_TAG :: #config(MARK_PNG_TAG, "after")

@(private = "file")
mk_app :: proc(tier: Size_Tier) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.size_tier = tier
	app.sidebar_open = true
	app.sidebar_side = .Left
	app.sidebar_width = 260
	app.group_count = 1
	app.groups[0].name_len = copy(app.groups[0].name_buf[:], "lantern")
	titles := [6]string{"Cache the tile renderer", "Retry uploads that time out without losing their place", "Export to CSV", "Trim the bundle", "Draft release notes", "Profile cold start"}
	now := diri_now_unix()
	for title, i in titles {
		app.agents[i] = Agent_Thread{group = 0, term_slot = -1, browser_slot = -1, note_slot = -1, sort_ts = now - i64(i) * 4000, is_thinking = i < 3}
		a := &app.agents[i]
		a.id_len = copy(a.id_buf[:], fmt.tprintf("mk-%d", i))
		a.title_len = copy(a.title_buf[:], title)
	}
	app.agents[4].has_reply = true
	app.agent_count = len(titles)
	app.active_agent = 0
	app.prev_active_agent = -1
	return app
}

@(private = "file")
mk_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(test)
test_mark_png_sidebar :: proc(t: ^testing.T) {
	when MARK_PNG_OUT == "" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	W, H :: f32(300), f32(340)
	testing.expect(t, diri_os_headless_init(f32(MARK_PNG_SCALE), 1.0), "Metal headless")
	os.make_directory(MARK_PNG_OUT)
	g_loader_clock = 1000.35
	defer g_loader_clock = 0
	for dark in ([2]bool{true, false}) {
		for tier in Size_Tier {
			app := mk_app(tier)
			defer mk_free(app)
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			lay := compute_shell_layout(W, H, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
			sg := compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, H, lay.sidebar_clip_r)
			app.sidebar_scroll.content_h = sg.content_h
			// The pointer rests on the second working row, so one mark is drawn beside its buttons.
			hx, hy := f32(-1), f32(-1)
			for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == 2 do hx, hy = sg.rows[ri].r.x + 80, sg.rows[ri].r.y + sg.rows[ri].r.h * 0.5
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, size_metrics(tier), hx, hy, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/sidebar-%s-%s-%s-%dx.png", MARK_PNG_OUT, MARK_PNG_TAG, dark ? "dark" : "light", tier == .Compact ? "compact" : "default", MARK_PNG_SCALE)
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
		}
	}
}

// Eight moments of each pattern, as draw_working_mark draws them, on the sidebar's colour.
@(test)
test_mark_png_sheet :: proc(t: ^testing.T) {
	when MARK_PNG_OUT == "" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	W, H :: f32(360), f32(236)
	testing.expect(t, diri_os_headless_init(f32(MARK_PNG_SCALE), 1.0), "Metal headless")
	os.make_directory(MARK_PNG_OUT)
	saved := g_mark_pattern
	defer {
		g_mark_pattern = saved
		g_loader_clock = 0
	}
	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		for p in Mark_Pattern {
			y := 18 + f32(int(p)) * 36
			r := Rect{16, y, 80, 20}
			draw_text_ellipsized(&dl, mark_pattern_name(p, .EN), 16, r, 80, 13, th.text, .Regular)
			g_mark_pattern = p
			for k in 0 ..< 8 {
				g_loader_clock = MARK_PERIOD[p] * (100 + f64(k) / 8)
				draw_working_mark(&dl, 110 + f32(k) * 32, y + 10, 0, th.text_secondary)
			}
		}
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/patterns-%s-%dx.png", MARK_PNG_OUT, dark ? "dark" : "light", MARK_PNG_SCALE)
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
	}
}

@(test)
test_mark_pattern_saved_with_prefs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for want in Mark_Pattern {
		p := store_prefs_default()
		defer store_prefs_destroy(&p)
		p.working_mark = want
		sb := strings.builder_make(context.temp_allocator)
		json_write_prefs(&sb, &p)
		v, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		q := store_prefs_default()
		defer store_prefs_destroy(&q)
		q.working_mark = .Rain // what was there before is replaced, the default included
		store_prefs_from_json(v.(json.Object), &q)
		testing.expect_value(t, q.working_mark, want)
	}
}

// Reduce Motion: the mark holds still, and neither frames nor Core Animation run it.
@(test)
test_mark_still_under_reduce_motion :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_ca_marks_force = true
	g_marks_still = true
	defer {
		g_ca_marks_force = false
		g_marks_still = false
		g_loader_clock = 0
	}
	quads: [2][16]Quad
	for k in 0 ..< 2 {
		dl := Draw_List{quads = raw_data(quads[k][:]), cap = 16}
		g_loader_clock = 500 + f64(k) * 0.37
		ca_marks_frame_begin()
		draw_working_mark(&dl, 50, 50, 0, Color{1, 1, 1, 1})
		testing.expect(t, !ca_marks_finish(&dl), "no frames asked for")
		testing.expect_value(t, g_ca_mark_hosted_last, 0)
		testing.expect_value(t, dl.count, 9)
	}
	for i in 0 ..< 9 do testing.expect_value(t, quads[0][i].a, quads[1][i].a)
}
