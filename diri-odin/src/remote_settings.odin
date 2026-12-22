package diri

// Settings › Hosts, in the Events page's shape: the page's one action ("Connect a host…") on top,
// then one row per host: glyph and name, its status in words (latency, or when it was last seen),
// and a short list of facts from the host's helper (system, CPU, memory, disk, sessions, agent
// CLIs; remote_stats.odin). A host that is not connected offers Connect as a quiet text action;
// Remove sits in the row's ⋯ menu and asks again when sessions still run there.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

SETTINGS_TAB_HOSTS :: 6
SETTINGS_TAB_COUNT :: 13

// Rail position of a settings tab.
settings_nav_pos :: proc(tab: int) -> int {
	pos := settings_nav_order(tab)
	above := pos
	for t in 0 ..< SETTINGS_TAB_COUNT do if !settings_tab_here(t) && settings_nav_order(t) < pos do above -= 1
	return above
}

// Whether this system has what the page is for (platform.odin).
settings_tab_here :: proc(tab: int) -> bool {
	switch tab {
	case SETTINGS_TAB_CUA:   return HAS_COMPUTER_USE
	case SETTINGS_TAB_PHONE: return HAS_PHONE
	case SETTINGS_TAB_ABOUT: return false // the version closes out General (settings_simple.odin)
	}
	return true
}

settings_nav_order :: proc(tab: int) -> int {
	switch tab {
	case SETTINGS_TAB_CUA:      return 2 // cua_settings.odin
	case 2:                     return 3 // Usage
	case SETTINGS_TAB_ACCOUNTS: return 4
	case SETTINGS_TAB_MCP:      return 5 // mcpx_settings.odin
	case 3:                     return 6 // Events
	case 4:                     return 7 // Notifications
	case SETTINGS_TAB_HOSTS:    return 8
	case SETTINGS_TAB_PHONE:    return 9
	case SETTINGS_TAB_KEYBOARD: return 10 // keys_settings.odin
	case SETTINGS_TAB_PLUGINS:  return 11 // plugin_settings.odin
	case SETTINGS_TAB_ABOUT:    return 12
	}
	return tab
}

REMOTE_SET_MAX :: 16

Remote_Settings_State :: struct {
	count:     int,
	row_r:     [REMOTE_SET_MAX]Rect,
	connect_r: [REMOTE_SET_MAX]Rect,
	more_r:    [REMOTE_SET_MAX]Rect,
	add_r:     Rect,
	// ⋯ menu
	menu_open: bool,
	menu_host: int,
	confirm:   bool, // second step: the host still has sessions
	menu_r:    Rect,
	item_r:    Rect, // Remove (or the confirming Remove)
	anchor:    Rect,
	drawn_at:  time.Tick, // remote_settings_refresh
	asked_at:  time.Tick,
}

g_rset: Remote_Settings_State

remote_host_session_count :: proc(host: string) -> int {
	n := 0
	for r in g_remote.records do if r.host == host do n += 1
	return n
}

@(private = "file")
remote_sessions_label :: proc(loc: Locale, n: int) -> string {
	if n <= 0 do return ""
	return n == 1 ? rtr(loc, .Sessions_1) : fmt.tprintf(rtr(loc, .Sessions_N), n)
}

remote_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	loc := app.locale
	px := pane_r.x + 28
	pw := max(260.0, pane_r.w - 56)
	live := is_top && !g_rset.menu_open
	if g_rset.menu_host >= len(g_remote.hosts) do g_rset.menu_open = false
	remote_settings_refresh()

	add_lbl := rtr(loc, .Connect_Host)
	g_rset.add_r = Rect{px, pane_r.y + 62, measure_text(add_lbl, 12.5, .Regular) + 28, 30}
	draw_ff_button(dl, g_rset.add_r, add_lbl, .Outline, th, .Compact, live && rect_contains(g_rset.add_r, mx, my), false, false)

	// Rows share the button's left edge; the glyph and the name share one line.
	HEAD_H :: 22.0
	LINE_H :: 19.0
	y := g_rset.add_r.y + g_rset.add_r.h + 14
	g_rset.count = 0
	now := diri_now_unix()
	label_w: f32 = 0
	for k in ([]Remote_Str{.F_System, .F_Cpu, .F_Memory, .F_Disk, .F_Sessions, .F_Agents}) do label_w = max(label_w, measure_text(rtr(loc, k), 12.0, .Regular))
	for h, i in g_remote.hosts {
		if i >= REMOTE_SET_MAX do break
		cn := g_remote.conns[i]
		st := remote_host_state(h.name)
		stats := remote_conn_stats(cn)
		facts := remote_settings_facts(app, cn, st, stats, h.name)
		row_h := 10 + HEAD_H + LINE_H + f32(len(facts)) * LINE_H + (len(facts) > 0 ? 6 : 0) + 8
		rr := Rect{px, y, pw, row_h}
		more_r := Rect{rr.x + rr.w - 34, rr.y + 9, 26, 24}
		g_rset.row_r[i] = rr
		g_rset.more_r[i] = more_r
		g_rset.connect_r[i] = {}
		menu_here := g_rset.menu_open && g_rset.menu_host == i
		hov := live && rect_contains(rr, mx, my)
		if hov || menu_here do draw_rect(dl, rr, th.hover_fill, 10.0)

		head := Rect{rr.x, rr.y + 10, rr.w, HEAD_H}
		draw_ui_icon(dl, .Server, rr.x + 18, head.y + head.h * 0.5 + 1.0, 14.0, st == .Online ? th.text_secondary : th.text_muted)
		tx := rr.x + 38
		tw := rr.w - 38 - 140
		draw_text_ellipsized(dl, h.name, tx, Rect{tx, head.y, tw, head.h}, tw, 13.0, th.text, .Medium)

		// Status in words: latency when connected, last seen when not.
		status := remote_state_label(app, st)
		if st == .Online && stats.have {
			status = fmt.tprintf(rtr(loc, .Latency), status, int(stats.rtt_ms + 0.5))
		} else if st != .Online {
			if ls := remote_host_last_seen(i); ls > 0 do status = fmt.tprintf(rtr(loc, .Last_Seen), status, remote_fmt_ago(loc, now - ls))
		}
		sr := Rect{tx, head.y + head.h, tw, LINE_H}
		sw := draw_text_ellipsized(dl, status, tx, sr, tw, 12.0, st == .Online ? th.text_muted : remote_state_color(st, th), .Regular)
		// Why it is not connected (ssh's own words) is one hover away.
		if st != .Online do tip_hov(live && rect_contains(Rect{tx, sr.y, sw, sr.h}, mx, my), Rect{tx, sr.y, sw, sr.h}, remote_host_tip(app, h.name), "", 500 + i)

		fy := sr.y + LINE_H + 4
		vx := tx + label_w + 16
		for f in facts {
			r := Rect{tx, fy, label_w, LINE_H}
			draw_text_ellipsized(dl, f.label, tx, r, label_w, 12.0, th.text_muted, .Regular)
			vw := rr.x + rr.w - 12 - vx
			draw_text_ellipsized(dl, f.value, vx, Rect{vx, fy, vw, LINE_H}, vw, 12.0, th.text_secondary, .Regular)
			fy += LINE_H
		}

		// Connect: only when not connected, as a quiet text action left of the ⋯ slot.
		if st != .Online {
			cl := rtr(loc, .Connect)
			cw := measure_text(cl, 12.0, .Regular) + 20
			cr := Rect{more_r.x - 6 - cw, more_r.y, cw, 24}
			g_rset.connect_r[i] = cr
			draw_ff_button(dl, cr, cl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
		}
		if hov || menu_here {
			mh := live && rect_contains(more_r, mx, my)
			if mh || menu_here do draw_rect(dl, more_r, menu_here ? th.active_fill : th.hover_fill, 6.0)
			draw_ui_icon(dl, .Dots_Horizontal, more_r.x + more_r.w * 0.5, more_r.y + more_r.h * 0.5, 13.0, mh || menu_here ? th.text : th.text_muted)
			tip_hov(mh, more_r, tr(loc, .Ev_More), "", 560 + i)
		}
		y += row_h + 2
		g_rset.count = i + 1
	}

	// ⋯ menu: Remove; with sessions still on the host, a second step says what happens to them.
	if g_rset.menu_open {
		hi := g_rset.menu_host
		name := g_remote.hosts[hi].name
		n := remote_host_session_count(name)
		note := ""
		if g_rset.confirm {
			note = n == 1 ? fmt.tprintf(rtr(loc, .Keep_Running_1), name) : fmt.tprintf(rtr(loc, .Keep_Running_N), n, name)
		}
		w := max(196.0, g_rset.confirm ? measure_text(note, 12.0, .Regular) + 28 : 0)
		h: f32 = g_rset.confirm ? 30 + 30 + 12 : 30 + 12
		a := g_rset.anchor
		x := a.x + a.w - w
		my0 := a.y + a.h + 4
		if my0 + h > pane_r.y + pane_r.h - 8 do my0 = a.y - h - 4
		g_rset.menu_r = Rect{x, my0, w, h}
		draw_surface(dl, g_rset.menu_r, 4, 12.0, th, 2)
		iy := my0 + 6
		if g_rset.confirm {
			draw_text_ellipsized(dl, note, x + 16, Rect{x + 16, iy, w - 24, 28}, w - 24, 12.0, th.text_muted, .Regular)
			iy += 30
		}
		g_rset.item_r = Rect{x + 6, iy, w - 12, 28}
		ih := is_top && rect_contains(g_rset.item_r, mx, my)
		if ih do draw_rect(dl, g_rset.item_r, th.hover_fill, 8.0)
		draw_text_ellipsized(dl, rtr(loc, .Remove), x + 16, g_rset.item_r, w - 24, 13.0, rgba_hex(0xEF4444), .Regular)
	}
}

Remote_Fact :: struct {
	label, value: string,
}

// What the page says about one host: the helper's facts while connected; offline, only what is
// known here (the sessions this app has there).
remote_settings_facts :: proc(app: ^App_State, cn: ^Remote_Conn, st: Remote_Host_State, s: Remote_Stats, host: string) -> []Remote_Fact {
	loc := app.locale
	out := make([dynamic]Remote_Fact, 0, 6, context.temp_allocator)
	if st != .Online || !s.have {
		if n := remote_host_session_count(host); n > 0 do append(&out, Remote_Fact{rtr(loc, .F_Sessions), remote_sessions_label(loc, n)})
		return out[:]
	}
	h := s.h
	os_name, arch := "", ""
	if cn != nil {
		sync.mutex_lock(&cn.mu)
		os_name = strings.clone(cn.host_os, context.temp_allocator)
		arch = strings.clone(cn.host_arch, context.temp_allocator)
		sync.mutex_unlock(&cn.mu)
	}
	sys := remote_fmt_system(os_name, arch)
	if h.uptime_s > 0 do sys = strings.concatenate({sys, " · ", fmt.tprintf(rtr(loc, .Up), remote_fmt_span(loc, i64(h.uptime_s)))}, context.temp_allocator)
	append(&out, Remote_Fact{rtr(loc, .F_System), sys})
	if h.cores > 0 do append(&out, Remote_Fact{rtr(loc, .F_Cpu), fmt.tprintf(rtr(loc, .Cores_Load), int(h.cores), fmt.tprintf("%.2f", f64(h.load_milli) / 1000))})
	if h.mem_total > 0 {
		v := h.mem_avail > 0 ? fmt.tprintf(rtr(loc, .Mem_Used), remote_fmt_bytes(h.mem_total - min(h.mem_avail, h.mem_total)), remote_fmt_bytes(h.mem_total)) : fmt.tprintf(rtr(loc, .Mem_Total), remote_fmt_bytes(h.mem_total))
		append(&out, Remote_Fact{rtr(loc, .F_Memory), v})
	}
	if h.disk_total > 0 do append(&out, Remote_Fact{rtr(loc, .F_Disk), fmt.tprintf(rtr(loc, .Disk_Free), remote_fmt_bytes(h.disk_free), remote_fmt_bytes(h.disk_total))})
	append(&out, Remote_Fact{rtr(loc, .F_Sessions), fmt.tprintf(rtr(loc, .Running), int(h.sessions))})
	if a := remote_fmt_agents(h.agents); len(a) > 0 do append(&out, Remote_Fact{rtr(loc, .F_Agents), a})
	return out[:]
}

// Asks for fresh facts when the page opens and every REMOTE_STATS_EVERY_S while it is drawn
// (sooner while a connected host has not answered yet). Never runs while the page is closed.
remote_settings_refresh :: proc() {
	now := time.tick_now()
	reopened := g_rset.drawn_at == {} || time.duration_seconds(time.tick_diff(g_rset.drawn_at, now)) > 1.5
	g_rset.drawn_at = now
	every := REMOTE_STATS_EVERY_S
	for cn in g_remote.conns {
		remote_conn_hold(cn, REMOTE_HOLD_MS) // the page is open: keep hosts connected while it is
		if cn == nil || remote_conn_state(cn) != .Online do continue
		s := remote_conn_stats(cn)
		if !s.have || !s.h.agents_ready do every = 2.0
	}
	since := time.duration_seconds(time.tick_diff(g_rset.asked_at, now))
	if reopened || g_rset.asked_at == {} || since >= every {
		remote_stats_request_all()
		g_rset.asked_at = now
		since = 0
	}
	diri_os_request_render_after((every - since) * 1000 + 50)
}

// True when the click hit a Hosts control (an open menu takes every click).
remote_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_rset.menu_open {
		if rect_contains(g_rset.item_r, x, y) && g_rset.menu_host < len(g_remote.hosts) {
			name := g_remote.hosts[g_rset.menu_host].name
			if !g_rset.confirm && remote_host_session_count(name) > 0 {
				g_rset.confirm = true
				return true
			}
			remote_remove_host(name)
			sbg_mark_dirty(app, true)
		}
		g_rset.menu_open = false
		g_rset.confirm = false
		return true
	}
	if rect_contains(g_rset.add_r, x, y) {
		remote_palette_enter(app) // closes Settings, opens the ⌘K hosts page
		return true
	}
	for i in 0 ..< min(g_rset.count, len(g_remote.hosts)) {
		if g_rset.connect_r[i].w > 0 && rect_contains(g_rset.connect_r[i], x, y) {
			if cn := g_remote.conns[i]; cn != nil do remote_conn_kick(cn) // retry now, not after back-off
			return true
		}
		if rect_contains(g_rset.more_r[i], x, y) {
			g_rset.menu_open = true
			g_rset.menu_host = i
			g_rset.confirm = false
			g_rset.anchor = g_rset.more_r[i]
			return true
		}
	}
	return false
}

// Esc closes the ⋯ menu before the dialog.
remote_settings_escape :: proc() -> bool {
	if !g_rset.menu_open do return false
	g_rset.menu_open = false
	g_rset.confirm = false
	return true
}
