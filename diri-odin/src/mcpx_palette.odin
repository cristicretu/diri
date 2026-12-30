package diri

// `/mcp` quick-connect palette: type `/mcp` (or `/mcp slack`, `/mcp https://…`) in any chat
// composer to connect, sign in, toggle, or import MCP servers without leaving the conversation.

import "core:fmt"
import "core:strings"
import "core:time"

Mcpx_Pal_Kind :: enum u8 {
	Add_Raw,
	Server,
	Import,
	Preset,
}

Mcpx_Pal_Row :: struct {
	kind:       Mcpx_Pal_Kind,
	server_idx: int,    // index into g_mcpx_ui.servers
	import_idx: int,    // index into g_mcpx_ui.imports
	preset_idx: int,    // index into MCPX_PRESETS
	section:    u8,     // 0=raw, 1=configured, 2=imports, 3=presets
	rect:       Rect,
	action_r:   Rect,
	turn_off_r: Rect,
}

MCPX_PAL_MAX :: 64

Mcpx_Palette :: struct {
	open:           bool,
	field:          Text_Field,
	sel:            int,
	scroll:         f32,
	scale:          Spring,
	panel_r:        Rect,
	list_r:         Rect,
	signin_all_r:   Rect,
	import_all_r:   Rect,
	settings_r:     Rect,
	rows:           [MCPX_PAL_MAX]Mcpx_Pal_Row,
	row_count:      int,
	last_mx:        f32,
	last_my:        f32,
	auto_signin:    [64]u8, // optional query to auto-trigger sign-in once state arrives
	auto_signin_n:  int,
}

g_mcpx_pal: Mcpx_Palette

mcpx_palette_is_open :: proc() -> bool {
	return g_mcpx_pal.open
}

mcpx_active_cwd :: proc(app: ^App_State) -> string {
	if th := app_active_store_thread(app); th != nil && len(th.cwd) > 0 do return th.cwd
	gidx := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count do gidx = app.agents[app.active_agent].group
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		return string(app.groups[gidx].path_buf[:app.groups[gidx].path_len])
	}
	return mention_project_root()
}

mcpx_palette_open :: proc(app: ^App_State, query := "", auto_connect := false) {
	p := &g_mcpx_pal
	p.open = true
	p.sel = 0
	p.scroll = 0
	p.scale = Spring{value = 0.968, target = 1.0, vel = 0}
	field_clear(&p.field)
	q := strings.trim_space(query)
	if len(q) > 0 do field_append_text(&p.field, q)
	p.field.cursor_active = true
	p.auto_signin_n = 0
	if auto_connect && len(q) > 0 {
		p.auto_signin_n = copy(p.auto_signin[:], q)
	}
	if app != nil && daemon_client_connected(&app.client) {
		mcpx_client_get(&app.client, mcpx_active_cwd(app))
	}
	if auto_connect && len(q) > 0 && g_mcpx_ui.have {
		mcpx_palette_try_auto_connect(app, false)
	}
	diri_os_request_render()
}

mcpx_palette_close :: proc(app: ^App_State) {
	p := &g_mcpx_pal
	p.open = false
	p.auto_signin_n = 0
	if app != nil do app.beh.focused_id = ID_COMPOSER_INPUT
	diri_os_request_render()
}

// Intercepts `/mcp`, `/mcp <query>`, `/mcp connect <name>`, `/mcp login <name>`, `/mcp https://…`.
mcpx_intercept_submit :: proc(app: ^App_State, prompt_in: string) -> bool {
	t := strings.trim_space(prompt_in)
	if !strings.has_prefix(t, "/mcp") do return false
	if len(t) > 4 && t[4] != ' ' && t[4] != '\t' do return false
	arg := len(t) > 4 ? strings.trim_space(t[4:]) : ""
	auto_connect := false
	low := strings.to_lower(arg, context.temp_allocator)
	for verb in ([?]string{"connect ", "login ", "signin ", "sign-in ", "auth ", "add "}) {
		if strings.has_prefix(low, verb) {
			arg = strings.trim_space(arg[len(verb):])
			auto_connect = true
			break
		}
	}
	field_clear(&app.composer_field)
	mention_popup_close(&app.mention_popup)
	mcpx_palette_open(app, arg, auto_connect)
	return true
}

// When `/mcp connect slack` opened the palette before the daemon answered `mcpx_get`, fire as soon
// as the list arrives. `have_imports` is true once the matching `mcpx_imports` event arrived.
mcpx_palette_on_state :: proc(app: ^App_State, have_imports := false) {
	if g_mcpx_pal.open && g_mcpx_pal.auto_signin_n > 0 {
		mcpx_palette_try_auto_connect(app, have_imports)
	}
}

@(private = "file")
mcpx_palette_try_auto_connect :: proc(app: ^App_State, have_imports: bool) {
	p := &g_mcpx_pal
	if app == nil || p.auto_signin_n == 0 do return
	want := strings.clone(string(p.auto_signin[:p.auto_signin_n]), context.temp_allocator)
	if strings.equal_fold(want, "all") {
		p.auto_signin_n = 0
		field_clear(&p.field)
		// Always pass import=true so `/mcp connect all` works even before `mcpx_imports` arrives.
		mcpx_client_connect_all(&app.client, true, mcpx_active_cwd(app))
		return
	}
	// 1. Existing server matching `want` that needs sign-in or is off/failed
	for &s in g_mcpx_ui.servers {
		if !strings.equal_fold(s.name, want) && !strings.equal_fold(s.preset, want) && !contains_ci(s.name, want) do continue
		p.auto_signin_n = 0
		if !s.enabled {
			s.enabled = true
			_ = daemon_client_write_line(&app.client, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","enabled":true}}}}`, s.id))
		}
		if mcpx_ui_offers_sign_in(&s) || (len(s.url) > 0 && s.auth != "headers" && !s.signed_in) {
			mcpx_client_send_id(&app.client, "mcpx_signin", s.id)
		} else {
			mcpx_client_send_id(&app.client, "mcpx_check", s.id)
		}
		return
	}
	// 2. Discovered import matching `want` (wait for `mcpx_imports` before falling through to presets)
	for &m in g_mcpx_ui.imports {
		if !strings.equal_fold(m.name, want) && !contains_ci(m.name, want) do continue
		p.auto_signin_n = 0
		mcpx_client_import_one(&app.client, m.name, m.from, mcpx_active_cwd(app))
		return
	}
	if !have_imports do return
	p.auto_signin_n = 0
	// 3. Preset matching `want`
	for pr in MCPX_PRESETS {
		if !strings.equal_fold(pr.key, want) && !strings.equal_fold(pr.name, want) do continue
		if pr.auth == .Headers || pr.key == OBSIDIAN_PRESET_KEY {
			mcpx_palette_open_settings(app, pr.key)
		} else {
			mcpx_client_add_preset(&app.client, pr.key)
		}
		return
	}
}

@(private = "file")
mcpx_palette_open_settings :: proc(app: ^App_State, preset_form := "") {
	mcpx_palette_close(app)
	app.settings_tab = .Mcp
	if !behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) {
		_ = behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		trigger_overlay_entrance(app)
	}
	if len(preset_form) > 0 do mcpx_settings_open_form(preset_form)
	mcpx_client_get(&app.client, mcpx_active_cwd(app))
}

@(private = "file")
mcpx_pal_looks_like_target :: proc(q: string) -> bool {
	t := strings.trim_space(q)
	if len(t) == 0 do return false
	if strings.has_prefix(t, "https://") || strings.has_prefix(t, "http://") do return len(t) > 10
	for pfx in ([?]string{"npx ", "uvx ", "bunx ", "node ", "python ", "python3 ", "docker ", "/"}) {
		if strings.has_prefix(t, pfx) && len(t) > len(pfx) + 1 do return true
	}
	return false
}

@(private = "file")
mcpx_pal_matches :: proc(q, a, b: string) -> bool {
	if len(q) == 0 do return true
	if _, ok := folder_fuzzy(q, a); ok do return true
	if len(b) > 0 {
		if _, ok := folder_fuzzy(q, b); ok do return true
	}
	return false
}

@(private = "file")
mcpx_pal_has_url :: proc(u: ^Mcpx_Ui, url: string) -> bool {
	want := strings.trim_right(strings.trim_space(url), "/")
	if len(want) == 0 do return false
	for &s in u.servers do if strings.trim_right(strings.trim_space(s.url), "/") == want do return true
	return false
}

@(private = "file")
mcpx_pal_import_has_url :: proc(u: ^Mcpx_Ui, url: string) -> bool {
	want := strings.trim_right(strings.trim_space(url), "/")
	if len(want) == 0 do return false
	for &m in u.imports do if strings.trim_right(strings.trim_space(m.url), "/") == want do return true
	return false
}

mcpx_pal_build_rows :: proc(p: ^Mcpx_Palette, u: ^Mcpx_Ui) {
	q := strings.trim_space(field_str(&p.field))
	p.row_count = 0
	push :: proc(p: ^Mcpx_Palette, r: Mcpx_Pal_Row) {
		if p.row_count < MCPX_PAL_MAX {
			p.rows[p.row_count] = r
			p.row_count += 1
		}
	}

	if mcpx_pal_looks_like_target(q) && !mcpx_pal_has_url(u, q) {
		push(p, Mcpx_Pal_Row{kind = .Add_Raw, section = 0})
	}
	for &s, i in u.servers {
		if mcpx_pal_matches(q, s.name, len(s.url) > 0 ? s.url : s.command) {
			push(p, Mcpx_Pal_Row{kind = .Server, server_idx = i, section = 1})
		}
	}
	for &m, i in u.imports {
		if mcpx_pal_matches(q, m.name, m.from) {
			push(p, Mcpx_Pal_Row{kind = .Import, import_idx = i, section = 2})
		}
	}
	for pr, i in MCPX_PRESETS {
		if len(q) == 0 && (mcpx_pal_has_url(u, pr.url) || mcpx_pal_import_has_url(u, pr.url)) do continue
		if mcpx_pal_matches(q, pr.name, pr.key) {
			push(p, Mcpx_Pal_Row{kind = .Preset, preset_idx = i, section = 3})
		}
	}
	if p.row_count == 0 do p.sel = 0
	else do p.sel = clamp(p.sel, 0, p.row_count - 1)
}

@(private = "file")
mcpx_pal_activate :: proc(app: ^App_State, idx: int) {
	p := &g_mcpx_pal
	u := &g_mcpx_ui
	if idx < 0 || idx >= p.row_count do return
	row := p.rows[idx]
	switch row.kind {
	case .Add_Raw:
		q := strings.trim_space(field_str(&p.field))
		j := mcpx_ui_form_json("", "", q, "")
		if len(j) > 0 {
			u.after_add = true
			u.count_added = len(u.servers)
			_ = daemon_client_write_line(&app.client, j)
			field_clear(&p.field)
		}
	case .Server:
		if row.server_idx < 0 || row.server_idx >= len(u.servers) do return
		s := &u.servers[row.server_idx]
		if !s.enabled {
			s.enabled = true
			_ = daemon_client_write_line(&app.client, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","enabled":true}}}}`, s.id))
			if mcpx_ui_offers_sign_in(s) {
				mcpx_client_send_id(&app.client, "mcpx_signin", s.id)
			} else {
				mcpx_client_send_id(&app.client, "mcpx_check", s.id)
			}
		} else if mcpx_ui_offers_sign_in(s) {
			mcpx_client_send_id(&app.client, "mcpx_signin", s.id)
		} else if s.status == "failed" {
			mcpx_client_send_id(&app.client, "mcpx_check", s.id)
		} else {
			s.enabled = false
			_ = daemon_client_write_line(&app.client, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","enabled":false}}}}`, s.id))
		}
	case .Import:
		if row.import_idx < 0 || row.import_idx >= len(u.imports) do return
		m := &u.imports[row.import_idx]
		mcpx_client_import_one(&app.client, m.name, m.from, mcpx_active_cwd(app))
	case .Preset:
		if row.preset_idx < 0 || row.preset_idx >= len(MCPX_PRESETS) do return
		pr := MCPX_PRESETS[row.preset_idx]
		if pr.auth == .Headers || pr.key == OBSIDIAN_PRESET_KEY {
			mcpx_palette_open_settings(app, pr.key)
		} else {
			mcpx_client_add_preset(&app.client, pr.key)
		}
	}
}

@(private = "file")
mcpx_pal_ensure_visible :: proc(p: ^Mcpx_Palette) {
	if p.list_r.h <= 0 || p.row_count == 0 do return
	r := p.rows[p.sel].rect
	if r.h <= 0 do return
	if r.y < p.list_r.y + 4 {
		p.scroll = max(0, p.scroll - (p.list_r.y + 4 - r.y))
	} else if r.y + r.h > p.list_r.y + p.list_r.h - 4 {
		p.scroll += (r.y + r.h) - (p.list_r.y + p.list_r.h - 4)
	}
}

mcpx_palette_event :: proc(app: ^App_State, ev: Event, width, height: f32) -> bool {
	p := &g_mcpx_pal
	if !p.open do return false
	#partial switch ev.kind {
	case .Mouse_Move:
		p.last_mx, p.last_my = ev.x, ev.y
		for i in 0 ..< p.row_count {
			if rect_contains(p.rows[i].rect, ev.x, ev.y) && rect_contains(p.list_r, ev.x, ev.y) {
				p.sel = i
				break
			}
		}
		return true
	case .Scroll:
		if rect_contains(p.list_r, ev.x, ev.y) {
			p.scroll = max(0, p.scroll - ev.dy * 24.0)
		}
		return true
	case .Mouse_Down:
		if !rect_contains(p.panel_r, ev.x, ev.y) {
			mcpx_palette_close(app)
			return true
		}
		if p.signin_all_r.w > 0 && rect_contains(p.signin_all_r, ev.x, ev.y) && rect_contains(p.list_r, ev.x, ev.y) {
			mcpx_client_connect_all(&app.client, false, mcpx_active_cwd(app))
			return true
		}
		if p.import_all_r.w > 0 && rect_contains(p.import_all_r, ev.x, ev.y) && rect_contains(p.list_r, ev.x, ev.y) {
			mcpx_client_connect_all(&app.client, true, mcpx_active_cwd(app))
			return true
		}
		if p.settings_r.w > 0 && rect_contains(p.settings_r, ev.x, ev.y) {
			mcpx_palette_open_settings(app)
			return true
		}
		for i in 0 ..< p.row_count {
			if rect_contains(p.rows[i].rect, ev.x, ev.y) && rect_contains(p.list_r, ev.x, ev.y) {
				p.sel = i
				if p.rows[i].turn_off_r.w > 0 && rect_contains(p.rows[i].turn_off_r, ev.x, ev.y) {
					if p.rows[i].kind == .Server && p.rows[i].server_idx >= 0 && p.rows[i].server_idx < len(g_mcpx_ui.servers) {
						s := &g_mcpx_ui.servers[p.rows[i].server_idx]
						s.enabled = false
						mcpx_client_set_enabled(&app.client, s.id, false)
					}
					return true
				}
				mcpx_pal_activate(app, i)
				return true
			}
		}
		return true
	case .Mouse_Up:
		return true
	case .Key_Down:
		has_cmd := (ev.mods & MOD_CMD) != 0
		#partial switch ev.key {
		case .Escape:
			mcpx_palette_close(app)
			return true
		case .Up:
			if p.row_count > 0 {
				p.sel = (p.sel + p.row_count - 1) % p.row_count
				mcpx_pal_ensure_visible(p)
			}
			return true
		case .Down:
			if p.row_count > 0 {
				p.sel = (p.sel + 1) % p.row_count
				mcpx_pal_ensure_visible(p)
			}
			return true
		case .Enter:
			mcpx_pal_activate(app, p.sel)
			return true
		case .V:
			if has_cmd {
				buf: [4096]u8
				n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
				if n > 0 {
					field_append_text(&p.field, strings.trim_space(string(buf[:n])))
					p.scroll = 0
				}
				return true
			}
		case .C, .X:
			if has_cmd {
				sel := field_selected_text(&p.field)
				if len(sel) > 0 {
					b := transmute([]u8)sel
					diri_os_clipboard_set(raw_data(b), i32(len(b)))
					if ev.key == .X do field_delete_selection(&p.field)
				}
				return true
			}
		}
		field_handle_event(&p.field, ev)
		p.scroll = 0
		return true
	case .Text:
		field_handle_event(&p.field, ev)
		p.scroll = 0
		return true
	}
	return false
}

mcpx_palette_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height, mx, my, dt: f32, out_ime_rect: ^[4]f32) -> (anim: bool) {
	p := &g_mcpx_pal
	if !p.open do return false
	u := &g_mcpx_ui
	loc := app.locale
	now := diri_now_unix()
	mcpx_pal_build_rows(p, u)

	if spring_step(&p.scale, dt, 0.13) do anim = true

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)

	pw := min(width - 48.0, 520.0)
	max_h := min(height - 96.0, 520.0)
	SEARCH_H :: f32(46)
	FOOTER_H :: f32(36)
	ROW_H :: f32(46)
	SEC_H :: f32(28)

	// Content height calculation so the panel fits compactly when there are few items.
	content_h: f32 = 8
	last_sec: u8 = 255
	for i in 0 ..< p.row_count {
		sec := p.rows[i].section
		if sec != last_sec {
			if sec > 0 && last_sec != 255 do content_h += 6
			if sec > 0 do content_h += SEC_H
			last_sec = sec
		}
		content_h += ROW_H + 2
	}
	if p.row_count == 0 do content_h = 64
	content_h += 6

	ph := clamp(SEARCH_H + content_h + FOOTER_H, 160.0, max_h)
	px := (width - pw) * 0.5
	py := clamp((height - ph) * 0.28, 48.0, max(48.0, height - ph - 32.0))
	p.panel_r = Rect{px, py, pw, ph}

	draw_surface(dl, p.panel_r, 4, 14.0, th, 2)

	// Search / quick-add input
	sr := Rect{px, py, pw, SEARCH_H}
	draw_mcp_icon(dl, px + 22, py + SEARCH_H * 0.5, th.text_muted)
	ir := Rect{px + 38, py + 7, pw - 50, SEARCH_H - 14}
	draw_ff_text_input(dl, ir, &p.field, "Search MCP servers, or paste a URL or command…", true, th, out_ime_rect, 8.0, true)
	draw_rect(dl, Rect{px, py + SEARCH_H, pw, 1}, th.border)

	// List viewport
	p.list_r = Rect{px, py + SEARCH_H + 1, pw, max(40.0, ph - SEARCH_H - FOOTER_H - 2)}
	max_scroll := max(0.0, content_h - p.list_r.h)
	p.scroll = clamp(p.scroll, 0, max_scroll)

	old_clip := dl.clip
	_ = clip_push(dl, p.list_r)
	old_fade := scroll_fade_push(dl, p.list_r, p.scroll, content_h)

	p.signin_all_r = {}
	p.import_all_r = {}
	pending_signins := mcpx_ui_pending_signins(u)
	y := p.list_r.y + 8 - p.scroll
	last_sec = 255
	if p.row_count == 0 {
		draw_text_ellipsized(dl, "No matching servers", px + 18, Rect{px + 18, y + 14, pw - 36, 22}, pw - 36, 13.0, th.text_muted, .Regular)
	}
	for i in 0 ..< p.row_count {
		row := &p.rows[i]
		if row.section != last_sec {
			if row.section > 0 && last_sec != 255 do y += 6
			if row.section > 0 {
				sec_title := ""
				switch row.section {
				case 1: sec_title = "Servers"
				case 2: sec_title = "From other tools"
				case 3: sec_title = "Connect"
				}
				draw_text_ellipsized(dl, sec_title, px + 16, Rect{px + 16, y + 5, pw - 160, 18}, pw - 160, 11.5, th.text_muted, .Medium)
				if row.section == 1 && pending_signins >= 2 {
					lbl := fmt.tprintf("Sign in to all (%d)", pending_signins)
					bw := measure_text(lbl, 12.0, .Regular) + 18
					br := Rect{px + pw - 18 - bw, y + 2, bw, 22}
					p.signin_all_r = br
					draw_ff_button(dl, br, lbl, .Primary, th, .Compact, rect_contains(br, mx, my) && rect_contains(p.list_r, mx, my), false, false)
				} else if row.section == 2 && len(u.imports) >= 2 {
					lbl := "Connect all"
					bw := measure_text(lbl, 12.0, .Regular) + 18
					br := Rect{px + pw - 18 - bw, y + 2, bw, 22}
					p.import_all_r = br
					draw_ff_button(dl, br, lbl, pending_signins >= 2 ? .Ghost : .Primary, th, .Compact, rect_contains(br, mx, my) && rect_contains(p.list_r, mx, my), false, false)
				}
				y += SEC_H
			}
			last_sec = row.section
		}

		rr := Rect{px + 8, y, pw - 16, ROW_H}
		row.rect = rr
		row.action_r = {}
		row.turn_off_r = {}
		is_sel := i == p.sel
		if is_sel do draw_rect(dl, rr, th.hover_fill, 9.0)

		tx := rr.x + 12
		right_edge := rr.x + rr.w - 10
		switch row.kind {
		case .Add_Raw:
			q := strings.trim_space(field_str(&p.field))
			bl := mtr(loc, .Add_Btn)
			bw := measure_text(bl, 12.5, .Regular) + 22
			br := Rect{right_edge - bw, rr.y + 11, bw, 24}
			row.action_r = br
			draw_ff_button(dl, br, bl, .Primary, th, .Compact, rect_contains(br, mx, my), false, false)
			tw := br.x - tx - 10
			is_url := strings.has_prefix(q, "https://") || strings.has_prefix(q, "http://")
			draw_text_ellipsized(dl, fmt.tprintf("Add %s", q), tx, Rect{tx, rr.y + 6, tw, 20}, tw, 13.0, th.text, .Medium)
			draw_text_ellipsized(dl, is_url ? "Remote server" : "Local command", tx, Rect{tx, rr.y + 25, tw, 16}, tw, 11.5, th.text_muted, .Regular)

		case .Server:
			if row.server_idx < len(u.servers) {
				s := &u.servers[row.server_idx]
				if s.enabled && mcpx_ui_offers_sign_in(s) {
					bl := mtr(loc, .Sign_In)
					bw := measure_text(bl, 12.5, .Regular) + 22
					br := Rect{right_edge - bw, rr.y + 11, bw, 24}
					row.action_r = br
					draw_ff_button(dl, br, bl, is_sel ? .Primary : .Outline, th, .Compact, rect_contains(br, mx, my), false, false)
					right_edge = br.x - 6

					ol := mtr(loc, .Turn_Off)
					ow := measure_text(ol, 12.5, .Regular) + 18
					if right_edge - ow - tx >= 120 {
						or := Rect{right_edge - ow, rr.y + 11, ow, 24}
						row.turn_off_r = or
						draw_ff_button(dl, or, ol, .Ghost, th, .Compact, rect_contains(or, mx, my), false, false)
						right_edge = or.x - 10
					} else {
						right_edge -= 4
					}
				} else if s.enabled && s.status == "failed" {
					bl := "Retry"
					bw := measure_text(bl, 12.5, .Regular) + 22
					br := Rect{right_edge - bw, rr.y + 11, bw, 24}
					row.action_r = br
					draw_ff_button(dl, br, bl, .Outline, th, .Compact, rect_contains(br, mx, my), false, false)
					right_edge = br.x - 10
				} else {
					sw := Rect{right_edge - skin_switch_w(), rr.y + 13, skin_switch_w(), 20}
					row.action_r = sw
					draw_settings_switch(dl, sw, s.enabled, rect_contains(sw, mx, my), th)
					right_edge = sw.x - 10
				}
				tw := right_edge - tx
				draw_text_ellipsized(dl, s.name, tx, Rect{tx, rr.y + 6, tw, 20}, tw, 13.0, th.text, .Regular)
				words, bad := mcpx_ui_status_words(loc, s, now)
				draw_text_ellipsized(dl, words, tx, Rect{tx, rr.y + 25, tw, 16}, tw, 11.5, bad ? th.text_secondary : th.text_muted, .Regular)
			}

		case .Import:
			if row.import_idx < len(u.imports) {
				m := &u.imports[row.import_idx]
				bl := "Connect"
				bw := measure_text(bl, 12.5, .Regular) + 22
				br := Rect{right_edge - bw, rr.y + 11, bw, 24}
				row.action_r = br
				draw_ff_button(dl, br, bl, is_sel ? .Primary : .Outline, th, .Compact, rect_contains(br, mx, my), false, false)
				tw := br.x - tx - 10
				draw_text_ellipsized(dl, m.name, tx, Rect{tx, rr.y + 6, tw, 20}, tw, 13.0, th.text, .Regular)
				draw_text_ellipsized(dl, m.from, tx, Rect{tx, rr.y + 25, tw, 16}, tw, 11.5, th.text_muted, .Regular)
			}

		case .Preset:
			if row.preset_idx < len(MCPX_PRESETS) {
				pr := MCPX_PRESETS[row.preset_idx]
				bl := "Connect"
				bw := measure_text(bl, 12.5, .Regular) + 22
				br := Rect{right_edge - bw, rr.y + 11, bw, 24}
				row.action_r = br
				draw_ff_button(dl, br, bl, is_sel ? .Primary : .Outline, th, .Compact, rect_contains(br, mx, my), false, false)
				tw := br.x - tx - 10
				draw_text_ellipsized(dl, pr.name, tx, Rect{tx, rr.y + 6, tw, 20}, tw, 13.0, th.text, .Regular)
				sub := len(pr.url) > 0 ? url_host(pr.url) : (pr.key == OBSIDIAN_PRESET_KEY ? "Local vault" : "Local")
				draw_text_ellipsized(dl, sub, tx, Rect{tx, rr.y + 25, tw, 16}, tw, 11.5, th.text_muted, .Regular)
			}
		}
		y += ROW_H + 2
	}

	dl.fade = old_fade
	dl.clip = old_clip

	// Footer
	fy := py + ph - FOOTER_H
	draw_rect(dl, Rect{px, fy, pw, 1}, th.border)
	slbl := "Manage in Settings"
	sw := measure_text(slbl, 12.0, .Regular) + 18
	p.settings_r = Rect{px + pw - 10 - sw, fy + 6, sw, 24}
	draw_ff_button(dl, p.settings_r, slbl, .Ghost, th, .Compact, rect_contains(p.settings_r, mx, my), false, false)
	hint := "Return to connect · Esc to close"
	draw_text_ellipsized(dl, hint, px + 14, Rect{px + 14, fy + 9, p.settings_r.x - px - 22, 18}, p.settings_r.x - px - 22, 11.5, th.text_muted, .Regular)

	_ = time.tick_now
	return anim
}
