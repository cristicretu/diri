package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── Project style: a chosen icon and background for a project's tile ─────────
// The detected favicon or letter tile (project_icons.odin) is the default. Clicking the tile in a
// sidebar folder header opens a small popover: a row of background colours, a grid of simple line
// glyphs (lucide geometry, drawn by the platform layer as UI icon ids 100+), and Automatic, which
// clears the choice. Hovering or arrowing over an option previews it on the tile itself; a click or
// Enter applies it and the popover stays open so the other half can be picked; Esc closes it.
// Choices live client-side in ~/.diri-odin/project-style.json keyed by project path, written
// atomically on apply. Lookups are a hash and a short scan; the file is read once.

PS_GLYPH_BASE :: 100 // keep in sync with DIRI_PROJECT_GLYPH_BASE in platform_macos.m

// Stable names (written to disk); order = platform glyph table order.
PS_GLYPHS := [?]string{
	"folder", "briefcase", "money", "wallet", "chart", "building", "mail", "calendar",
	"code", "terminal", "database", "chip", "bug", "robot", "cloud", "globe",
	"book", "school", "pen", "lightbulb", "brain", "flask", "puzzle", "target",
	"palette", "image", "camera", "film", "music", "headphones", "gamepad", "phone",
	"chat", "people", "bell", "lock", "key", "shield", "wrench", "flag",
	"home", "cart", "gift", "coffee", "food", "heart", "star", "trophy",
	"rocket", "plane", "map", "mountain", "leaf", "bolt", "anchor", "paw",
}
PS_GLYPH_COUNT :: len(PS_GLYPHS)
PS_COLS :: 8

PS_Color_Def :: struct {
	name:  string,
	light: u32,
	dark:  u32,
}

// Mid tones that carry a white glyph in both themes; slightly deeper in dark mode so they sit back.
PS_COLORS := [?]PS_Color_Def{
	{"gray", 0x7C818A, 0x666B74},
	{"red", 0xDF5450, 0xC4473F},
	{"orange", 0xE3782F, 0xC86726},
	{"yellow", 0xC9940F, 0xAD800E},
	{"green", 0x3E9E5B, 0x34874D},
	{"teal", 0x2A9A96, 0x248481},
	{"blue", 0x3B7FDE, 0x336EC2},
	{"indigo", 0x5C68D0, 0x505BB6},
	{"purple", 0x9660CC, 0x8253B2},
	{"pink", 0xD5548C, 0xBA497A},
}
PS_COLOR_COUNT :: len(PS_COLORS)

// icon: 0 = automatic, g+1 = PS_GLYPHS[g]. color: 0 = none, c+1 = PS_COLORS[c].
Project_Style :: struct {
	icon:  u8,
	color: u8,
}

Project_Style_Entry :: struct {
	key:   u64,
	path:  string, // heap
	style: Project_Style,
}

Project_Style_Store :: struct {
	entries: [dynamic]Project_Style_Entry,
	path:    string, // file; "" = default (~/.diri-odin/project-style.json)
	loaded:  bool,
	memory:  bool, // tests: never touch disk
}

g_project_styles: Project_Style_Store

project_style_glyph_id :: proc(name: string) -> u8 {
	for n, i in PS_GLYPHS do if n == name do return u8(i + 1)
	return 0
}

project_style_color_id :: proc(name: string) -> u8 {
	for c, i in PS_COLORS do if c.name == name do return u8(i + 1)
	return 0
}

project_style_color :: proc(id: u8, th: ^Theme) -> Color {
	if id == 0 || int(id) > PS_COLOR_COUNT do return {}
	c := PS_COLORS[id - 1]
	return rgba_hex(th.dark ? c.dark : c.light)
}

@(private = "file")
ps_key :: proc(root: string) -> u64 {
	return project_icon_key(root)
}

@(private = "file")
ps_file_path :: proc(s: ^Project_Style_Store) -> string {
	if len(s.path) > 0 do return s.path
	return fmt.tprintf("%s/project-style.json", diri_ensure_data_dir())
}

project_style_parse :: proc(s: ^Project_Style_Store, data: []u8) {
	if root, _ := store_parse(.Project_Style, data); root != nil do project_style_from_json(s, root)
}

@(private = "file")
project_style_from_json :: proc(s: ^Project_Style_Store, root: json.Object) {
	projects, _ := root["projects"].(json.Object)
	for path, ev in projects {
		eo, eok := ev.(json.Object)
		if !eok do continue
		st := Project_Style{icon = project_style_glyph_id(json_obj_str(eo, "icon")), color = project_style_color_id(json_obj_str(eo, "color"))}
		ps_put(s, path, st)
	}
}

project_style_serialize :: proc(s: ^Project_Style_Store, sb: ^strings.Builder) {
	fmt.sbprintf(sb, `{{"version":%d,"projects":{{`, STORE_VERSION[.Project_Style])
	first := true
	for e in s.entries {
		if e.style == {} do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, e.path)
		strings.write_string(sb, ":{")
		if e.style.icon > 0 {
			strings.write_string(sb, `"icon":`)
			json_write_str(sb, PS_GLYPHS[e.style.icon - 1])
		}
		if e.style.color > 0 {
			if e.style.icon > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `"color":`)
			json_write_str(sb, PS_COLORS[e.style.color - 1].name)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "}}\n")
}

@(private = "file")
ps_load :: proc(s: ^Project_Style_Store) {
	if s.loaded do return
	s.loaded = true
	if s.memory do return
	if root, _ := store_open(.Project_Style, ps_file_path(s)); root != nil do project_style_from_json(s, root)
}

@(private = "file")
ps_put :: proc(s: ^Project_Style_Store, root: string, st: Project_Style) {
	if len(root) == 0 do return
	key := ps_key(root)
	for &e in s.entries {
		if e.key == key {
			e.style = st
			return
		}
	}
	if s.entries == nil do s.entries = make([dynamic]Project_Style_Entry, 0, 16, runtime.heap_allocator())
	append(&s.entries, Project_Style_Entry{key = key, path = strings.clone(strings.trim_right(root, "/"), runtime.heap_allocator()), style = st})
}

project_style_save :: proc(s: ^Project_Style_Store) -> bool {
	if s.memory do return true
	sb := strings.builder_make(context.temp_allocator)
	project_style_serialize(s, &sb)
	path := ps_file_path(s)
	if !store_may_write(path) do return false // store_file.odin
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb)) != nil do return false
	return os.rename(tmp, path) == nil
}

// The chosen style for a project ({} = automatic).
project_style_get :: proc(s: ^Project_Style_Store, root: string) -> Project_Style {
	if len(root) == 0 do return {}
	ps_load(s)
	if len(s.entries) == 0 do return {}
	key := ps_key(root)
	for e in s.entries do if e.key == key do return e.style
	return {}
}

project_style_set :: proc(s: ^Project_Style_Store, root: string, st: Project_Style) {
	if len(root) == 0 do return
	ps_load(s)
	if project_style_get(s, root) == st do return
	ps_put(s, root, st)
	_ = project_style_save(s)
}

// ── Tile drawing ─────────────────────────────────────────────────────────────

// First letter (or first UTF-8 character) of a label, uppercased when ASCII.
project_style_letter :: proc(lbl: string, buf: ^[8]u8) -> string {
	if len(lbl) == 0 do return ""
	b := lbl[0]
	if b < 0x80 {
		buf[0] = (b >= 'a' && b <= 'z') ? b - 32 : b
		return string(buf[:1])
	}
	n := 1
	for n < len(lbl) && n < 4 && (lbl[n] & 0xC0) == 0x80 do n += 1
	copy(buf[:n], lbl[:n])
	return string(buf[:n])
}

// Draws `st` as a tile of side `size` centred on (cx, cy). False for the automatic style.
project_style_draw :: proc(dl: ^Draw_List, st: Project_Style, label: string, cx, cy, size: f32, th: ^Theme, alpha: f32 = 1.0) -> bool {
	own := skin_own_colors_begin(dl) // the color was picked for this project (skin_rules.odin)
	defer skin_own_colors_end(dl, own)
	if st == {} do return false
	r := Rect{cx - size * 0.5, cy - size * 0.5, size, size}
	if st.color > 0 {
		bg := project_style_color(st.color, th)
		if !skin_draw_tinted_tile(dl, r, bg, size * 0.28, th, alpha) {
			bg[3] *= alpha
			draw_rect(dl, r, bg, size * 0.28)
		}
		fg := Color{1, 1, 1, alpha}
		if st.icon > 0 {
			draw_ui_icon(dl, UI_Icon(PS_GLYPH_BASE + i32(st.icon) - 1), cx, cy, size * 0.8, fg)
		} else {
			lb: [8]u8
			l := project_style_letter(label, &lb)
			pt := size * 0.61
			lw := measure_text(l, pt, .Semibold)
			draw_text_centered_y(dl, l, cx - lw * 0.5, r, pt, fg, .Semibold)
		}
		return true
	}
	// No background: the bare glyph, like any other icon in the sidebar.
	col := th.text_secondary
	col[3] *= alpha
	draw_ui_icon(dl, UI_Icon(PS_GLYPH_BASE + i32(st.icon) - 1), cx, cy, size * 0.93, col)
	return true
}

// ── Popover ──────────────────────────────────────────────────────────────────

ID_PROJECT_STYLE :: Widget_Id(187)

PS_CELL :: f32(28)
PS_PAD :: f32(8)
PS_SWATCH_H :: f32(26)
PS_AUTO_H :: f32(28)
PS_POP_W :: PS_PAD * 2 + PS_CELL * PS_COLS
PS_GRID_ROWS :: (PS_GLYPH_COUNT + PS_COLS - 1) / PS_COLS
// Items: 0 = no colour, 1..N colours, then the glyphs, then Automatic.
PS_ITEM_GLYPH0 :: 1 + PS_COLOR_COUNT
PS_ITEM_AUTO :: PS_ITEM_GLYPH0 + PS_GLYPH_COUNT
PS_ITEM_COUNT :: PS_ITEM_AUTO + 1

Project_Style_Popover :: struct {
	path:     [256]u8,
	path_len: int,
	label:    [128]u8,
	label_n:  int,
	rect:     Rect,
	anchor:   Rect,
	hot:      int, // item under the pointer or keyboard focus; -1 = none
	keyboard: bool,
	col:      int, // remembered grid column for up/down through the colour row and Automatic
}

g_ps_pop := Project_Style_Popover{hot = -1}

project_style_open_path :: proc(app: ^App_State) -> string {
	if !behavior_is_open(&app.beh, ID_PROJECT_STYLE) do return ""
	return string(g_ps_pop.path[:g_ps_pop.path_len])
}

// Style to draw for root: the hot option previewed over the committed one while the popover is open.
project_style_effective :: proc(app: ^App_State, root: string) -> Project_Style {
	st := project_style_get(&g_project_styles, root)
	p := &g_ps_pop
	if p.hot < 0 || p.path_len == 0 || !behavior_is_open(&app.beh, ID_PROJECT_STYLE) do return st
	if strings.trim_right(root, "/") != strings.trim_right(string(p.path[:p.path_len]), "/") do return st
	return ps_apply_item(st, p.hot)
}

@(private = "file")
ps_apply_item :: proc(st: Project_Style, item: int) -> Project_Style {
	out := st
	switch {
	case item >= 0 && item < PS_ITEM_GLYPH0:
		out.color = u8(item)
	case item >= PS_ITEM_GLYPH0 && item < PS_ITEM_AUTO:
		out.icon = u8(item - PS_ITEM_GLYPH0 + 1)
	case item == PS_ITEM_AUTO:
		out = {}
	}
	return out
}

project_style_item_rect :: proc(r: Rect, item: int) -> Rect {
	switch {
	case item >= 0 && item < PS_ITEM_GLYPH0:
		pitch := (r.w - PS_PAD * 2) / f32(PS_ITEM_GLYPH0)
		return Rect{r.x + PS_PAD + f32(item) * pitch, r.y + PS_PAD, pitch, PS_SWATCH_H}
	case item >= PS_ITEM_GLYPH0 && item < PS_ITEM_AUTO:
		g := item - PS_ITEM_GLYPH0
		gy := r.y + PS_PAD + PS_SWATCH_H + 6
		return Rect{r.x + PS_PAD + f32(g % PS_COLS) * PS_CELL, gy + f32(g / PS_COLS) * PS_CELL, PS_CELL, PS_CELL}
	case item == PS_ITEM_AUTO:
		return Rect{r.x + 5, r.y + r.h - 5 - PS_AUTO_H, r.w - 10, PS_AUTO_H}
	}
	return {}
}

project_style_popover_h :: proc() -> f32 {
	return PS_PAD + PS_SWATCH_H + 6 + f32(PS_GRID_ROWS) * PS_CELL + 9 + PS_AUTO_H + 5
}

// Hit target of the tile in a folder header (centre at hr.x + 16).
project_style_tile_hit :: proc(hr: Rect) -> Rect {
	mid := hr.y + hr.h * 0.5
	return Rect{hr.x + 5, mid - 11, 22, 22}
}

project_style_open :: proc(app: ^App_State, root, label: string, anchor: Rect, bound_r: f32) {
	p := &g_ps_pop
	p.path_len = copy(p.path[:], root)
	p.label_n = copy(p.label[:], label)
	p.anchor = anchor
	p.hot = -1
	p.keyboard = false
	st := project_style_get(&g_project_styles, root)
	p.col = st.icon > 0 ? int(st.icon - 1) % PS_COLS : 0
	w, h := PS_POP_W, project_style_popover_h()
	x := anchor.x - 3
	if bound_r > 0 do x = min(x, bound_r - w - 8)
	x = max(8, x)
	y := anchor.y + anchor.h + 4
	if win_h := app.sbg.win_h; win_h > 0 && y + h > win_h - 8 do y = max(8, anchor.y - h - 4)
	p.rect = Rect{x, y, w, h}
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_PROJECT_STYLE, kind = .Popover,
		bounds = p.rect, trigger_bounds = anchor,
	}) {
		trigger_overlay_entrance(app)
	}
}

project_style_close :: proc(app: ^App_State) {
	if top, ok := behavior_top_overlay(&app.beh); ok && top.id == ID_PROJECT_STYLE do behavior_dismiss_top(&app.beh)
	g_ps_pop.hot = -1
}

// Sidebar click on a folder header's tile: opens (or closes) the popover. sidebar_g.odin calls it.
project_style_header_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	for grp in 0 ..< sg.group_count {
		if !sg.sbg.folder_vis[grp] do continue
		hr := sg.group_hdr_r[grp]
		hr.y += app.groups[grp].y_off_sp.value
		hit := project_style_tile_hit(hr)
		if !rect_contains(hit, x, y) do continue
		pg := &app.groups[grp]
		root := string(pg.path_buf[:pg.path_len])
		if len(root) == 0 do return false
		if project_style_open_path(app) == root {
			project_style_close(app)
			return true
		}
		project_style_open(app, root, group_label(pg, app.locale), hit, sg.bounds.x + sg.bounds.w)
		return true
	}
	return false
}

// Folder header tile: hover pill (lit while its popover is open) and the tooltip.
project_style_draw_trigger :: proc(dl: ^Draw_List, app: ^App_State, grp: int, hr: Rect, mx, my: f32, hov: bool, th: ^Theme) {
	pg := &app.groups[grp]
	root := string(pg.path_buf[:pg.path_len])
	if len(root) == 0 do return
	hit := project_style_tile_hit(hr)
	open := project_style_open_path(app) == root
	on := hov && rect_contains(hit, mx, my)
	if on || open {
		if !skin_draw_hover_row(dl, hit, 6.0, th) do draw_rect(dl, hit, th.hover_fill, 6.0)
	}
	tip_hov(on && !open, hit, ps_str(app.locale, .Change_Icon), "", 60 + grp)
}

project_style_hover :: proc(app: ^App_State, x, y: f32) {
	p := &g_ps_pop
	p.keyboard = false
	p.hot = -1
	for i in 0 ..< PS_ITEM_COUNT {
		if rect_contains(project_style_item_rect(p.rect, i), x, y) {
			p.hot = i
			if i >= PS_ITEM_GLYPH0 && i < PS_ITEM_AUTO do p.col = (i - PS_ITEM_GLYPH0) % PS_COLS
			return
		}
	}
}

@(private = "file")
ps_commit :: proc(app: ^App_State, item: int) {
	p := &g_ps_pop
	root := string(p.path[:p.path_len])
	st := ps_apply_item(project_style_get(&g_project_styles, root), item)
	project_style_set(&g_project_styles, root, st)
	if item == PS_ITEM_AUTO do project_style_close(app) // nothing left to pick
}

project_style_click :: proc(app: ^App_State, x, y: f32) {
	p := &g_ps_pop
	for i in 0 ..< PS_ITEM_COUNT {
		if rect_contains(project_style_item_rect(p.rect, i), x, y) {
			ps_commit(app, i)
			return
		}
	}
}

// Next item for an arrow key from `cur` (pure; tested).
project_style_nav :: proc(cur: int, key: Key_Code, col: int) -> int {
	if cur < 0 do return -1
	switch {
	case cur < PS_ITEM_GLYPH0: // colour row
		#partial switch key {
		case .Left:
			return max(0, cur - 1)
		case .Right:
			return min(PS_ITEM_GLYPH0 - 1, cur + 1)
		case .Down:
			c := int(f32(cur) * f32(PS_COLS) / f32(PS_ITEM_GLYPH0) + 0.5)
			return PS_ITEM_GLYPH0 + min(c, PS_COLS - 1)
		}
	case cur < PS_ITEM_AUTO: // glyph grid
		g := cur - PS_ITEM_GLYPH0
		row, c := g / PS_COLS, g % PS_COLS
		#partial switch key {
		case .Left:
			return c > 0 ? cur - 1 : cur
		case .Right:
			return c < PS_COLS - 1 && g + 1 < PS_GLYPH_COUNT ? cur + 1 : cur
		case .Up:
			if row == 0 do return min(PS_ITEM_GLYPH0 - 1, int(f32(c) * f32(PS_ITEM_GLYPH0) / f32(PS_COLS) + 0.5))
			return cur - PS_COLS
		case .Down:
			if g + PS_COLS >= PS_GLYPH_COUNT do return PS_ITEM_AUTO
			return cur + PS_COLS
		}
	case: // Automatic
		if key == .Up {
			last_row := (PS_GLYPH_COUNT - 1) / PS_COLS
			return PS_ITEM_GLYPH0 + min(PS_GLYPH_COUNT - 1, last_row * PS_COLS + col)
		}
	}
	return cur
}

// Keys while the popover is on top: arrows move, Return/Space apply, Esc closes. main.odin calls it
// first in Key_Down.
project_style_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_PROJECT_STYLE do return false
	p := &g_ps_pop
	#partial switch ev.key {
	case .Escape:
		project_style_close(app)
	case .Left, .Right, .Up, .Down:
		app.beh.focus_visible = true
		p.keyboard = true
		if p.hot < 0 {
			st := project_style_get(&g_project_styles, string(p.path[:p.path_len]))
			p.hot = st.icon > 0 ? PS_ITEM_GLYPH0 + int(st.icon) - 1 : PS_ITEM_GLYPH0
		} else {
			p.hot = project_style_nav(p.hot, ev.key, p.col)
		}
		if p.hot >= PS_ITEM_GLYPH0 && p.hot < PS_ITEM_AUTO do p.col = (p.hot - PS_ITEM_GLYPH0) % PS_COLS
	case .Enter, .Space:
		if p.hot >= 0 do ps_commit(app, p.hot)
	case .Tab:
	case:
		if (ev.mods & MOD_CMD) != 0 do return false // shortcuts still work
	}
	return true
}

project_style_popover_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sc: f32) {
	p := &g_ps_pop
	root := string(p.path[:p.path_len])
	if len(root) == 0 do return
	r := p.rect
	pr := rect_scale_center(r, sc)
	ps_glass := glass_enabled()
	ps_tok: Glass_Token
	if ps_glass {
		ps_tok = glass_surface_begin(dl, GLASS_ID_POPOVER, pr, 12.0)
	} else {
		draw_surface(dl, pr, 4, 12.0, th, 2)
	}
	defer if ps_glass do glass_surface_end(dl, ps_tok)
	old := clip_push(dl, pr)
	defer dl.clip = old
	committed := project_style_get(&g_project_styles, root)
	eff := project_style_effective(app, root)
	label := string(p.label[:p.label_n])

	own := skin_own_colors_begin(dl) // the choices show the colors they are (skin_rules.odin)
	defer skin_own_colors_end(dl, own)
	// Background colours: "none" is an empty ring.
	for i in 0 ..< PS_ITEM_GLYPH0 {
		ir := project_style_item_rect(r, i)
		cx, cy := ir.x + ir.w * 0.5, ir.y + ir.h * 0.5
		d: f32 = 16
		sw := Rect{cx - d * 0.5, cy - d * 0.5, d, d}
		sel_sw := int(committed.color) == i
		hov_sw := p.hot == i
		if sel_sw || hov_sw {
			ring := Rect{cx - 11, cy - 11, 22, 22}
			if !skin_draw_swatch_ring(dl, ring, sel_sw, hov_sw, th) {
				draw_rect(dl, ring, {}, 11, sel_sw ? th.text_secondary : th.border_strong, 1.5)
			}
		}
		if i == 0 {
			if !skin_draw_button(dl, sw, d * 0.5, th, .Secondary, hov_sw, false, -1.0) {
				draw_rect(dl, rect_inset(sw, 0.5), {}, d * 0.5, th.text_muted, 1.25)
			}
		} else {
			c := project_style_color(u8(i), th)
			rim := Color{c[0] * 0.52, c[1] * 0.52, c[2] * 0.52, 1.0}
			if !skin_draw_jewel_dot(dl, sw, c, rim, 1.0, th) {
				draw_rect(dl, sw, c, d * 0.5)
			}
		}
		tip_hov(!p.keyboard && p.hot == i, ir, ps_color_name(app.locale, i), "", 900 + i)
	}

	// Glyphs. The cell of the current icon shows it as it will look on the tile.
	for g in 0 ..< PS_GLYPH_COUNT {
		item := PS_ITEM_GLYPH0 + g
		ir := project_style_item_rect(r, item)
		cx, cy := ir.x + ir.w * 0.5, ir.y + ir.h * 0.5
		cell := rect_inset(ir, 2)
		chosen := int(eff.icon) == g + 1
		col := p.hot == item ? th.text : th.text_secondary
		if chosen && eff.color > 0 {
			c := project_style_color(eff.color, th)
			if !skin_draw_tinted_tile(dl, cell, c, 6.0, th, 1.0) {
				draw_rect(dl, cell, c, 7)
			}
			col = Color{1, 1, 1, 1}
		} else if chosen {
			if !skin_draw_selection_row(dl, cell, 7, th) do draw_rect(dl, cell, th.active_fill, 7)
			col = skin_selection_fg(th, true, th.text)
		} else if p.hot == item {
			if !skin_draw_hover_row(dl, cell, 7, th) do draw_rect(dl, cell, th.hover_fill, 7)
		}
		draw_ui_icon(dl, UI_Icon(PS_GLYPH_BASE + i32(g)), cx, cy, 15, col)
	}

	// Automatic: the detected icon or letter, as it would be drawn.
	ar := project_style_item_rect(r, PS_ITEM_AUTO)
	if !skin_draw_groove(dl, r.x + 10, ar.y - 4.5, r.w - 20, th) {
		draw_rect(dl, Rect{r.x + 10, ar.y - 4.5, r.w - 20, 1}, th.border)
	}
	auto_hot := p.hot == PS_ITEM_AUTO
	if auto_hot {
		if !skin_draw_menu_row(dl, ar, th, true, 8.0) do draw_rect(dl, ar, th.hover_fill, 8.0)
	}
	mid := ar.y + ar.h * 0.5
	if !draw_project_icon_auto(dl, root, ar.x + 12, mid, 14, th) {
		tr_ := Rect{ar.x + 5, mid - 7, 14, 14}
		lb: [8]u8
		l := project_style_letter(label, &lb)
		if !skin_draw_folder_badge(dl, tr_, l, th, 1.0) {
			fill := th.text
			fill[3] = th.dark ? 0.10 : 0.08
			draw_rect(dl, tr_, fill, 4.0)
			lw := measure_text(l, 8.5, .Semibold)
			draw_text_centered_y(dl, l, ar.x + 12 - lw * 0.5, tr_, 8.5, th.text_secondary, .Semibold)
		}
	}
	auto_on := committed == {}
	auto_fg := skin_selection_fg(th, auto_hot, (auto_on || auto_hot) ? th.text : th.text_secondary)
	draw_text_ellipsized(dl, ps_str(app.locale, .Automatic), ar.x + 27, ar, ar.w - 52, 12.5, auto_fg, .Regular)
	if auto_on do draw_ui_icon(dl, .Check, ar.x + ar.w - 14, mid, 11.5, skin_selection_fg(th, auto_hot, th.text_secondary))
}

// ── Copy (kept here so the shared i18n table needs no new keys) ──────────────

PS_Str :: enum {
	Change_Icon,
	Automatic,
}

ps_str :: proc(loc: Locale, s: PS_Str) -> string {
	switch s {
	case .Change_Icon:
		switch loc {
		case .EN: return "Change icon"
		case .ES: return "Cambiar icono"
		case .ZH: return "更改图标"
		case .JA: return "アイコンを変更"
		case .KO: return "아이콘 변경"
		}
	case .Automatic:
		switch loc {
		case .EN: return "Automatic"
		case .ES: return "Automático"
		case .ZH: return "自动"
		case .JA: return "自動"
		case .KO: return "자동"
		}
	}
	return ""
}

ps_color_name :: proc(loc: Locale, i: int) -> string {
	EN := [?]string{"No colour", "Gray", "Red", "Orange", "Yellow", "Green", "Teal", "Blue", "Indigo", "Purple", "Pink"}
	ES := [?]string{"Sin color", "Gris", "Rojo", "Naranja", "Amarillo", "Verde", "Verde azulado", "Azul", "Índigo", "Morado", "Rosa"}
	ZH := [?]string{"无颜色", "灰色", "红色", "橙色", "黄色", "绿色", "青色", "蓝色", "靛蓝", "紫色", "粉色"}
	JA := [?]string{"色なし", "グレー", "レッド", "オレンジ", "イエロー", "グリーン", "ティール", "ブルー", "インディゴ", "パープル", "ピンク"}
	KO := [?]string{"색상 없음", "회색", "빨간색", "주황색", "노란색", "초록색", "청록색", "파란색", "남색", "보라색", "분홍색"}
	if i < 0 || i >= len(EN) do return ""
	switch loc {
	case .ES: return ES[i]
	case .ZH: return ZH[i]
	case .JA: return JA[i]
	case .KO: return KO[i]
	case .EN:
	}
	return EN[i]
}
