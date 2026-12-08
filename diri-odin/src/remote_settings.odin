package diri

// Settings › Hosts: the machines in ~/.diri-odin/hosts.json, their link state, how many sessions
// run on each, and Connect / Remove. "Connect a host…" opens the ⌘K hosts page.

import "core:fmt"

SETTINGS_TAB_HOSTS :: 6
SETTINGS_TAB_COUNT :: 7

// Rail position of a settings tab: Hosts sits above About.
settings_nav_pos :: proc(tab: int) -> int {
	switch tab {
	case 5: return 6
	case 6: return 5
	}
	return tab
}

REMOTE_SET_MAX :: 16

Remote_Settings_Geom :: struct {
	count:     int,
	connect_r: [REMOTE_SET_MAX]Rect,
	remove_r:  [REMOTE_SET_MAX]Rect,
	add_r:     Rect,
}

g_rset: Remote_Settings_Geom

@(private = "file")
remote_host_session_count :: proc(host: string) -> int {
	n := 0
	for r in g_remote.records do if r.host == host do n += 1
	return n
}

remote_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	g_rset = {}
	px := pane_r.x + 28
	pw := max(100.0, pane_r.w - 56)
	y := pane_r.y + 84
	loc := app.locale
	if len(g_remote.hosts) == 0 {
		draw_text_ellipsized(dl, rtr(loc, .No_Hosts), px, Rect{px, y, pw, 20}, pw, 13.0, th.text_secondary, .Regular)
		y += 34
	}
	for h, i in g_remote.hosts {
		if i >= REMOTE_SET_MAX do break
		row := Rect{px, y, pw, 52}
		st := remote_host_state(h.name)
		col := remote_state_color(st, th)
		draw_ui_icon(dl, .Server, px + 8, y + 17, 13.0, st == .Online ? th.text_secondary : col)
		btn_w: f32 = 92
		rm_r := Rect{px + pw - btn_w, y + 8, btn_w, 28}
		cn_r := st == .Online ? Rect{} : Rect{rm_r.x - btn_w - 8, y + 8, btn_w, 28}
		text_w := max(60.0, (cn_r.w > 0 ? cn_r.x : rm_r.x) - 16 - (px + 24))
		draw_text_ellipsized(dl, h.name, px + 24, Rect{px + 24, y + 6, text_w, 20}, text_w, 13.5, th.text, .Regular)

		// "connected · 2 sessions"; the state word carries the state colour when it needs attention.
		sub_y := Rect{px + 24, y + 26, text_w, 18}
		sl := remote_state_label(app, st)
		sx := px + 24
		sx += draw_text_ellipsized(dl, sl, sx, sub_y, text_w, 12.0, st == .Online ? th.text_muted : col, .Regular)
		n := remote_host_session_count(h.name)
		if n > 0 {
			cnt := n == 1 ? rtr(loc, .Sessions_1) : fmt.tprintf(rtr(loc, .Sessions_N), n)
			rest := fmt.tprintf(" · %s", cnt)
			draw_text_ellipsized(dl, rest, sx, sub_y, max(0, px + 24 + text_w - sx), 12.0, th.text_muted, .Regular)
		}
		if st != .Online {
			sr := Rect{px + 24, y + 26, text_w, 18}
			tip_hov(is_top && rect_contains(sr, mx, my), sr, remote_host_tip(app, h.name), "", 500 + i)
		}

		if cn_r.w > 0 {
			hv := is_top && rect_contains(cn_r, mx, my)
			draw_ff_button(dl, cn_r, rtr(loc, .Connect), .Outline, th, .Compact, hv, false, false)
			tip_hov(hv, cn_r, rtr(loc, .Tip_Connect), "", 520 + i)
			g_rset.connect_r[i] = cn_r
		}
		hv := is_top && rect_contains(rm_r, mx, my)
		draw_ff_button(dl, rm_r, rtr(loc, .Remove), .Outline, th, .Compact, hv, false, false)
		tip_hov(hv, rm_r, rtr(loc, .Tip_Remove), "", 540 + i)
		g_rset.remove_r[i] = rm_r
		draw_rect(dl, Rect{px, row.y + row.h, pw, 1}, th.border)
		y += 53
		g_rset.count = i + 1
	}
	add_lbl := rtr(loc, .Connect_Host)
	aw := measure_text(add_lbl, 12.5, .Regular) + 32
	g_rset.add_r = Rect{px, y + 14, aw, 30}
	draw_ff_button(dl, g_rset.add_r, add_lbl, .Outline, th, .Compact, is_top && rect_contains(g_rset.add_r, mx, my), false, false)
}

// True when the click hit a Hosts control.
remote_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if rect_contains(g_rset.add_r, x, y) {
		remote_palette_enter(app) // closes Settings, opens the ⌘K hosts page
		return true
	}
	for i in 0 ..< g_rset.count {
		if i >= len(g_remote.hosts) do break
		if rect_contains(g_rset.connect_r[i], x, y) {
			if cn := g_remote.conns[i]; cn != nil do remote_conn_wake(cn) // retry now, not after back-off
			return true
		}
		if rect_contains(g_rset.remove_r[i], x, y) {
			remote_remove_host(g_remote.hosts[i].name)
			sbg_mark_dirty(app, true)
			return true
		}
	}
	return false
}
