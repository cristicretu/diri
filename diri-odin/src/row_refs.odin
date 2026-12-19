package diri

import "core:strings"

// An open menu, a swipe, a pressed row and the previous session each point at a sidebar row by its
// position, and they last for many frames. Rows move in between: a schedule or the phone starts a
// session, a close lands, the daemon's list arrives. So each one also remembers which session (or
// project) it meant, and is moved along with it. One whose row is gone is dropped, never handed to
// the row that took its place.

@(private = "file")
Row_Ref :: struct {
	idx:    int,
	id_buf: [512]u8,
	id_len: int, // 0 = nothing to follow
	group:  bool,
}

@(private = "file")
g_refs: struct {
	menu, swipe, swipe_home, drag, settle, prev: Row_Ref,
}

@(private = "file")
ref_id :: proc(app: ^App_State, idx: int, group: bool) -> string {
	if idx < 0 do return ""
	if !group do return idx < app.agent_count ? agent_id(&app.agents[idx]) : ""
	if idx >= app.group_count do return ""
	g := &app.groups[idx]
	return g.path_len > 0 ? strings.trim_right(string(g.path_buf[:g.path_len]), "/") : string(g.name_buf[:g.name_len])
}

// Where the thing at `idx` is now (-1 = gone). An `idx` other than the last one seen is a new choice.
@(private = "file")
ref_follow :: proc(app: ^App_State, r: ^Row_Ref, idx: int, live: bool, group := false) -> int {
	if !live || idx < 0 {
		r.id_len = 0
		return idx
	}
	if r.id_len > 0 && r.idx == idx && r.group == group {
		want := string(r.id_buf[:r.id_len])
		if ref_id(app, idx, group) == want do return idx
		r.idx = -1
		for i in 0 ..< (group ? app.group_count : app.agent_count) do if ref_id(app, i, group) == want {
			r.idx = i
			break
		}
		if r.idx < 0 do r.id_len = 0
		return r.idx
	}
	r.idx, r.group = idx, group
	r.id_len = copy(r.id_buf[:], ref_id(app, idx, group))
	return idx
}

// Twice a frame: once the rows are up to date and before any event reads them, and after the events.
row_refs_tick :: proc(app: ^App_State) {
	m := &app.ctx_menu
	on_group := m.target_kind == .Group || m.target_kind == .Island
	open := behavior_is_open(&app.beh, ID_CONTEXT_MENU) && (m.target_kind == .Agent || on_group)
	if i := ref_follow(app, &g_refs.menu, m.target_idx, open, on_group); i != m.target_idx {
		m.target_idx = i
		if i < 0 {
			for behavior_is_open(&app.beh, ID_CONTEXT_MENU) {
				if _, ok := behavior_dismiss_top(&app.beh); !ok do break
			}
		}
	}

	s := &app.sb_swipe
	s.idx = ref_follow(app, &g_refs.swipe, s.idx, s.mode == .Deciding || s.mode == .Swiping)
	if s.idx < 0 && (s.mode == .Deciding || s.mode == .Swiping) do s.mode, s.armed, s.off = .Idle, false, spring_init(0)
	s.shown_idx = ref_follow(app, &g_refs.swipe_home, s.shown_idx, true)

	d := &app.sb_drag
	if i := ref_follow(app, &g_refs.drag, d.src_idx, d.phase != nil, d.kind == .Group); i != d.src_idx {
		if i < 0 {
			d^ = {}
		} else {
			d.src_idx = i
			if _, pressed := d.phase.(Sidebar_Drag_Press); pressed { // pressed, not moved yet: it is still where it started
				d.orig_idx = i
				if d.kind != .Group do d.src_group, d.orig_group = app.agents[i].group, app.agents[i].group
			}
		}
	}

	if st := &app.sb_settle; true {
		i := ref_follow(app, &g_refs.settle, st.src_idx, st.phase != nil, st.kind == .Group)
		if i < 0 && st.phase != nil && st.kind != .Draft do st^ = {}
		else do st.src_idx = i
	}

	app.prev_active_agent = ref_follow(app, &g_refs.prev, app.prev_active_agent, true)
}

// ── The session a home @mention is about to open ─────────────────────────────

// Its id is the daemon's to choose, so it is known by not being one of the sessions there are now.
PENDING_NEWEST_WAIT :: 20

pending_newest_arm :: proc(app: ^App_State) {
	pending_newest_clear(app)
	app.pending_select_newest = true
	app.pending_newest_until = app.elapsed_sec + PENDING_NEWEST_WAIT
	for &th in app.client.state.threads do append(&app.pending_newest_known, strings.clone(th.id))
}

pending_newest_clear :: proc(app: ^App_State) {
	app.pending_select_newest = false
	for id in app.pending_newest_known do delete(id)
	clear(&app.pending_newest_known)
}

// Index in the daemon's list, -1 = not there yet. Its helpers (child sessions) arrive with it.
pending_newest_find :: proc(app: ^App_State) -> int {
	if !app.pending_select_newest do return -1
	if app.elapsed_sec > app.pending_newest_until {
		pending_newest_clear(app)
		return -1
	}
	search: for &th, i in app.client.state.threads {
		if len(th.parent_id) > 0 || len(th.event_route_id) > 0 do continue // a child, a schedule or a route's run
		for id in app.pending_newest_known do if id == th.id do continue search
		return i
	}
	return -1
}
