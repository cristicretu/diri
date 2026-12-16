package diri

import "core:testing"

// Dragging a split pill in the sidebar. It uses the session-row drag (Sidebar_Drag_State, kind
// .Agent) so the threshold, lift, follow and settle are the same as a row's, with two rules:
//   - inside the sidebar the whole pill lifts and moves as one unit (src_idx = the split's first
//     session, which is the pill's row identity);
//   - dragged past the sidebar edge it carries only the pane that was grabbed, exactly like a row
//     dragged out: drop it on any side of any pane to put it there, or on the workspace's own edge to
//     put it along the whole split (split_put takes it out of its old split). Back inside, it is the
//     pill again. Escape puts it back.
// A press that never crosses the threshold focuses the grabbed pane, as a click did before.

split_drag_arm :: proc(app: ^App_State, row: Sidebar_Hit_Row, x, y: f32) {
	si := row.split_idx
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	pi := 0
	for k in 0 ..< sp.pane_count {
		if rect_contains(split_segment_rect(row.r, sp.pane_count, k), x, y) {
			pi = k
			break
		}
	}
	first := split_first_agent(app, si)
	grp := (first >= 0 && first < app.agent_count) ? app.agents[first].group : -1
	app.sb_drag = Sidebar_Drag_State{
		kind       = .Agent,
		src_idx    = first,
		orig_idx   = first,
		src_group  = grp,
		orig_group = grp,
		start_x    = x,
		start_y    = y,
		grab_dx    = x - row.r.x,
		grab_dy    = y - row.r.y,
		base_x     = row.r.x,
		cur_x      = row.r.x,
		cur_y      = row.r.y,
		block_w    = row.r.w,
		block_h    = row.r.h,
		lift_sp    = spring_init(0.0),
		split_drag = true,
		split_idx  = si,
		split_pane = pi,
	}
}

// The session a split drag currently carries: the grabbed pane once detached, else the pill.
split_drag_sync_detach :: proc(app: ^App_State) {
	d := &app.sb_drag
	if !d.split_drag || d.split_idx < 0 || d.split_idx >= MAX_SPLITS do return
	sp := &app.splits[d.split_idx]
	first := split_first_agent(app, d.split_idx)
	d.src_idx = first
	if d.detached && d.split_pane >= 0 && d.split_pane < sp.pane_count && !split_is_draft(sp, d.split_pane) {
		if pa := sp.panes[d.split_pane]; pa >= 0 && pa < app.agent_count do d.src_idx = pa
	}
	d.orig_idx = d.src_idx // a split drag never reorders: nothing to commit on release
}

// Released outside a drop zone: settle back as the whole pill.
split_drag_redock :: proc(app: ^App_State) {
	if !app.sb_drag.split_drag do return
	app.sb_drag.detached = false
	split_drag_sync_detach(app)
}

// Press without a drag: focus the grabbed pane. Returns false for non-split drags.
split_drag_click :: proc(app: ^App_State) -> bool {
	if !app.sb_drag.split_drag do return false
	focus_split_pane(app, app.sb_drag.split_idx, app.sb_drag.split_pane)
	return true
}

// Lifted pill shown while the split is dragged inside the sidebar.
split_drag_floating :: proc(app: ^App_State) -> bool {
	return app.sb_drag.split_drag && !app.sb_drag.detached && (app.sb_drag.active || app.sb_drag.settling)
}

split_drag_draw_ghost :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> bool {
	d := &app.sb_drag
	lift := clamp(d.lift_sp.value, 0.0, 1.0)
	r := Rect{d.cur_x, d.cur_y, d.block_w, d.block_h}
	sbsel_draw_drag_stack(dl, app, r, lift, th) // sidebar_select.odin
	if lift > 0.01 {
		sh_a := (th.dark ? f32(0.42) : f32(0.14)) * lift
		draw_shadow(dl, r, r.h * 0.5, 14.0 * lift, 5.0 * lift, Color{0, 0, 0, sh_a})
		surf := surface_color(th, 3)
		surf[3] = 1 // opaque: rows underneath must not show through the lifted pill
		draw_rect(dl, r, surf, r.h * 0.5)
	}
	return draw_sidebar_split_pill(dl, r, d.split_idx, app, th, sm, -1, -1, true)
}

// Grabbed by its ⌘D pane: there is no session to carry out of the sidebar.
split_drag_on_draft :: proc(app: ^App_State) -> bool {
	d := &app.sb_drag
	if !d.split_drag || d.split_idx < 0 || d.split_idx >= MAX_SPLITS do return false
	return split_is_draft(&app.splits[d.split_idx], d.split_pane)
}

// ── Dropping into the workspace ──────────────────────────────────────────────

// Where a session dropped at a point goes: `side` of session `anchor` (or ⌘D pane `draft`), or of the whole
// split. `r` is the room it would get.
Split_Drop :: struct {
	side:   Split_Drop_Side,
	whole:  bool,
	anchor: int,
	draft:  u32,
	r:      Rect,
	full:   bool, // over a split with no room for one more
}

SPLIT_DROP_EDGE :: f32(24) // this close to the workspace's edge the drop is for the whole split

// The side of `r` the point is on. Left and right get the middle of the height, as they are wanted most.
split_side_at :: proc(r: Rect, x, y: f32) -> Split_Drop_Side {
	fx := clamp((x - r.x) / max(1, r.w), 0, 1)
	fy := clamp((y - r.y) / max(1, r.h), 0, 1)
	if v := min(fy, 1 - fy); v < 0.28 && v < min(fx, 1 - fx) do return fy < 0.5 ? .Above : .Below
	return fx < 0.5 ? .Left : .Right
}

split_drop_target :: proc(app: ^App_State, sheet: Rect, x, y: f32, src: int) -> (d: Split_Drop) {
	d.anchor = -1
	if !rect_contains(sheet, x, y) do return
	si := split_active_index(app)
	one := Split_Tab{active = true, pane_count = 1}
	sp := &one
	pi, from := 0, -1
	if si < 0 {
		a := app.active_agent
		if a < 0 || a >= app.agent_count || (a == src && !sbsel_drag_can_split(app)) do return
		one.panes[0] = a
		d.side = split_side_at(sheet, x, y)
	} else {
		sp = &app.splits[si]
		for p in 0 ..< sp.pane_count do if sp.panes[p] == src && !split_is_draft(sp, p) do from = p
		if sp.pane_count >= MAX_SPLIT_PANES && from < 0 {
			d.full = true
			return
		}
		edge := min(x - sheet.x, sheet.x + sheet.w - x, y - sheet.y, sheet.y + sheet.h - y)
		if edge < SPLIT_DROP_EDGE && sp.pane_count - (from >= 0 ? 1 : 0) >= 2 {
			d.whole = true
			switch edge {
			case x - sheet.x:           d.side = .Left
			case sheet.x + sheet.w - x: d.side = .Right
			case y - sheet.y:           d.side = .Above
			case:                       d.side = .Below
			}
			if from == 0 do pi = 1
		} else {
			pi = -1
			for p in 0 ..< sp.pane_count do if rect_contains(app.split_vis.pane_rects[p], x, y) do pi = p
			if pi < 0 || (pi == from && !sbsel_drag_can_split(app)) do return
			d.side = split_side_at(app.split_vis.pane_rects[pi], x, y)
		}
	}
	if split_is_draft(sp, pi) do d.draft = sp.draft_serial[pi]
	else do d.anchor = sp.panes[pi]

	// The same steps as split_put on a copy, so the preview is the room it really gets.
	after := sp^
	split_tree_ensure(&after)
	if from >= 0 && from != pi {
		split_drop_pane(&after, from, nil)
		if pi > from do pi -= 1
	}
	if after.pane_count >= MAX_SPLIT_PANES || !split_tree_place(&after, pi, after.pane_count, d.side, d.whole) {
		d.side = .None
		return
	}
	at := after.pane_count
	after.pane_count += 1
	split_even_if_tight(&after, sheet)
	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(&after, sheet, &rects)
	leaf, _ := split_tree_find_leaf(&after, at)
	if leaf >= 0 do d.r = rects[leaf]
	return
}

// The pointer moved with a session in hand: the preview goes where it would land.
split_drag_track :: proc(app: ^App_State, sheet: Rect, x, y: f32) {
	vis := &app.split_vis
	d := split_drop_target(app, sheet, x, y, app.sb_drag.src_idx)
	vis.drop_side = d.side
	if d.side == .None {
		vis.zone_alpha_sp.target = 0
		return
	}
	vis.drop_last = d.side
	to := [4]f32{d.r.x + 8, d.r.y + 8, d.r.w - 16, d.r.h - 16}
	sps := [4]^Spring{&vis.zone_x_sp, &vis.zone_y_sp, &vis.zone_w_sp, &vis.zone_h_sp}
	fresh := !vis.zone_has_pos || vis.zone_alpha_sp.value < 0.05
	for k in 0 ..< 4 {
		if fresh do sps[k]^ = spring_init(to[k])
		else do sps[k].target = to[k]
	}
	vis.zone_has_pos = true
	vis.zone_alpha_sp.target = 1
}

// Released at a point. False when there is no place there.
split_drag_drop :: proc(app: ^App_State, sheet: Rect, x, y: f32) -> bool {
	src := app.sb_drag.src_idx
	d := split_drop_target(app, sheet, x, y, src)
	if d.full do split_full_notice(app)
	if d.side == .None do return false
	if !sbsel_drop_in_split(app, d) && !split_put(app, src, d.anchor, d.side, d.whole, true, d.draft) do return false
	split_drag_end(app)
	return true
}

// The drag is over, nothing left to animate.
split_drag_end :: proc(app: ^App_State) {
	app.sb_drag = {}
	app.split_vis.morph_sp = spring_init(0.0)
	app.split_vis.drop_side = .None
	app.split_vis.zone_alpha_sp.target = 0
	app.split_vis.zone_has_pos = false
}

// Let go where there is no place for it: the card springs back into its sidebar row.
split_drag_settle :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	split_drag_redock(app)
	d := &app.sb_drag
	tx, ty := d.base_x, d.cur_y
	if rr, ok := sidebar_find_agent_rect(sg, d.src_idx); ok do tx, ty = rr.x, rr.y
	d.active = false
	d.detached = false
	d.settling = true
	d.lift_sp.target = 0
	d.settle_x_sp = Spring{value = d.cur_x, target = tx}
	d.settle_y_sp = Spring{value = d.cur_y, target = ty}
	app.split_vis.morph_sp.target = 0
	app.split_vis.drop_side = .None
	app.split_vis.zone_alpha_sp.target = 0
}

// Escape with a session in hand over the workspace puts it back.
split_drag_key :: proc(app: ^App_State, sg: ^Sidebar_Geom, ev: Event) -> bool {
	if ev.key != .Escape || !app.sb_drag.active || !app.sb_drag.detached do return false
	split_drag_settle(app, sg)
	return true
}

@(private = "file")
sd_test_app :: proc(n: int) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.group_count = 2
	app.agent_count = n
	for i in 0 ..< n {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2, term_slot = -1, browser_slot = -1, note_slot = -1}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true
	app.split_vis.resizing_div = -1
	// Split 0 = [s0 | s1], shown and focused on s0.
	app.splits[0] = Split_Tab{active = true, pane_count = 2}
	app.splits[0].panes[0] = 0
	app.splits[0].panes[1] = 1
	split_reset_weights(&app.splits[0])
	split_sync_ids_from_agents(app)
	app.active_agent = 0
	return app
}

@(test)
test_split_drag_moves_whole_pill :: proc(t: ^testing.T) {
	app := sd_test_app(3)
	defer free(app)
	row := Sidebar_Hit_Row{.Split, 0, 0, Rect{10, 100, 200, 30}}
	sg: Sidebar_Geom
	sg.rows[0] = row
	sg.row_count = 1

	// Grab the right half: still the whole split, not a pane drag.
	split_drag_arm(app, row, 180, 110)
	d := &app.sb_drag
	testing.expect_value(t, d.kind, Sidebar_Drag_Kind.Agent)
	testing.expect(t, d.split_drag)
	testing.expect_value(t, d.src_idx, 0)
	testing.expect_value(t, d.split_pane, 1)
	testing.expect_value(t, d.block_w, f32(200))

	// Inside the sidebar it floats as the pill, and settles back onto the pill's row.
	d.active = true
	split_drag_sync_detach(app)
	testing.expect(t, split_drag_floating(app))
	rr, ok := sidebar_find_agent_rect(&sg, d.src_idx)
	testing.expect(t, ok && rr == row.r, "settle target is the pill row")
	testing.expect_value(t, d.src_idx, d.orig_idx) // no reorder to commit
	testing.expect(t, app.splits[0].active && app.splits[0].pane_count == 2, "split unchanged")

	// A press without movement focuses the grabbed pane.
	split_drag_arm(app, row, 180, 110)
	testing.expect(t, split_drag_click(app))
	testing.expect_value(t, app.active_agent, 1)
	testing.expect_value(t, app.splits[0].focused, 1)
}

@(test)
test_split_drag_pane_out_of_sidebar :: proc(t: ^testing.T) {
	app := sd_test_app(3)
	defer free(app)
	row := Sidebar_Hit_Row{.Split, 0, 0, Rect{10, 100, 200, 30}}

	// Out past the sidebar edge the drag carries the grabbed pane only.
	split_drag_arm(app, row, 180, 110)
	app.sb_drag.active = true
	app.sb_drag.detached = true
	split_drag_sync_detach(app)
	testing.expect_value(t, app.sb_drag.src_idx, 1)
	testing.expect(t, !split_drag_floating(app))

	// Back inside: the whole pill again.
	split_drag_redock(app)
	testing.expect_value(t, app.sb_drag.src_idx, 0)
	testing.expect(t, split_drag_floating(app))

	// Dropped on the workspace beside another session: s1 leaves [s0|s1] and joins s2.
	app.sb_drag.detached = true
	split_drag_sync_detach(app)
	app.active_agent = 2
	testing.expect(t, split_put(app, app.sb_drag.src_idx, app.active_agent, .Right, true))
	si, _ := find_split_for_agent(app, 2)
	testing.expect(t, si >= 0)
	s1, _ := find_split_for_agent(app, 1)
	testing.expect_value(t, s1, si)
	s0, _ := find_split_for_agent(app, 0)
	testing.expect_value(t, s0, -1) // the old split had one pane left, so it dissolved
}
