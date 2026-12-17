package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Putting a parent's children away while one of them is open, and the "Show more" row of a project
// whose header has scrolled out of view.

@(private = "file")
EXP_W :: f32(640)
@(private = "file")
EXP_H :: f32(640)

@(private = "file")
exp_row :: proc(app: ^App_State, id, parent, title: string, group: int, age: i64) -> int {
	i := app.agent_count
	app.agents[i] = Agent_Thread{group = group, term_slot = -1, browser_slot = -1, note_slot = -1, sort_ts = diri_now_unix() - age}
	a := &app.agents[i]
	a.id_len = copy(a.id_buf[:], id)
	a.parent_id_len = copy(a.parent_id_buf[:], parent)
	a.title_len = copy(a.title_buf[:], title)
	app.agent_count += 1
	return i
}

// "atlas": a parent with 8 children (rows 0..8), then 8 more threads, so "Show 3 more". "website": 2.
@(private = "file")
exp_app :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_width = 260
	app.group_count = 2
	for name, g in ([2]string{"atlas", "website"}) {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], name)
	}
	exp_row(app, "lead", "", "Check every export format", 0, 60)
	kids := [8]string{"PDF page breaks", "Word footnotes", "Markdown tables", "Slides notes", "Plain text wrapping", "EPUB cover", "HTML anchors", "CSV quoting"}
	for k, i in kids do exp_row(app, fmt.tprintf("kid-%d", i), "lead", k, 0, 120 + i64(i) * 60)
	rest := [8]string{"Fix the login race", "Sidebar spacing", "Release notes", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Rename the scope menu", "Trim the bundle"}
	for r, i in rest do exp_row(app, fmt.tprintf("rest-%d", i), "", r, 0, 7200 + i64(i) * 3600)
	exp_row(app, "web-0", "", "Pricing page copy", 1, 600)
	exp_row(app, "web-1", "", "Broken footer link", 1, 9000)
	app.active_agent = -1
	app.prev_active_agent = -1
	return app
}

@(private = "file")
exp_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(private = "file")
exp_geom :: proc(app: ^App_State) -> Sidebar_Geom {
	lay := compute_shell_layout(EXP_W, EXP_H, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, EXP_H, lay.sidebar_clip_r)
}

@(private = "file")
exp_listed :: proc(sg: ^Sidebar_Geom, idx: int) -> int {
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == idx do return ri
	return -1
}

@(private = "file")
exp_kids :: proc(sg: ^Sidebar_Geom) -> (n: int) {
	for i in 1 ..= 8 do if exp_listed(sg, i) >= 0 do n += 1
	return
}

@(private = "file")
exp_click_toggle :: proc(app: ^App_State, sg: ^Sidebar_Geom, idx: int) -> bool {
	ri := exp_listed(sg, idx)
	if ri < 0 do return false
	r := sbg_tree_toggle_rect(sg.rows[ri].r)
	return sbg_handle_click(app, sg, r.x + r.w * 0.5, r.y + r.h * 0.5)
}

@(test)
test_sbg_collapse_with_a_child_open :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := exp_app()
	defer exp_free(app)
	app.active_agent = 3
	sg := exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 8)

	// Collapse: the open child stays, as the last one of its parent; the rest go.
	testing.expect(t, exp_click_toggle(app, &sg, 0))
	sg = exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 1)
	ri := exp_listed(&sg, 3)
	if !testing.expect(t, ri >= 0, "the open session stays listed") do return
	testing.expect(t, sg.sbg.meta[ri].last && sg.sbg.meta[ri].depth == 1)

	// Opening another session, with no other change, moves the kept row along.
	app.active_agent = 5
	sg = exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 1)
	testing.expect(t, exp_listed(&sg, 5) >= 0)
	app.active_agent = 9
	sg = exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 0)

	// Expand brings all of them back.
	testing.expect(t, exp_click_toggle(app, &sg, 0))
	sg = exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 8)
}

@(test)
test_sbg_collapse_keeps_the_way_to_a_grandchild :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := exp_app()
	defer exp_free(app)
	g0 := exp_row(app, "grand-0", "kid-1", "Endnotes", 0, 300)
	g1 := exp_row(app, "grand-1", "kid-1", "Numbering", 0, 310)
	sbg_tree_toggle(app, 0)
	app.active_agent = g0
	sg := exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 1)
	testing.expect(t, exp_listed(&sg, 2) >= 0 && exp_listed(&sg, g0) >= 0)
	testing.expect(t, exp_listed(&sg, g1) < 0)

	// The child itself open: its own children are put away too.
	app.active_agent = 2
	sg = exp_geom(app)
	testing.expect(t, exp_listed(&sg, 2) >= 0 && exp_listed(&sg, g0) < 0)
}

// A nested row has no toggle, so one that was collapsed while it stood on its own lists its children.
@(test)
test_sbg_collapsed_parent_moved_under_another_opens :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := exp_app()
	defer exp_free(app)
	sbg_tree_toggle(app, 0)
	sg := exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 0)
	a := &app.agents[0]
	a.parent_id_len = copy(a.parent_id_buf[:], "rest-0")
	sg = exp_geom(app)
	testing.expect_value(t, exp_kids(&sg), 8)
}

// Whether anything is painted inside `r`.
@(private = "file")
exp_painted :: proc(dl: ^Draw_List, r: Rect) -> bool {
	for i in 0 ..< int(dl.count) {
		q := dl.quads[i]
		cx, cy := q.x + q.w * 0.5, q.y + q.h * 0.5
		if rect_contains(r, cx, cy) do return true
	}
	return false
}

@(test)
test_sbg_show_more_drawn_with_header_scrolled_away :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := exp_app()
	defer exp_free(app)
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(app.size_tier)
	sg := exp_geom(app)
	app.sidebar_scroll.offset = sg.group_hdr_r[0].y + SBG_FOLDER_H - sg.list_vp_r.y + 40
	for want in ([2]i32{3, -1}) {
		sg = exp_geom(app)
		testing.expect(t, sg.group_hdr_r[0].y + SBG_FOLDER_H < sg.list_vp_r.y, "header is out of view")
		mr := sg.sbg.more_r[0]
		testing.expect_value(t, sg.sbg.more_n[0], want)
		// Tall enough for the whole list: only the header is out of view.
		quads := make([]Quad, 4096, context.temp_allocator)
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
		// Hovered, so its fill is painted: text needs the font atlas, which this test does not load.
		sbg_draw_chrome(&dl, &sg, app, &th, sm, mr.x + 40, mr.y + mr.h * 0.5, false, false, sg.list_vp_r.y, 4000)
		testing.expect(t, exp_painted(&dl, mr), want > 0 ? "Show more is drawn" : "Show less is drawn")
		testing.expect(t, sbg_handle_click(app, &sg, mr.x + 40, mr.y + mr.h * 0.5))
	}
}

// PNGs (synthetic rows): odin test ... -define:SBG_EXPAND_PNG_OUT=<dir>
SBG_EXPAND_PNG_OUT :: #config(SBG_EXPAND_PNG_OUT, "")

@(test)
test_sbg_expand_png :: proc(t: ^testing.T) {
	when SBG_EXPAND_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(SBG_EXPAND_PNG_OUT)
	for dark in ([2]bool{true, false}) {
		for shot in ([]string{"expanded", "collapsed", "more", "less"}) {
			app := exp_app()
			defer exp_free(app)
			app.active_agent = 3
			if shot == "collapsed" do sbg_tree_toggle(app, 0)
			if shot == "less" do app.sbg.show_all[0] = true
			mx, my: f32 = -1, -1
			sg := exp_geom(app)
			if shot == "more" || shot == "less" {
				app.sidebar_scroll.offset = sg.sbg.more_r[0].y - sg.list_vp_r.y - 240
			} else {
				r := sbg_tree_toggle_rect(sg.rows[exp_listed(&sg, 0)].r)
				mx, my = r.x + 12, r.y + r.h * 0.5
			}
			sg = exp_geom(app)
			app.sidebar_scroll.content_h = sg.content_h
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			draw_rect(&dl, Rect{0, 0, EXP_W, EXP_H}, th.surfaces[0], 0)
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, size_metrics(app.size_tier), mx, my, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/%s-%s.png", SBG_EXPAND_PNG_OUT, shot, dark ? "dark" : "light")
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, EXP_W, EXP_H, &bg[0]), "render %s", path)
		}
	}
}
