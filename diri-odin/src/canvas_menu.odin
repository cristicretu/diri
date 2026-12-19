package diri

import "base:runtime"
import "core:strings"

// ── Canvas: selecting tiles and acting on them ───────────────────────────────
// A right-click (or ctrl-click, or a two-finger tap) on a tile opens the sidebar row's own menu for
// that session: the same items, the same procedures, the same questions before closing. Tiles are
// selected into the sidebar's selection (sidebar_select.odin), so a menu on one of several selected
// tiles is the sidebar's bulk menu, and ⌘W, ⌫ and Esc mean there what they mean in the sidebar.
//
//   ⇧-click a tile         add it to the selection, or take it out
//   ⇧-drag on open water   select every tile the rectangle touches
//   drag a selected tile   move the whole selection
//   ⌫                      settle the selected tiles (all settled already: close them)
//   ⌘W / middle-click      close them, asking first as the sidebar does
//   ⌘A                     select every tile
//   ⌘K                     the menu's items for the selection, by name
//
// An island's menu (on its name or the water between its tiles): a new session in that project,
// settle every session in it that is done, and collapse it to its name.
//
// Acting from the canvas never moves the camera: a session closed or settled leaves a gap that
// fades (Canvas_Ghost), the other tiles keep their places, and the session that becomes active is
// not flown to.

CANVAS_GHOST_S :: f32(0.24)

Canvas_Str :: enum u8 {
	Settle_Done,
	Collapse,
	Expand,
}

CANVAS_STRINGS := [Locale][Canvas_Str]string{
	.EN = {.Settle_Done = "Settle all done", .Collapse = "Collapse", .Expand = "Expand"},
	.ES = {.Settle_Done = "Archivar las terminadas", .Collapse = "Contraer", .Expand = "Expandir"},
	.ZH = {.Settle_Done = "归档全部已完成", .Collapse = "折叠", .Expand = "展开"},
}

@(private = "file")
g_lasso_base: [MAX_AGENTS]bool // what was selected when the rectangle started

@(private = "file")
g_press_shift: bool

// ── Collapsed islands ────────────────────────────────────────────────────────

@(private = "file")
isle_key :: proc(app: ^App_State, g: int) -> string {
	if g < 0 do return "~" // no project
	return sbg_group_key(app, g)
}

canvas_isle_is_collapsed :: proc(app: ^App_State, g: int) -> bool {
	k := isle_key(app, g)
	if len(k) == 0 do return false
	for s in g_canvas.collapsed do if s == k do return true
	return false
}

canvas_isle_set_collapsed :: proc(app: ^App_State, g: int, on: bool) {
	c := &g_canvas
	k := isle_key(app, g)
	if len(k) == 0 || canvas_isle_is_collapsed(app, g) == on do return
	if on {
		canvas_collapsed_add(k)
	} else {
		for s, i in c.collapsed do if s == k {
			delete(s, runtime.heap_allocator())
			ordered_remove(&c.collapsed, i)
			break
		}
	}
	c.coll_rev += 1
}

canvas_collapsed_add :: proc(k: string) {
	c := &g_canvas
	if c.collapsed == nil do c.collapsed = make([dynamic]string, 0, 8, runtime.heap_allocator())
	append(&c.collapsed, strings.clone(k, runtime.heap_allocator()))
	c.coll_rev += 1
}

// ── Selection ────────────────────────────────────────────────────────────────

// Whether tile `t` is selected, by its session's id: for input, which changes the selection as it goes.
canvas_tile_selected :: proc(app: ^App_State, t: int) -> bool {
	c := &g_canvas
	if app.sbsel.count == 0 || t < 0 || t >= c.n do return false
	return sbsel_has(app, agent_id(&app.agents[c.tiles[t].agent]))
}

// The same from the sidebar's marks: for drawing and dragging, which ask it of every tile.
canvas_tile_marked :: proc(app: ^App_State, t: int) -> bool {
	c := &g_canvas
	if app.sbsel.count == 0 || t < 0 || t >= c.n do return false
	return sbsel_marked(app, int(c.tiles[t].agent)) // sidebar_select.odin
}

// The selected sessions that have a tile, in tile order.
canvas_sel_ids :: proc(app: ^App_State, out: []Sbsel_Id) -> int {
	c := &g_canvas
	if app.sbsel.count == 0 do return 0
	n := 0
	for i in 0 ..< c.n {
		if n >= len(out) do break
		id := agent_id(&app.agents[c.tiles[i].agent])
		if sbsel_has(app, id) {
			sbsel_id_set(&out[n], id)
			n += 1
		}
	}
	return n
}

canvas_sel_count :: proc(app: ^App_State) -> int {
	c := &g_canvas
	if app.sbsel.count == 0 do return 0
	n := 0
	for i in 0 ..< c.n do if canvas_tile_marked(app, i) do n += 1
	return n
}

canvas_select_tile :: proc(app: ^App_State, t: int, on: bool) {
	c := &g_canvas
	if t < 0 || t >= c.n do return
	sbsel_set_id(app, agent_id(&app.agents[c.tiles[t].agent]), on) // sidebar_select.odin
}

// What the keys and ⌘K act on: the selected tiles, else the chosen one.
@(private = "file")
targets :: proc(app: ^App_State, out: []Sbsel_Id) -> int {
	if n := canvas_sel_ids(app, out); n > 0 do return n
	t := canvas_chosen_tile(app)
	if t < 0 || len(out) == 0 do return 0
	sbsel_id_set(&out[0], agent_id(&app.agents[g_canvas.tiles[t].agent]))
	return 1
}

// ── Pointer ──────────────────────────────────────────────────────────────────

canvas_menu_press :: proc(app: ^App_State, press: Canvas_Press, mods: u32) {
	c := &g_canvas
	g_press_shift = mods & MOD_SHIFT != 0
	c.quiet = false
	c.key_focus = false
	if g_press_shift && press.on == nil {
		c.pointer = Canvas_Lasso{x = press.x, y = press.y}
		for i in 0 ..< c.n do g_lasso_base[i] = canvas_tile_selected(app, i)
	}
}

// While a rectangle is drawn: every tile it touches joins what was selected before it started.
canvas_lasso_move :: proc(app: ^App_State, l: ^Canvas_Lasso, x, y: f32) {
	c := &g_canvas
	r := Rect{min(l.x, x), min(l.y, y), abs(x - l.x), abs(y - l.y)}
	l.r = r
	for i in 0 ..< c.n {
		sr := canvas_rect_w2s(c.cam, c.fr.vp, c.tiles[i].r)
		hit := rect_intersect(sr, r)
		on := g_lasso_base[i] || (hit.w > 0 && hit.h > 0)
		if on != canvas_tile_selected(app, i) do canvas_select_tile(app, i, on)
	}
}

// A press released in place. Returns true when it was a selection click (nothing to open).
canvas_menu_click :: proc(app: ^App_State, t: int) -> bool {
	if g_press_shift {
		if t >= 0 {
			canvas_select_tile(app, t, !canvas_tile_selected(app, t))
			canvas_choose(app, t)
		}
		return true
	}
	if app.sbsel.count > 0 do sbsel_clear(app)
	return false
}

canvas_lassoing :: proc() -> bool {
	_, lassoing := g_canvas.pointer.(Canvas_Lasso)
	return lassoing
}

// Moving a selected tile moves the selection.
canvas_drag_moves_selection :: proc(app: ^App_State, t: int) -> bool {
	return canvas_tile_selected(app, t) && canvas_sel_count(app) >= 2
}

// ── Menus ────────────────────────────────────────────────────────────────────

// Points the shared menu state at tile `t` the way a sidebar row would: the bulk menu when it is
// one of several selected tiles, else its own.
@(private = "file")
aim_tile :: proc(app: ^App_State, t: int, x, y: f32) {
	c := &g_canvas
	st := &app.sbsel
	st.ctx_bulk = false
	if canvas_tile_selected(app, t) && canvas_sel_count(app) >= 2 {
		st.ctx_n = canvas_sel_ids(app, st.ctx[:])
		st.ctx_bulk = true
	} else if app.sbsel.count > 0 {
		sbsel_clear(app)
	}
	app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = int(c.tiles[t].agent), pos_x = x, pos_y = y}
}

// Right-click, ctrl-click or two-finger tap at (x, y).
canvas_menu_at :: proc(app: ^App_State, x, y: f32) {
	c := &g_canvas
	c.quiet = true
	if t := canvas_hit(x, y); t >= 0 {
		canvas_choose(app, t)
		aim_tile(app, t, x, y)
		c.menu_open = true
		return
	}
	if ii := canvas_isle_at_point(app, x, y); ii >= 0 {
		app.sbsel.ctx_bulk = false
		app.ctx_menu = Ctx_Menu_State{target_kind = .Island, target_idx = int(c.islands[ii].group), pos_x = x, pos_y = y}
		c.menu_open = true
	}
}

// main.odin: the menu this event asked for (opened there with the sidebar's code).
canvas_take_menu :: proc() -> bool {
	c := &g_canvas
	if !c.menu_open do return false
	c.menu_open = false
	return true
}

@(private = "file")
isle_done :: proc(app: ^App_State, g: int, out: []Sbsel_Id) -> int {
	c := &g_canvas
	n := 0
	for i in 0 ..< c.n {
		if int(c.tiles[i].group) != g || n >= len(out) do continue
		ai := int(c.tiles[i].agent)
		a := &app.agents[ai]
		st := resolve_agent_status(a)
		if row_working(a) || (st != .Idle && st != .Completed) || sbg_is_settled(app, ai) do continue
		sbsel_id_set(&out[n], agent_id(a))
		n += 1
	}
	return n
}

canvas_island_ctx_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> int {
	g := app.ctx_menu.target_idx
	loc := app.locale
	n := 0
	out[n] = Ctx_Menu_Item{.New_Session, tr(loc, .Ctx_New_Session), false, 0}
	n += 1
	ids: [MAX_AGENTS]Sbsel_Id
	if isle_done(app, g, ids[:]) > 0 {
		out[n] = Ctx_Menu_Item{.Settle_Done, CANVAS_STRINGS[loc][.Settle_Done], false, 0}
		n += 1
	}
	out[n] = Ctx_Menu_Item{.Collapse_Island, CANVAS_STRINGS[loc][canvas_isle_is_collapsed(app, g) ? .Expand : .Collapse], false, 0}
	n += 1
	return n
}

canvas_island_ctx_run :: proc(app: ^App_State, act: Ctx_Action) {
	g := app.ctx_menu.target_idx
	#partial switch act {
	case .New_Session:
		start_new_chat_home(app, g >= 0 ? g : -1)
		g_canvas.quiet = false // the new session is where you go
	case .Settle_Done:
		ids: [MAX_AGENTS]Sbsel_Id
		if n := isle_done(app, g, ids[:]); n > 0 && !sbc_settle_asks(app, ids[:n]) do _ = sbsel_bulk_archive(app, ids[:n]) // one ⌘Z brings them back
	case .Collapse_Island:
		canvas_isle_set_collapsed(app, g, !canvas_isle_is_collapsed(app, g))
	}
}

// ── Keys ─────────────────────────────────────────────────────────────────────

// ⌫: settle the targets; when all of them are settled already, close them (the sidebar's ⌫).
canvas_key_delete :: proc(app: ^App_State) {
	ids: [MAX_AGENTS]Sbsel_Id
	n := targets(app, ids[:])
	if n == 0 do return
	g_canvas.quiet = true
	if sbc_settle_asks(app, ids[:n]) do return // sidebar_close.odin
	if sbsel_bulk_delete(app, ids[:n]) do sbsel_clear(app)
}

// ⌘W: close the targets, asking first where the sidebar asks.
canvas_key_close :: proc(app: ^App_State) {
	ids: [MAX_AGENTS]Sbsel_Id
	n := targets(app, ids[:])
	if n == 0 do return
	g_canvas.quiet = true
	if n == 1 {
		if ai := find_agent_idx_by_id(app, sbsel_id_str(&ids[0])); ai >= 0 do sbc_close_one(app, ai)
		return
	}
	sbc_close(app, ids[:n]) // sidebar_close.odin
}

canvas_key_rename :: proc(app: ^App_State) {
	if t := canvas_chosen_tile(app); t >= 0 do _ = rename_start(app, int(g_canvas.tiles[t].agent))
}

canvas_select_all :: proc(app: ^App_State) {
	for i in 0 ..< g_canvas.n do if !canvas_tile_selected(app, i) do canvas_select_tile(app, i, true)
}

// Middle-click: closes the tile under the pointer, or the selection it is part of.
canvas_middle_click :: proc(app: ^App_State, t: int) {
	if t < 0 do return
	if !(canvas_tile_selected(app, t) && canvas_sel_count(app) >= 2) {
		sbsel_clear(app)
		canvas_choose(app, t)
	}
	canvas_key_close(app)
}

// ── ⌘K ───────────────────────────────────────────────────────────────────────

// The menu's items for what is selected on the canvas, as palette entries.
canvas_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n: int) -> int {
	c := &g_canvas
	// The list is rebuilt every frame: leave an open menu's targets alone.
	if !c.open || behavior_is_open(&app.beh, ID_CONTEXT_MENU) do return n
	t := canvas_chosen_tile(app)
	if t < 0 do return n
	saved, saved_bulk, saved_n := app.ctx_menu, app.sbsel.ctx_bulk, app.sbsel.ctx_n
	aim_palette(app)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	k := build_ctx_menu_items(app, &items)
	app.ctx_menu = saved
	app.sbsel.ctx_bulk, app.sbsel.ctx_n = saved_bulk, saved_n
	m := n
	for it in items[:k] {
		if m >= len(out) do break
		if !contains_ci(it.label, query) do continue
		out[m] = Cmd_Entry{kind = .Canvas_Action, agent_idx = it.arg, label = it.label, search_idx = int(it.action)}
		m += 1
	}
	return m
}

@(private = "file")
aim_palette :: proc(app: ^App_State) {
	c := &g_canvas
	t := -1
	for i in 0 ..< c.n do if canvas_tile_selected(app, i) {
		t = i
		break
	}
	if t < 0 do t = canvas_chosen_tile(app)
	if t < 0 do return
	sr := canvas_rect_w2s(c.cam, c.fr.vp, c.tiles[t].r)
	st := &app.sbsel
	st.ctx_bulk = false
	if canvas_sel_count(app) >= 2 {
		st.ctx_n = canvas_sel_ids(app, st.ctx[:])
		st.ctx_bulk = true
	}
	app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = int(c.tiles[t].agent), pos_x = sr.x + sr.w * 0.5, pos_y = sr.y + sr.h * 0.5}
}

canvas_cmd_execute :: proc(app: ^App_State, act: Ctx_Action, arg: int) {
	if !g_canvas.open do return
	aim_palette(app)
	g_canvas.quiet = true
	execute_ctx_action(app, act, arg)
}

// ── Ghosts ───────────────────────────────────────────────────────────────────

canvas_ghosts_tick :: proc(dt: f32) -> (anim: bool) {
	c := &g_canvas
	k := 0
	for i in 0 ..< c.nghost {
		g := c.ghosts[i]
		g.t -= dt / CANVAS_GHOST_S
		if g.t <= 0 do continue
		c.ghosts[k] = g
		k += 1
	}
	anim = c.nghost > 0
	c.nghost = k
	return anim
}

canvas_still_moving :: proc() -> bool {return g_canvas.nghost > 0 || g_links.growing}

// The lasso's rectangle, over the tiles.
canvas_draw_lasso :: proc(dl: ^Draw_List, th: ^Theme) {
	l, lassoing := g_canvas.pointer.(Canvas_Lasso)
	r, drawn := l.r.?
	if !lassoing || !drawn || r.w < 1 && r.h < 1 do return
	fill := th.focus_ring
	fill[3] *= 0.08
	edge := th.focus_ring
	edge[3] *= 0.6
	draw_rect(dl, r, fill, 2, edge, 1)
}
