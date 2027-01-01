package diri

import "core:fmt"
import "core:strings"

// ── A space's name, colour, icon and theme ───────────────────────────────────
// A click on the open space, a right click on any, or "Edit space" in ⌘K. The name is ready to type over
// and changes as it is typed; pointing at a colour or an icon shows it on the space's mark, a click keeps
// it. Return and clicking away close it, Escape puts the name back first. The icons are the projects'
// (project_style.odin), with the space's letter in place of the folder. The round ones below are themes and
// the square ones skins: a space has one or the other, or what the app has.
//
// With two Claude accounts or more there are two lines under those: which one the space uses, and what its
// chats do when that one runs out (space_accounts.odin). A press lists the choices over the rest, the
// nearest one right above the line, which stays where it was pressed.

ID_SPACE_EDIT :: Widget_Id(197)

@(private = "file") SE_W      :: PS_POP_W
@(private = "file") SE_NAME_H :: f32(30)
@(private = "file") SE_PT     :: f32(13)
@(private = "file") SE_ICON0  :: PS_COLOR_COUNT
@(private = "file") SE_THEME0 :: SE_ICON0 + PS_GLYPH_COUNT // the app's, the built-in ones, the person's
@(private = "file") SE_THEME_COLS :: 7
@(private = "file") SE_THEME_H :: f32(32)

@(private = "file") SE_LINE_H :: f32(30)
@(private = "file") SE_LINE0  :: 1000 // items: the lines, then what the open one lists
@(private = "file") SE_PICK0  :: 2000

@(private = "file")
Se_Line :: enum u8 {Account, Limit}

@(private = "file")
Space_Edit :: struct {
	on:     bool,
	k:      int, // the space
	cur:    int, // the open one when this opened
	ask:    int, // 1 + the space to open it for once the sidebar is laid out
	rect:   Rect,
	hot:    int, // the item under the pointer or the arrows, -1 = none
	keys:   bool,
	field:  Text_Field,
	store:  [64]u8,
	old:    [64]u8,
	old_n:  int,
	serial: i64,
	name_r: Rect,
	text_x: f32,
	drag:   bool,
	less:   int, // rows of icons left out, in a window too short for all of them
	list:   bool, // `line` is open
	line:   Se_Line,
}

@(private = "file")
g_se := Space_Edit{hot = -1}

@(private = "file")
se_skin0 :: proc() -> int {
	return SE_THEME0 + 1 + len(Theme_Preset) + g_themes.count
}

@(private = "file")
se_count :: proc(app: ^App_State) -> int {
	return se_skin0() + len(SKIN_BUILTIN_ORDER) - 1 + len(g_skin_plugins.entries)
}

@(private = "file")
se_h :: proc(app: ^App_State) -> f32 {
	return se_item(Rect{}, se_count(app) - 1).y + SE_THEME_H + PS_PAD - 3 + se_lines_h()
}

// ── Its Claude account ──────────────────────────────────────────────────────

// Both lines show even while the space has no account of its own: then they say what the app does, dimmed,
// and only the first can be pressed.
@(private = "file")
se_lines_h :: proc() -> f32 {
	return len(accounts_choices(&g_accounts_view.store, .Claude)) >= 2 ? SE_LINE_H * 2 + 7 : 0
}

@(private = "file")
se_lines :: proc() -> int {
	if se_lines_h() == 0 do return 0
	return space_account_view(.Claude, g_se.k).space >= 0 ? 2 : 1
}

@(private = "file")
se_line_rect :: proc(i: int) -> Rect {
	r := g_se.rect
	return Rect{r.x + 4, r.y + r.h - 4 - SE_LINE_H * f32(2 - i), r.w - 8, SE_LINE_H}
}

@(private = "file")
Se_Pick :: struct {
	a:  ^Account, // nil = the first choice: the app's account, or to wait
	on: bool,
}

// What the open line lists.
@(private = "file")
se_picks :: proc() -> []Se_Pick {
	s := &g_accounts_view.store
	x := space_account_find(s, .Claude, space_id_str(g_se.k))
	use := x != nil ? accounts_find(s, x.use) : nil
	now := x != nil ? accounts_find(s, g_se.line == .Account ? x.use : x.backup) : nil
	if g_se.line == .Limit && x != nil && x.backup_until > 0 do now = nil // for one limit: it still waits
	out := make([dynamic]Se_Pick, 0, 8, context.temp_allocator)
	append(&out, Se_Pick{on = now == nil})
	for a in accounts_choices(s, .Claude) {
		if g_se.line == .Limit && accounts_same_login(a, use) do continue
		append(&out, Se_Pick{a = a, on = accounts_same_login(a, now)})
	}
	return out[:]
}

@(private = "file")
se_pick_rect :: proc(i, n: int) -> Rect {
	r := g_se.rect
	bottom := se_line_rect(0).y - 7
	h := min(SE_LINE_H, (bottom - (r.y + PS_PAD + SE_NAME_H + 6)) / f32(n))
	return Rect{r.x + 4, bottom - h * f32(n - i), r.w - 8, h}
}

@(private = "file")
se_pick_take :: proc(i: int) {
	s := &g_accounts_view.store
	picks := se_picks()
	g_se.list = false
	if g_se.keys do g_se.hot = SE_LINE0 + int(g_se.line)
	else do g_se.hot = -1
	if i < 0 || i >= len(picks) do return
	space, to := space_id_str(g_se.k), picks[i].a != nil ? picks[i].a.id : ""
	x := space_account_find(s, .Claude, space)
	if g_se.line == .Limit {
		if x != nil do accounts_client_space_set(&g_app.client, space, .Claude, strings.clone(x.use, context.temp_allocator), to)
		return
	}
	backup, until := "", i64(0)
	if x != nil do backup, until = strings.clone(x.backup, context.temp_allocator), x.backup_until
	accounts_client_space_set(&g_app.client, space, .Claude, to, until > 0 ? "" : backup)
}

@(private = "file")
se_item :: proc(r: Rect, i: int) -> Rect {
	x, y := r.x + PS_PAD, r.y + PS_PAD + SE_NAME_H + 6
	switch {
	case i < SE_ICON0:
		w := (SE_W - PS_PAD * 2) / f32(PS_COLOR_COUNT)
		return Rect{x + f32(i) * w, y, w, PS_SWATCH_H}
	case i < SE_THEME0:
		g := i - SE_ICON0
		if g / PS_COLS >= PS_GRID_ROWS - g_se.less do return {}
		return Rect{x + f32(g % PS_COLS) * PS_CELL, y + PS_SWATCH_H + 4 + f32(g / PS_COLS) * PS_CELL, PS_CELL, PS_CELL}
	}
	g := i - SE_THEME0
	if s0 := se_skin0(); i >= s0 do g = i - s0 + (s0 - SE_THEME0 + SE_THEME_COLS - 1) / SE_THEME_COLS * SE_THEME_COLS // on a row of their own
	w := (SE_W - PS_PAD * 2) / f32(SE_THEME_COLS)
	return Rect{x + f32(g % SE_THEME_COLS) * w, y + PS_SWATCH_H + 4 + f32(PS_GRID_ROWS - g_se.less) * PS_CELL + 10 + f32(g / SE_THEME_COLS) * SE_THEME_H, w, SE_THEME_H}
}

@(private = "file")
se_at :: proc(x, y: f32) -> int {
	if g_se.list {
		n := len(se_picks())
		for i in 0 ..< n do if rect_contains(se_pick_rect(i, n), x, y) do return SE_PICK0 + i
	}
	for i in 0 ..< se_lines() do if rect_contains(se_line_rect(i), x, y) do return SE_LINE0 + i
	if g_se.list do return -1
	for i in 0 ..< se_count(&g_app) do if rect_contains(se_item(g_se.rect, i), x, y) do return i
	return -1
}

// Where theme `i` of the row is: 0 = the app's.
spaces_edit_theme_rect :: proc(i: int) -> Rect {
	return se_item(g_se.rect, SE_THEME0 + i)
}

spaces_edit_skin_rect :: proc(i: int) -> Rect {
	return se_item(g_se.rect, se_skin0() + i)
}

// Which space it is open for, -1 = none.
spaces_edit_of :: proc() -> int {
	return g_se.on ? g_se.k : -1
}

// The colour and icon to draw space `k` with: what is pointed at while it is being edited.
spaces_edit_look :: proc(k: int) -> (color, icon: u8) {
	sp := &g_spaces.list[k]
	color, icon = max(sp.color, 1), sp.icon
	if g_se.on && g_se.k == k && g_se.hot >= 0 {
		if g_se.hot < SE_ICON0 do color = u8(1 + g_se.hot)
		else if g_se.hot < SE_THEME0 do icon = se_icon(g_se.hot)
	}
	return
}

// The first cell is the letter, where the project's popover has the folder.
@(private = "file")
se_icon :: proc(item: int) -> u8 {
	return item == SE_ICON0 ? 0 : u8(item - SE_ICON0 + 1)
}

spaces_edit_ask :: proc(k: int) {
	g_se.ask = k + 1
	diri_os_request_render()
}

spaces_edit_open :: proc(app: ^App_State, sg: ^Sidebar_Geom, k: int) {
	s := &g_se
	if !spaces_on() || k < 0 || k >= g_spaces.n || behavior_is_open(&app.beh, ID_SPACE_EDIT) do return
	// Without the sidebar it stands where the space's mark would be.
	at := Rect{8, app.sbg.win_h - 8, 0, 0}
	right := f32(0)
	if sg.spaces_r.w > 0 && g_spaces.vis {
		at = spaces_item_rects(sg)[k]
		right = sg.bounds.x + sg.bounds.w
	}
	s.less = 0
	h := se_h(app)
	for h > at.y - 14 && s.less < PS_GRID_ROWS - 1 {
		s.less += 1
		h = se_h(app)
	}
	x := at.x - 3
	if right > 0 do x = min(x, right - SE_W - 8)
	r := Rect{max(8, x), max(8, at.y - h - 6), SE_W, h}
	if !behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SPACE_EDIT, kind = .Popover, bounds = r, trigger_bounds = at, initial_focus_id = ID_SPACE_EDIT}) do return
	trigger_overlay_entrance(app)
	s.on, s.k, s.cur, s.rect, s.hot, s.keys, s.drag, s.list = true, k, g_spaces.cur, r, -1, false, false, false
	s.serial += 1
	s.old_n = copy(s.old[:], spaces_name(k))
	field_clear(&s.field)
	s.field.ext = s.store[:]
	_ = field_append_text(&s.field, spaces_name(k))
	_, _ = edit_field_apply(&s.field, .Select_All, false, nil, 0)
	field_history_sync(field_history_for(&s.field, s.serial), app.elapsed_sec)
	diri_os_focus_take()
}

@(private = "file")
se_close :: proc(app: ^App_State) {
	if top, ok := behavior_top_overlay(&app.beh); ok && top.id == ID_SPACE_EDIT do behavior_dismiss_top(&app.beh)
	se_end()
}

@(private = "file")
se_end :: proc() {
	s := &g_se
	if !s.on do return
	s.on, s.hot, s.drag = false, -1, false
	if s.k < g_spaces.n && g_spaces.list[s.k].name_n == 0 do sp_rename(s.k, string(s.old[:s.old_n]))
	spaces_save()
	diri_os_focus_return()
}

// After the sidebar is laid out: opens it when asked to, and lets go once it was closed.
spaces_edit_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	s := &g_se
	if s.ask > 0 && !spaces_moving() {
		k := s.ask - 1
		s.ask = 0
		spaces_edit_open(app, sg, k)
	}
	if !s.on do return
	if !behavior_is_open(&app.beh, ID_SPACE_EDIT) do se_end()
	else if s.k >= g_spaces.n || s.cur != g_spaces.cur do se_close(app)
}

@(private = "file")
se_named :: proc() {
	sp_rename(g_se.k, strings.trim_space(field_str(&g_se.field)))
}

@(private = "file")
se_take :: proc(item: int) {
	k := g_se.k
	sp := &g_spaces.list[k]
	switch {
	case item >= SE_PICK0:
		se_pick_take(item - SE_PICK0)
		return
	case item >= SE_LINE0:
		line := Se_Line(item - SE_LINE0)
		g_se.list = !g_se.list || g_se.line != line
		g_se.line = line
		if g_se.list && g_se.keys do for p, i in se_picks() do if p.on do g_se.hot = SE_PICK0 + i
		return
	case item < 0:
		g_se.list = false
		return
	case item < SE_ICON0:  sp.color = u8(1 + item)
	case item < SE_THEME0: sp.icon = se_icon(item)
	case:
		spaces_theme_set(k, se_theme(item))
		return
	}
	spaces_save()
}

@(private = "file")
se_theme :: proc(item: int) -> Theme_Pick {
	if s := item - se_skin0(); s >= 0 {
		order := SKIN_BUILTIN_ORDER
		if s < len(order) - 1 do return {own = true, custom = -1, skinned = true, skin = order[1 + s]}
		return {own = true, custom = -1, skinned = true, skin = .Plugin, slot = u16(s - len(order) + 2)}
	}
	i := item - SE_THEME0 - 1
	if i < 0 do return {}
	if i < len(Theme_Preset) do return {own = true, preset = Theme_Preset(i), custom = -1}
	return {own = true, custom = i - len(Theme_Preset)}
}

// ── Events ──────────────────────────────────────────────────────────────────

spaces_edit_hover :: proc(x, y: f32) {
	if g_se.drag do return
	g_se.hot, g_se.keys = se_at(x, y), false
}

spaces_edit_click :: proc(x, y: f32) {
	se_take(se_at(x, y))
}

// The nearest item in the direction of an arrow; -1 above the colours is the name.
@(private = "file")
se_nav :: proc(app: ^App_State, from: int, key: Key_Code) -> int {
	up := key == .Up || key == .Left
	if from >= SE_PICK0 do return SE_PICK0 + clamp(from - SE_PICK0 + (up ? -1 : 1), 0, len(se_picks()) - 1)
	if from >= SE_LINE0 {
		to := from - SE_LINE0 + (up ? -1 : 1)
		return to < 0 ? SE_THEME0 : SE_LINE0 + min(to, se_lines() - 1)
	}
	n := se_count(app)
	a := se_item(g_se.rect, from)
	ax, ay := a.x + a.w * 0.5, a.y
	if key == .Left || key == .Right {
		to := from + (key == .Left ? -1 : 1)
		return to >= 0 && to < n && se_item(g_se.rect, to).y == ay ? to : from
	}
	best, row, dist := key == .Up ? -1 : from, f32(1e9), f32(1e9)
	for i in 0 ..< n {
		b := se_item(g_se.rect, i)
		if b.w == 0 do continue
		dy := key == .Up ? ay - b.y : b.y - ay
		dx := abs(b.x + b.w * 0.5 - ax)
		if dy < 1 || dy > row + 0.5 || (dy > row - 0.5 && dx >= dist) do continue
		best, row, dist = i, dy, dx
	}
	if best == from && key == .Down && se_lines() > 0 do return SE_LINE0
	return best
}

// Before anything else sees the event: what is typed is the name's.
spaces_edit_event :: proc(app: ^App_State, ev: Event) -> bool {
	s := &g_se
	if !s.on do return false
	if top, ok := behavior_top_overlay(&app.beh); !ok || top.id != ID_SPACE_EDIT || layer_blocked(app, .Overlays) do return false
	f := &s.field
	h := field_history_for(f, s.serial)
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		s.hot = -1
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(f, ev)
		se_named()
		return true
	case .Key_Down:
		if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Tab || ev.key == .Escape) do return true // still composing
		#partial switch ev.key {
		case .Escape:
			if s.list {
				se_pick_take(-1)
				return true
			}
			sp_rename(s.k, string(s.old[:s.old_n]))
			se_close(app)
			return true
		case .Enter:
			if s.keys && s.hot >= 0 do se_take(s.hot)
			else do se_close(app)
			return true
		case .Tab:
			at := s.keys ? s.hot : -1
			if s.list do return true // one of these first
			stops := [5]int{-1, 0, SE_ICON0, SE_THEME0, SE_LINE0}
			n := se_lines() > 0 ? 5 : 4
			i := at < 0 ? 0 : at < SE_ICON0 ? 1 : at < SE_THEME0 ? 2 : at < SE_LINE0 ? 3 : 4
			s.hot, s.keys = stops[(i + ((ev.mods & MOD_SHIFT) != 0 ? n - 1 : 1)) %% n], true
			return true
		case .Up, .Down, .Left, .Right:
			if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT | MOD_SHIFT)) != 0 do break
			if s.keys && s.hot >= 0 {
				s.hot = se_nav(app, s.hot, ev.key)
				return true
			}
			if ev.key == .Down do s.hot, s.keys = 0, true
			if ev.key == .Down || ev.key == .Up do return true
		}
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			_, _ = edit_field_apply(f, cmd, false, h, app.elapsed_sec)
			se_named()
			return true
		}
		if (ev.mods & MOD_CMD) != 0 {
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
			case: return false // another shortcut
			}
		}
		if ev.mods & MOD_CTRL != 0 && ev.key >= .Num_0 && ev.key <= .Num_9 do return false
		s.hot = -1
		_ = field_handle_event(f, ev)
		se_named()
		return true
	case .Mouse_Down:
		if !rect_contains(s.name_r, ev.x, ev.y) do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if f.marked_len > 0 do return true
		at := ff_text_index(field_str(f), ev.x - s.text_x, SE_PT)
		if n := int(ev.key); n >= 2 {
			lo, hi := text_unit_range(field_str(f), at, n)
			pointer_select(f, lo, hi)
		} else {
			anchor := at
			if (ev.mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
			pointer_select(f, anchor, at)
			if anchor == at do f.sel_anchor = at // a drag goes on from here
			s.drag = true
		}
		return true
	case .Mouse_Move:
		if !s.drag do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
		pointer_select(f, anchor, ff_text_index(field_str(f), ev.x - s.text_x, SE_PT))
		if f.sel_anchor < 0 do f.sel_anchor = anchor
		return true
	case .Mouse_Up:
		if !s.drag do return false
		s.drag = false
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
		app.mouse_down = false
		return true
	}
	return false
}

spaces_edit_cursor_at :: proc(x, y: f32) -> bool {
	return g_se.on && rect_contains(g_se.name_r, x, y)
}

// ── Drawing ─────────────────────────────────────────────────────────────────

spaces_edit_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sc: f32, out_ime: ^[4]f32) {
	s := &g_se
	if !s.on || s.k >= g_spaces.n do return
	r, words := s.rect, SPACES_STRINGS[app.locale]
	pr := rect_scale_center(r, sc)
	glass := glass_enabled()
	tok: Glass_Token
	if glass do tok = glass_surface_begin(dl, GLASS_ID_POPOVER, pr, 12.0)
	else do draw_surface(dl, pr, 4, 12.0, th, 2)
	defer if glass do glass_surface_end(dl, tok)
	old := clip_push(dl, pr)
	defer dl.clip = old
	sp := &g_spaces.list[s.k]
	color, _ := spaces_edit_look(s.k)

	sp_mark(dl, s.k, r.x + PS_PAD + 13, r.y + PS_PAD + SE_NAME_H * 0.5, 1, th, 22)
	s.name_r = Rect{r.x + PS_PAD + 32, r.y + PS_PAD, r.w - PS_PAD * 2 - 32, SE_NAME_H}
	typing := !(s.keys && s.hot >= 0)
	ff_field_box(dl, s.name_r, typing, false, th, 8)
	ime: [4]f32
	s.text_x = ff_line_draw(dl, Rect{s.name_r.x + 9, s.name_r.y, s.name_r.w - 18, SE_NAME_H}, &s.field, words[.Name], typing, th, &ime, SE_PT)
	if typing && out_ime != nil do out_ime^ = ime

	defer se_lines_draw(dl, app, th)
	if s.list do return
	for i in 0 ..< se_count(app) {
		ir := se_item(r, i)
		if ir.w == 0 do continue
		cx, cy, hot := ir.x + ir.w * 0.5, ir.y + ir.h * 0.5, s.hot == i
		switch {
		case i < SE_ICON0:
			dot := Rect{cx - 8, cy - 8, 16, 16}
			chosen := int(sp.color) == 1 + i
			if chosen || hot {
				ring := Rect{cx - 11, cy - 11, 22, 22}
				if !skin_draw_swatch_ring(dl, ring, chosen, hot, th) do draw_rect(dl, ring, {}, 11, chosen ? th.text_secondary : th.border_strong, 1.5)
			}
			c := project_style_color(u8(1 + i), th)
			if !skin_draw_jewel_dot(dl, dot, c, Color{c[0] * 0.52, c[1] * 0.52, c[2] * 0.52, 1}, 1, th) do draw_rect(dl, dot, c, 8)
			tip_hov(!s.keys && hot, ir, ps_color_name(app.locale, 1 + i), "", 1300 + i)
		case i < SE_THEME0:
			cell := rect_inset(ir, 2)
			col := hot ? th.text : th.text_secondary
			if sp.icon == se_icon(i) {
				c := project_style_color(color, th)
				if !skin_draw_tinted_tile(dl, cell, c, 6, th, 1) do draw_rect(dl, cell, c, 7)
				col = Color{1, 1, 1, 1}
			} else if hot {
				if !skin_draw_hover_row(dl, cell, 7, th) do draw_rect(dl, cell, th.hover_fill, 7)
			}
			if i > SE_ICON0 {
				draw_ui_icon(dl, UI_Icon(PS_GLYPH_BASE + i32(i - SE_ICON0)), cx, cy, 15, col)
			} else {
				lb: [8]u8
				l := project_style_letter(spaces_name(s.k), &lb)
				draw_text_centered_y(dl, l, cx - measure_text(l, 13, .Semibold) * 0.5, ir, 13, col, .Semibold)
			}
		case:
			p, sw := se_theme(i), Rect{cx - 10, cy - 10, 20, 20}
			chosen, label := spaces_theme_of(s.k) == p, words[.App_Theme]
			if p.skinned {
				ring := rect_inset(sw, -3)
				if chosen || hot do draw_rect(dl, ring, {}, 7, chosen ? th.text : th.border_strong, 1.5)
				skin_draw_swatch(dl, sw, p.skin, p.slot, th)
				label = themes_skin_spec(p.skin, p.slot).name
			} else if p.own {
				at := p.custom >= 0 ? len(Theme_Preset) + p.custom : int(p.preset)
				bg, acc := theme_swatch_colors(app, at, th.dark)
				theme_swatch_paint(dl, sw, bg, acc, chosen, hot, th)
				label = p.custom >= 0 ? custom_theme_name(&g_themes.items[p.custom]) : tr(app.locale, THEME_PRESET_NAMES[at])
			} else { // none of its own: an empty ring, like "No colour" for a project
				if chosen || hot do draw_rect(dl, rect_inset(sw, -3), {}, 13, chosen ? th.text : th.border_strong, 1.5)
				draw_rect(dl, rect_inset(sw, 0.5), {}, 10, th.text_muted, 1.25)
			}
			tip_hov(!s.keys && hot, ir, label, "", 1300 + i)
		}
	}
	y := se_item(r, SE_THEME0).y - 5
	if !skin_draw_groove(dl, r.x + 10, y, r.w - 20, th) do draw_rect(dl, Rect{r.x + 10, y, r.w - 20, 1}, th.border)
}

@(private = "file")
se_lines_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme) {
	s, st := &g_se, &g_accounts_view.store
	if se_lines_h() == 0 do return
	words := SPACES_STRINGS[app.locale]
	rule :: proc(dl: ^Draw_List, y: f32, th: ^Theme) {
		r := g_se.rect
		if !skin_draw_groove(dl, r.x + 10, y, r.w - 20, th) do draw_rect(dl, Rect{r.x + 10, y, r.w - 20, 1}, th.border)
	}
	row :: proc(dl: ^Draw_List, r: Rect, hot: bool, th: ^Theme) {
		if hot && !skin_draw_hover_row(dl, r, 7, th) do draw_rect(dl, r, th.hover_fill, 7)
	}
	rule(dl, se_line_rect(0).y - 4, th)
	x := space_account_find(st, .Claude, space_id_str(s.k))
	for i in 0 ..< 2 {
		r, hot := se_line_rect(i), s.hot == SE_LINE0 + i && i < se_lines()
		open := s.list && int(s.line) == i
		row(dl, r, hot || open, th)
		label, value := words[.Account], ""
		if a := space_account_view(.Claude, s.k).own; a != nil do value = account_short_name(st, a)
		if Se_Line(i) == .Limit {
			label, value = words[.At_Limit], words[x == nil && st.rotate ? .Next_Account : .Wait]
			if x != nil do if b := accounts_find(st, x.backup); b != nil && x.backup_until == 0 do value = fmt.tprintf(words[.Continue_On], account_short_name(st, b))
		}
		own := x != nil || hot || open
		lw := measure_text(label, 12.5, .Regular)
		draw_text_ellipsized(dl, label, r.x + 9, r, lw + 2, 12.5, own || i == 0 ? th.text_secondary : th.text_muted, .Regular)
		room := r.w - 18 - lw - 12 - 14
		vw := min(measure_text(value, 12.5, .Regular) + 1, room)
		draw_text_ellipsized(dl, value, r.x + r.w - 9 - 14 - vw, r, vw, 12.5, own ? th.text : th.text_muted, .Regular)
		if i < se_lines() do draw_ui_icon(dl, open ? .Chevron_Down : .Chevron_Up, r.x + r.w - 13, r.y + r.h * 0.5, 9.5, hot || open ? th.text : th.text_muted)
	}
	if !s.list do return
	picks := se_picks()
	for p, i in picks {
		r := se_pick_rect(i, len(picks))
		row(dl, r, s.hot == SE_PICK0 + i, th)
		label := s.line == .Account ? words[.App_Theme] : words[.Wait]
		if p.a != nil do label = s.line == .Account ? p.a.name : fmt.tprintf(words[.Continue_On], account_short_name(st, p.a))
		if p.on do draw_ui_icon(dl, .Check, r.x + 15, r.y + r.h * 0.5, 11.5, th.text)
		draw_text_ellipsized(dl, label, r.x + 28, r, r.w - 36, 12.5, th.text, .Regular)
	}
}

// Where line `i` and choice `i` of the open one are.
spaces_edit_line_rect :: proc(i: int) -> Rect {
	return i < se_lines() ? se_line_rect(i) : {}
}

spaces_edit_pick_rect :: proc(i: int) -> Rect {
	return g_se.list ? se_pick_rect(i, len(se_picks())) : {}
}
