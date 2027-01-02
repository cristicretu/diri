package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Closed, the projects and the marks (sidebar_g.odin, row_marks.odin) through the real app_frame (headless
// Metal), on a full sidebar: 12 projects of which 4 have nothing open, one with 80 chats, 9 agents at work,
// very long titles. DIRI_SIDEBAR_PNG=<dir> also writes the frames, in both themes.

@(private = "file") CL_PROJECTS :: [12]string{"parser", "website", "billing", "mobile-app", "design-tokens", "infra", "docs", "a-project-with-a-very-long-folder-name-for-a-sidebar", "playground", "scripts", "old-site", "notes"}
@(private = "file") CL_COUNT :: [12]int{80, 4, 3, 2, 2, 1, 1, 1, 0, 0, 0, 0}

@(private = "file")
cl_reset :: proc(t: ^testing.T, home: string) -> bool {
	names, counts := CL_PROJECTS, CL_COUNT
	titles := [8]string{"Fix the login race", "Retry on 429", "Work out why the nightly import skips every third row when the file has a byte order mark", "Drop old migrations", "Profile cold start", "Trim the bundle", "Pricing page copy", "Broken footer links"}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"},"groups":[`)
	for n, i in names do fmt.sbprintf(&b, `%s{{"name":"%s","path":"%s/%s"}}`, i > 0 ? "," : "", n, home, n)
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	k := 0
	for c, g in counts do for j in 0 ..< c {
		fmt.sbprintf(&b, `%s{{"id":"c-%d-%d","group_idx":%d,"title":"%s","cwd":"%s","model_id":"%s","running":false,"updated_at":%d,"messages":[]}}`,
			k > 0 ? "," : "", g, j, g, titles[(g + j) % 8], home, j % 3 == 1 ? "gpt-5.5-codex" : "claude-opus-5-5", now - i64(k) * 600)
		k += 1
	}
	strings.write_string(&b, "]}")
	return sc_load(t, home, strings.to_string(b), "c-0-0")
}

@(private = "file")
cl_idx :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}

@(private = "file")
cl_row :: proc(id: string) -> (Rect, bool) {
	sg := sc_geom()
	return sidebar_find_agent_rect(&sg, cl_idx(id))
}

@(private = "file")
cl_click_at :: proc(x, y: f32, settle := 60) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(settle)
}

@(private = "file")
cl_mid :: proc(r: Rect) -> (f32, f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

// Closed on its way: the name goes one way, never by a leap, its chats right under it, until it stands still.
@(private = "file")
cl_watch :: proc(t: ^testing.T, dark: bool, name: string, up: bool) {
	sg := sc_geom()
	was, total, worst := sg.sbg.closed_r.y, f32(0), f32(0)
	frames := 0
	for ; frames < 240 && g_app.sbg.closed_move; frames += 1 {
		if frames % 3 == 0 do sc_shot(fmt.tprintf("closed-%s-%s-%02d", dark ? "dark" : "light", name, frames / 3))
		sc_settle(1)
		sg = sc_geom()
		d := sg.sbg.closed_r.y - was
		was = sg.sbg.closed_r.y
		testing.expectf(t, up ? d <= 0.6 : d >= -0.6, "%s: turned back by %.1f", name, d)
		total += abs(d)
		worst = max(worst, abs(d))
		if sg.sbg.closed_moving do for ri in 0 ..< sg.row_count do if sg.sbg.meta[ri].section == .Settled {
			testing.expect(t, abs(sg.rows[ri].r.y - (was + SBG_SHELF_H + 2 - g_app.sbg.closed_in)) < 0.01, "its chats come with it")
			break
		}
	}
	fmt.printfln("%s: %d frames, %.0f px, at most %.0f px a frame", name, frames, total, worst)
	testing.expect(t, frames > 3 && frames < 120 && worst < max(total, 60) * 0.35, "no leap")
}

@(test)
test_sidebar_closed_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-closed-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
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
		g_app.sbg = {}
		g_app.sidebar_scroll = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	for dark in ([2]bool{true, false}) {
		if !cl_reset(t, home) do return
		g_app.sbg.closed_open, g_app.sbg.quiet_all = false, false
		g_app.sidebar_scroll = {}
		g_app.dark_mode = dark
		shot :: proc(dark: bool, name: string) {sc_shot(fmt.tprintf("closed-%s-%s", dark ? "dark" : "light", name))}

		// 1. Nothing closed: no line. A project lists its first 6 open chats, then "Show N more" / "Show less";
		// a project without open chats is a name.
		sg := sc_geom()
		testing.expect_value(t, sg.sbg.closed_r.w, f32(0))
		testing.expect(t, !sg.sbg.folder_vis[8] && sg.sbg.quiet_r[8].w > 0 && sg.sbg.quiet_r[8].y > sg.group_end_y[7])
		n := 0
		for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].r.y < sg.group_hdr_r[1].y do n += 1
		testing.expect_value(t, n, SBG_FOLDER_PREVIEW)
		testing.expect_value(t, sg.sbg.more_n[0], i32(80 - SBG_FOLDER_PREVIEW))
		mx0, my0 := cl_mid(sg.sbg.more_r[0])
		sc_frame(Event{kind = .Mouse_Move, x = mx0, y = my0})
		sc_settle(10)
		shot(dark, "00-show-more")
		cl_click_at(mx0, my0, 10)
		sg = sc_geom()
		n = 0
		for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].r.y < sg.group_hdr_r[1].y do n += 1
		testing.expect_value(t, n, 80)
		testing.expect_value(t, sg.sbg.more_n[0], i32(-1))
		g_app.sidebar_scroll.offset = max(0, sg.sbg.more_r[0].y - sg.list_vp_r.y - 260)
		sc_settle(10)
		sg = sc_geom()
		lx, ly := cl_mid(sg.sbg.more_r[0])
		sc_frame(Event{kind = .Mouse_Move, x = lx, y = ly})
		sc_settle(10)
		shot(dark, "00-show-less")
		cl_click_at(lx, ly, 10)
		g_app.sidebar_scroll.offset = 0
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(10)
		sg = sc_geom()
		testing.expect_value(t, sg.sbg.more_n[0], i32(80 - SBG_FOLDER_PREVIEW))
		full_h := sg.list_vp_r.h

		// 2. ⌘W puts the open chat in Closed and shows the next one. The line stands under the list.
		sc_click("c-0-2")
		sc_key(.W, MOD_CMD)
		sc_settle(60)
		testing.expect(t, sbg_closed_now(&g_app, cl_idx("c-0-2")), "kept, in Closed")
		testing.expect(t, g_app.active_agent == cl_idx("c-0-0"), "back to the one before")
		sg = sc_geom()
		testing.expect_value(t, sg.sbg.closed_n, i32(1))
		testing.expect_value(t, sg.list_vp_r.h, full_h - SBG_SHELF_H - 4)
		bar := sg.sbg.closed_r
		gear := sg.settings_r.x + sg.settings_r.w * 0.5
		testing.expect(t, abs(sbg_count_cx(bar, 7) - gear) < 0.01, "the count stands over the settings button")
		testing.expect(t, abs(bar.x + bar.w - SBG_SLOT_DOT_INSET - gear) < 0.01 && abs(sg.sbg.scope_r.x + sg.sbg.scope_r.w * 0.5 - gear) < 0.01, "marks and the filter too")
		for id in ([]string{"c-0-3", "c-0-4", "c-1-1", "c-2-0"}) do sbc_close_one(&g_app, cl_idx(id))
		sc_settle(60)

		// The marks: at work, finished, asking, failed.
		for id in ([]string{"c-0-1", "c-0-5", "c-0-6", "c-0-9", "c-1-0", "c-3-0", "c-4-0", "c-5-0", "c-6-0"}) do g_app.agents[cl_idx(id)].turn = .Working
		sc_settle(4)
		g_app.agents[cl_idx("c-0-5")].turn = .Idle
		g_app.agents[cl_idx("c-0-5")].unread = .Reply
		g_app.agents[cl_idx("c-0-5")].status_completed_at = diri_now_unix()
		g_app.agents[cl_idx("c-0-6")].needs_attention = true
		g_app.agents[cl_idx("c-0-9")].turn = .Idle
		g_app.agents[cl_idx("c-0-9")].status_failed_at = diri_now_unix()
		g_app.agents[cl_idx("c-0-9")].unread = .Reply
		sc_frame()
		for i in 0 ..< 8 {
			sc_settle(3)
			shot(dark, fmt.tprintf("01-marks-%02d", i))
		}
		sc_settle(60)
		shot(dark, "02-at-rest")

		// 3. The word Close under the pointer, in place of the mark; a click on it closes that row.
		r, _ := cl_row("c-0-7")
		sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w - 20, y = r.y + r.h * 0.5})
		sc_settle(20)
		shot(dark, "03-hover-row")
		cl_click_at(r.x + r.w - 20, r.y + r.h * 0.5)
		testing.expect(t, sbg_closed_now(&g_app, cl_idx("c-0-7")), "Close closes")
		testing.expect(t, g_app.active_agent == cl_idx("c-0-0"), "and opens nothing")
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})

		// 4. Scrolled one pixel at a time, the list moves while the header and Closed stay put.
		sg = sc_geom()
		bar = sg.sbg.closed_r
		steps, jumps := 0, 0
		for off := f32(1); off < sg.content_h - sg.list_vp_r.h && off < 600; off += 1 {
			g_app.sidebar_scroll.offset = off
			g := sc_geom()
			if g.sbg.closed_r != bar || g.list_vp_r != sg.list_vp_r || g.content_h != sg.content_h do jumps += 1
			for ri in 0 ..< min(g.row_count, sg.row_count) {
				// Search, New and the Space Agent stay still on every scroll step.
				want := sg.rows[ri].r.y - (ri < 3 ? 0 : off)
				if abs(g.rows[ri].r.y - want) > 0.01 && g.row_count == sg.row_count do jumps += 1
			}
			steps += 1
		}
		testing.expectf(t, steps > 500 && jumps == 0, "%d jumps in %d steps", jumps, steps)
		g_app.sidebar_scroll.offset = 200
		sc_settle(30)

		// 5. A click opens it in the list, in view; its name then stays at the top, and a second click shuts it
		// and goes back to where the list was.
		x, y := cl_mid(bar)
		sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
		sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
		cl_watch(t, dark, "04-opening", up = true)
		sc_settle(90)
		sg = sc_geom()
		testing.expect(t, g_app.sbg.closed_open && !sg.sbg.closed_bar && sg.sbg.closed_r.y >= sg.list_vp_r.y)
		last := sg.sbg.closed_r
		testing.expect(t, rect_contains(sg.list_vp_r, last.x + 5, last.y + 5), "in view")
		ids := 0
		for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.sbg.meta[ri].section == .Settled do ids += 1
		testing.expect_value(t, ids, 6)
		// Scrolled through its whole length: the name never leaves the list, nor moves by more than it was scrolled.
		was := f32(-1)
		for off := f32(0); off < sg.content_h - sg.list_vp_r.h; off += 1 {
			g_app.sidebar_scroll.offset = off
			g := sc_geom()
			testing.expect(t, g.sbg.closed_r.y >= g.list_vp_r.y && g.sbg.closed_r.y + SBG_SHELF_H <= g.list_vp_r.y + g.list_vp_r.h + 0.01)
			if was >= 0 do testing.expect(t, was - g.sbg.closed_r.y >= -0.01 && was - g.sbg.closed_r.y <= 1.01)
			was = g.sbg.closed_r.y
		}
		g_app.sidebar_scroll.offset = 60
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(30)
		shot(dark, "05-open-above")
		g_app.sidebar_scroll.offset = sg.content_h - sg.list_vp_r.h
		sc_settle(5)
		sg = sc_geom()
		last = sg.sbg.closed_r
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(10)
		shot(dark, "05-open")
		x, y = cl_mid(last)
		cl_click_at(x, y, 0)
		cl_watch(t, dark, "04-shutting", up = false)
		sc_settle(90)
		testing.expect(t, !g_app.sbg.closed_open && !g_app.sbg.closed_out)
		testing.expectf(t, abs(g_app.sidebar_scroll.offset - 200) < 1, "back where it was: %.1f", g_app.sidebar_scroll.offset)
		shot(dark, "05-shut")

		// 6. With many closed: 20, then the rest; the name sticks, and nothing under it can be clicked.
		many: [MAX_AGENTS]Sbsel_Id
		for j in 20 ..< 70 do sbsel_id_set(&many[j - 20], fmt.tprintf("c-0-%d", j))
		_ = sbsel_bulk_close(&g_app, many[:50])
		sc_settle(60)
		sg = sc_geom()
		testing.expect_value(t, sg.sbg.closed_n, i32(56))
		x, y = cl_mid(sg.sbg.closed_r)
		cl_click_at(x, y, 90)
		sg = sc_geom()
		testing.expect_value(t, sg.sbg.closed_more_n, i32(36))
		g_app.sidebar_scroll.offset = sg.content_h - sg.list_vp_r.h
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(30)
		sg = sc_geom()
		x, y = cl_mid(sg.sbg.closed_more_r)
		cl_click_at(x, y)
		sg = sc_geom()
		testing.expect_value(t, sg.sbg.closed_more_n, i32(0))
		g_app.sidebar_scroll.offset = sg.content_h - sg.list_vp_r.h - 40
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(30)
		sg = sc_geom()
		testing.expect(t, sg.sbg.closed_stuck && sg.sbg.closed_r.y == sg.list_vp_r.y)
		testing.expect(t, !sbg_list_hit(&sg, sg.sbg.closed_r.x + 80, sg.sbg.closed_r.y + 8))
		shot(dark, "06-stuck")

		// Shut from deep inside it: its chats leave from where they were. Opened again halfway: it turns round
		// where it is.
		deep :: proc() -> (Rect, bool) {
			sg := sc_geom()
			for ri := sg.row_count - 1; ri >= 0; ri -= 1 do if sg.sbg.meta[ri].section == .Settled do return sg.rows[ri].r, true
			return {}, false
		}
		d0, _ := deep()
		x, y = cl_mid(sg.sbg.closed_r)
		sbg_toggle_closed(&g_app, &sg)
		d1, _ := deep()
		testing.expectf(t, abs(d1.y - d0.y) < 1, "from where they were: %.1f, %.1f", d0.y, d1.y)
		sc_settle(5)
		sg = sc_geom()
		mid := sg.sbg.closed_r.y
		testing.expect(t, sg.sbg.closed_moving && mid > sg.list_vp_r.y)
		sbg_toggle_closed(&g_app, &sg)
		sc_settle(1)
		testing.expectf(t, abs(sc_geom().sbg.closed_r.y - mid) < 60, "turns round where it is: %.1f, %.1f", mid, sc_geom().sbg.closed_r.y)
		sc_settle(90)
		sg = sc_geom()
		testing.expect(t, g_app.sbg.closed_open && !g_app.sbg.closed_move && !sg.sbg.closed_moving && rect_contains(sg.list_vp_r, sg.sbg.closed_r.x + 5, sg.sbg.closed_r.y + 5))

		// 7. Opening a closed chat puts it on top of its project and shows it. ⌘Z after a close: where it was.
		r, _ = cl_row("c-2-0")
		if rect_contains(sg.list_vp_r, r.x + 60, r.y + 10) do cl_click_at(r.x + 60, r.y + 10)
		else do select_agent(&g_app, cl_idx("c-2-0"))
		sc_settle(30)
		testing.expect(t, !sbg_closed_now(&g_app, cl_idx("c-2-0")) && g_app.active_agent == cl_idx("c-2-0"), "open again")
		sg = sc_geom()
		a, _ := sidebar_find_agent_rect(&sg, cl_idx("c-2-0"))
		b, _ := sidebar_find_agent_rect(&sg, cl_idx("c-2-1"))
		testing.expect(t, a.y < b.y && a.y > sg.group_hdr_r[2].y, "on top of its project")
		c1, _ := cl_row("c-0-8")
		sbc_close_one(&g_app, cl_idx("c-0-8"))
		sc_settle(3)
		testing.expect(t, sbsel_undo(&g_app))
		sc_settle(30)
		c2, listed := cl_row("c-0-8")
		testing.expect(t, listed && abs((c2.y - c1.y) - (sc_geom().group_hdr_r[0].y - sg.group_hdr_r[0].y)) < 0.01, "where it was")

		// 8. A chat closed at work is back by itself when it finishes.
		sbc_close_one(&g_app, cl_idx("c-4-0"))
		sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
		sc_settle(10)
		testing.expect(t, sbg_closed_now(&g_app, cl_idx("c-4-0")))
		testing.expect(t, row_working(&g_app.agents[cl_idx("c-4-0")]), "it goes on working")
		g_app.agents[cl_idx("c-4-0")].turn = .Idle
		g_app.agents[cl_idx("c-4-0")].unread = .Reply
		sc_settle(10)
		testing.expect(t, !sbg_closed_now(&g_app, cl_idx("c-4-0")), "finished: back in the list")

		// 9. Folded: what is at work, has news or is open stays, with the rest counted. A name with nothing
		// open starts a chat there.
		if g_app.sbg.closed_open do g_app.sbg.closed_open = false
		g_app.groups[0].collapsed = true
		g_app.sidebar_scroll.offset = 0
		sbg_mark_dirty(&g_app, false)
		sc_settle(30)
		sg = sc_geom()
		testing.expect(t, sg.sbg.folder_hidden[0] > 10)
		for id in ([]string{"c-0-1", "c-0-5", "c-0-6", "c-0-9"}) {
			_, on := cl_row(id)
			testing.expectf(t, on, "%s stays", id)
		}
		shot(dark, "07-folded")
		hr := sg.group_hdr_r[1]
		sc_frame(Event{kind = .Mouse_Move, x = hr.x + hr.w - 20, y = hr.y + hr.h * 0.5})
		sc_settle(20)
		shot(dark, "08-hover-project")
		g_app.sidebar_scroll.offset = sg.content_h - sg.list_vp_r.h
		sc_settle(10)
		sg = sc_geom()
		x, y = cl_mid(sg.sbg.quiet_r[9])
		testing.expect(t, sg.sbg.quiet_r[9].w > 0)
		cl_click_at(x, y)
		testing.expect(t, g_app.active_agent < 0 && g_app.new_chat_group == 9, "a new chat there")
		shot(dark, "09-new-chat")
		g_app.groups[0].collapsed = false
	}
	field_clear(&g_app.composer_field)
	g_app.beh.focused_id = 0
}

// Chats nobody touched for three days close by themselves; nothing that is in use or waiting does.
@(test)
test_sbg_auto_close :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer {
		for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(app.ui_view.entries)
	}
	g_sbg_auto_close = true
	defer g_sbg_auto_close = false
	app.ui_view.path = "/nonexistent/ui-state.json"
	app.ui_view.writing = true // a write never starts here
	now := diri_now_unix()
	old := now - 4 * 86400
	ids := [9]string{"old", "fresh", "open", "pinned", "asks", "works", "term", "seen", "reopened"}
	app.group_count = 1
	app.agent_count = len(ids)
	for id, i in ids {
		a := &app.agents[i]
		a.id_len = copy(a.id_buf[:], id)
		a.sort_ts = id == "fresh" ? now - 3600 : old
	}
	app.active_agent = 2
	app.agents[3].pinned = true
	app.agents[4].needs_attention = true
	app.agents[5].turn = .Working
	app.agents[6].data = Terminal_Data{}
	app.agents[7].last_viewed_at = now - 86400
	_ = ui_view_put(&app.ui_view, "reopened", Ui_Thread_View{unsettled_at = now - 60})
	sbg_rebuild(app, now)
	for id, i in ids do testing.expectf(t, sbg_closed_now(app, i) == (i == 0), "%s", id)
	testing.expect_value(t, app.sbg.section[0], Sbg_Section.Settled)
}
