package diri

// App side of sessions that run in Diri 1.0 (d1_holder.odin has the daemon's side): which rows
// attach, who has the keyboard, and opening the ones that run so their status shows.

// This row is a session that still runs in 1.0: the daemon shows that same terminal.
d1h_row_attaches :: proc(a: ^Agent_Thread) -> bool {
	if a.d1_sid_len == 0 || len(g_dterm_sock) == 0 do return false
	return d1h_live(d1h_dir(), string(a.d1_sid_buf[:a.d1_sid_len]))
}

// 1.0's app may show the same terminal at another size. The daemon is told which pane has the
// keyboard, so the size follows the one in use. Once per frame, cheap: it sends on change only.
d1_row_tick :: proc(app: ^App_State) {
	foc := -1
	if app.active_agent >= 0 && app.active_agent < app.agent_count && app.agents[app.active_agent].kind == .Terminal do foc = app.active_agent
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.kind != .Terminal || a.d1_sid_len == 0 || a.term_slot < 0 || a.term_slot >= MAX_TERM_SESSIONS do continue
		ts := app.terms[a.term_slot]
		if ts == nil || !ts.dterm || ts.master_fd < 0 do continue
		on := i == foc && diri_os_window_is_key()
		want: i8 = on ? 1 : -1
		if ts.d1_focus == want do continue
		ts.d1_focus = want
		dterm_client_meta(ts, on ? `{"focus":true}` : `{"focus":false}`)
	}
	d1_row_open_running(app)
}

// Rows of sessions that run in 1.0 open in the background after launch, one per D1_OPEN_EVERY_S,
// so they show working / needs you like any running terminal. At most D1_OPEN_MAX; a hidden one
// keeps only its visible grid here (dterm_client_park), its history in the daemon.
D1_OPEN_EVERY_S :: f32(0.25)
D1_OPEN_MAX     :: 16

@(private = "file")
g_open: struct {
	at:     f32,
	next:   int,
	opened: int,
	count:  int, // agent_count the pass started with
	done:   bool,
}

@(private = "file")
d1_row_open_running :: proc(app: ^App_State) {
	when ODIN_TEST do return
	if len(g_dterm_sock) == 0 || !daemon_client_connected(&app.client) do return
	if app.agent_count != g_open.count { // rows came (the import) or went: look once more
		g_open.count = app.agent_count
		g_open.next = 0
		g_open.done = false
	}
	if g_open.done || g_open.opened >= D1_OPEN_MAX do return
	if app.elapsed_sec < g_open.at {
		diri_os_request_render_after(f64(g_open.at - app.elapsed_sec) * 1000 + 1)
		return
	}
	for g_open.next < app.agent_count {
		i := g_open.next
		g_open.next += 1
		a := &app.agents[i]
		if a.kind != .Terminal || a.d1_sid_len == 0 || a.archived || a.dup_hidden || a.term_slot >= 0 || a.dup_ext_pid > 0 do continue
		if !d1h_row_attaches(a) do continue
		if ensure_terminal_spawned(app, i) != nil do g_open.opened += 1
		g_open.at = app.elapsed_sec + D1_OPEN_EVERY_S
		diri_os_request_render_after(f64(D1_OPEN_EVERY_S) * 1000 + 1)
		return
	}
	g_open.done = true
}
