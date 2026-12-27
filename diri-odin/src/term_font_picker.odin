package diri

import "core:fmt"
import "core:math"
import "core:strings"

// Settings › Appearance › Terminal font: compact size stepper + searchable font picker popover.
// When the search box is empty the list shows System followed by installed monospace and Nerd Fonts;
// typing searches every installed font family so custom fonts without isFixedPitch are always reachable.

ID_TERM_FONT_MENU   :: Widget_Id(124)
ID_TERM_FONT_FILTER :: Widget_Id(192)

TFP_W          :: f32(280)
TFP_ROW_H      :: f32(30)
TFP_HEAD_H     :: f32(45)
TFP_LIST_ROWS  :: f32(8)
TFP_PAD        :: f32(6)
TFP_STEPPER_W  :: f32(84)
TFP_STEPPER_GAP :: f32(8)
TFP_MAX_ROWS   :: 512

Tfp_Str :: enum u8 {
	Title,
	Code_Title,
	System,
	Search,
	No_Matches,
	Smaller,
	Larger,
}

TFP_STRINGS := [Locale][Tfp_Str]string{
	.EN = {
		.Title      = "Terminal font",
		.Code_Title = "Code font",
		.System     = "System",
		.Search     = "Search fonts",
		.No_Matches = "No matching fonts",
		.Smaller    = "Smaller font",
		.Larger     = "Larger font",
	},
	.ES = {
		.Title      = "Fuente de terminal",
		.Code_Title = "Fuente de código",
		.System     = "Sistema",
		.Search     = "Buscar fuentes",
		.No_Matches = "Sin fuentes coincidentes",
		.Smaller    = "Fuente más pequeña",
		.Larger     = "Fuente más grande",
	},
	.ZH = {
		.Title      = "终端字体",
		.Code_Title = "代码字体",
		.System     = "系统默认",
		.Search     = "搜索字体",
		.No_Matches = "没有匹配的字体",
		.Smaller    = "减小字号",
		.Larger     = "增大字号",
	},
	.JA = {
		.Title      = "ターミナルフォント",
		.Code_Title = "コードフォント",
		.System     = "システム",
		.Search     = "フォントを検索",
		.No_Matches = "一致するフォントがありません",
		.Smaller    = "文字を小さく",
		.Larger     = "文字を大きく",
	},
	.KO = {
		.Title      = "터미널 글꼴",
		.Code_Title = "코드 글꼴",
		.System     = "시스템",
		.Search     = "글꼴 검색",
		.No_Matches = "일치하는 글꼴 없음",
		.Smaller    = "글꼴 작게",
		.Larger     = "글꼴 크게",
	},
}

tfp_tr :: proc(loc: Locale, id: Tfp_Str) -> string {
	return TFP_STRINGS[loc][id]
}

Tfp_Font :: struct {
	name: string, // slice into g_tfp.raw_buf
	mono: bool,
}

Tfp_Row :: struct {
	is_system: bool,
	font_idx:  int,    // index into g_tfp.fonts, or -1 for System / custom uninstalled
	custom:    string, // non-empty only when the saved font isn't in g_tfp.fonts
}

Tfp_Target :: enum u8 {
	Terminal = 0,
	Code     = 1,
}

Term_Font_Picker :: struct {
	target:    Tfp_Target,
	loaded:    bool,
	raw_buf:   []u8,
	raw_len:   int,
	fonts:     [dynamic]Tfp_Font,
	field:     Text_Field,
	trigger:   Rect,
	vw, vh:    f32,
	rows:      [TFP_MAX_ROWS]Tfp_Row,
	row_count: int,
	q_buf:     [128]u8,
	q_len:     int,
	scroll:    f32,
	// Hit rects for the size stepper beside the font select trigger.
	minus_r:   Rect,
	plus_r:    Rect,
}

g_tfp: Term_Font_Picker

tfp_is_open :: proc(app: ^App_State) -> bool {
	return behavior_is_open(&app.beh, ID_TERM_FONT_MENU)
}

tfp_stepper_rects :: proc(sr: Rect) -> (box, minus, plus: Rect) {
	box = Rect{sr.x - TFP_STEPPER_GAP - TFP_STEPPER_W, sr.y, TFP_STEPPER_W, sr.h}
	minus = Rect{box.x + 2, box.y + 2, 26, box.h - 4}
	plus = Rect{box.x + box.w - 28, box.y + 2, 26, box.h - 4}
	return
}

tfp_parse_raw :: proc(p: ^Term_Font_Picker, data: []u8) {
	clear(&p.fonts)
	s := string(data)
	for len(s) > 0 {
		nl := strings.index_byte(s, '\n')
		line: string
		if nl >= 0 {
			line = s[:nl]
			s = s[nl + 1:]
		} else {
			line = s
			s = ""
		}
		if len(line) < 3 || line[1] != '\t' do continue
		mono := line[0] == 'M'
		name := line[2:]
		if len(name) == 0 do continue
		append(&p.fonts, Tfp_Font{name = name, mono = mono})
	}
	p.loaded = true
}

tfp_ensure_loaded :: proc() {
	if g_tfp.loaded do return
	if g_tfp.raw_buf == nil {
		g_tfp.raw_buf = make([]u8, 65536)
	}
	n := diri_os_list_fonts(raw_data(g_tfp.raw_buf), i32(len(g_tfp.raw_buf)))
	g_tfp.raw_len = clamp(int(n), 0, len(g_tfp.raw_buf))
	tfp_parse_raw(&g_tfp, g_tfp.raw_buf[:g_tfp.raw_len])
}

// Replaces the font catalog from a raw "M\tName\nP\tOther\n" buffer (used by tests).
tfp_set_test_catalog :: proc(raw: string) {
	if g_tfp.raw_buf != nil {
		delete(g_tfp.raw_buf)
		g_tfp.raw_buf = nil
	}
	g_tfp.raw_buf = make([]u8, max(1, len(raw)))
	g_tfp.raw_len = copy(g_tfp.raw_buf, raw)
	tfp_parse_raw(&g_tfp, g_tfp.raw_buf[:g_tfp.raw_len])
}

tfp_reset_catalog :: proc() {
	delete(g_tfp.fonts)
	g_tfp.fonts = nil
	if g_tfp.raw_buf != nil {
		delete(g_tfp.raw_buf)
		g_tfp.raw_buf = nil
	}
	field_clear(&g_tfp.field)
	g_tfp.q_len = 0
	g_tfp.row_count = 0
	g_tfp.raw_len = 0
	g_tfp.loaded = false
	g_tfp.target = .Terminal
}

@(private = "file")
tfp_query :: proc() -> string {
	return strings.trim_space(field_str(&g_tfp.field))
}

@(private = "file")
tfp_ci_contains :: proc(haystack, needle: string) -> (matched: bool, prefix: bool) {
	if len(needle) == 0 do return true, true
	if len(needle) > len(haystack) do return false, false
	to_lower :: #force_inline proc(c: u8) -> u8 { return (c >= 'A' && c <= 'Z') ? c + 32 : c }
	for i in 0 ..= len(haystack) - len(needle) {
		ok := true
		for j in 0 ..< len(needle) {
			if to_lower(haystack[i + j]) != to_lower(needle[j]) {
				ok = false
				break
			}
		}
		if ok do return true, i == 0
	}
	return false, false
}

@(private = "file")
tfp_row_label :: proc(r: Tfp_Row, loc: Locale) -> string {
	if r.is_system do return tfp_tr(loc, .System)
	if r.font_idx >= 0 && r.font_idx < len(g_tfp.fonts) do return g_tfp.fonts[r.font_idx].name
	return r.custom
}

@(private = "file")
tfp_row_value :: proc(r: Tfp_Row) -> string {
	if r.is_system do return ""
	if r.font_idx >= 0 && r.font_idx < len(g_tfp.fonts) do return g_tfp.fonts[r.font_idx].name
	return r.custom
}

@(private = "file")
tfp_current_family :: proc() -> string {
	return g_tfp.target == .Code ? code_font_family() : term_font_family()
}

@(private = "file")
tfp_row_is_current :: proc(r: Tfp_Row) -> bool {
	cur := tfp_current_family()
	if r.is_system do return len(cur) == 0
	return strings.equal_fold(tfp_row_value(r), cur)
}

@(private = "file")
tfp_append_row :: proc(r: Tfp_Row) {
	if g_tfp.row_count >= TFP_MAX_ROWS do return
	g_tfp.rows[g_tfp.row_count] = r
	g_tfp.row_count += 1
}

tfp_build :: proc(loc: Locale) {
	tfp_ensure_loaded()
	q := tfp_query()
	g_tfp.q_len = copy(g_tfp.q_buf[:], q)
	g_tfp.row_count = 0
	cur := tfp_current_family()

	if len(q) == 0 {
		tfp_append_row(Tfp_Row{is_system = true, font_idx = -1})
		cur_in_mono := len(cur) == 0
		cur_idx := -1
		for f, fi in g_tfp.fonts {
			if strings.equal_fold(f.name, cur) {
				cur_idx = fi
				if f.mono do cur_in_mono = true
			}
		}
		if !cur_in_mono {
			if cur_idx >= 0 {
				tfp_append_row(Tfp_Row{font_idx = cur_idx})
			} else {
				tfp_append_row(Tfp_Row{font_idx = -1, custom = cur})
			}
		}
		for f, fi in g_tfp.fonts {
			if f.mono do tfp_append_row(Tfp_Row{font_idx = fi})
		}
		return
	}

	// Non-empty query: rank System + monospace prefix, monospace substring, other prefix, other substring.
	sys_label := tfp_tr(loc, .System)
	sys_m, sys_p := tfp_ci_contains(sys_label, q)
	if !sys_m {
		sys_m, sys_p = tfp_ci_contains("system", q)
	}
	if !sys_m {
		sys_m, sys_p = tfp_ci_contains("sf mono", q)
	}
	if sys_m && sys_p do tfp_append_row(Tfp_Row{is_system = true, font_idx = -1})

	for pass in 0 ..< 4 {
		want_mono := pass < 2
		want_prefix := (pass % 2) == 0
		for f, fi in g_tfp.fonts {
			if f.mono != want_mono do continue
			m, pref := tfp_ci_contains(f.name, q)
			if !m || pref != want_prefix do continue
			tfp_append_row(Tfp_Row{font_idx = fi})
		}
		if pass == 0 && sys_m && !sys_p {
			tfp_append_row(Tfp_Row{is_system = true, font_idx = -1})
		}
	}
}

// ── Layout ───────────────────────────────────────────────────────────────────

@(private = "file")
tfp_content_h :: proc() -> f32 {
	return f32(max(1, g_tfp.row_count)) * TFP_ROW_H
}

// Right-aligned to the trigger; opens above when near the bottom of the dialog, keeping the
// search field anchored at a stable position while typing filters the list.
tfp_popup_rect :: proc() -> Rect {
	w := min(TFP_W, g_tfp.vw - 20)
	chrome := TFP_HEAD_H + TFP_PAD * 2
	full := min(chrome + TFP_LIST_ROWS * TFP_ROW_H, g_tfp.vh - 20)
	x := g_tfp.trigger.x + g_tfp.trigger.w - w
	x = clamp(x, 10, max(10, g_tfp.vw - 10 - w))
	below := g_tfp.vh - 10 - (g_tfp.trigger.y + g_tfp.trigger.h + 6)
	if below >= full {
		h := min(full, chrome + tfp_content_h())
		return Rect{x, g_tfp.trigger.y + g_tfp.trigger.h + 6, w, h}
	}
	above_h := min(full, g_tfp.trigger.y - 6 - 10)
	if above_h >= chrome + 3 * TFP_ROW_H {
		return Rect{x, g_tfp.trigger.y - 6 - above_h, w, above_h}
	}
	y := max(f32(10), g_tfp.vh - 10 - full)
	return Rect{x, y, w, full}
}

tfp_list_rect :: proc() -> Rect {
	p := tfp_popup_rect()
	return Rect{p.x, p.y + TFP_HEAD_H + TFP_PAD, p.w, max(0, p.h - TFP_HEAD_H - TFP_PAD * 2)}
}

tfp_field_rect :: proc() -> Rect {
	p := tfp_popup_rect()
	return Rect{p.x + 34, p.y + 5, p.w - 46, 34}
}

tfp_row_rect :: proc(i: int) -> Rect {
	l := tfp_list_rect()
	return Rect{l.x + TFP_PAD, l.y + f32(i) * TFP_ROW_H - g_tfp.scroll + 1, l.w - TFP_PAD * 2, TFP_ROW_H - 2}
}

@(private = "file")
tfp_row_at :: proc(x, y: f32) -> int {
	if !rect_contains(tfp_list_rect(), x, y) do return -1
	for i in 0 ..< g_tfp.row_count do if rect_contains(tfp_row_rect(i), x, y) do return i
	return -1
}

@(private = "file")
tfp_scroll_max :: proc() -> f32 {
	return max(0, tfp_content_h() - tfp_list_rect().h)
}

tfp_follow :: proc(i: int) {
	if i >= 0 && i < g_tfp.row_count {
		h := tfp_list_rect().h
		y := f32(i) * TFP_ROW_H
		if y < g_tfp.scroll do g_tfp.scroll = y
		if y + TFP_ROW_H > g_tfp.scroll + h do g_tfp.scroll = y + TFP_ROW_H - h
	}
	g_tfp.scroll = clamp(g_tfp.scroll, 0, tfp_scroll_max())
}

// ── Lifecycle & input ────────────────────────────────────────────────────────

tfp_open :: proc(app: ^App_State, trigger: Rect, vw, vh: f32, target: Tfp_Target = .Terminal) {
	if tfp_is_open(app) {
		if g_tfp.target == target do return
		behavior_dismiss_top(&app.beh)
	}
	g_tfp.target = target
	field_clear(&g_tfp.field)
	g_tfp.q_len = 0
	g_tfp.scroll = 0
	g_tfp.trigger, g_tfp.vw, g_tfp.vh = trigger, vw, vh
	tfp_build(app.locale)
	cur := 0
	for i in 0 ..< g_tfp.row_count do if tfp_row_is_current(g_tfp.rows[i]) { cur = i; break }
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_TERM_FONT_MENU, kind = .Dropdown,
		bounds = tfp_popup_rect(), trigger_bounds = trigger,
		initial_focus_id = ID_TERM_FONT_FILTER, restore_focus_id = ID_SETTINGS_CLOSE,
		roving_count = i32(g_tfp.row_count), roving_index = i32(cur),
	}) {
		trigger_overlay_entrance(app)
	}
	tfp_follow(cur)
}

tfp_frame :: proc(app: ^App_State, trigger: Rect, vw, vh: f32) {
	g_tfp.vw, g_tfp.vh = vw, vh
	if !tfp_is_open(app) do return
	if trigger.w > 0 do g_tfp.trigger = trigger
	tfp_sync(app)
}

tfp_sync :: proc(app: ^App_State) {
	if !tfp_is_open(app) do return
	typed := string(g_tfp.q_buf[:g_tfp.q_len]) != tfp_query()
	if !typed {
		behavior_set_overlay_bounds(&app.beh, ID_TERM_FONT_MENU, tfp_popup_rect())
		return
	}
	tfp_build(app.locale)
	g_tfp.scroll = 0
	want := g_tfp.row_count > 0 ? 0 : -1
	behavior_set_roving_count(&app.beh, ID_TERM_FONT_MENU, i32(g_tfp.row_count))
	behavior_set_roving_index(&app.beh, ID_TERM_FONT_MENU, i32(want))
	behavior_set_overlay_bounds(&app.beh, ID_TERM_FONT_MENU, tfp_popup_rect())
	tfp_follow(want)
}

tfp_field_event :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_TERM_FONT_MENU do return false
	_ = field_handle_event(&g_tfp.field, ev)
	tfp_sync(app)
	return true
}

tfp_hover :: proc(app: ^App_State, x, y: f32) {
	if i := tfp_row_at(x, y); i >= 0 do behavior_set_roving_index(&app.beh, ID_TERM_FONT_MENU, i32(i))
}

tfp_wheel :: proc(app: ^App_State, x, y, dy: f32) {
	g_tfp.scroll = clamp(g_tfp.scroll - dy, 0, tfp_scroll_max())
	tfp_hover(app, x, y)
}

tfp_click :: proc(app: ^App_State, x, y: f32) {
	tfp_sync(app)
	if !rect_contains(tfp_popup_rect(), x, y) {
		behavior_dismiss_top(&app.beh)
		return
	}
	i := tfp_row_at(x, y)
	if i < 0 do return
	behavior_dismiss_top(&app.beh)
	tfp_confirm(app, i)
}

tfp_confirm :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= g_tfp.row_count do return
	val := tfp_row_value(g_tfp.rows[i])
	if g_tfp.target == .Code {
		code_font_set_family(val)
	} else {
		term_font_set_family(val)
	}
	persist_prefs_to_daemon(app)
}

// ── Settings row control & popover drawing ───────────────────────────────────

tfp_row_draw :: proc(dl: ^Draw_List, app: ^App_State, sr: Rect, th: ^Theme, mx, my: f32, live: bool) {
	box, minus_r, plus_r := tfp_stepper_rects(sr)
	g_tfp.minus_r, g_tfp.plus_r = minus_r, plus_r
	cur_pt := int(math.round(g_term_font_pt))
	can_dec := cur_pt > int(TERM_FONT_MIN_PT)
	can_inc := cur_pt < int(TERM_FONT_MAX_PT)
	m_hov := live && can_dec && rect_contains(minus_r, mx, my)
	p_hov := live && can_inc && rect_contains(plus_r, mx, my)
	box_hov := live && rect_contains(box, mx, my)

	if !skin_draw_button(dl, box, box.h * 0.5, th, .Secondary, box_hov, false, -1.0) {
		draw_rect(dl, box, Color{0, 0, 0, 0}, box.h * 0.5, box_hov ? th.border_strong : th.border, 1.0)
	}
	if m_hov do draw_rect(dl, minus_r, th.hover_fill, minus_r.h * 0.5)
	if p_hov do draw_rect(dl, plus_r, th.hover_fill, plus_r.h * 0.5)

	m_col := can_dec ? (m_hov ? th.text : th.text_secondary) : th.text_muted
	if !can_dec do m_col[3] *= 0.45
	p_col := can_inc ? (p_hov ? th.text : th.text_secondary) : th.text_muted
	if !can_inc do p_col[3] *= 0.45

	// Minus & plus marks centered in their circular buttons.
	draw_rect(dl, Rect{minus_r.x + 9, minus_r.y + minus_r.h * 0.5 - 0.65, 8, 1.3}, m_col, 0.65)
	draw_plus_icon(dl, plus_r.x + plus_r.w * 0.5, plus_r.y + plus_r.h * 0.5, p_col, 3.8)
	buf: [8]u8
	pt_str := fmt.bprintf(buf[:], "%d", cur_pt)
	draw_text_center(dl, pt_str, Rect{minus_r.x + minus_r.w, box.y, plus_r.x - (minus_r.x + minus_r.w), box.h}, 12.5, th.text, .Tabular)
	tip(minus_r, tfp_tr(app.locale, .Smaller), "", 9510, !live || !can_dec)
	tip(plus_r, tfp_tr(app.locale, .Larger), "", 9511, !live || !can_inc)

	val := term_font_family()
	if len(val) == 0 do val = tfp_tr(app.locale, .System)
	r_open := tfp_is_open(app) && g_tfp.target == .Terminal
	s_hov := live && rect_contains(sr, mx, my)
	draw_ff_select_trigger(dl, sr, val, r_open, s_hov, false, th)
}

tfp_code_row_draw :: proc(dl: ^Draw_List, app: ^App_State, sr: Rect, th: ^Theme, mx, my: f32, live: bool) {
	val := code_font_family()
	if len(val) == 0 do val = tfp_tr(app.locale, .System)
	r_open := tfp_is_open(app) && g_tfp.target == .Code
	s_hov := live && rect_contains(sr, mx, my)
	draw_ff_select_trigger(dl, sr, val, r_open, s_hov, false, th)
}

tfp_code_row_click :: proc(app: ^App_State, sr: Rect, x, y, vw, vh: f32) -> bool {
	if rect_contains(sr, x, y) {
		tfp_open(app, sr, vw, vh, .Code)
		return true
	}
	return false
}

tfp_row_click :: proc(app: ^App_State, sr: Rect, x, y, vw, vh: f32) -> bool {
	_, minus_r, plus_r := tfp_stepper_rects(sr)
	if rect_contains(minus_r, x, y) {
		next := clamp(math.round(g_term_font_pt) - 1.0, TERM_FONT_MIN_PT, TERM_FONT_MAX_PT)
		if next != g_term_font_pt {
			term_font_set(next)
			persist_prefs_to_daemon(app)
			diri_os_request_render()
		}
		return true
	}
	if rect_contains(plus_r, x, y) {
		next := clamp(math.round(g_term_font_pt) + 1.0, TERM_FONT_MIN_PT, TERM_FONT_MAX_PT)
		if next != g_term_font_pt {
			term_font_set(next)
			persist_prefs_to_daemon(app)
			diri_os_request_render()
		}
		return true
	}
	if rect_contains(sr, x, y) {
		tfp_open(app, sr, vw, vh)
		return true
	}
	return false
}

tfp_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, roving: int, sc: f32, out_ime_rect: ^[4]f32) {
	pr := tfp_popup_rect()
	sr := rect_scale_center(pr, sc)
	menu_rad := skin_surface_radius(th, 4, 12.0)
	tf_glass := glass_enabled()
	tf_tok: Glass_Token
	if tf_glass {
		tf_tok = glass_surface_begin(dl, GLASS_ID_POPOVER, sr, menu_rad)
	} else {
		draw_surface(dl, sr, 4, 12.0, th, 2)
		fill := surface_color(th, 4)
		fill.a = 1
		bdr := theme_skin(th).id != .Default ? th.border_strong : th.border
		draw_rect(dl, sr, fill, menu_rad, bdr, 1.0)
	}
	defer if tf_glass do glass_surface_end(dl, tf_tok)
	old := clip_push(dl, sr)
	defer dl.clip = old

	fr := tfp_field_rect()
	if theme_skin(th).input_style != .Flat {
		_ = skin_draw_input_well(dl, Rect{pr.x + 8, pr.y + 8, pr.w - 16, TFP_HEAD_H - 16}, 2.0, th, app.beh.focused_id == ID_TERM_FONT_FILTER)
	}
	draw_ui_icon(dl, .Search_Md, pr.x + 20, fr.y + fr.h * 0.5, 13.0, th.text_muted)
	draw_ff_text_input(dl, fr, &g_tfp.field, tfp_tr(app.locale, .Search), app.beh.focused_id == ID_TERM_FONT_FILTER, th, out_ime_rect, 0, true)
	draw_rect(dl, Rect{pr.x, pr.y + TFP_HEAD_H - 1, pr.w, 1}, th.border)

	lr := tfp_list_rect()
	if g_tfp.row_count == 0 {
		er := Rect{lr.x + 16, lr.y, max(0, lr.w - 32), TFP_ROW_H}
		draw_text_ellipsized(dl, tfp_tr(app.locale, .No_Matches), er.x, er, er.w, 12.5, th.text_muted, .Regular)
		return
	}
	list_old := clip_push(dl, lr)
	fade := scroll_fade_push(dl, lr, g_tfp.scroll, tfp_content_h())
	i0 := clamp(int(g_tfp.scroll / TFP_ROW_H), 0, g_tfp.row_count)
	i1 := min(g_tfp.row_count, i0 + int(math.ceil(lr.h / TFP_ROW_H)) + 1)
	for i in i0 ..< i1 {
		row := g_tfp.rows[i]
		ir := tfp_row_rect(i)
		on := i == roving
		cur := tfp_row_is_current(row)
		if on {
			if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}
		label := tfp_row_label(row, app.locale)
		col := on ? skin_selection_fg(th, true, th.text) : (cur ? th.text : th.text_secondary)
		avail := max(0, ir.w - (cur ? f32(34) : f32(20)))
		draw_text_ellipsized(dl, label, ir.x + 10, ir, avail, 12.5, col, .Regular)
		if cur do draw_check_icon(dl, ir.x + ir.w - 14.0, ir.y + ir.h * 0.5, on ? skin_selection_fg(th, true, th.text_secondary) : th.text_secondary)
	}
	dl.fade = fade
	dl.clip = list_old
}
