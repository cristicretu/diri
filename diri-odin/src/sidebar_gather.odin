package diri

import "core:math"
import "core:slice"

// ── Active chats on top ──────────────────────────────────────────────────────
// A small grip stands between New and the first project while a chat works or needs you. Dragged down,
// flicked, clicked or by its shortcut, the active chats of every project come up into two groups above
// the projects: Needs you and Working. The grip is then the edge between them and the projects, and the
// way back. What the list shows is saved (layout.json).
//
// There are two layouts of the same rows, made by the same code (sbg_lay): `home`, each chat in its
// project, and `up`, the active ones above. At rest one of them is the list. On the way both are laid
// out and every row stands between its two places (sbu_blend), so what is under the pointer is what is
// drawn, and a drag can stop anywhere.
//
// Order. Needs you: questions and failures, then what finished unseen. In each the longest there comes
// first, so a new one joins the end. The open session keeps its place until another is opened. Work that
// lasts less than SBU_SETTLE_S does not move a row. Nothing moves by itself under the pointer (sbg_ensure).
//
// Cost: the groups are sorted when the list is rebuilt; two layouts a frame only while it moves.

SBU_LABEL_H  :: f32(28)
SBU_GRIP_W   :: f32(32)
SBU_GRIP_HIT :: f32(7)   // above and below its middle
SBU_EDGE     :: f32(7)   // its middle from the end of the view when the edge itself is past it
SBU_ROOM     :: f32(16)  // what it keeps free of rows there
SBU_FLICK    :: f32(250) // pt/s
SBU_TIME     :: f32(0.28)
SBU_SETTLE_S :: i64(3)
SBU_AGAIN_S  :: f64(0.4) // a second press where the grip was means the grip, not the row that came there

Sbu_Class :: enum u8 {
	None,
	Stuck, // asks, or failed
	News,  // finished, not looked at
	Work,
}

Sbu_Pass :: enum u8 {
	Rest,
	Home,
	Up,
}

Sbu_State :: struct {
	on:     bool, // active chats are on top
	// Where each top-level session belongs, by index; `key` finds it again after indices moved.
	cls:    [MAX_AGENTS]Sbu_Class,
	at:     [MAX_AGENTS]i64, // since when
	busy:   [MAX_AGENTS]i64, // at work since, 0 = not
	key:    [MAX_AGENTS]u64,
	root:   [MAX_AGENTS]i16,
	known:  int,  // entries above
	sorted: bool, // they are of a list that is up: what is there keeps its place
	order:  [MAX_AGENTS]i16, // sbg.items index of each active session, in the order shown
	n:      int,
	need_n: int,  // the first of them: Needs you
	// The way there and back
	p:      Spring, // 0 = in their projects, 1 = on top
	go:     bool,   // on its way, or in hand
	src_up: bool,   // the list it left, whose scroll offset the sidebar keeps meanwhile
	over:   f32,    // pulled past the end
	slack:  f32,    // how far the grip is behind the pointer, soon nothing
	press:  bool,
	held:   bool,   // the press became a drag
	key_win: bool,  // the window had the keyboard when it was pressed
	y0, y, ly, p0, v, still: f32,
	tap_at: f64,
	tap_y:  f32,
	hov:    Spring,
	show:   Spring,
	// Rows glide after a rebuild (sbg_note_row_y); these are the parts of the list that are not rows.
	hdr_y:  [MAX_GROUPS]f32,
	hdr_d:  [MAX_GROUPS]f32,
	kicked: [MAX_GROUPS]bool,
	inside: [MAX_AGENTS]bool, // listed in its project
	lab_y:  f32,
	grip_y: f32,
	lab:    Spring,
	grip:   Spring,
	pass_n: u32,
	// Both layouts, while on the way: content y of every session listed
	pass:   Sbu_Pass,
	ys:     [2][MAX_AGENTS]f32,
	seen:   [2][MAX_AGENTS]bool,
}

// In Sbg_Geom.
Sbu_Geom :: struct {
	grip:      bool, // there is one
	grip_y:    f32,  // its middle
	home_y:    f32,  // on the way: its two ends
	up_y:      f32,
	pin_top:   f32,  // 0 ..= 1: it stands at that end of the view
	pin_bot:   f32,
	label:     [2]Rect, // Needs you, Working
	label_a:   [2]f32,
	more_fade: [MAX_GROUPS]f32,
}

// ── Which chats, in what order ──────────────────────────────────────────────

@(private = "file")
sbu_want :: proc(status: Thread_Status, woke: bool) -> Sbu_Class {
	switch status {
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready, .Failed: return .Stuck
	case .Completed: return .News
	case .Working, .Connecting: return .Work
	case .Idle, .Left_On:
	}
	return woke ? .News : .None
}

@(private = "file")
sbu_first :: proc(a, b: Sbu_Class) -> Sbu_Class {
	if a == .None do return b
	if b == .None do return a
	return min(a, b)
}

@(private = "file")
sbu_listed :: proc(s: Sbg_Section) -> bool {
	return s == .Active || s == .Pinned || s == .Ungrouped
}

// A session of the list, or a child of one, that is up with the active ones.
sbu_is_up :: proc(app: ^App_State, idx: int) -> bool {
	u := &app.sbg.up
	if idx < 0 || idx >= u.known do return false
	r := int(u.root[idx])
	return r >= 0 && r < u.known && u.cls[r] != .None
}

// Called at the end of every rebuild, and with `fresh` as the list is about to open.
sbu_sort :: proc(app: ^App_State, now: i64, fresh := false) {
	c := &app.sbg
	u := &c.up
	n := min(app.agent_count, MAX_AGENTS)
	fresh := fresh || !u.on || !u.sorted
	old_key, old_cls, old_at, old_busy, old_n := u.key, u.cls, u.at, u.busy, u.known
	want: [MAX_AGENTS]Sbu_Class
	open: [MAX_AGENTS]bool
	for i in 0 ..< n {
		r := i
		for steps := 0; c.parent[r] >= 0 && steps < 8; steps += 1 do r = int(c.parent[r])
		u.root[i] = i16(r)
		if !sbu_listed(c.section[r]) do continue
		k := sbu_want(resolve_agent_status(&app.agents[i]), c.woke[i])
		if i != r && k == .News do k = .None // a helper's answer is its parent's to read
		want[r] = sbu_first(want[r], k)
		if is_agent_visible(app, i) do open[r] = true
	}
	// A split is one place: what one of its panes needs, all of it does.
	sp_want: [MAX_SPLITS]Sbu_Class
	sp_open: [MAX_SPLITS]bool
	for write in ([2]bool{false, true}) do for i in 0 ..< n {
		r := int(u.root[i])
		si := sbu_listed(c.section[r]) ? split_row_of(app, i) : -1
		if si < 0 || si >= MAX_SPLITS do continue
		if write do want[r], open[r] = sp_want[si], sp_open[si]
		else do sp_want[si], sp_open[si] = sbu_first(sp_want[si], want[r]), sp_open[si] || open[r]
	}

	for i in 0 ..< n {
		a := &app.agents[i]
		id := agent_id(a)
		u.key[i] = len(id) > 0 ? text_hash(id) : 0
		u.cls[i], u.at[i], u.busy[i] = .None, 0, 0
		if int(u.root[i]) != i || !sbu_listed(c.section[i]) do continue
		was := -1
		if !fresh && u.key[i] != 0 {
			if i < old_n && old_key[i] == u.key[i] do was = i
			else do for j in 0 ..< old_n do if old_key[j] == u.key[i] {
				was = j
				break
			}
		}
		if want[i] == .Work do u.busy[i] = was >= 0 && old_busy[was] > 0 ? old_busy[was] : now
		if fresh {
			u.cls[i] = want[i]
			u.at[i] = c.sort_key[i]
			if want[i] == .Stuck && a.status_failed_at > 0 do u.at[i] = a.status_failed_at
			if want[i] == .News && a.status_completed_at > 0 do u.at[i] = a.status_completed_at
			continue
		}
		if was >= 0 do u.cls[i], u.at[i] = old_cls[was], old_at[was]
		if open[i] || want[i] == u.cls[i] do continue
		if want[i] == .Work && now - u.busy[i] < SBU_SETTLE_S {
			if t := u.busy[i] + SBU_SETTLE_S; c.next_wake == 0 || t < c.next_wake do c.next_wake = t
			continue
		}
		u.cls[i], u.at[i] = want[i], now
	}
	u.known, u.sorted = n, u.on
	// A split made since stands where its leading session does.
	for i in 0 ..< n {
		si := split_row_of(app, i)
		if si < 0 do continue
		lead := split_lead(app, si)
		if lead < 0 || lead >= n do continue
		r, l := u.root[i], u.root[lead]
		if sbu_listed(c.section[r]) && sbu_listed(c.section[l]) do u.cls[r], u.at[r] = u.cls[l], u.at[l]
	}

	Entry :: struct {
		cls: Sbu_Class,
		at:  i64,
		k:   i16,
	}
	list: [MAX_AGENTS]Entry
	u.n, u.need_n = 0, 0
	for k in 0 ..< c.count {
		it := c.items[k]
		if it.depth != 0 || u.cls[it.idx] == .None do continue
		list[u.n] = {u.cls[it.idx], u.at[it.idx], i16(k)}
		if u.cls[it.idx] != .Work do u.need_n += 1
		u.n += 1
	}
	slice.sort_by(list[:u.n], proc(x, y: Entry) -> bool {
		if x.cls != y.cls do return x.cls < y.cls
		if x.at != y.at do return x.at < y.at
		return x.k < y.k
	})
	for e, k in list[:u.n] do u.order[k] = e.k
}

// ── Layout ──────────────────────────────────────────────────────────────────

@(private = "file") g_sbu_up: Sidebar_Geom // the `up` layout, while on the way

// What sbg_layout calls: the list at rest, or between its two layouts.
sbu_layout :: proc(app: ^App_State, sg: ^Sidebar_Geom, inner_x, inner_w, y_in, top_y, row_h, row_step: f32) -> f32 {
	c := &app.sbg
	u := &c.up
	c.pass += 1
	shown := scroll_shown(&app.sidebar_scroll)
	defer c.kick = false
	if !u.go {
		u.pass = .Rest
		y := sbg_lay(app, sg, inner_x, inner_w, y_in, top_y, row_h, row_step, shown, u.on)
		sbu_pin(sg, 1 if u.on else 0)
		return y
	}
	home_s, up_s := u.src_up ? 0 : shown, u.src_up ? shown : 0
	b := &g_sbu_up
	b^ = sg^
	for ri in 0 ..< sg.row_count { // Search and New
		sg.rows[ri].r.y += shown - home_s
		b.rows[ri].r.y += shown - up_s
	}
	u.seen = {}
	u.pass = .Home
	yh := sbg_lay(app, sg, inner_x, inner_w, y_in + shown - home_s, top_y, row_h, row_step, home_s, false)
	u.pass = .Up
	yu := sbg_lay(app, b, inner_x, inner_w, y_in + shown - up_s, top_y, row_h, row_step, up_s, true)
	u.pass = .Rest
	for i in 0 ..< min(app.agent_count, MAX_AGENTS) {
		u.ys[0][i] -= home_s
		u.ys[1][i] -= up_s
	}
	sbu_blend(app, sg, b, top_y, row_h)
	return u.src_up ? yu : yh
}

// The groups above the projects. Called by sbg_lay through its own way of listing a row.
sbu_label :: proc(sg: ^Sidebar_Geom, work: bool, x, w, y: f32) -> f32 {
	sg.sbg.up.label[work ? 1 : 0] = Rect{x, y, w, SBU_LABEL_H}
	sg.sbg.up.label_a[work ? 1 : 0] = 1
	return y + SBU_LABEL_H
}

// The part of the view the grip can stand in: Closed's name has an end of it while it stays there.
@(private = "file")
sbu_view :: proc(sg: ^Sidebar_Geom) -> (top, bot: f32) {
	g := &sg.sbg
	top, bot = sg.list_vp_r.y, sg.list_vp_r.y + sg.list_vp_r.h
	if g.closed_stuck do top += SBG_SHELF_H
	if g.closed_low do bot -= SBG_SHELF_H + 4
	return
}

// The edge can be past either end of the view. The grip then waits there, in room of its own.
@(private = "file")
sbu_pin :: proc(sg: ^Sidebar_Geom, p: f32) {
	g := &sg.sbg.up
	if !g.grip || p <= 0 do return
	top, bot := sbu_view(sg)
	g.pin_top = clamp((top + SBU_EDGE - g.grip_y) / 20, 0, 1) * p
	g.pin_bot = clamp((g.grip_y - (bot - SBU_EDGE)) / 20, 0, 1) * p
	at := clamp(g.grip_y, top + SBU_EDGE, max(top + SBU_EDGE, bot - SBU_EDGE))
	g.grip_y += (at - g.grip_y) * p
}

@(private = "file")
sbu_smooth :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}

// A chat on its way up: it goes from its project (from `out` until `gone`), and is there again at the top
// once the grip has passed its place (from `back` until `there`). In parts of the whole pull.
@(private = "file")
Sbu_Trip :: struct {
	out, gone, back, there: f32,
}

// The place a chat leaves, closing behind it.
@(private = "file")
Sbu_Leaf :: struct {
	y, h, closed: f32,
}

// A part of the list that is in both layouts, for what is in only one of them to go along with.
@(private = "file")
Sbu_Stay :: struct {
	home, up, d, y: f32,
}

// Puts every part of `sg` (each chat in its project) on its way to its place in `b` (the active ones on top).
// Under the grip the list goes with it as one piece, and closes up where chats leave. Over it their places
// are uncovered from the top down. Nothing passes through anything else, so nothing has to give way.
@(private = "file")
sbu_blend :: proc(app: ^App_State, sg, b: ^Sidebar_Geom, top, row_h: f32) {
	c := &app.sbg
	u := &c.up
	g, bg := &sg.sbg, &b.sbg
	p := clamp(u.p.value, 0, 1)
	view := sg.list_vp_r.h
	n := min(app.agent_count, MAX_AGENTS)
	step := row_h + 2

	// The grip leads.
	sbu_pin(b, 1)
	g.up.grip, g.up.pin_top, g.up.pin_bot = u.n > 0, bg.up.pin_top * p, bg.up.pin_bot * p
	edge := 0 < u.n ? bg.up.label[u.need_n > 0 ? 0 : 1].y : top // where the groups begin
	edge = max(edge, top)
	depth := clamp(bg.up.grip_y - edge, 1, max(1, view))
	g.up.home_y, g.up.up_y = g.up.grip_y, bg.up.grip_y
	g.up.grip_y += (g.up.up_y - g.up.home_y) * p + u.over
	// When the grip is past a place that ends at `bottom`.
	passed :: proc(bottom, edge, depth: f32) -> (from, to: f32) {
		to = clamp((bottom + 5 - edge) / depth, min(1, 24 / depth), 1)
		return max(0, to - 20 / depth), to
	}

	// 1. When each chat goes. The rows of a split, and a session with its helpers, leave together.
	trip: [MAX_AGENTS]Sbu_Trip
	goes: [MAX_AGENTS]bool
	leaf: [96]Sbu_Leaf
	leaf_n := 0
	plan :: proc(u: ^Sbu_State, trip: ^[MAX_AGENTS]Sbu_Trip, goes: ^[MAX_AGENTS]bool, i, lead: int, last, top, row_h, edge, depth: f32) {
		if !u.seen[1][i] do return
		back, there := passed(max(last, u.ys[1][i]) + top + row_h, edge, depth)
		gone, _ := passed(max(last, u.ys[1][lead]) + top + row_h, edge, depth)
		trip[i] = {max(0, gone - 56 / depth), gone, back, there}
		goes[i] = true
	}
	for o in 0 ..< u.n {
		k0 := int(u.order[o])
		root := int(c.items[k0].idx)
		lead := root
		si := split_row_of(app, root)
		panes: [SX_PANES]int
		panes_n := si >= 0 ? split_rows(app, si, &panes) : 0
		for q in panes[:panes_n] do if q >= 0 && q < n && u.seen[1][q] {
			lead = q
			break
		}
		if !u.seen[1][lead] do continue
		last := min(f32) // a split is there once there is room for all of it
		for q in panes[:panes_n] do if q >= 0 && q < n && u.seen[1][q] do last = max(last, u.ys[1][q])
		plan(u, &trip, &goes, root, lead, last, top, row_h, edge, depth)
		for k := k0 + 1; k < c.count && c.items[k].depth > 0; k += 1 do plan(u, &trip, &goes, int(c.items[k].idx), lead, last, top, row_h, edge, depth)
		for q in panes[:panes_n] do if q >= 0 && q < n do plan(u, &trip, &goes, q, lead, last, top, row_h, edge, depth) // a pane that is nobody's child
	}
	for i in 0 ..< n {
		y := u.ys[0][i] + top
		if !goes[i] || !u.seen[0][i] || y < top - step || y > top + view || leaf_n >= len(leaf) do continue
		from := (trip[i].out + trip[i].gone) * 0.5
		leaf[leaf_n] = {y, step, sbu_smooth((p - from) / max(0.01, 1 - from))}
		leaf_n += 1
	}

	// 2. Where a part of the list is now that is at `home` in one layout and at `up` in the other: the way
	// there is even, except that a place stays open until its chat has left it.
	Way :: struct {
		leaf:        []Sbu_Leaf,
		p, far, top: f32,
	}
	// With the edge past the end of the view the grip stops there, and the list goes no further than it does.
	w := Way{leaf[:leaf_n], p, bg.up.pin_bot > 0 && g.up.up_y > g.up.home_y ? g.up.up_y - g.up.home_y : view + 40, top}
	held :: proc(w: ^Way, home: f32) -> (d: f32) {
		for l in w.leaf do if l.y < home - 1 do d += l.h * (w.p - l.closed)
		return
	}
	at :: proc(w: ^Way, home, up: f32) -> f32 {
		return home + min(up - home, w.far) * w.p + held(w, home)
	}
	stay: [MAX_AGENTS + MAX_GROUPS]Sbu_Stay
	stay_n := 0
	for i in 0 ..< n do if !goes[i] && u.seen[0][i] && u.seen[1][i] {
		h, up := u.ys[0][i] + top, u.ys[1][i] + top
		stay[stay_n] = {h, up, 0, at(&w, h, up)}
		stay_n += 1
	}
	for grp in 0 ..< sg.group_count do if g.folder_vis[grp] && bg.folder_vis[grp] {
		h, up := sg.group_hdr_r[grp].y, b.group_hdr_r[grp].y
		stay[stay_n] = {h, up, 0, at(&w, h, up)}
		stay_n += 1
	}
	for &s in stay[:stay_n] { // how far each goes without the places that close over it
		s.d = min(s.up - s.home, w.far)
		for l in w.leaf do if l.y < s.home - 1 do s.d += l.h
	}
	// What is listed only with the projects, or only with the active ones up, goes with what is over it.
	from_home :: proc(w: ^Way, stay: []Sbu_Stay, home: f32) -> f32 {
		best, first := -1, -1
		for s, k in stay {
			if s.home <= home && (best < 0 || s.home > stay[best].home) do best = k
			if first < 0 || s.home < stay[first].home do first = k
		}
		if best < 0 do best = first
		y := home + (best < 0 ? 0 : stay[best].d * w.p)
		for l in w.leaf do if l.y < home - 1 do y -= l.h * l.closed
		return y
	}
	from_up :: proc(stay: []Sbu_Stay, up: f32) -> f32 {
		best := -1
		for s, k in stay do if s.up <= up && (best < 0 || s.up > stay[best].up) do best = k
		return best < 0 ? up : up + stay[best].y - stay[best].up
	}
	leaving, coming := sbu_smooth(p * 2), 1 - sbu_smooth(p * 2 - 1) // how much of those is gone

	// 3. Where each session is, and how much of it is gone.
	ny, fade: [MAX_AGENTS]f32
	for i in 0 ..< n {
		h, up := u.ys[0][i] + top, u.ys[1][i] + top
		sh, su := u.seen[0][i], u.seen[1][i]
		if goes[i] {
			tr := trip[i]
			if p >= tr.back || !sh {
				a := sbu_smooth((p - tr.back) / max(0.01, tr.there - tr.back))
				ny[i], fade[i] = up + (1 - a) * 6, 1 - a
			} else {
				ny[i] = from_home(&w, stay[:stay_n], h)
				fade[i] = sbu_smooth((p - tr.out) / max(0.01, tr.gone - tr.out))
			}
		} else if sh && su do ny[i] = at(&w, h, up)
		else if sh do ny[i], fade[i] = from_home(&w, stay[:stay_n], h), leaving
		else if su do ny[i], fade[i] = from_up(stay[:stay_n], up), coming
	}

	// 4. The rows. Those only `b` has are added at the end, in its order, so a split's stay together.
	in_b: [MAX_AGENTS]i16
	in_a: [MAX_AGENTS]bool
	for i in 0 ..< n do in_b[i] = -1
	for ri in 0 ..< b.row_count do if r := b.rows[ri]; r.kind == .Agent && r.agent_idx >= 0 && r.agent_idx < n do in_b[r.agent_idx] = i16(ri)
	other :: proc(b: ^Sidebar_Geom, r: Sidebar_Hit_Row) -> int {
		for ri in 0 ..< b.row_count do if o := b.rows[ri]; o.kind == r.kind && o.agent_idx == r.agent_idx && o.split_idx == r.split_idx do return ri
		return -1
	}
	put :: proc(sg: ^Sidebar_Geom, ri: int, y: f32) {
		d := y - sg.rows[ri].r.y
		sg.rows[ri].r.y += d
		sg.sbg.act_r[ri].y += d
		sg.row_close_r[ri].y += d
	}
	take :: proc(sg: ^Sidebar_Geom, ri: int, b: ^Sidebar_Geom, bi: int) {
		sg.rows[ri], sg.row_close_r[ri] = b.rows[bi], b.row_close_r[bi]
		sg.sbg.meta[ri], sg.sbg.act_r[ri] = b.sbg.meta[bi], b.sbg.act_r[bi]
	}
	at_b: [192]i16
	for ri in 0 ..< b.row_count do at_b[ri] = -1
	rows_a := sg.row_count
	for ri in 0 ..< rows_a {
		row := sg.rows[ri]
		if row.kind == .Agent && row.agent_idx >= 0 && row.agent_idx < n {
			i := row.agent_idx
			in_a[i] = true
			bi := int(in_b[i])
			if bi >= 0 do at_b[bi] = i16(ri)
			if bi >= 0 && goes[i] && p >= trip[i].back do take(sg, ri, b, bi)
			put(sg, ri, ny[i])
			g.meta[ri].fade = fade[i]
			continue
		}
		bi := other(b, row)
		if bi < 0 {
			put(sg, ri, from_home(&w, stay[:stay_n], row.r.y))
			g.meta[ri].fade = leaving
			continue
		}
		at_b[bi] = i16(ri)
		put(sg, ri, at(&w, row.r.y, b.rows[bi].r.y))
	}
	for bi in 0 ..< b.row_count {
		if at_b[bi] >= 0 || sg.row_count >= len(sg.rows) do continue
		ri := sg.row_count
		take(sg, ri, b, bi)
		if r := b.rows[bi]; r.kind == .Agent && r.agent_idx >= 0 && r.agent_idx < n {
			if in_a[r.agent_idx] do continue
			put(sg, ri, ny[r.agent_idx])
			g.meta[ri].fade = fade[r.agent_idx]
		} else do g.meta[ri].fade = coming
		at_b[bi] = i16(ri)
		sg.row_count += 1
	}
	// Panes without a session go with the pane next to them.
	splits_a := g.split_n
	for s in bg.splits[:bg.split_n] {
		have := -1
		for k in 0 ..< splits_a do if g.splits[k].si == s.si do have = k
		if have < 0 {
			if g.split_n >= MAX_SPLITS || s.n == 0 || at_b[s.ri] < 0 do continue
			have = g.split_n
			g.splits[have] = s
			g.splits[have].ri = int(at_b[s.ri])
			g.split_n += 1
		}
	}
	for &s in g.splits[:g.split_n] {
		if s.n == 0 do continue
		near := -1 // a pane with a session
		for k in 0 ..< s.n do if sg.rows[s.ri + k].kind == .Agent {
			near = k
			break
		}
		if near >= 0 do for k in 0 ..< s.n do if sg.rows[s.ri + k].kind != .Agent {
			put(sg, s.ri + k, sg.rows[s.ri + near].r.y + f32(k - near) * step)
			g.meta[s.ri + k].fade = g.meta[s.ri + near].fade
		}
		d := sg.rows[s.ri].r.y - s.r.y
		s.r.y += d
		s.map_r.y += d
	}

	// 5. Projects, and what is under them.
	go :: proc(w: ^Way, a: ^Rect, b: Rect) {
		if a.w > 0 && b.w > 0 do a.y = at(w, a.y, b.y)
	}
	for grp in 0 ..< sg.group_count {
		if g.folder_vis[grp] {
			d := at(&w, sg.group_hdr_r[grp].y, b.group_hdr_r[grp].y) - sg.group_hdr_r[grp].y
			sg.group_hdr_r[grp].y += d
			sg.group_plus_r[grp].y += d
			sg.group_lbl_y[grp] += d
		}
		sg.group_end_y[grp] = at(&w, sg.group_end_y[grp], b.group_end_y[grp])
		am, bm := &g.more_r[grp], bg.more_r[grp]
		if am.w > 0 && bm.w > 0 {
			go(&w, am, bm)
			if p > 0.5 do g.more_n[grp] = bg.more_n[grp]
		} else if am.w > 0 {
			am.y = from_home(&w, stay[:stay_n], am.y)
			g.up.more_fade[grp] = leaving
		} else if bm.w > 0 {
			am^ = bm
			am.y = from_up(stay[:stay_n], bm.y)
			g.more_n[grp] = bg.more_n[grp]
			g.up.more_fade[grp] = coming
		}
		go(&w, &g.quiet_r[grp], bg.quiet_r[grp])
	}
	go(&w, &g.quiet_more_r, bg.quiet_more_r)
	go(&w, &g.closed_more_r, bg.closed_more_r)
	go(&w, &g.closed_r, bg.closed_r)
	g.closed_y = at(&w, g.closed_y, bg.closed_y)
	if u.src_up do g.closed_stuck, g.closed_low = bg.closed_stuck, bg.closed_low

	// 6. The names of the groups.
	for k in 0 ..< 2 {
		r := bg.up.label[k]
		if r.w <= 0 do continue
		from, to := passed(r.y + r.h, edge, depth)
		a := sbu_smooth((p - from) / max(0.01, to - from))
		r.y += (1 - a) * 6
		g.up.label[k], g.up.label_a[k] = r, a
	}
}

// ── Glide after a rebuild ───────────────────────────────────────────────────

// Called for a project's header before its rows. While the active chats are on top, chats come and go
// all day, so what is under them moves as one piece; its rows are told what the header already does.
sbu_note_header :: proc(app: ^App_State, grp: int, rel_y: f32) {
	c := &app.sbg
	u := &c.up
	if u.pass != .Rest do return
	u.hdr_d[grp] = 0
	if c.kick && u.on && u.pass_n == c.pass - 1 {
		if d := u.hdr_y[grp] - rel_y; abs(d) > 0.5 {
			app.groups[grp].y_off_sp.value += d
			app.groups[grp].y_off_sp.target = 0
			u.hdr_d[grp], u.kicked[grp] = d, true
		}
	}
	u.hdr_y[grp] = rel_y
}

// The name Working and the grip, after everything above the projects.
sbu_note_rest :: proc(app: ^App_State, sg: ^Sidebar_Geom, off: f32) {
	c := &app.sbg
	u := &c.up
	if u.pass != .Rest do return
	g := &sg.sbg.up
	lab, grip := g.label[1].y + off, g.grip_y + off
	if c.kick && u.on && u.pass_n == c.pass - 1 {
		if g.label[1].w > 0 && u.lab_y != 0 do u.lab.value += u.lab_y - lab
		if g.grip && u.grip_y != 0 do u.grip.value += u.grip_y - grip
	}
	u.lab_y = g.label[1].w > 0 ? lab : 0
	u.grip_y = g.grip ? grip : 0
}

// ── Motion ──────────────────────────────────────────────────────────────────

sbu_moving :: proc(app: ^App_State) -> bool {return app.sbg.up.go}

@(private = "file")
sbu_start :: proc(app: ^App_State) -> bool {
	u := &app.sbg.up
	if u.go do return true
	if sb_drag_active(&app.sb_drag) || app.sbg.closed_move do return false
	if !u.on do sbu_sort(app, diri_now_unix(), true)
	if u.n == 0 do return false
	scroll_area_still(&app.sidebar_scroll)
	u.go, u.src_up, u.over = true, u.on, 0
	u.p = {value = u.on ? 1 : 0, target = u.on ? 1 : 0}
	return true
}

@(private = "file")
sbu_arrive :: proc(app: ^App_State) {
	u := &app.sbg.up
	u.p = {value = u.on ? 1 : 0, target = u.on ? 1 : 0}
	u.go, u.over = false, 0
	if u.on != u.src_up do app.sidebar_scroll.offset = 0 // the other list begins at its top
	u.sorted = u.on
	u.pass_n = 0
	u.lab, u.grip = {}, {}
}

// The keyboard gets there at once; the pointer sees the chats go.
sbu_toggle :: proc(app: ^App_State, animate: bool) {
	u := &app.sbg.up
	u.press, u.held = false, false
	if !sbu_start(app) {
		if u.on && u.n == 0 && !u.go do u.on, u.sorted = false, false // nothing up there: the same list either way
		return
	}
	u.on = !u.on
	u.p.target = u.on ? 1 : 0
	if !animate || sb_swipe_reduce_motion() do sbu_arrive(app)
}

// How far the grip goes.
@(private = "file")
sbu_travel :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> f32 {
	return max(sg.sbg.up.up_y - sg.sbg.up.home_y, app.sbg.up.p0 > 0 ? 60 : 40)
}

// Once a frame, with the list laid out. `relayout`: it has moved since.
sbu_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom, mx, my, dt: f32) -> (relayout, moving: bool) {
	u := &app.sbg.up
	g := &sg.sbg.up
	hov := u.press || (!u.go && sbu_grip_hit(sg, mx, my))
	u.hov.target = hov ? 1 : 0
	u.show.target = g.grip ? 1 : 0
	moving |= spring_step(&u.hov, dt, 0.16)
	moving |= spring_step(&u.show, dt, 0.2)
	moving |= spring_step(&u.lab, dt, 0.15, eps = SPRING_EPS_PX)
	moving |= spring_step(&u.grip, dt, 0.16, eps = SPRING_EPS_PX)
	if u.press && u.key_win && !diri_os_window_is_key() do sbu_drop(app)
	if !u.go do return
	if u.held {
		if u.y != u.ly do u.v, u.still = (u.y - u.ly) / max(dt, 1.0 / 240), 0
		else do u.still += dt
		u.ly = u.y
		if g.up_y == 0 && g.home_y == 0 do return true, true // not laid out both ways yet
		u.slack *= math.exp(-14 * dt)
		q := u.p0 + (u.y - u.y0 - u.slack) / sbu_travel(app, sg)
		u.p.value, u.p.vel = clamp(q, 0, 1), 0
		u.over = q > 1 && !sb_swipe_reduce_motion() ? min(24, (q - 1) * 60) : 0
		return true, true
	}
	going := spring_step(&u.p, dt, SBU_TIME, eps = 0.0015)
	u.over *= math.exp(-14 * dt)
	if !going && u.over < 0.3 do sbu_arrive(app)
	return true, true
}

// ── The grip ────────────────────────────────────────────────────────────────

sbu_grip_hit :: proc(sg: ^Sidebar_Geom, x, y: f32) -> bool {
	g := &sg.sbg.up
	v := sg.list_vp_r
	return g.grip && abs(y - g.grip_y) <= SBU_GRIP_HIT && x >= v.x && x < v.x + v.w && g.grip_y > v.y
}

// A press on it. True: it was the grip's.
sbu_mouse_down :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	u := &app.sbg.up
	if u.tap_at > 0 && app.elapsed_sec - u.tap_at < SBU_AGAIN_S && abs(y - u.tap_y) < 10 && rect_contains(sg.list_vp_r, x, y) {
		u.tap_at = 0
		sbu_toggle(app, true)
		return true
	}
	if !sbu_grip_hit(sg, x, y) do return false
	u.press, u.held = true, false
	u.y0, u.y, u.ly, u.v, u.still = y, y, y, 0, 0
	u.key_win = diri_os_window_is_key()
	return true
}

sbu_mouse_move :: proc(app: ^App_State, y: f32) -> bool {
	u := &app.sbg.up
	if !u.press do return false
	u.y = y
	if u.held || abs(y - u.y0) < 4 do return true
	if !sbu_start(app) {
		u.press = false
		return true
	}
	u.held, u.p0, u.ly = true, clamp(u.p.value, 0, 1), y
	u.slack = y - u.y0 // what it took to tell a drag from a click is made up on the way, not in one leap
	return true
}

sbu_mouse_up :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	u := &app.sbg.up
	if !u.press do return
	u.press = false
	if !u.held {
		u.tap_at, u.tap_y = max(app.elapsed_sec, 0.001), u.y0
		sbu_toggle(app, true)
		return
	}
	u.held = false
	v := u.still > 0.08 ? 0 : u.v
	u.on = abs(v) > SBU_FLICK ? v > 0 : u.p.value > 0.5
	u.p.target = u.on ? 1 : 0
	u.p.vel = clamp(v / sbu_travel(app, sg), -6, 6) // it goes on at the speed of the hand
	if sb_swipe_reduce_motion() do sbu_arrive(app)
}

// Puts it back where it was taken from: Esc, or the window lost the keyboard.
sbu_drop :: proc(app: ^App_State) -> bool {
	u := &app.sbg.up
	if !u.press do return false
	u.press = false
	if !u.held do return true
	u.held = false
	u.p.target = u.on ? 1 : 0
	if sb_swipe_reduce_motion() do sbu_arrive(app)
	return true
}

sbu_draw_labels :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, sm: Size_Metrics, vp_top, vp_bot: f32) {
	g := &sg.sbg.up
	for s, k in ([2]Str_Id{.Sbu_Needs_You, .Sbu_Working}) {
		r := g.label[k]
		if k == 1 do r.y += app.sbg.up.lab.value
		if r.w <= 0 || r.y + r.h < vp_top || r.y > vp_bot do continue
		q0 := dl.count
		if skin_draw_list_heading(dl, r, th) { // skin_luna.odin
			skin_draw_heading_text(dl, tr(app.locale, s), r.x + 12, r, max(0, r.w - 24), sm.body_pt - 0.5, false, th)
			arrive_fade_since(dl, q0, g.label_a[k])
			continue
		}
		draw_text_ellipsized(dl, tr(app.locale, s), r.x + 32, r, max(0, r.w - 44), sm.cap_pt + 0.5, dim(th.text_muted, g.label_a[k]), .Regular)
	}
}

// Over the rows, out of the list's fade.
sbu_draw_grip :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, blocked: bool) {
	u := &app.sbg.up
	g := &sg.sbg.up
	show := u.show.value
	if g.grip_y == 0 || show < 0.01 do return
	v := sg.list_vp_r
	y := g.grip_y + u.grip.value
	a := clamp((y - v.y) / 6, 0, 1) * clamp((v.y + v.h - y) / 6, 0, 1) * show
	if a <= 0 do return
	h := u.hov.value
	w := SBU_GRIP_W * (0.75 + 0.25 * h)
	draw_rect(dl, Rect{v.x + (v.w - w) * 0.5, y - 1.5, w, 3}, dim(th.text_muted, a * (0.4 + 0.6 * h)), 1.5)
	tip(Rect{v.x, y - SBU_GRIP_HIT, v.w, SBU_GRIP_HIT * 2}, tr(app.locale, u.on ? .Sbu_Tip_Back : .Sbu_Tip_Up), keys_symbols(.Sidebar_Active), 0, blocked || u.press || u.go || !g.grip)
}

// From layout.json, before anything is drawn: no way there to be seen.
sbu_restore :: proc(app: ^App_State, on: bool) {
	u := &app.sbg.up
	u.on, u.sorted, u.go = on, false, false
	u.p = {value = on ? 1 : 0, target = on ? 1 : 0}
	sbg_mark_dirty(app, false)
}
