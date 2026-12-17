package diri

import "base:runtime"
import "core:testing"
import "core:time"

// ── Terminals between frames ─────────────────────────────────────────────────
// Every burst of PTY output used to draw the whole window, also from tabs nobody was looking at,
// and while any tab's agent worked the window was drawn 20 times a second so its status timers
// could run. Both now happen here, on the main thread between frames: hidden terminals' output is
// parsed, statuses settle on a timer, and a frame is asked for only when the tab's row or an
// on-screen terminal changed. The working mark moves on its own (ca_marks.odin).

TERM_POLL_MS :: 205.0 // a status scan is due every 200 ms (terminal_status.odin)
TERM_PUMP_GAP_MS :: 8.0 // hidden output is parsed at most this often

@(private = "file")
g_term_pump_last: time.Tick
@(private = "file", thread_local)
g_term_pumping: bool

// More output is buffered than this round may parse: the next frame takes it, or the next pump.
term_parse_rest_later :: proc() {
	if g_term_pumping do diri_os_request_term_pump_after(TERM_PUMP_GAP_MS)
	else do diri_os_request_render()
}

// Its status can change with no new output: it is working, settling, or waiting out a timeout.
term_status_pending :: proc(ts: ^Term_Session) -> bool {
	return !ts.exited && (ts.status == .Working || ts.reducer.idle_candidate_active || ts.reducer.screen_blocker_active || ts.sync_output)
}

// What the rest of the app shows or acts on for a terminal (sidebar row, alerts, ended tabs).
@(private = "file")
Term_Look :: struct {
	title, sort_ts:                                u64,
	status, agent, row_agent, launched, progress:  i32,
	pct, exit_code, fd:                            i32,
	turn:                                          Turn_State,
	row_unread:                                    Unread,
	attention, seen, unread, over:                 bool,
	icon:                                          u8,
}

@(private = "file")
term_look :: proc(a: ^Agent_Thread, ts: ^Term_Session) -> Term_Look {
	td := row_terminal(a)
	return Term_Look {
		title = text_hash(string(a.title_buf[:a.title_len])), sort_ts = u64(a.sort_ts),
		status = i32(ts.status), agent = i32(ts.agent_kind), row_agent = i32(td.agent), launched = i32(ts.launch_agent),
		progress = i32(ts.osc_progress_state), pct = i32(ts.osc_progress_pct), exit_code = i32(ts.exit_code), fd = ts.master_fd,
		turn = a.turn, row_unread = a.unread, attention = a.needs_attention, seen = td.seen_done,
		unread = ts.has_unread_notify, over = ts.exited, icon = td.icon,
	}
}

// PTY bytes arrived, or the timer came due. True = draw a frame.
app_term_pump :: proc "c" () -> bool {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	return term_pump(&g_app)
}

term_pump :: proc(app: ^App_State) -> bool {
	// An on-screen terminal has output: the frame reads it (and everyone else's).
	for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Terminal || !is_agent_visible(app, ai) do continue
		ts := app_term_for_agent(app, ai)
		if ts != nil && ts.master_fd >= 0 && diri_os_fd_ready(ts.master_fd) do return true
	}
	if since := time.duration_milliseconds(time.tick_since(g_term_pump_last)); g_term_pump_last._nsec != 0 && since < TERM_PUMP_GAP_MS {
		diri_os_request_term_pump_after(TERM_PUMP_GAP_MS - since)
		return false
	}
	g_term_pump_last = time.tick_now()
	if app.clock_started do app.elapsed_sec = f32(time.duration_seconds(time.tick_since(app.clock_start_tick)))
	g_term_pumping = true
	defer g_term_pumping = false
	term_parse_frame_begin()
	defer term_parse_frame_end()
	draw, pending := false, false
	for ai in 0 ..< app.agent_count {
		a := &app.agents[ai]
		if row_kind(a) != .Terminal || row_dup_pid(a) > 0 do continue
		ts := app_term_for_agent(app, ai)
		if ts == nil || ts.master_fd < 0 || !(diri_os_fd_ready(ts.master_fd) || term_status_pending(ts)) do continue
		before := term_look(a, ts)
		held := ts.sync_output
		got := term_poll_row(app, ai, ts)
		// An on-screen one can get output after the check above, while the others are read.
		if before != term_look(a, ts) || (is_agent_visible(app, ai) && (got || (held && !ts.sync_output))) do draw = true
		pending |= term_status_pending(ts)
	}
	if pending do diri_os_request_term_pump_after(TERM_POLL_MS)
	return draw
}

@(test)
test_term_pump_draws_only_for_what_shows :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.agent_count = 2
	app.active_agent = 0
	app.agents[1].data = Terminal_Data{}
	testing.expect(t, !term_pump(app), "no terminal running: nothing to draw")

	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	a := &app.agents[1]
	before := term_look(a, ts)
	testing.expect(t, before == term_look(a, ts), "looking changes nothing")
	a.turn = .Working
	testing.expect(t, before != term_look(a, ts), "a row that starts working is drawn")
	ts.status = .Working
	testing.expect(t, term_status_pending(ts), "a working agent is polled on the timer")
	ts.status = .Idle
	testing.expect(t, !term_status_pending(ts), "an idle one isn't")
}
