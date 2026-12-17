package diri

// ── A dragged row coming to rest ─────────────────────────────────────────────
// Let go, a lifted row (or project) springs into its slot. Picking up the next one doesn't cut that
// short: the one still landing moves to `sb_settle` and finishes there, drawn under the one in hand
// and over the list (dragged > settling > rest).
//
// The landing is kept in the list's own space (y + scroll offset), where a slot stays put when the
// list scrolls. Kept in window space it lags behind a scroll, and a slot that isn't on screen any
// more leaves it aimed at a place that has moved on.

// Where `d` comes to rest, in window points: its row, or the header of the collapsed project it went
// into. ok = false when neither is laid out.
sb_settle_target :: proc(app: ^App_State, sg: ^Sidebar_Geom, d: ^Sidebar_Drag_State) -> (x, y: f32, ok: bool) {
	switch d.kind {
	case .None:
	case .Agent:
		if d.src_idx < 0 || d.src_idx >= app.agent_count do return
		rr, listed := sidebar_find_agent_rect(sg, d.src_idx)
		// Just un-settled: its old row under Settled is still laid out until the next rebuild.
		if shelf := sg.sbg.shelf_r[1]; listed && shelf.w > 0 && rr.y >= shelf.y && !sbg_settled_now(app, d.src_idx) do listed = false
		if listed do return rr.x, rr.y, true
		if grp := app.agents[d.src_idx].group; grp >= 0 && grp < sg.group_count && sg.sbg.folder_vis[grp] {
			return sg.group_hdr_r[grp].x, sg.group_hdr_r[grp].y, true
		}
	case .Group:
		if d.src_idx >= 0 && d.src_idx < sg.group_count do return sg.group_hdr_r[d.src_idx].x, sg.group_lbl_y[d.src_idx], true
	}
	return
}

// Let go: from where it is drawn now to its slot.
sb_settle_begin :: proc(app: ^App_State, sg: ^Sidebar_Geom, d: ^Sidebar_Drag_State) {
	off := scroll_shown(&app.sidebar_scroll)
	tx, ty, ok := sb_settle_target(app, sg, d)
	if !ok do tx, ty = d.base_x, d.cur_y
	d.active, d.detached, d.settling = false, false, true
	d.lift_sp.target = 0
	d.settle_x_sp = Spring{value = d.cur_x, target = tx}
	d.settle_y_sp = Spring{value = d.cur_y + off, target = ty + off}
}

// Another press in the list: what is still landing goes on landing.
sb_settle_hand_over :: proc(app: ^App_State) {
	if app.sb_drag.settling do app.sb_settle = app.sb_drag
	app.sb_drag = {}
}

// Once a frame, with this frame's layout and scroll offset. True while it moves; cleared when there.
sb_settle_step :: proc(app: ^App_State, sg: ^Sidebar_Geom, d: ^Sidebar_Drag_State, dt: f32) -> bool {
	if !d.settling do return false
	off := scroll_shown(&app.sidebar_scroll)
	if tx, ty, ok := sb_settle_target(app, sg, d); ok do d.settle_x_sp.target, d.settle_y_sp.target = tx, ty + off
	moving := spring_step(&d.lift_sp, dt, 0.12)
	moving |= spring_step(&d.settle_x_sp, dt, 0.14, eps = SPRING_EPS_PX)
	moving |= spring_step(&d.settle_y_sp, dt, 0.14, eps = SPRING_EPS_PX)
	d.cur_x, d.cur_y = d.settle_x_sp.value, d.settle_y_sp.value - off
	if !moving && !sb_drag_as_card(app, d) do d^ = {}
	return moving
}

// Drawn as the preview card over the window instead of a row in the list: dragged out of the sidebar,
// or on its way back from there.
sb_drag_as_card :: proc(app: ^App_State, d: ^Sidebar_Drag_State) -> bool {
	return d.kind == .Agent && d.went_out && (d.detached || app.split_vis.morph_sp.value > 0.02)
}

// Row `idx` (or project) is still landing after a later one was picked up: the list leaves its slot empty.
sb_settling :: proc(app: ^App_State, kind: Sidebar_Drag_Kind, idx: int) -> bool {
	d := &app.sb_settle
	return d.settling && d.kind == kind && d.src_idx == idx && !d.split_drag
}

// The lifted row, split pill or project of one drag, over the rest of the list.
sb_draw_lifted :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, d: ^Sidebar_Drag_State, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> (ambient: bool) {
	if !(d.active || d.settling) || sb_drag_as_card(app, d) do return
	lift := clamp(d.lift_sp.value, 0, 1)
	r := Rect{d.cur_x, d.cur_y, d.block_w, d.block_h}
	in_hand := d == &app.sb_drag // the stack under a dragged selection belongs to this one
	if d.split_drag {
		return split_drag_draw_ghost(dl, app, d, in_hand, th, sm, mx, my) // split_drag.odin
	}
	if d.kind == .Agent && d.src_idx >= 0 && d.src_idx < app.agent_count {
		return sbg_draw_lifted_row(dl, sg, app, d.src_idx, r, lift, in_hand, th, sm, mx, my)
	}
	if d.kind != .Group || d.src_idx < 0 || d.src_idx >= sg.group_count do return
	if lift > 0.01 {
		card_r := Rect{r.x - 4, r.y - 4, r.w + 8, r.h + 6}
		draw_shadow(dl, card_r, 12.0, 18.0 * lift, 7.0 * lift, Color{0, 0, 0, (th.dark ? f32(0.46) : f32(0.16)) * lift})
		surf, bdr := surface_color(th, 3), th.border_strong
		surf[3] *= lift
		bdr[3] *= lift
		draw_rect(dl, card_r, surf, 12.0, bdr, 1.0)
	}
	return sbg_draw_floating_folder(dl, sg, app, d.src_idx, d.cur_x - d.base_x, d.cur_y - sg.group_lbl_y[d.src_idx], th, sm, mx, my)
}

// ── Follow-through ───────────────────────────────────────────────────────────
// What is inside the preview card trails the pointer: each moment of movement pushes it back, and the
// push dies away. A frame's movement is spread evenly over the frame, so the trail depends on how fast
// the hand goes and not on how many frames or events that took.

LAG_TAU :: f32(0.034)
LAG_PUSH :: f32(0.24) // points of trail per point moved, before any of it dies away

lag_step :: proc(lag: ^f32, moved, dt, limit: f32) -> bool {
	if moved == 0 && lag^ == 0 do return false
	if dt <= 0 do return true
	k := ease_k(dt, LAG_TAU)
	lag^ = clamp(lag^ * (1 - k) - LAG_PUSH * moved * k * LAG_TAU / dt, -limit, limit)
	if moved == 0 && abs(lag^) < 0.05 do lag^ = 0
	return lag^ != 0
}
