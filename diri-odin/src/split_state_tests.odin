package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// What a split, the scroll positions of its panes and what is being typed look like after a pane leaves,
// a session closes, or a session joins.

@(private = "file")
ss_app :: proc(n: int) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.group_count = 1
	app.agent_count = n
	for i in 0 ..< n {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2, term_slot = -1, browser_slot = -1, note_slot = -1}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true
	app.split_vis.resizing_div = -1
	return app
}

@(private = "file")
ss_free :: proc(app: ^App_State) {
	thread_drafts_destroy(app)
	free(app)
}

// Split `si` = `panes`, side by side.
@(private = "file")
ss_split :: proc(app: ^App_State, si: int, panes: ..int) -> ^Split_Tab {
	sp := &app.splits[si]
	sp^ = Split_Tab{active = true, pane_count = len(panes)}
	for p, k in panes do sp.panes[k] = p
	split_reset_weights(sp)
	split_sync_ids_from_agents(app)
	return sp
}

// Every pane of the split on screen scrolled to 100 * (session + 1).
@(private = "file")
ss_scroll :: proc(app: ^App_State, sp: ^Split_Tab) {
	for pi in 0 ..< sp.pane_count {
		app.split_vis.pane_scrolls[pi].content_h = 5000
		app.split_vis.pane_scrolls[pi].offset = f32(sp.panes[pi] + 1) * 100
		app.split_vis.pane_auto_scroll[pi] = false
	}
}

@(private = "file")
ss_id :: proc(app: ^App_State, i: int) -> string {
	return i >= 0 && i < app.agent_count ? agent_id(&app.agents[i]) : ""
}

@(private = "file")
ss_close :: proc(app: ^App_State, i: int) {
	one: [1]Sbsel_Id
	sbsel_id_set(&one[0], agent_id(&app.agents[i]))
	_ = sbsel_bulk_close(app, one[:])
}

@(test)
test_split_background_pane_leaves_scroll_alone :: proc(t: ^testing.T) {
	app := ss_app(6)
	defer ss_free(app)
	shown := ss_split(app, 0, 0, 1, 2)
	ss_split(app, 1, 3, 4, 5)
	app.active_agent = 0
	ss_scroll(app, shown)
	split_remove_pane(app, 1, 0)
	for pi in 0 ..< 3 do testing.expect_value(t, app.split_vis.pane_scrolls[pi].offset, f32(pi + 1) * 100)
}

@(test)
test_split_close_keeps_other_panes_scrolled :: proc(t: ^testing.T) {
	// A pane that is not the focused one closes.
	{
		app := ss_app(3)
		defer ss_free(app)
		sp := ss_split(app, 0, 0, 1, 2)
		app.active_agent = 0
		ss_scroll(app, sp)
		ss_close(app, 1)
		testing.expect_value(t, ss_id(app, sp.panes[1]), "t2")
		testing.expect_value(t, app.split_vis.pane_scrolls[0].offset, f32(100))
		testing.expect_value(t, app.split_vis.pane_scrolls[1].offset, f32(300))
	}
	// The focused one closes: its neighbour takes over and nothing else moves.
	{
		app := ss_app(3)
		defer ss_free(app)
		sp := ss_split(app, 0, 0, 1, 2)
		app.active_agent = 0
		ss_scroll(app, sp)
		ss_close(app, 0)
		testing.expect_value(t, ss_id(app, app.active_agent), "t1")
		testing.expect_value(t, app.split_vis.pane_scrolls[0].offset, f32(200))
		testing.expect_value(t, app.split_vis.pane_scrolls[1].offset, f32(300))
	}
}

@(test)
test_split_full_leaves_the_dragged_session_where_it_was :: proc(t: ^testing.T) {
	app := ss_app(9)
	defer ss_free(app)
	ss_split(app, 0, 0, 1, 2, 3, 4, 5)
	ss_split(app, 1, 6, 7, 8)
	app.active_agent = 0
	testing.expect(t, !split_put(app, 6, app.active_agent, .Right, true), "six panes is the most")
	si, _ := find_split_for_agent(app, 6)
	testing.expect_value(t, si, 1)
	testing.expect_value(t, app.splits[1].pane_count, 3)
}

@(test)
test_split_add_keeps_dragged_sizes :: proc(t: ^testing.T) {
	app := ss_app(3)
	defer ss_free(app)
	sp := ss_split(app, 0, 0, 1)
	app.active_agent = 0
	sp.nodes[0].ratio = 0.7
	testing.expect(t, split_put(app, 2, app.active_agent, .Right, true))
	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(sp, Rect{0, 0, 900, 700}, &rects)
	w: [MAX_SPLIT_PANES]f32
	for i in 0 ..< sp.node_count do if sp.nodes[i].dir == .Leaf do w[sp.nodes[i].pane] = rects[i].w
	testing.expect(t, abs(w[2] - 300) < 2, "the new pane takes a third")
	testing.expect(t, abs(w[0] / (w[0] + w[1]) - 0.7) < 0.01, "the two there keep their share")
}

@(test)
test_split_session_closes_beside_a_draft :: proc(t: ^testing.T) {
	// [t0 | new session], typing in the new session, when t0 leaves the split.
	for how in 0 ..< 2 {
		app := ss_app(3)
		defer ss_free(app)
		app.active_agent = 1
		sbc_track(app)
		app.active_agent = 0
		sbc_track(app)
		testing.expect(t, split_open_draft(app, .Row))
		_ = field_append_text(&app.composer_field, "half a thought", true)
		if how == 0 {
			ss_close(app, 0)
		} else {
			split_remove_pane(app, 0, 0)
		}
		thread_draft_bind(app)
		testing.expect_value(t, app.active_agent, -1) // still the new session
		testing.expect_value(t, split_active_index(app), -1)
		testing.expect_value(t, app.split_home_draft, u32(0))
		testing.expect(t, hd_on_home(app))
		testing.expect_value(t, field_str(&app.composer_field), "half a thought")
	}
}

@(test)
test_close_behind_a_new_session_stays_there :: proc(t: ^testing.T) {
	app := ss_app(3)
	defer ss_free(app)
	app.active_agent = 1
	sbc_track(app)
	start_new_chat_home(app, 0)
	_ = field_append_text(&app.composer_field, "half a thought", true)
	ss_close(app, 2)
	testing.expect_value(t, app.active_agent, -1)
	testing.expect_value(t, field_str(&app.composer_field), "half a thought")
}

@(test)
test_undo_close_puts_the_pane_back :: proc(t: ^testing.T) {
	app := ss_app(4)
	defer ss_free(app)
	sp := ss_split(app, 0, 0, 1, 2)
	app.active_agent = 1
	before := sp^
	ss_close(app, 1)
	testing.expect(t, sbsel_undo(app))
	si, _ := find_split_for_agent(app, find_agent_idx_by_id(app, "t1"))
	testing.expect_value(t, si, 0)
	testing.expect_value(t, sp.pane_count, 3)
	testing.expect(t, sp.pane_ids == before.pane_ids && sp.nodes == before.nodes, "same place, same sizes")

	// A pair that came apart is a pair again.
	sp^ = {}
	ss_split(app, 0, 0, 1)
	select_agent(app, 1)
	ss_close(app, 1)
	testing.expect(t, !app.splits[0].active)
	testing.expect(t, sbsel_undo(app))
	s0, _ := find_split_for_agent(app, find_agent_idx_by_id(app, "t0"))
	s1, _ := find_split_for_agent(app, find_agent_idx_by_id(app, "t1"))
	testing.expect(t, s0 >= 0 && s0 == s1)
}

@(test)
test_split_pair_comes_apart_where_it_was_scrolled :: proc(t: ^testing.T) {
	for how in 0 ..< 2 {
		app := ss_app(2)
		defer ss_free(app)
		sp := ss_split(app, 0, 0, 1)
		app.active_agent = 1
		ss_scroll(app, sp)
		if how == 0 {
			ss_close(app, 0)
		} else {
			split_remove_pane(app, 0, 0)
		}
		testing.expect_value(t, ss_id(app, app.active_agent), "t1")
		testing.expect(t, !app.splits[0].active)
		testing.expect_value(t, app.chat_scroll.offset, f32(200))
	}
}

@(test)
test_split_draft_words_outlive_the_split :: proc(t: ^testing.T) {
	// Typed in a new-session pane, then looked at the session beside it, which closes (0), leaves (1), or
	// closes from another session (2). The project has words of its own in the last round.
	for how in 0 ..< 4 {
		app := ss_app(3)
		defer ss_free(app)
		app.active_agent = 0
		testing.expect(t, split_open_draft(app, .Row))
		_ = field_append_text(&app.composer_field, "half a thought", true)
		focus_split_pane(app, 0, 0)
		testing.expect_value(t, field_str(&app.composer_field), "")
		want := "half a thought"
		switch how {
		case 0:
			ss_close(app, 0)
		case 1:
			split_remove_pane(app, 0, 0)
		case 2:
			select_agent(app, 2)
			ss_close(app, 0)
			testing.expect_value(t, ss_id(app, app.active_agent), "t2")
			start_new_chat_home(app, 0)
		case 3:
			i := &app.home_drafts.d[0]
			i^ = Home_Draft{used = true, group = 0}
			i.text_len = copy(i.text_buf[:], "first")
			split_remove_pane(app, 0, 0)
			want = "first\n\nhalf a thought"
		}
		testing.expect_value(t, app.active_agent, -1)
		testing.expect(t, hd_on_home(app))
		testing.expect_value(t, home_draft_count(app), 1)
		testing.expect_value(t, field_str(&app.composer_field), want)
	}
}

@(test)
test_split_drafts_stay_when_their_sessions_close :: proc(t: ^testing.T) {
	app := ss_app(4)
	defer ss_free(app)
	app.active_agent = 3
	sbc_track(app)
	ss_split(app, 0, 0, 1)
	select_agent(app, 1)
	testing.expect(t, split_open_draft(app, .Column))
	focus_split_pane(app, 0, 0)
	ids: [2]Sbsel_Id
	sbsel_id_set(&ids[0], "t0")
	sbsel_id_set(&ids[1], "t1")
	testing.expect_value(t, sbsel_bulk_close(app, ids[:]), 2)
	testing.expect_value(t, app.active_agent, -1) // the new session, not the one viewed before
	testing.expect(t, hd_on_home(app))
}

@(test)
test_split_draft_follows_its_project :: proc(t: ^testing.T) {
	app := ss_app(1)
	defer ss_free(app)
	app.group_count = 3
	app.active_agent = 0
	testing.expect(t, split_open_draft(app, .Row))
	reorder_project_group_local(app, 0, 2)
	testing.expect_value(t, app.splits[0].draft_group[1], 2)
	testing.expect_value(t, app.agents[0].group, 2)
	remove_project_group(app, 1)
	testing.expect_value(t, app.splits[0].draft_group[1], 1)
}

@(private = "file")
find_pane :: proc(sp: ^Split_Tab, i: int) -> bool {
	for pi in 0 ..< sp.pane_count do if sp.panes[pi] == i do return true
	return false
}

// Any run of splits, closes, drops, ⌘Zs and focus changes leaves one consistent picture.
@(test)
test_split_random_steps_stay_consistent :: proc(t: ^testing.T) {
	seed := u32(7)
	next :: proc(s: ^u32, n: int) -> int {
		s^ = s^ * 1664525 + 1013904223
		return n > 0 ? int((s^ >> 8) % u32(n)) : 0
	}
	for round in 0 ..< 60 {
		app := ss_app(9)
		defer ss_free(app)
		app.active_agent = 0
		for step in 0 ..< 60 {
			op := next(&seed, 13)
			i := next(&seed, app.agent_count)
			si := split_active_index(app)
			switch op {
			case 0:
				_ = split_open_draft(app, next(&seed, 2) == 0 ? .Row : .Column)
			case 1, 2:
				_ = split_put(app, i, app.active_agent, next(&seed, 2) == 0 ? .Left : .Right, true)
			case 3:
				if si >= 0 do split_remove_pane(app, si, next(&seed, app.splits[si].pane_count))
			case 4:
				if app.agent_count > 3 do ss_close(app, i)
			case 5:
				if app.undo_closed_count > 0 do _ = sbsel_undo(app)
			case 6:
				select_agent(app, i)
			case 7:
				if si >= 0 do focus_split_pane(app, si, next(&seed, app.splits[si].pane_count))
			case 8:
				if k := next(&seed, MAX_SPLITS); app.splits[k % 4].active do split_remove_pane(app, k % 4, 0)
			case 9: // ⌘W, ✕, middle-click
				if k := next(&seed, 4); app.splits[k].active do split_pane_close(app, k, next(&seed, app.splits[k].pane_count))
			case 10: // a drop anywhere in the workspace
				sheet := Rect{0, 0, 1200, 800}
				if si >= 0 do split_compute_pane_layout(&app.splits[si], &app.split_vis, sheet, 44, 100)
				d := split_drop_target(app, sheet, f32(next(&seed, 1200)), f32(next(&seed, 800)), i)
				if d.side != .None do testing.expect(t, split_put(app, i, d.anchor, d.side, d.whole, true, d.draft), "a place that was shown is there")
			case 11: // an agent puts a pane beside another session
				was, home := ss_id(app, app.active_agent), app.split_home_draft
				moves := was == ss_id(app, i) || (si >= 0 && find_pane(&app.splits[si], i))
				_ = split_put(app, i, next(&seed, app.agent_count), Split_Drop_Side(1 + next(&seed, 4)), focus = false)
				if !moves do testing.expect(t, ss_id(app, app.active_agent) == was && app.split_home_draft == home, "the person stays where they are")
			case 12:
				_ = split_left_undo(app)
			}
			thread_draft_bind(app)

			seen: [MAX_AGENTS]int
			for &sp, k in app.splits {
				if !sp.active do continue
				ok := sp.pane_count >= 2 && sp.pane_count <= MAX_SPLIT_PANES && split_tree_valid(&sp) && sp.focused >= 0 && sp.focused < sp.pane_count
				for pi in 0 ..< sp.pane_count {
					if split_is_draft(&sp, pi) do continue
					p := sp.panes[pi]
					if p < 0 || p >= app.agent_count || split_pane_id(&sp, pi) != agent_id(&app.agents[p]) {
						ok = false
						continue
					}
					seen[p] += 1
					ok &&= seen[p] == 1
				}
				if !testing.expectf(t, ok, "round %d step %d op %d: split %d", round, step, op, k) do return
			}
			now := split_active_index(app)
			ok := app.active_agent < app.agent_count
			if app.active_agent >= 0 {
				ok &&= app.split_home_draft == 0 && (now < 0 || app.splits[now].panes[app.splits[now].focused] == app.active_agent)
			} else {
				ok &&= app.split_home_draft == 0 || now >= 0 // no draft left pointing at a pane that is gone
			}
			if !testing.expectf(t, ok, "round %d step %d op %d: what is on screen", round, step, op) do return
		}
	}
}

@(private = "file")
ss_order :: proc(app: ^App_State, si: int) -> string {
	out := ""
	for pi in 0 ..< app.splits[si].pane_count do out = fmt.tprintf("%s %s", out, split_is_draft(&app.splits[si], pi) ? "+" : ss_id(app, app.splits[si].panes[pi]))
	return out
}

@(test)
test_split_pane_close_undo :: proc(t: ^testing.T) {
	app := ss_app(4)
	defer ss_free(app)
	ss_split(app, 0, 0, 1, 2)
	app.active_agent = 1
	app.splits[0].focused = 1
	app.splits[0].nodes[0].ratio = 0.6
	was := app.splits[0].nodes

	// Two panes leave one after the other and come back in turn, where they were and as wide.
	split_pane_close(app, 0, 1)
	split_pane_close(app, 0, 0)
	testing.expect(t, !app.splits[0].active)
	testing.expect_value(t, app.agent_count, 4) // the sessions go on
	testing.expect(t, sbsel_undo(app))
	testing.expect(t, sbsel_undo(app))
	testing.expect_value(t, ss_order(app, 0), " t0 t1 t2")
	testing.expect(t, app.splits[0].nodes == was, "the widths too")
	testing.expect_value(t, ss_id(app, app.active_agent), "t1")

	// What was put away last comes back first.
	split_pane_close(app, 0, 1)
	ss_close(app, 3)
	testing.expect(t, sbsel_undo(app))
	testing.expect_value(t, app.agent_count, 4)
	testing.expect_value(t, app.splits[0].pane_count, 2)
	testing.expect(t, sbsel_undo(app))
	testing.expect_value(t, app.splits[0].pane_count, 3)

	// Unsplit is one step.
	split_unsplit_keep_focused(app, 0)
	testing.expect(t, !app.splits[0].active)
	testing.expect(t, sbsel_undo(app))
	testing.expect_value(t, ss_order(app, 0), " t0 t1 t2")

	// The split changed since: the pane goes beside what is left of it.
	split_pane_close(app, 0, 2)
	_ = split_put(app, 3, 0, .Left)
	testing.expect(t, sbsel_undo(app))
	testing.expect_value(t, app.splits[0].pane_count, 4)
}

@(test)
test_split_draft_pane_close_keeps_words :: proc(t: ^testing.T) {
	app := ss_app(2)
	defer ss_free(app)
	app.active_agent = 0
	thread_draft_bind(app)
	testing.expect(t, split_open_draft(app, .Row))
	_ = field_append_text(&app.composer_field, "half a thought", true)
	testing.expect(t, split_close_focused_draft(app))
	testing.expect_value(t, ss_id(app, app.active_agent), "t0")
	testing.expect_value(t, field_str(&app.composer_field), "")
	i := home_draft_find(app, 0)
	if testing.expect(t, i >= 0, "its project's draft") do testing.expect_value(t, hd_text(&app.home_drafts.d[i]), "half a thought")

	// Closed from the sidebar while that draft is open: both texts are kept.
	start_new_chat_home(app, 0)
	home_draft_frame_sync(app)
	testing.expect_value(t, field_str(&app.composer_field), "half a thought")
	select_agent(app, 1)
	testing.expect(t, split_open_draft(app, .Row))
	_ = field_append_text(&app.composer_field, "another", true)
	start_new_chat_home(app, 0)
	home_draft_frame_sync(app)
	si, _ := find_split_for_agent(app, 1)
	split_pane_close(app, si, 1)
	home_draft_frame_sync(app)
	testing.expect_value(t, field_str(&app.composer_field), "half a thought\n\nanother")
}

@(test)
test_split_drop_target :: proc(t: ^testing.T) {
	app := ss_app(9)
	defer ss_free(app)
	sheet := Rect{200, 0, 1000, 800}
	app.active_agent = 0
	// One session on screen: its four sides.
	for c in ([4]struct{x, y: f32, side: Split_Drop_Side, r: Rect}{
		{300, 400, .Left, {200, 0, 500, 800}},
		{1100, 400, .Right, {700, 0, 500, 800}},
		{700, 60, .Above, {200, 0, 1000, 400}},
		{700, 760, .Below, {200, 400, 1000, 400}},
	}) {
		d := split_drop_target(app, sheet, c.x, c.y, 3)
		testing.expect_value(t, d.side, c.side)
		testing.expect_value(t, d.r, c.r)
		testing.expect_value(t, d.anchor, 0)
	}
	testing.expect_value(t, split_drop_target(app, sheet, 300, 400, 0).side, Split_Drop_Side.None) // onto itself
	testing.expect_value(t, split_drop_target(app, sheet, 100, 400, 3).side, Split_Drop_Side.None) // the sidebar

	sp := ss_split(app, 0, 0, 1)
	split_compute_pane_layout(sp, &app.split_vis, sheet, 44, 100)
	d := split_drop_target(app, sheet, 950, 750, 3)
	testing.expect_value(t, d, Split_Drop{side = .Below, anchor = 1, r = {700, 400, 500, 400}})
	d = split_drop_target(app, sheet, 700, 790, 3) // the workspace's edge: the whole split
	testing.expect(t, d.whole && d.side == .Below)
	testing.expect_value(t, d.r, Rect{200, 400, 1000, 400})

	// A focused ⌘D pane takes drops too.
	testing.expect(t, split_open_draft(app, .Row))
	split_compute_pane_layout(sp, &app.split_vis, sheet, 44, 100)
	pr := app.split_vis.pane_rects[sp.focused]
	d = split_drop_target(app, sheet, pr.x + pr.w * 0.5, pr.y + pr.h * 0.9, 3)
	testing.expect(t, d.side == .Below && d.draft != 0)
	testing.expect(t, split_put(app, 3, d.anchor, d.side, d.whole, true, d.draft))
	testing.expect_value(t, ss_order(app, 0), " t0 + t3 t1")

	// Full: nowhere to go, unless it is one of the six.
	ss_split(app, 0, 0, 1, 2, 3, 4, 5)
	app.active_agent = 0
	split_compute_pane_layout(sp, &app.split_vis, sheet, 44, 100)
	testing.expect(t, split_drop_target(app, sheet, 700, 400, 6).full)
	testing.expect(t, split_drop_target(app, sheet, 220 + 1000.0 / 6, 400, 0).side != .None)
}

@(test)
test_split_agent_panes_wait_and_leave_the_person :: proc(t: ^testing.T) {
	app := ss_app(3)
	defer ss_free(app)
	defer daemon_client_panes_destroy(&app.client)
	app.active_agent = 2
	thread_draft_bind(app)
	_ = field_append_text(&app.composer_field, "typing", true)
	ask :: proc(t: ^testing.T, app: ^App_State, id, target, dir: string) {
		line := strings.concatenate({`{"ev":"split_pane","session_id":"`, id, `","target_session_id":"`, target, `","direction":"`, dir, `"}`}, context.temp_allocator)
		testing.expect(t, daemon_client_apply_line(&app.client, line))
	}
	// Two at once, and one whose session isn't listed yet.
	ask(t, app, "t1", "t0", "bottom")
	ask(t, app, "t9", "t0", "right")
	agent_panes_tick(app)
	si, _ := find_split_for_agent(app, 0)
	if !testing.expect(t, si >= 0) do return
	testing.expect_value(t, app.splits[si].nodes[0].dir, Split_Dir.Column)
	testing.expect_value(t, len(app.client.pending_splits), 1)
	testing.expect_value(t, app.active_agent, 2)
	testing.expect_value(t, field_str(&app.composer_field), "typing")

	app.agents[3] = app.agents[2]
	app.agents[3].id_buf[1] = '9'
	app.agent_count = 4
	agent_panes_tick(app)
	testing.expect_value(t, len(app.client.pending_splits), 0)
	testing.expect_value(t, ss_order(app, si), " t0 t9 t1")
	testing.expect_value(t, app.active_agent, 2)
}

@(test)
test_split_drag_survives_a_row_going :: proc(t: ^testing.T) {
	app := ss_app(3)
	defer ss_free(app)
	app.active_agent = 0
	app.sb_drag = Sidebar_Drag_State{phase = Sidebar_Drag_Out{}, kind = .Agent, src_idx = 2, orig_idx = 2}
	_ = alloc_agent_at_front(app)
	testing.expect_value(t, app.sb_drag.src_idx, 3)
	agent_row_remove(app, 1)
	testing.expect(t, app.sb_drag.phase == nil, "the row under the pointer may be another one now")
}
