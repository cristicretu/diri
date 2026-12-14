package diri

// ── Drag to settle, drag back ────────────────────────────────────────────────
// A session dragged onto the Settled row lights it, and letting go there settles it as its Settle
// button does (the row crumbles in its place, archive_dissolve.odin). A settled session dragged up out
// of the open Settled list previews its landing slot live in its project (opening a hidden folder, or
// lighting a collapsed folder header); letting go there un-settles it into that slot. Let go anywhere
// else and the drag ends as before. A drag that carries the selection (sidebar_select.odin) settles or
// un-settles all of it.

Sbd_Target :: enum u8 {
	None,
	Settle,
	Unsettle,
}

Sbd_State :: struct {
	glow_sp:          Spring, // the Settled row lit under the pointer
	zone_sp:          Spring, // the live landing slot / collapsed folder highlight
	preview_unsettle: bool,   // dragged settled row(s) are projected into their project slot
}

// What letting go at (x, y) would do with the row being dragged.
sbd_target :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> Sbd_Target {
	d := &app.sb_drag
	if d.kind != .Agent || !d.active || d.detached || d.split_drag || !app.sbg.valid do return .None
	idx := d.src_idx
	if idx < 0 || idx >= app.agent_count || app.agents[idx].archived || !rect_contains(sg.list_vp_r, x, y) do return .None
	if sbg_settled_now(app, idx) {
		if z := sbd_zone(sg); z.h > 0 && rect_contains(z, x, y) do return .Unsettle
		return .None
	}
	#partial switch app.sbg.section[idx] {
	case .Ungrouped, .Pinned, .Active, .Thread_Group:
		if r := sg.sbg.shelf_r[1]; r.w > 0 && rect_contains(r, x, y) do return .Settle
	}
	return .None
}

// Whether row `idx` is currently being previewed back in its active project while dragged out of Settled.
sbd_previewing :: proc(app: ^App_State, idx: int) -> bool {
	if !app.sbd.preview_unsettle do return false
	d := &app.sb_drag
	if d.kind != .Agent || !d.active || d.detached || d.split_drag do return false
	if idx < 0 || idx >= app.agent_count || app.agents[idx].archived || !sbg_settled_now(app, idx) do return false
	if idx == d.src_idx do return true
	st := &app.sbsel
	if !st.drag_multi do return false
	id := agent_id(&app.agents[idx])
	for &it in st.drag[:st.drag_n] {
		if sbsel_id_str(&it) == id do return true
	}
	return false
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
	if app.sbd.preview_unsettle {
		app.sbd.preview_unsettle = false
		if t == .None do sbg_mark_dirty(app, true)
	}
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

// Highlight for a collapsed folder header receiving a dragged settled row, 0..1.
sbd_folder_glow :: proc(app: ^App_State, grp: int) -> f32 {
	if !app.sbd.preview_unsettle || grp < 0 || grp >= app.group_count || !app.groups[grp].collapsed do return 0
	k := clamp(app.sbd.zone_sp.value, 0, 1)
	if k < 0.01 do return 0
	d := &app.sb_drag
	if d.src_idx >= 0 && d.src_idx < app.agent_count && app.agents[d.src_idx].group == grp && sbd_previewing(app, d.src_idx) do return k
	st := &app.sbsel
	if st.drag_multi {
		for &it in st.drag[:st.drag_n] {
			idx := find_agent_idx_by_id(app, sbsel_id_str(&it))
			if idx >= 0 && app.agents[idx].group == grp && sbd_previewing(app, idx) do return k
		}
	}
	return 0
}

// Before the list is drawn: follows the pointer. True while a highlight or preview transition moves.
sbd_step :: proc(app: ^App_State, sg: ^Sidebar_Geom, mx, my, dt: f32) -> bool {
	t := sbd_target(app, sg, mx, my)
	s := &app.sbd
	want_preview := t == .Unsettle
	rebuilt := false
	if want_preview != s.preview_unsettle {
		s.preview_unsettle = want_preview
		sbg_mark_dirty(app, true)
		rebuilt = true
	}
	s.glow_sp.target = t == .Settle ? 1 : 0
	s.zone_sp.target = want_preview ? 1 : 0
	a := spring_step(&s.glow_sp, dt, 0.12)
	b := spring_step(&s.zone_sp, dt, 0.14)
	return a || b || rebuilt
}

// Subtle capsule landing slot drawn in place of a settled row previewed back in its project.
sbd_draw_slot :: proc(dl: ^Draw_List, r: Rect, idx: int, app: ^App_State, th: ^Theme) {
	if !sbd_previewing(app, idx) do return
	k := clamp(app.sbd.zone_sp.value, 0, 1)
	if k < 0.01 do return
	fill := th.hover_fill
	fill[3] *= k
	border := th.border
	border[3] *= k
	draw_rect(dl, r, fill, r.h * 0.5, border, 1.0)
}

// How far down the lifted row may go: a row that can be settled stops above the Settled row, so the
// row it is held over stays readable (sbg_drag_follow).
sbd_follow_limit :: proc(app: ^App_State, sg: ^Sidebar_Geom, hi: f32) -> f32 {
	d := &app.sb_drag
	r := sg.sbg.shelf_r[1]
	if d.split_drag || d.detached || r.w <= 0 || !app.sbg.valid || d.src_idx < 0 || d.src_idx >= app.agent_count do return hi
	if sbg_settled_now(app, d.src_idx) do return hi
	#partial switch app.sbg.section[d.src_idx] {
	case .Ungrouped, .Pinned, .Active, .Thread_Group:
		if stop := r.y - d.block_h - 2; stop > sg.list_vp_r.y do return min(hi, stop)
	}
	return hi
}
