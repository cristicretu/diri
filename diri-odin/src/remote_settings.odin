package diri

// Settings › Hosts, in the Events page's shape: the page's one action ("Connect a host…") on top,
// then one row per host: glyph and name, its status in words (latency, or when it was last seen),
// and a short list of facts from the host's helper (system, CPU, memory, disk, sessions, agent
// CLIs; remote_stats.odin). A host that is not connected offers Connect as a quiet text action;
// Set up… (remote_setup.odin) and Remove sit in the row's ⋯ menu; Remove asks again when sessions still run there.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

REMOTE_SET_MAX :: 16
REMOTE_ACC_ITEMS_MAX :: 48

Remote_Acc_Item :: struct {
	r:        Rect,
	provider: Agent_Provider,
	id:       [64]u8, // "" = same as this Mac, "host" = host's own login, else account id
	id_len:   int,
}

Remote_Settings_State :: struct {
	count:     int,
	row_r:     [REMOTE_SET_MAX]Rect,
	connect_r: [REMOTE_SET_MAX]Rect,
	install_r: [REMOTE_SET_MAX]Rect, // Install Claude Code, on a host with no agent
	more_r:    [REMOTE_SET_MAX]Rect,
	acc_r:     [REMOTE_SET_MAX]Rect, // clickable Accounts fact value on each host row
	add_r:     Rect,
	new_r:     Rect, // Set up a Windows PC…
	// ⋯ menu
	menu_open: bool,
	menu_host: int,
	confirm:   bool, // second step: the host still has sessions
	menu_r:    Rect,
	setup_r:   Rect, // Set up…
	item_r:    Rect, // Remove (or the confirming Remove)
	anchor:    Rect,
	// Accounts picker popover
	acc_open:  bool,
	acc_host:  int,
	acc_anchor: Rect,
	acc_menu_r: Rect,
	acc_items: [REMOTE_ACC_ITEMS_MAX]Remote_Acc_Item,
	acc_count: int,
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

// Concise summary of a host's account overrides for Settings › Hosts.
remote_host_accounts_summary :: proc(loc: Locale, s: ^Accounts_Store, host: string) -> string {
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	for p in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		aid := accounts_host_get(s, host, p)
		if len(aid) == 0 do continue
		pname := "Claude"
		if p == .Codex do pname = "Codex"
		else if p == .Gemini do pname = "Gemini"
		else if p == .Grok do pname = "Grok Build"
		if aid == HOST_ACCOUNT_OWN {
			append(&parts, fmt.tprintf("%s: %s", pname, rtr(loc, .Acc_Host_Short)))
		} else if a := accounts_find(s, aid); a != nil {
			append(&parts, fmt.tprintf("%s: %s", pname, a.name))
		}
	}
	if len(parts) == 0 do return rtr(loc, .Acc_Same_Mac)
	return strings.join(parts[:], " · ", context.temp_allocator)
}

// What to check when a wake got no answer; "" = nothing to say. The packet itself is never confirmed.
remote_wake_missed_help :: proc(loc: Locale, hi: int, st: Remote_Host_State) -> string {
	if st != .Offline || !remote_host_can_wake(hi) || !remote_conn_wake_missed(g_remote.conns[hi]) do return ""
	h := &g_remote.hosts[hi]
	if len(h.wake_addr) == 0 do return rstr(loc, .Missed_Home)
	return fmt.tprintf(rstr(loc, .Missed_Away), h.wake_port > 0 ? h.wake_port : WAKE_PORT)
}

remote_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	if g_rsetup.open {
		remote_settings_refresh(app) // the page shows how connecting goes: keep at it
		return remote_setup_draw(dl, app, pane_r, th, mx, my, is_top, dt) // remote_setup.odin
	}
	loc := app.locale
	px := pane_r.x + 28
	pw := max(260.0, pane_r.w - 56)
	live := is_top && !g_rset.menu_open && !g_rset.acc_open
	if g_rset.menu_host >= len(g_remote.hosts) do g_rset.menu_open = false
	if g_rset.acc_host >= len(g_remote.hosts) do g_rset.acc_open = false
	remote_settings_refresh(app)

	add_lbl := rtr(loc, .Connect_Host)
	g_rset.add_r = Rect{px, pane_r.y + 62, measure_text(add_lbl, 12.5, .Regular) + 28, 30}
	draw_ff_button(dl, g_rset.add_r, add_lbl, .Outline, th, .Compact, live && rect_contains(g_rset.add_r, mx, my), false, false)

	new_lbl := rstr(loc, .New)
	g_rset.new_r = Rect{g_rset.add_r.x + g_rset.add_r.w + 8, g_rset.add_r.y, measure_text(new_lbl, 12.5, .Regular) + 28, 30}
	draw_ff_button(dl, g_rset.new_r, new_lbl, .Ghost, th, .Compact, live && rect_contains(g_rset.new_r, mx, my), false, false)

	// Rows share the button's left edge; the glyph and the name share one line.
	HEAD_H :: 22.0
	LINE_H :: 19.0
	ACC_H :: 22.0
	y := g_rset.add_r.y + g_rset.add_r.h + 14
	g_rset.count = 0
	now := diri_now_unix()
	label_w: f32 = 0
	for k in ([]Remote_Str{.F_System, .F_Cpu, .F_Memory, .F_Disk, .F_Sessions, .F_Agents, .F_Accounts}) do label_w = max(label_w, measure_text(rtr(loc, k), 12.0, .Regular))
	for h, i in g_remote.hosts {
		if i >= REMOTE_SET_MAX do break
		cn := g_remote.conns[i]
		st := remote_host_state(h.name)
		stats := remote_conn_stats(cn)
		facts := remote_settings_facts(app, cn, st, stats, h.name)
		row_h := 10 + HEAD_H + LINE_H + f32(len(facts)) * LINE_H + ACC_H + 6 + 8
		help := remote_wake_missed_help(loc, i, st)
		help_c := th.text_secondary
		if note, failed := remote_install_note(loc, h.name, stats); len(note) > 0 {
			help = note
			if failed do help_c = sbg_failed_color(th)
		}
		help_h: f32 = 0
		if len(help) > 0 {
			_, help_h = measure_text_wrapped(help, pw - 38 - 12, 12.0, 17)
			help_h += 4
			row_h += help_h
		}
		rr := Rect{px, y, pw, row_h}
		more_r := Rect{rr.x + rr.w - 34, rr.y + 9, 26, 24}
		g_rset.row_r[i] = rr
		g_rset.more_r[i] = more_r
		g_rset.connect_r[i] = {}
		g_rset.install_r[i] = {}
		g_rset.acc_r[i] = {}
		menu_here := (g_rset.menu_open && g_rset.menu_host == i) || (g_rset.acc_open && g_rset.acc_host == i)
		hov := live && rect_contains(rr, mx, my)
		if hov || menu_here do draw_rect(dl, rr, th.hover_fill, 10.0)

		head := Rect{rr.x, rr.y + 10, rr.w, HEAD_H}
		draw_ui_icon(dl, .Server, rr.x + 18, head.y + head.h * 0.5 + 1.0, 14.0, st == .Online ? th.text_secondary : th.text_muted)
		tx := rr.x + 38
		tw := rr.w - 38 - 140
		host_lbl := privacy_mode_active() ? fmt.tprintf("Host %d", i + 1) : h.name
		draw_text_ellipsized(dl, host_lbl, tx, Rect{tx, head.y, tw, head.h}, tw, 13.0, th.text, .Medium)

		// Status in words: latency when connected, last seen when not.
		status := remote_host_state_label(app, h.name, st)
		if st == .Online && stats.have {
			status = fmt.tprintf(rtr(loc, .Latency), status, int(stats.rtt_ms + 0.5))
		} else if st != .Online {
			if ls := remote_host_last_seen(i); ls > 0 do status = fmt.tprintf(rtr(loc, .Last_Seen), status, remote_fmt_ago(loc, now - ls))
		}
		sr := Rect{tx, head.y + head.h, tw, LINE_H}
		sw := draw_text_ellipsized(dl, status, tx, sr, tw, 12.0, st == .Online ? th.text_muted : remote_state_color(remote_conn_waking(cn) ? .Connecting : st, th), .Regular)
		// Why it is not connected (ssh's own words) is one hover away.
		if st != .Online do tip_hov(live && rect_contains(Rect{tx, sr.y, sw, sr.h}, mx, my), Rect{tx, sr.y, sw, sr.h}, remote_host_tip(app, h.name), "", 500 + i)

		if len(help) > 0 do draw_text_wrapped(dl, help, tx, sr.y + LINE_H, pw - 38 - 12, 12.0, 17, help_c)
		fy := sr.y + LINE_H + 4 + help_h
		vx := tx + label_w + 16
		for f in facts {
			r := Rect{tx, fy, label_w, LINE_H}
			draw_text_ellipsized(dl, f.label, tx, r, label_w, 12.0, th.text_muted, .Regular)
			vw := rr.x + rr.w - 12 - vx
			draw_text_ellipsized(dl, f.value, vx, Rect{vx, fy, vw, LINE_H}, vw, 12.0, th.text_secondary, .Regular)
			fy += LINE_H
		}

		// Accounts assignment row: clickable inline trigger aligned with the facts above.
		acc_lbl_r := Rect{tx, fy, label_w, ACC_H}
		draw_text_ellipsized(dl, rtr(loc, .F_Accounts), tx, acc_lbl_r, label_w, 12.0, th.text_muted, .Regular)
		acc_val := remote_host_accounts_summary(loc, &g_accounts_view.store, h.name)
		if privacy_mode_active() do acc_val = privacy_redact_text(acc_val, context.temp_allocator)
		acc_max_w := max(60.0, rr.x + rr.w - 12 - vx)
		acc_tw := min(measure_text(acc_val, 12.0, .Regular), acc_max_w - 26)
		acc_btn := Rect{vx - 6, fy, acc_tw + 26, ACC_H}
		g_rset.acc_r[i] = acc_btn
		acc_open_here := g_rset.acc_open && g_rset.acc_host == i
		acc_hov := live && rect_contains(acc_btn, mx, my)
		if acc_hov || acc_open_here do draw_rect(dl, acc_btn, acc_open_here ? th.active_fill : th.hover_fill, 6.0)
		draw_text_ellipsized(dl, acc_val, vx, acc_btn, acc_tw, 12.0, acc_hov || acc_open_here ? th.text : th.text_secondary, .Regular)
		draw_ui_icon(dl, .Chevron_Down, acc_btn.x + acc_btn.w - 10, acc_btn.y + acc_btn.h * 0.5, 9.5, acc_hov || acc_open_here ? th.text : th.text_muted)

		// Connect: only when not connected, as a quiet text action left of the ⋯ slot. A host that can
		// be woken offers that instead: it connects too.
		if st != .Online && !remote_conn_waking(cn) {
			cl := rtr(loc, remote_host_can_wake(i) ? .Wake : .Connect)
			cw := measure_text(cl, 12.0, .Regular) + 20
			cr := Rect{more_r.x - 6 - cw, more_r.y, cw, 24}
			g_rset.connect_r[i] = cr
			draw_ff_button(dl, cr, cl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
		} else if st == .Online && stats.have && stats.h.agents_ready && len(strings.trim_space(stats.h.agents)) == 0 {
			// Nothing to work with there yet. The setup page offers the others.
			if j := remote_install_find(h.name, .Claude); j == nil || j.failed {
				il := fmt.tprintf(rstr(loc, .Install), REMOTE_INSTALLERS[.Claude].name)
				iw := measure_text(il, 12.0, .Regular) + 20
				ir := Rect{more_r.x - 6 - iw, more_r.y, iw, 24}
				g_rset.install_r[i] = ir
				draw_ff_button(dl, ir, il, .Ghost, th, .Compact, live && rect_contains(ir, mx, my), false, false)
			}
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

	// ⋯ menu: Set up…, Remove; with sessions still on the host, a second step says what happens to them.
	if g_rset.menu_open {
		hi := g_rset.menu_host
		name := g_remote.hosts[hi].name
		n := remote_host_session_count(name)
		note := ""
		if g_rset.confirm {
			note = n == 1 ? fmt.tprintf(rtr(loc, .Keep_Running_1), name) : fmt.tprintf(rtr(loc, .Keep_Running_N), n, name)
		}
		w := max(196.0, g_rset.confirm ? measure_text(note, 12.0, .Regular) + 28 : 0)
		h: f32 = 30 + 30 + 12
		a := g_rset.anchor
		x := a.x + a.w - w
		my0 := a.y + a.h + 4
		if my0 + h > pane_r.y + pane_r.h - 8 do my0 = a.y - h - 4
		g_rset.menu_r = Rect{x, my0, w, h}
		draw_surface(dl, g_rset.menu_r, 4, 12.0, th, 2)
		iy := my0 + 6
		if g_rset.confirm {
			draw_text_ellipsized(dl, note, x + 16, Rect{x + 16, iy, w - 24, 28}, w - 24, 12.0, th.text_muted, .Regular)
			g_rset.setup_r = {}
		} else {
			g_rset.setup_r = Rect{x + 6, iy, w - 12, 28}
			if is_top && rect_contains(g_rset.setup_r, mx, my) do draw_rect(dl, g_rset.setup_r, th.hover_fill, 8.0)
			draw_text_ellipsized(dl, rstr(loc, .Menu), x + 16, g_rset.setup_r, w - 24, 13.0, th.text, .Regular)
		}
		iy += 30
		g_rset.item_r = Rect{x + 6, iy, w - 12, 28}
		ih := is_top && rect_contains(g_rset.item_r, mx, my)
		if ih do draw_rect(dl, g_rset.item_r, th.hover_fill, 8.0)
		draw_text_ellipsized(dl, rtr(loc, .Remove), x + 16, g_rset.item_r, w - 24, 13.0, rgba_hex(0xEF4444), .Regular)
	}

	// Accounts popover: assign Claude, Codex, and Gemini logins for this host.
	if g_rset.acc_open {
		remote_settings_draw_acc_menu(dl, app, pane_r, th, mx, my, is_top)
	}
	return
}

@(private = "file")
remote_settings_draw_acc_menu :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	loc := app.locale
	hi := g_rset.acc_host
	host := g_remote.hosts[hi].name
	s := &g_accounts_view.store

	SEC_H :: f32(22)
	ITEM_H :: f32(26)
	SEP_H :: f32(7)
	PAD :: f32(6)
	provs := [4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}

	// Measure total height and width.
	w: f32 = 244
	total_h := PAD * 2
	for p, pi in provs {
		if pi > 0 do total_h += SEP_H
		total_h += SEC_H + ITEM_H * 2 // Same as this Mac + Host's own login
		for &a in s.accounts {
			if a.provider != p || !a.has_login do continue
			total_h += ITEM_H
			w = max(w, min(320.0, measure_text(a.name, 12.5, .Regular) + 56))
		}
	}
	anc := g_rset.acc_anchor
	x := min(anc.x, pane_r.x + pane_r.w - w - 12)
	x = max(pane_r.x + 12, x)
	y0 := anc.y + anc.h + 4
	if y0 + total_h > pane_r.y + pane_r.h - 8 {
		// Prefer opening beside the trigger when there is horizontal room, keeping the host row readable.
		if anc.x + anc.w + 8 + w <= pane_r.x + pane_r.w - 12 {
			x = anc.x + anc.w + 8
			y0 = clamp(anc.y - 24, pane_r.y + 48, max(pane_r.y + 48, pane_r.y + pane_r.h - total_h - 12))
		} else {
			y0 = max(pane_r.y + 48, pane_r.y + pane_r.h - total_h - 12)
		}
	}
	g_rset.acc_menu_r = Rect{x, y0, w, total_h}
	draw_surface(dl, g_rset.acc_menu_r, 4, 12.0, th, 2)

	g_rset.acc_count = 0
	iy := y0 + PAD
	for p, pi in provs {
		if pi > 0 {
			draw_rect(dl, Rect{x + 10, iy + SEP_H * 0.5, w - 20, 1}, th.border)
			iy += SEP_H
		}
		p_lbl: Acc_Str = .Claude
		if p == .Codex do p_lbl = .Codex
		else if p == .Gemini do p_lbl = .Gemini
		else if p == .Grok do p_lbl = .Grok
		draw_text_ellipsized(dl, atr(loc, p_lbl), x + 14, Rect{x + 14, iy, w - 28, SEC_H}, w - 28, 11.0, th.text_muted, .Medium)
		iy += SEC_H

		cur := accounts_host_get(s, host, p)
		// 1. Same as this Mac (default)
		remote_acc_menu_row(dl, x, w, &iy, ITEM_H, p, "", rtr(loc, .Acc_Same_Mac), len(cur) == 0, th, mx, my, is_top)
		// 2. Each signed-in account for this provider
		for &a in s.accounts {
			if a.provider != p || !a.has_login do continue
			remote_acc_menu_row(dl, x, w, &iy, ITEM_H, p, a.id, a.name, cur == a.id, th, mx, my, is_top)
		}
		// 3. Host's own login
		remote_acc_menu_row(dl, x, w, &iy, ITEM_H, p, HOST_ACCOUNT_OWN, rtr(loc, .Acc_Host_Own), cur == HOST_ACCOUNT_OWN, th, mx, my, is_top)
	}
}

@(private = "file")
remote_acc_menu_row :: proc(dl: ^Draw_List, x, w: f32, iy: ^f32, h: f32, p: Agent_Provider, id, label: string, selected: bool, th: ^Theme, mx, my: f32, is_top: bool) {
	ir := Rect{x + 6, iy^, w - 12, h}
	iy^ += h
	hov := is_top && rect_contains(ir, mx, my)
	if hov do draw_rect(dl, ir, th.hover_fill, 7.0)
	draw_text_ellipsized(dl, label, ir.x + 10, ir, ir.w - 30, 12.5, selected || hov ? th.text : th.text_secondary, .Regular)
	if selected do draw_check_icon(dl, ir.x + ir.w - 14, ir.y + ir.h * 0.5, th.text_secondary)
	if g_rset.acc_count < REMOTE_ACC_ITEMS_MAX {
		it := &g_rset.acc_items[g_rset.acc_count]
		it.r = ir
		it.provider = p
		it.id_len = copy(it.id[:], id)
		g_rset.acc_count += 1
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
	if h.cores > 0 && os_name == "windows" { // it has no load average
		append(&out, Remote_Fact{rtr(loc, .F_Cpu), fmt.tprintf(rtr(loc, .Cores), int(h.cores))})
	} else if h.cores > 0 do append(&out, Remote_Fact{rtr(loc, .F_Cpu), fmt.tprintf(rtr(loc, .Cores_Load), int(h.cores), fmt.tprintf("%.2f", f64(h.load_milli) / 1000))})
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
remote_settings_refresh :: proc(app: ^App_State) {
	now := time.tick_now()
	reopened := g_rset.drawn_at == {} || time.duration_seconds(time.tick_diff(g_rset.drawn_at, now)) > 1.5
	g_rset.drawn_at = now
	if reopened || g_accounts_view.version == 0 {
		accounts_client_get(&app.client)
	}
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
	if g_rsetup.open do return remote_setup_click(app, x, y)
	if g_rset.acc_open {
		if g_rset.acc_host < len(g_remote.hosts) {
			host := g_remote.hosts[g_rset.acc_host].name
			for k in 0 ..< g_rset.acc_count {
				it := &g_rset.acc_items[k]
				if rect_contains(it.r, x, y) {
					aid := string(it.id[:it.id_len])
					_ = accounts_host_set(&g_accounts_view.store, host, it.provider, aid)
					accounts_client_host_set(&app.client, host, it.provider, aid)
					g_rset.acc_open = false
					return true
				}
			}
		}
		g_rset.acc_open = false
		return true
	}
	if g_rset.menu_open {
		if rect_contains(g_rset.setup_r, x, y) do remote_setup_open(app, g_rset.menu_host)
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
	if rect_contains(g_rset.new_r, x, y) {
		remote_setup_open_new(app)
		return true
	}
	for i in 0 ..< min(g_rset.count, len(g_remote.hosts)) {
		if g_rset.acc_r[i].w > 0 && rect_contains(g_rset.acc_r[i], x, y) {
			g_rset.acc_open = true
			g_rset.acc_host = i
			g_rset.acc_anchor = g_rset.acc_r[i]
			g_rset.menu_open = false
			return true
		}
		if g_rset.connect_r[i].w > 0 && rect_contains(g_rset.connect_r[i], x, y) {
			if remote_host_wake(i) do return true // remote_wake.odin
			if cn := g_remote.conns[i]; cn != nil do remote_conn_kick(cn) // retry now, not after back-off
			return true
		}
		if g_rset.install_r[i].w > 0 && rect_contains(g_rset.install_r[i], x, y) {
			remote_install_start(g_remote.hosts[i].name, .Claude)
			return true
		}
		if rect_contains(g_rset.more_r[i], x, y) {
			g_rset.menu_open = true
			g_rset.menu_host = i
			g_rset.confirm = false
			g_rset.anchor = g_rset.more_r[i]
			g_rset.acc_open = false
			return true
		}
	}
	return false
}

// Esc closes an open popover before the dialog.
remote_settings_escape :: proc() -> bool {
	if g_rset.acc_open {
		g_rset.acc_open = false
		return true
	}
	if !g_rset.menu_open do return false
	g_rset.menu_open = false
	g_rset.confirm = false
	return true
}
