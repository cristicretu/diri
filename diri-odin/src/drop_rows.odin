package diri

// ── Files on a session in the sidebar ────────────────────────────────────────
// A file dragged from Finder can go to any session in the list, not only the one on screen.
//
//   let go on a row       its session opens with the file where a drop there puts it: in a chat's
//                         message box, as a path in a terminal or a note
//   hold still on a row   the fill an open row has runs across it; when it is full, the session
//                         is open, and the file can be carried on into it
//   leave, or press Esc   what opened on the way shuts: the session that was on screen is back, one
//                         that was unread is unread again, folded projects are folded
//
// A folded project and "Show 2 more" open the same way, since the session may be in there, and the
// list scrolls while the file is near its end. A closed session takes a file but does not open by
// holding: opening it brings it back to the list. Browser pages and changes take no files.
//
// drop_overlay.odin asks which row is under the pointer and delivers; the row itself is drawn here.
// Cost: frames while something fills, none while the file rests on a row that is already open.
// Reduce Motion: nothing fills, the session opens after the same time.

DROP_ROW_WAIT_S :: f32(0.18) // passing over a row starts nothing
DROP_ROW_OPEN_S :: f32(0.70) // since the pointer came to the row

Drop_Hold_Kind :: enum u8 {
	None,
	Session,
	Project, // a folded one
	More,    // "Show 2 more"
}

Drop_Rows :: struct {
	// This frame's answer, for drop_build_surfaces.
	over:     bool, // over the sidebar: nothing under it takes the file
	row:      Drop_Surface, // kind .None: nothing here takes one
	// What the pointer is held on.
	hold:     Drop_Hold_Kind,
	id:       [64]u8, // the session's
	id_len:   int,
	grp:      int,
	t:        f32,
	// What opened by holding, until the file is dropped or gone.
	opened:   bool,
	from:     [64]u8, // on screen before; none: the new-session page
	from_len: int,
	now:      [64]u8, // on screen since
	now_len:  int,
	unread:   bool, // the one opened last was
	projects: [MAX_GROUPS]bool,
	more:     [MAX_GROUPS]bool,
}

// The pointer has a file over the list: rows stay where they are, as under a bare pointer.
drop_over :: proc(r: Rect) -> bool {
	return g_drop.hovering && r.w > 0 && rect_contains(r, g_drop.x, g_drop.y)
}

// How much of the row is filled, 0..1.
drop_hold_fill :: proc(s: ^Drop_Rows) -> f32 {
	return s.hold == .None ? 0 : clamp((s.t - DROP_ROW_WAIT_S) / (DROP_ROW_OPEN_S - DROP_ROW_WAIT_S), 0, 1)
}

@(private = "file")
drop_row_kind :: proc(app: ^App_State, idx: int) -> Drop_Target_Kind {
	if idx < 0 || idx >= app.agent_count do return .None
	switch row_kind(&app.agents[idx]) {
	case .Chat:     return .Chat
	case .Terminal: return .Terminal
	case .Note:     return .Note
	case .Browser, .Phone, .Diff, .Plugin:
	}
	return .None
}

// What is under the file in the list, and what holding still there opens.
@(private = "file")
drop_rows_find :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> (row: Drop_Surface, hold: Drop_Hold_Kind, grp: int) {
	grp = -1
	if !sbg_list_hit(sg, x, y) || sbu_moving(app) do return
	for ri in 0 ..< sg.row_count {
		r := sg.rows[ri]
		if r.kind != .Agent || sg.sbg.meta[ri].fade > 0.5 || !rect_contains(r.r, x, y) do continue
		kind := drop_row_kind(app, r.agent_idx)
		if kind == .None || ad_dissolving(r.agent_idx) do return
		row = {kind = kind, r = r.r, pane = -1, agent = r.agent_idx, row = true}
		if !sbg_is_settled(app, r.agent_idx) && r.agent_idx != app.active_agent do hold = .Session
		return
	}
	for g in 0 ..< sg.group_count {
		if app.groups[g].collapsed && sg.group_hdr_r[g].w > 0 && rect_contains(sg.group_hdr_r[g], x, y) do return {}, .Project, g
		if sg.sbg.more_n[g] > 0 && sg.sbg.more_r[g].w > 0 && rect_contains(sg.sbg.more_r[g], x, y) do return {}, .More, g
	}
	return
}

@(private = "file")
drop_rows_open :: proc(app: ^App_State, s: ^Drop_Rows, idx: int) {
	if !s.opened {
		s.opened = true
		s.from_len = app.active_agent >= 0 && app.active_agent < app.agent_count ? copy(s.from[:], agent_id(&app.agents[app.active_agent])) : 0
	} else {
		drop_rows_unread_again(app, s)
	}
	s.unread = app.agents[idx].unread != .No
	s.now_len = copy(s.now[:], agent_id(&app.agents[idx]))
	drop_rows_select(app, idx)
	haptic(.Alignment)
}

// Back and Forward (sidebar_nav.odin) learn of it only once the file is dropped there, and the floating
// sidebar stays out under the file.
@(private = "file")
drop_rows_select :: proc(app: ^App_State, idx: int) {
	was, peeking, peek := app.nav_hist.navigating, app.sidebar_peeking, app.peek_sp.target
	app.nav_hist.navigating = true
	select_agent(app, idx)
	app.nav_hist.navigating, app.sidebar_peeking, app.peek_sp.target = was, peeking, peek
}

// One that was opened only on the way to another: it was not read.
@(private = "file")
drop_rows_unread_again :: proc(app: ^App_State, s: ^Drop_Rows) {
	if idx := find_agent_idx_by_id(app, string(s.now[:s.now_len])); s.unread && idx >= 0 do status_mark_unread(app, idx)
	s.unread = false
}

// Projects and "Show 2 more" shut again, but for the one the file went into (-1: none).
@(private = "file")
drop_rows_fold :: proc(app: ^App_State, s: ^Drop_Rows, keep: int) {
	for g in 0 ..< app.group_count {
		if s.projects[g] {
			if g != keep do app.groups[g].collapsed = true
			else do project_collapse_note(app, g) // project_collapse.odin
		}
		if s.more[g] && g != keep do app.sbg.show_all[g] = false
	}
}

// The file was dropped: what opened stays, with the project the session on screen is in.
drop_rows_landed :: proc(app: ^App_State, s: ^Drop_Rows) {
	idx := app.active_agent
	if s.opened && (idx < 0 || idx >= app.agent_count || agent_id(&app.agents[idx]) != string(s.now[:s.now_len])) do drop_rows_unread_again(app, s)
	drop_rows_fold(app, s, idx >= 0 && idx < app.agent_count ? app.agents[idx].group : -1)
	if s.opened {
		app.nav_hist.last_seen_len = 0
		sidebar_nav_sync(app)
	}
	s^ = {}
}

// It left without landing.
@(private = "file")
drop_rows_back :: proc(app: ^App_State, s: ^Drop_Rows) {
	// Something else may have opened another session meanwhile, like a click on a notification: that stays.
	idx := app.active_agent
	if s.opened && idx >= 0 && idx < app.agent_count && agent_id(&app.agents[idx]) == string(s.now[:s.now_len]) {
		if s.from_len == 0 {
			start_new_chat_home(app, app.new_chat_group)
		} else if from := find_agent_idx_by_id(app, string(s.from[:s.from_len])); from >= 0 {
			drop_rows_select(app, from)
		}
		drop_rows_unread_again(app, s)
	}
	drop_rows_fold(app, s, -1)
	if s.over && !app.sidebar_open { // the floating sidebar came for the file
		app.sidebar_peeking = false
		app.peek_sp.target = 0
	}
	s^ = {}
}

// Once a frame, with the sidebar laid out and before the rest is. `sg` is the sidebar in view.
// `relayout`: the list changed.
drop_rows_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom, dt: f32) -> (relayout, anim: bool) {
	s := &g_drop.rows
	if !g_drop.hovering {
		if s^ == {} do return
		drop_rows_back(app, s)
		return true, true
	}
	x, y := g_drop.x, g_drop.y
	s.over = (app.sidebar_open || app.sidebar_peeking) && rect_contains(sg.bounds, x, y)
	s.row = {}
	hold: Drop_Hold_Kind
	grp := -1
	if s.over && !drop_blocked(app) {
		// Near an end the list scrolls, as it does for a row in hand.
		if vel := drag_edge_autoscroll_velocity(sg.list_vp_r, y); vel != 0 && rect_contains(sg.list_vp_r, x, y) {
			off := clamp(app.sidebar_scroll.offset + vel * dt, 0, max(0, app.sidebar_scroll.content_h - sg.list_vp_r.h))
			if abs(off - app.sidebar_scroll.offset) > 0.01 {
				app.sidebar_scroll.offset = off
				relayout, anim = true, true
			}
		}
		s.row, hold, grp = drop_rows_find(app, sg, x, y)
		// Files nobody can read: nothing to open a session for. Off a Mac what is dragged is known at the drop.
		if hold == .Session && g_drop.payload.items > 0 {
			if _, ok := drop_copy(s.row.kind, g_drop.payload, 0); !ok do hold = .None
		}
	}
	id := hold == .Session ? agent_id(&app.agents[s.row.agent]) : ""
	if hold != s.hold || grp != s.grp || id != string(s.id[:s.id_len]) {
		s.hold, s.grp, s.t = hold, grp, 0
		s.id_len = copy(s.id[:], id)
	}
	if s.hold == .None do return
	s.t += dt
	if s.t < DROP_ROW_OPEN_S do return relayout, true
	switch s.hold {
	case .None:
	case .Session:
		drop_rows_open(app, s, s.row.agent)
	case .Project:
		s.projects[grp] = true
		app.groups[grp].collapsed = false
		sb_anchor_group(app, grp) // sidebar_anchor.odin
		haptic(.Alignment)
	case .More:
		s.more[grp] = true
		app.sbg.show_all[grp] = true
		haptic(.Alignment)
	}
	s.hold, s.t, s.id_len = .None, 0, 0
	return true, true
}

// Under the rows' own marks and names.
drop_rows_draw :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme) {
	s := &g_drop.rows
	if !g_drop.hovering || !s.over do return
	r: Rect
	takes := false
	switch {
	case s.row.kind != .None:
		if at, ok := sidebar_find_agent_rect(sg, s.row.agent); ok do r = at
		takes = g_drop.accept || g_drop.payload.items <= 0
	case s.hold == .Project && s.grp < sg.group_count: r = sg.group_hdr_r[s.grp]
	case s.hold == .More && s.grp < sg.group_count:    r = sg.sbg.more_r[s.grp]
	}
	if r.w <= 0 do return
	rad := r.h * 0.5
	if f := drop_hold_fill(s); f > 0 && !sb_swipe_reduce_motion() {
		fill := th.active_fill
		fill[3] *= min(1, f * 6)
		draw_rect(dl, Rect{r.x, r.y, r.h + (r.w - r.h) * f, r.h}, fill, rad)
	}
	if takes {
		// The outline a message box has under a file (drop_draw).
		ring := th.focus_ring
		ring[3] = min(1, ring[3] * 1.6)
		draw_rect(dl, rect_inset(r, 0.75), {}, rad - 0.75, ring, 1.5)
	}
}

// Attachments waiting in the message box of session `idx`, on screen or not.
drop_attached :: proc(app: ^App_State, idx: int) -> int {
	if idx < 0 || idx == app.active_agent do return len(app.composer_attachments)
	return thread_draft_attached(app, idx) // thread_drafts.odin
}
