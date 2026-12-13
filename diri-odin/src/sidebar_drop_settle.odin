package diri

// ── Drag to settle, drag back ────────────────────────────────────────────────
// A session dragged onto the Settled row lights it, and letting go there settles it as its Settle
// button does (the row crumbles in its place, archive_dissolve.odin). A settled session dragged up out
// of the open Settled list dims the list above the shelves behind a dashed outline; letting go there
// un-settles it, back into its project. Let go anywhere else and the drag ends as before.
// A drag that carries the selection (sidebar_select.odin) settles or un-settles all of it.

Sbd_Target :: enum u8 {
	None,
	Settle,
	Unsettle,
}

Sbd_State :: struct {
	glow_sp: Spring, // the Settled row lit under the pointer
	zone_sp: Spring, // the list dimmed behind the outline
}

SBD_DIM :: f32(0.45) // what the list keeps of its opacity under the outline

// What letting go at (x, y) would do with the row being dragged.
sbd_target :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> Sbd_Target {
	d := &app.sb_drag
	if d.kind != .Agent || !d.active || d.detached || d.split_drag || !app.sbg.valid do return .None
	idx := d.src_idx
	if idx < 0 || idx >= app.agent_count || app.agents[idx].archived || !rect_contains(sg.list_vp_r, x, y) do return .None
	#partial switch app.sbg.section[idx] {
	case .Ungrouped, .Pinned, .Active:
		if r := sg.sbg.shelf_r[1]; r.w > 0 && rect_contains(r, x, y) do return .Settle
	case .Settled:
		if z := sbd_zone(sg); z.h > 0 && rect_contains(z, x, y) do return .Unsettle
	}
	return .None
}

// The list a settled row goes back to: under the New row, above the shelves, on screen.
sbd_zone :: proc(sg: ^Sidebar_Geom) -> Rect {
	shelf := sg.sbg.shelf_r[0].w > 0 ? sg.sbg.shelf_r[0] : sg.sbg.shelf_r[1]
	if shelf.w <= 0 do return {}
	top := sg.list_vp_r.y + 2
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .New_Chat do continue
		top = max(top, sg.rows[ri].r.y + sg.rows[ri].r.h + 4)
		break
	}
	bot := min(shelf.y - 6, sg.list_vp_r.y + sg.list_vp_r.h - 2)
	if bot - top < SBG_SHELF_H do return {}
	return Rect{shelf.x, top, shelf.w, bot - top}
}

// Let go in the list. Settles or un-settles what is dragged and returns what it did; .None leaves
// the drop to the reorder.
sbd_drop :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> Sbd_Target {
	t := sbd_target(app, sg, x, y)
	if t == .None do return .None
	app.sbg.order.n = 0 // the reorder shown so far is not kept
	st := &app.sbsel
	one: [1]Sbsel_Id
	ids := one[:]
	if st.drag_multi {
		ids = st.drag[:st.drag_n]
	} else {
		sbsel_id_set(&one[0], agent_id(&app.agents[app.sb_drag.src_idx]))
	}
	for &d in ids {
		idx := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if idx < 0 do continue
		if t == .Settle && !sbg_settled_now(app, idx) do sbg_settle(app, idx, true)
		if t == .Unsettle && sbg_settled_now(app, idx) do sbg_unsettle(app, idx, true)
	}
	if st.drag_multi {
		st.drag_multi = false
		sbsel_clear(app)
	}
	return t
}

// The Settled row's light, 0..1 (sbg_draw_chrome).
sbd_glow :: proc(app: ^App_State) -> f32 {
	return clamp(app.sbd.glow_sp.value, 0, 1)
}

// Before the list is drawn: follows the pointer. True while a light or the dim is still moving.
sbd_step :: proc(app: ^App_State, sg: ^Sidebar_Geom, mx, my, dt: f32) -> bool {
	t := sbd_target(app, sg, mx, my)
	s := &app.sbd
	s.glow_sp.target = t == .Settle ? 1 : 0
	s.zone_sp.target = t == .Unsettle ? 1 : 0
	a := spring_step(&s.glow_sp, dt, 0.12)
	b := spring_step(&s.zone_sp, dt, 0.14)
	return a || b
}

// After the list's rows are drawn (from quad `q0`): the rows in the zone fade and the outline shows.
sbd_draw_zone :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, q0: i32) {
	k := clamp(app.sbd.zone_sp.value, 0, 1)
	if k < 0.01 do return
	z := sbd_zone(sg)
	if z.h <= 0 do return
	keep := 1 - (1 - SBD_DIM) * k
	for i in q0 ..< dl.count {
		q := &dl.quads[i]
		if !rect_contains(z, q.x + q.w * 0.5, q.y + q.h * 0.5) do continue
		q.a *= keep
		q.border_a *= keep
	}
	col := th.border_strong
	col[3] = clamp(col[3] * 1.4, 0.25, 0.65) * k
	draw_dashed_outline(dl, z, col, 7.0, 5.0, 1.25) // splits.odin's drop zone
}

// How far down the lifted row may go: a row that can be settled stops above the Settled row, so the
// row it is held over stays readable (sbg_drag_follow).
sbd_follow_limit :: proc(app: ^App_State, sg: ^Sidebar_Geom, hi: f32) -> f32 {
	d := &app.sb_drag
	r := sg.sbg.shelf_r[1]
	if d.split_drag || d.detached || r.w <= 0 || !app.sbg.valid || d.src_idx < 0 || d.src_idx >= app.agent_count do return hi
	#partial switch app.sbg.section[d.src_idx] {
	case .Ungrouped, .Pinned, .Active:
		if stop := r.y - d.block_h - 2; stop > sg.list_vp_r.y do return min(hi, stop)
	}
	return hi
}
