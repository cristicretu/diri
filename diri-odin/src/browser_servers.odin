package diri

// ── Dev servers, from a page's toolbar ───────────────────────────────────────
//
// The servers running on this Mac: the project's own first, then the ones started in other folders.
// Looked for while the menu is open (browser_newtab.odin does the looking), never otherwise.

import "core:strings"

BROWSER_SRV_MENU_W :: f32(248)

Browser_Srv_Menu :: struct {
	anchor_r:     Rect,
	popup_r:      Rect,
	slot:         int, // index in app.browsers
	win_w, win_h: f32,
	opened_ms:    i64,
}

g_browser_srv_menu: Browser_Srv_Menu

// A server outside the project a person is likely to have started: from a folder of their own. Apps
// that listen run from / or ~/Library.
browser_server_elsewhere :: proc(cwd, home: string) -> bool {
	h := strings.trim_right(home, "/")
	if len(h) < 2 || !browser_path_inside(cwd, h) do return false
	rest := strings.trim_prefix(strings.trim_right(cwd, "/")[len(h):], "/")
	if len(rest) == 0 do return false
	first := rest
	if i := strings.index_byte(rest, '/'); i >= 0 do first = rest[:i]
	if first == "Library" || first == "Applications" do return false
	return first[0] != '.' || strings.has_prefix(rest, ".diri-odin/worktrees/")
}

@(private = "file")
srv_tab :: proc(app: ^App_State) -> ^Browser_Tab_State {
	slot := g_browser_srv_menu.slot
	if slot < 0 || slot >= MAX_BROWSER_SESSIONS || !app.browser_used[slot] do return nil
	return &app.browsers[slot]
}

browser_srv_menu_is_for :: proc(bt: ^Browser_Tab_State) -> bool {
	return bt != nil && behavior_is_open(&g_app.beh, ID_BROWSER_SERVERS_MENU) && srv_tab(&g_app) == bt
}

// The rows, and whether a look has finished since this project's menu opened.
browser_srv_rows :: proc(project: string) -> (own, other: []Browser_Suggestion, known: bool) {
	c := &g_bsug
	same := string(c.project[:c.project_len]) == project
	if same do own = c.running[:c.running_n]
	if c.other_at_ms > 0 && same do other = c.other[:c.other_n]
	return own, other, same && c.other_at_ms >= g_browser_srv_menu.opened_ms
}

@(private = "file")
srv_row :: proc(own, other: []Browser_Suggestion, i: int) -> ^Browser_Suggestion {
	if i < 0 do return nil
	if i < len(own) do return &own[i]
	if i - len(own) < len(other) do return &other[i - len(own)]
	return nil
}

@(private = "file")
srv_menu_h :: proc(own, other: int) -> f32 {
	return f32(max(1, own + other)) * BROWSER_VP_ROW_H + 12 + (own > 0 && other > 0 ? 7 : 0)
}

browser_srv_row_rect :: proc(pr: Rect, i, own: int) -> Rect {
	y := pr.y + 6 + f32(i) * BROWSER_VP_ROW_H
	if own > 0 && i >= own do y += 7
	return Rect{pr.x + 6, y, pr.w - 12, 28}
}

browser_srv_menu_open :: proc(app: ^App_State, bt: ^Browser_Tab_State, anchor: Rect, win_w, win_h: f32) {
	slot := browser_slot_index(app, bt)
	if slot < 0 do return
	own, other, _ := browser_srv_rows(browser_tab_project(bt))
	pr := anchor_popup(anchor, BROWSER_SRV_MENU_W, srv_menu_h(len(own), len(other)), win_w, win_h)
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_BROWSER_SERVERS_MENU, kind = .Dropdown, bounds = pr, trigger_bounds = anchor,
		roving_count = i32(len(own) + len(other)), roving_index = -1,
	}) {
		g_browser_srv_menu = {anchor_r = anchor, popup_r = pr, slot = slot, win_w = win_w, win_h = win_h, opened_ms = live_now_ms()}
		trigger_overlay_entrance(app)
		browser_srv_menu_tick(app)
	}
}

// While it is open: looks again every few seconds, and fits the menu to what there is.
browser_srv_menu_tick :: proc(app: ^App_State) {
	if !behavior_is_open(&app.beh, ID_BROWSER_SERVERS_MENU) do return
	m := &g_browser_srv_menu
	bt := srv_tab(app)
	if bt == nil do return
	project := browser_tab_project(bt)
	browser_suggest_refresh(project, true)
	when HAS_BROWSER do diri_os_request_render_after(1000)
	own, other, _ := browser_srv_rows(project)
	m.popup_r = anchor_popup(m.anchor_r, BROWSER_SRV_MENU_W, srv_menu_h(len(own), len(other)), m.win_w, m.win_h)
	behavior_set_overlay_bounds(&app.beh, ID_BROWSER_SERVERS_MENU, m.popup_r)
	for &o in app.beh.overlays[:app.beh.overlay_count] do if o.id == ID_BROWSER_SERVERS_MENU {
		o.roving_count = i32(len(own) + len(other))
		o.roving_index = min(o.roving_index, o.roving_count - 1)
	}
}

browser_srv_menu_apply :: proc(app: ^App_State, i: int) {
	bt := srv_tab(app)
	if bt == nil do return
	own, other, _ := browser_srv_rows(browser_tab_project(bt))
	if s := srv_row(own, other, i); s != nil do browser_tab_go(bt, browser_sug_url(s))
}

@(private = "file")
srv_row_at :: proc(app: ^App_State, x, y: f32) -> int {
	bt := srv_tab(app)
	if bt == nil do return -1
	own, other, _ := browser_srv_rows(browser_tab_project(bt))
	for i in 0 ..< len(own) + len(other) do if rect_contains(browser_srv_row_rect(g_browser_srv_menu.popup_r, i, len(own)), x, y) do return i
	return -1
}

browser_srv_menu_hover :: proc(app: ^App_State, x, y: f32) {
	if i := srv_row_at(app, x, y); i >= 0 do behavior_set_roving_index(&app.beh, ID_BROWSER_SERVERS_MENU, i32(i))
}

browser_srv_menu_click :: proc(app: ^App_State, x, y: f32) {
	if rect_contains(g_browser_srv_menu.anchor_r, x, y) {
		behavior_dismiss_top(&app.beh)
		return
	}
	if i := srv_row_at(app, x, y); i >= 0 {
		browser_srv_menu_apply(app, i)
		behavior_dismiss_top(&app.beh)
	}
}

browser_srv_menu_draw :: proc(dl: ^Draw_List, app: ^App_State, roving: int, sc: f32, th: ^Theme) {
	bt := srv_tab(app)
	if bt == nil do return
	own, other, known := browser_srv_rows(browser_tab_project(bt))
	pr := g_browser_srv_menu.popup_r
	spr := rect_scale_center(pr, sc)
	glass := glass_enabled()
	tok: Glass_Token
	if glass do tok = glass_surface_begin(dl, GLASS_ID_POPOVER, spr, 12)
	else do draw_surface(dl, spr, 4, 12, th, 2)
	defer if glass do glass_surface_end(dl, tok)
	old := clip_push(dl, spr)
	defer dl.clip = old

	if len(own) + len(other) == 0 {
		r := browser_srv_row_rect(pr, 0, 0)
		draw_text_ellipsized(dl, bw_tr(known ? .No_Servers : .Looking), r.x + 10, r, r.w - 20, 12.5, th.text_muted)
		return
	}
	cbuf: [128]u8
	current := browser_url_host_label(browser_tab_url(bt), cbuf[:])
	for i in 0 ..< len(own) + len(other) {
		s := srv_row(own, other, i)
		r := browser_srv_row_rect(pr, i, len(own))
		if i == len(own) && i > 0 do draw_rect(dl, Rect{pr.x + 12, r.y - 5, pr.w - 24, 1}, th.border)
		on := roving == i
		if on {
			if !skin_draw_menu_row(dl, r, th, true, 8) do draw_rect(dl, r, th.hover_fill, 8)
		}
		hbuf: [128]u8
		host := browser_url_host_label(browser_sug_url(s), hbuf[:])
		here := host == current
		w := draw_text_ellipsized(dl, host, r.x + 10, r, r.w - 40, 12.5, on ? skin_selection_fg(th, true, th.text) : (here ? th.text : th.text_secondary), .Tabular)
		room := r.w - 10 - w - 16 - 28
		if f := browser_sug_folder(s); len(f) > 0 && room > 24 {
			fw := min(room, measure_text(f, 11.5))
			fcol := on ? skin_selection_fg(th, true, th.text_muted) : th.text_muted
			if on && theme_skin(th).selection_style == .Full_Row_Gloss do fcol[3] = 0.82
			draw_text_ellipsized(dl, f, r.x + r.w - 28 - fw, r, fw + 1, 11.5, fcol)
		}
		if here do draw_ui_icon(dl, .Check, r.x + r.w - 13, r.y + 14, 12, on ? skin_selection_fg(th, true, th.text) : th.text)
	}
}
