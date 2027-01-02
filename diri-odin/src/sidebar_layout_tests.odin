package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Project groups in the sidebar: a clear gap between one project's last row and the next
// project's header, while each header stays tight to its own rows.

@(private = "file")
GAP_W :: f32(640)
@(private = "file")
GAP_H :: f32(760)

// Three projects: "anara" with 9 threads (Show 3 more), "conta" collapsed, "diri" with 3.
@(private = "file")
gap_app :: proc(side: Sidebar_Side) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_side = side
	app.sidebar_width = 260
	names := [3]string{"anara", "conta", "diri"}
	counts := [3]int{9, 3, 3}
	app.group_count = 3
	for g in 0 ..< 3 {
		copy(app.groups[g].name_buf[:], names[g])
		app.groups[g].name_len = len(names[g])
	}
	app.groups[1].collapsed = true
	titles := [9]string{"Fix the login race", "Sidebar spacing", "Release notes", "Retry on 429", "Cache the font atlas", "Drop old migrations", "Rename the scope menu", "Profile cold start", "Trim the bundle"}
	now := diri_now_unix()
	i := 0
	for g in 0 ..< 3 {
		for k in 0 ..< counts[g] {
			app.agents[i] = Agent_Thread{group = g, sort_ts = now - i64(i) * 1800}
			a := &app.agents[i]
			id := fmt.tprintf("t%d-%d", g, k)
			copy(a.id_buf[:], id)
			a.id_len = len(id)
			a.title_len = copy(a.title_buf[:], titles[k])
			i += 1
		}
	}
	app.agent_count = i
	app.active_agent = -1
	app.prev_active_agent = -1
	return app
}

@(private = "file")
gap_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(private = "file")
gap_geom :: proc(app: ^App_State) -> Sidebar_Geom {
	lay := compute_shell_layout(GAP_W, GAP_H, app.sidebar_side, app.sidebar_width, 1.0, app.sidebar_side == .Right ? 1.0 : 0.0)
	return compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, GAP_H, lay.sidebar_clip_r)
}

// Bottom of the last thing a project lists: its last row, or its "Show more" row.
@(private = "file")
gap_group_bottom :: proc(sg: ^Sidebar_Geom, grp: int) -> f32 {
	b := sg.group_hdr_r[grp].y + sg.group_hdr_r[grp].h
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || !sg.sbg.meta[ri].in_folder do continue
		if row.r.y > sg.group_hdr_r[grp].y && (grp + 1 >= sg.group_count || row.r.y < sg.group_hdr_r[grp + 1].y) {
			b = max(b, row.r.y + row.r.h)
		}
	}
	if mr := sg.sbg.more_r[grp]; mr.w > 0 do b = max(b, mr.y + mr.h)
	return b
}

@(test)
test_sbg_project_gap :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := gap_app(.Left)
	defer gap_free(app)
	sg := gap_geom(app)
	testing.expect_value(t, sg.group_count, 3)
	for grp in 0 ..< 3 do testing.expect(t, sg.sbg.folder_vis[grp])
	testing.expect(t, sg.sbg.more_r[0].w > 0, "anara lists Show more")
	testing.expect(t, sg.sbg.more_r[1].w == 0, "a collapsed project has no Show more")
	testing.expect_value(t, sg.sbg.folder_hidden[1], i32(3))

	// Row gap inside a project, and the header's gap to its first row.
	row_gap: f32 = -1
	first_row := -1
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .Agent do continue
		if first_row < 0 {
			first_row = ri
			continue
		}
		row_gap = sg.rows[ri].r.y - (sg.rows[ri - 1].r.y + sg.rows[ri - 1].r.h)
		break
	}
	testing.expect(t, row_gap >= 0)
	hdr := sg.group_hdr_r[0]
	head_gap := sg.rows[first_row].r.y - (hdr.y + hdr.h)
	testing.expect_value(t, head_gap, row_gap)

	// The permanent space row separates New and the first project.
	new_r: Rect
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .New_Chat do new_r = sg.rows[ri].r
	testing.expect_value(t, sg.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	chat := sg.rows[2].r
	testing.expect_value(t, chat.y - (new_r.y + new_r.h), f32(10))
	testing.expect_value(t, hdr.y - (chat.y + chat.h), row_gap + 12)

	// Between projects: after Show more and after a collapsed header, the same clear gap.
	for grp in 1 ..< 3 {
		gap := sg.group_hdr_r[grp].y - gap_group_bottom(&sg, grp - 1)
		testing.expectf(t, gap == SBG_PROJECT_GAP, "gap before project %d is %.1f, want %.1f", grp, gap, SBG_PROJECT_GAP)
		testing.expect(t, gap >= 1.5 * 8, "about twice the old 8 pt gap")
	}
	// The gap belongs to no project: it ends each project's span and starts the next one's.
	for grp in 1 ..< 3 {
		testing.expect_value(t, sg.group_end_y[grp - 1], gap_group_bottom(&sg, grp - 1) + row_gap)
		testing.expect_value(t, sg.group_lbl_y[grp], sg.group_hdr_r[grp].y)
		testing.expect(t, sg.group_end_y[grp - 1] < sg.group_lbl_y[grp])
	}
	// Collapsed stays compact: header, then straight on to the gap.
	testing.expect_value(t, sg.group_end_y[1] - sg.group_lbl_y[1], SBG_FOLDER_H + 2)
}

// Before/after PNGs: odin test ... -define:SBG_GAP_PNG_OUT=<dir> -define:SBG_GAP_PNG_TAG=after
SBG_GAP_PNG_OUT :: #config(SBG_GAP_PNG_OUT, "")
SBG_GAP_PNG_TAG :: #config(SBG_GAP_PNG_TAG, "after")

@(test)
test_sbg_project_gap_png :: proc(t: ^testing.T) {
	when SBG_GAP_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(SBG_GAP_PNG_OUT)
	for side in Sidebar_Side {
		for dark in ([2]bool{true, false}) {
			app := gap_app(side)
			defer gap_free(app)
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			sm := size_metrics(app.size_tier)
			sg := gap_geom(app)
			app.sidebar_scroll.content_h = sg.content_h
			draw_rect(&dl, Rect{0, 0, GAP_W, GAP_H}, th.surfaces[0], 0)
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, sm, -1, -1, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/%s-%s-%s.png", SBG_GAP_PNG_OUT, SBG_GAP_PNG_TAG, side == .Left ? "left" : "right", dark ? "dark" : "light")
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, GAP_W, GAP_H, &bg[0]), "render %s", path)
		}
	}

	// Sidebar bottom: two settled threads and one archived by an older build, Settled open.
	for dark in ([2]bool{true, false}) {
		app := gap_app(.Left)
		defer gap_free(app)
		sbg_settle(app, 3)
		sbg_settle(app, 13)
		app.agents[14].archived = true
		app.sbg.closed_open = true
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		sm := size_metrics(app.size_tier)
		sg := gap_geom(app)
		app.sidebar_scroll.content_h = sg.content_h
		draw_rect(&dl, Rect{0, 0, GAP_W, GAP_H}, th.surfaces[0], 0)
		_, _ = draw_sidebar_contents(&dl, &sg, app, &th, sm, -1, -1, false, 0)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/%s-settled-%s.png", SBG_GAP_PNG_OUT, SBG_GAP_PNG_TAG, dark ? "dark" : "light")
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, GAP_W, GAP_H, &bg[0]), "render %s", path)
	}
}

// Archived is folded into Settled: old archived rows list under Settled with no separate header, move
// into the saved view on load (flag cleared, nothing closed or stopped), and Unsettle brings them back.
@(test)
test_sbg_archived_folds_into_settled :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := gap_app(.Left)
	defer gap_free(app)
	app.agents[0].archived = true // anara's newest thread, archived by an older build
	app.agents[0].turn = .Working // still running
	app.agents[12].archived = true // diri's first
	n := app.agent_count

	// No saved view file: the flag stays, the rows still list as settled.
	sg := gap_geom(app)
	testing.expect(t, app.agents[0].archived)
	testing.expect(t, sbg_is_settled(app, 0) && sbg_is_settled(app, 12))
	testing.expect_value(t, sg.archived_count, 0)
	testing.expect_value(t, sg.sbg.closed_n, 2)

	// With a saved view (a write never starts here: `writing` holds it), load moves them into settled.
	app.ui_view.path = "/nonexistent/ui-state.json"
	app.ui_view.writing = true
	sbg_mark_dirty(app, false)
	sg = gap_geom(app)
	testing.expect(t, !app.agents[0].archived && !app.agents[12].archived, "flag cleared")
	v, ok := ui_view_get(&app.ui_view, "t0-0")
	testing.expect(t, ok && v.settled_at > 0 && v.settled_working, "closed mid-run: the run goes on")
	testing.expect(t, sbg_is_settled(app, 0) && sbg_is_settled(app, 12))
	testing.expect_value(t, sg.sbg.closed_n, 2)
	testing.expect_value(t, app.agent_count, n)
	testing.expect(t, row_working(&app.agents[0]), "nothing stopped")
	testing.expect(t, app.ui_view.write_again, "the view is saved")

	// Unsettle brings each back to its project; an archived row unsettled directly loses the flag too.
	sbg_unsettle(app, 0)
	app.agents[12].archived = true
	sbg_unsettle(app, 12)
	testing.expect(t, !app.agents[12].archived)
	sg = gap_geom(app)
	testing.expect(t, !sbg_is_settled(app, 0) && !sbg_is_settled(app, 12))
	testing.expect_value(t, sg.sbg.closed_n, 0)
	testing.expect_value(t, app.agents[0].group, 0)
}
