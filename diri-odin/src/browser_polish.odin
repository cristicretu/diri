package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER PANEL POLISH
// - Element picker & region annotation -> composer context chip + crop image
// - Viewport presets (Fill / Mobile 390x844 / Tablet 768x1024 + Rotate)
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
	bv_glass := glass_enabled()
	bv_tok: Glass_Token
	if bv_glass {
		bv_tok = glass_surface_begin(dl, GLASS_ID_POPOVER, spr, 12.0)
	} else {
		draw_surface(dl, spr, 4, 12.0, th, 2)
	}
	defer if bv_glass do glass_surface_end(dl, bv_tok)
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
		if at, open := row_browser_slot(&app.agents[i]); open && at == slot do return i
	}
	return -1
}

// Attaches a captured element or region directly to the active/hosting chat composer as a context chip
// (plus its cropped PNG thumbnail if present).
browser_attach_picker_payload :: proc(app: ^App_State, bt: ^Browser_Tab_State, p: Browser_Picker_Payload) -> bool {
	if app == nil || p.cancelled do return false
	quote_md, who := browser_format_picker_quote(p)
	if len(quote_md) == 0 && len(p.image_path) == 0 do return false

	// Focus the sibling chat pane (if in a split) first: its composer is where the chip goes.
	if b_idx := browser_agent_index_for_tab(app, bt); b_idx >= 0 {
		if si, _ := find_split_for_agent(app, b_idx); si >= 0 {
			sp := &app.splits[si]
			for pi in 0 ..< sp.pane_count {
				ai := sp.panes[pi]
				if ai >= 0 && ai < app.agent_count && row_kind(&app.agents[ai]) == .Chat {
					focus_split_pane(app, si, pi)
					break
				}
			}
		}
	}
	added := false
	if len(quote_md) > 0 do added |= composer_quote_add(quote_md, who, true, app = app)
	if len(p.image_path) > 0 do added |= composer_add_attachment(app, p.image_path)
	if !added do return false
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// ── Per-Frame Browser Polish Tick ────────────────────────────────────────────

browser_polish_tick :: proc(app: ^App_State) {
	if app == nil do return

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
