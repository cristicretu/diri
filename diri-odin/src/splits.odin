package diri

import "core:fmt"
import "core:math"
import "core:strings"

MAX_SPLITS      :: 32
MAX_SPLIT_PANES :: 6
MAX_SPLIT_NODES :: MAX_SPLIT_PANES * 2 - 1

Split_Drop_Side :: enum {
	None,
	Left,
	Right,
	Above,
	Below,
}

// The words tools and the daemon use ("none", "left", "right", "bottom"); any other word is right.
split_side_parse :: proc(wire: string) -> Split_Drop_Side {
	switch wire {
	case "", "none": return .None
	case "left":     return .Left
	case "bottom":   return .Below
	}
	return .Right
}

// A split tab is a small binary tree. Row puts `a` left of `b`; Column puts `a` above `b`.
// Leaves index the flat pane arrays, which are kept in visual (in-order) order.
Split_Dir :: enum u8 {
	Leaf,
	Row,
	Column,
}

Split_Node :: struct {
	dir:   Split_Dir,
	pane:  i8,  // Leaf: index into panes
	a, b:  i8,  // Row/Column: child node indices (always greater than the parent's)
	ratio: f32, // Share of `a` along the split axis
}

Split_Tab :: struct {
	active:       bool,
	pane_ids:     [MAX_SPLIT_PANES][64]u8,
	pane_id_len:  [MAX_SPLIT_PANES]int,
	panes:        [MAX_SPLIT_PANES]int, // Live indices into app.agents; -1 = new-session draft pane
	weights:      [MAX_SPLIT_PANES]f32, // Seed widths when a flat row tree is built
	pane_count:   int,
	focused:      int,                  // Active pane [0 ..< pane_count]
	nodes:        [MAX_SPLIT_NODES]Split_Node, // Pre-order; nodes[0] is the root
	node_count:   int,
	draft_group:  [MAX_SPLIT_PANES]int, // Draft pane's project (-1 = none)
	draft_serial: [MAX_SPLIT_PANES]u32, // Nonzero marks a draft pane; stable across reorders
}

Split_Visual_State :: struct {
	morph_sp:        Spring,          // 0.0 = sidebar pill -> 1.0 = mini floating preview card
	drop_last:       Split_Drop_Side, // the side the preview names while it fades
	drop_side:       Split_Drop_Side, // Where a dragged session would go (split_drag.odin)
	zone_x_sp:       Spring,          // The preview slides from one place to the next
	zone_y_sp:       Spring,
	zone_w_sp:       Spring,
	zone_h_sp:       Spring,
	zone_alpha_sp:   Spring,
	zone_has_pos:    bool,
	lag:             [2]f32,          // Follow-through: the card's content trails the pointer by this (sidebar_drag_settle.odin)
	lag_moved:       [2]f32,          // pointer movement since the last frame
	pane_scrolls:    [MAX_SPLIT_PANES]Scroll_Area,
	pane_auto_scroll:[MAX_SPLIT_PANES]bool,
	pane_btn_r:      [MAX_SPLIT_PANES]Rect, // each pane's split menu button (toolbar.odin); zero outside a split
	sheet:           Rect, // the workspace the panes were last laid out in
	pane_rects:      [MAX_SPLIT_PANES]Rect,
	pane_vp_rects:   [MAX_SPLIT_PANES]Rect,
	pane_comp_rects: [MAX_SPLIT_PANES]Rect,
	pane_seam_r:     [MAX_SPLIT_PANES]Rect, // Where the divider can be grabbed (seams.odin)
	resize_off:      [2]f32,                // pointer to divider when grabbed, so it doesn't jump
	resizing_div:    int,                   // -1 when idle, else divider index [0 ..< pane_count - 1]
	hover_split_idx: int,                   // Split pill currently hovered in sidebar (-1 = none)
	hover_split_r:   Rect,
	hover_card_sp:   Spring,
	seam_line:       [MAX_SPLIT_PANES]Rect, // 1pt divider line per divider
	seam_col:        [MAX_SPLIT_PANES]bool, // Divider splits a Column (horizontal line, vertical drag)
}

// ── Split tree ───────────────────────────────────────────────────────────────

split_is_draft :: proc(sp: ^Split_Tab, pi: int) -> bool {
	return pi >= 0 && pi < sp.pane_count && sp.panes[pi] < 0 && sp.draft_serial[pi] != 0
}

// Panes spanned along `dir`: panes stacked across the other axis share one slot.
split_tree_span :: proc(sp: ^Split_Tab, n: int, dir: Split_Dir) -> int {
	if n < 0 || n >= sp.node_count do return 1
	nd := sp.nodes[n]
	if nd.dir == .Leaf do return 1
	sa := split_tree_span(sp, int(nd.a), dir)
	sb := split_tree_span(sp, int(nd.b), dir)
	return nd.dir == dir ? sa + sb : max(sa, sb)
}

split_tree_valid :: proc(sp: ^Split_Tab) -> bool {
	if sp.pane_count <= 0 || sp.node_count != sp.pane_count * 2 - 1 do return false
	seen: [MAX_SPLIT_PANES]bool
	refs: [MAX_SPLIT_NODES]int
	for i in 0 ..< sp.node_count {
		nd := sp.nodes[i]
		switch nd.dir {
		case .Leaf:
			p := int(nd.pane)
			if p < 0 || p >= sp.pane_count || seen[p] do return false
			seen[p] = true
		case .Row, .Column:
			a, b := int(nd.a), int(nd.b)
			if a <= i || b <= i || a >= sp.node_count || b >= sp.node_count || a == b do return false
			refs[a] += 1
			refs[b] += 1
		}
	}
	for i in 1 ..< sp.node_count {
		if refs[i] != 1 do return false
	}
	return true
}

// Flat left-to-right row seeded from `weights` (legacy splits and drag-to-split pairs).
split_tree_build_row :: proc(sp: ^Split_Tab) {
	n := sp.pane_count
	sp.node_count = 0
	if n <= 0 do return
	split_normalize_weights(sp)
	rest: f32 = 1
	for i in 0 ..< n - 1 {
		w := sp.weights[i]
		sp.nodes[2 * i] = Split_Node{dir = .Row, a = i8(2 * i + 1), b = i8(2 * i + 2), ratio = rest > 0.001 ? clamp(w / rest, 0.05, 0.95) : 0.5}
		sp.nodes[2 * i + 1] = Split_Node{dir = .Leaf, pane = i8(i)}
		rest -= w
	}
	sp.nodes[2 * (n - 1)] = Split_Node{dir = .Leaf, pane = i8(n - 1)}
	sp.node_count = 2 * n - 1
}

split_tree_ensure :: proc(sp: ^Split_Tab) {
	if !split_tree_valid(sp) do split_tree_build_row(sp)
}

@(private = "file")
split_tree_copy :: proc(src: ^[MAX_SPLIT_NODES]Split_Node, src_count, n: int, dst: ^[MAX_SPLIT_NODES]Split_Node, cnt: ^int) -> int {
	if n < 0 || n >= src_count || cnt^ >= MAX_SPLIT_NODES do return -1
	me := cnt^
	cnt^ += 1
	nd := src[n]
	dst[me] = nd
	if nd.dir != .Leaf {
		a := split_tree_copy(src, src_count, int(nd.a), dst, cnt)
		b := split_tree_copy(src, src_count, int(nd.b), dst, cnt)
		dst[me].a = i8(a)
		dst[me].b = i8(b)
	}
	return me
}

// Rewrites the reachable tree from `root` into pre-order, dropping orphans.
split_tree_compact :: proc(sp: ^Split_Tab, root: int = 0) {
	src := sp.nodes
	cnt := 0
	sp.nodes = {}
	_ = split_tree_copy(&src, MAX_SPLIT_NODES, root, &sp.nodes, &cnt)
	sp.node_count = cnt
}

split_tree_find_leaf :: proc(sp: ^Split_Tab, pane: int) -> (node, parent: int) {
	node, parent = -1, -1
	for i in 0 ..< sp.node_count {
		if sp.nodes[i].dir == .Leaf && int(sp.nodes[i].pane) == pane {
			node = i
			break
		}
	}
	if node < 0 do return
	for i in 0 ..< sp.node_count {
		nd := sp.nodes[i]
		if nd.dir != .Leaf && (int(nd.a) == node || int(nd.b) == node) {
			parent = i
			break
		}
	}
	return
}

// Splits the leaf of pane `target` in `dir`, adding leaf `new_pane` after it (or before).
split_tree_insert :: proc(sp: ^Split_Tab, target, new_pane: int, dir: Split_Dir, before: bool = false) -> bool {
	if dir == .Leaf || sp.node_count + 2 > MAX_SPLIT_NODES do return false
	leaf, _ := split_tree_find_leaf(sp, target)
	if leaf < 0 do return false
	ia, ib := sp.node_count, sp.node_count + 1
	sp.nodes[ia] = sp.nodes[leaf]
	sp.nodes[ib] = Split_Node{dir = .Leaf, pane = i8(new_pane)}
	if before do ia, ib = ib, ia
	sp.nodes[leaf] = Split_Node{dir = dir, a = i8(ia), b = i8(ib), ratio = 0.5}
	sp.node_count += 2
	split_tree_compact(sp)
	return true
}

// Adds leaf `new_pane` beside the whole tree, sized like one more pane along `dir`.
split_tree_wrap_root :: proc(sp: ^Split_Tab, new_pane: int, dir: Split_Dir, before: bool) -> bool {
	if dir == .Leaf || sp.node_count <= 0 || sp.node_count + 2 > MAX_SPLIT_NODES do return false
	old_root := sp.node_count
	leaf := old_root + 1
	sp.nodes[old_root] = sp.nodes[0]
	sp.nodes[leaf] = Split_Node{dir = .Leaf, pane = i8(new_pane)}
	sp.node_count += 2
	span := f32(split_tree_span(sp, old_root, dir))
	a, b := old_root, leaf
	ratio := span / (span + 1)
	if before {
		a, b = leaf, old_root
		ratio = 1 / (span + 1)
	}
	sp.nodes[0] = Split_Node{dir = dir, a = i8(a), b = i8(b), ratio = ratio}
	split_tree_compact(sp)
	return true
}

// Adds leaf `new_pane` on `side` of pane `target`, or of the whole split.
split_tree_place :: proc(sp: ^Split_Tab, target, new_pane: int, side: Split_Drop_Side, whole: bool) -> bool {
	if side == .None do return false
	dir: Split_Dir = (side == .Left || side == .Right) ? .Row : .Column
	before := side == .Left || side == .Above
	if whole do return split_tree_wrap_root(sp, new_pane, dir, before)
	return split_tree_insert(sp, target, new_pane, dir, before)
}

// Removes pane `pane`'s leaf (its sibling takes the parent's space) and renumbers later panes.
split_tree_remove_pane :: proc(sp: ^Split_Tab, pane: int) {
	leaf, parent := split_tree_find_leaf(sp, pane)
	if leaf < 0 do return
	if parent < 0 {
		sp.node_count = 0
	} else {
		p := sp.nodes[parent]
		sib := int(p.a) == leaf ? int(p.b) : int(p.a)
		sp.nodes[parent] = sp.nodes[sib]
		split_tree_compact(sp)
	}
	for i in 0 ..< sp.node_count {
		if sp.nodes[i].dir == .Leaf && int(sp.nodes[i].pane) > pane do sp.nodes[i].pane -= 1
	}
}

split_tree_inorder :: proc(sp: ^Split_Tab, n: int, out: ^[MAX_SPLIT_PANES]int, cnt: ^int) {
	if n < 0 || n >= sp.node_count do return
	nd := sp.nodes[n]
	if nd.dir == .Leaf {
		if cnt^ < MAX_SPLIT_PANES {
			out[cnt^] = int(nd.pane)
			cnt^ += 1
		}
		return
	}
	split_tree_inorder(sp, int(nd.a), out, cnt)
	split_tree_inorder(sp, int(nd.b), out, cnt)
}

// Reorders the pane arrays into visual order (left-to-right, top-to-bottom), so pane cycling,
// the sidebar pill and persistence all follow what is on screen.
split_tree_canonicalize :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State) {
	order: [MAX_SPLIT_PANES]int
	cnt := 0
	split_tree_inorder(sp, 0, &order, &cnt)
	if cnt != sp.pane_count do return
	identity := true
	for i in 0 ..< cnt {
		if order[i] != i do identity = false
	}
	if identity do return
	old := sp^
	old_scr: [MAX_SPLIT_PANES]Scroll_Area
	old_auto: [MAX_SPLIT_PANES]bool
	if vis != nil {
		old_scr = vis.pane_scrolls
		old_auto = vis.pane_auto_scroll
	}
	new_of: [MAX_SPLIT_PANES]int
	for k in 0 ..< cnt {
		o := order[k]
		new_of[o] = k
		sp.panes[k] = old.panes[o]
		sp.pane_ids[k] = old.pane_ids[o]
		sp.pane_id_len[k] = old.pane_id_len[o]
		sp.weights[k] = old.weights[o]
		sp.draft_group[k] = old.draft_group[o]
		sp.draft_serial[k] = old.draft_serial[o]
		if vis != nil {
			vis.pane_scrolls[k] = old_scr[o]
			vis.pane_auto_scroll[k] = old_auto[o]
		}
	}
	sp.focused = new_of[clamp(old.focused, 0, cnt - 1)]
	for i in 0 ..< sp.node_count {
		if sp.nodes[i].dir == .Leaf do sp.nodes[i].pane = i8(new_of[int(sp.nodes[i].pane)])
	}
}

// Divider `di` is the di-th internal node in pre-order (the node array order).
split_tree_internal_node :: proc(sp: ^Split_Tab, di: int) -> int {
	k := 0
	for i in 0 ..< sp.node_count {
		if sp.nodes[i].dir == .Leaf do continue
		if k == di do return i
		k += 1
	}
	return -1
}

split_tree_rects :: proc(sp: ^Split_Tab, sheet: Rect, out: ^[MAX_SPLIT_NODES]Rect) {
	if sp.node_count <= 0 do return
	out[0] = sheet
	for i in 0 ..< sp.node_count {
		nd := sp.nodes[i]
		if nd.dir == .Leaf do continue
		r := out[i]
		t := clamp(nd.ratio, 0.05, 0.95)
		if nd.dir == .Row {
			wa := math.round(r.w * t)
			out[nd.a] = Rect{r.x, r.y, wa, r.h}
			out[nd.b] = Rect{r.x + wa, r.y, r.w - wa, r.h}
		} else {
			ha := math.round(r.h * t)
			out[nd.a] = Rect{r.x, r.y, r.w, ha}
			out[nd.b] = Rect{r.x, r.y + ha, r.w, r.h - ha}
		}
	}
}

// Equal shares: every internal node splits by how many panes each side spans along its axis.
split_reset_weights :: proc(sp: ^Split_Tab) {
	if sp.pane_count <= 0 do return
	w := 1.0 / f32(sp.pane_count)
	for i in 0 ..< sp.pane_count {
		sp.weights[i] = w
	}
	if !split_tree_valid(sp) {
		split_tree_build_row(sp)
		return
	}
	for i in 0 ..< sp.node_count {
		nd := &sp.nodes[i]
		if nd.dir == .Leaf do continue
		sa := f32(split_tree_span(sp, int(nd.a), nd.dir))
		sb := f32(split_tree_span(sp, int(nd.b), nd.dir))
		nd.ratio = sa / (sa + sb)
	}
}

SPLIT_PANE_MIN_W :: f32(210)
SPLIT_PANE_MIN_H :: f32(160)

// One more pane in an already narrow one leaves no room to read: the split evens out instead.
split_even_if_tight :: proc(sp: ^Split_Tab, sheet: Rect) {
	if sp.pane_count < 3 || sheet.w <= 0 || sheet.h <= 0 do return
	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(sp, sheet, &rects)
	for i in 0 ..< sp.node_count {
		if sp.nodes[i].dir != .Leaf || (rects[i].w >= SPLIT_PANE_MIN_W && rects[i].h >= SPLIT_PANE_MIN_H) do continue
		split_reset_weights(sp)
		return
	}
}

split_normalize_weights :: proc(sp: ^Split_Tab) {
	if sp.pane_count <= 0 do return
	sum: f32 = 0
	for i in 0 ..< sp.pane_count {
		if sp.weights[i] <= 0.01 {
			w := 1.0 / f32(sp.pane_count)
			for j in 0 ..< sp.pane_count do sp.weights[j] = w
			return
		}
		sum += sp.weights[i]
	}
	if sum <= 0.001 do return
	for i in 0 ..< sp.pane_count {
		sp.weights[i] /= sum
	}
}

split_compute_pane_layout :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, sheet: Rect, hdr_h, comp_h: f32) {
	if !sp.active || sp.pane_count <= 0 do return
	split_tree_ensure(sp)
	sp.focused = clamp(sp.focused, 0, sp.pane_count - 1)
	vis.sheet = sheet

	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(sp, sheet, &rects)
	di := 0
	for i in 0 ..< sp.node_count {
		nd := sp.nodes[i]
		if nd.dir != .Leaf {
			if di >= MAX_SPLIT_PANES do continue
			r, ra := rects[i], rects[nd.a]
			if nd.dir == .Row {
				// A side-by-side divider starts under the toolbar row: the row runs unbroken across panes.
				x := ra.x + ra.w
				y0 := r.y <= sheet.y + 0.5 ? r.y + hdr_h : r.y
				vis.pane_seam_r[di] = seam_grab_x(x, y0, r.y + r.h - y0)
				vis.seam_line[di] = Rect{x, y0, 1.0, r.y + r.h - y0}
			} else {
				y := ra.y + ra.h
				vis.pane_seam_r[di] = seam_grab_y(y, r.x, r.w)
				vis.seam_line[di] = Rect{r.x, y, r.w, 1.0}
			}
			vis.seam_col[di] = nd.dir == .Column
			di += 1
			continue
		}
		pi := int(nd.pane)
		pr := rects[i]
		vis.pane_rects[pi] = pr
		col_x, col_w := chat_lane_column(pr.x, pr.w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN) // chat_column.odin
		pcr := Rect{col_x, pr.y + pr.h - comp_h - 16.0, col_w, comp_h}
		vis.pane_comp_rects[pi] = pcr
		vis.pane_vp_rects[pi] = Rect{pr.x, pr.y + hdr_h + 1.0, pr.w, max(0, pcr.y - (pr.y + hdr_h + 1.0) - 10.0)}
	}
}

// Drags divider `div_idx` 1:1 with the pointer (x for side-by-side, y for stacked panes).
split_resize_divider :: proc(sp: ^Split_Tab, sheet: Rect, div_idx: int, mouse_x: f32, mouse_y: f32 = -1) {
	if !sp.active || sheet.w < 100.0 do return
	split_tree_ensure(sp)
	node := split_tree_internal_node(sp, div_idx)
	if node < 0 do return
	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(sp, sheet, &rects)
	r := rects[node]
	nd := &sp.nodes[node]
	if nd.dir == .Row {
		if r.w < 40.0 do return
		min_frac := min(f32(0.45), max(0.16, SPLIT_PANE_MIN_W / r.w))
		nd.ratio = clamp((mouse_x - r.x) / r.w, min_frac, 1.0 - min_frac)
	} else {
		if mouse_y < 0 || r.h < 40.0 do return
		min_frac := min(f32(0.45), max(0.16, SPLIT_PANE_MIN_H / r.h))
		nd.ratio = clamp((mouse_y - r.y) / r.h, min_frac, 1.0 - min_frac)
	}
}

split_pane_id :: proc(sp: ^Split_Tab, pi: int) -> string {
	if pi < 0 || pi >= sp.pane_count do return ""
	n := sp.pane_id_len[pi]
	if n <= 0 do return ""
	return string(sp.pane_ids[pi][:n])
}

split_set_pane_id :: proc(sp: ^Split_Tab, pi: int, id: string) {
	if pi < 0 || pi >= MAX_SPLIT_PANES do return
	n := min(len(id), len(sp.pane_ids[pi]))
	if n > 0 do copy(sp.pane_ids[pi][:n], id[:n])
	sp.pane_id_len[pi] = n
}

split_pane_copy :: proc(sp: ^Split_Tab, dst, src: int) {
	sp.panes[dst] = sp.panes[src]
	sp.pane_ids[dst] = sp.pane_ids[src]
	sp.pane_id_len[dst] = sp.pane_id_len[src]
	sp.weights[dst] = sp.weights[src]
	sp.draft_group[dst] = sp.draft_group[src]
	sp.draft_serial[dst] = sp.draft_serial[src]
}

// Drops pane `pi` from the tree and the pane arrays. No dissolve and no selection change.
split_drop_pane :: proc(sp: ^Split_Tab, pi: int, vis: ^Split_Visual_State) {
	if pi < 0 || pi >= sp.pane_count do return
	split_tree_ensure(sp)
	split_tree_remove_pane(sp, pi)
	for j := pi; j < sp.pane_count - 1; j += 1 {
		split_pane_copy(sp, j, j + 1)
		if vis != nil {
			vis.pane_scrolls[j] = vis.pane_scrolls[j + 1]
			vis.pane_auto_scroll[j] = vis.pane_auto_scroll[j + 1]
		}
	}
	if vis != nil do vis.resizing_div = -1 // the dividers are numbered anew
	sp.pane_count -= 1
	if sp.pane_count >= 0 && sp.pane_count < MAX_SPLIT_PANES {
		sp.panes[sp.pane_count] = 0
		sp.pane_id_len[sp.pane_count] = 0
		sp.draft_serial[sp.pane_count] = 0
	}
	if sp.focused > pi do sp.focused -= 1
	sp.focused = clamp(sp.focused, 0, max(0, sp.pane_count - 1))
}

find_split_for_agent :: proc(app: ^App_State, agent_idx: int) -> (split_idx: int, pane_pos: int) {
	if agent_idx < 0 || agent_idx >= app.agent_count do return -1, -1
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			if sp.panes[pi] == agent_idx do return si, pi
		}
	}
	return -1, -1
}

split_primary_group :: proc(app: ^App_State, si: int) -> int {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active || app.splits[si].pane_count == 0 do return 0
	p0 := split_first_agent(app, si)
	if p0 >= 0 && p0 < app.agent_count do return app.agents[p0].group
	return 0
}

// First pane that holds a session (draft panes hold none). -1 when every pane is a draft.
split_first_agent :: proc(app: ^App_State, si: int) -> int {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return -1
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		if sp.panes[pi] >= 0 && sp.panes[pi] < app.agent_count do return sp.panes[pi]
	}
	return -1
}

split_sync_ids_from_agents :: proc(app: ^App_State) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if ai >= 0 && ai < app.agent_count {
				split_set_pane_id(sp, pi, agent_id(&app.agents[ai]))
			}
		}
	}
}

split_resolve_after_daemon_sync :: proc(app: ^App_State) {
	// The rows have moved and the panes not yet: the split on screen is found by its session's id.
	shown := -1
	if app.active_agent < 0 {
		shown = split_active_index(app)
	} else if app.active_agent < app.agent_count {
		id := agent_id(&app.agents[app.active_agent])
		for si in 0 ..< MAX_SPLITS {
			sp := &app.splits[si]
			if !sp.active || len(id) == 0 do continue
			for pi in 0 ..< sp.pane_count do if split_pane_id(sp, pi) == id do shown = si
		}
	}
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		split_tree_ensure(sp)
		for pi := sp.pane_count - 1; pi >= 0; pi -= 1 {
			if split_is_draft(sp, pi) do continue
			pid := split_pane_id(sp, pi)
			found := -1
			if len(pid) > 0 {
				found = find_agent_idx_by_id(app, pid)
			} else if sp.panes[pi] >= 0 && sp.panes[pi] < app.agent_count {
				found = sp.panes[pi]
			}
			if found >= 0 {
				sp.panes[pi] = found
				split_set_pane_id(sp, pi, agent_id(&app.agents[found]))
			} else {
				split_drop_pane(sp, pi, si == shown ? &app.split_vis : nil)
			}
		}
		split_settle(app, si, si == shown)
	}
	split_undo_retry(app) // a chat ⌘Z brought back is listed once the daemon has it
}

// Session row `closed_idx` is gone from app.agents. `shown` is the split that was on screen before it went.
split_on_agent_closed :: proc(app: ^App_State, closed_idx: int, shown := -1) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		split_tree_ensure(sp)
		for pi := sp.pane_count - 1; pi >= 0; pi -= 1 {
			if split_is_draft(sp, pi) do continue
			p := sp.panes[pi]
			if p == closed_idx {
				split_drop_pane(sp, pi, si == shown ? &app.split_vis : nil)
			} else if p > closed_idx {
				sp.panes[pi] = p - 1
			}
		}
		split_settle(app, si, si == shown)
	}
}

// One pane is no split. Every way a pane leaves ends here, once its leaf is out of the tree: the pane left
// over fills the workspace when the split was on screen, where it was scrolled, with what was typed in it.
split_settle :: proc(app: ^App_State, si: int, shown: bool) {
	sp := &app.splits[si]
	if !sp.active || sp.pane_count >= 2 do return
	if split_is_draft(sp, 0) {
		split_draft_to_home(app, si, shown)
		return
	}
	rem := sp.pane_count == 1 ? sp.panes[0] : -1
	sp^ = Split_Tab{}
	if !shown || rem < 0 || rem >= app.agent_count || row_kind(&app.agents[rem]) != .Chat do return
	a := &app.agents[rem]
	if app.split_vis.pane_scrolls[0].content_h > 1.0 {
		a.saved_scroll_offset = app.split_vis.pane_scrolls[0].offset
		a.has_saved_scroll = true
		if app.split_vis.pane_auto_scroll[0] do a.saved_follow = true
	}
	if rem == app.active_agent do chat_follow_restore(app, a) // chat_follow.odin
}

// The last pane of split `si` is a ⌘D pane: it goes on as its project's new-session draft.
split_draft_to_home :: proc(app: ^App_State, si: int, shown: bool) {
	serial, group := app.splits[si].draft_serial[0], app.splits[si].draft_group[0]
	if shown do thread_draft_leave(app) // what is in the composer goes back to the pane it was typed in
	app.splits[si] = Split_Tab{}
	if app.split_home_draft == serial do app.split_home_draft = 0
	home_draft_from_pane(app, serial, group, shown) // home_drafts.odin
	if shown do start_new_chat_home(app, group)
}

// ── Undo ─────────────────────────────────────────────────────────────────────

// The split session `idx` is in, for its undo entry.
split_undo_note :: proc(app: ^App_State, idx: int) -> (was: Split_Tab) {
	if si, _ := find_split_for_agent(app, idx); si >= 0 {
		split_tree_ensure(&app.splits[si])
		was = app.splits[si]
	}
	return
}

// Puts a reopened session back in the split it was closed in, when the rest of that split is still
// together (or is the one session left of a pair). Otherwise it stays on its own.
split_undo_restore :: proc(app: ^App_State, was: ^Split_Tab, id: string) -> bool {
	if !was.active || was.pane_count < 2 || len(id) == 0 do return false
	if si, _ := find_split_for_agent(app, find_agent_idx_by_id(app, id)); si >= 0 do return false
	back := was^
	home := -2 // the split the others are in now; -1 = none
	for pi in 0 ..< back.pane_count {
		si := -1
		if split_is_draft(&back, pi) {
			si, _ = split_find_draft(app, back.draft_serial[pi])
			if si < 0 do return false
		} else {
			i := find_agent_idx_by_id(app, split_pane_id(&back, pi))
			if i < 0 do return false
			back.panes[pi] = i
			if split_pane_id(&back, pi) == id {
				back.focused = pi
				continue
			}
			si, _ = find_split_for_agent(app, i)
		}
		if home == -2 do home = si
		if si != home do return false
	}
	if home >= 0 {
		if app.splits[home].pane_count != back.pane_count - 1 do return false // someone joined since
	} else {
		if back.pane_count != 2 do return false
		for si in 0 ..< MAX_SPLITS do if !app.splits[si].active {
			home = si
			break
		}
		if home < 0 do return false
	}
	save_current_scroll_positions(app)
	app.splits[home] = back
	if split_active_index(app) == home do restore_split_scroll_positions(app, home)
	return true
}

// ⌘Z on a chat lists its row at once, but the daemon can send the list without it once more, which takes
// it out of the split again. The entries wait on the redo stack until the daemon lists them.
split_undo_retry :: proc(app: ^App_State) {
	for k in 0 ..< app.redo_closed_count {
		e := &app.redo_closed[k]
		if !e.split_wait do continue
		id := agent_id(&e.agent)
		if find_agent_idx_by_id(app, id) < 0 do continue
		e.split_wait = false
		_ = split_undo_restore(app, &e.split, id)
	}
}

split_on_agent_reordered :: proc(app: ^App_State, src_idx, ins_idx: int) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			p := sp.panes[pi]
			if p < 0 do continue
			if p == src_idx {
				p = ins_idx
			} else {
				if p > src_idx do p -= 1
				if p >= ins_idx do p += 1
			}
			sp.panes[pi] = p
		}
	}
}

// Takes pane `pi` out of split `si`. Its session goes on; only the pane leaves.
split_remove_pane :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	if pi < 0 || pi >= sp.pane_count do return
	shown := split_active_index(app) == si
	focus_removed := shown && sp.focused == pi
	save_current_scroll_positions(app)

	split_drop_pane(sp, pi, shown ? &app.split_vis : nil)
	if sp.pane_count >= 2 {
		if focus_removed do focus_split_pane(app, si, sp.focused)
		return
	}
	rem := sp.pane_count == 1 ? sp.panes[0] : -1
	split_settle(app, si, shown)
	if focus_removed && rem >= 0 && rem < app.agent_count do select_agent(app, rem)
}

// Puts session `idx` beside session `anchor` (or beside ⌘D pane `draft`), on any side: the one way a session
// joins a split. The pane there gives half its room; `whole` adds the new one along the split's outer edge
// instead. `idx` leaves the split it was in. Without `focus`, what is on screen and who is being typed to
// stay as they are. False, with nothing changed, when the split is full.
split_put :: proc(app: ^App_State, idx, anchor: int, side: Split_Drop_Side, whole := false, focus := true, draft: u32 = 0) -> bool {
	if side == .None || idx < 0 || idx >= app.agent_count do return false
	si, pi: int
	if draft != 0 {
		si, pi = split_find_draft(app, draft)
		if si < 0 do return false
	} else {
		if anchor < 0 || anchor >= app.agent_count || anchor == idx do return false
		si, pi = find_split_for_agent(app, anchor)
	}
	from, from_pi := find_split_for_agent(app, idx)
	if si >= 0 && from != si && app.splits[si].pane_count >= MAX_SPLIT_PANES do return false
	if si < 0 && split_free(app) < 0 && !(from >= 0 && app.splits[from].pane_count == 2) do return false

	moving := from >= 0 && from == si
	was_on := split_active_index(app) == si // asked now: the slot of a split that dissolves below can be reused
	was_on &&= si >= 0
	save_current_scroll_positions(app)
	if from >= 0 && !moving do split_remove_pane(app, from, from_pi)
	if si < 0 {
		si, pi = split_free(app), 0
		if si < 0 do return false
		app.splits[si] = Split_Tab{active = true, pane_count = 1}
		app.splits[si].panes[0] = anchor
		split_set_pane_id(&app.splits[si], 0, agent_id(&app.agents[anchor]))
	}
	sp := &app.splits[si]
	split_tree_ensure(sp)
	vis := was_on ? &app.split_vis : nil
	if moving {
		split_drop_pane(sp, from_pi, vis)
		if pi > from_pi do pi -= 1
	}
	ni := sp.pane_count
	if !split_tree_place(sp, pi, ni, side, whole) do return false
	sp.panes[ni] = idx
	sp.draft_serial[ni] = 0
	sp.pane_count += 1
	split_even_if_tight(sp, app.split_vis.sheet)
	split_set_pane_id(sp, ni, agent_id(&app.agents[idx]))
	if app.active_agent == idx do sp.focused = ni
	split_tree_canonicalize(sp, vis)

	if split_active_index(app) == si {
		app.split_vis.resizing_div = -1
		if was_on {
			_, at := find_split_for_agent(app, idx)
			app.split_vis.pane_scrolls[at] = {}
			split_pane_restore_scroll(app, si, at)
		} else {
			app.split_vis.pane_scrolls = {}
			restore_split_scroll_positions(app, si)
		}
		split_spawn_visible_terms(app, si)
		mark_agent_seen(app, idx)
	}
	if focus do select_agent(app, idx)
	return true
}

split_free :: proc(app: ^App_State) -> int {
	for si in 0 ..< MAX_SPLITS do if !app.splits[si].active do return si
	return -1
}

// Is the split on screen full? Says so, for a key or a drop that wanted one more pane.
split_full :: proc(app: ^App_State) -> bool {
	si := split_active_index(app)
	if si < 0 || app.splits[si].pane_count < MAX_SPLIT_PANES do return false
	split_full_notice(app)
	return true
}

split_full_notice :: proc(app: ^App_State) {
	g_keys.notice = tr(app.locale, .Split_Full)
	g_keys.notice_t = 3
}

// ── A person takes a pane out ────────────────────────────────────────────────

MAX_SPLIT_LEFT :: 8

// A pane that left a split while its session went on, for ⌘Z.
Split_Left :: struct {
	id:   Sbsel_Id,
	was:  Split_Tab, // the split before it left
	tick: u32,       // undo_tick_next; panes that left together share one
}

// Remove from split and Unsplit: the session stays in the sidebar. A ⌘D pane has none, so this is also how
// it closes (sbc_close_pane); its words become its project's draft. `with_last`: part of the same step as the pane before it.
split_pane_close :: proc(app: ^App_State, si, pi: int, with_last := false) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	if pi < 0 || pi >= sp.pane_count do return
	if split_is_draft(sp, pi) {
		serial, g := sp.draft_serial[pi], sp.draft_group[pi]
		if split_focused_draft(app) == serial do thread_draft_leave(app) // what is in the composer is this pane's
		home_draft_take_pane(app, serial, g) // home_drafts.odin
		split_remove_pane(app, si, pi)
		return
	}
	if ai := sp.panes[pi]; ai >= 0 && ai < app.agent_count {
		if app.split_left_n == MAX_SPLIT_LEFT {
			copy(app.split_left[:], app.split_left[1:])
			app.split_left_n -= 1
		}
		e := &app.split_left[app.split_left_n]
		e^ = Split_Left{was = split_undo_note(app, ai)}
		sbsel_id_set(&e.id, agent_id(&app.agents[ai]))
		joined := with_last && app.split_left_n > 0
		e.tick = joined ? app.split_left[app.split_left_n - 1].tick : undo_tick_next(app)
		app.split_left_n += 1
	}
	split_remove_pane(app, si, pi)
}

// ⌘Z / ⇧⌘T right after: the pane goes back where it was, or beside what is left of that split.
split_left_undo :: proc(app: ^App_State) -> bool {
	done := false
	tick: u32
	for app.split_left_n > 0 {
		e := app.split_left[app.split_left_n - 1]
		if done && e.tick != tick do break
		app.split_left_n -= 1
		tick = e.tick
		id := sbsel_id_str(&e.id)
		idx := find_agent_idx_by_id(app, id)
		if idx < 0 do continue
		if si, _ := find_split_for_agent(app, idx); si >= 0 do continue // in another split by now
		back := split_undo_restore(app, &e.was, id)
		for pi := 0; pi < e.was.pane_count && !back; pi += 1 {
			if other := find_agent_idx_by_id(app, split_pane_id(&e.was, pi)); other != idx do back = split_put(app, idx, other, .Right, focus = false)
		}
		if !back do continue
		select_agent(app, idx)
		done = true
	}
	return done
}

// Orders what ⌘Z can bring back: closed sessions, settled ones, discarded drafts and panes.
undo_tick_next :: proc(app: ^App_State) -> u32 {
	app.undo_tick += 1
	return app.undo_tick
}

// Helper: find Store_Thread for any sidebar agent index (returns nil for .Terminal panes!)
app_store_thread_for_agent :: proc(app: ^App_State, agent_idx: int) -> ^Store_Thread {
	if !app.client.has_state || agent_idx < 0 || agent_idx >= app.agent_count do return nil
	if row_kind(&app.agents[agent_idx]) != .Chat do return nil
	aid := agent_id(&app.agents[agent_idx])
	if len(aid) > 0 {
		if ti := store_find_thread(&app.client.state, aid); ti >= 0 {
			return &app.client.state.threads[ti]
		}
		return nil
	}
	if agent_idx < len(app.client.state.threads) {
		return &app.client.state.threads[agent_idx]
	}
	return nil
}

// ── Dia-Style Unified Split Pill in Sidebar (Screenshots #2 & #3!) ───────────

split_segment_rect :: proc(pill_r: Rect, pane_count, pi: int) -> Rect {
	cnt := max(1, pane_count)
	pad: f32 = 2.0
	inner_w := max(20.0, pill_r.w - pad * 2)
	seg_w := inner_w / f32(cnt)
	return Rect{pill_r.x + pad + f32(pi) * seg_w, pill_r.y + pad, seg_w, max(16.0, pill_r.h - pad * 2)}
}

split_segment_close_rect :: proc(seg_r: Rect) -> Rect {
	return Rect{seg_r.x + seg_r.w - 18.0, seg_r.y + (seg_r.h - 16.0) * 0.5, 16.0, 16.0}
}

split_segment_fill :: proc(dl: ^Draw_List, seg: Rect, focused, hov: bool, th: ^Theme) {
	if !focused && !hov do return
	col := th.hover_fill
	if !focused do col[3] *= 0.65
	draw_rect(dl, seg, col, seg.h * 0.5)
}

// The ✕ of one part of the pill. Returns its left edge.
split_segment_close_draw :: proc(dl: ^Draw_List, app: ^App_State, sp: ^Split_Tab, seg: Rect, pi: int, th: ^Theme, mx, my: f32) -> f32 {
	cr := split_segment_close_rect(seg)
	hov := rect_contains(cr, mx, my)
	if hov do draw_rect(dl, cr, th.active_fill, 8.0)
	draw_close_icon(dl, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, hov ? th.text : th.text_muted)
	draft := split_is_draft(sp, pi)
	tip_hov(hov, cr, tr(app.locale, draft ? .Tip_Close_Pane : .Ctx_Close_Session), "", pi)
	return cr.x
}

draw_sidebar_split_pill :: proc(
	dl: ^Draw_List,
	r: Rect,
	si: int,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
) -> bool {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return false
	sp := &app.splits[si]
	anim := false

	// Is this split currently active in the workspace?
	is_active_split := split_active_index(app) == si
	pill_hov := !blocked && !sb_drag_active(&app.sb_drag) && rect_contains(r, mx, my)

	// Outer unified Dia container pill
	rad := r.h * 0.5
	bg := is_active_split ? th.active_fill : (pill_hov ? th.hover_fill : Color{th.hover_fill[0], th.hover_fill[1], th.hover_fill[2], th.hover_fill[3] * 0.72})
	bdr := is_active_split ? th.border_strong : th.border
	if sbsel_split_marked(app, si) { // sidebar_select.odin: in the selection
		draw_rect(dl, r, sbsel_tint(th, is_active_split), rad)
		bg = {}
	}
	draw_rect(dl, r, bg, rad, bdr, 1.0)

	if rename_active() { // session_rename.odin: the name gets the whole row
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if split_is_draft(sp, pi) || ai < 0 || ai >= app.agent_count || !rename_is(&app.agents[ai]) do continue
			draw_pane_icon(dl, app, ai, r.x + 16, r.y + r.h * 0.5, 12.0, true, th)
			rename_draw(dl, app, r, r.x + 32, th)
			return false
		}
	}

	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if split_is_draft(sp, pi) {
			// New-session pane (⌘D): plus glyph + label, no session behind it yet.
			seg := split_segment_rect(r, sp.pane_count, pi)
			focused := is_active_split && pi == sp.focused
			split_segment_fill(dl, seg, focused, pill_hov && rect_contains(seg, mx, my), th)
			if pi > 0 do draw_rect(dl, Rect{seg.x, r.y + 8.0, 1.0, max(4.0, r.h - 16.0)}, th.border)
			draw_plus_icon(dl, seg.x + 12.0, seg.y + seg.h * 0.5, focused ? th.text : th.text_muted, 4.0)
			right := pill_hov ? split_segment_close_draw(dl, app, sp, seg, pi, th, mx, my) - 2.0 : seg.x + seg.w - 6.0
			tmax := max(0, right - (seg.x + 22.0))
			if tmax > 12.0 do draw_text_ellipsized(dl, tr(app.locale, .Split_New_Session), seg.x + 22.0, seg, tmax, sm.cap_pt, focused ? th.text : th.text_muted, .Regular)
			continue
		}
		if ai < 0 || ai >= app.agent_count do continue
		a := &app.agents[ai]
		seg := split_segment_rect(r, sp.pane_count, pi)
		seg_focused := is_active_split && (pi == sp.focused)
		seg_hov := pill_hov && rect_contains(seg, mx, my)

		split_segment_fill(dl, seg, seg_focused, seg_hov, th)

		// Subtle vertical divider between segments
		if pi > 0 {
			draw_rect(dl, Rect{seg.x, r.y + 8.0, 1.0, max(4.0, r.h - 16.0)}, th.border)
		}

		mid_y := seg.y + seg.h * 0.5
		icon_cx := seg.x + 12.0
		// Status indicator while busy; otherwise the icon for this pane's own kind.
		if seg_st := resolve_agent_status(a); seg_st != .Idle {
			anim |= draw_status_indicator(dl, seg_st, icon_cx, mid_y, th, app.elapsed_sec, seg_focused, 0.85)
		} else {
			draw_pane_icon(dl, app, ai, icon_cx, mid_y, 12.0, seg_focused, th) // pane_icons.odin: this pane's own kind
		}

		// When hovering the split pill, show compact 'x' button per segment (just like Dia screenshot #3!)
		if pill_hov {
			close_x := split_segment_close_draw(dl, app, sp, seg, pi, th, mx, my)
			// Only draw title if segment still has room beside icon + close button
			tx := seg.x + 22.0
			tmax := (close_x - 2.0) - tx
			if tmax > 18.0 {
				draw_text_ellipsized(dl, agent_title(a, app.locale), tx, seg, tmax, sm.cap_pt, seg_focused ? th.text : th.text_secondary, .Regular)
			}
		} else {
			tx := seg.x + 22.0
			tmax := max(0, (seg.x + seg.w - 6.0) - tx)
			if tmax > 12.0 {
				draw_text_ellipsized(dl, agent_title(a, app.locale), tx, seg, tmax, sm.cap_pt, seg_focused ? th.text : th.text_secondary, .Regular)
			}
		}
	}
	return anim
}

// ── Where a dragged session would go ─────────────────────────────────────────

draw_split_drop_zone_preview :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme) {
	vis := &app.split_vis
	alpha := clamp(vis.zone_alpha_sp.value, 0.0, 1.0)
	if alpha < 0.015 do return

	zr := Rect{vis.zone_x_sp.value, vis.zone_y_sp.value, max(40.0, vis.zone_w_sp.value), max(40.0, vis.zone_h_sp.value)}
	fill := surface_color(th, 2)
	fill[3] = (th.dark ? 0.62 : 0.72) * alpha
	draw_rect(dl, zr, fill, 12.0)

	dash_col := th.border_strong
	dash_col[3] = clamp(dash_col[3] * 1.4, 0.25, 0.65) * alpha
	draw_dashed_outline(dl, zr, dash_col, 7.0, 5.0, 1.25)

	icon, label := UI_Icon.Layout_Right, Str_Id.Split_Add_Right
	#partial switch vis.drop_last {
	case .Left:  icon, label = .Layout_Left, .Split_Add_Left
	case .Above: icon, label = .Layout_Top, .Split_Add_Above
	case .Below: icon, label = .Layout_Bottom, .Split_Add_Below
	}
	cx, cy := zr.x + zr.w * 0.5, zr.y + zr.h * 0.5
	col := th.text_secondary; col[3] *= alpha
	lbl := tr(app.locale, label)
	old := clip_push(dl, zr)
	defer dl.clip = old
	draw_ui_icon(dl, icon, cx, cy - 12.0, 20.0, col)
	draw_text_center(dl, lbl, Rect{zr.x + 8.0, cy + 4.0, zr.w - 16.0, 22.0}, 12.5, col, .Regular)
}

// ── Dia Miniature Floating Tab Preview Card (CleanShot 00:08 + Follow-Through!)

draw_mini_tab_preview_card :: proc(
	dl: ^Draw_List,
	agent_idx: int,
	mx, my: f32,
	pill_x, pill_y, pill_w, pill_h: f32,
	morph: f32,
	lift: f32,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	a := &app.agents[agent_idx]
	m := clamp(morph, 0.0, 1.0)

	// Smoothly morph geometry from sidebar pill -> crisp 196x124 mini preview window centered on cursor!
	card_w: f32 = 196.0
	card_h: f32 = 124.0
	card_x := mx - card_w * 0.5
	card_y := my - card_h * 0.32

	rx := pill_x + (card_x - pill_x) * m
	ry := pill_y + (card_y - pill_y) * m
	rw := pill_w + (card_w - pill_w) * m
	rh := pill_h + (card_h - pill_h) * m
	rad := (pill_h * 0.5) * (1.0 - m) + 12.0 * m
	r := Rect{rx, ry, rw, rh}

	// Follow-through inner displacement (Raphael Salaja's Dia Split Tabs principle!)
	lx := app.split_vis.lag.x * m
	ly := app.split_vis.lag.y * m

	// Deep tactile floating shadow + elevated translucent window card
	eff := max(lift, m)
	dc_glass := glass_enabled()
	dc_tok: Glass_Token
	if dc_glass {
		dc_tok = glass_surface_begin(dl, GLASS_ID_DRAG_CARD, r, rad, alpha = eff)
	} else {
		sh_a := (th.dark ? f32(0.50) : f32(0.18)) * eff
		draw_shadow(dl, r, rad, 16.0 + 10.0 * m, 6.0 + 6.0 * m, Color{0, 0, 0, sh_a})
		surf := surface_color(th, 3)
		bdr := th.border_strong
		bdr[3] = clamp(bdr[3] * (0.8 + 0.4 * m), 0.12, 0.55) * eff
		draw_rect(dl, r, surf, rad, bdr, 1.0)
	}
	defer if dc_glass do glass_surface_end(dl, dc_tok)

	old := clip_push(dl, r)
	defer dl.clip = old

	anim := false
	if m < 0.35 {
		// Still mostly sidebar pill
		anim |= draw_sidebar_agent_row(dl, r, a, agent_idx == app.active_agent, false, 0.0, app, th, sm, mx, my)
		return anim
	}

	// Crossfade into miniature macOS-style tab preview card!
	ca := clamp((m - 0.25) / 0.75, 0.0, 1.0)
	dt := app_store_thread_for_agent(app, agent_idx)

	// Mini header bar (with follow-through lag!)
	hdr_h: f32 = 28.0
	hx := r.x + lx * 0.45
	hy := r.y + ly * 0.45
	// Subtle macOS traffic dots on top-left like Raphael Salaja's Dia window preview!
	dot_y := hy + 14.0
	draw_rect(dl, Rect{hx + 10.0, dot_y - 2.5, 5.0, 5.0}, Color{0.96, 0.38, 0.36, 0.85 * ca}, 2.5)
	draw_rect(dl, Rect{hx + 18.0, dot_y - 2.5, 5.0, 5.0}, Color{0.97, 0.74, 0.24, 0.85 * ca}, 2.5)
	draw_rect(dl, Rect{hx + 26.0, dot_y - 2.5, 5.0, 5.0}, Color{0.28, 0.80, 0.40, 0.85 * ca}, 2.5)

	// Mini tab chip inside header
	draw_pane_icon(dl, app, agent_idx, hx + 43.0, dot_y, 11.0, false, th) // pane_icons.odin
	tcol := th.text; tcol[3] *= ca
	draw_text_ellipsized(dl, agent_title(a, app.locale), hx + 52.0, Rect{hx + 52.0, hy + 4.0, max(20.0, r.w - 62.0), 20.0}, max(20.0, r.w - 62.0), 10.5, tcol, .Regular)

	div_c := th.border; div_c[3] *= ca
	draw_rect(dl, Rect{r.x, hy + hdr_h, r.w, 1.0}, div_c)

	// Miniature preview body (lags slightly more than header -> authentic overlapping action!)
	bx := r.x + 12.0 + lx
	by := hy + hdr_h + 10.0 + ly
	bw := max(40.0, r.w - 24.0)

	if row_kind(a) == .Terminal {
		ts := app_term_for_agent(app, agent_idx)
		mcol := th.text_secondary; mcol[3] *= ca
		shown := 0
		if ts != nil {
			sc := term_active_screen(ts)
			for row_i in 0 ..< sc.rows {
				if shown >= 5 do break
				base := row_i * sc.cols
				end_c := sc.cols
				for end_c > 0 && (sc.cells[base + end_c - 1].ch == ' ' || sc.cells[base + end_c - 1].ch == 0) {
					end_c -= 1
				}
				if end_c == 0 do continue
				line_buf: [64]u8
				line_len := 0
				for ci in 0 ..< min(end_c, 42) {
					ch := sc.cells[base + ci].ch
					if ch >= 0x20 && ch <= 0x7E && line_len < len(line_buf) {
						line_buf[line_len] = u8(ch)
						line_len += 1
					} else if ch > 0x7E && line_len < len(line_buf) {
						line_buf[line_len] = ' '
						line_len += 1
					}
				}
				if line_len > 0 {
					draw_text_ellipsized(dl, string(line_buf[:line_len]), bx, Rect{bx, by + f32(shown) * 14.0, bw, 14.0}, bw, 8.5, mcol, .Mono)
					shown += 1
				}
			}
		}
		if shown == 0 {
			draw_text_ellipsized(dl, "$ _", bx, Rect{bx, by, bw, 14.0}, bw, 9.0, mcol, .Mono)
		}
		return anim
	}

	// Tiny user bubble on top right
	u_w := bw * 0.56
	u_bg := surface_color(th, 2); u_bg[3] *= ca
	draw_rect(dl, Rect{bx + bw - u_w, by, u_w, 16.0}, u_bg, 8.0, div_c, 1.0)
	if dt != nil && len(dt.messages) > 0 {
		mcol := th.text_secondary; mcol[3] *= ca
		draw_text_ellipsized(dl, dt.messages[0].text, bx + bw - u_w + 6.0, Rect{bx + bw - u_w + 6.0, by, u_w - 12.0, 16.0}, u_w - 12.0, 8.5, mcol, .Regular)
	}
	by += 24.0

	// Tiny assistant reply skeleton / preview snippet
	if row_working(a) {
		draw_working_mark(dl, bx + 8.0, by + 6.0, app.elapsed_sec, tcol, 1.0, true)
		anim = true
		mcol := th.text_muted; mcol[3] *= ca
		draw_text_ellipsized(dl, agent_activity(app, agent_idx).label, bx + 20.0, Rect{bx + 20.0, by - 2.0, bw - 22.0, 16.0}, bw - 22.0, 9.0, mcol, .Regular)
	} else {
		line_c := Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], 0.32 * ca}
		draw_rect(dl, Rect{bx, by, bw * 0.92, 4.5}, line_c, 2.25)
		draw_rect(dl, Rect{bx, by + 10.0, bw * 0.78, 4.5}, line_c, 2.25)
		draw_rect(dl, Rect{bx, by + 20.0, bw * 0.58, 4.5}, line_c, 2.25)
	}

	// Tiny bottom composer pill
	comp_bg := surface_color(th, 2); comp_bg[3] *= 0.85 * ca
	draw_rect(dl, Rect{bx, r.y + r.h - 22.0 + ly * 0.5, bw, 14.0}, comp_bg, 7.0, div_c, 1.0)
	return anim
}

// Split menu (toolbar.odin): the two panes trade places; focus stays with its session.
split_swap_panes :: proc(app: ^App_State, si: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	if sp.pane_count != 2 do return
	sp.panes[0], sp.panes[1] = sp.panes[1], sp.panes[0]
	sp.pane_ids[0], sp.pane_ids[1] = sp.pane_ids[1], sp.pane_ids[0]
	sp.pane_id_len[0], sp.pane_id_len[1] = sp.pane_id_len[1], sp.pane_id_len[0]
	sp.draft_group[0], sp.draft_group[1] = sp.draft_group[1], sp.draft_group[0]
	sp.draft_serial[0], sp.draft_serial[1] = sp.draft_serial[1], sp.draft_serial[0]
	if split_active_index(app) == si {
		vis := &app.split_vis
		vis.pane_scrolls[0], vis.pane_scrolls[1] = vis.pane_scrolls[1], vis.pane_scrolls[0]
		vis.pane_auto_scroll[0], vis.pane_auto_scroll[1] = vis.pane_auto_scroll[1], vis.pane_auto_scroll[0]
	}
	sp.focused = 1 - clamp(sp.focused, 0, 1)
}

// Split menu: every pane but the focused one leaves; the focused session fills the sheet.
split_unsplit_keep_focused :: proc(app: ^App_State, si: int) {
	first := true
	for si >= 0 && si < MAX_SPLITS && app.splits[si].active && app.splits[si].pane_count >= 2 {
		sp := &app.splits[si]
		pi := sp.pane_count - 1
		if pi == sp.focused do pi -= 1
		split_pane_close(app, si, pi, with_last = !first)
		first = false
	}
}
