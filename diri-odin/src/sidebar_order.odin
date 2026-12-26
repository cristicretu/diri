package diri



// ── Rows in your own order ───────────────────────────────────────────────────
// A project lists its sessions by your latest message until you drag one. From then on its rows keep
// the order you gave them, and sessions started later go on top. The project's menu offers the way back.
// Rows trade places only with their neighbours: sessions of the same project (or the pinned, or the
// ones without a project), and child sessions within their parent.
//
// While dragging, the new order lives in `app.sbg.order` and only the layout reads it, so dragging on
// into a split, or letting go anywhere else, leaves the list as it was. Letting go in the list saves it
// (Ui_Thread_View.ord, ui-state.json).

Sbo_State :: struct {
	ids: [MAX_AGENTS]Sbsel_Id, // the dragged row and its neighbours, in the order shown
	n:   int,                  // 0 = no reorder in progress
}

// Position of row `i` among its neighbours, 0 = none given. Called by sbg_rebuild for every row.
sbo_ord :: proc(app: ^App_State, id: string) -> i64 {
	o := &app.sbg.order
	for k in 0 ..< o.n do if sbsel_id_str(&o.ids[k]) == id do return i64(k) + 1
	v, _ := ui_view_get(&app.ui_view, id)
	return v.ord
}

@(private = "file")
sbo_can_move :: proc(sec: Sbg_Section) -> bool {
	return sec == .Active || sec == .Pinned || sec == .Ungrouped
}

// A sidebar row among the dragged one's neighbours; a split stands for all of its panes.
@(private = "file")
Sbo_Unit :: struct {
	idx:    int, // first session
	split:  int, // -1 = a plain row
	away:   bool, // a split listed elsewhere: its leading session isn't one of these
	moving: bool,
}

// Follows the pointer: puts the dragged rows where the middle of the lifted row is. True when the order
// shown changed and the sidebar must be laid out again.
sbo_drag :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> bool {
	d := &app.sb_drag
	c := &app.sbg
	src := d.src_idx
	if !split_hold_reorders(app) { // split_hold.odin: among a split's rows the order is the panes'
		if c.order.n == 0 do return false
		c.order.n = 0
		sbg_mark_dirty(app, true)
		return true
	}
	if d.kind == .Group || !sb_drag_lifted(d) || src < 0 || src >= app.agent_count || sbg_settled_now(app, src) || !sbo_can_move(c.section[src]) do return false
	if c.up.on && sbu_is_up(app, src) do return false // sidebar_gather.odin: that list is in the order they came

	// Neighbours in the order shown: same parent, section and (in a folder) project.
	sib: [MAX_AGENTS]i16
	sn := 0
	for k in 0 ..< c.count {
		i := int(c.items[k].idx)
		if c.section[i] != c.section[src] || c.parent[i] != c.parent[src] do continue
		if c.section[src] == .Active && c.parent[src] < 0 && app.agents[i].group != app.agents[src].group do continue
		sib[sn] = i16(i)
		sn += 1
	}
	units: [MAX_AGENTS]Sbo_Unit
	un := 0
	outer: for k in 0 ..< sn {
		i := int(sib[k])
		si := split_row_of(app, i)
		if si >= 0 do for &u in units[:un] do if u.split == si {
			u.moving |= sbo_moving(app, i)
			continue outer
		}
		away := si >= 0
		if away do for s in sib[:sn] do away &&= int(s) != split_lead(app, si)
		away ||= c.up.on && sbu_is_up(app, i) // sidebar_gather.odin: keeps its place among them meanwhile
		units[un] = Sbo_Unit{i, si, away, sbo_moving(app, i)}
		un += 1
	}

	// How many of the rows that stay are above the pointer.
	mid := d.cur_y + d.block_h * 0.5
	above := 0
	shown := 0
	for &u in units[:un] {
		if u.moving || u.away do continue
		top, bot, ok := sbo_block(app, sg, u)
		if !ok do break // "Show more": the rest is not on screen
		shown += 1
		if (top + bot) * 0.5 < mid do above = shown
	}
	if shown == 0 do return false

	order: [MAX_AGENTS]i16
	n, stay := 0, 0
	put :: proc(app: ^App_State, sib: []i16, u: Sbo_Unit, order: []i16, n: ^int) {
		for i in sib {
			si := split_row_of(app, int(i))
			if (u.split >= 0 && si == u.split) || (u.split < 0 && int(i) == u.idx) {
				order[n^] = i
				n^ += 1
			}
		}
	}
	put_moving :: proc(app: ^App_State, sib: []i16, units: []Sbo_Unit, order: []i16, n: ^int) {
		for u in units do if u.moving do put(app, sib, u, order, n)
	}
	if above == 0 do put_moving(app, sib[:sn], units[:un], order[:], &n)
	for u in units[:un] {
		if u.moving do continue
		put(app, sib[:sn], u, order[:], &n)
		if u.away do continue
		stay += 1
		if stay == above do put_moving(app, sib[:sn], units[:un], order[:], &n)
	}
	same := n == sn
	for k in 0 ..< min(n, sn) do same &&= order[k] == sib[k]
	if same do return false
	for k in 0 ..< n do sbsel_id_set(&c.order.ids[k], agent_id(&app.agents[int(order[k])]))
	c.order.n = n
	sbg_mark_dirty(app, true)
	return true
}

@(private = "file")
sbo_moving :: proc(app: ^App_State, i: int) -> bool {
	if i == app.sb_drag.src_idx do return true
	st := &app.sbsel
	if !st.drag_multi do return false
	id := agent_id(&app.agents[i])
	for k in 0 ..< st.drag_n do if sbsel_id_str(&st.drag[k]) == id do return true
	return false
}

// The rows a neighbour takes up: its own and those of its children.
@(private = "file")
sbo_block :: proc(app: ^App_State, sg: ^Sidebar_Geom, u: Sbo_Unit) -> (top, bot: f32, ok: bool) {
	depth: u8
	from := 0
	if u.split >= 0 {
		for &g in sg.sbg.splits[:sg.sbg.split_n] do if g.si == u.split do top, bot, ok, from, depth = g.r.y, g.r.y + g.r.h, true, g.ri + g.n, sg.sbg.meta[g.ri].depth
		if !ok do return
	}
	for ri in from ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent && row.kind != .Split do continue
		if !ok {
			if row.kind != .Agent || row.agent_idx != u.idx do continue
			top, bot, ok = row.r.y, row.r.y + row.r.h, true
			depth = sg.sbg.meta[ri].depth
		} else {
			if sg.sbg.meta[ri].depth <= depth do return
			bot = row.r.y + row.r.h
		}
	}
	return
}

// Let go in the list: the order shown becomes the order kept.
sbo_drop :: proc(app: ^App_State) {
	o := &app.sbg.order
	if o.n == 0 do return
	for k in 0 ..< o.n {
		id := sbsel_id_str(&o.ids[k])
		v, _ := ui_view_get(&app.ui_view, id)
		v.ord = i64(k) + 1
		_ = ui_view_put(&app.ui_view, id, v)
	}
	o.n = 0
	ui_view_save(app)
	sbg_mark_dirty(app, false)
}

// The drag went elsewhere or ended without a drop: back to the saved order.
sbo_check :: proc(app: ^App_State) {
	if app.sbg.order.n == 0 || (app.sb_drag.kind != .Group && sb_drag_lifted(&app.sb_drag)) do return
	app.sbg.order.n = 0
	sbg_mark_dirty(app, true)
}

sbo_group_is_ordered :: proc(app: ^App_State, g: int) -> bool {
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g do continue
		if v, ok := ui_view_get(&app.ui_view, agent_id(&app.agents[i])); ok && v.ord != 0 do return true
	}
	return false
}

sbo_group_reset :: proc(app: ^App_State, g: int) {
	for i in 0 ..< app.agent_count {
		if app.agents[i].group != g do continue
		id := agent_id(&app.agents[i])
		v, ok := ui_view_get(&app.ui_view, id)
		if !ok || v.ord == 0 do continue
		v.ord = 0
		_ = ui_view_put(&app.ui_view, id, v)
	}
	ui_view_save(app)
	sbg_mark_dirty(app, true)
}

SBO_RESET_LABEL := [Locale]string{
	.EN = "Sort by latest message",
	.ES = "Ordenar por último mensaje",
	.ZH = "按最新消息排序",
	.JA = "最新メッセージ順に並べる",
	.KO = "최신 메시지순으로 정렬",
}
