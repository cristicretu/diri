package diri

import "core:math"

// ── A session in hand ────────────────────────────────────────────────────────
// Take a pane by its title, or a session by its row, and the split steps back: the others make room as it
// passes over them, and letting go leaves things as they are shown. The same hold goes both ways between the
// workspace and the sidebar: over the list it is a row and the rows make room; among a split's rows it joins
// that split, in the list or on screen. Escape puts everything back; ⌘Z undoes it after.
//
// The sidebar's drag (sidebar_drag.odin) keeps the press, the threshold, the lifted row and its landing.
// This says where the session would go (split_layout.odin, sx_target) and puts it there. Until then the split
// itself is untouched.

Split_Hold :: struct {
	on:       bool,
	staged:   bool, // the split on screen is showing what would happen
	solo:     bool, // it was one session: a split of one was made so it can make room
	key:      u64,  // split_key_id of the session in hand
	held:     int,  // its number in the trees: its pane, or SX_HELD
	si:       int,  // the split on screen, -1 = none
	from:     int,  // the split it came from, -1 = none
	keys:     [MAX_SPLIT_PANES]u64, // the panes of `si` when it was picked up
	n:        int,
	aim:      Sx_Aim,
	hit:      Sx_Hit,
	in_list:  bool,
	out:      bool, // in the list: a row of its own
	join:     int,  // in the list: joins this split, -1 = none
	join_at:  int,  // below this many of its rows
	join_tree: Sx_Tree,
	fx, gy:   f32,  // where it was taken, across and down
	from_pane: bool, // taken by its title
	w, h:     f32,  // its size as a card before it is made small
	x, y:     f32,
	at:       f64,
	later:    f64,  // crossing fast: looked at again then
	quads:    []Quad, // what it drew this frame (frame memory)
	quads_r:  Rect,
}

split_hold_live :: proc(app: ^App_State) -> bool {return app.split_vis.hold.staged}

// In hand over the workspace: a small copy of itself, not a row.
split_hold_is_card :: proc(app: ^App_State) -> bool {
	return app.split_vis.hold.on && !app.split_vis.hold.in_list
}

HOLD_DRAFT :: -2 // a new session is in hand, not one of the sessions

// What is in hand: a session, HOLD_DRAFT, or -1 when it is gone.
@(private = "file")
hold_src :: proc(app: ^App_State) -> int {
	i := app.sb_drag.src_idx
	if d := &app.sb_drag; d.kind == .Draft {
		if u64(d.serial) != app.split_vis.hold.key do return -1
		if d.home {
			at := home_draft_find(app, d.src_group)
			return at >= 0 && !app.home_drafts.d[at].pending ? HOLD_DRAFT : -1
		}
		si, _ := split_find_draft(app, d.serial)
		return si >= 0 ? HOLD_DRAFT : -1
	}
	if app.sb_drag.kind != .Agent || i < 0 || i >= app.agent_count do return -1
	return split_key_id(agent_id(&app.agents[i])) == app.split_vis.hold.key ? i : -1
}

@(private = "file")
hold_begin :: proc(app: ^App_State) -> bool {
	h := &app.split_vis.hold
	i := app.sb_drag.src_idx
	key := u64(app.sb_drag.serial)
	if app.sb_drag.kind != .Draft {
		if app.sb_drag.kind != .Agent || i < 0 || i >= app.agent_count || len(agent_id(&app.agents[i])) == 0 do return false
		key = split_key_id(agent_id(&app.agents[i]))
	} else if key == 0 do return false
	was := h^
	h^ = {on = true, key = key, si = split_active_index(app), from = -1, join = -1, held = SX_HELD, in_list = true}
	if was.from_pane do h.fx, h.gy, h.from_pane = was.fx, was.gy, true
	if app.sb_drag.kind == .Draft do h.from, _ = split_find_draft(app, app.sb_drag.serial)
	else do h.from, _ = find_split_for_agent(app, i)
	h.w, h.h = 560, 420
	h.hit.gone = -1
	if h.si >= 0 do hold_aim(app)
	app.split_vis.big = 0
	return true
}

@(private = "file")
hold_aim :: proc(app: ^App_State) {
	vis := &app.split_vis
	h := &vis.hold
	sp := &app.splits[h.si]
	h.n = sp.pane_count
	for pi in 0 ..< h.n do h.keys[pi] = split_key(sp, pi)
	pi := split_pane_of_key(sp, h.key)
	h.held = pi >= 0 ? pi : SX_HELD
	t := sx_from(sp)
	h.aim = sx_aim(&t, h.held, pi >= 0, vis.sheet.w, vis.sheet.h, split_age(sp, vis))
	h.hit = {home = true, tree = h.aim.orig, gone = -1}
	if pi >= 0 {
		r := h.aim.r0.r[pi]
		h.w, h.h = max(300, r.w), max(220, r.h)
	}
}

// The split on screen shows what would happen. A session on its own becomes a split of one for that.
@(private = "file")
hold_stage :: proc(app: ^App_State) -> bool {
	vis := &app.split_vis
	h := &vis.hold
	if h.staged do return true
	if h.si < 0 {
		a := app.active_agent
		home := a < 0 ? home_draft_shown(app) : -1 // the new-session page makes room too
		if home >= 0 {
			if app.sb_drag.kind == .Draft && app.sb_drag.home && home_draft_find(app, app.sb_drag.src_group) == home do return false
		} else if a < 0 || a >= app.agent_count || split_key_id(agent_id(&app.agents[a])) == h.key || len(agent_id(&app.agents[a])) == 0 do return false
		si := split_free(app)
		if si < 0 do return false
		save_current_scroll_positions(app)
		sp := &app.splits[si]
		sp^ = Split_Tab{active = true, pane_count = 1, node_count = 1}
		sp.panes[0] = a
		sp.nodes[0] = {ratio = 1}
		if home >= 0 {
			app.split_draft_seq += 1
			sp.panes[0], sp.draft_serial[0], sp.draft_group[0] = -1, app.split_draft_seq, app.home_drafts.d[home].group
			home_draft_to_pane(app, home, app.split_draft_seq) // home_drafts.odin
			app.split_home_draft = app.split_draft_seq
			thread_draft_bind(app)
		} else do split_set_pane_id(sp, 0, agent_id(&app.agents[a]))
		sp.lead = split_key(sp, 0)
		vis.pane_scrolls = {}
		restore_split_scroll_positions(app, si)
		h.si, h.solo = si, true
		on := h.on
		h.on = false
		vis.shown = nil
		split_compute_pane_layout(sp, vis, vis.sheet, 44, 100) // it starts as the whole sheet
		h.on = on
		hold_aim(app)
	}
	h.staged = true
	return true
}

// Nothing in hand any more: the split on screen is what it is.
split_hold_end :: proc(app: ^App_State) {
	h := &app.split_vis.hold
	h^ = {}
	h.join, h.si, h.from, h.hit.gone = -1, -1, -1, -1
}

// A split of one goes back to being the session alone once it has come to rest.
split_solo_tick :: proc(app: ^App_State) {
	if app.split_vis.hold.on do return
	si := split_active_index(app)
	for k in 0 ..< MAX_SPLITS {
		if !app.splits[k].active || app.splits[k].pane_count != 1 do continue
		if k == si && split_motion_busy(&app.split_vis) && split_pane_of_key(&app.splits[k], 0) < 0 && !split_calm() do continue
		split_settle(app, k, k == si)
	}
}

// The split changed under the hand (an agent closed a session, the list came anew).
@(private = "file")
hold_stale :: proc(app: ^App_State) -> bool {
	h := &app.split_vis.hold
	if !h.on do return false
	if hold_src(app) == -1 do return true
	if h.si < 0 do return false
	if split_active_index(app) != h.si || !app.splits[h.si].active || app.splits[h.si].pane_count != h.n do return true
	for pi in 0 ..< h.n do if split_key(&app.splits[h.si], pi) != h.keys[pi] do return true
	return false
}

// The pointer moved, or a wait is over (`sure`).
split_hold_move :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32, sure := false) {
	vis := &app.split_vis
	h := &vis.hold
	d := &app.sb_drag
	if hold_stale(app) do split_hold_end(app)
	if !h.on && !hold_begin(app) do return
	now := app.elapsed_sec
	speed := math.hypot(x - h.x, y - h.y) / f32(max(0.001, now - h.at)) / 1000
	first := h.at == 0
	h.x, h.y, h.at = x, y, now
	h.later = 0
	was_list := h.in_list
	h.in_list = !sb_drag_out(d)
	if h.in_list {
		hold_over_list(app, sg, y)
		return
	}
	if h.out || h.join >= 0 {
		h.out, h.join = false, -1
		sbg_mark_dirty(app, true)
	}
	if !hold_stage(app) do return
	s := vis.sheet
	c := split_calm() ? f32(1) : SPLIT_STEP_BACK
	armed := h.aim.armed
	hit := split_hold_off(s, x, y) ? Sx_Hit{home = true, tree = h.aim.orig, gone = -1} : sx_target(&h.aim, (x - s.x - s.w * (1 - c) * 0.5) / c, (y - s.y - s.h * (1 - c) * 0.5) / c)
	if !was_list && !first && hit.key == h.hit.key && hit.home == h.hit.home do return
	// Crossing a pane fast is not a wish for it.
	if !sure && !was_list && !first && speed > 1.3 {
		h.aim.armed = armed
		h.later = now + 0.05
		diri_os_request_render_after(52)
		return
	}
	h.hit = hit
	sbg_mark_dirty(app, true)
}

// Off the window: it goes back where it was.
@(private = "file")
split_hold_off :: proc(s: Rect, x, y: f32) -> bool {
	return y < s.y - 12 || y > s.y + s.h + 12 || x < s.x - 40 || x > s.x + s.w + 40
}

// Each frame: the wait of a fast crossing is over.
split_hold_tick :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	h := &app.split_vis.hold
	if !h.on do return
	if hold_stale(app) {
		staged := h.staged
		split_hold_end(app)
		if staged && sb_drag_active(&app.sb_drag) do split_drag_end(app)
		return
	}
	if h.later > 0 && app.elapsed_sec >= h.later do split_hold_move(app, sg, h.x, h.y, true)
}

// Over the list: among another split's rows it joins it, among its own it changes its place there, anywhere
// else it is on its own.
@(private = "file")
hold_over_list :: proc(app: ^App_State, sg: ^Sidebar_Geom, y: f32) {
	vis := &app.split_vis
	h := &vis.hold
	src := hold_src(app)
	if src == -1 do return
	step := app.sb_drag.block_h + 2
	// Where the rows would be without the one in hand, so its own gap never moves them under the pointer.
	own := max(f32)
	for ri in 0 ..< sg.row_count do if split_row_held(app, &app.sb_drag, sg.rows[ri]) do own = sg.rows[ri].r.y
	join, join_at, home := -1, 0, false
	mine_top := max(f32) // where the rows of its own split start
	if !app.sbsel.drag_multi && (src < 0 || !sbg_settled_now(app, src)) do for &g in sg.sbg.splits[:sg.sbg.split_n] {
		n := g.n
		top := g.r.y
		for ri in g.ri ..< g.ri + g.n do if split_row_held(app, &app.sb_drag, sg.rows[ri]) do n -= 1
		if n == g.n && own < top do top -= step
		if g.si == h.from && split_row_count(app, g.si) > 0 {
			mine_top = top
			continue
		}
		if n < 1 || n >= MAX_SPLIT_PANES || y < top + 8 || y >= top + f32(n) * step + 4 do continue
		join, join_at = g.si, clamp(int(math.round((y - top) / step)), 0, n)
	}
	if h.from >= 0 && join < 0 {
		sp := &app.splits[h.from]
		pi := split_pane_of_key(sp, h.key)
		if mine_top == max(f32) && sp.pane_count == 2 && pi >= 0 { // out of a pair: the other one's row is where it can come back to
			for row in sg.rows[:sg.row_count] do if row.kind == .Agent && row.agent_idx >= 0 && row.agent_idx == sp.panes[1 - pi] {
				mine_top = own < row.r.y ? row.r.y - step : row.r.y
				break
			}
		}
		if pi >= 0 && y >= mine_top - 12 && y < mine_top + f32(sp.pane_count) * step {
			t := sx_from(sp)
			panes: [SX_PANES]int
			n := sx_panes(&t, &panes)
			k := clamp(int(math.floor((app.sb_drag.cur_y + app.sb_drag.block_h * 0.5 - mine_top) / step)), 0, n - 1)
			home = app.sbsel.drag_multi || panes[k] == pi
			if !home do join, join_at = h.from, k
		}
	}
	out := !home && join < 0
	if h.from < 0 && out do out = false // it was on its own already: only its place changes
	changed := join != h.join || join_at != h.join_at || out != h.out
	h.join, h.join_at, h.out = join, join_at, out
	if join >= 0 && (changed || h.join_tree.count == 0) {
		t := sx_from(&app.splits[join])
		if join == h.from do h.join_tree = sx_shift(&t, split_pane_of_key(&app.splits[join], h.key), join_at)
		else do h.join_tree = sx_join(&t, SX_HELD, join_at, max(1, vis.sheet.w), max(1, vis.sheet.h))
	}
	// On screen: without it, or with it where it would join.
	before := h.hit.key
	mine := h.held != SX_HELD
	if h.si >= 0 && (mine || join == h.si) {
		if hold_stage(app) {
			if join == h.si do h.hit = {tree = h.join_tree, key = 1 << 49 | u64(join_at), gone = -1}
			else if home || !mine do h.hit = {home = true, tree = h.aim.orig, gone = -1}
			else do h.hit = {tree = h.aim.rest, key = 1 << 50, gone = -1}
		}
	} else if h.staged {
		h.hit = {home = true, tree = h.aim.orig, gone = -1}
		if h.si >= 0 && !h.solo do h.staged = false
	}
	if changed || before != h.hit.key do sbg_mark_dirty(app, true)
}

// Does the list's own reordering follow the row in hand? Not while it is in a split's rows.
split_hold_reorders :: proc(app: ^App_State) -> bool {
	h := &app.split_vis.hold
	return !h.on || h.out || (h.from < 0 && h.join < 0)
}

// ── What the sidebar lists ───────────────────────────────────────────────────

// The split whose rows session `idx` is among, as things would be if it were let go now; -1 = a row of its own.
split_row_of :: proc(app: ^App_State, idx: int) -> int {
	si, pi := find_split_for_agent(app, idx)
	h := &app.split_vis.hold
	if h.on {
		if idx == hold_src(app) {
			si = h.from
			if h.in_list {
				if h.join >= 0 do si = h.join
				else if h.out do si = -1
			} else if h.staged && !h.hit.home do si = h.si
		} else if si >= 0 && si == h.si && h.staged && h.hit.gone == pi do si = -1
	}
	if si >= 0 && split_row_count(app, si) < 2 do return -1
	return si
}

split_row_count :: proc(app: ^App_State, si: int) -> int {
	out: [SX_PANES]int
	return split_rows(app, si, &out)
}

// The rows of split `si` in order: sessions, or -1 - pane for a new-session pane.
split_rows :: proc(app: ^App_State, si: int, out: ^[SX_PANES]int) -> (n: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return 0
	sp := &app.splits[si]
	h := &app.split_vis.hold
	src := h.on ? hold_src(app) : -1
	put :: proc(sp: ^Split_Tab, pi, src: int, out: ^[SX_PANES]int, n: ^int) {
		if n^ >= SX_PANES do return
		out[n^] = pi == SX_HELD ? (src == HOLD_DRAFT ? -1 - SX_HELD : src) : split_is_draft(sp, pi) ? -1 - pi : sp.panes[pi]
		n^ += 1
	}
	tree: ^Sx_Tree
	if h.on && h.in_list && h.join == si do tree = &h.join_tree
	else if h.staged && si == h.si do tree = &h.hit.tree
	if tree != nil {
		panes: [SX_PANES]int
		k := sx_panes(tree, &panes)
		for p in panes[:k] do put(sp, p, src, out, &n)
		return
	}
	gone := h.on && si == h.from && ((h.in_list && (h.out || h.join >= 0)) || (!h.in_list && h.staged && !h.hit.home))
	for pi in 0 ..< sp.pane_count do if !gone || split_key(sp, pi) != h.key do put(sp, pi, src, out, &n)
	return
}

// The small map of split `si` as it is shown.
split_shown_tree :: proc(app: ^App_State, si: int) -> Sx_Tree {
	h := &app.split_vis.hold
	if h.on && h.in_list && h.join == si do return h.join_tree
	if h.staged && si == h.si do return h.hit.tree
	t := sx_from(&app.splits[si])
	if h.on && si == h.from && split_row_count(app, si) < app.splits[si].pane_count {
		if pi := split_pane_of_key(&app.splits[si], h.key); pi >= 0 do t = sx_without(&t, pi)
	}
	return t
}

// ── Letting go ───────────────────────────────────────────────────────────────

// What is let go: a session, or a new one's pane.
@(private = "file")
Hold_What :: struct {
	idx:    int, // -1 = a new session
	serial: u32,
	group:  int,
	home:   bool, // it was its project's draft, in no pane
}

@(private = "file")
hold_what :: proc(app: ^App_State) -> Hold_What {
	d := &app.sb_drag
	if d.kind == .Draft do return {-1, d.serial, d.src_group, d.home}
	return {idx = d.src_idx, group = -1}
}

@(private = "file")
hold_find :: proc(app: ^App_State, w: Hold_What) -> (si, pi: int) {
	if w.idx < 0 do return split_find_draft(app, w.serial)
	return find_split_for_agent(app, w.idx)
}

// Puts the panes of `sp` where `t` has them; SX_HELD is `w`, new here. Panes not in `t` leave: a session goes
// on by itself, a new session's words go on as its project's draft.
@(private = "file")
hold_apply :: proc(app: ^App_State, sp: ^Split_Tab, t: ^Sx_Tree, w: Hold_What, vis: ^Split_Visual_State) {
	{
		in_t: [SX_PANES]int
		k := sx_panes(t, &in_t)
		for pi in 0 ..< sp.pane_count do if split_is_draft(sp, pi) {
			stays := false
			for p in in_t[:k] do stays ||= p == pi
			if stays do continue
			serial := sp.draft_serial[pi]
			shown := app.active_agent < 0 && app.split_home_draft == serial
			if shown do thread_draft_leave(app)
			home_draft_take_pane(app, serial, sp.draft_group[pi], true) // home_drafts.odin
			if shown do app.split_home_draft = 0
		}
	}
	old := sp^
	scr: [MAX_SPLIT_PANES]Scroll_Area
	auto_: [MAX_SPLIT_PANES]bool
	if vis != nil do scr, auto_ = vis.pane_scrolls, vis.pane_auto_scroll
	foc := split_key(&old, old.focused)
	panes: [SX_PANES]int
	n := min(sx_panes(t, &panes), MAX_SPLIT_PANES)
	sp.pane_count = 0
	to: [SX_PANES]int
	for k in 0 ..< n {
		p := panes[k]
		to[p] = k
		sp.draft_serial[k], sp.draft_group[k] = 0, -1
		if p == SX_HELD {
			sp.panes[k], sp.pane_id_len[k] = w.idx, 0
			if w.idx < 0 do sp.draft_serial[k], sp.draft_group[k] = w.serial, w.group
			else do split_set_pane_id(sp, k, agent_id(&app.agents[w.idx]))
			if vis != nil do vis.pane_scrolls[k], vis.pane_auto_scroll[k] = {}, false
		} else {
			sp.panes[k], sp.pane_ids[k], sp.pane_id_len[k], sp.weights[k] = old.panes[p], old.pane_ids[p], old.pane_id_len[p], old.weights[p]
			sp.draft_group[k], sp.draft_serial[k] = old.draft_group[p], old.draft_serial[p]
			if vis != nil do vis.pane_scrolls[k], vis.pane_auto_scroll[k] = scr[p], auto_[p]
		}
		if sp.weights[k] <= 0 do sp.weights[k] = 1 / f32(n)
	}
	sp.pane_count = n
	u := t^
	for &nd in u.nodes[:u.count] do if nd.dir == .Leaf && nd.pane >= 0 do nd.pane = i8(to[nd.pane])
	sx_to(&u, sp)
	sp.focused = max(0, split_pane_of_key(sp, foc))
}

// `w` goes into split `si` as `t` has it (its number there is SX_HELD, or its own pane's when it only moves
// within it), out of the one it was in.
@(private = "file")
hold_join :: proc(app: ^App_State, si: int, w: Hold_What, t: ^Sx_Tree, focus: bool) {
	shown := split_active_index(app) == si
	from, pi := hold_find(app, w)
	focus := focus
	save_current_scroll_positions(app)
	if w.home {
		i := home_draft_find(app, w.group)
		if i < 0 do return
		focus ||= home_draft_selected(app, i) // it was the page on screen
		home_draft_to_pane(app, i, w.serial)
	}
	if from >= 0 && from != si {
		was_shown := split_active_index(app) == from
		split_drop_pane(&app.splits[from], pi, was_shown ? &app.split_vis : nil)
		if !was_shown || app.splits[from].pane_count == 0 do split_settle(app, from, was_shown)
	}
	hold_apply(app, &app.splits[si], t, w, shown ? &app.split_vis : nil)
	_, at := hold_find(app, w)
	if shown && w.idx >= 0 {
		if at >= 0 do split_pane_restore_scroll(app, si, at)
		split_spawn_visible_terms(app, si)
		mark_agent_seen(app, w.idx)
	}
	if !focus do return
	if w.idx >= 0 do select_agent(app, w.idx)
	else if at >= 0 do focus_split_pane(app, si, at)
}

// The pane in hand takes its card's place on the way to its own.
@(private = "file")
hold_land :: proc(app: ^App_State) {
	if f := split_frame_of(&app.split_vis, app.split_vis.hold.key); f != nil && split_hold_is_card(app) {
		r := split_card_rect(app)
		s := max(0.05, f.sp[4].value)
		f.sp[0].value, f.sp[1].value = r.x, r.y
		f.sp[2].value, f.sp[3].value = r.w / s, r.h / s
		f.lands, f.moving = true, true
	}
}

// Released over the workspace. False when there is no place there: it goes back to its row.
split_drag_drop :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	vis := &app.split_vis
	split_hold_move(app, sg, x, y, true)
	h := &vis.hold
	if !h.staged {
		split_hold_end(app)
		return false
	}
	what, si, hit, key := hold_what(app), h.si, h.hit, h.key
	mine := h.held != SX_HELD
	if hit.home {
		if !mine {
			if si >= 0 && app.splits[si].pane_count >= MAX_SPLIT_PANES do split_full_notice(app)
			split_hold_end(app)
			return false
		}
		hold_land(app)
		split_hold_end(app)
		split_drag_end(app)
		return true
	}
	split_past_push(app, si, h.from)
	hold_land(app)
	solo := h.solo
	if what.home do split_past_draft(app, what.serial)
	if solo do split_past_solo(app, si)
	if mine {
		hold_apply(app, &app.splits[si], &hit.tree, what, vis)
		split_hold_end(app)
		if pi := split_pane_of_key(&app.splits[si], key); pi >= 0 do focus_split_pane(app, si, pi)
	} else {
		split_hold_end(app)
		hold_join(app, si, what, &hit.tree, true)
	}
	if what.idx >= 0 do hold_bring_rest(app, what.idx)
	split_drag_end(app)
	sbg_mark_dirty(app, true)
	return true
}

// Several rows were in hand: the others go beside the one that was placed.
@(private = "file")
hold_bring_rest :: proc(app: ^App_State, src: int) {
	st := &app.sbsel
	if !st.drag_multi do return
	st.drag_multi = false
	first := agent_id(&app.agents[src])
	prev := src
	side := Split_Drop_Side.Right
	if si, pi := find_split_for_agent(app, src); si >= 0 {
		t := sx_from(&app.splits[si])
		if _, par, _ := sx_find(&t, pi); par >= 0 && t.nodes[par].dir == .Column do side = .Below
	}
	left_out := false
	for k in 0 ..< st.drag_n {
		idx := find_agent_idx_by_id(app, sbsel_id_str(&st.drag[k]))
		if idx < 0 || idx == src || app.agents[idx].archived do continue
		a, _ := find_split_for_agent(app, idx)
		b, _ := find_split_for_agent(app, src)
		if a >= 0 && a == b do continue
		if split_put(app, idx, prev, side, focus = false) do prev = idx
		else do left_out = true
	}
	if left_out do split_full_notice(app)
	sbsel_clear(app)
	if i := find_agent_idx_by_id(app, first); i >= 0 do select_agent(app, i)
}

// Released in the list. True when it joined or left a split there; its new order is the list's own matter.
split_hold_drop_list :: proc(app: ^App_State, sg: ^Sidebar_Geom, y: f32) -> bool {
	vis := &app.split_vis
	h := &vis.hold
	if !h.on do return false
	if hold_stale(app) {
		split_hold_end(app)
		return false
	}
	hold_over_list(app, sg, y)
	what, key := hold_what(app), h.key
	join, from, tree, out, solo := h.join, h.from, h.join_tree, h.out, h.solo
	split_hold_end(app)
	if join >= 0 {
		app.sbg.order.n = 0
		shown := split_active_index(app)
		split_past_push(app, join, from)
		if what.home do split_past_draft(app, what.serial)
		lost := from >= 0 && from == shown && from != join // the pane leaves the split on screen, which stays there
		if lost do hold_leave_focus(app, from, key)
		hold_join(app, join, what, &tree, false)
		_ = solo
		sbg_mark_dirty(app, true)
		return true
	}
	if !out || from < 0 do return false
	split_past_push(app, from)
	hold_leave_focus(app, from, key)
	if si, pi := hold_find(app, what); si >= 0 {
		shown := split_active_index(app) == si
		save_current_scroll_positions(app)
		if what.idx < 0 { // it goes on as its project's draft, with its words
			if split_focused_draft(app) == what.serial do thread_draft_leave(app)
			home_draft_take_pane(app, what.serial, what.group, true)
			app.sb_drag.home = true
		}
		split_drop_pane(&app.splits[si], pi, shown ? &vis^ : nil)
		if !shown || app.splits[si].pane_count == 0 do split_settle(app, si, shown) // on screen: once it has come to rest
	}
	sbg_mark_dirty(app, true)
	return true
}

// Pane `key` is about to leave split `si`: the pane used before it takes the focus.
@(private = "file")
hold_leave_focus :: proc(app: ^App_State, si: int, key: u64) {
	if split_active_index(app) != si do return
	sp := &app.splits[si]
	if split_key(sp, sp.focused) != key do return
	for k in app.split_vis.recent {
		if pi := split_pane_of_key(sp, k); pi >= 0 && k != key {
			focus_split_pane(app, si, pi)
			return
		}
	}
	for pi in 0 ..< sp.pane_count do if split_key(sp, pi) != key {
		focus_split_pane(app, si, pi)
		return
	}
}

// The drag is over, nothing left to animate.
split_drag_end :: proc(app: ^App_State) {
	app.sb_drag = {}
	app.split_vis.morph_sp = spring_init(0.0)
	if app.split_vis.hold.on do split_hold_end(app)
}

// Let go where there is no place for it, or Escape: the card springs back into its sidebar row.
split_drag_settle :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	split_hold_end(app)
	app.sbg.order.n = 0
	sbg_mark_dirty(app, true)
	app.sb_drag.phase = Sidebar_Drag_Lifted{}
	sb_settle_begin(app, sg, &app.sb_drag) // sidebar_drag_settle.odin
	app.split_vis.morph_sp.target = 0
}

// Escape puts back what is in hand.
split_drag_key :: proc(app: ^App_State, sg: ^Sidebar_Geom, ev: Event) -> bool {
	if ev.key != .Escape do return false
	if app.split_vis.grab.n > 0 {
		if si := split_active_index(app); si >= 0 do split_grab_end(app, &app.splits[si], true)
		return true
	}
	if !sb_drag_active(&app.sb_drag) || app.sb_drag.kind == .Group do return false
	split_hold_cancel(app, sg)
	return true
}

split_hold_cancel :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	h := &app.split_vis.hold
	if h.on && h.from_pane && h.held != SX_HELD {
		hold_land(app)
		split_drag_end(app)
		app.sbg.order.n = 0
		sbg_mark_dirty(app, true)
		return
	}
	split_drag_settle(app, sg)
}

// A title was pressed: past the threshold it is the pane in hand.
split_title_press :: proc(app: ^App_State, sg: ^Sidebar_Geom, si, pi: int, x, y: f32) {
	sp := &app.splits[si]
	draft := split_is_draft(sp, pi)
	i := sp.panes[pi]
	if !draft && (i < 0 || i >= app.agent_count) do return
	grp := draft ? sp.draft_group[pi] : app.agents[i].group
	pr := app.split_vis.pane_rects[pi]
	sb_settle_hand_over(app)
	split_hold_end(app)
	row := Rect{sg.bounds.x + 12, y - 15, max(80, sg.bounds.w - 24), size_metrics(app.size_tier).row_h}
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent {
		row.x, row.w, row.h = sg.rows[ri].r.x, max(row.w, sg.rows[ri].r.w), sg.rows[ri].r.h
		break
	}
	app.sb_drag = {
		phase = Sidebar_Drag_Press{}, kind = .Agent, src_idx = i, orig_idx = i, src_group = grp, orig_group = grp,
		start_x = x, start_y = y, grab_dx = 24, grab_dy = row.h * 0.5, base_x = row.x, cur_x = row.x, cur_y = row.y, block_w = row.w, block_h = row.h,
		lift_sp = spring_init(0), from_title = true,
	}
	if draft do app.sb_drag.kind, app.sb_drag.src_idx, app.sb_drag.orig_idx, app.sb_drag.serial = .Draft, -1, -1, sp.draft_serial[pi]
	app.sbsel.drag_multi = false
	h := &app.split_vis.hold
	h.fx, h.gy, h.from_pane = (x - pr.x) / max(1, pr.w), y - pr.y, true
}

// ── A new session, by its row ────────────────────────────────────────────────

// The row of a new session was pressed: let go it opens, moved it is in hand.
split_draft_row_press :: proc(app: ^App_State, row: Sidebar_Hit_Row, x, y: f32) {
	serial, g, home := u32(0), -1, row.kind == .Draft
	if home {
		i := row.agent_idx
		if i < 0 || i >= MAX_HOME_DRAFTS || !app.home_drafts.d[i].used do return
		if app.home_drafts.d[i].pending {
			home_draft_select(app, i)
			return
		}
		app.split_draft_seq += 1
		serial, g = app.split_draft_seq, app.home_drafts.d[i].group
	} else {
		sp := &app.splits[row.split_idx]
		pi := -1 - row.agent_idx
		if !split_is_draft(sp, pi) do return
		serial, g = sp.draft_serial[pi], sp.draft_group[pi]
	}
	sb_settle_hand_over(app)
	split_hold_end(app)
	app.sbsel.drag_multi = false
	r := row.r
	app.sb_drag = {
		phase = Sidebar_Drag_Press{}, kind = .Draft, src_idx = -1, orig_idx = -1, src_group = g, orig_group = g, serial = serial, home = home,
		start_x = x, start_y = y, grab_dx = x - r.x, grab_dy = y - r.y, base_x = r.x, cur_x = r.x, cur_y = r.y, block_w = r.w, block_h = r.h,
		lift_sp = spring_init(0),
	}
}

split_draft_row_click :: proc(app: ^App_State) {
	d := app.sb_drag
	if d.home do home_draft_select(app, home_draft_find(app, d.src_group))
	else if si, pi := split_find_draft(app, d.serial); si >= 0 do focus_split_pane(app, si, pi)
}

// Is `row` what `d` holds?
split_row_held :: proc(app: ^App_State, d: ^Sidebar_Drag_State, row: Sidebar_Hit_Row) -> bool {
	#partial switch row.kind {
	case .Agent:
		return d.kind == .Agent && row.agent_idx == d.src_idx
	case .Draft:
		return d.kind == .Draft && d.home && row.agent_idx == home_draft_find(app, d.src_group)
	case .Split:
		if d.kind != .Draft do return false
		if pi := -1 - row.agent_idx; pi != SX_HELD do return split_is_draft(&app.splits[row.split_idx], pi) && app.splits[row.split_idx].draft_serial[pi] == d.serial
		return d == &app.sb_drag
	}
	return false
}

// Its row is in hand, or on its way back: its place in the list is empty.
split_row_lifted :: proc(app: ^App_State, row: Sidebar_Hit_Row) -> bool {
	if sb_drag_settling(&app.sb_settle) && split_row_held(app, &app.sb_settle, row) do return true
	if !sb_drag_floating(&app.sb_drag) || !split_row_held(app, &app.sb_drag, row) do return false
	return !(row.kind == .Split && split_hold_is_card(app)) // over the workspace the row says where it would be
}

// Project `grp` has no draft of its own, but room is kept for one: a new session's pane held in the list becomes
// it, and the page a session is brought to is listed still (`si`, a split of one).
split_hold_draft_room :: proc(app: ^App_State, grp: int) -> (room: bool, si: int) {
	h := &app.split_vis.hold
	if d := &app.sb_drag; h.on && h.in_list && h.out && d.kind == .Draft && d.src_group == grp do return true, -1
	for &sp, k in app.splits do if sp.active && sp.pane_count == 1 && split_is_draft(&sp, 0) && sp.draft_group[0] == grp && split_row_count(app, k) < 2 do return true, k
	return false, -1
}

// Project `grp`'s draft is in hand and listed with the split it would join.
split_hold_draft_placed :: proc(app: ^App_State, grp: int) -> bool {
	h := &app.split_vis.hold
	d := &app.sb_drag
	if !h.on || d.kind != .Draft || !d.home || d.src_group != grp do return false
	return h.in_list ? h.join >= 0 : h.staged && !h.hit.home
}

split_draw_draft_row :: proc(dl: ^Draw_List, app: ^App_State, d: ^Sidebar_Drag_State, r: Rect, lift: f32, th: ^Theme, sm: Size_Metrics) {
	if lift > 0.01 {
		if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = skin_row_radius(th, r.h * 0.5), alpha = lift, shadow_tier = 1) {
			draw_shadow(dl, r, r.h * 0.5, 14 * lift, 5 * lift, Color{0, 0, 0, (th.dark ? f32(0.42) : 0.14) * lift})
			surf, line := surface_color(th, 3), th.border_strong
			surf[3] *= lift
			line[3] *= lift
			draw_rect(dl, r, surf, r.h * 0.5, line, 1)
		}
	}
	ink := lift > 0.01 ? th^ : blades_panel_theme(th) // skin_blades.odin: lifted, it is on a card
	th := &ink
	draw_plus_icon(dl, r.x + 16, r.y + r.h * 0.5, th.text_muted, 4.5)
	draw_text_ellipsized(dl, split_draft_row_label(app, d), r.x + 32, r, max(0, r.w - 44), sm.body_pt - 0.5, th.text_secondary, .Regular)
}

@(private = "file")
split_draft_row_label :: proc(app: ^App_State, d: ^Sidebar_Drag_State) -> string {
	if i := d.home ? home_draft_find(app, d.src_group) : -1; i >= 0 do return home_draft_label(app, i)
	return tr(app.locale, .Split_New_Session)
}

// ── The whole split, by its map in the sidebar ───────────────────────────────

split_drag_arm :: proc(app: ^App_State, g: Sbg_Split, x, y: f32) {
	si := g.si
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	lead := split_lead(app, si)
	if lead < 0 do return
	grp := app.agents[lead].group
	sb_settle_hand_over(app)
	app.sb_drag = {
		phase = Sidebar_Drag_Press{}, kind = .Split, src_idx = lead, orig_idx = lead, src_group = grp, orig_group = grp,
		start_x = x, start_y = y, grab_dx = x - g.r.x, grab_dy = y - g.r.y, base_x = g.r.x, cur_x = g.r.x, cur_y = g.r.y,
		block_w = g.r.w, block_h = g.r.h, lift_sp = spring_init(0), split_idx = si,
	}
}

// The session whose row gives the split its place in the list.
split_lead :: proc(app: ^App_State, si: int) -> int {
	sp := &app.splits[si]
	if pi := split_pane_of_key(sp, sp.lead); pi >= 0 && sp.panes[pi] >= 0 do return sp.panes[pi]
	return split_first_agent(app, si)
}

// A press on the map without a drag opens the split where it was left.
split_drag_click :: proc(app: ^App_State) -> bool {
	if !sb_drag_is_split(&app.sb_drag) do return false
	si := app.sb_drag.split_idx
	if si >= 0 && si < MAX_SPLITS && app.splits[si].active do focus_split_pane(app, si, split_last_used(&app.splits[si], &app.split_vis))
	return true
}

// The whole split, lifted: its rows as they are.
split_drag_draw_ghost :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, d: ^Sidebar_Drag_State, th: ^Theme, sm: Size_Metrics) -> (anim: bool) {
	lift := clamp(d.lift_sp.value, 0, 1)
	r := Rect{d.cur_x, d.cur_y, d.block_w, d.block_h}
	if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = skin_group_radius(th, 16), alpha = 1.0, shadow_tier = 2) {
		draw_shadow(dl, r, 16, 14 * lift, 5 * lift, Color{0, 0, 0, (th.dark ? f32(0.42) : 0.14) * lift})
		surf := surface_color(th, 3)
		surf[3] = 1
		draw_rect(dl, r, surf, 16)
	}
	for &g in sg.sbg.splits[:sg.sbg.split_n] do if g.si == d.split_idx {
		for ri in g.ri ..< g.ri + g.n {
			row := sg.rows[ri]
			row.r.x += r.x - g.r.x
			row.r.y += r.y - g.r.y
			if row.kind == .Split do anim |= sbg_draw_draft_pane_row(dl, row, sg.sbg.meta[ri], app, th, sm)
			else do anim |= sbg_draw_row(dl, row.r, row.agent_idx, sg.sbg.meta[ri], {}, row.agent_idx == app.active_agent, false, 0, app, th, sm, -1e6, -1e6)
		}
		m := g.map_r
		split_draw_map(dl, app, g.si, {r.x + m.x - g.r.x + 4, r.y + m.y - g.r.y + 4, m.w - 8, m.h - 8}, th, -1e6, -1e6)
	}
	return
}

split_drag_floating :: proc(d: ^Sidebar_Drag_State) -> bool {return sb_drag_is_split(d) && sb_drag_floating(d)}

// ── The card under the pointer ───────────────────────────────────────────────

// The scale the pane in hand is drawn at once it has been taken.
split_card_scale :: proc(h: ^Split_Hold) -> f32 {return min(0.62, 330 / max(1, h.w), 270 / max(1, h.h))}

split_card_rect :: proc(app: ^App_State) -> Rect {
	vis := &app.split_vis
	h := &vis.hold
	d := &app.sb_drag
	w, hh, s := h.w, h.h, split_card_scale(h)
	if f := split_frame_of(vis, h.key); f != nil do w, hh, s = f.sp[2].value, f.sp[3].value, f.sp[4].value
	card := Rect{0, 0, w * s, hh * s}
	if h.from_pane {
		card.x, card.y = h.x - h.fx * card.w, h.y - min(h.gy, hh * 0.5) * s
	} else {
		card.x, card.y = h.x - card.w * clamp(d.grab_dx / max(1, d.block_w), 0.1, 0.9), h.y - 16 * s
	}
	m := clamp(vis.morph_sp.value, 0, 1)
	if m >= 1 do return card
	return {d.cur_x + (card.x - d.cur_x) * m, d.cur_y + (card.y - d.cur_y) * m, d.block_w + (card.w - d.block_w) * m, d.block_h + (card.h - d.block_h) * m}
}

// Once a frame while something is in hand: its own size springs, its place is the pointer's.
split_hold_step :: proc(app: ^App_State, hdr_h, comp_h: f32) {
	vis := &app.split_vis
	h := &vis.hold
	if !h.on do return
	f := split_frame_of(vis, h.key)
	if f == nil {
		if h.in_list do return
		f = split_frame_of(vis, h.key, true)
		f.sp[2], f.sp[3], f.sp[4] = spring_init(h.w), spring_init(h.h), spring_init(split_card_scale(h))
		f.body_w, f.next_w = h.w, h.w
	}
	f.sp[2].target, f.sp[3].target, f.sp[4].target = h.w, h.h, split_card_scale(h)
	if split_calm() do for k in 2 ..< 5 do f.sp[k].value = f.sp[k].target
	for k in 0 ..< 2 do f.sp[k].target, f.sp[k].vel = f.sp[k].value, 0
	if sp := vis.shown; sp != nil && h.held != SX_HELD && h.held < sp.pane_count {
		// Its own pane is drawn at its size at the top left of the sheet, then carried as the card.
		split_pane_place(vis, h.held, {vis.sheet.x, vis.sheet.y, f.sp[2].value, f.sp[3].value}, f.body_w, hdr_h, split_pane_comp_h(sp, vis, h.held, comp_h))
		vis.pane_folded[h.held] = false
	}
}

split_hold_keep :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, q0: i32, r: Rect, more := false) {
	h := &vis.hold
	was := more ? h.quads : nil
	n := int(dl.count - q0)
	h.quads = make([]Quad, len(was) + n, context.temp_allocator)
	copy(h.quads, was)
	copy(h.quads[len(was):], dl.quads[q0:dl.count])
	h.quads_r = r
	gone := make([]i32, n, context.temp_allocator)
	for &g in gone do g = -1
	ca_marks_moved(dl, q0, gone, {}, {}, 1)
	dl.count = q0
}

// The session in hand, over everything. Also while it goes back to its row.
split_draw_card :: proc(dl: ^Draw_List, app: ^App_State, d: ^Sidebar_Drag_State, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> (anim: bool) {
	vis := &app.split_vis
	h := &vis.hold
	i := d.src_idx
	if d.kind != .Draft && (i < 0 || i >= app.agent_count) do return
	m := clamp(vis.morph_sp.value, 0, 1)
	r := Rect{d.cur_x, d.cur_y, d.block_w, d.block_h}
	if h.on && d == &app.sb_drag {
		r = split_card_rect(app)
	} else { // going back
		cw, ch := f32(330), f32(248)
		r = {d.cur_x - (cw - d.block_w) * 0.3 * m, d.cur_y, d.block_w + (cw - d.block_w) * m, d.block_h + (ch - d.block_h) * m}
	}
	sk := theme_skin(th)
	rad := sk.id != .Default ? skin_pane_radius(th, d.block_h * 0.5 * (1 - m) + 12 * m) : (d.block_h * 0.5 * (1 - m) + 12 * m)
	lift := max(clamp(d.lift_sp.value, 0, 1), m)
	if m < 0.35 {
		if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = rad, alpha = 1.0, shadow_tier = 2) {
			draw_shadow(dl, r, rad, 14 + 12 * m, 5 + 5 * m, Color{0, 0, 0, (th.dark ? f32(0.42) : 0.14) * lift})
			surf := surface_color(th, 3)
			surf[3] = 1
			draw_rect(dl, r, surf, rad, th.border_strong, 1)
		}
		old := clip_push(dl, r)
		defer dl.clip = old
		if d.kind == .Draft {
			split_draw_draft_row(dl, app, d, {r.x, r.y, r.w, min(r.h, d.block_h)}, 0, th, sm)
			return
		}
		return draw_sidebar_agent_row(dl, {r.x, r.y, r.w, min(r.h, d.block_h)}, &app.agents[i], i == app.active_agent, false, 0, app, th, sm, -1e6, -1e6)
	}
	a := clamp((m - 0.35) / 0.4, 0, 1)
	if sk.chrome_material != .Classic_Bevel {
		draw_shadow(dl, r, rad, 34, 14, Color{0, 0, 0, (th.dark ? f32(0.5) : 0.2) * lift})
	}
	surf := surface_color(th, 1)
	surf[3] = 1
	draw_rect(dl, r, surf, rad)
	if h.on && len(h.quads) > 0 && h.quads_r.w > 0 {
		s := r.w / h.quads_r.w
		box := Rect{r.x + 1, r.y + 1, r.w - 2, r.h - 2}
		for q in h.quads[1:] { // the first is its own sheet
			q := q
			if !split_quad_place(&q, h.quads_r, r, s, box) do continue
			q.a *= a
			q.border_a *= a
			draw_push(dl, q)
		}
	} else if d.kind == .Draft { // laid out at full size, made small
		w, ht := h.on ? h.w : f32(560), h.on ? h.h : f32(420)
		hdr := toolbar_row_height(toolbar_row_center_y())
		full := Rect{r.x, r.y, w, ht}
		was, q0 := dl.clip, dl.count
		dl.clip = {}
		cy := toolbar_row_center_y() - vis.sheet.y
		draw_plus_icon(dl, full.x + 21, full.y + cy, th.text_muted, 4.5)
		draw_text_ellipsized(dl, split_draft_row_label(app, d), full.x + 36, {full.x, full.y + cy - 12, w, 24}, w - 50, 13, th.text, .Medium)
		unsent := ""
		if k := d.home ? home_draft_find(app, d.src_group) : -1; k < 0 do unsent = thread_draft_preview(app, td_key_pane(d.serial))
		else if app.home_drafts.d[k].text_len > 0 do unsent = home_draft_label(app, k)
		split_draw_draft_body(dl, app, full, d.src_group, unsent, hdr, th)
		dl.clip = was
		split_quads_scale(dl, q0, full, r, r.w / max(1, w), {r.x + 1, r.y + 1, r.w - 2, r.h - 2})
		for &q in dl.quads[q0:dl.count] {
			q.a *= a
			q.border_a *= a
		}
	} else {
		w, ht := h.on ? h.w : f32(560), h.on ? h.h : f32(420)
		hdr := toolbar_row_height(toolbar_row_center_y())
		fr := Canvas_Frame{vp = {0, 0, w, ht}, area = {r.x + 1, r.y + 1, r.w - 2, r.h - 2}, hdr_h = hdr, hdr_cy = toolbar_row_center_y() - vis.sheet.y, bc_x = 14, tog_x = -1}
		_ = canvas_draw_mini(dl, app, th, sm, i, r, a, fr, ta_in = 1) // canvas.odin: any session, small
	}
	if sk.chrome_material == .Classic_Bevel {
		// Classic Win95 crisp 2px raised frame around the dragged pane card
		draw_rect(dl, Rect{r.x, r.y, r.w, 1}, sk.bevel_hi)
		draw_rect(dl, Rect{r.x, r.y, 1, r.h}, sk.bevel_hi)
		draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, sk.bevel_lo)
		draw_rect(dl, Rect{r.x + r.w - 1, r.y, 1, r.h}, sk.bevel_lo)
		draw_rect(dl, Rect{r.x + 1, r.y + r.h - 2, max(0, r.w - 2), 1}, sk.bevel_lo_inner)
		draw_rect(dl, Rect{r.x + r.w - 2, r.y + 1, 1, max(0, r.h - 2)}, sk.bevel_lo_inner)
	} else {
		draw_rect(dl, r, {}, rad, th.border_strong, 1)
	}
	return
}

// ── Undo ─────────────────────────────────────────────────────────────────────

MAX_SPLIT_PAST :: 12

// The splits as they were before a pane was moved, joined, taken out or resized.
Split_Past :: struct {
	si:   [2]int, // -1 = unused
	was:  [2]Split_Tab,
	open: Sbsel_Id, // the session that had the focus
	drafts: [2]u32, // new-session panes the move made out of drafts; the first was the page on screen, if `home`
	home: bool,
	tick: u32,
}

split_past_push :: proc(app: ^App_State, a: int, b := -1) {
	if a < 0 do return
	if app.split_past_n == MAX_SPLIT_PAST {
		copy(app.split_past[:], app.split_past[1:])
		app.split_past_n -= 1
	}
	e := &app.split_past[app.split_past_n]
	e^ = {si = {a, b == a ? -1 : b}, tick = undo_tick_next(app)}
	for s, k in e.si do if s >= 0 {
		split_tree_ensure(&app.splits[s])
		e.was[k] = app.splits[s]
	}
	if app.active_agent >= 0 && app.active_agent < app.agent_count do sbsel_id_set(&e.open, agent_id(&app.agents[app.active_agent]))
	app.split_past_n += 1
}

split_past_pop :: proc(app: ^App_State) {
	if app.split_past_n > 0 do app.split_past_n -= 1
}

// The split was made for this move: before it there was none.
@(private = "file")
split_past_solo :: proc(app: ^App_State, si: int) {
	if app.split_past_n == 0 do return
	e := &app.split_past[app.split_past_n - 1]
	sp := &app.splits[si]
	if split_is_draft(sp, 0) do e.drafts[0], e.home = sp.draft_serial[0], true
	for s, k in e.si do if s == si do e.was[k] = {}
}

// The move made a draft into pane `serial`.
@(private = "file")
split_past_draft :: proc(app: ^App_State, serial: u32) {
	if app.split_past_n > 0 do app.split_past[app.split_past_n - 1].drafts[1] = serial
}

// ⌘Z: the last move is taken back, if the sessions are still there and nobody else has them by now.
split_past_undo :: proc(app: ^App_State) -> bool {
	for app.split_past_n > 0 {
		e := app.split_past[app.split_past_n - 1]
		app.split_past_n -= 1
		ok := true
		for s, k in e.si {
			if s < 0 || !e.was[k].active do continue
			w := &e.was[k]
			for pi in 0 ..< w.pane_count {
				at := -1
				if split_is_draft(w, pi) {
					at, _ = split_find_draft(app, w.draft_serial[pi])
					if at < 0 && !home_draft_went(app, w.draft_serial[pi]) do ok = false // a session took it
				} else {
					i := find_agent_idx_by_id(app, split_pane_id(w, pi))
					if i < 0 do ok = false
					else {
						w.panes[pi] = i
						at, _ = find_split_for_agent(app, i)
					}
				}
				if at >= 0 && at != e.si[0] && at != e.si[1] do ok = false
			}
		}
		for s in e.si do if ok && s >= 0 && app.splits[s].active { // a new-session pane since then would be lost
			for pi in 0 ..< app.splits[s].pane_count do if split_is_draft(&app.splits[s], pi) {
				serial := app.splits[s].draft_serial[pi]
				kept := serial == e.drafts[0] || serial == e.drafts[1]
				for &w in e.was do for q in 0 ..< w.pane_count do kept ||= w.draft_serial[q] == app.splits[s].draft_serial[pi]
				ok &&= kept
			}
		}
		if !ok do continue
		save_current_scroll_positions(app)
		was_on := split_active_index(app)
		open := find_agent_idx_by_id(app, sbsel_id_str(&e.open))
		lone := false // what was on screen is none of the sessions any more
		for serial in e.drafts do if at, pi := split_find_draft(app, serial); at >= 0 { // drafts again
			if app.active_agent < 0 && app.split_home_draft == serial {
				thread_draft_leave(app)
				lone = true
			}
			home_draft_take_pane(app, serial, app.splits[at].draft_group[pi], true)
			if lone && app.split_home_draft == serial do app.split_home_draft = 0
		}
		back: u32
		for &w in e.was do for pi in 0 ..< w.pane_count do if split_is_draft(&w, pi) {
			i := home_draft_of_pane(app, w.draft_serial[pi])
			if i < 0 { // its words joined another draft and stay there; the pane comes back empty
				if at, _ := split_find_draft(app, w.draft_serial[pi]); at < 0 && pi == w.focused && hd_on_home(app) && app.new_chat_group == w.draft_group[pi] {
					thread_draft_leave(app)
					home_draft_leave(app)
					back = w.draft_serial[pi]
				}
				continue
			}
			if home_draft_selected(app, i) do back = w.draft_serial[pi]
			home_draft_to_pane(app, i, w.draft_serial[pi])
		}
		for s, k in e.si do if s >= 0 do app.splits[s] = e.was[k]
		if i := e.home ? home_draft_of_pane(app, e.drafts[0]) : -1; i >= 0 {
			start_new_chat_home(app, app.home_drafts.d[i].group)
			sbg_mark_dirty(app, true)
			return true
		}
		if at, pi := split_find_draft(app, back); at >= 0 {
			app.split_home_draft = back
			app.splits[at].focused = pi
			thread_draft_bind(app)
		} else if lone && open >= 0 do select_agent(app, open)
		if open < 0 do open = app.active_agent
		if app.active_agent >= 0 && open >= 0 {
			_ = app_set_active(app, open)
			if now := split_active_index(app); now >= 0 {
				app.split_vis.pane_scrolls = {}
				restore_split_scroll_positions(app, now)
			} else if was_on >= 0 && row_kind(&app.agents[open]) == .Chat do chat_follow_restore(app, &app.agents[open])
			select_agent(app, open)
		} else if app.active_agent < 0 && app.split_home_draft != 0 { // a new-session pane has the focus
			if at, pi := split_find_draft(app, app.split_home_draft); at >= 0 do app.splits[at].focused = pi
			else {
				app.split_home_draft = 0
				if open >= 0 do select_agent(app, open)
			}
		}
		sbg_mark_dirty(app, true)
		return true
	}
	return false
}

split_past_tick :: proc(app: ^App_State) -> u32 {
	return app.split_past_n > 0 ? app.split_past[app.split_past_n - 1].tick : 0
}

// ── Keys and menu ────────────────────────────────────────────────────────────

// ⇧⌥⌘ arrows: the focused pane trades places with the one there, or goes along that edge.
split_move_toward :: proc(app: ^App_State, dx, dy: int) -> bool {
	si := split_active_index(app)
	if si < 0 || app.splits[si].pane_count < 2 do return false
	sp, vis := &app.splits[si], &app.split_vis
	t := sx_from(sp)
	age := split_age(sp, vis)
	lay := sx_solve(&t, max(1, vis.sheet.w), max(1, vis.sheet.h), age)
	key := split_key(sp, sp.focused)
	to := sx_toward(&lay, sp.focused, dx, dy, &age)
	n: Sx_Tree
	if to >= 0 {
		n = sx_trade(&t, sp.focused, to)
	} else {
		rest := sx_without(&t, sp.focused)
		n = sx_beside(&rest, -1, sp.focused, dx < 0 ? .Left : dx > 0 ? .Right : dy < 0 ? .Above : .Below)
		if sx_shape(&n) == sx_shape(&t) do return true
	}
	split_past_push(app, si)
	vis.big = 0
	hold_apply(app, sp, &n, {idx = -1}, vis)
	if pi := split_pane_of_key(sp, key); pi >= 0 do sp.focused = pi
	sbg_mark_dirty(app, true)
	return true
}
