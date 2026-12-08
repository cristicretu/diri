package diri

// Parent rows with child sessions (agent-spawned batches, e.g. "spawn 10 agents on forge") get a
// collapse toggle: the chevron takes the parent's icon slot on hover (down = expanded) and stays
// as a right chevron while collapsed. Children stay ordinary rows nested under the parent; nothing
// is folded into a summary row. A collapsed parent never hides the selected session.
//
// Cost: has-children facts are recorded while sbg_emit_tree walks the tree (no extra pass);
// collapsed ids are a short list consulted only for parents.

SBG_TREE_MAX :: 64

Sbg_Tree_State :: struct {
	collapsed:     [SBG_TREE_MAX][64]u8,
	collapsed_len: [SBG_TREE_MAX]u8,
	count:         int,
	kids_gen:      [MAX_AGENTS]int, // == app.sbg.rebuilds when the row has children this rebuild
}

g_sbg_tree: Sbg_Tree_State

sbg_tree_find :: proc(id: string) -> int {
	for i in 0 ..< g_sbg_tree.count {
		if string(g_sbg_tree.collapsed[i][:g_sbg_tree.collapsed_len[i]]) == id do return i
	}
	return -1
}

sbg_tree_is_collapsed :: proc(app: ^App_State, idx: int) -> bool {
	if g_sbg_tree.count == 0 || idx < 0 || idx >= app.agent_count do return false
	return sbg_tree_find(agent_id(&app.agents[idx])) >= 0
}

sbg_tree_has_kids :: proc(app: ^App_State, idx: int) -> bool {
	return idx >= 0 && idx < MAX_AGENTS && g_sbg_tree.kids_gen[idx] == app.sbg.rebuilds && app.sbg.rebuilds > 0
}

sbg_tree_toggle :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	id := agent_id(&app.agents[idx])
	if len(id) == 0 do return
	if i := sbg_tree_find(id); i >= 0 {
		last := g_sbg_tree.count - 1
		g_sbg_tree.collapsed[i] = g_sbg_tree.collapsed[last]
		g_sbg_tree.collapsed_len[i] = g_sbg_tree.collapsed_len[last]
		g_sbg_tree.count = last
	} else if g_sbg_tree.count < SBG_TREE_MAX {
		n := min(len(id), 64)
		copy(g_sbg_tree.collapsed[g_sbg_tree.count][:n], id[:n])
		g_sbg_tree.collapsed_len[g_sbg_tree.count] = u8(n)
		g_sbg_tree.count += 1
	}
	sbg_mark_dirty(app, true)
}

// Called by sbg_emit_tree with the number of children found under `idx`. True = skip them.
sbg_tree_skip_kids :: proc(app: ^App_State, idx: int, kid_count: int) -> bool {
	if kid_count <= 0 || idx < 0 || idx >= MAX_AGENTS do return false
	g_sbg_tree.kids_gen[idx] = app.sbg.rebuilds
	if !sbg_tree_is_collapsed(app, idx) do return false
	// Never hide the session the user is looking at.
	act := app.active_agent
	if act >= 0 && act < app.agent_count && act < MAX_AGENTS {
		p := int(app.sbg.parent[act])
		for steps := 0; p >= 0 && steps < 8; steps += 1 {
			if p == idx do return false
			p = int(app.sbg.parent[p])
		}
	}
	return true
}

sbg_tree_toggle_rect :: proc(r: Rect) -> Rect {
	return Rect{r.x + 4, r.y, 24, r.h}
}

// Left icon slot of a top-level parent row: true when the chevron was drawn in place of the icon.
sbg_tree_draw_toggle :: proc(dl: ^Draw_List, app: ^App_State, idx: int, r: Rect, depth: u8, hov, emph: bool, th: ^Theme) -> bool {
	if depth != 0 || !sbg_tree_has_kids(app, idx) do return false
	collapsed := sbg_tree_is_collapsed(app, idx)
	if !hov && !collapsed do return false
	col := emph || hov ? th.text_secondary : th.text_muted
	draw_ui_icon(dl, collapsed ? .Chevron_Right : .Chevron_Down, r.x + 16, r.y + r.h * 0.5, 12.0, col)
	return true
}

// sbg_handle_click hook: a click on a parent row's icon slot toggles its children.
sbg_tree_handle_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || sg.sbg.meta[ri].depth != 0 do continue
		if !rect_contains(sbg_tree_toggle_rect(row.r), x, y) do continue
		if !sbg_tree_has_kids(app, row.agent_idx) do return false
		sbg_tree_toggle(app, row.agent_idx)
		return true
	}
	return false
}
