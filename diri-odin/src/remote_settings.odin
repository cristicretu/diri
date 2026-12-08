package diri

// Settings › Hosts, in the Events page's shape: the page's one action ("Connect a host…") on top,
// then one row per host: glyph, name, and a muted line with its session count, plus the state
// word only when it is not connected. A host that is not connected offers Connect as a quiet text
// action; Remove sits in the row's ⋯ menu and asks again when sessions still run there.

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

	add_lbl := rtr(loc, .Connect_Host)
	g_rset.add_r = Rect{px, pane_r.y + 62, measure_text(add_lbl, 12.5, .Regular) + 28, 30}
	draw_ff_button(dl, g_rset.add_r, add_lbl, .Outline, th, .Compact, live && rect_contains(g_rset.add_r, mx, my), false, false)

	y := g_rset.add_r.y + g_rset.add_r.h + 18
	g_rset.count = 0
	for h, i in g_remote.hosts {
		if i >= REMOTE_SET_MAX do break
		row_h: f32 = 54
		rr := Rect{px - 10, y, pw + 20, row_h}
		more_r := Rect{rr.x + rr.w - 36, rr.y + 15, 26, 24}
		g_rset.row_r[i] = rr
		g_rset.more_r[i] = more_r
		g_rset.connect_r[i] = {}
		menu_here := g_rset.menu_open && g_rset.menu_host == i
		hov := live && rect_contains(rr, mx, my)
		if hov || menu_here do draw_rect(dl, rr, th.hover_fill, 10.0)

		st := remote_host_state(h.name)
		draw_ui_icon(dl, .Server, px + 8, rr.y + 18, 14.0, st == .Online ? th.text_secondary : th.text_muted)
		tx := px + 28
		right_w: f32 = 120
		tw := pw - 28 - right_w
		n := remote_host_session_count(h.name)
		sub := remote_sessions_label(loc, n)
		if len(sub) == 0 && st == .Online {
			draw_text_ellipsized(dl, h.name, tx, Rect{tx, rr.y, tw, row_h}, tw, 13.0, th.text, .Medium)
		} else {
			draw_text_ellipsized(dl, h.name, tx, Rect{tx, rr.y + 8, tw, 20}, tw, 13.0, th.text, .Medium)
			sr := Rect{tx, rr.y + 29, tw, 18}
			sx := tx
			if st != .Online {
				sw := draw_text_ellipsized(dl, remote_state_label(app, st), sx, sr, tw, 11.5, remote_state_color(st, th), .Regular)
				// Why it is not connected (ssh's own words) is one hover away.
				tip_hov(live && rect_contains(Rect{sx, sr.y, sw, sr.h}, mx, my), Rect{sx, sr.y, sw, sr.h}, remote_host_tip(app, h.name), "", 500 + i)
				sx += sw
				if len(sub) > 0 do sub = fmt.tprintf(" · %s", sub)
			}
			if len(sub) > 0 do draw_text_ellipsized(dl, sub, sx, sr, max(0, tx + tw - sx), 11.5, th.text_muted, .Regular)
		}

		// Connect: only when not connected, as a quiet text action left of the ⋯ slot.
		if st != .Online {
			cl := rtr(loc, .Connect)
			cw := measure_text(cl, 12.0, .Regular) + 20
			cr := Rect{more_r.x - 6 - cw, rr.y + 15, cw, 24}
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
			if cn := g_remote.conns[i]; cn != nil do remote_conn_wake(cn) // retry now, not after back-off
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
