package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER PANEL POLISH
// - Element picker & region annotation -> composer context chip + crop image
// - Viewport presets (Fill / Mobile 390x844 / Tablet 768x1024 + Rotate)
// - Floating preview over hosting chat (dock/float/collapse/resize + overlay gating)
// - Safe dev server stop validation (never kills PID <= 1, self, or other users)
// ═════════════════════════════════════════════════════════════════════════════

// ── Viewport Presets ─────────────────────────────────────────────────────────

Browser_Viewport_Preset :: enum u8 {
	Fill   = 0,
	Mobile = 1,
	Tablet = 2,
}

BROWSER_VP_MOBILE_W :: f32(390.0)
BROWSER_VP_MOBILE_H :: f32(844.0)
BROWSER_VP_TABLET_W :: f32(768.0)
BROWSER_VP_TABLET_H :: f32(1024.0)

browser_viewport_dims :: proc(preset: Browser_Viewport_Preset, landscape: bool) -> (w, h: f32) {
	switch preset {
	case .Fill:
		return 0, 0
	case .Mobile:
		return landscape ? BROWSER_VP_MOBILE_H : BROWSER_VP_MOBILE_W, landscape ? BROWSER_VP_MOBILE_W : BROWSER_VP_MOBILE_H
	case .Tablet:
		return landscape ? BROWSER_VP_TABLET_H : BROWSER_VP_TABLET_W, landscape ? BROWSER_VP_TABLET_W : BROWSER_VP_TABLET_H
	}
	return 0, 0
}

// Computes the centered WKWebView frame inside `avail` for the active viewport preset.
// Clamps cleanly when the pane is smaller than the preset dimensions.
browser_compute_viewport_rect :: proc(
	avail: Rect,
	preset: Browser_Viewport_Preset,
	landscape: bool,
) -> (frame: Rect, target_w, target_h: f32, framed: bool) {
	if preset == .Fill || avail.w <= 2.0 || avail.h <= 2.0 {
		return avail, avail.w, avail.h, false
	}
	tw, th := browser_viewport_dims(preset, landscape)
	pad := min(f32(16.0), min(avail.w, avail.h) * 0.06)
	pad_b := (avail.h >= 240.0) ? max(pad, f32(28.0)) : pad
	max_w := max(1.0, avail.w - pad * 2.0)
	max_h := max(1.0, avail.h - pad - pad_b)
	w := min(tw, max_w)
	h := min(th, max_h)
	x := math.round(avail.x + (avail.w - w) * 0.5)
	y := math.round(avail.y + pad + (max_h - h) * 0.5)
	return Rect{x, y, math.round(w), math.round(h)}, tw, th, true
}

browser_viewport_icon :: proc(preset: Browser_Viewport_Preset) -> UI_Icon {
	switch preset {
	case .Fill:   return .Viewport_Fill
	case .Mobile: return .Viewport_Mobile
	case .Tablet: return .Viewport_Tablet
	}
	return .Viewport_Fill
}

browser_viewport_dim_label :: proc(preset: Browser_Viewport_Preset, landscape: bool, buf: []u8) -> string {
	w, h := browser_viewport_dims(preset, landscape)
	if w <= 0 || h <= 0 do return ""
	return fmt.bprintf(buf, "%d × %d", int(w), int(h))
}

// Draws the subtle recessed backdrop + hairline border around a Mobile/Tablet framed viewport.
// Zero fake phone bezel or notch decoration: just clean framing and quiet dimensions if space allows.
browser_draw_viewport_frame :: proc(
	dl: ^Draw_List,
	avail, frame: Rect,
	preset: Browser_Viewport_Preset,
	landscape: bool,
	th: ^Theme,
	sm: Size_Metrics,
) {
	if preset == .Fill || avail.w <= 2.0 || avail.h <= 2.0 do return
	draw_rect(dl, avail, surface_color(th, 0), 0)
	// Crisp 1pt hairline border outside the WKWebView frame
	outer := Rect{frame.x - 1.0, frame.y - 1.0, frame.w + 2.0, frame.h + 2.0}
	draw_rect(dl, outer, surface_color(th, 1), 4.0, th.border_strong, 1.0)
	// Quiet dimension label only when vertical margin leaves clear breathing room
	bottom_space := (avail.y + avail.h) - (outer.y + outer.h)
	if bottom_space >= 20.0 {
		dbuf: [32]u8
		lbl := browser_viewport_dim_label(preset, landscape, dbuf[:])
		if len(lbl) > 0 {
			lr := Rect{avail.x, outer.y + outer.h + 2.0, avail.w, min(18.0, bottom_space - 2.0)}
			draw_text_center(dl, lbl, lr, sm.micro_pt, th.text_muted, .Tabular)
		}
	}
}

// ── Viewport Dropdown Menu (ID_BROWSER_VIEWPORT_MENU) ────────────────────────

Browser_Vp_Menu_State :: struct {
	anchor_r: Rect,
	popup_r:  Rect,
	slot:     int, // index in app.browsers
}

g_browser_vp_menu: Browser_Vp_Menu_State

BROWSER_VP_MENU_W :: f32(212.0)
BROWSER_VP_ROW_H  :: f32(30.0)

browser_vp_menu_row_count :: proc(bt: ^Browser_Tab_State) -> int {
	if bt != nil && bt.vp_preset != .Fill do return 4 // Fill, Mobile, Tablet, Rotate
	return 3 // Fill, Mobile, Tablet
}

browser_vp_menu_open :: proc(app: ^App_State, bt: ^Browser_Tab_State, anchor: Rect, win_w, win_h: f32) {
	if app == nil || bt == nil do return
	slot := browser_slot_index(app, bt)
	if slot < 0 do return
	rows := browser_vp_menu_row_count(bt)
	h := f32(rows) * BROWSER_VP_ROW_H + 12.0 + (rows == 4 ? 7.0 : 0.0)
	pr := anchor_popup(anchor, BROWSER_VP_MENU_W, h, win_w, win_h)
	g_browser_vp_menu = Browser_Vp_Menu_State{
		anchor_r = anchor,
		popup_r  = pr,
		slot     = slot,
	}
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id             = ID_BROWSER_VIEWPORT_MENU,
		kind           = .Dropdown,
		bounds         = pr,
		trigger_bounds = anchor,
		roving_count   = i32(rows),
		roving_index   = i32(bt.vp_preset),
	}) {
		trigger_overlay_entrance(app)
	}
}

browser_vp_menu_row_rect :: proc(pr: Rect, row_i: int) -> Rect {
	y := pr.y + 6.0 + f32(row_i) * BROWSER_VP_ROW_H
	if row_i == 3 do y += 7.0 // subtle divider before Rotate
	return Rect{pr.x + 6.0, y, pr.w - 12.0, 28.0}
}

browser_vp_menu_apply_row :: proc(app: ^App_State, row_i: int) {
	if app == nil do return
	slot := g_browser_vp_menu.slot
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS || !app.browser_used[slot] do return
	bt := &app.browsers[slot]
	switch row_i {
	case 0:
		bt.vp_preset = .Fill
		bt.vp_landscape = false
	case 1:
		bt.vp_preset = .Mobile
	case 2:
		bt.vp_preset = .Tablet
	case 3:
		if bt.vp_preset != .Fill {
			bt.vp_landscape = !bt.vp_landscape
		}
	}
}

browser_vp_menu_draw :: proc(dl: ^Draw_List, app: ^App_State, roving: int, sc: f32, th: ^Theme) {
	slot := g_browser_vp_menu.slot
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS || !app.browser_used[slot] do return
	bt := &app.browsers[slot]
	pr := g_browser_vp_menu.popup_r
	spr := rect_scale_center(pr, sc)
	draw_surface(dl, spr, 4, 12.0, th, 2)
	old := clip_push(dl, spr)
	defer dl.clip = old

	rows := browser_vp_menu_row_count(bt)
	for i in 0 ..< rows {
		if i == 3 {
			div_y := pr.y + 6.0 + 3.0 * BROWSER_VP_ROW_H + 3.0
			draw_rect(dl, Rect{pr.x + 12.0, div_y, pr.w - 24.0, 1.0}, th.border)
		}
		ir := browser_vp_menu_row_rect(pr, i)
		rov := roving == i
		if rov do draw_rect(dl, ir, th.hover_fill, 8.0)

		label := ""
		dim_s := ""
		dbuf: [32]u8
		icon := UI_Icon.Viewport_Fill
		checked := false
		switch i {
		case 0:
			label = "Fill"
			icon = .Viewport_Fill
			checked = bt.vp_preset == .Fill
		case 1:
			label = "Mobile"
			icon = .Viewport_Mobile
			checked = bt.vp_preset == .Mobile
			dim_s = browser_viewport_dim_label(.Mobile, bt.vp_preset == .Mobile && bt.vp_landscape, dbuf[:])
		case 2:
			label = "Tablet"
			icon = .Viewport_Tablet
			checked = bt.vp_preset == .Tablet
			dim_s = browser_viewport_dim_label(.Tablet, bt.vp_preset == .Tablet && bt.vp_landscape, dbuf[:])
		case 3:
			label = "Rotate"
			icon = .Rotate_Cw
			dim_s = browser_viewport_dim_label(bt.vp_preset, !bt.vp_landscape, dbuf[:])
		}

		ic := (rov || checked) ? th.text : th.text_muted
		draw_ui_icon(dl, icon, ir.x + 15.0, ir.y + 14.0, 13.0, ic)
		right_pad: f32 = 26.0 // reserve fixed checkmark gutter so every dimension column aligns cleanly
		dim_w := len(dim_s) > 0 ? measure_text(dim_s, 11.0, .Tabular) + 8.0 : 0.0
		draw_text_ellipsized(dl, label, ir.x + 30.0, ir, max(20.0, ir.w - 36.0 - right_pad - dim_w), 12.5, (rov || checked) ? th.text : th.text_secondary, .Regular)
		if len(dim_s) > 0 {
			draw_text_right(dl, dim_s, ir, right_pad, 11.0, th.text_muted, .Tabular)
		}
		if checked {
			draw_ui_icon(dl, .Check, ir.x + ir.w - 13.0, ir.y + 14.0, 12.0, th.text)
		}
	}
}

browser_vp_menu_hover :: proc(app: ^App_State, mx, my: f32) {
	slot := g_browser_vp_menu.slot
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS || !app.browser_used[slot] do return
	rows := browser_vp_menu_row_count(&app.browsers[slot])
	for i in 0 ..< rows {
		if rect_contains(browser_vp_menu_row_rect(g_browser_vp_menu.popup_r, i), mx, my) {
			behavior_set_roving_index(&app.beh, ID_BROWSER_VIEWPORT_MENU, i32(i))
			return
		}
	}
}

browser_vp_menu_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	slot := g_browser_vp_menu.slot
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS || !app.browser_used[slot] do return false
	rows := browser_vp_menu_row_count(&app.browsers[slot])
	for i in 0 ..< rows {
		if rect_contains(browser_vp_menu_row_rect(g_browser_vp_menu.popup_r, i), mx, my) {
			browser_vp_menu_apply_row(app, i)
			behavior_dismiss_top(&app.beh)
			return true
		}
	}
	return false
}

// ── Element Picker & Region Annotation ───────────────────────────────────────

Browser_Pick_Mode :: enum u8 {
	None    = 0,
	Element = 1,
	Region  = 2,
}

Browser_Picker_Payload :: struct {
	kind:       string, // "element" or "region"
	url:        string,
	selector:   string,
	tag:        string,
	text:       string,
	html:       string,
	note:       string,
	image_path: string,
	x, y, w, h: int,
	cancelled:  bool,
}

BROWSER_PICK_TEXT_MAX :: 200
BROWSER_PICK_HTML_MAX :: 360
BROWSER_PICK_SEL_MAX  :: 180
BROWSER_PICK_NOTE_MAX :: 240

browser_truncate_utf8 :: proc(s: string, max_bytes: int, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) <= max_bytes do return strings.clone(trimmed, allocator)
	if max_bytes <= 0 do return ""
	cut := max_bytes
	for cut > 0 && (trimmed[cut] & 0xC0) == 0x80 do cut -= 1
	return strings.concatenate({trimmed[:cut], "…"}, allocator)
}

// Collapses newlines/control whitespace and neutralizes inline backticks so selector text stays valid markdown.
browser_sanitize_inline :: proc(s: string, max_bytes: int, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(context.temp_allocator)
	prev_sp := true
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '\r' || b == '\n' || b == '\t' || b == ' ' {
			if !prev_sp {
				strings.write_byte(&sb, ' ')
				prev_sp = true
			}
		} else if b == '`' {
			strings.write_byte(&sb, '\'')
			prev_sp = false
		} else if b >= 0x20 {
			strings.write_byte(&sb, b)
			prev_sp = false
		}
	}
	cleaned := strings.trim_space(strings.to_string(sb))
	return browser_truncate_utf8(cleaned, max_bytes, allocator)
}

browser_parse_picker_payload :: proc(raw_json: string, allocator := context.temp_allocator) -> (p: Browser_Picker_Payload, ok: bool) {
	s := strings.trim_space(raw_json)
	if len(s) == 0 do return {}, false
	val, err := json.parse_string(s, .JSON, false, context.temp_allocator)
	if err != .None do return {}, false
	obj, is_obj := val.(json.Object)
	if !is_obj do return {}, false

	p.cancelled = json_obj_bool(obj, "cancelled", false)
	if p.cancelled do return p, true

	kind := strings.to_lower(strings.trim_space(json_obj_str(obj, "kind", "element")), context.temp_allocator)
	if kind != "region" do kind = "element"
	p.kind = strings.clone(kind, allocator)
	p.url = strings.clone(strings.trim_space(json_obj_str(obj, "url", "")), allocator)
	p.selector = strings.clone(strings.trim_space(json_obj_str(obj, "selector", "")), allocator)
	p.tag = strings.clone(strings.to_lower(strings.trim_space(json_obj_str(obj, "tag", "")), context.temp_allocator), allocator)
	p.text = strings.clone(strings.trim_space(json_obj_str(obj, "text", "")), allocator)
	p.html = strings.clone(strings.trim_space(json_obj_str(obj, "html", "")), allocator)
	p.note = strings.clone(strings.trim_space(json_obj_str(obj, "note", "")), allocator)
	p.image_path = strings.clone(strings.trim_space(json_obj_str(obj, "image_path", "")), allocator)

	if rv, has_r := obj["rect"]; has_r {
		if robj, is_ro := rv.(json.Object); is_ro {
			p.x = json_obj_int(robj, "x", 0)
			p.y = json_obj_int(robj, "y", 0)
			p.w = max(0, json_obj_int(robj, "w", 0))
			p.h = max(0, json_obj_int(robj, "h", 0))
		}
	}
	return p, true
}

// Formats a captured element or region payload into a concise markdown quote chip for the composer.
browser_format_picker_quote :: proc(
	p: Browser_Picker_Payload,
	allocator := context.temp_allocator,
) -> (quote_md: string, source_label: string) {
	if p.cancelled do return "", ""
	hbuf: [128]u8
	host := browser_url_host_label(p.url, hbuf[:])
	src := len(host) > 0 ? host : "Browser"
	source_label = strings.clone(src, allocator)

	sb := strings.builder_make(allocator)
	if p.kind == "region" {
		if len(p.url) > 0 {
			fmt.sbprintf(&sb, "Region on %s", browser_sanitize_inline(p.url, 240))
		} else {
			strings.write_string(&sb, "Browser region")
		}
		if p.w > 0 && p.h > 0 {
			fmt.sbprintf(&sb, " (%d×%d at %d, %d)", p.w, p.h, p.x, p.y)
		}
		note := browser_sanitize_inline(p.note, BROWSER_PICK_NOTE_MAX)
		if len(note) > 0 {
			fmt.sbprintf(&sb, "\nNote: %s", note)
		}
		return strings.to_string(sb), source_label
	}

	sel := browser_sanitize_inline(p.selector, BROWSER_PICK_SEL_MAX)
	tag := browser_sanitize_inline(p.tag, 32)
	if len(sel) > 0 {
		fmt.sbprintf(&sb, "Element `%s`", sel)
	} else if len(tag) > 0 {
		fmt.sbprintf(&sb, "Element `<%s>`", tag)
	} else {
		strings.write_string(&sb, "Browser element")
	}
	if p.w > 0 && p.h > 0 {
		fmt.sbprintf(&sb, " (%d×%d at %d, %d)", p.w, p.h, p.x, p.y)
	}
	if len(p.url) > 0 {
		fmt.sbprintf(&sb, " · URL: %s", browser_sanitize_inline(p.url, 240))
	}
	txt := browser_sanitize_inline(p.text, BROWSER_PICK_TEXT_MAX)
	if len(txt) > 0 {
		fmt.sbprintf(&sb, "\n\nText: \"%s\"", txt)
	}
	note := browser_sanitize_inline(p.note, BROWSER_PICK_NOTE_MAX)
	if len(note) > 0 {
		fmt.sbprintf(&sb, "\n\nNote: %s", note)
	}
	html_raw := strings.trim_space(p.html)
	if len(html_raw) > 0 {
		is_short_inline := len(html_raw) <= 120 && strings.index_byte(html_raw, '\n') < 0 && strings.index_byte(html_raw, '`') < 0
		if is_short_inline {
			fmt.sbprintf(&sb, "\n\n`%s`", html_raw)
		} else {
			safe_html, _ := strings.replace_all(html_raw, "```", "'''", context.temp_allocator)
			clipped_html := browser_truncate_utf8(safe_html, BROWSER_PICK_HTML_MAX)
			fmt.sbprintf(&sb, "\n\n```html\n%s\n```", clipped_html)
		}
	}
	return strings.to_string(sb), source_label
}

browser_picker_stop :: proc(bt: ^Browser_Tab_State) {
	if bt == nil do return
	if bt.pick_mode != .None && bt.native_slot >= 0 {
		when HAS_BROWSER {
			diri_os_browser_picker_stop(bt.native_slot)
		}
	}
	bt.pick_mode = .None
}

browser_picker_toggle :: proc(bt: ^Browser_Tab_State, mode: Browser_Pick_Mode) {
	if bt == nil || bt.native_slot < 0 || !browser_tab_shows_page(bt) do return
	if bt.pick_mode == mode || mode == .None {
		browser_picker_stop(bt)
		return
	}
	bt.editing_url = false
	save_dir := fmt.tprintf("%s/pasted-images", diri_data_dir(context.temp_allocator))
	when HAS_BROWSER {
		if diri_os_browser_picker_start(bt.native_slot, i32(mode), strings.clone_to_cstring(save_dir, context.temp_allocator)) {
			bt.pick_mode = mode
		} else {
			bt.pick_mode = .None
		}
	}
}

browser_slot_index :: proc(app: ^App_State, bt: ^Browser_Tab_State) -> int {
	if app == nil || bt == nil do return -1
	base := uintptr(&app.browsers[0])
	p := uintptr(bt)
	if p < base do return -1
	slot := int((p - base) / size_of(Browser_Tab_State))
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS do return -1
	return slot
}

browser_agent_index_for_tab :: proc(app: ^App_State, bt: ^Browser_Tab_State) -> int {
	slot := browser_slot_index(app, bt)
	if slot < 0 do return -1
	for i in 0 ..< app.agent_count {
		if app.agents[i].kind == .Browser && app.agents[i].browser_slot == slot do return i
	}
	return -1
}

// Attaches a captured element or region directly to the active/hosting chat composer as a context chip
// (plus its cropped PNG thumbnail if present).
browser_attach_picker_payload :: proc(app: ^App_State, bt: ^Browser_Tab_State, p: Browser_Picker_Payload) -> bool {
	if app == nil || p.cancelled do return false
	quote_md, who := browser_format_picker_quote(p)
	added := false
	if len(quote_md) > 0 {
		added |= composer_quote_add(quote_md, who, true)
	}
	if len(p.image_path) > 0 {
		added |= composer_add_attachment(app, p.image_path)
	}
	if !added do return false

	// Focus the sibling chat pane (if in a split) so the attached chip is immediately visible.
	if b_idx := browser_agent_index_for_tab(app, bt); b_idx >= 0 {
		if si, _ := find_split_for_agent(app, b_idx); si >= 0 {
			sp := &app.splits[si]
			for pi in 0 ..< sp.pane_count {
				ai := sp.panes[pi]
				if ai >= 0 && ai < app.agent_count && app.agents[ai].kind == .Chat {
					focus_split_pane(app, si, pi)
					break
				}
			}
		}
	}
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// ── Floating Preview Over Hosting Chat ───────────────────────────────────────

BROWSER_FLOAT_DEFAULT_W :: f32(420.0)
BROWSER_FLOAT_DEFAULT_H :: f32(320.0)
BROWSER_FLOAT_MIN_W     :: f32(260.0)
BROWSER_FLOAT_MIN_H     :: f32(200.0)
BROWSER_FLOAT_MAX_W     :: f32(760.0)
BROWSER_FLOAT_MAX_H     :: f32(640.0)
BROWSER_FLOAT_BAR_H     :: f32(34.0)
BROWSER_FLOAT_MARGIN_R  :: f32(16.0)
BROWSER_FLOAT_MARGIN_B  :: f32(12.0)

Browser_Float_Geom :: struct {
	card_r:     Rect,
	bar_r:      Rect,
	pick_r:     Rect,
	dock_r:     Rect,
	collapse_r: Rect,
	close_r:    Rect,
	resize_r:   Rect,
	webview_r:  Rect,
}

Browser_Float_State :: struct {
	active:          bool,
	collapsed:       bool,
	browser_id_buf:  [64]u8,
	browser_id_len:  int,
	host_id_buf:     [64]u8,
	host_id_len:     int,
	width:           f32,
	height:          f32,
	resizing:        bool,
	resize_start_mx: f32,
	resize_start_my: f32,
	resize_start_w:  f32,
	resize_start_h:  f32,
	geom:            Browser_Float_Geom,
	shown_this_frame: bool,
}

g_browser_float: Browser_Float_State

browser_float_browser_id :: proc(fl: ^Browser_Float_State) -> string {
	if fl == nil || fl.browser_id_len <= 0 do return ""
	return string(fl.browser_id_buf[:fl.browser_id_len])
}

browser_float_host_id :: proc(fl: ^Browser_Float_State) -> string {
	if fl == nil || fl.host_id_len <= 0 do return ""
	return string(fl.host_id_buf[:fl.host_id_len])
}

browser_float_set_ids :: proc(fl: ^Browser_Float_State, browser_id, host_id: string) {
	if fl == nil do return
	bn := min(len(browser_id), len(fl.browser_id_buf))
	if bn > 0 do copy(fl.browser_id_buf[:bn], browser_id[:bn])
	fl.browser_id_len = bn
	hn := min(len(host_id), len(fl.host_id_buf))
	if hn > 0 do copy(fl.host_id_buf[:hn], host_id[:hn])
	fl.host_id_len = hn
}

// Clamps the floating preview cleanly into the bottom-right corner of `chat_bounds`.
browser_float_compute_geom :: proc(
	chat_bounds: Rect,
	desired_w, desired_h: f32,
	collapsed: bool,
) -> Browser_Float_Geom {
	g: Browser_Float_Geom
	if chat_bounds.w < 120.0 || chat_bounds.h < 60.0 do return g

	dw := desired_w > 1.0 ? desired_w : BROWSER_FLOAT_DEFAULT_W
	dh := desired_h > 1.0 ? desired_h : BROWSER_FLOAT_DEFAULT_H
	max_w := max(120.0, chat_bounds.w - BROWSER_FLOAT_MARGIN_R * 2.0)
	max_h := max(BROWSER_FLOAT_BAR_H, chat_bounds.h - BROWSER_FLOAT_MARGIN_B * 2.0)

	w: f32
	h: f32
	if collapsed {
		w = clamp(f32(256.0), min(f32(180.0), max_w), min(f32(280.0), max_w))
		h = min(BROWSER_FLOAT_BAR_H, max_h)
	} else {
		min_w := min(BROWSER_FLOAT_MIN_W, max_w)
		min_h := min(BROWSER_FLOAT_MIN_H, max_h)
		w = clamp(dw, min_w, min(BROWSER_FLOAT_MAX_W, max_w))
		h = clamp(dh, min_h, min(BROWSER_FLOAT_MAX_H, max_h))
	}

	cx := math.round(chat_bounds.x + chat_bounds.w - BROWSER_FLOAT_MARGIN_R - w)
	cy := math.round(chat_bounds.y + chat_bounds.h - BROWSER_FLOAT_MARGIN_B - h)
	g.card_r = Rect{cx, cy, math.round(w), math.round(h)}
	g.bar_r = Rect{g.card_r.x, g.card_r.y, g.card_r.w, min(BROWSER_FLOAT_BAR_H, g.card_r.h)}

	btn_sz: f32 = 22.0
	btn_y := g.bar_r.y + (g.bar_r.h - btn_sz) * 0.5
	rx := g.bar_r.x + g.bar_r.w - 6.0 - btn_sz
	g.close_r = Rect{rx, btn_y, btn_sz, btn_sz}
	rx -= btn_sz + 2.0
	g.collapse_r = Rect{rx, btn_y, btn_sz, btn_sz}
	rx -= btn_sz + 2.0
	g.dock_r = Rect{rx, btn_y, btn_sz, btn_sz}
	if !collapsed {
		rx -= btn_sz + 2.0
		g.pick_r = Rect{rx, btn_y, btn_sz, btn_sz}
		g.resize_r = Rect{g.card_r.x, g.card_r.y, 14.0, 14.0}
		wv_y := g.bar_r.y + g.bar_r.h + 1.0
		g.webview_r = Rect{
			x = g.card_r.x + 1.0,
			y = wv_y,
			w = max(0.0, g.card_r.w - 2.0),
			h = max(0.0, (g.card_r.y + g.card_r.h) - wv_y - 1.0),
		}
	}
	return g
}

// Strict visibility gating: hides WKWebView cleanly whenever away from the hosting chat,
// collapsed, in split view, on home/schedules/canvas, or behind any modal/overlay/palette.
browser_float_should_show :: proc(
	fl: ^Browser_Float_State,
	active_tid: string,
	active_is_chat: bool,
	active_si: int,
	is_home, sched_on, canvas_on, browser_obscured: bool,
) -> (show_chrome, show_webview: bool) {
	if fl == nil || !fl.active || fl.browser_id_len == 0 do return false, false
	if !active_is_chat || is_home || sched_on || canvas_on || active_si >= 0 do return false, false
	host := browser_float_host_id(fl)
	if len(host) > 0 && active_tid != host do return false, false
	show_chrome = true
	show_webview = !fl.collapsed && !browser_obscured && !fl.resizing
	return
}

// Finds the best chat host for floating a browser tab (sibling chat in split -> prev_active_agent -> same-group chat -> any chat).
browser_float_pick_host_chat :: proc(app: ^App_State, browser_idx: int) -> int {
	if app == nil || browser_idx < 0 || browser_idx >= app.agent_count do return -1
	// 1. Sibling chat inside the same split
	if si, _ := find_split_for_agent(app, browser_idx); si >= 0 {
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if ai >= 0 && ai < app.agent_count && app.agents[ai].kind == .Chat do return ai
		}
	}
	// 2. Previously focused session if it is a chat
	if p := app.prev_active_agent; p >= 0 && p < app.agent_count && app.agents[p].kind == .Chat {
		return p
	}
	// 3. First chat in the same project group
	grp := app.agents[browser_idx].group
	for i in 0 ..< app.agent_count {
		if app.agents[i].kind == .Chat && app.agents[i].group == grp do return i
	}
	// 4. Any chat session
	for i in 0 ..< app.agent_count {
		if app.agents[i].kind == .Chat do return i
	}
	return -1
}

browser_float_open :: proc(app: ^App_State, browser_idx, host_idx: int) -> bool {
	if app == nil || browser_idx < 0 || browser_idx >= app.agent_count do return false
	if app.agents[browser_idx].kind != .Browser do return false
	bid := strings.clone(agent_id(&app.agents[browser_idx]), context.temp_allocator)
	hid := ""
	if host_idx >= 0 && host_idx < app.agent_count && app.agents[host_idx].kind == .Chat {
		hid = strings.clone(agent_id(&app.agents[host_idx]), context.temp_allocator)
	}
	// If the browser is currently inside a split, pull it out (session stays alive)
	if si, pi := find_split_for_agent(app, browser_idx); si >= 0 {
		split_remove_pane(app, si, pi)
	}
	// Resolve host again in case indices shifted, and switch to hosting chat
	if len(hid) > 0 {
		if hidx := find_agent_idx_by_id(app, hid); hidx >= 0 {
			select_agent(app, hidx)
		}
	}
	if g_browser_float.width <= 1.0 do g_browser_float.width = BROWSER_FLOAT_DEFAULT_W
	if g_browser_float.height <= 1.0 do g_browser_float.height = BROWSER_FLOAT_DEFAULT_H
	g_browser_float.active = true
	g_browser_float.collapsed = false
	g_browser_float.resizing = false
	browser_float_set_ids(&g_browser_float, bid, hid)
	return true
}

browser_float_toggle_from_tab :: proc(app: ^App_State, browser_idx: int) -> bool {
	if app == nil || browser_idx < 0 || browser_idx >= app.agent_count do return false
	host_idx := browser_float_pick_host_chat(app, browser_idx)
	if host_idx < 0 do return false
	return browser_float_open(app, browser_idx, host_idx)
}

// Moves the floating preview into a split pane beside the hosting chat.
browser_float_dock :: proc(app: ^App_State) -> bool {
	if app == nil || !g_browser_float.active do return false
	bid := strings.clone(browser_float_browser_id(&g_browser_float), context.temp_allocator)
	hid := strings.clone(browser_float_host_id(&g_browser_float), context.temp_allocator)
	g_browser_float.active = false
	g_browser_float.collapsed = false
	g_browser_float.resizing = false

	bidx := find_agent_idx_by_id(app, bid)
	if bidx < 0 do return false
	hidx := len(hid) > 0 ? find_agent_idx_by_id(app, hid) : app.active_agent
	if hidx >= 0 && hidx != bidx {
		app.active_agent = hidx
		_ = split_add_session(app, bidx, .Right)
	} else {
		select_agent(app, bidx)
	}
	return true
}

browser_float_close :: proc(fl: ^Browser_Float_State) {
	if fl == nil do return
	fl.active = false
	fl.collapsed = false
	fl.resizing = false
	fl.shown_this_frame = false
}

browser_float_toggle_collapse :: proc(fl: ^Browser_Float_State) {
	if fl == nil || !fl.active do return
	fl.collapsed = !fl.collapsed
	fl.resizing = false
}

browser_float_draw :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	chat_bounds: Rect,
	active_tid: string,
	active_is_chat: bool,
	active_si: int,
	is_home, sched_on, canvas_on, blocked, browser_obscured: bool,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	vis_slots: ^[4]i32,
	vis_n: ^int,
) {
	g_browser_float.shown_this_frame = false
	show_chrome, show_wv := browser_float_should_show(
		&g_browser_float, active_tid, active_is_chat, active_si,
		is_home, sched_on, canvas_on, browser_obscured,
	)
	if !show_chrome do return

	bidx := find_agent_idx_by_id(app, browser_float_browser_id(&g_browser_float))
	if bidx < 0 {
		browser_float_close(&g_browser_float)
		return
	}
	bt := app_browser_for_agent(app, bidx)
	if bt == nil {
		browser_float_close(&g_browser_float)
		return
	}

	g := browser_float_compute_geom(chat_bounds, g_browser_float.width, g_browser_float.height, g_browser_float.collapsed)
	if g.card_r.w <= 1.0 || g.card_r.h <= 1.0 do return
	g_browser_float.geom = g
	g_browser_float.shown_this_frame = true

	// Elevated Fluid card (matches popover/card surface hierarchy, zero glow or gradient)
	rad: f32 = g_browser_float.collapsed ? (g.card_r.h * 0.5) : 12.0
	draw_elevated_surface(dl, g.card_r, surface_color(th, 3), rad, th.dark, true)

	old_clip := clip_push(dl, g.card_r)
	defer dl.clip = old_clip

	// Top bar
	if !g_browser_float.collapsed {
		draw_rect(dl, Rect{g.bar_r.x, g.bar_r.y + g.bar_r.h, g.bar_r.w, 1.0}, th.border)
		// Subtle top-left resize grip tucked cleanly inside the 12pt rounded corner on hover/resize
		rz_hov := !blocked && (g_browser_float.resizing || rect_contains(g.resize_r, mx, my))
		if rz_hov {
			draw_rect(dl, Rect{g.card_r.x + 6.0, g.card_r.y + 6.0, 5.0, 1.5}, th.text_muted, 0.75)
			draw_rect(dl, Rect{g.card_r.x + 6.0, g.card_r.y + 6.0, 1.5, 5.0}, th.text_muted, 0.75)
		}
	}

	// Favicon + title / host label
	left_x := g.bar_r.x + 12.0
	draw_browser_favicon(dl, bt, left_x + 5.0, g.bar_r.y + g.bar_r.h * 0.5, th.text_muted, 12.0)
	tbuf: [128]u8
	title := browser_tab_display_title(bt, tbuf[:], "Browser")
	right_limit := (g.pick_r.w > 0 ? g.pick_r.x : g.dock_r.x) - 6.0
	title_w := max(24.0, right_limit - (left_x + 18.0))
	draw_text_ellipsized(dl, title, left_x + 18.0, g.bar_r, title_w, sm.cap_pt - 0.5, th.text, .Regular)

	// Minimal top-bar controls
	draw_bar_btn :: proc(dl: ^Draw_List, r: Rect, icon: UI_Icon, hov, active: bool, th: ^Theme) {
		if r.w <= 0 do return
		if active {
			draw_rect(dl, r, th.active_fill, r.h * 0.5)
		} else if hov {
			draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		}
		col := (active || hov) ? th.text : th.text_muted
		draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, 12.5, col)
	}

	pick_hov := !blocked && g.pick_r.w > 0 && rect_contains(g.pick_r, mx, my)
	dock_hov := !blocked && rect_contains(g.dock_r, mx, my)
	col_hov := !blocked && rect_contains(g.collapse_r, mx, my)
	cls_hov := !blocked && rect_contains(g.close_r, mx, my)

	if g.pick_r.w > 0 {
		draw_bar_btn(dl, g.pick_r, .Pick_Element, pick_hov, bt.pick_mode == .Element, th)
		tip(g.pick_r, "Pick element", "", 401, blocked)
	}
	draw_bar_btn(dl, g.dock_r, .Columns_02, dock_hov, false, th)
	draw_bar_btn(dl, g.collapse_r, g_browser_float.collapsed ? .Chevron_Up : .Chevron_Down, col_hov, false, th)
	draw_bar_btn(dl, g.close_r, .X_Close, cls_hov, false, th)
	tip(g.dock_r, "Dock to split", "", 402, blocked)
	tip(g.collapse_r, g_browser_float.collapsed ? "Expand preview" : "Collapse preview", "", 403, blocked)
	tip(g.close_r, "Close preview", "", 404, blocked)

	// WebView content area (when expanded)
	if !g_browser_float.collapsed && g.webview_r.w > 8.0 && g.webview_r.h > 8.0 {
		draw_rect(dl, g.webview_r, surface_color(th, 1), 10.0)
		draw_rect(dl, Rect{g.webview_r.x, g.webview_r.y, g.webview_r.w, min(10.0, g.webview_r.h)}, surface_color(th, 1), 0)
		if !browser_tab_shows_page(bt) {
			draw_browser_page_state(dl, bt, g.webview_r, th, sm, mx, my, blocked)
		} else if show_wv && bt.native_slot >= 0 {
			diri_os_browser_set_frame(bt.native_slot, g.webview_r.x, g.webview_r.y, g.webview_r.w, g.webview_r.h, true)
			if vis_n^ < len(vis_slots) {
				vis_slots[vis_n^] = bt.native_slot
				vis_n^ += 1
			}
		} else if bt.native_slot >= 0 {
			browser_present_obscured(dl, bt.native_slot, g.webview_r, vis_slots, vis_n)
		}
	}
}

browser_float_mouse_down :: proc(app: ^App_State, mx, my: f32) -> bool {
	if !g_browser_float.shown_this_frame do return false
	g := g_browser_float.geom
	if !rect_contains(g.card_r, mx, my) do return false

	if rect_contains(g.close_r, mx, my) {
		browser_float_close(&g_browser_float)
		return true
	}
	if rect_contains(g.collapse_r, mx, my) {
		browser_float_toggle_collapse(&g_browser_float)
		return true
	}
	if rect_contains(g.dock_r, mx, my) {
		_ = browser_float_dock(app)
		return true
	}
	if g.pick_r.w > 0 && rect_contains(g.pick_r, mx, my) {
		if bidx := find_agent_idx_by_id(app, browser_float_browser_id(&g_browser_float)); bidx >= 0 {
			if bt := app_browser_for_agent(app, bidx); bt != nil {
				browser_picker_toggle(bt, .Element)
			}
		}
		return true
	}
	if !g_browser_float.collapsed && g.resize_r.w > 0 && rect_contains(g.resize_r, mx, my) {
		g_browser_float.resizing = true
		g_browser_float.resize_start_mx = mx
		g_browser_float.resize_start_my = my
		g_browser_float.resize_start_w = g.card_r.w
		g_browser_float.resize_start_h = g.card_r.h
		return true
	}
	if g_browser_float.collapsed && rect_contains(g.bar_r, mx, my) {
		browser_float_toggle_collapse(&g_browser_float)
		return true
	}
	return true // consume click on floating card so chat beneath doesn't react
}

browser_float_mouse_move :: proc(chat_bounds: Rect, mx, my: f32) -> bool {
	if !g_browser_float.resizing do return false
	dx := g_browser_float.resize_start_mx - mx // dragging left increases width
	dy := g_browser_float.resize_start_my - my // dragging up increases height
	max_w := max(BROWSER_FLOAT_MIN_W, chat_bounds.w - BROWSER_FLOAT_MARGIN_R * 2.0)
	max_h := max(BROWSER_FLOAT_MIN_H, chat_bounds.h - BROWSER_FLOAT_MARGIN_B * 2.0)
	g_browser_float.width = clamp(g_browser_float.resize_start_w + dx, min(BROWSER_FLOAT_MIN_W, max_w), min(BROWSER_FLOAT_MAX_W, max_w))
	g_browser_float.height = clamp(g_browser_float.resize_start_h + dy, min(BROWSER_FLOAT_MIN_H, max_h), min(BROWSER_FLOAT_MAX_H, max_h))
	return true
}

browser_float_mouse_up :: proc(fl: ^Browser_Float_State) -> bool {
	if fl == nil || !fl.resizing do return false
	fl.resizing = false
	return true
}

browser_float_cursor :: proc(fl: ^Browser_Float_State, mx, my: f32, blocked: bool) -> (Cursor_Kind, bool) {
	if fl == nil || !fl.shown_this_frame || blocked do return .Arrow, false
	if fl.resizing do return .EW_Resize, true
	g := fl.geom
	if !rect_contains(g.card_r, mx, my) do return .Arrow, false
	if !fl.collapsed && g.resize_r.w > 0 && rect_contains(g.resize_r, mx, my) {
		return .EW_Resize, true
	}
	if rect_contains(g.close_r, mx, my) || rect_contains(g.collapse_r, mx, my) ||
	   rect_contains(g.dock_r, mx, my) || (g.pick_r.w > 0 && rect_contains(g.pick_r, mx, my)) ||
	   (fl.collapsed && rect_contains(g.bar_r, mx, my)) {
		return .Pointer, true
	}
	return .Arrow, true
}

// ── Per-Frame Browser Polish Tick ────────────────────────────────────────────

browser_polish_tick :: proc(app: ^App_State) {
	if app == nil do return

	// If floating browser tab was removed, dismiss the float state cleanly.
	if g_browser_float.active {
		if find_agent_idx_by_id(app, browser_float_browser_id(&g_browser_float)) < 0 {
			browser_float_close(&g_browser_float)
		}
	}

	// Poll element picker / region annotation results from all active native slots.
	when HAS_BROWSER {
		buf: [8192]u8
		for i in 0 ..< MAX_BROWSER_SESSIONS {
			if !app.browser_used[i] do continue
			bt := &app.browsers[i]
			if bt.native_slot < 0 do continue
			n := diri_os_browser_picker_poll(bt.native_slot, raw_data(buf[:]), i32(len(buf)))
			if n < 0 do continue
			bt.pick_mode = .None
			if n > 0 {
				if p, ok := browser_parse_picker_payload(string(buf[:n])); ok && !p.cancelled {
					_ = browser_attach_picker_payload(app, bt, p)
				}
			}
		}
	}
}

// ── Safe Dev Server Stop Guard ───────────────────────────────────────────────

// Pure safety predicate: only allows stopping a real user-owned local process,
// strictly forbidding PID <= 1, Diri's own PID, or processes owned by another UID.
browser_stop_pid_allowed :: proc(target_pid, self_pid, target_uid, self_uid: i32) -> bool {
	if target_pid <= 1 do return false
	if target_pid == self_pid do return false
	if target_uid < 0 || self_uid < 0 || target_uid != self_uid do return false
	return true
}

// Sends SIGTERM to a detected local dev server PID (validated in C to be owned by current user
// and never PID <= 1 or self), removes it optimistically from g_bsug.running, and refreshes.
browser_stop_dev_server :: proc(pid: i32, project: string) -> bool {
	if pid <= 1 do return false
	if diri_proc_stop_owned(pid) == 0 do return false

	// Immediately remove from cached running list so the UI responds on the same frame
	c := &g_bsug
	out_n := 0
	for i in 0 ..< c.running_n {
		if c.running[i].pid == pid do continue
		if out_n != i do c.running[out_n] = c.running[i]
		out_n += 1
	}
	c.running_n = out_n
	c.scanned_at_ms = 0
	browser_suggest_refresh(project)
	when HAS_BROWSER {
		diri_os_request_render_after(350)
	}
	return true
}
