package diri

// Settings › Hosts › Install agents…: every agent Diri knows, to tick, on a connected host. A page of
// the setup page (remote_setup.odin); what it installs and how is remote_install.odin.

import "core:fmt"
import "core:strings"

remote_pick_open :: proc(app: ^App_State, hi: int, direct: bool) {
	if hi < 0 || hi >= len(g_remote.hosts) do return
	if direct do remote_setup_open(app, hi)
	u := &g_rsetup
	u.pick, u.pick_direct = true, direct
	u.seen_is, u.ticked = .Not_Asked, {}
	u.focus = nil
	app.settings_scroll.offset = 0
}

// Back to the setup page, or to the list it was opened from. What failed has been read by now.
remote_pick_close :: proc(app: ^App_State) {
	u := &g_rsetup
	remote_install_forget_failed(remote_setup_host())
	u.pick = false
	app.settings_scroll.offset = 0
	if u.pick_direct do u.open = false
}

// Main thread: one has just been installed.
remote_pick_installed :: proc(host: string, agent: int) {
	if g_rsetup.open && remote_setup_host() == host do g_rsetup.seen.have += {agent}
}

@(private = "file")
no_words :: proc(loc: Locale, no: Host_No) -> string {
	switch no {
	case .None:  return ""
	case .Admin: return rstr(loc, .No_Admin)
	case .Wsl:   return rstr(loc, .No_Wsl)
	case .Npm:   return fmt.tprintf(rstr(loc, .No_Tool), "Node.js")
	case .Uv:    return fmt.tprintf(rstr(loc, .No_Tool), "uv")
	case .Brew:  return fmt.tprintf(rstr(loc, .No_Tool), "Homebrew")
	case .Route: return rstr(loc, .No_Route)
	}
	return ""
}

// Ticked, and still something to install.
remote_pick_wanted :: proc() -> (set: Host_Agent_Set) {
	u := &g_rsetup
	for i in u.ticked {
		m := host_agent_at(i)
		if m == nil || i in u.seen.have || host_agent_no(m, u.seen) != .None do continue
		if j := remote_install_find(remote_setup_host(), i); j != nil && j.state != .Failed do continue
		set += {i}
	}
	return
}

remote_pick_draw :: proc(dl: ^Draw_List, app: ^App_State, px, top, pw: f32, th: ^Theme, live: bool, mx, my: f32) -> (y: f32) {
	u := &g_rsetup
	loc := app.locale
	y = top
	switch u.seen_is {
	case .Not_Asked, .Asking:
		draw_text_ellipsized(dl, rstr(loc, .Looking), px, Rect{px, y, pw, 22}, pw, 12.5, th.text_muted, .Regular)
		return y + 26
	case .No:
		y += draw_text_wrapped(dl, fmt.tprintf(rstr(loc, .Look_Failed), string(u.set_err[:u.set_errn])), px, y, pw, 12.5, 18, sbg_failed_color(th)) + 8
		l := rstr(loc, .Look_Again)
		u.look_r = Rect{px, y, measure_text(l, 12.5, .Regular) + 28, 30}
		draw_ff_button(dl, u.look_r, l, .Outline, th, .Compact, live && rect_contains(u.look_r, mx, my), false, false)
		return y + 38
	case .Yes:
	}
	ROW :: f32(32)
	host := remote_setup_host()
	sign_in_lbl := rstr(loc, .Sign_In)
	sign_in_w: f32 = -1
	installed_lbl := rstr(loc, .Installed)
	installed_w: f32 = -1
	no_w: [Host_No]f32
	no_s: [Host_No]string
	no_seen: bit_set[Host_No]
	for i in 0 ..< host_agent_count() {
		m := host_agent_at(i)
		if m == nil do continue
		r := Rect{px - 8, y, pw + 16, ROW}
		cy := y + ROW * 0.5
		have := i in u.seen.have
		no := host_agent_no(m, u.seen)
		j := remote_install_find(host, i)
		busy := j != nil && j.state != .Failed
		can := !have && !busy && no == .None
		hov := can && live && rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, 8.0)
		if can do u.pick_r[i] = r

		// The box: to tick, or a check for what is there.
		if have {
			draw_check_icon(dl, px + 8, cy, th.text_secondary)
		} else {
			on := busy || can && i in u.ticked
			b := Rect{px, cy - 8, 16, 16}
			draw_rect(dl, b, on ? th.primary_bg : Color{0, 0, 0, 0}, 4.0, on ? th.primary_bg : can ? th.border_strong : th.border, 1.0)
			if on do draw_ui_icon(dl, .Check, px + 8, cy, 11.0, th.primary_fg)
		}
		col := have || can || busy ? th.text : th.text_muted
		if m.logo != .None do draw_agent_logo(dl, m.logo, px + 34, cy, 14.0, col)
		tx := px + 50
		nw := draw_text_ellipsized(dl, m.name, tx, Rect{tx, y, 180, ROW}, 180, 13.0, col, .Regular)

		right := ""
		right_w: f32 = 0
		switch {
		case have && !host_agent_synced(m): // its own sign-in, in a terminal there
			if sign_in_w < 0 do sign_in_w = measure_text(sign_in_lbl, 12.0, .Regular) + 20
			lr := Rect{px + pw - sign_in_w + 10, cy - 12, sign_in_w, 24}
			u.login_r[i] = lr
			draw_ff_button(dl, lr, sign_in_lbl, .Ghost, th, .Compact, live && rect_contains(lr, mx, my), false, false)
		case have:
			right = installed_lbl
			if installed_w < 0 do installed_w = measure_text(installed_lbl, 12.0, .Regular)
			right_w = installed_w
		case busy:
			right = rstr(loc, j.state == .Running ? .Pick_Running : .Pick_Waiting)
			right_w = measure_text(right, 12.0, .Regular)
		case no != .None:
			if no not_in no_seen {
				no_seen += {no}
				no_s[no] = no_words(loc, no)
				no_w[no] = measure_text(no_s[no], 12.0, .Regular)
			}
			right = no_s[no]
			right_w = no_w[no]
		}
		if len(right) > 0 {
			room := px + pw - (tx + nw + 16)
			w := min(right_w, room)
			draw_text_ellipsized(dl, right, px + pw - w, Rect{px + pw - w, y, w + 1, ROW}, w + 1, 12.0, th.text_muted, .Regular)
		}
		y += ROW
		if j != nil && j.state == .Failed do y += draw_text_wrapped(dl, fmt.tprintf(rstr(loc, .Pick_Failed), j.err), tx, y - 2, px + pw - tx, 12.0, 17, sbg_failed_color(th)) + 6
	}
	return
}

REMOTE_PICK_FOOT :: f32(54)

// Under the list, which is longer than the page: in sight as soon as something is ticked.
remote_pick_foot :: proc(dl: ^Draw_List, loc: Locale, pane: Rect, px: f32, th: ^Theme, live: bool, mx, my: f32) {
	l := rstr(loc, .Pick_Do)
	r := Rect{px, pane.y + pane.h - REMOTE_PICK_FOOT + 12, measure_text(l, 13.0, .Regular) + 32, 30}
	g_rsetup.pick_do_r = r
	draw_rect(dl, Rect{pane.x, pane.y + pane.h - REMOTE_PICK_FOOT, pane.w, 1}, th.border)
	draw_ff_button(dl, r, l, .Primary, th, .Compact, live && rect_contains(r, mx, my), false, false)
}

remote_pick_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_rsetup
	if rect_contains(u.look_r, x, y) {
		u.seen_is = .Not_Asked
		return true
	}
	if rect_contains(u.pick_do_r, x, y) {
		for i in remote_pick_wanted() do remote_install_start(remote_setup_host(), i, u.seen.windows)
		u.ticked = {}
		return true
	}
	if remote_pick_wanted() != {} && u.pick_do_r.w > 0 && y > u.pick_do_r.y - 10 do return true // beside the button
	for r, i in u.login_r do if r.w > 0 && rect_contains(r, x, y) {
		m := host_agent_at(i)
		hi := remote_host_index(remote_setup_host())
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		command := len(m.login) > 0 ? m.login : []string{host_agent_cli(m)}
		_ = remote_spawn(app, hi, host_agent_kind(m), -1, command = command, title = m.name)
		return true
	}
	for r, i in u.pick_r do if r.w > 0 && rect_contains(r, x, y) {
		u.ticked ~= {i}
		return true
	}
	return true
}

remote_pick_title :: proc(loc: Locale, host: string) -> string {
	return fmt.tprintf(rstr(loc, .Pick_Title), strings.clone(host, context.temp_allocator))
}
