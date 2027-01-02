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
TERM_PUMP_VIS_INLINE_MAX :: 4096 // small visible bursts parse in term_pump so held sync frames skip GPU redraws

@(private = "file")
g_term_pump_last: time.Tick
@(private = "file", thread_local)
g_term_pumping: bool

// More output is buffered than this round may parse: the next frame takes it, or the next pump.
term_parse_rest_later :: proc() {
	if g_term_pumping do diri_os_request_term_pump_after(TERM_PUMP_GAP_MS)
	else do diri_os_request_render()
}

// Its status or sync hold can change with no new output: working, settling, or waiting out a timeout.
term_status_pending :: proc(ts: ^Term_Session) -> bool {
	return !ts.exited && (ts.status == .Working || ts.reducer.idle_candidate_active || ts.reducer.screen_blocker_active || ts.sync_output || ts.implicit_sync)
}

// Milliseconds until this terminal next needs a timer poll with no new bytes (0 = none).
term_poll_delay_ms :: proc(ts: ^Term_Session, now_sec: f64) -> f64 {
	if ts == nil || ts.exited do return 0
	delay := 0.0
	if ts.implicit_sync {
		rem := ts.implicit_sync_started_sec + TERM_IMPLICIT_SYNC_SEC - now_sec
		delay = max(1.0, rem * 1000.0 + 1.0)
	} else if ts.sync_output {
		rem := ts.sync_started_sec + TERM_SYNC_TIMEOUT_SEC - now_sec
		delay = max(1.0, rem * 1000.0 + 1.0)
	}
	if ts.status == .Working || ts.reducer.idle_candidate_active || ts.reducer.screen_blocker_active {
		delay = delay > 0 ? min(delay, TERM_POLL_MS) : TERM_POLL_MS
	}
	return delay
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
	if g_alerts.quiet_watch {
		if notify_quiet_now(g_app.notify.quiet) != g_alerts.quiet_pending do return true // they start or end
		alert_quiet_wake()
	}
	return term_pump(&g_app)
}

term_pump :: proc(app: ^App_State) -> bool {
	// A visible terminal with a bulk flood lets the frame own the full parse budget; small bursts
	// (spinners, progress bars, ?2026 frames) are parsed here so held snapshots don't trigger a
	// redundant GPU draw + vsync stall between split write() syscalls.
	vis_urgent := false
	for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Terminal || !is_agent_visible(app, ai) do continue
		ts := app_term_for_agent(app, ai)
		if ts == nil || ts.master_fd < 0 do continue
		if diri_os_fd_ready(ts.master_fd) {
			if diri_os_fd_pending(ts.master_fd) > TERM_PUMP_VIS_INLINE_MAX do return true
			vis_urgent = true
		} else if ts.implicit_sync || ts.sync_output {
			vis_urgent = true
		}
	}
	since := g_term_pump_last._nsec != 0 ? time.duration_milliseconds(time.tick_since(g_term_pump_last)) : TERM_PUMP_GAP_MS
	hidden_throttled := since < TERM_PUMP_GAP_MS
	if !vis_urgent && hidden_throttled {
		diri_os_request_term_pump_after(TERM_PUMP_GAP_MS - since)
		return false
	}
	if !hidden_throttled do g_term_pump_last = time.tick_now()
	now := app_clock_now(app) // only a frame moves elapsed_sec
	g_term_pumping = true
	defer g_term_pumping = false
	term_parse_frame_begin()
	defer term_parse_frame_end()
	draw := false
	next_ms := 0.0
	for ai in 0 ..< app.agent_count {
		a := &app.agents[ai]
		if row_kind(a) != .Terminal || row_dup_pid(a) > 0 do continue
		ts := app_term_for_agent(app, ai)
		if ts == nil || ts.master_fd < 0 do continue
		vis := is_agent_visible(app, ai)
		if !vis && hidden_throttled {
			if diri_os_fd_ready(ts.master_fd) || term_status_pending(ts) {
				rem := max(1.0, TERM_PUMP_GAP_MS - since)
				if next_ms == 0 || rem < next_ms do next_ms = rem
			}
			continue
		}
		if !(diri_os_fd_ready(ts.master_fd) || term_status_pending(ts)) do continue
		before := term_look(a, ts)
		held := ts.sync_output || ts.implicit_sync
		got := term_poll_row(app, ai, ts, now)
		held_now := ts.sync_output || ts.implicit_sync
		if before != term_look(a, ts) || (vis && !held_now && (got || held)) do draw = true
		if d := term_poll_delay_ms(ts, now); d > 0 && (next_ms == 0 || d < next_ms) do next_ms = d
	}
	if next_ms > 0 do diri_os_request_term_pump_after(next_ms)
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
	testing.expect_value(t, term_poll_delay_ms(ts, 1.0), TERM_POLL_MS)
	ts.status = .Idle
	testing.expect(t, !term_status_pending(ts), "an idle one isn't")
	testing.expect_value(t, term_poll_delay_ms(ts, 1.0), 0.0)

	// Implicit split-overwrite hold schedules a short (~24 ms) wake, not the 205 ms status timer.
	term_feed_live(ts, transmute([]u8)string("Running Gradle... ⣷"), 1.0)
	term_feed_live(ts, transmute([]u8)string("\b"), 1.1)
	testing.expect(t, ts.implicit_sync)
	testing.expect(t, term_status_pending(ts), "implicit_sync keeps the timer armed")
	d := term_poll_delay_ms(ts, 1.1)
	testing.expect(t, d >= 1.0 && d <= 30.0, "implicit_sync wake is bounded near TERM_IMPLICIT_SYNC_SEC")
	ts.status = .Working
	testing.expect(t, term_poll_delay_ms(ts, 1.1) < TERM_POLL_MS, "implicit_sync preempts the 205 ms status timer")
}
