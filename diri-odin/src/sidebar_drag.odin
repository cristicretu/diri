package diri

// ── A drag in the sidebar ────────────────────────────────────────────────────
// What the pointer took hold of there, and how far the drag has got. A press becomes a drag once it has
// moved 4 pt; held in the list the rows make room for it; a session (or a split's pane) taken past the
// sidebar's edge is out over the workspace, and can come back; let go with nowhere to drop, it settles
// into its slot.

Sidebar_Drag_Kind :: enum u8 {
	Agent, // a session's row
	Split, // a whole split, by its map (split_hold.odin)
	Group, // a project
	Draft, // a new session: its pane, or its row (split_hold.odin)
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

// Let go: the row springs into its slot (sidebar_drag_settle.odin).
Sidebar_Drag_Settling :: struct {
	x_sp: Spring,
	y_sp: Spring, // in the list's own space: y + the sidebar's scroll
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
	went_out:   bool, // was out at some point: the card's morph is this drag's
	split_idx:  int, // kind .Split
	serial:     u32, // kind .Draft: its pane, or the one it would become
	home:       bool, // kind .Draft: src_group's own draft (home_drafts.odin), in no pane yet
	from_title: bool, // a pane taken by its title: over the workspace from the start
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

// Both hold the same row or project: the one landing was caught again.
sb_drag_same :: proc(a, b: ^Sidebar_Drag_State) -> bool {
	return a.phase != nil && b.phase != nil && (a.kind == .Group) == (b.kind == .Group) && a.src_idx == b.src_idx && a.serial == b.serial
}
