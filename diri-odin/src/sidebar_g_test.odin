package diri

import "base:runtime"
import "core:strings"
import "core:testing"

@(private = "file")
sbg_test_free_views :: proc(s: ^Ui_View_Store) {
	for k in s.entries do delete(k, runtime.heap_allocator())
	delete(s.entries)
	s.entries = nil
}

@(private = "file")
sbg_test_agent :: proc(app: ^App_State, i: int, id: string, group: int, ts: i64) {
	app.agents[i] = Agent_Thread{group = group, sort_ts = ts}
	a := &app.agents[i]
	copy(a.id_buf[:], id)
	a.id_len = len(id)
	copy(a.title_buf[:], id)
	a.title_len = len(id)
}

@(test)
test_sbg_snooze_wakes_only_when_hand_raised :: proc(t: ^testing.T) {
	base := Ui_Thread_View{snoozed_until = 5000, snoozed_at = 1000}

	// A finished run does not wake a snoozed thread.
	v := base
	testing.expect(t, !sbg_step(&v, Sbg_Facts{status = .Completed, run_started = 900}, 2000))
	testing.expect_value(t, v.snoozed_until, i64(5000))

	// A pending approval wakes it early, and it shows Woke until viewed.
	v = base
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Pending_Approval}, 2000))
	testing.expect_value(t, v.snoozed_until, i64(0))
	testing.expect(t, sbg_view_is_woke(v))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Pending_Approval, visible = true}, 2100))
	testing.expect(t, !sbg_view_is_woke(v))

	// A question that was already pending when snoozed waits; a new one wakes.
	v = base
	v.snooze_q = true
	_ = sbg_step(&v, Sbg_Facts{status = .Awaiting_Input}, 2000)
	testing.expect_value(t, v.snoozed_until, i64(5000))
	_ = sbg_step(&v, Sbg_Facts{status = .Idle}, 2100) // question answered elsewhere
	_ = sbg_step(&v, Sbg_Facts{status = .Awaiting_Input}, 2200)
	testing.expect_value(t, v.snoozed_until, i64(0))
	testing.expect(t, sbg_view_is_woke(v))

	// Only a failure after the snooze wakes it.
	v = base
	_ = sbg_step(&v, Sbg_Facts{status = .Failed, failed_at = 800}, 2000)
	testing.expect_value(t, v.snoozed_until, i64(5000))
	_ = sbg_step(&v, Sbg_Facts{status = .Failed, failed_at = 1500}, 2000)
	testing.expect_value(t, v.woke_at, i64(1500))

	// A message the user sent ends the snooze without a Woke label.
	v = base
	_ = sbg_step(&v, Sbg_Facts{status = .Working, working = true, run_started = 1200}, 2000)
	testing.expect_value(t, v.snoozed_until, i64(0))
	testing.expect(t, !sbg_view_is_woke(v))

	// The timer wakes it at its time.
	v = base
	testing.expect(t, !sbg_step(&v, Sbg_Facts{status = .Idle}, 4999))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Idle}, 5000))
	testing.expect_value(t, v.woke_at, i64(5000))
	testing.expect(t, sbg_view_is_woke(v))

	testing.expect(t, !sbg_can_snooze(.Pending_Approval))
	testing.expect(t, sbg_can_snooze(.Awaiting_Input))
}

@(test)
test_sbg_settle_and_unsettle :: proc(t: ^testing.T) {
	// Settled while idle: a new run un-settles it.
	v := Ui_Thread_View{settled_at = 1000}
	testing.expect(t, !sbg_step(&v, Sbg_Facts{status = .Completed, run_started = 900}, 2000))
	testing.expect_value(t, v.settled_at, i64(1000))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Working, working = true, run_started = 1500}, 2000))
	testing.expect_value(t, v.settled_at, i64(0))
	testing.expect_value(t, v.unsettled_at, i64(2000))

	// Closed mid-run: it carries on, and is back when that run finishes.
	v = Ui_Thread_View{settled_at = 1000, settled_working = true}
	_ = sbg_step(&v, Sbg_Facts{status = .Working, working = true, run_started = 900}, 1100)
	testing.expect_value(t, v.settled_at, i64(1000))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Completed, run_started = 900}, 1200))
	testing.expect_value(t, v.settled_at, i64(0))
	testing.expect(t, !v.settled_working)

	// Or when it asks something new. A question it already had doesn't bring it back, the next one does.
	v = Ui_Thread_View{settled_at = 1000, settled_working = true}
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Pending_Approval, working = true, run_started = 900}, 1100))
	testing.expect_value(t, v.settled_at, i64(0))
	v = Ui_Thread_View{settled_at = 1000, snooze_q = true}
	testing.expect(t, !sbg_step(&v, Sbg_Facts{status = .Awaiting_Input}, 1100))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Idle}, 1200)) // answered from the phone
	testing.expect_value(t, v.settled_at, i64(1000))
	testing.expect(t, sbg_step(&v, Sbg_Facts{status = .Awaiting_Input}, 1300))
	testing.expect_value(t, v.settled_at, i64(0))

	// A woke thread that is settled no longer shows Woke.
	v = Ui_Thread_View{woke_at = 10, settled_at = 20}
	testing.expect(t, !sbg_view_is_woke(v))
}

@(test)
test_sbg_age_labels :: proc(t: ^testing.T) {
	buf: [32]u8
	now := i64(1_000_000 * 60)
	testing.expect_value(t, sbg_age_label(buf[:], now, now - 30, .EN), "now")
	testing.expect_value(t, sbg_age_label(buf[:], now, now - 3 * 3600, .EN), "3h")
	testing.expect_value(t, sbg_age_label(buf[:], now, now - 3 * 86400, .EN), "3d")
}

@(test)
test_sbg_partition_and_folders :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer sbg_test_free_views(&app.ui_view)
	app.locale = .EN
	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara"); app.groups[0].name_len = 5
	copy(app.groups[1].name_buf[:], "diri"); app.groups[1].name_len = 4
	now := i64(2_000_000_000)

	// Project 0: ten threads, a0 oldest .. a9 newest. Project 1: one thread, settled.
	ids := [12]string{"a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "b0", "p0"}
	for i in 0 ..< 10 do sbg_test_agent(app, i, ids[i], 0, now - 10_000 + i64(i) * 100)
	sbg_test_agent(app, 10, ids[10], 1, now - 50)
	sbg_test_agent(app, 11, ids[11], 0, now - 99_000)
	app.agents[11].pinned = true
	app.agent_count = 12
	app.active_agent = 0 // the oldest thread is open: it stays listed in its folder

	_ = ui_view_put(&app.ui_view, "a9", Ui_Thread_View{snoozed_until = SBG_INDEFINITE, snoozed_at = now - 10})
	_ = ui_view_put(&app.ui_view, "b0", Ui_Thread_View{settled_at = now - 5})
	sbg_rebuild(app, now)
	c := &app.sbg
	testing.expect_value(t, c.section[9], Sbg_Section.Settled) // put off on the phone
	testing.expect_value(t, c.section[10], Sbg_Section.Settled)
	testing.expect_value(t, c.section[11], Sbg_Section.Pinned)
	testing.expect_value(t, c.sec_top[.Active], i32(9))
	testing.expect_value(t, c.grp_len[1], i32(0)) // a folder with no active threads is not shown
	// Newest first: a8, a7, ...
	testing.expect_value(t, int(c.items[c.grp_start[0]].idx), 8)
	testing.expect_value(t, int(c.items[c.grp_start[0] + 1].idx), 7)

	clip := Rect{0, 0, 260, 1400}
	sg := compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect(t, sg.sbg.folder_vis[0])
	testing.expect(t, !sg.sbg.folder_vis[1] && sg.sbg.quiet_r[1].w > 0, "a name, below the others")
	testing.expect(t, sg.sbg.quiet_r[1].y > sg.group_end_y[0])
	listed := 0
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent && sg.sbg.meta[ri].in_folder do listed += 1
	}
	// First 6 plus the open oldest thread (a0), and "Show 2 more" for the rest.
	testing.expect_value(t, listed, 7)
	testing.expect_value(t, sg.sbg.more_n[0], i32(2))
	testing.expect(t, sg.sbg.more_r[0].w > 0)
	testing.expect_value(t, sg.sbg.closed_n, i32(2))
	testing.expect(t, sg.sbg.closed_bar && sg.sbg.closed_r.y >= sg.list_vp_r.y + sg.list_vp_r.h, "Closed stands under the list")
	testing.expect_value(t, sg.rows[2].agent_idx, 11) // pinned row comes before the folders

	// Clicking "Show 2 more" lists all 9 and switches to "Show less"; clicking again collapses back.
	mr := sg.sbg.more_r[0]
	testing.expect(t, sbg_handle_click(app, &sg, mr.x + 12, mr.y + 12))
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	listed = 0
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent && sg.sbg.meta[ri].in_folder do listed += 1
	}
	testing.expect_value(t, listed, 9)
	testing.expect_value(t, sg.sbg.more_n[0], i32(-1))
	mr = sg.sbg.more_r[0]
	testing.expect(t, sbg_handle_click(app, &sg, mr.x + 12, mr.y + 12))
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect_value(t, sg.sbg.more_n[0], i32(2))

	// Folded: the open thread and the one that asks stay, and it counts the other 7 (no Show more).
	app.groups[0].collapsed = true
	app.agents[3].needs_attention = true
	app.agents[3].unread = .Reply
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect_value(t, sg.sbg.folder_hidden[0], i32(7))
	testing.expect_value(t, sg.sbg.more_r[0].w, f32(0))

	// Scope to project 1: project 0's threads leave the list; its empty folder still shows.
	app.groups[0].collapsed = false
	sbg_set_scope(app, 1)
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect(t, sg.sbg.folder_vis[1])
	testing.expect(t, !sg.sbg.folder_vis[0])
	testing.expect_value(t, app.sbg.section[11], Sbg_Section.Hidden)

	// Settle / un-settle through the actions.
	sbg_set_scope(app, -1)
	sbg_settle(app, 5)
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect_value(t, app.sbg.section[5], Sbg_Section.Settled)
	sbg_unsettle(app, 5)
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect_value(t, app.sbg.section[5], Sbg_Section.Active)

	// Nothing changed: the partition is not rebuilt again.
	before := app.sbg.rebuilds
	for _ in 0 ..< 5 do sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 1400, clip)
	testing.expect_value(t, app.sbg.rebuilds, before)
}

// A session another one opened is put away on its own: it leaves its parent for Settled or Snoozed, and
// goes back under it when brought back. Settling the parent still takes its quiet children along.
@(test)
test_sbg_child_settles_and_snoozes_alone :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer sbg_test_free_views(&app.ui_view)
	app.group_count = 1
	copy(app.groups[0].name_buf[:], "anara"); app.groups[0].name_len = 5
	now := diri_now_unix()
	sbg_test_agent(app, 0, "p", 0, now - 300)
	sbg_test_agent(app, 1, "c1", 0, now - 200)
	sbg_test_agent(app, 2, "c2", 0, now - 100)
	app.agent_count = 3
	app.active_agent = 0
	for i in 1 ..= 2 do app.agents[i].parent_id_len = copy(app.agents[i].parent_id_buf[:], "p")
	clip := Rect{0, 0, 260, 900}
	layout :: proc(app: ^App_State, clip: Rect) -> Sidebar_Geom {return compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 900, clip)}

	_ = layout(app, clip)
	testing.expect_value(t, app.sbg.parent[1], i16(0))
	testing.expect_value(t, app.sbg.parent[2], i16(0))

	sbg_settle(app, 1)
	sg := layout(app, clip)
	testing.expect_value(t, app.sbg.section[1], Sbg_Section.Settled)
	testing.expect_value(t, sg.sbg.closed_n, i32(1))
	testing.expect_value(t, app.sbg.section[0], Sbg_Section.Active)
	testing.expect_value(t, app.sbg.parent[2], i16(0)) // its sibling stays

	sbg_unsettle(app, 1)
	_ = layout(app, clip)
	testing.expect_value(t, app.sbg.section[1], Sbg_Section.Active)
	testing.expect_value(t, app.sbg.parent[1], i16(0))

	sbg_snooze(app, 1, now + 3600)
	sg = layout(app, clip)
	testing.expect_value(t, app.sbg.section[1], Sbg_Section.Settled)
	testing.expect_value(t, sg.sbg.closed_n, i32(1))
	sbg_wake(app, 1)
	_ = layout(app, clip)
	testing.expect_value(t, app.sbg.parent[1], i16(0))

	// The parent takes both along; a child settled on its own stays settled when the parent comes back.
	sbg_settle(app, 1)
	sbg_settle(app, 0)
	_ = layout(app, clip)
	for i in 0 ..< 3 do testing.expectf(t, app.sbg.section[i] == .Settled, "%d settled", i)
	testing.expect_value(t, app.sbg.parent[1], i16(0))
	sbg_unsettle(app, 0)
	_ = layout(app, clip)
	testing.expect_value(t, app.sbg.section[0], Sbg_Section.Active)
	testing.expect_value(t, app.sbg.section[1], Sbg_Section.Settled)
	testing.expect_value(t, app.sbg.section[2], Sbg_Section.Active)
}

@(test)
test_sbg_ui_state_round_trip :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer sbg_test_free_views(&app.ui_view)
	v := Ui_Thread_View{
		last_viewed_at = 11, snoozed_until = 22, snoozed_at = 33, snooze_q = true,
		woke_at = 44, viewed_at = 55, settled_at = 66, settled_working = true, unsettled_at = 77,
	}
	sbg_test_agent(app, 0, "t1", 0, 1)
	sbg_test_agent(app, 1, "t2", 0, 1)
	app.agent_count = 2
	_ = ui_view_put(&app.ui_view, "t1", v)
	_ = ui_view_put(&app.ui_view, "t2", Ui_Thread_View{last_viewed_at = 5})
	sb := strings.builder_make(context.temp_allocator)
	ui_view_serialize(app, &sb)
	out := strings.to_string(sb)
	// Untouched threads write only the fields they had before (additive schema).
	testing.expect(t, strings.contains(out, `"snoozed_until"`))
	back: Ui_View_Store
	defer sbg_test_free_views(&back)
	ui_view_parse(&back, transmute([]u8)out)
	got, ok := ui_view_get(&back, "t1")
	testing.expect(t, ok)
	testing.expect_value(t, got, v)
	got2, _ := ui_view_get(&back, "t2")
	testing.expect_value(t, got2, Ui_Thread_View{last_viewed_at = 5})
}

// Owner: status rows show only the indicator (no word, no time); other rows show nothing.
// The status name moves to the indicator's tooltip, and each static dot colour stays distinct.
@(test)
test_sbg_status_slot_dots_only :: proc(t: ^testing.T) {
	testing.expect_value(t, sbg_slot_tip(.Approval), Str_Id.Tip_St_Approval)
	testing.expect_value(t, sbg_slot_tip(.Failed), Str_Id.Tip_St_Failed)
	testing.expect_value(t, sbg_slot_tip(.Done), Str_Id.Tip_St_Done)
	testing.expect_value(t, sbg_slot_tip(.Working), Str_Id.Tip_St_Working)

	// Waiting, failed and done read apart by colour alone, and against the sidebar, in both themes.
	// Lightness differs too, so red/green colour blindness still separates failed from done.
	lum :: proc(c: Color) -> f32 {return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]}
	dist :: proc(a, b: Color) -> f32 {
		d := [3]f32{a[0] - b[0], a[1] - b[1], a[2] - b[2]}
		return d[0] * d[0] + d[1] * d[1] + d[2] * d[2]
	}
	for dark in ([2]bool{false, true}) {
		th := theme_build(.Neutral, dark, false)
		kinds := [3]Sbg_Slot_Kind{.Approval, .Failed, .Done}
		for i in 0 ..< 3 {
			ci := sbg_slot_color(kinds[i], &th)
			testing.expectf(t, abs(lum(ci) - lum(th.surfaces[0])) > 0.15, "dot %v vs background (dark=%v)", kinds[i], dark)
			for j in i + 1 ..< 3 {
				testing.expectf(t, dist(ci, sbg_slot_color(kinds[j], &th)) > 0.1, "%v vs %v (dark=%v)", kinds[i], kinds[j], dark)
			}
		}
		testing.expectf(t, abs(lum(sbg_slot_color(.Failed, &th)) - lum(sbg_slot_color(.Done, &th))) > 0.08, "failed vs done lightness (dark=%v)", dark)
	}
}

// sidebar_drop_settle.odin: a row dropped on the Settled row settles; a settled row dropped on the list
// goes back to its project, even one with nothing else listed; dropped anywhere else, nothing changes.
@(test)
test_sbd_drop_settles_and_brings_back :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer sbg_test_free_views(&app.ui_view)
	app.locale = .EN
	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara"); app.groups[0].name_len = 5
	copy(app.groups[1].name_buf[:], "diri"); app.groups[1].name_len = 4
	now := i64(2_000_000_000)
	sbg_test_agent(app, 0, "a0", 0, now - 300)
	sbg_test_agent(app, 1, "a1", 0, now - 200)
	sbg_test_agent(app, 2, "b0", 1, now - 100) // the only session of project 1, settled
	app.agent_count = 3
	app.active_agent = -1
	_ = ui_view_put(&app.ui_view, "b0", Ui_Thread_View{settled_at = now - 5})
	clip := Rect{0, 0, 260, 900}
	sg := compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 900, clip)
	testing.expect(t, !sg.sbg.folder_vis[1])

	lift :: proc(app: ^App_State, sg: ^Sidebar_Geom, idx: int) {
		r: Rect
		for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == idx do r = sg.rows[ri].r
		app.sb_drag = Sidebar_Drag_State{phase = Sidebar_Drag_Lifted{}, kind = .Agent, src_idx = idx, orig_idx = idx, cur_x = r.x, cur_y = r.y, block_w = r.w, block_h = r.h}
	}
	mid :: proc(r: Rect) -> (f32, f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

	// a1 onto the Settled row.
	lift(app, &sg, 1)
	testing.expect(t, sbd_follow_limit(app, &sg, 900) < sg.sbg.closed_r.y)
	app.sb_drag.kind = .Split
	testing.expect_value(t, sbd_follow_limit(app, &sg, 900), f32(900)) // split pills are not settle targets
	app.sb_drag.kind = .Agent
	sx, sy := mid(sg.sbg.closed_r)
	testing.expect_value(t, sbd_target(app, &sg, sx, sy), Sbd_Target.Settle)
	zx, zy := mid(sbd_zone(&sg))
	testing.expect_value(t, sbd_target(app, &sg, zx, zy), Sbd_Target.None) // an active row has nowhere to go back to
	testing.expect_value(t, sbd_drop(app, &sg, sx, sy), Sbd_Target.Settle)
	app.sb_drag = {}
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 900, clip)
	testing.expect_value(t, app.sbg.section[1], Sbg_Section.Settled)
	testing.expect_value(t, sg.sbg.closed_n, i32(2))

	// Open Settled and lift b0: over its own shelf nothing happens.
	app.sbg.closed_open = true
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 900, clip)
	lift(app, &sg, 2)
	sx, sy = mid(sg.sbg.closed_r)
	testing.expect_value(t, sbd_target(app, &sg, sx, sy), Sbd_Target.None)
	testing.expect_value(t, sbd_drop(app, &sg, sx, sy), Sbd_Target.None)
	testing.expect_value(t, app.sbg.section[2], Sbg_Section.Settled)

	// Dropped on the list: back in project 1, whose folder shows again with it.
	zx, zy = mid(sbd_zone(&sg))
	testing.expect_value(t, sbd_drop(app, &sg, zx, zy), Sbd_Target.Unsettle)
	app.sb_drag = {}
	sg = compute_sidebar_geom_in_box(app, 0, 52, 260, 0, 900, clip)
	testing.expect_value(t, app.sbg.section[2], Sbg_Section.Active)
	testing.expect(t, sg.sbg.folder_vis[1])
	listed := false
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == 2 {
			listed = sg.sbg.meta[ri].in_folder
			testing.expect(t, sg.rows[ri].r.y > sg.group_hdr_r[1].y)
		}
	}
	testing.expect(t, listed)
	v, _ := ui_view_get(&app.ui_view, "b0")
	testing.expect_value(t, v.settled_at, i64(0))
	testing.expect(t, v.unsettled_at > 0)
}
