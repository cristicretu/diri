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

// A split tab is a small binary tree; a run of nodes in one direction is one line of panes
// (split_layout.odin, which also sizes and changes it). Row puts `a` left of `b`; Column puts `a` above `b`.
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
	fold:  bool, // dragged down to its title (split_layout.odin)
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
	lead:         u64,                  // The pane whose row gives the split its place in the sidebar (split_key); 0 = the first listed
}

Split_Visual_State :: struct {
	morph_sp:        Spring,          // 0.0 = sidebar row -> 1.0 = the pane in hand, over the workspace
	lag:             [2]f32,          // Follow-through: the card's content trails the pointer by this (sidebar_drag_settle.odin)
	lag_moved:       [2]f32,          // pointer movement since the last frame
	pane_scrolls:    [MAX_SPLIT_PANES]Scroll_Area,
	pane_auto_scroll:[MAX_SPLIT_PANES]bool,
	sheet:           Rect, // the workspace the panes were last laid out in
	pane_rects:      [MAX_SPLIT_PANES]Rect,
	pane_vp_rects:   [MAX_SPLIT_PANES]Rect,
	pane_comp_rects: [MAX_SPLIT_PANES]Rect,
	pane_rest_pad:   [MAX_SPLIT_PANES]f32,  // what the cards and the notice over that composer take (split_rest.odin)
	pane_rest_h:     [MAX_SPLIT_PANES]f32,  // composer height of a chat pane without the focus, 0 = as the focused one (composer_rest.odin)
	pane_body_w:     [MAX_SPLIT_PANES]f32,  // the width what is in the pane is laid out for (split_motion.odin)
	pane_on:         [MAX_SPLIT_PANES]bool, // has a place on screen
	draft_name:      [MAX_SPLIT_PANES]Rect, // what a new-session pane is held by in its title, as last drawn
	pane_folded:     [MAX_SPLIT_PANES]bool, // only its title has room
	corner_r:        Rect, // the right end of the toolbar row (toolbar.odin)
	pane_seam_r:     [MAX_SPLIT_PANES]Rect, // Where the divider can be grabbed (seams.odin)
	resizing_div:    int,                   // -1 when idle, else a divider being dragged
	using motion:    Split_Motion,          // split_motion.odin
	hold:            Split_Hold,            // split_hold.odin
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

// Pane `new_pane` after (or before) pane `target` along `dir`. The others in that line each give some room.
split_tree_insert :: proc(sp: ^Split_Tab, target, new_pane: int, dir: Split_Dir, before: bool = false) -> bool {
	if dir == .Leaf do return false
	side: Split_Drop_Side = dir == .Row ? (before ? .Left : .Right) : (before ? .Above : .Below)
	return split_tree_place(sp, target, new_pane, side, false)
}

// Adds leaf `new_pane` beside the whole tree.
split_tree_wrap_root :: proc(sp: ^Split_Tab, new_pane: int, dir: Split_Dir, before: bool) -> bool {
	if dir == .Leaf do return false
	return split_tree_place(sp, -1, new_pane, dir == .Row ? (before ? .Left : .Right) : (before ? .Above : .Below), true)
}

// Adds leaf `new_pane` on `side` of pane `target`, or of the whole split.
split_tree_place :: proc(sp: ^Split_Tab, target, new_pane: int, side: Split_Drop_Side, whole: bool) -> bool {
	if side == .None || sp.node_count <= 0 || sp.node_count + 2 > MAX_SPLIT_NODES do return false
	t := sx_from(sp)
	if n, _, _ := sx_find(&t, target); !whole && n < 0 do return false
	t = sx_beside(&t, whole ? -1 : target, new_pane, side)
	sx_to(&t, sp)
	return true
}

// Removes pane `pane`'s leaf (the others in its line share its room) and renumbers later panes.
split_tree_remove_pane :: proc(sp: ^Split_Tab, pane: int) {
	t := sx_from(sp)
	if n, _, _ := sx_find(&t, pane); n < 0 do return
	t = sx_without(&t, pane)
	sx_to(&t, sp)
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
		t := clamp(nd.ratio, 0.001, 0.999)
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
		nd.fold = false
		if nd.dir == .Leaf do continue
		sa := f32(split_tree_span(sp, int(nd.a), nd.dir))
		sb := f32(split_tree_span(sp, int(nd.b), nd.dir))
		nd.ratio = sa / (sa + sb)
	}
}

SPLIT_PANE_MIN_W :: f32(210)
SPLIT_PANE_MIN_H :: f32(150)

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

// Puts divider `div_idx` at the pointer (x for side-by-side, y for stacked panes).
split_resize_divider :: proc(sp: ^Split_Tab, sheet: Rect, div_idx: int, mouse_x: f32, mouse_y: f32 = -1) {
	if !sp.active || sheet.w < 100.0 do return
	g := Sx_Grab{start = sx_from(sp), n = 1}
	g.lay = sx_solve(&g.start, sheet.w, sheet.h)
	if div_idx < 0 || div_idx >= g.lay.n do return
	g.on[div_idx] = true
	g.x, g.y = g.lay.seams[div_idx].pos, g.lay.seams[div_idx].pos
	t := sx_drag(&g, mouse_x - sheet.x, mouse_y - sheet.y, fine = true)
	sx_to(&t, sp)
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
	if sp.pane_count == 1 && app.split_vis.hold.on && app.split_vis.hold.solo && app.split_vis.hold.si == si do return // split_hold.odin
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
		if focus_removed do focus_split_pane(app, si, split_last_used(sp, &app.split_vis)) // split_motion.odin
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
		app.splits[si].lead = split_key(&app.splits[si], 0)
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
