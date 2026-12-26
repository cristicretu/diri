package diri

// The sidebar keeps its place when rows above the ones in view come, go or change height
// (scroll_anchor.odin). One row can't be the anchor here: a session jumps to the top of its project when
// it gets a message, and the list must not follow it. So the rows in view are asked in order, and the
// first two that agree on how far the list moved are believed.

SB_ANCHOR_ROWS :: 40

Sb_Anchor_Row :: struct {
	id: u64,
	y:  f32, // on screen when the list was last scrolled
}

Sb_Anchor :: struct {
	rows:   [SB_ANCHOR_ROWS]Sb_Anchor_Row, // top to bottom
	n:      int,
	offset: f32,
	pin:    bool, // a header was clicked: rows[0] is it, and it stays under the pointer
}

// Every row and header with its place: rows in order, then headers.
@(private = "file")
sba_each :: proc(app: ^App_State, sg: ^Sidebar_Geom, data: rawptr, visit: proc(data: rawptr, id: u64, r: Rect)) {
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		#partial switch row.kind {
		case .Agent: if row.agent_idx >= 0 do visit(data, text_hash(agent_id(&app.agents[row.agent_idx])), row.r)
		}
	}
	for grp in 0 ..< sg.group_count {
		if sg.group_hdr_r[grp].w <= 0 do continue
		key := text_hash(sbg_group_key(app, grp))
		visit(data, key ~ 2, sg.group_hdr_r[grp])
		if sg.sbg.more_r[grp].w > 0 do visit(data, key ~ 5, sg.sbg.more_r[grp])
	}
	g := &sg.sbg
	for grp in 0 ..< sg.group_count do if g.quiet_r[grp].w > 0 do visit(data, text_hash(sbg_group_key(app, grp)) ~ 3, g.quiet_r[grp])
	if app.sbg.closed_open && !g.closed_stuck && !g.closed_low && g.closed_r.w > 0 do visit(data, 4, g.closed_r)
}

@(private = "file")
sba_pick :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	Pick :: struct {a: ^Sb_Anchor, vp: Rect}
	p := Pick{&app.sb_anchor, sg.list_vp_r}
	p.a.n, p.a.pin, p.a.offset = 0, false, app.sidebar_scroll.offset
	sba_each(app, sg, &p, proc(data: rawptr, id: u64, r: Rect) {
		p := (^Pick)(data)
		a := p.a
		if r.y < p.vp.y || r.y >= p.vp.y + p.vp.h do return
		if a.n == len(a.rows) && r.y >= a.rows[a.n - 1].y do return
		k := min(a.n, len(a.rows) - 1)
		for ; k > 0 && a.rows[k - 1].y > r.y; k -= 1 do a.rows[k] = a.rows[k - 1]
		a.rows[k] = {id, r.y}
		a.n = min(a.n + 1, len(a.rows))
	})
}

// The click at (x, y) may open or close what it is on: that stays where it is.
sb_anchor_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) {
	Hit :: struct {x, y: f32, row: Sb_Anchor_Row}
	h := Hit{x = x, y = y}
	sba_each(app, sg, &h, proc(data: rawptr, id: u64, r: Rect) {
		h := (^Hit)(data)
		if rect_contains(r, h.x, h.y) do h.row = {id, r.y}
	})
	if h.row.id == 0 do return
	a := &app.sb_anchor
	a.rows[0], a.n, a.offset, a.pin = h.row, 1, app.sidebar_scroll.offset, true
}

// A project was opened or closed: its header stays where it is.
sb_anchor_group :: proc(app: ^App_State, grp: int) {
	a := &app.sb_anchor
	if app.sidebar_scroll.offset != a.offset do return
	id := text_hash(sbg_group_key(app, grp)) ~ 2
	for r in a.rows[:a.n] do if r.id == id {
		a.rows[0], a.n, a.pin = r, 1, true
		return
	}
}

// Once a frame, with the list laid out: puts what was in view back where it was. True when the offset
// changed and the list must be laid out again.
sb_anchor_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> bool {
	a := &app.sb_anchor
	sa := &app.sidebar_scroll
	if sg.list_vp_r.w <= 0 || sg.list_vp_r.h <= 0 || sa.over != 0 do return false
	// At the top, what is new shows up at the top.
	if app.sbg.closed_move || sbu_moving(app) || sb_drag_floating(&app.sb_drag) || sb_drag_settling(&app.sb_settle) || sa.offset != a.offset || a.n == 0 || sa.offset <= 0 {
		sba_pick(app, sg)
		return false
	}
	Find :: struct {a: ^Sb_Anchor, d: [SB_ANCHOR_ROWS]f32, ok: [SB_ANCHOR_ROWS]bool}
	f := Find{a = a}
	sba_each(app, sg, &f, proc(data: rawptr, id: u64, r: Rect) {
		f := (^Find)(data)
		for k in 0 ..< f.a.n do if f.a.rows[k].id == id do f.d[k], f.ok[k] = r.y - f.a.rows[k].y, true
	})
	moved := f32(0)
	found := false
	outer: for i in 0 ..< a.n {
		if !f.ok[i] do continue
		if a.n == 1 do moved, found = f.d[i], true
		for j in i + 1 ..< a.n do if f.ok[j] && abs(f.d[j] - f.d[i]) < 0.01 {
			moved, found = f.d[i], true
			break outer
		}
	}
	if !found {
		sba_pick(app, sg)
		return false
	}
	to := clamp(sa.offset + moved, 0, max(0, sg.content_h - sg.list_vp_r.h))
	d := to - sa.offset
	sa.offset, a.offset = to, to
	if a.pin do a.n = 0 // done with: the rows in view again from the next frame
	if abs(d) < 0.01 do return false
	// Rows that were sent gliding to their new place are not going anywhere on screen.
	up := &app.sbg.up
	for g in 0 ..< app.group_count do if up.kicked[g] do app.groups[g].y_off_sp.value += d
	for i in 0 ..< app.agent_count {
		g := app.agents[i].group
		with_name := i < MAX_AGENTS && up.inside[i] && g >= 0 && g < MAX_GROUPS && up.kicked[g] // sidebar_gather.odin: moved by its project's name
		if app.sbg.kicked[i] && !with_name do app.agents[i].y_off_sp.value += d
	}
	return true
}
