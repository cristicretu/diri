package diri

// ── A drag in the sidebar ────────────────────────────────────────────────────
// What the pointer took hold of there, and how far the drag has got. A press becomes a drag once it has
// moved 4 pt; held in the list the rows make room for it; a session (or a split's pane) taken past the
// sidebar's edge is out over the workspace, and can come back; let go with nowhere to drop, it settles
// into its slot.

Sidebar_Drag_Kind :: enum u8 {
	Agent, // a session's row
	Split, // a split's pill (split_drag.odin)
	Group, // a project
}

// One at a time; nil: nothing is held.
Sidebar_Drag_Phase :: union {
	Sidebar_Drag_Press,
	Sidebar_Drag_Lifted,
	Sidebar_Drag_Out,
	Sidebar_Drag_Settling,
}

Sidebar_Drag_Press :: struct {} // down, not moved yet: let go here it is a click
Sidebar_Drag_Lifted :: struct {} // held in the list
Sidebar_Drag_Out :: struct {} // past the sidebar's edge: the card over the workspace

// Let go: the row springs into its slot.
Sidebar_Drag_Settling :: struct {
	x_sp, y_sp: Spring,
}

Sidebar_Drag_State :: struct {
	phase:      Sidebar_Drag_Phase,
	kind:       Sidebar_Drag_Kind,
	src_idx:    int, // Live index during drag (updates immediately as siblings glide!)
	orig_idx:   int, // Starting index when pointer went down
	src_group:  int, // Live project group (updates when dragged across projects!)
	orig_group: int, // Starting project group when pointer went down
	start_x:    f32,
	start_y:    f32,
	grab_dx:    f32,
	grab_dy:    f32,
	base_x:     f32,
	cur_x:      f32,
	cur_y:      f32,
	block_w:    f32,
	block_h:    f32,
	lift_sp:    Spring, // 0 -> 1 lifted shadow/elevation progress
	split_idx:  int, // kind .Split
	split_pane: int, // kind .Split: pane grabbed, carried alone once dragged out of the sidebar
}

// The pointer is carrying something (a press that has not moved is not a drag yet).
sb_drag_active :: proc(d: ^Sidebar_Drag_State) -> bool {
	switch _ in d.phase {
	case Sidebar_Drag_Lifted, Sidebar_Drag_Out:
		return true
	case Sidebar_Drag_Press, Sidebar_Drag_Settling:
	}
	return false
}

// Drawn away from its slot: carried, or on its way back.
sb_drag_floating :: proc(d: ^Sidebar_Drag_State) -> bool {
	switch _ in d.phase {
	case Sidebar_Drag_Lifted, Sidebar_Drag_Out, Sidebar_Drag_Settling:
		return true
	case Sidebar_Drag_Press:
	}
	return false
}

sb_drag_lifted :: proc(d: ^Sidebar_Drag_State) -> bool {
	_, ok := d.phase.(Sidebar_Drag_Lifted)
	return ok
}

sb_drag_out :: proc(d: ^Sidebar_Drag_State) -> bool {
	_, ok := d.phase.(Sidebar_Drag_Out)
	return ok
}

sb_drag_settling :: proc(d: ^Sidebar_Drag_State) -> bool {
	_, ok := d.phase.(Sidebar_Drag_Settling)
	return ok
}

// Held: a session, or a split (which is listed under its first session).
sb_drag_is_session :: proc(d: ^Sidebar_Drag_State) -> bool {
	return d.phase != nil && d.kind != .Group
}

sb_drag_is_group :: proc(d: ^Sidebar_Drag_State) -> bool {
	return d.phase != nil && d.kind == .Group
}

sb_drag_is_split :: proc(d: ^Sidebar_Drag_State) -> bool {
	return d.phase != nil && d.kind == .Split
}

// Let go: from where it is to its slot at (x, y).
sb_drag_settle :: proc(d: ^Sidebar_Drag_State, x, y: f32) {
	d.phase = Sidebar_Drag_Settling{x_sp = {value = d.cur_x, target = x}, y_sp = {value = d.cur_y, target = y}}
	d.lift_sp.target = 0
}

// One frame on the way back, towards where the slot is now. True while anything still moves; the drag is
// over when the row is in its slot and the card it may have been is gone.
sb_drag_settle_step :: proc(app: ^App_State, sg: ^Sidebar_Geom, lift_moving: bool, dt: f32) -> bool {
	d := &app.sb_drag
	s, settling := &d.phase.(Sidebar_Drag_Settling)
	if !settling do return false
	switch d.kind {
	case .Agent, .Split:
		if rr, ok := sidebar_find_agent_rect(sg, d.src_idx); ok do s.x_sp.target, s.y_sp.target = rr.x, rr.y
	case .Group:
		if d.src_idx >= 0 && d.src_idx < sg.group_count do s.x_sp.target, s.y_sp.target = sg.group_hdr_r[d.src_idx].x, sg.group_lbl_y[d.src_idx]
	}
	mx := spring_step(&s.x_sp, dt, 0.14)
	my := spring_step(&s.y_sp, dt, 0.14)
	d.cur_x, d.cur_y = s.x_sp.value, s.y_sp.value
	if !mx && !my && !lift_moving && d.lift_sp.value < 0.01 && app.split_vis.morph_sp.value < 0.01 do d^ = {}
	return mx || my
}
