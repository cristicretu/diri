package diri

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"

@(private = "file")
feed_str :: proc(ts: ^Term_Session, s: string) {
	term_feed(ts, transmute([]u8)s, 0)
}

@(test)
test_dterm_snapshot_round_trip :: proc(t: ^testing.T) {
	a := term_session_create(80, 24)
	defer term_session_destroy(a)
	for i in 0 ..< 2600 do feed_str(a, fmt.tprintf("\x1b[3%dmline %d \x1b[1mbold\x1b[0m wide 漢字\r\n", i % 8, i))
	feed_str(a, "\x1b]0;my title\x07\x1b]7;file:///tmp/x\x07\x1b]8;;https://e.com\x07link\x1b]8;;\x07")
	feed_str(a, "\x1b[5;20r\x1b[?1h\x1b[?2004h\x1b[?1002h\x1b[?1006h\x1b[4 q")
	feed_str(a, "\x1b[?1049h\x1b[2J\x1b[3;3Halt screen \x1b[38;2;10;20;30mtruecolor")
	feed_str(a, "\x1b[3") // an upgrade can land mid escape sequence

	buf := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(a, &buf)
	b := term_session_create(40, 10)
	defer term_session_destroy(b)
	testing.expect(t, dterm_snapshot_apply(b, buf[:]), "snapshot applies")
	testing.expect(t, dterm_snapshots_equal(a, b), "same state after a round trip")
	testing.expect_value(t, b.primary.cols, 80)
	testing.expect(t, len(b.sb_lines) >= TERM_SCROLLBACK_MAX - 1, "scrollback kept")

	// The rest of the sequence, then more output, lands the same on both.
	for s in ([]string{"1mafter\x1b[0m", "\x1b[?1049l", "tail\r\n", "\x1b[r"}) {
		feed_str(a, s)
		feed_str(b, s)
	}
	testing.expect(t, dterm_snapshots_equal(a, b), "same state after more output")

	// Blank screens cost a few bytes per run, not per cell.
	c := term_session_create(200, 60)
	defer term_session_destroy(c)
	small := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(c, &small)
	testing.expect(t, len(small) < 2 * 200 * 60 + 1024, "blank screens (main + alternate): about a byte per cell")
	// Text with a few colors: about a byte per cell, not a cell struct per cell.
	cells := (len(a.sb_lines) + a.primary.rows) * 80
	testing.expect(t, len(buf) < cells * 2, "text snapshot stays small")
}

@(test)
test_dterm_snapshot_rejects_bad_input :: proc(t: ^testing.T) {
	a := term_session_create(80, 24)
	defer term_session_destroy(a)
	feed_str(a, "hello\r\nworld")
	buf := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(a, &buf)
	b := term_session_create(50, 12)
	defer term_session_destroy(b)
	for cut in ([]int{0, 3, 10, len(buf) / 2, len(buf) - 1}) {
		testing.expect(t, !dterm_snapshot_apply(b, buf[:cut]), "truncated snapshot refused")
		testing.expect_value(t, b.primary.cols, 50) // keeps a usable blank screen
	}
	bad := make([]u8, len(buf), context.temp_allocator)
	copy(bad, buf[:])
	bad[0] = 'X'
	testing.expect(t, !dterm_snapshot_apply(b, bad), "unknown version refused")
}

@(test)
test_dterm_restore_plan :: proc(t: ^testing.T) {
	testing.expect(t, !dterm_restore_plan(.Shell, "abc", false))
	testing.expect(t, !dterm_restore_plan(.Codex, "", false))
	testing.expect(t, dterm_restore_plan(.Codex, "019a-thread", false))
	testing.expect(t, dterm_restore_plan(.Claude, "5f0c", true), "Claude resumes a conversation it wrote")
	testing.expect(t, !dterm_restore_plan(.Claude, "5f0c", false), "never resume an id Claude never wrote")
	argv: [6]cstring
	n := agent_resume_argv(.Claude, "5f0c", &argv, context.temp_allocator)
	testing.expect(t, n >= 3 && string(argv[1]) == "--resume" && string(argv[2]) == "5f0c", "claude --resume <id>")
	n = agent_resume_argv(.Codex, "019a", &argv, context.temp_allocator)
	testing.expect(t, n >= 3 && string(argv[1]) == "resume" && string(argv[2]) == "019a", "codex resume <id>")
}

// ── Daemon terminal service, in process ───────────────────────────────────────

@(private = "file")
attach :: proc(sock, id: string) -> ^Term_Session {
	ts := term_session_create(80, 24)
	if !dterm_client_attach(ts, sock, id, .Shell, "", "", `{"project":"/p","ts":7}`) {
		term_session_destroy(ts)
		return nil
	}
	return ts
}

@(private = "file")
pump_until :: proc(ts: ^Term_Session, want: string, ms: int) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		_ = dterm_client_poll(ts, 0)
		if len(want) > 0 && strings.contains(dterm_plain_text(ts, context.temp_allocator), want) do return true
		time.sleep(2 * time.Millisecond)
	}
	return len(want) == 0
}

g_dterm_test_mu: sync.Mutex

@(private = "file")
daemon_term :: proc(id: string) -> ^Dterm {
	for x in g_dterm.terms do if x.id == id do return x
	return nil
}

@(private = "file")
scratch_dir :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	d := fmt.tprintf("%s/dterm-%s-%d", strings.trim_right(base, "/"), name, diri_getpid())
	os.make_directory(d)
	os.make_directory(fmt.tprintf("%s/sub", d))
	return d
}

// Quit the app mid-output and come back: the new pane's screen equals the daemon's, byte for
// byte; a pane that stayed attached through a resize equals it too. Then a simulated Mac restart:
// a fresh service with another boot time brings back the scrollback, marks it as earlier output,
// and starts the program again in the directory it had moved to.
@(test)
test_dterm_reattach_and_reboot :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one daemon service per process
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := scratch_dir("svc")
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	state := fmt.tprintf("%s/state.json", dir)
	script := fmt.aprintf("echo started-in $(pwd); if [ -f ran ]; then echo second-run; sleep 60; fi; cd %s/sub; touch ran; i=0; while [ $i -lt 4000 ]; do echo \"line $i $(printf '\\033[3%%dmcolor\\033[0m' $((i %% 8)))\"; i=$((i+1)); done; echo all-done; sleep 60", dir)
	defer delete(script)
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(script, context.temp_allocator), nil}
	g_dterm_test_argv = argv
	defer g_dterm_test_argv = nil
	g_dterm_client_watch = false
	g_dterm_quitting = false
	g_dterm_boot_override = 1000

	testing.expect(t, dterm_service_start(sock, state), "service starts")
	tsock := dterm_sock_path(sock, context.temp_allocator)

	a := attach(tsock, "dta")
	testing.expect(t, a != nil, "attach")
	testing.expect(t, pump_until(a, "line 200", 5000), "output arrives")
	dterm_client_request_resize(a, 100, 30) // mid-output resize: both sides reflow at the same byte
	testing.expect(t, pump_until(a, "line 900", 5000))
	g_dterm_quitting = true // the app quits mid-output
	term_session_destroy(a)
	g_dterm_quitting = false

	time.sleep(30 * time.Millisecond)
	b := attach(tsock, "dta") // the app comes back
	testing.expect(t, pump_until(b, "all-done", 60000), "the rest arrives after reattach")
	testing.expect(t, pump_until(b, "", 400)) // quiet
	dt := daemon_term("dta")
	testing.expect(t, dt != nil && dt.running)
	if dt != nil {
		testing.expect(t, dterm_snapshots_equal(b, dt.ts), "reattached screen equals the daemon's")
		testing.expect_value(t, b.primary.cols, 80) // the returning pane's size wins
	}

	// A pane attached from the start, resized twice while output streams, stays identical too.
	c := attach(tsock, "dtc")
	testing.expect(t, pump_until(c, "line 300", 5000))
	dterm_client_request_resize(c, 90, 20)
	testing.expect(t, pump_until(c, "line 1500", 30_000))
	dterm_client_request_resize(c, 120, 40)
	// As generous as the reattach above: every line forks a printf, and a loaded Mac runs
	// 4000 forks well past 10 s.
	testing.expect(t, pump_until(c, "all-done", 60_000))
	testing.expect(t, pump_until(c, "", 400))
	if dc := daemon_term("dtc"); dc != nil {
		testing.expect(t, dterm_snapshots_equal(c, dc.ts), "live pane equals the daemon's")
		testing.expect_value(t, c.primary.cols, 120)
	}
	time.sleep(DTERM_FG_DEBOUNCE_MS * 2 * time.Millisecond) // the cwd check runs after output

	// ── Mac restart ──
	b_pid := dt != nil ? dt.ts.pid : -1
	g_dterm_quitting = true
	term_session_destroy(b)
	term_session_destroy(c)
	g_dterm_quitting = false
	dterm_service_stop(true) // everything ends, as at shutdown; the screens are on disk
	if b_pid > 0 {
		code: i32
		for _ in 0 ..< 100 {
			if diri_proc_wait_nonblock(b_pid, &code) != 0 do break
			time.sleep(5 * time.Millisecond)
		}
	}
	index, _ := os.read_entire_file_from_path(fmt.tprintf("%s/terms/index.json", dir), context.temp_allocator)
	testing.expect(t, strings.contains(string(index), `/sub"`), "saved cwd is where the shell moved to")

	g_dterm_boot_override = 2000
	testing.expect(t, dterm_service_start(sock, state), "service starts after the restart")
	list := dterm_request(tsock, `{"op":"term_list"}`, context.temp_allocator)
	testing.expect(t, strings.contains(list, `"id":"dta"`) && strings.contains(list, `"id":"dtc"`), "both terminals listed")
	testing.expect(t, strings.contains(list, `"prev_boot":1000`))
	testing.expect(t, strings.contains(list, `"running":false`), "nothing runs until the app shows it")
	r := attach(tsock, "dta")
	testing.expect(t, pump_until(r, "Restored after your Mac restarted", 5000), "earlier output is marked")
	// The restarted program prints its cwd again; the scrollback from before is above it.
	testing.expect(t, pump_until(r, "second-run", 10000))
	txt := dterm_plain_text(r, context.temp_allocator)
	note := strings.index(txt, "Restored after your Mac restarted")
	testing.expect(t, strings.index(txt, "line 3999") < note, "old output above the note")
	testing.expect(t, note >= 0 && strings.contains(txt[note:], "/sub\n"), "starts again in the saved cwd")
	g_dterm_quitting = false
	term_session_destroy(r) // closing the row ends it in the daemon
	time.sleep(50 * time.Millisecond)
	testing.expect(t, !strings.contains(dterm_request(tsock, `{"op":"term_list"}`, context.temp_allocator), `"id":"dta"`), "closed row is gone")
	dterm_service_stop(true)
	g_dterm_client_watch = true
	g_dterm_boot_override = 0
}

// A daemon terminal's row: layout keeps its id; a terminal the layout never saw comes back as a row.
@(test)
test_dterm_layout_keeps_terminal_id :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one daemon service per process
	defer sync.mutex_unlock(&g_dterm_test_mu)
	doc := `{"version":1,"splits":[{"focused":1,"panes":[{"k":"chat","id":"t0"},{"k":"term","agent":"Shell","cwd":"/repo","project":"/repo","title":"Claude","ts":5,"dt":"dtabc"}],"tree":{"d":"row","r":0.4,"a":{"p":0},"b":{"p":1}}}],"active":{"split":0}}`
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.group_count = 1
	app.groups[0] = Sidebar_Group{name_len = 4, path_len = 5}
	copy(app.groups[0].name_buf[:], "diri")
	copy(app.groups[0].path_buf[:], "/repo")
	app.agent_count = 1
	app.agents[0] = Agent_Thread{group = 0, id_len = 2, title_len = 2}
	copy(app.agents[0].id_buf[:], "t0")
	app.notes_hydrated = true
	app.active_agent = 0
	app.split_vis.resizing_div = -1
	layout_restore_from_bytes(app, transmute([]u8)string(doc))
	i := dterm_agent_index(app, "dtabc")
	testing.expect(t, i >= 0, "row restored with its terminal id")
	defer for &x in app.terms do if x != nil { // the restored split showed it: a local shell (no daemon here)
		term_session_destroy(x)
		x = nil
	}
	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(app, &sb)
	testing.expect(t, strings.contains(strings.to_string(sb), `"dt":"dtabc"`), "saved again with it")
	// The same id twice is one row.
	n := app.agent_count
	layout_restore_from_bytes(app, transmute([]u8)string(doc))
	testing.expect_value(t, app.agent_count, n)
}

// 20 hidden tabs: the app keeps only their visible grids; showing one brings its history back.
@(test)
test_dterm_hidden_tabs_drop_history :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one daemon service per process
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := scratch_dir("park")
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	argv := []cstring{"/bin/sh", "-c", "i=0; while [ $i -lt 3000 ]; do echo \"history line $i with some width to it ................\"; i=$((i+1)); done; echo end-of-output; sleep 60", nil}
	g_dterm_test_argv = argv
	defer g_dterm_test_argv = nil
	g_dterm_client_watch = false
	g_dterm_quitting = false
	testing.expect(t, dterm_service_start(sock, ""), "service starts")
	tsock := dterm_sock_path(sock, context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	N :: 20
	panes: [N]^Term_Session
	{
		context.allocator = mem.tracking_allocator(&track)
		for i in 0 ..< N do panes[i] = attach(tsock, fmt.tprintf("dtp%d", i))
		for p in panes do testing.expect(t, p != nil && pump_until(p, "end-of-output", 10000))
		full := track.current_memory_allocated
		for p in panes do dterm_client_visibility(p, false, 0) // starts the clock
		for p in panes do dterm_client_visibility(p, false, 10)
		parked := track.current_memory_allocated
		fmt.printfln("dterm hidden tabs: %d terminals, app side %.1f MB shown, %.2f MB hidden (%.0f KB each)",
			N, f64(full) / (1 << 20), f64(parked) / (1 << 20), f64(parked) / N / 1024)
		testing.expect(t, parked * 10 < full, "hidden tabs keep under a tenth")
		for p in panes do testing.expect(t, p.dterm_parked && len(p.sb_lines) == 0)

		// Shown again: the history comes back from the daemon, identical to its copy.
		p := panes[3]
		dterm_client_visibility(p, true, 11)
		testing.expect(t, pump_until(p, "history line 1500", 5000), "history is back")
		testing.expect(t, len(p.sb_lines) >= TERM_SCROLLBACK_MAX - 1)
		if dt := daemon_term("dtp3"); dt != nil do testing.expect(t, dterm_snapshots_equal(p, dt.ts), "same screen as the daemon's")
		for &x in panes {
			term_session_destroy(x) // closes the rows: the daemon ends them
			x = nil
		}
	}
	dterm_service_stop(true)
	g_dterm_client_watch = true
}

// A terminal closed in the moment it starts leaves no process behind.
@(test)
test_pty_closed_at_once_ends_its_process :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-c", "while :; do sleep 0.05; done", nil}
	for _ in 0 ..< 40 {
		pid, mfd: i32 = -1, -1
		if !testing.expect_value(t, diri_pty_spawn(raw_data(argv), "", 80, 24, &pid, &mfd), 0) do return
		diri_proc_kill_group(pid)
		ended := false
		code: i32
		for _ in 0 ..< 400 {
			if diri_proc_wait_nonblock(pid, &code) != 0 {
				ended = true
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		diri_fd_close(mfd)
		if !testing.expect(t, ended, "still running") {
			posix.kill(posix.pid_t(pid), .SIGKILL)
			return
		}
	}
}

// Re-attaching to a running full-screen TUI (Claude Code / Ink) through dterm_client_spawn must
// not briefly shrink the daemon terminal to 96x30 before the pane draws its real size: a 140x48 ->
// 96x30 -> 140x48 bounce crops every line at col 96 and wipes rows below 30 while SIGWINCH sees
// 140x48 unchanged and the TUI does not repaint.
@(test)
test_dterm_reattach_preserves_tui_screen :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := scratch_dir("reattach-tui")
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	// Simulate a Claude-like TUI: enters alt screen, paints a 125-col line on row 1 and a bottom
	// prompt bar on row 48, and only repaints on SIGWINCH when the size actually changes.
	script := `
paint() {
  printf '\033[?1049h\033[2J\033[1;1H'
  printf '012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345_PAST96_TAIL_END'
  printf '\033[48;1HCLAUDE_PROMPT_BOTTOM_ROW_48'
  printf '\033[47;3H'
}
last=$(stty size)
trap 'cur=$(stty size); if [ "$cur" != "$last" ]; then last="$cur"; paint; fi' WINCH
paint
while :; do sleep 0.05; done
`
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(script, context.temp_allocator), nil}
	g_dterm_test_argv = argv
	defer g_dterm_test_argv = nil
	g_dterm_client_watch = false
	defer { g_dterm_client_watch = true }
	g_dterm_quitting = false

	testing.expect(t, dterm_service_start(sock, ""), "service starts")
	defer dterm_service_stop(true)
	tsock := dterm_sock_path(sock, context.temp_allocator)
	prev_sock := g_dterm_sock
	g_dterm_sock = strings.clone(tsock)
	defer {
		delete(g_dterm_sock)
		g_dterm_sock = prev_sock
	}

	active_text :: proc(ts: ^Term_Session, allocator := context.temp_allocator) -> string {
		sc := term_active_screen(ts)
		sb := strings.builder_make(allocator)
		for r in 0 ..< sc.rows {
			row := sc.cells[r * sc.cols:(r + 1) * sc.cols]
			end := len(row)
			for end > 0 && (row[end - 1].ch == ' ' || row[end - 1].ch == 0) do end -= 1
			for c in row[:end] {
				if c.wide_cont do continue
				strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
			}
			strings.write_byte(&sb, '\n')
		}
		return strings.to_string(sb)
	}
	pump_active :: proc(ts: ^Term_Session, want: string, ms: int) -> bool {
		start := time.tick_now()
		for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
			_ = dterm_client_poll(ts, 0)
			if len(want) > 0 && strings.contains(active_text(ts), want) do return true
			time.sleep(2 * time.Millisecond)
		}
		return len(want) == 0
	}

	// Start the session at its real desktop pane size 140x48.
	a := term_session_create(140, 48, true)
	testing.expect(t, dterm_client_attach(a, tsock, "dt_tui", .Claude, dir, "", `{"project":"/p","ts":7}`), "initial attach")
	testing.expect(t, pump_active(a, "CLAUDE_PROMPT_BOTTOM_ROW_48", 5000), "initial TUI paint")
	testing.expect(t, strings.contains(active_text(a), "_PAST96_TAIL_END"), "initial wide text")

	// App quits/detaches; daemon keeps Claude running at 140x48.
	g_dterm_quitting = true
	term_session_destroy(a)
	g_dterm_quitting = false
	time.sleep(20 * time.Millisecond)

	// User opens the app and clicks back to the lazy Claude tab (dterm_client_spawn), then the
	// first frame's draw_terminal_pane measures the 140x48 viewport and calls term_session_resize.
	app := new(App_State)
	defer free(app)
	app.dark_mode = true
	app.agent_count = 1
	app.agents[0] = Agent_Thread{data = Terminal_Data{agent = .Claude}}
	row_terminal(&app.agents[0]).dterm_id_len = copy(row_terminal(&app.agents[0]).dterm_id_buf[:], "dt_tui")

	b := dterm_client_spawn(app, &app.agents[0], dir, "")
	testing.expect(t, b != nil, "reattach via dterm_client_spawn")
	if b == nil do return
	defer {
		g_dterm_quitting = true
		term_session_destroy(b)
		g_dterm_quitting = false
	}

	// Same frame: draw_terminal_pane measures 140x48 and requests resize.
	term_session_resize(b, 140, 48)
	_ = pump_active(b, "", 250)

	txt := active_text(b)
	testing.expect_value(t, b.primary.cols, 140)
	testing.expect_value(t, b.primary.rows, 48)
	testing.expect(t, strings.contains(txt, "_PAST96_TAIL_END"), "text past column 96 must not be cropped on reattach")
	testing.expect(t, strings.contains(txt, "CLAUDE_PROMPT_BOTTOM_ROW_48"), "bottom rows past row 30 must not be wiped on reattach")

	// When the pane's actual size DID change (e.g. opened in a narrower split), it still resizes once.
	term_session_resize(b, 110, 40)
	_ = pump_active(b, "", 200)
	testing.expect_value(t, b.primary.cols, 110)
	testing.expect_value(t, b.primary.rows, 40)
	testing.expect(t, strings.contains(active_text(b), "_PAST96_TAIL_"), "TUI repainted for the new 110x40 size")
}

// A tab resized externally while hidden (e.g. phone or Diri 1.0) must reclaim its desktop pane
// size when the user switches back to it, rather than being dropped by stale dterm_req_cols/rows.
@(test)
test_dterm_return_reclaims_size_after_external_resize :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := scratch_dir("reclaim-size")
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	argv := []cstring{"/bin/sh", "-c", "echo ready; sleep 60", nil}
	g_dterm_test_argv = argv
	defer g_dterm_test_argv = nil
	g_dterm_client_watch = false
	defer { g_dterm_client_watch = true }
	g_dterm_quitting = false

	testing.expect(t, dterm_service_start(sock, ""), "service starts")
	defer dterm_service_stop(true)
	tsock := dterm_sock_path(sock, context.temp_allocator)

	ts := term_session_create(140, 48, true)
	testing.expect(t, dterm_client_attach(ts, tsock, "dt_ext", .Shell, dir, "", `{"project":"/p","ts":7}`), "attach")
	defer {
		g_dterm_quitting = true
		term_session_destroy(ts)
		g_dterm_quitting = false
	}
	testing.expect(t, pump_until(ts, "ready", 5000), "ready")
	testing.expect_value(t, ts.primary.cols, 140)
	testing.expect_value(t, ts.primary.rows, 48)

	// Tab becomes hidden; while hidden, an external viewer (phone / Diri 1.0) resizes the
	// daemon's terminal and delivers a Resize_Ack(60, 30) while dterm_req stays at 140x48.
	dterm_client_visibility(ts, false, 1.0)
	p := dterm_u16_pair(60, 30)
	dterm_frame_write(&ts.dterm_rx, .Resize_Ack, p[:])
	_ = dterm_client_poll(ts, 1.5)
	testing.expect_value(t, ts.primary.cols, 60)
	testing.expect_value(t, ts.primary.rows, 30)
	testing.expect_value(t, ts.dterm_req_cols, 140)
	testing.expect_value(t, ts.dterm_req_rows, 48)

	// User switches back to the tab on Mac and draw_terminal_pane requests 140x48 again.
	dterm_client_visibility(ts, true, 2.0)
	term_session_resize(ts, 140, 48)
	_ = pump_until(ts, "", 150)
	testing.expect_value(t, ts.primary.cols, 140)
	testing.expect_value(t, ts.primary.rows, 48)
}

// Every new terminal and every fresh Claude conversation needs its own id. On Windows the ids were
// read from /dev/urandom, which isn't there, so all of them came out zero and a new session
// attached to the terminal already running under that id.
@(test)
test_dterm_new_ids_are_unique :: proc(t: ^testing.T) {
	seen := make(map[string]bool, context.temp_allocator)
	for _ in 0 ..< 500 {
		buf: [32]u8
		id := strings.clone(dterm_new_id(buf[:]), context.temp_allocator)
		testing.expect(t, term_row_is_dterm_id(id), id)
		testing.expect(t, id != "dt0000000000000000", "an all-zero terminal id")
		testing.expect(t, !seen[id], id)
		seen[id] = true
	}
	uuids := make(map[string]bool, context.temp_allocator)
	for _ in 0 ..< 500 {
		u := dterm_new_uuid(context.temp_allocator)
		testing.expect_value(t, len(u), 36)
		testing.expect_value(t, u[14], u8('4'))
		testing.expect(t, u != "00000000-0000-4000-8000-000000000000", "an all-zero conversation id")
		testing.expect(t, !uuids[u], u)
		uuids[u] = true
	}
}

@(test)
test_dterm_snapshot_rich_round_trip :: proc(t: ^testing.T) {
	a := term_session_create(120, 40)
	defer term_session_destroy(a)

	// Mix repeated styles, truecolor fg/bg/underline, underline variants, wide CJK/emoji, and OSC-8 links.
	for i in 0 ..< 2200 {
		if i % 50 == 0 {
			feed_str(a, fmt.tprintf("\x1b[38;2;%d;%d;%d;48;2;12;16;24;4:3;58;2;255;100;50m\x1b]8;;https://example.com/row/%d\x07link-%d 漢字 日本語\x1b]8;;\x07\x1b[0m plain-%d\r\n",
				(i * 7) % 256, (i * 13) % 256, (i * 19) % 256, i, i, i))
		} else if i % 7 == 0 {
			feed_str(a, fmt.tprintf("\x1b[1;3;3%dmstyled row %d 🚀 wide テスト\x1b[0m\r\n", i % 8, i))
		} else {
			feed_str(a, fmt.tprintf("plain ascii log line %06d worker=04 latency_ms=0.42 status=ok\r\n", i))
		}
	}
	feed_str(a, "\x1b[?1049h\x1b[2J\x1b[4;6H\x1b[4:2;35malt screen 漢字\x1b[0m")

	buf := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(a, &buf, TERM_MAX_HYPERLINKS)

	b := term_session_create(80, 24)
	defer term_session_destroy(b)
	testing.expect(t, dterm_snapshot_apply(b, buf[:]), "rich snapshot applies")
	testing.expect(t, dterm_snapshots_equal(a, b), "rich snapshot byte-for-byte equal")
	testing.expect_value(t, len(b.sb_lines), len(a.sb_lines))
	testing.expect_value(t, len(b.hyperlinks), len(a.hyperlinks))
	testing.expect_value(t, b.primary.cols, 120)
	testing.expect_value(t, b.primary.rows, 40)

	// Verify truncated payloads near the end (inside multi-byte char stream & runs) fail closed cleanly.
	for trim in ([?]int{1, 2, 3, 7, 19, 127, len(buf) / 3}) {
		if trim < len(buf) {
			testing.expectf(t, !dterm_snapshot_apply(b, buf[:len(buf) - trim]), "truncated (-%d bytes) refused", trim)
		}
	}

	// Re-apply valid snapshot after failed ones: must recover cleanly.
	testing.expect(t, dterm_snapshot_apply(b, buf[:]), "recovers after rejected snapshots")
	testing.expect(t, dterm_snapshots_equal(a, b), "identical after recovery")
}

// Regression test for the lost-SIGURG deadlock in diri_fd_read_stream (daemon_posix.c):
// if rs_guard fired SIGURG before read() entered the kernel and cleared g_rs_armed, the
// blocking read() on a quiet PTY/pipe stayed stuck forever and froze every daemon terminal.
@(test)
test_fd_read_stream_timeout_never_deadlocks :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		fds: [2]posix.FD
		if !testing.expect(t, posix.pipe(&fds) == .OK, "pipe") do return
		defer {
			posix.close(fds[0])
			posix.close(fds[1])
		}
		diri_fd_set_blocking(i32(fds[0]), 1)
		buf: [64]u8
		t0 := time.tick_now()
		for i in 0 ..< 40 {
			n := diri_fd_read_stream(i32(fds[0]), &buf[0], len(buf), 1)
			testing.expectf(t, n == 0, "iter %d: idle blocking read should time out with 0, got %d", i, n)
		}
		elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
		testing.expectf(t, elapsed_ms < 2000, "40 x 1ms timeouts took %.1f ms", elapsed_ms)
	}
}
