package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Working spinners hosted by Core Animation must sit in their row's status slot, through the real
// platform layer tree (a DiriMetalView outside any window), in every situation that moves rows.

@(private = "file")
SPIN_W :: f32(1280)
@(private = "file")
SPIN_H :: f32(560)

@(private = "file")
Spin_Frame :: struct {
	r:   Rect,
	key: u64,
}

@(private = "file")
spin_agent :: proc(app: ^App_State, i: int, id: string, group: int, ts: i64, working: bool) {
	app.agents[i] = Agent_Thread{group = group, sort_ts = ts, turn = working ? .Working : .Idle}
	a := &app.agents[i]
	copy(a.id_buf[:], id)
	a.id_len = len(id)
	copy(a.title_buf[:], id)
	a.title_len = len(id)
}

@(private = "file")
spin_app :: proc(n_groups, per_group: int, side: Sidebar_Side) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_side = side
	app.sidebar_width = 280
	app.group_count = n_groups
	now := diri_now_unix()
	names := [6]string{"anara", "diri", "conta", "forge", "notes", "web"}
	for g in 0 ..< n_groups {
		copy(app.groups[g].name_buf[:], names[g])
		app.groups[g].name_len = len(names[g])
	}
	for g in 0 ..< n_groups {
		for k in 0 ..< per_group {
			i := g * per_group + k
			spin_agent(app, i, fmt.tprintf("t%d-%d", g, k), g, now - 40_000 + i64(i) * 60, false)
		}
	}
	app.agent_count = n_groups * per_group
	app.active_agent = -1
	return app
}

@(private = "file")
spin_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(private = "file")
Spin_Result :: struct {
	sg:     Sidebar_Geom,
	frames: [CA_MARKS_MAX]Spin_Frame,
	n:      int,
	builds: i32,
	qc:     i32,
}

// One frame of the sidebar through draw_sidebar_contents and ca_marks_finish, then the platform's
// mark layer frames read back from the layer tree.
@(private = "file")
spin_frame :: proc(app: ^App_State, moving := false) -> (res: Spin_Result) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap}
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(app.size_tier)
	lay := compute_shell_layout(SPIN_W, SPIN_H, app.sidebar_side, app.sidebar_width, 1.0, app.sidebar_side == .Right ? 1.0 : 0.0)
	res.sg = compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, SPIN_H, lay.sidebar_clip_r)
	app.sidebar_scroll.content_h = res.sg.content_h
	draw_rect(&dl, Rect{0, 0, SPIN_W, SPIN_H}, th.surfaces[0], 0)
	ca_marks_frame_begin()
	_, _ = draw_sidebar_contents(&dl, &res.sg, app, &th, sm, -1, -1, false, 0)
	_ = ca_marks_finish(&dl, moving)
	res.qc = dl.count
	xywh: [CA_MARKS_MAX * 4]f32
	keys: [CA_MARKS_MAX]u64
	res.n = int(diri_os_marks_frames(&xywh[0], &keys[0], CA_MARKS_MAX, &res.builds))
	for i in 0 ..< res.n {
		res.frames[i] = Spin_Frame{Rect{xywh[i * 4], xywh[i * 4 + 1], xywh[i * 4 + 2], xywh[i * 4 + 3]}, keys[i]}
	}
	return
}

// Every layer belongs to a working row on screen and sits centred in that row's status slot; every
// working row well inside the viewport has exactly one layer.
@(private = "file")
spin_check :: proc(t: ^testing.T, app: ^App_State, res: ^Spin_Result, what: string, loc := #caller_location) -> (hosted: int) {
	sg := &res.sg
	vp := sg.list_vp_r
	for fi in 0 ..< res.n {
		f := res.frames[fi]
		found := false
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			if row.kind != .Agent do continue
			a := &app.agents[row.agent_idx]
			if ca_mark_key_for(string(a.id_buf[:a.id_len])) != f.key do continue
			found = true
			testing.expectf(t, row_working(a), "%s: layer for %s, which is not working", what, string(a.id_buf[:a.id_len]), loc = loc)
			cx, cy := f.r.x + f.r.w * 0.5, f.r.y + f.r.h * 0.5
			want_cx := row.r.x + row.r.w - SBG_SLOT_DOT_INSET
			want_cy := row.r.y + row.r.h * 0.5
			testing.expectf(t, abs(cx - want_cx) < 0.6 && abs(cy - want_cy) < 0.6,
				"%s: %s spinner at (%.1f, %.1f), its slot is (%.1f, %.1f)", what, string(a.id_buf[:a.id_len]), cx, cy, want_cx, want_cy, loc = loc)
			testing.expectf(t, f.r.y >= vp.y && f.r.y + f.r.h <= vp.y + vp.h, "%s: spinner outside the list viewport", what, loc = loc)
		}
		testing.expectf(t, found, "%s: layer %x matches no listed row", what, f.key, loc = loc)
	}
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || !row_working(&app.agents[row.agent_idx]) do continue
		if row.r.y < vp.y + 40 || row.r.y + row.r.h > vp.y + vp.h - 40 do continue // fade bands: drawn by frames
		a := &app.agents[row.agent_idx]
		key := ca_mark_key_for(string(a.id_buf[:a.id_len]))
		n := 0
		for fi in 0 ..< res.n do if res.frames[fi].key == key do n += 1
		testing.expectf(t, n == 1, "%s: working row %s has %d spinner layers", what, string(a.id_buf[:a.id_len]), n, loc = loc)
	}
	return res.n
}

@(private = "file")
spin_find :: proc(res: ^Spin_Result, key: u64) -> (Rect, bool) {
	for i in 0 ..< res.n do if res.frames[i].key == key do return res.frames[i].r, true
	return {}, false
}

@(test)
test_ca_marks_follow_sidebar_rows :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	g_ca_marks_force = true
	g_ca_marks_test_view = true
	// Moving marks, also on a Mac with Reduce Motion on (CI's are).
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	diri_os_marks_test_attach(SPIN_W, SPIN_H)
	defer {
		g_ca_marks_force = false
		g_ca_marks_test_view = false
		diri_os_marks_test_attach(0, 0)
	}

	defer g_xm = {}
	for run in 0 ..< 4 {
		side: Sidebar_Side = run & 1 == 0 ? .Right : .Left
		g_xm = {held = true, on = run >= 2} // the lights beside the rows (christmas.odin) leave the marks alone
		app := spin_app(3, 9, side)
		defer spin_free(app)
		// An app restart with agents already running: the first frame already hosts them in place.
		app.agents[8].turn = .Working // each project's newest thread
		app.agents[17].turn = .Working
		app.agents[25].turn = .Working
		res := spin_frame(app)
		label := fmt.tprintf("%s%s", side == .Right ? "right" : "left", g_xm.on ? " with lights" : "")
		testing.expectf(t, spin_check(t, app, &res, fmt.tprintf("%s first frame", label)) > 0, "%s: some spinner hosted", label)
		if side == .Right {
			testing.expect(t, res.sg.list_vp_r.x > SPIN_W * 0.5, "the sidebar is on the right")
		}

		// A row inserted at the top: every spinner moves down with its row, and keeps its layer.
		key10 := ca_mark_key_for("t1-8")
		before, ok0 := spin_find(&res, key10)
		builds0 := res.builds
		spin_agent(app, app.agent_count, "fresh", 1, diri_now_unix(), false)
		app.agent_count += 1
		res = spin_frame(app)
		spin_check(t, app, &res, fmt.tprintf("%s insert", label))
		after, ok1 := spin_find(&res, key10)
		if ok0 && ok1 {
			testing.expectf(t, after.y > before.y + 10, "%s: t1-8 spinner moved down with its row (%.1f -> %.1f)", label, before.y, after.y)
			testing.expect_value(t, res.builds, builds0) // same layers, only moved
		}

		// "Show N more": hidden rows appear below; spinners stay on their rows.
		for g in 0 ..< app.group_count do app.sbg.show_all[g] = true
		res = spin_frame(app)
		spin_check(t, app, &res, fmt.tprintf("%s show more", label))

		// Scrolled: while the scroll animates the marks are drawn by frames (no layers); once it
		// settles they are hosted at the scrolled positions.
		app.sidebar_scroll.offset = 0
		res = spin_frame(app)
		max_s := max(0, res.sg.content_h - res.sg.list_vp_r.h)
		testing.expectf(t, max_s > 100, "%s: the list scrolls (content %.0f, viewport %.0f)", label, res.sg.content_h, res.sg.list_vp_r.h)
		// Include the permanent space row and the gaps around it. Keep the
		// same working rows fully in view, away from the clipped boundaries.
		app.sidebar_scroll.offset = min(max_s, 180 + size_metrics(app.size_tier).row_h + 14)
		res = spin_frame(app, moving = true)
		testing.expect_value(t, res.n, 0)
		res = spin_frame(app)
		spin_check(t, app, &res, fmt.tprintf("%s scrolled", label))

		// A row stops working: its layer goes, the others stay.
		for i in 0 ..< app.agent_count do if row_working(&app.agents[i]) {
			n_before := res.n
			app.agents[i].turn = .Idle
			res = spin_frame(app)
			spin_check(t, app, &res, fmt.tprintf("%s stopped", label))
			_, still := spin_find(&res, ca_mark_key_for(string(app.agents[i].id_buf[:app.agents[i].id_len])))
			testing.expectf(t, !still, "%s: a stopped row keeps no spinner", label)
			testing.expect(t, res.n <= n_before)
			break
		}
		// Nothing working: no layers at all.
		for i in 0 ..< app.agent_count do app.agents[i].turn = .Idle
		res = spin_frame(app)
		testing.expect_value(t, res.n, 0)
	}
}

// `odin test ... -define:SPIN_PNG_OUT=/abs/dir`: dark PNGs of a scrolled right-hand sidebar with three
// working rows. Core Animation layers are not in the Metal render, so each hosted layer is drawn
// where the platform put it: its nine dots, and a 1 pt outline of its frame.
SPIN_PNG_OUT :: #config(SPIN_PNG_OUT, "")

@(test)
test_ca_marks_png_scrolled_right_sidebar :: proc(t: ^testing.T) {
	when SPIN_PNG_OUT == "" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	g_ca_marks_force = true
	g_ca_marks_test_view = true
	// Moving marks, also on a Mac with Reduce Motion on (CI's are).
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	diri_os_marks_test_attach(SPIN_W, SPIN_H)
	defer {
		g_ca_marks_force = false
		g_ca_marks_test_view = false
		diri_os_marks_test_attach(0, 0)
	}
	os.make_directory(SPIN_PNG_OUT)
	app := spin_app(4, 8, .Right)
	defer spin_free(app)
	for g in 0 ..< app.group_count do app.sbg.show_all[g] = true
	app.agents[2].turn = .Working
	app.agents[14].turn = .Working
	app.agents[12].turn = .Working
	app.active_agent = 14 // the selected row is one of the working ones
	shots := [3]f32{200, 220, 250}
	for off, si in shots {
		app.sidebar_scroll.offset = 0
		res := spin_frame(app)
		app.sidebar_scroll.offset = min(off, max(0, res.sg.content_h - res.sg.list_vp_r.h))
		res = spin_frame(app)
		spin_check(t, app, &res, fmt.tprintf("png %d", si))
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap, count = res.qc}
		th := theme_build(.Neutral, true, false)
		for i in 0 ..< res.n {
			f := res.frames[i].r
			draw_matrix_loader(&dl, f.x + f.w * 0.5, f.y + f.h * 0.5, 0.3, th.text, 2.0 * 0.86, 1.4 * 0.86)
			draw_rect(&dl, Rect{f.x - 2, f.y - 2, f.w + 4, f.h + 4}, Color{0, 0, 0, 0}, 2, Color{1.0, 0.35, 0.3, 0.9}, 1)
		}
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/scrolled-right-%d.png", SPIN_PNG_OUT, si)
		ok := diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, SPIN_W, SPIN_H, &bg[0])
		testing.expectf(t, ok, "render %s", path)
		testing.expectf(t, res.n == 3, "three spinners hosted, got %d", res.n)
		fmt.printfln("%s: %d hosted spinners, offset %.0f", path, res.n, app.sidebar_scroll.offset)
	}
}
