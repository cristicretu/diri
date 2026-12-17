package diri

import "core:encoding/json"
import "core:strings"

// Parent rows with child sessions (agent-spawned batches, e.g. "spawn 10 agents on forge") get a
// collapse toggle: the chevron takes the parent's icon slot on hover (down = expanded) and stays
// as a right chevron while collapsed. Children stay ordinary rows nested under the parent; nothing
// is folded into a summary row. A collapsed parent still lists the open session, and only that one.
//
// Collapsed parent ids are kept across launches in layout.json ("collapsed_trees") alongside the
// rest of the window layout, and live per-App_State in app.sbg.tree.
//
// Cost: has-children facts are recorded while sbg_emit_tree walks the tree (no extra pass);
// collapsed ids are a short list consulted only for parents.

SBG_TREE_MAX :: 256

Sbg_Tree_State :: struct {
	collapsed:     [SBG_TREE_MAX][64]u8,
	collapsed_len: [SBG_TREE_MAX]u8,
	count:         int,
	rev:           u32,
	kept:          int, // sbg_tree_kept at the last rebuild
	kids_gen:      [MAX_AGENTS]int, // == app.sbg.rebuilds when the row has children this rebuild
}

sbg_tree_find :: proc(app: ^App_State, id: string) -> int {
	t := &app.sbg.tree
	for i in 0 ..< t.count {
		if string(t.collapsed[i][:t.collapsed_len[i]]) == id do return i
	}
	return -1
}

sbg_tree_is_collapsed :: proc(app: ^App_State, idx: int) -> bool {
	if app.sbg.tree.count == 0 || idx < 0 || idx >= app.agent_count do return false
	return sbg_tree_find(app, agent_id(&app.agents[idx])) >= 0
}

sbg_tree_has_kids :: proc(app: ^App_State, idx: int) -> bool {
	return idx >= 0 && idx < MAX_AGENTS && app.sbg.tree.kids_gen[idx] == app.sbg.rebuilds && app.sbg.rebuilds > 0
}

@(private = "file")
sbg_tree_make_room :: proc(app: ^App_State) {
	t := &app.sbg.tree
	if t.count < SBG_TREE_MAX do return
	w := 0
	for i in 0 ..< t.count {
		id := string(t.collapsed[i][:t.collapsed_len[i]])
		if find_agent_idx_by_id(app, id) >= 0 {
			if w != i {
				t.collapsed[w] = t.collapsed[i]
				t.collapsed_len[w] = t.collapsed_len[i]
			}
			w += 1
		}
	}
	t.count = w
	if t.count >= SBG_TREE_MAX {
		for i in 1 ..< t.count {
			t.collapsed[i - 1] = t.collapsed[i]
			t.collapsed_len[i - 1] = t.collapsed_len[i]
		}
		t.count -= 1
	}
}

sbg_tree_toggle :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	id := agent_id(&app.agents[idx])
	if len(id) == 0 do return
	t := &app.sbg.tree
	if i := sbg_tree_find(app, id); i >= 0 {
		for k in i + 1 ..< t.count {
			t.collapsed[k - 1] = t.collapsed[k]
			t.collapsed_len[k - 1] = t.collapsed_len[k]
		}
		t.count -= 1
	} else {
		sbg_tree_make_room(app)
		n := min(len(id), 64)
		copy(t.collapsed[t.count][:n], id[:n])
		t.collapsed_len[t.count] = u8(n)
		t.count += 1
	}
	t.rev += 1
	sbg_mark_dirty(app, true)
	if app.layout_store.restored && len(app.layout_store.path) > 0 {
		app.layout_store.last_sig = layout_signature(app)
		app.layout_store.dirty = false
		app.layout_store.last_write = app.elapsed_sec
		layout_store_save(app)
	}
}

// ── layout.json ─────────────────────────────────────────────────────────────

sbg_tree_saved_sig :: proc(app: ^App_State) -> u64 {
	return u64(app.sbg.tree.rev)
}

sbg_tree_write_json :: proc(app: ^App_State, sb: ^strings.Builder) {
	t := &app.sbg.tree
	if t.count == 0 do return
	strings.write_string(sb, `,"collapsed_trees":[`)
	for i in 0 ..< t.count {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, string(t.collapsed[i][:t.collapsed_len[i]]))
	}
	strings.write_byte(sb, ']')
}

sbg_tree_read_json :: proc(app: ^App_State, root: json.Object) {
	arr, ok := root["collapsed_trees"].(json.Array)
	if !ok do return
	t := &app.sbg.tree
	changed := false
	for v in arr {
		id, is_s := v.(json.String)
		if !is_s || len(id) == 0 || len(id) > 64 do continue
		if sbg_tree_find(app, id) >= 0 do continue
		if t.count >= SBG_TREE_MAX do break
		n := len(id)
		copy(t.collapsed[t.count][:n], id[:n])
		t.collapsed_len[t.count] = u8(n)
		t.count += 1
		changed = true
	}
	if changed {
		t.rev += 1
		sbg_mark_dirty(app, false)
	}
}

// Called by sbg_emit_tree for a row with children. True = its children are put away.
// Only top-level rows have a toggle, so a nested parent always lists its children: an id collapsed
// before the row moved under another one would otherwise stay shut with nothing to open it.
sbg_tree_folds :: proc(app: ^App_State, idx, depth: int) -> bool {
	if idx < 0 || idx >= MAX_AGENTS do return false
	app.sbg.tree.kids_gen[idx] = app.sbg.rebuilds
	return depth == 0 && sbg_tree_is_collapsed(app, idx)
}

// The child of `idx` on the way down to the open session, or -1. A collapsed parent keeps just that
// row, as a closed project does.
sbg_tree_kept_child :: proc(app: ^App_State, idx: int) -> int {
	i := app.active_agent
	if i < 0 || i >= min(app.agent_count, MAX_AGENTS) do return -1
	for steps := 0; i >= 0 && steps < 8; steps += 1 {
		p := int(app.sbg.parent[i])
		if p == idx do return i
		i = p
	}
	return -1
}

// The open session when a collapsed parent keeps a row for it, or -1. sbg_ensure rebuilds when it changes.
sbg_tree_kept :: proc(app: ^App_State) -> int {
	if app.sbg.tree.count == 0 || app.active_agent < 0 || app.active_agent >= min(app.agent_count, MAX_AGENTS) do return -1
	i := int(app.sbg.parent[app.active_agent])
	for steps := 0; i >= 0 && steps < 8; steps += 1 {
		if app.sbg.parent[i] < 0 && sbg_tree_is_collapsed(app, i) do return app.active_agent
		i = int(app.sbg.parent[i])
	}
	return -1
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
