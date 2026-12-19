package diri

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// ── Sidebar multi-selection (Finder-style) ───────────────────────────────────
// Rows are selected by session id, never by index (closing a session shifts indices). A "unit" is one
// sidebar row in visible order: a session row (chat, terminal, note, browser, child thread) or a split
// pill, which selects all of its panes and counts once.
//
//   click        selects one and opens it (main.odin, unchanged); clears the selection, sets the anchor
//   ⌘-click      toggles a row without switching the open session; the first one also takes in the open
//                session (Diri 1.0 sidebar_click), so ⌘-clicking one other row selects two
//   ⇧-click      range from the anchor (else the open session) in visible order, across project folders;
//                ⌘⇧ adds the range to the selection
//   ⇧↑ / ⇧↓      moves the far end of that range; Esc clears
//   ⌘A           with rows selected, selects every visible row; with none it belongs to the text
//   ⌫ / ⌘⌫       closes the selection, as ⌘W does; one ⌘Z undoes it
//
// The keys act only while the sidebar has focus: from a press on one of its rows until a press
// elsewhere, typed text, or a key that edits the text instead (sbsel_handle_key). Opening a session is
// a press on a row too, so until rows are selected on purpose the text has first claim on ⌘A, ⌫ and
// ⇧↑ ⇧↓. A lone ⌫ never reaches past a terminal or a composer with text in it.
// Bulk actions reuse the single-row procedures, so their semantics stay identical.

Sbsel_Id :: struct {
	buf: [64]u8,
	n:   int,
}

sbsel_id_set :: proc(d: ^Sbsel_Id, s: string) {
	n := min(len(s), len(d.buf))
	copy(d.buf[:n], s[:n])
	d.n = n
}

sbsel_id_str :: proc(d: ^Sbsel_Id) -> string {return string(d.buf[:d.n])}

Sbsel_Unit :: struct {
	agent_idx: int, // session row; for a split pill its first session
	split_idx: int, // >= 0: a split pill (all of its panes)
}

Sbsel_Away :: struct {
	id:     Sbsel_Id,
	was:    Ui_Thread_View,
	pinned: bool,
}

Sidebar_Select_State :: struct {
	ids:        [MAX_AGENTS]Sbsel_Id,
	count:      int,
	units:      int, // selected rows at the last change (a split pill counts once)
	anchor:     Sbsel_Id,
	cursor:     Sbsel_Id, // far end of a ⇧ range
	ver:        u32,
	focus:      bool,
	press_mods: u32,
	quiet_key:  u64, // hover card held back on this row after a ⌘/⇧ click (row_card.odin key)
	// Per-agent marks, rebuilt when the selection or the agent list changes (draw reads these).
	mark:       [MAX_AGENTS]bool,
	mark_ver:   u32,
	mark_n:     int,
	mark_fp:    u64,
	// Drag: the selection the pressed row carries.
	drag_multi: bool,
	drag:       [MAX_AGENTS]Sbsel_Id,
	drag_n:     int,
	// Right-click menu: the targets it was opened for.
	ctx_bulk:   bool,
	ctx:        [MAX_AGENTS]Sbsel_Id,
	ctx_n:      int,
	labels:     [8][64]u8,
	batch:      u32,
	// The chats of the last bulk close, when more went than the undo list holds.
	away:       [MAX_AGENTS]Sbsel_Away,
	away_n:     int,
	away_batch: u32,
}

// ── Copy ────────────────────────────────────────────────────────────────────

Sbsel_Str :: enum u8 {
	Open_In_Split,
	Reopen_1,
	Reopen_N,
	Away_1,
	Away_N,
	Close_1,
	Close_N,
}

SBSEL_STRINGS := [Locale][Sbsel_Str]string{
	.EN = {
		.Open_In_Split = "Open in split",
		.Reopen_1      = "Open 1 again",
		.Reopen_N      = "Open %d again",
		.Away_1        = "Move 1 to History",
		.Away_N        = "Move %d to History",
		.Close_1       = "Close 1 session",
		.Close_N       = "Close %d sessions",
	},
	.ES = {
		.Open_In_Split = "Abrir en división",
		.Reopen_1      = "Volver a abrir 1",
		.Reopen_N      = "Volver a abrir %d",
		.Away_1        = "Mover 1 al historial",
		.Away_N        = "Mover %d al historial",
		.Close_1       = "Cerrar 1 sesión",
		.Close_N       = "Cerrar %d sesiones",
	},
	.ZH = {
		.Open_In_Split = "在分屏中打开",
		.Reopen_1      = "重新打开 1 个",
		.Reopen_N      = "重新打开 %d 个",
		.Away_1        = "将 1 个移到历史",
		.Away_N        = "将 %d 个移到历史",
		.Close_1       = "关闭 1 个会话",
		.Close_N       = "关闭 %d 个会话",
	},
}

@(private = "file")
sbsel_count_label :: proc(buf: []u8, loc: Locale, one, many: Sbsel_Str, n: int) -> string {
	if n == 1 do return SBSEL_STRINGS[loc][one]
	return fmt.bprintf(buf, SBSEL_STRINGS[loc][many], n)
}

// ── Model ───────────────────────────────────────────────────────────────────

// Visible rows in sidebar order (sessions and split pills; drafts, headers and shelves are not rows).
sbsel_units :: proc(sg: ^Sidebar_Geom, out: []Sbsel_Unit) -> int {
	n := 0
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if n >= len(out) do break
		#partial switch row.kind {
		case .Agent:
			out[n] = Sbsel_Unit{agent_idx = row.agent_idx, split_idx = -1}
			n += 1
		case .Split:
			out[n] = Sbsel_Unit{agent_idx = row.agent_idx, split_idx = row.split_idx}
			n += 1
		}
	}
	return n
}

// Sessions in a row: one, or every pane of a split pill (drafts hold none).
sbsel_unit_agents :: proc(app: ^App_State, u: Sbsel_Unit, out: ^[MAX_SPLIT_PANES]int) -> int {
	n := 0
	if u.split_idx >= 0 && u.split_idx < MAX_SPLITS && app.splits[u.split_idx].active {
		sp := &app.splits[u.split_idx]
		for pi in 0 ..< sp.pane_count {
			if p := sp.panes[pi]; p >= 0 && p < app.agent_count && len(agent_id(&app.agents[p])) > 0 {
				out[n] = p
				n += 1
			}
		}
		return n
	}
	if u.agent_idx >= 0 && u.agent_idx < app.agent_count && len(agent_id(&app.agents[u.agent_idx])) > 0 {
		out[0] = u.agent_idx
		n = 1
	}
	return n
}

sbsel_has :: proc(app: ^App_State, id: string) -> bool {
	if len(id) == 0 do return false
	st := &app.sbsel
	for i in 0 ..< st.count {
		if sbsel_id_str(&st.ids[i]) == id do return true
	}
	return false
}

@(private = "file")
sbsel_put :: proc(app: ^App_State, id: string, on: bool) {
	st := &app.sbsel
	if len(id) == 0 do return
	for i in 0 ..< st.count {
		if sbsel_id_str(&st.ids[i]) != id do continue
		if !on {
			st.ids[i] = st.ids[st.count - 1]
			st.count -= 1
		}
		return
	}
	if on && st.count < len(st.ids) {
		sbsel_id_set(&st.ids[st.count], id)
		st.count += 1
	}
}

// Adds or removes one session (the canvas selects tiles into the same selection, canvas_menu.odin).
sbsel_set_id :: proc(app: ^App_State, id: string, on: bool) {
	st := &app.sbsel
	before := st.count
	sbsel_put(app, id, on)
	if st.count == before do return
	st.units = st.count
	st.ver += 1
}

sbsel_unit_selected :: proc(app: ^App_State, u: Sbsel_Unit) -> bool {
	if app.sbsel.count == 0 do return false
	ag: [MAX_SPLIT_PANES]int
	for k in 0 ..< sbsel_unit_agents(app, u, &ag) {
		if sbsel_has(app, agent_id(&app.agents[ag[k]])) do return true
	}
	return false
}

@(private = "file")
sbsel_unit_set :: proc(app: ^App_State, u: Sbsel_Unit, on: bool) {
	ag: [MAX_SPLIT_PANES]int
	for k in 0 ..< sbsel_unit_agents(app, u, &ag) do sbsel_put(app, agent_id(&app.agents[ag[k]]), on)
}

@(private = "file")
sbsel_unit_key :: proc(app: ^App_State, u: Sbsel_Unit, dst: ^Sbsel_Id) {
	ag: [MAX_SPLIT_PANES]int
	dst.n = 0
	if sbsel_unit_agents(app, u, &ag) > 0 do sbsel_id_set(dst, agent_id(&app.agents[ag[0]]))
}

// Row holding session `id` (any pane of a split pill), or -1.
sbsel_find_unit :: proc(app: ^App_State, units: []Sbsel_Unit, id: string) -> int {
	if len(id) == 0 do return -1
	ag: [MAX_SPLIT_PANES]int
	for u, i in units {
		for k in 0 ..< sbsel_unit_agents(app, u, &ag) {
			if agent_id(&app.agents[ag[k]]) == id do return i
		}
	}
	return -1
}

// Row of the open session (a split pill when it lives in one), or -1.
sbsel_open_unit :: proc(app: ^App_State, units: []Sbsel_Unit) -> int {
	a := app.active_agent
	if a < 0 || a >= app.agent_count do return -1
	return sbsel_find_unit(app, units, agent_id(&app.agents[a]))
}

sbsel_count_units :: proc(app: ^App_State, units: []Sbsel_Unit) -> int {
	if app.sbsel.count == 0 do return 0
	n := 0
	for u in units {
		if sbsel_unit_selected(app, u) do n += 1
	}
	return n
}

@(private = "file")
sbsel_changed :: proc(app: ^App_State, units: []Sbsel_Unit) {
	app.sbsel.units = sbsel_count_units(app, units)
	app.sbsel.ver += 1
}

sbsel_clear :: proc(app: ^App_State) {
	st := &app.sbsel
	if st.count == 0 && st.units == 0 do return
	st.count = 0
	st.units = 0
	st.ver += 1
}

// A click on row `ui` with `mods` (main.odin calls it on release, so a drag never changes the selection).
sbsel_click :: proc(app: ^App_State, units: []Sbsel_Unit, ui: int, mods: u32) {
	if ui < 0 || ui >= len(units) do return
	st := &app.sbsel
	cmd := (mods & MOD_CMD) != 0
	shift := (mods & MOD_SHIFT) != 0
	if shift {
		a := sbsel_find_unit(app, units, sbsel_id_str(&st.anchor))
		if a < 0 do a = sbsel_open_unit(app, units)
		if a < 0 do a = ui
		if st.anchor.n == 0 do sbsel_unit_key(app, units[a], &st.anchor)
		if !cmd do st.count = 0
		for k in min(a, ui) ..= max(a, ui) do sbsel_unit_set(app, units[k], true)
		sbsel_unit_key(app, units[ui], &st.cursor)
	} else if cmd {
		if st.count == 0 {
			if o := sbsel_open_unit(app, units); o >= 0 && o != ui do sbsel_unit_set(app, units[o], true)
		}
		if sbsel_unit_selected(app, units[ui]) {
			sbsel_unit_set(app, units[ui], false)
		} else {
			sbsel_unit_set(app, units[ui], true)
			sbsel_unit_key(app, units[ui], &st.anchor)
			st.cursor = st.anchor
		}
	} else {
		st.count = 0
		sbsel_unit_key(app, units[ui], &st.anchor)
		st.cursor = st.anchor
	}
	sbsel_changed(app, units)
}

// ⇧↑ (-1) / ⇧↓ (+1): moves the far end of the range that starts at the anchor. Returns the new end.
sbsel_extend :: proc(app: ^App_State, units: []Sbsel_Unit, dir: int) -> int {
	if len(units) == 0 do return -1
	st := &app.sbsel
	c := sbsel_find_unit(app, units, sbsel_id_str(&st.cursor))
	a := sbsel_find_unit(app, units, sbsel_id_str(&st.anchor))
	if c < 0 do c = a
	if c < 0 do c = sbsel_open_unit(app, units)
	if c < 0 do return -1
	if a < 0 {
		a = c
		sbsel_unit_key(app, units[a], &st.anchor)
	}
	n := clamp(c + dir, 0, len(units) - 1)
	st.count = 0
	for k in min(a, n) ..= max(a, n) do sbsel_unit_set(app, units[k], true)
	sbsel_unit_key(app, units[n], &st.cursor)
	sbsel_changed(app, units)
	return n
}

sbsel_select_all :: proc(app: ^App_State, units: []Sbsel_Unit) {
	for u in units do sbsel_unit_set(app, u, true)
	sbsel_changed(app, units)
}

// The selected sessions in visible order (a split pill gives all its panes).
sbsel_targets :: proc(app: ^App_State, units: []Sbsel_Unit, out: []Sbsel_Id) -> int {
	n := 0
	ag: [MAX_SPLIT_PANES]int
	for u in units {
		if !sbsel_unit_selected(app, u) do continue
		for k in 0 ..< sbsel_unit_agents(app, u, &ag) {
			if n >= len(out) do return n
			sbsel_id_set(&out[n], agent_id(&app.agents[ag[k]]))
			n += 1
		}
	}
	return n
}

// What an action on row `ui` acts on: the whole selection when that row is part of a multi-selection,
// else just that row. Returns the target count.
sbsel_targets_for :: proc(app: ^App_State, units: []Sbsel_Unit, ui: int, out: []Sbsel_Id) -> (n: int, bulk: bool) {
	if ui < 0 || ui >= len(units) do return 0, false
	if sbsel_unit_selected(app, units[ui]) && sbsel_count_units(app, units) >= 2 {
		return sbsel_targets(app, units, out), true
	}
	ag: [MAX_SPLIT_PANES]int
	for k in 0 ..< sbsel_unit_agents(app, units[ui], &ag) {
		if n >= len(out) do break
		sbsel_id_set(&out[n], agent_id(&app.agents[ag[k]]))
		n += 1
	}
	return n, false
}

// Draw-time membership (cached per selection change; O(1) per row).
@(private = "file")
sbsel_marks :: proc(app: ^App_State) {
	st := &app.sbsel
	fp := u64(app.agent_count) | u64(app.sbg.fp_struct) << 8
	if st.mark_ver == st.ver && st.mark_n == app.agent_count && st.mark_fp == fp do return
	st.mark_ver, st.mark_n, st.mark_fp = st.ver, app.agent_count, fp
	if st.count == 0 {
		for i in 0 ..< min(app.agent_count, MAX_AGENTS) do st.mark[i] = false
		return
	}
	on := make(map[string]bool, st.count, context.temp_allocator)
	for i in 0 ..< st.count do on[sbsel_id_str(&st.ids[i])] = true
	for i in 0 ..< min(app.agent_count, MAX_AGENTS) {
		id := agent_id(&app.agents[i])
		st.mark[i] = len(id) > 0 && on[id]
	}
}

// sbsel_has for row `idx`, from the marks: what a frame asks of every row or tile.
sbsel_marked :: proc(app: ^App_State, idx: int) -> bool {
	st := &app.sbsel
	if st.count == 0 || idx < 0 || idx >= min(app.agent_count, MAX_AGENTS) do return false
	sbsel_marks(app)
	return st.mark[idx]
}

// Row `idx` wears the selection tint: selected, unless it is only the open session on its own.
sbsel_row_marked :: proc(app: ^App_State, idx: int) -> bool {
	st := &app.sbsel
	if !sbsel_marked(app, idx) do return false
	return st.units >= 2 || idx != app.active_agent
}

sbsel_split_marked :: proc(app: ^App_State, si: int) -> bool {
	if app.sbsel.count == 0 || si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return false
	sp := &app.splits[si]
	shown := split_active_index(app) == si
	sbsel_marks(app)
	for pi in 0 ..< sp.pane_count {
		p := sp.panes[pi]
		if p >= 0 && p < min(app.agent_count, MAX_AGENTS) && app.sbsel.mark[p] do return app.sbsel.units >= 2 || !shown
	}
	return false
}

// Selected rows: the text-selection colour, lighter; the open session inside a selection takes the full
// colour, so it still reads as the open one.
sbsel_tint :: proc(th: ^Theme, open: bool) -> Color {
	c := theme_tok(th, .Selection)
	if !open do c[3] *= 0.5
	return c
}

// ── Bulk actions (each reuses the single-row procedure) ─────────────────────

@(private = "file")
sbsel_idx :: proc(app: ^App_State, d: ^Sbsel_Id) -> int {
	return find_agent_idx_by_id(app, sbsel_id_str(d))
}

// Closes `ids`: chats go to Closed, the rest end (sidebar_close.odin). Rows that are in Closed already are
// left there when others are closed with them; closed on their own, they go to History.
sbsel_bulk_close :: proc(app: ^App_State, ids: []Sbsel_Id) -> int {
	st := &app.sbsel
	sbc_keep_drafts(app, ids) // sidebar_close.odin
	next := sbc_next(app, ids)
	st.batch += 1
	open := false
	for &d in ids do if idx := sbsel_idx(app, &d); idx >= 0 && !sbg_closed_now(app, idx) do open = true
	n := 0
	many := len(ids) > MAX_UNDO_CLOSED
	if many do st.away_n, st.away_batch = 0, st.batch
	for &d in ids {
		idx := sbsel_idx(app, &d)
		if idx < 0 || (open && sbg_closed_now(app, idx)) do continue
		if open && sbc_shelves(app, idx) {
			if many && st.away_n < len(st.away) {
				v, _ := ui_view_get(&app.ui_view, sbsel_id_str(&d))
				st.away[st.away_n] = {d, v, app.agents[idx].pinned}
				st.away_n += 1
			}
			sbc_shelve(app, idx)
		}
		else do close_session_at(app, idx)
		n += 1
		// Stamp the undo entry this close pushed (remote sessions push none) so one ⌘Z restores all.
		if c := app.undo_closed_count; c > 0 && agent_id(&app.undo_closed[c - 1].agent) == sbsel_id_str(&d) {
			app.undo_closed[c - 1].batch = st.batch
		}
	}
	sbc_land(app, &next)
	return n
}

// Opens every closed session among `ids` again.
sbsel_bulk_reopen :: proc(app: ^App_State, ids: []Sbsel_Id) {
	for &d in ids do if idx := sbsel_idx(app, &d); idx >= 0 do sbg_reopen(app, idx)
}

// Panes of a new split, in reading order: two side by side; three or more in two rows of columns, the
// odd one out as a full-height first column (3 = one | two stacked, 4 = 2x2, 5 = 1 | 2 | 2, 6 = 2x3).
sbsel_grid_tree :: proc(sp: ^Split_Tab) {
	n := sp.pane_count
	cols: [MAX_SPLIT_PANES][2]int
	ncols := 0
	if n <= 2 {
		for k in 0 ..< n do cols[k] = {k, -1}
		ncols = n
	} else {
		ncols = (n + 1) / 2
		singles := 2 * ncols - n
		p := 0
		for c in 0 ..< ncols {
			if c < singles {
				cols[c] = {p, -1}
				p += 1
			} else {
				cols[c] = {p, p + 1}
				p += 2
			}
		}
	}
	alloc :: proc(sp: ^Split_Tab) -> int {
		i := sp.node_count
		sp.node_count += 1
		return i
	}
	col :: proc(sp: ^Split_Tab, c: [2]int) -> int {
		if c[1] < 0 {
			i := alloc(sp)
			sp.nodes[i] = Split_Node{dir = .Leaf, pane = i8(c[0])}
			return i
		}
		i := alloc(sp)
		a := alloc(sp)
		sp.nodes[a] = Split_Node{dir = .Leaf, pane = i8(c[0])}
		b := alloc(sp)
		sp.nodes[b] = Split_Node{dir = .Leaf, pane = i8(c[1])}
		sp.nodes[i] = Split_Node{dir = .Column, a = i8(a), b = i8(b), ratio = 0.5}
		return i
	}
	row :: proc(sp: ^Split_Tab, cols: ^[MAX_SPLIT_PANES][2]int, from, ncols: int) -> int {
		if from == ncols - 1 do return col(sp, cols[from])
		i := alloc(sp)
		a := col(sp, cols[from])
		b := row(sp, cols, from + 1, ncols)
		sp.nodes[i] = Split_Node{dir = .Row, a = i8(a), b = i8(b), ratio = 0.5}
		return i
	}
	sp.node_count = 0
	if n > 0 do _ = row(sp, &cols, 0, ncols)
}

// Opens the live sessions among `ids` (up to six) together in a new split and shows it.
sbsel_open_in_split :: proc(app: ^App_State, ids: []Sbsel_Id) -> bool {
	idxs: [MAX_SPLIT_PANES]int
	n := 0
	for &d in ids {
		idx := sbsel_idx(app, &d)
		if idx < 0 || app.agents[idx].archived || n >= MAX_SPLIT_PANES do continue
		idxs[n] = idx
		n += 1
	}
	if n < 2 do return false
	save_current_scroll_positions(app)
	for k in 0 ..< n {
		if si, pi := find_split_for_agent(app, idxs[k]); si >= 0 do split_remove_pane(app, si, pi)
	}
	free_si := -1
	for si in 0 ..< MAX_SPLITS {
		if !app.splits[si].active {
			free_si = si
			break
		}
	}
	if free_si < 0 do return false
	sp := &app.splits[free_si]
	sp^ = Split_Tab{active = true, pane_count = n}
	for k in 0 ..< n do sp.panes[k] = idxs[k]
	sbsel_grid_tree(sp)
	split_reset_weights(sp)
	split_sync_ids_from_agents(app)
	app.split_vis.pane_scrolls = {}
	for k in 0 ..< n do app.split_vis.pane_auto_scroll[k] = true
	restore_split_scroll_positions(app, free_si)
	select_agent(app, idxs[0])
	return true
}

// Selection dropped on the workspace: every selected session joins the split there, in sidebar order, as a
// single dragged row would.
sbsel_drop_in_split :: proc(app: ^App_State, d: Split_Drop) -> bool {
	st := &app.sbsel
	if !st.drag_multi || d.side == .None do return false
	idxs: [MAX_SPLIT_PANES]int
	n, left_out := 0, false
	for k in 0 ..< st.drag_n {
		idx := sbsel_idx(app, &st.drag[k])
		if idx < 0 || (d.draft == 0 && idx == d.anchor) || app.agents[idx].archived do continue
		if n >= MAX_SPLIT_PANES - 1 {
			left_out = true
			break
		}
		idxs[n] = idx
		n += 1
	}
	if n == 0 do return false
	before := d.side == .Left || d.side == .Above
	fresh := split_active_index(app) < 0
	first, prev := -1, -1
	for k in 0 ..< n {
		i := idxs[d.whole && before ? n - 1 - k : k]
		ok := false
		if !d.whole && !before && prev >= 0 {
			ok = split_put(app, i, prev, d.side, focus = false)
		} else {
			ok = split_put(app, i, d.anchor, d.side, d.whole, false, d.draft)
		}
		if !ok {
			left_out = true
			continue
		}
		prev = i
		if first < 0 || i == idxs[0] do first = i
	}
	if first >= 0 {
		if si, _ := find_split_for_agent(app, first); fresh && si >= 0 do split_reset_weights(&app.splits[si])
		select_agent(app, first)
	}
	if left_out do split_full_notice(app)
	st.drag_multi = false
	sbsel_clear(app)
	return first >= 0
}

// True while a multi-row drag has something to put beside the open session.
sbsel_drag_can_split :: proc(app: ^App_State) -> bool {
	st := &app.sbsel
	if !st.drag_multi do return false
	for k in 0 ..< st.drag_n {
		if idx := sbsel_idx(app, &st.drag[k]); idx >= 0 && idx != app.active_agent do return true
	}
	return false
}

// ── Undo / redo (one step per bulk action) ──────────────────────────────────

sbsel_undo :: proc(app: ^App_State) -> bool {
	st := &app.sbsel
	if n := app.split_left_n; n > 0 { // a pane that left a split, when nothing was put away after it
		last: u32
		if c := app.undo_closed_count; c > 0 do last = app.undo_closed[c - 1].tick
		if app.home_drafts.gone.used do last = max(last, app.home_drafts.gone_tick)
		if app.split_left[n - 1].tick > last && split_left_undo(app) do return true // splits.odin
	}
	if home_draft_undo(app) do return true // home_drafts.odin
	undo_drop_stale(app)
	if app.undo_closed_count <= 0 do return undo_close_session(app)
	b := app.undo_closed[app.undo_closed_count - 1].batch
	ok := undo_close_session(app)
	if b == 0 do return ok
	if app.redo_closed_count > 0 do app.redo_closed[app.redo_closed_count - 1].batch = b
	for {
		undo_drop_stale(app)
		if app.undo_closed_count <= 0 || app.undo_closed[app.undo_closed_count - 1].batch != b || !undo_close_session(app) do break
		if app.redo_closed_count > 0 do app.redo_closed[app.redo_closed_count - 1].batch = b
	}
	if st.away_n > 0 && st.away_batch == b {
		for &w in st.away[:st.away_n] do if i := sbsel_idx(app, &w.id); i >= 0 && sbg_settled_now(app, i) do sbg_put_back(app, i, w.was, w.pinned)
	}
	return ok
}

sbsel_redo :: proc(app: ^App_State) -> bool {
	if app.redo_closed_count <= 0 do return redo_close_session(app)
	b := app.redo_closed[app.redo_closed_count - 1].batch
	ok := redo_close_session(app)
	if b == 0 do return ok
	if app.undo_closed_count > 0 do app.undo_closed[app.undo_closed_count - 1].batch = b
	for app.redo_closed_count > 0 && app.redo_closed[app.redo_closed_count - 1].batch == b {
		if !redo_close_session(app) do break
		if app.undo_closed_count > 0 do app.undo_closed[app.undo_closed_count - 1].batch = b
	}
	if st := &app.sbsel; st.away_n > 0 && st.away_batch == b {
		for &w in st.away[:st.away_n] do if i := sbsel_idx(app, &w.id); i >= 0 && !sbg_closed_now(app, i) && i != app.active_agent do sbg_settle(app, i)
	}
	return ok
}

// ── Pointer ─────────────────────────────────────────────────────────────────

sbsel_unit_at_row :: proc(sg: ^Sidebar_Geom, units: []Sbsel_Unit, ri: int) -> int {
	if ri < 0 || ri >= sg.row_count do return -1
	row := sg.rows[ri]
	for u, i in units {
		if row.kind == .Split && u.split_idx == row.split_idx do return i
		if row.kind == .Agent && u.split_idx < 0 && u.agent_idx == row.agent_idx do return i
	}
	return -1
}

// Press on sidebar row `ri` (before the row arms its drag). Gives the sidebar focus, remembers the
// modifiers for the release, and snapshots the selection a drag from this row carries. Returns true
// when the press was handled here (a ⌘/⇧ press on an archived row, which has no drag).
sbsel_on_press :: proc(app: ^App_State, sg: ^Sidebar_Geom, ri: int, mods: u32) -> bool {
	st := &app.sbsel
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	ui := sbsel_unit_at_row(sg, units[:nu], ri)
	if ui < 0 do return false
	st.focus = true
	st.press_mods = mods & (MOD_CMD | MOD_SHIFT)
	st.drag_multi = false
	st.drag_n = 0
	if st.press_mods == 0 && sbsel_unit_selected(app, units[ui]) && sbsel_count_units(app, units[:nu]) >= 2 {
		st.drag_n = sbsel_targets(app, units[:nu], st.drag[:])
		st.drag_multi = st.drag_n >= 2
	}
	u := units[ui]
	if st.press_mods != 0 && u.split_idx < 0 && u.agent_idx >= 0 && u.agent_idx < app.agent_count && app.agents[u.agent_idx].archived {
		sbsel_click(app, units[:nu], ui, st.press_mods)
		st.quiet_key = rc_row_key(.Agent, u.agent_idx, -1)
		return true
	}
	return false
}

// Release without a drag. ⌘/⇧: changes the selection and returns true (nothing opens). A plain click
// clears the selection and returns false so the row opens as before.
sbsel_on_release :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> bool {
	st := &app.sbsel
	d := &app.sb_drag
	if !sb_drag_is_session(d) do return false
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	ui := -1
	for u, i in units[:nu] {
		if (d.kind == .Split && u.split_idx == d.split_idx) || (d.kind == .Agent && u.split_idx < 0 && u.agent_idx == d.src_idx) {
			ui = i
			break
		}
	}
	if ui < 0 do return false
	mods := st.press_mods
	st.press_mods = 0
	st.drag_multi = false
	sbsel_click(app, units[:nu], ui, mods)
	if mods == 0 do return false
	u := units[ui]
	st.quiet_key = rc_row_key(u.split_idx >= 0 ? .Split : .Agent, u.agent_idx, u.split_idx)
	return true
}

// Any press (left or right) with no menu open. Keeps the selection for a ⌘/⇧ press on a row and for a
// press on a selected row (it may become a drag, or a right-click whose menu acts on the selection);
// anything else clears it: empty sidebar space, headers, the workspace, the composer, the title bar,
// or an unselected row (which then opens alone, as Finder does).
sbsel_on_pointer :: proc(app: ^App_State, units: []Sbsel_Unit, ui: int, mods: u32) {
	if app.sbsel.count == 0 do return
	if ui >= 0 && ui < len(units) {
		if (mods & (MOD_CMD | MOD_SHIFT)) != 0 do return
		if sbsel_unit_selected(app, units[ui]) do return
	}
	sbsel_clear(app)
}

sbsel_pointer_down :: proc(app: ^App_State, sg: ^Sidebar_Geom, sb_interactive: bool, x, y: f32, mods: u32) {
	if app.sbsel.count == 0 do return
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	ui := -1
	if sb_interactive && rect_contains(sg.list_vp_r, x, y) {
		for ri in 0 ..< sg.row_count {
			if (sg.rows[ri].kind == .Agent || sg.rows[ri].kind == .Split) && rect_contains(sg.rows[ri].r, x, y) {
				ui = sbsel_unit_at_row(sg, units[:nu], ri)
				break
			}
		}
	}
	sbsel_on_pointer(app, units[:nu], ui, mods)
}

// Hover card (row_card.odin): stays away while a multi-selection is on screen, and on the row just
// ⌘/⇧-clicked until the pointer leaves it.
sbsel_card_filter :: proc(app: ^App_State, cand: u64) -> u64 {
	st := &app.sbsel
	if cand == 0 do return 0
	if st.units >= 2 || rename_active() do return 0
	if st.quiet_key != 0 {
		if cand == st.quiet_key do return 0
		st.quiet_key = 0
	}
	return cand
}

// ── Keyboard ────────────────────────────────────────────────────────────────

// Keys the sidebar takes while it has focus. Returns true when the key was used.
sbsel_handle_key :: proc(app: ^App_State, sg: ^Sidebar_Geom, ev: Event, composer_empty, typing_surface: bool) -> bool {
	st := &app.sbsel
	// Esc clears the selection wherever focus is; an open menu, popover or palette takes it first.
	if ev.key == .Escape {
		if app.beh.overlay_count > 0 || app.mention_popup.open || st.count == 0 do return false
		sbsel_clear(app)
		return true
	}
	if !st.focus || app.beh.overlay_count > 0 do return false
	cmd := (ev.mods & MOD_CMD) != 0
	shift := (ev.mods & MOD_SHIFT) != 0
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	#partial switch ev.key {
	case .Up, .Down:
		if !shift || cmd do return false
		if st.count == 0 && !composer_empty { // selects in the draft
			st.focus = false
			return false
		}
		n := sbsel_extend(app, units[:nu], ev.key == .Up ? -1 : 1)
		if n >= 0 do sbsel_scroll_to(app, sg, units[n])
		return n >= 0
	case .A:
		if !cmd || shift do return false
		if st.count == 0 { // selects the text; the ⌫ that follows must not close anything
			st.focus = false
			return false
		}
		sbsel_select_all(app, units[:nu])
		return true
	case .Backspace, .Delete:
		multi := sbsel_count_units(app, units[:nu]) >= 2
		// A lone ⌫ never deletes text you meant to edit: not into a terminal or a composer with text.
		if !multi && (typing_surface || !composer_empty) {
			st.focus = false // nor, held, the session once the text is gone
			return false
		}
		if ev.phase & KEY_PHASE_REPEAT != 0 do return true // held, it would go on to the next one
		ids: [MAX_AGENTS]Sbsel_Id
		n := 0
		if multi {
			n = sbsel_targets(app, units[:nu], ids[:])
		} else if o := sbsel_open_unit(app, units[:nu]); o >= 0 {
			n, _ = sbsel_targets_for(app, units[:nu], o, ids[:])
		}
		if n == 0 do return false
		sbc_close_bare(app, ids[:n])
		return true
	}
	return false
}

@(private = "file")
sbsel_scroll_to :: proc(app: ^App_State, sg: ^Sidebar_Geom, u: Sbsel_Unit) {
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		hit := (u.split_idx >= 0 && row.kind == .Split && row.split_idx == u.split_idx) || (u.split_idx < 0 && row.kind == .Agent && row.agent_idx == u.agent_idx)
		if !hit do continue
		vp := sg.list_vp_r
		off := app.sidebar_scroll.offset
		if row.r.y < vp.y + 4 {
			off -= vp.y + 4 - row.r.y
		} else if row.r.y + row.r.h > vp.y + vp.h - 4 {
			off += row.r.y + row.r.h - (vp.y + vp.h - 4)
		}
		app.sidebar_scroll.offset = clamp(off, 0, max(0, sg.content_h - vp.h))
		return
	}
}

// ── Context menu ────────────────────────────────────────────────────────────

// Right-click on row `ri`: a row inside a multi-selection gets the bulk menu; any other row drops the
// selection (Finder) and gets its own menu.
sbsel_ctx_prepare :: proc(app: ^App_State, sg: ^Sidebar_Geom, ri: int) {
	st := &app.sbsel
	st.ctx_bulk = false
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	ui := sbsel_unit_at_row(sg, units[:nu], ri)
	if ui < 0 do return
	n, bulk := sbsel_targets_for(app, units[:nu], ui, st.ctx[:])
	if !bulk {
		sbsel_clear(app)
		return
	}
	st.ctx_n = n
	st.ctx_bulk = true
}

Sbsel_Ctx_Facts :: struct {
	live, open, closed: int,
}

sbsel_ctx_facts :: proc(app: ^App_State, ids: []Sbsel_Id) -> (f: Sbsel_Ctx_Facts) {
	for &d in ids {
		idx := sbsel_idx(app, &d)
		if idx < 0 do continue
		f.live += 1
		if sbg_closed_now(app, idx) do f.closed += 1
		else do f.open += 1
	}
	return
}

// Bulk entries for build_ctx_menu_items. Returns false when the menu is for a single row.
sbsel_ctx_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item, n: ^int) -> bool {
	st := &app.sbsel
	if !st.ctx_bulk do return false
	f := sbsel_ctx_facts(app, st.ctx[:st.ctx_n])
	loc := app.locale
	add :: proc(st: ^Sidebar_Select_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item, n: ^int, act: Ctx_Action, label: string, destructive := false) {
		if n^ >= len(out) do return
		k := n^
		m := min(len(label), len(st.labels[k]))
		copy(st.labels[k][:m], label[:m])
		out[k] = Ctx_Menu_Item{act, string(st.labels[k][:m]), destructive, 0}
		n^ += 1
	}
	buf: [64]u8
	if f.live >= 2 && f.live <= MAX_SPLIT_PANES do add(st, out, n, .Open_In_Split, SBSEL_STRINGS[loc][.Open_In_Split])
	if f.open > 0 {
		add(st, out, n, .Close_Session, sbsel_count_label(buf[:], loc, .Close_1, .Close_N, f.open), true)
	} else if f.closed > 0 {
		add(st, out, n, .Settle_Session, sbsel_count_label(buf[:], loc, .Reopen_1, .Reopen_N, f.closed))
		add(st, out, n, .Close_Session, sbsel_count_label(buf[:], loc, .Away_1, .Away_N, f.closed), true)
	}
	return true
}

// Runs a bulk menu entry. Returns false when the open menu is for a single row.
sbsel_ctx_run :: proc(app: ^App_State, act: Ctx_Action) -> bool {
	st := &app.sbsel
	if !st.ctx_bulk do return false
	ids := st.ctx[:st.ctx_n]
	#partial switch act {
	case .Open_In_Split:
		_ = sbsel_open_in_split(app, ids)
	case .Settle_Session:
		sbsel_bulk_reopen(app, ids)
	case .Close_Session:
		st.ctx_bulk = false
		sbc_close(app, ids)
		return true // the selection stays while the question is up (sidebar_close.odin)
	case:
		return false
	}
	st.ctx_bulk = false
	sbsel_clear(app)
	return true
}

// The word Close on a row inside a multi-selection closes the whole selection. Returns true when it did.
sbsel_row_close :: proc(app: ^App_State, sg: ^Sidebar_Geom, ri: int) -> bool {
	units: [192]Sbsel_Unit
	nu := sbsel_units(sg, units[:])
	ui := sbsel_unit_at_row(sg, units[:nu], ri)
	if ui < 0 do return false
	ids: [MAX_AGENTS]Sbsel_Id
	n, bulk := sbsel_targets_for(app, units[:nu], ui, ids[:])
	if bulk do sbc_close(app, ids[:n])
	return bulk
}

// ── Drag visuals ────────────────────────────────────────────────────────────

// A second sheet behind the lifted row: more than one row is moving.
sbsel_draw_drag_stack :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, lift: f32, th: ^Theme) {
	if !app.sbsel.drag_multi || lift < 0.01 do return
	sr := Rect{r.x + 5 * lift, r.y + 5 * lift, r.w, r.h}
	surf := surface_color(th, 2)
	surf[3] = 1
	draw_shadow(dl, sr, r.h * 0.5, 10 * lift, 3 * lift, Color{0, 0, 0, (th.dark ? f32(0.30) : f32(0.10)) * lift})
	draw_rect(dl, sr, surf, r.h * 0.5, sbsel_fade(th.border_strong, lift), 1.0)
}

// Count of dragged sessions at the top-right corner of the lifted row, or of the preview card once it
// leaves the sidebar (same morph as draw_mini_tab_preview_card).
sbsel_draw_drag_badge :: proc(dl: ^Draw_List, app: ^App_State, mx, my: f32, th: ^Theme) {
	st := &app.sbsel
	d := &app.sb_drag
	if !st.drag_multi || d.kind == .Group || !sb_drag_floating(d) do return
	lift := clamp(d.lift_sp.value, 0, 1)
	m := clamp(app.split_vis.morph_sp.value, 0, 1)
	if !(sb_drag_out(d) || m > 0.02) && lift < 0.05 do return
	r := Rect{d.cur_x, d.cur_y, d.block_w, d.block_h}
	if sb_drag_out(d) || m > 0.02 {
		cw, ch: f32 = 196, 124
		cx, cy := mx - cw * 0.5, my - ch * 0.32
		r = Rect{d.cur_x + (cx - d.cur_x) * m, d.cur_y + (cy - d.cur_y) * m, d.block_w + (cw - d.block_w) * m, d.block_h + (ch - d.block_h) * m}
	}
	buf: [12]u8
	s := fmt.bprintf(buf[:], "%d", st.drag_n)
	pt: f32 = 11.5
	h: f32 = 18
	w := max(h, measure_text(s, pt, .Medium) + 10)
	br := Rect{r.x + r.w - w * 0.5 - 4, r.y - h * 0.5 + 2, w, h}
	a := max(lift, m)
	ov_tok := glass_overlay_begin(dl)
	draw_rect(dl, br, sbsel_fade(th.primary_bg, a), h * 0.5)
	draw_text_centered_y(dl, s, br.x + (w - measure_text(s, pt, .Medium)) * 0.5, br, pt, sbsel_fade(th.primary_fg, a), .Medium)
	glass_overlay_end_if_intersects(dl, ov_tok)
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(private = "file")
sbsel_test_app :: proc(n: int) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.group_count = 2
	app.agent_count = n
	for i in 0 ..< n {
		app.agents[i] = Agent_Thread{group = i < n / 2 ? 0 : 1}
		id := fmt.bprintf(app.agents[i].id_buf[:], "s%d", i)
		app.agents[i].id_len = len(id)
		copy(app.agents[i].title_buf[:], id)
		app.agents[i].title_len = len(id)
	}
	app.notes_hydrated = true
	app.split_vis.resizing_div = -1
	app.active_agent = 0
	return app
}

@(private = "file")
sbsel_test_units :: proc(app: ^App_State, out: []Sbsel_Unit) -> int {
	// Visible order = agent order, except agents in a split show once as its pill.
	n := 0
	seen: [MAX_SPLITS]bool
	for i in 0 ..< app.agent_count {
		if si, _ := find_split_for_agent(app, i); si >= 0 {
			if seen[si] do continue
			seen[si] = true
			out[n] = Sbsel_Unit{agent_idx = split_first_agent(app, si), split_idx = si}
		} else {
			out[n] = Sbsel_Unit{agent_idx = i, split_idx = -1}
		}
		n += 1
	}
	return n
}

@(private = "file")
sbsel_test_selected :: proc(app: ^App_State, want: []string) -> bool {
	if app.sbsel.count != len(want) do return false
	for w in want {
		if !sbsel_has(app, w) do return false
	}
	return true
}

@(test)
test_sbsel_click_anchor_toggle_range :: proc(t: ^testing.T) {
	app := sbsel_test_app(6)
	defer free(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]

	// Plain click: no extra selection, anchor moves.
	sbsel_click(app, u, 1, 0)
	testing.expect_value(t, app.sbsel.count, 0)
	testing.expect_value(t, sbsel_id_str(&app.sbsel.anchor), "s1")

	// ⌘-click with nothing selected takes in the open session, without switching it.
	app.sbsel = {}
	sbsel_click(app, u, 2, MOD_CMD)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s2"}), "cmd-click selects the open row and the clicked one")
	testing.expect_value(t, app.active_agent, 0)
	testing.expect_value(t, app.sbsel.units, 2)
	sbsel_click(app, u, 4, MOD_CMD)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s2", "s4"}), "second cmd-click adds")
	sbsel_click(app, u, 2, MOD_CMD)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s4"}), "cmd-click on a selected row removes it")
	testing.expect_value(t, sbsel_id_str(&app.sbsel.anchor), "s4")

	// ⇧-click: range from the anchor, across the two project groups (s0-s2 | s3-s5), replacing.
	sbsel_click(app, u, 1, MOD_SHIFT)
	testing.expect(t, sbsel_test_selected(app, {"s1", "s2", "s3", "s4"}), "shift range from anchor s4 up to s1")
	// ⌘⇧ adds a range; the anchor stays.
	sbsel_click(app, u, 0, 0)
	sbsel_click(app, u, 5, MOD_CMD)
	sbsel_click(app, u, 4, MOD_CMD | MOD_SHIFT)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s4", "s5"}), "cmd-shift unions the range")

	// ⇧-click with no anchor starts at the open session.
	app.sbsel = {}
	app.active_agent = 3
	sbsel_click(app, u, 5, MOD_SHIFT)
	testing.expect(t, sbsel_test_selected(app, {"s3", "s4", "s5"}), "range from the open session")
}

@(test)
test_sbsel_keyboard_extend_and_select_all :: proc(t: ^testing.T) {
	app := sbsel_test_app(5)
	defer free(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]
	app.active_agent = 2
	testing.expect_value(t, sbsel_extend(app, u, 1), 3)
	testing.expect(t, sbsel_test_selected(app, {"s2", "s3"}), "shift-down from the open row")
	testing.expect_value(t, sbsel_extend(app, u, 1), 4)
	testing.expect_value(t, sbsel_extend(app, u, 1), 4) // clamps at the last row
	testing.expect(t, sbsel_test_selected(app, {"s2", "s3", "s4"}), "extends to the end")
	_ = sbsel_extend(app, u, -1)
	_ = sbsel_extend(app, u, -1)
	_ = sbsel_extend(app, u, -1)
	testing.expect(t, sbsel_test_selected(app, {"s1", "s2"}), "shift-up shrinks then grows past the anchor")
	sbsel_select_all(app, u)
	testing.expect_value(t, app.sbsel.units, 5)
	sbsel_clear(app)
	testing.expect_value(t, app.sbsel.count, 0)
}

@(test)
test_sbsel_split_pill_counts_once :: proc(t: ^testing.T) {
	app := sbsel_test_app(5)
	defer free(app)
	app.splits[0] = Split_Tab{active = true, pane_count = 2}
	app.splits[0].panes[0] = 1
	app.splits[0].panes[1] = 2
	split_reset_weights(&app.splits[0])
	split_sync_ids_from_agents(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]
	testing.expect_value(t, nu, 4) // s0, [s1|s2], s3, s4

	// Range s0..s3 crosses the pill as one row and selects both of its panes.
	sbsel_click(app, u, 0, 0)
	sbsel_click(app, u, 2, MOD_SHIFT)
	testing.expect_value(t, app.sbsel.units, 3)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s1", "s2", "s3"}), "pill selects all its panes")

	// Keyboard steps over the pill in one move.
	app.sbsel = {}
	app.active_agent = 0
	testing.expect_value(t, sbsel_extend(app, u, 1), 1)
	testing.expect_value(t, sbsel_extend(app, u, 1), 2)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s1", "s2", "s3"}), "two steps reach s3")

	// Bulk targets: every session once, in sidebar order.
	ids: [8]Sbsel_Id
	n := sbsel_targets(app, u, ids[:])
	testing.expect_value(t, n, 4)
	testing.expect_value(t, sbsel_id_str(&ids[0]), "s0")
	testing.expect_value(t, sbsel_id_str(&ids[3]), "s3")

	// An action on a selected row acts on the selection; on an unselected one, only on that row.
	n2, bulk := sbsel_targets_for(app, u, 1, ids[:])
	testing.expect(t, bulk && n2 == 4, "row in the selection acts on all")
	n3, bulk3 := sbsel_targets_for(app, u, 3, ids[:])
	testing.expect(t, !bulk3 && n3 == 1 && sbsel_id_str(&ids[0]) == "s4", "row outside acts alone")

	// ⌘-click on the pill toggles it as one row.
	sbsel_click(app, u, 1, MOD_CMD)
	testing.expect(t, sbsel_test_selected(app, {"s0", "s3"}), "cmd-click removes the whole pill")
}

@(test)
test_sbsel_bulk_close_single_undo :: proc(t: ^testing.T) {
	app := sbsel_test_app(5)
	defer free(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]
	app.active_agent = 4
	sbsel_click(app, u, 1, 0)
	sbsel_click(app, u, 3, MOD_SHIFT)
	ids: [8]Sbsel_Id
	n := sbsel_targets(app, u, ids[:])
	testing.expect_value(t, n, 3)
	testing.expect_value(t, sbsel_bulk_close(app, ids[:n]), 3)
	testing.expect_value(t, app.agent_count, 5) // chats are kept, in Closed
	testing.expect_value(t, sbsel_test_listed(app), "04")
	testing.expect_value(t, agent_id(&app.agents[app.active_agent]), "s4")

	// One ⌘Z brings all three back, in place; one ⌘⇧Z closes all three again.
	testing.expect(t, sbsel_undo(app), "undo")
	testing.expect_value(t, sbsel_test_listed(app), "01234")
	testing.expect(t, sbsel_redo(app), "redo")
	testing.expect_value(t, sbsel_test_listed(app), "04")
	testing.expect(t, sbsel_undo(app), "undo again")
	testing.expect_value(t, sbsel_test_listed(app), "01234")

	// A single close after a bulk one is undone on its own first.
	sbc_close_one(app, 0)
	testing.expect_value(t, sbsel_test_listed(app), "1234")
	testing.expect(t, sbsel_undo(app), "single undo")
	testing.expect_value(t, sbsel_test_listed(app), "01234")

	// Opened again by hand: ⌘Z has nothing left to do for it and goes to the close before.
	sbc_close_one(app, 2)
	sbc_close_one(app, 3)
	select_agent(app, 3)
	testing.expect_value(t, sbsel_test_listed(app), "0134")
	testing.expect(t, sbsel_undo(app), "the one before")
	testing.expect_value(t, sbsel_test_listed(app), "01234")
}

// The sessions not in Closed, by number.
@(private = "file")
sbsel_test_listed :: proc(app: ^App_State) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< app.agent_count do if !sbg_closed_now(app, i) do strings.write_string(&b, agent_id(&app.agents[i])[1:])
	return strings.to_string(b)
}

// One ⌘Z brings back a whole project's chats, also when there are more than the undo list holds.
@(test)
test_sbsel_close_many_chats_undone_at_once :: proc(t: ^testing.T) {
	app := sbsel_test_app(40)
	defer free(app)
	ids: [40]Sbsel_Id
	for k in 0 ..< 40 do sbsel_id_set(&ids[k], agent_id(&app.agents[k]))
	app.agents[7].pinned = true
	app.active_agent = 3
	testing.expect_value(t, sbsel_bulk_close(app, ids[:]), 40)
	testing.expect_value(t, sbsel_test_listed(app), "")
	testing.expect_value(t, app.active_agent, -1)
	testing.expect(t, sbsel_undo(app))
	for i in 0 ..< 40 do testing.expectf(t, !sbg_closed_now(app, i), "%d is back", i)
	testing.expect(t, app.agents[7].pinned, "and pinned as it was")
	testing.expect(t, sbsel_redo(app))
	open := 0
	for i in 0 ..< 40 do if !sbg_closed_now(app, i) do open += 1
	testing.expect_value(t, open, 0)
}

@(test)
test_sbsel_close_in_closed :: proc(t: ^testing.T) {
	app := sbsel_test_app(4)
	defer free(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]
	app.active_agent = 1
	sbsel_click(app, u, 1, 0)
	sbsel_click(app, u, 2, MOD_SHIFT)
	ids: [8]Sbsel_Id
	n := sbsel_targets(app, u, ids[:])
	sbc_close_bare(app, ids[:n]) // nothing ends: both are in Closed
	testing.expect(t, sbg_settled_now(app, 1) && sbg_settled_now(app, 2), "closed")
	testing.expect_value(t, app.agent_count, 4)
	testing.expect(t, sbsel_undo(app), "undo")
	testing.expect(t, !sbg_settled_now(app, 1) && !sbg_settled_now(app, 2), "back")

	// Closing rows that are all in Closed moves them to History; an archived row from older state counts.
	sbg_settle(app, 2)
	app.agents[3].archived = true
	var_ids: [2]Sbsel_Id
	sbsel_id_set(&var_ids[0], "s2")
	sbsel_id_set(&var_ids[1], "s3")
	sbc_close(app, var_ids[:])
	testing.expect_value(t, app.agent_count, 2)

	// With an open one among them, the closed ones stay where they are.
	sbg_settle(app, 1)
	sbsel_id_set(&var_ids[0], "s0")
	sbsel_id_set(&var_ids[1], "s1")
	sbc_close(app, var_ids[:])
	testing.expect_value(t, app.agent_count, 2)
	testing.expect(t, sbg_settled_now(app, 0) && sbg_settled_now(app, 1))
}

// ⌫ on many rows asks before it ends terminals; chats go without a question.
@(test)
test_sbsel_backspace_asks_before_ending_many :: proc(t: ^testing.T) {
	app := sbsel_test_app(6)
	defer free(app)
	ids: [6]Sbsel_Id
	for k in 0 ..< 6 do sbsel_id_set(&ids[k], agent_id(&app.agents[k]))
	app.agents[4].data = Terminal_Data{}
	sbc_close_bare(app, ids[:])
	testing.expect(t, sbc_confirm_on_top(app))
	testing.expect_value(t, sbsel_test_listed(app), "012345")
	testing.expect(t, sbc_confirm_key(app, Event{kind = .Key_Down, key = .Escape}))
	sbc_close_bare(app, ids[:4])
	testing.expect(t, !sbc_confirm_on_top(app))
	testing.expect_value(t, sbsel_test_listed(app), "45")
}

@(test)
test_sbsel_open_in_split_grid :: proc(t: ^testing.T) {
	app := sbsel_test_app(6)
	defer free(app)
	ids: [6]Sbsel_Id
	for k in 0 ..< 6 do sbsel_id_set(&ids[k], fmt.tprintf("s%d", k))

	testing.expect(t, sbsel_open_in_split(app, ids[:2]), "two")
	sp := &app.splits[0]
	testing.expect(t, split_tree_valid(sp), "valid")
	testing.expect_value(t, sp.nodes[0].dir, Split_Dir.Row)
	testing.expect_value(t, app.active_agent, 0)

	// 3..6 make a grid; the pane order stays the selection order.
	for n in 3 ..= 6 {
		for si in 0 ..< MAX_SPLITS do app.splits[si] = {}
		testing.expect(t, sbsel_open_in_split(app, ids[:n]), "grid")
		sp = &app.splits[0]
		testing.expect(t, split_tree_valid(sp), "valid grid")
		testing.expect_value(t, sp.pane_count, n)
		testing.expect_value(t, split_tree_span(sp, 0, .Column), 2)
		testing.expect_value(t, split_tree_span(sp, 0, .Row), (n + 1) / 2)
		order: [MAX_SPLIT_PANES]int
		cnt := 0
		split_tree_inorder(sp, 0, &order, &cnt)
		for k in 0 ..< n {
			testing.expect_value(t, order[k], k)
			testing.expect_value(t, sp.panes[k], k)
		}
	}

	// Sessions already in a split leave it for the new one.
	for si in 0 ..< MAX_SPLITS do app.splits[si] = {}
	testing.expect(t, sbsel_open_in_split(app, ids[0:2]), "first pair")
	testing.expect(t, sbsel_open_in_split(app, ids[1:4]), "second split takes s1")
	si0, _ := find_split_for_agent(app, 0)
	si1, _ := find_split_for_agent(app, 1)
	testing.expect(t, si0 < 0 && si1 >= 0, "s0's split dissolved, s1 moved")
	testing.expect_value(t, app.splits[si1].pane_count, 3)
}

@(test)
test_sbsel_bulk_menu_copy :: proc(t: ^testing.T) {
	app := sbsel_test_app(5)
	defer free(app)
	st := &app.sbsel
	for k in 0 ..< 5 do sbsel_id_set(&st.ctx[k], fmt.tprintf("s%d", k))
	st.ctx_n = 5
	st.ctx_bulk = true
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := 0
	testing.expect(t, sbsel_ctx_items(app, &items, &n), "bulk menu")
	labels := [dynamic]string{}
	defer delete(labels)
	for i in 0 ..< n do append(&labels, items[i].label)
	testing.expect_value(t, labels[0], "Open in split")
	for l in labels do testing.expectf(t, !strings.contains(l, "rchive"), "no archive entry: %s", l)
	testing.expect_value(t, items[n - 1].label, "Close 5 sessions")
	testing.expect(t, items[n - 1].destructive, "close is destructive")

	// All of them closed: open again, or on to History.
	for k in 0 ..< 5 do sbg_settle(app, k)
	n = 0
	_ = sbsel_ctx_items(app, &items, &n)
	testing.expect_value(t, items[n - 2].label, "Open 5 again")
	testing.expect_value(t, items[n - 1].label, "Move 5 to History")

	// A single row's menu is untouched.
	st.ctx_bulk = false
	n = 0
	testing.expect(t, !sbsel_ctx_items(app, &items, &n), "single")
}

@(private = "file")
sbsel_fade :: proc(c: Color, a: f32) -> Color {return Color{c[0], c[1], c[2], c[3] * a}}

@(test)
test_sbsel_escape_and_click_outside_clear :: proc(t: ^testing.T) {
	app := sbsel_test_app(5)
	defer free(app)
	units: [16]Sbsel_Unit
	nu := sbsel_test_units(app, units[:])
	u := units[:nu]
	sg: Sidebar_Geom
	pick :: proc(app: ^App_State, u: []Sbsel_Unit) {
		app.sbsel = {}
		sbsel_click(app, u, 1, MOD_CMD) // s0 (open) + s1
		sbsel_click(app, u, 2, MOD_CMD) // + s2
	}

	// Esc clears without sidebar focus; an open menu takes Esc first.
	pick(app, u)
	app.sbsel.focus = false
	app.beh.overlay_count = 1
	testing.expect(t, !sbsel_handle_key(app, &sg, Event{kind = .Key_Down, key = .Escape}, true, true), "menu first")
	testing.expect_value(t, app.sbsel.count, 3)
	app.beh.overlay_count = 0
	testing.expect(t, sbsel_handle_key(app, &sg, Event{kind = .Key_Down, key = .Escape}, true, true), "second Esc")
	testing.expect_value(t, app.sbsel.count, 0)
	testing.expect(t, !sbsel_handle_key(app, &sg, Event{kind = .Key_Down, key = .Escape}, true, true), "nothing to clear: Esc passes on")

	// A press outside any row (workspace, composer, title bar, headers, empty sidebar) clears.
	pick(app, u)
	sbsel_on_pointer(app, u, -1, 0)
	testing.expect_value(t, app.sbsel.count, 0)
	// A plain press on an unselected row clears; its release then opens it alone.
	pick(app, u)
	sbsel_on_pointer(app, u, 4, 0)
	testing.expect_value(t, app.sbsel.count, 0)
	sbsel_click(app, u, 4, 0)
	testing.expect_value(t, app.sbsel.count, 0)
	testing.expect_value(t, sbsel_id_str(&app.sbsel.anchor), "s4")

	// Kept: a ⌘/⇧ press on any row, and a plain or right press on a selected row (drag / bulk menu).
	pick(app, u)
	sbsel_on_pointer(app, u, 4, MOD_CMD)
	sbsel_on_pointer(app, u, 3, MOD_SHIFT)
	sbsel_on_pointer(app, u, 2, 0)
	testing.expect_value(t, app.sbsel.count, 3)
	// ...but a plain click (no drag) on a selected row still selects just it on release.
	sbsel_click(app, u, 2, 0)
	testing.expect_value(t, app.sbsel.count, 0)

	// Bulk actions clear: the bulk menu run, then the Delete key.
	pick(app, u)
	app.sbsel.ctx_n = sbsel_targets(app, u, app.sbsel.ctx[:])
	app.sbsel.ctx_bulk = true
	testing.expect(t, sbsel_ctx_run(app, .Settle_Session), "settle")
	testing.expect_value(t, app.sbsel.count, 0)
	pick(app, u)
	app.sbsel.ctx_n = sbsel_targets(app, u, app.sbsel.ctx[:])
	app.sbsel.ctx_bulk = true
	testing.expect(t, sbsel_ctx_run(app, .Open_In_Split), "open in split")
	testing.expect_value(t, app.sbsel.count, 0)
	pick(app, u)
	app.sbsel.ctx_n = sbsel_targets(app, u, app.sbsel.ctx[:])
	app.sbsel.ctx_bulk = true
	testing.expect(t, sbsel_ctx_run(app, .Close_Session), "close")
	testing.expect_value(t, app.sbsel.count, 0)
}
