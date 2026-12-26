package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"

@(private = "file")
scroll_test_pipe :: proc() -> (r, w: i32) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return -1, -1
	for fd in fds {
		fl := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, fl | i32(posix.O_Flags{.NONBLOCK}))
		// CLOEXEC: a PTY spawned by a test on another thread must not inherit the write end (EOF
		// would never arrive while that child lives).
		posix.fcntl(fd, .SETFD, i32(posix.FD_CLOEXEC))
	}
	return i32(fds[0]), i32(fds[1])
}

@(private = "file")
scroll_test_drain :: proc(fd: i32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n := diri_fd_read_nonblock(fd, raw_data(buf[:]), i32(len(buf)))
		if n <= 0 do break
		strings.write_bytes(&sb, buf[:n])
	}
	return strings.to_string(sb)
}

// A Claude Code style fullscreen session: alt screen, any-motion mouse tracking, SGR encoding.
@(private = "file")
scroll_test_session :: proc() -> (ts: ^Term_Session, r: i32) {
	ts = term_session_create(120, 40, true)
	term_feed(ts, transmute([]u8)string("\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h"), 0)
	w: i32
	r, w = scroll_test_pipe()
	ts.master_fd = w
	return
}

@(private = "file")
scroll_test_close :: proc(ts: ^Term_Session, r: i32) {
	diri_fd_close(ts.master_fd)
	ts.master_fd = -1
	diri_fd_close(r)
	term_session_destroy(ts)
}

@(private = "file")
precise_scroll :: proc(dy: f32) -> Event {
	// platform_macos.m delivers trackpad deltas as scrollingDeltaY with key == 1 (precise)
	return Event{kind = .Scroll, x = 400, y = 300, dy = dy, key = Key_Code(1)}
}

@(test)
test_terminal_trackpad_deltas_accumulate_into_wheel_reports :: proc(t: ^testing.T) {
	ts, r := scroll_test_session()
	defer scroll_test_close(ts, r)
	vp := Rect{0, 0, 1200, 800}

	// 2 pt per frame (a slow drag): one report per 14 scaled px, never one per event.
	for _ in 0 ..< 40 do _ = term_handle_scroll(ts, vp, precise_scroll(2))
	out := scroll_test_drain(r)
	testing.expect_value(t, strings.count(out, "\x1b[<64;"), 10) // 40 * 3.6 / 14 = 10.3
	testing.expect_value(t, strings.count(out, "\x1b[<65;"), 0)

	// Reversing direction drops the remainder instead of eating the first reverse ticks.
	_ = term_handle_scroll(ts, vp, precise_scroll(-8))
	out = scroll_test_drain(r)
	testing.expect_value(t, strings.count(out, "\x1b[<65;"), 1)
	testing.expect_value(t, strings.count(out, "\x1b[<64;"), 0)
}

@(test)
test_terminal_wheel_reports_are_batched_and_capped_per_frame :: proc(t: ^testing.T) {
	ts, r := scroll_test_session()
	defer scroll_test_close(ts, r)
	vp := Rect{0, 0, 1200, 800}

	// A fast flick frame (25 pt -> 45 scaled px, x1.5 boost) yields several reports in one write.
	_ = term_handle_scroll(ts, vp, precise_scroll(25))
	out := scroll_test_drain(r)
	testing.expect_value(t, strings.count(out, "\x1b[<64;"), 4) // 67.5 / 14
	// Every report targets the cell under the pointer, 1-based.
	testing.expect(t, strings.has_prefix(out, "\x1b[<64;"), out)

	// A huge momentum frame is capped at 12 reports so a TUI never gets a flood in one read.
	_ = term_handle_scroll(ts, vp, precise_scroll(400))
	out = scroll_test_drain(r)
	testing.expect_value(t, strings.count(out, "\x1b[<64;"), 12)
}

@(test)
test_terminal_wheel_without_mouse_tracking_sends_alt_scroll_arrows :: proc(t: ^testing.T) {
	ts := term_session_create(120, 40, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("\x1b[?1049h"), 0) // alt screen, no mouse reporting (less, man)
	r, w := scroll_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}
	_ = term_handle_scroll(ts, Rect{0, 0, 1200, 800}, Event{kind = .Scroll, x = 400, y = 300, dy = 28, key = Key_Code(0)})
	testing.expect_value(t, scroll_test_drain(r), "\x1b[A\x1b[A") // one 28 pt notch = 2 lines
}

@(test)
test_pty_watch_buffer_keeps_order_and_reports_eof_after_the_data :: proc(t: ^testing.T) {
	r, w := scroll_test_pipe()
	diri_os_watch_extra_fd(r)
	// Unwatch, then close. Closed first, the fd number goes to the next pipe another test opens,
	// and unwatch re-arms the read source on it: its handler then reads (and loses) that test's
	// output, e.g. a fake agent's first lines.
	defer {diri_os_unwatch_extra_fd(r); diri_fd_close(r)}

	// The background source may drain on its own; pumping runs the same drain synchronously.
	_ = diri_fd_write_all(w, raw_data(string("hello ")), 6)
	_ = diri_os_fd_watch_pump(r)
	_ = diri_fd_write_all(w, raw_data(string("world")), 5)
	_ = diri_os_fd_watch_pump(r)

	buf: [64]u8
	sb := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 4 {
		n := term_pty_read(r, buf[:])
		if n <= 0 do break
		strings.write_bytes(&sb, buf[:n])
	}
	testing.expect_value(t, strings.to_string(sb), "hello world")

	_ = diri_fd_write_all(w, raw_data(string("bye")), 3)
	diri_fd_close(w)
	// EOF needs every copy of the write end closed. A test on another thread that is mid-fork holds
	// a copy until its child closes inherited fds, so EOF can arrive a moment after our close.
	// Keep pumping like the source handler would on the next wake; bytes must still come first.
	tail := strings.builder_make(context.temp_allocator)
	last: i32 = 0
	for _ in 0 ..< 2000 {
		_ = diri_os_fd_watch_pump(r)
		last = term_pty_read(r, buf[:])
		if last > 0 {
			strings.write_bytes(&tail, buf[:last])
			continue
		}
		if last < 0 do break
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, strings.to_string(tail), "bye")
	testing.expect_value(t, last, -1)
}

// Unwatching an fd whose peer just closed races with extra_drain() suspending the read source on
// EOF. On macOS, releasing a suspended dispatch_source_t aborts with SIGTRAP.
@(test)
test_pty_watch_unwatch_during_eof_does_not_crash :: proc(t: ^testing.T) {
	// Case 1: already suspended at EOF before unwatch.
	{
		r, w := scroll_test_pipe()
		diri_os_watch_extra_fd(r)
		diri_fd_close(w)
		_ = diri_os_fd_watch_pump(r)
		diri_os_unwatch_extra_fd(r)
		diri_fd_close(r)
	}
	// Case 2: peer closes right as unwatch runs, racing extra_drain()'s EOF suspend with teardown.
	for _ in 0 ..< 500 {
		r, w := scroll_test_pipe()
		diri_os_watch_extra_fd(r)
		_ = diri_fd_write_all(w, raw_data(string("x")), 1)
		diri_fd_close(w)
		diri_os_unwatch_extra_fd(r)
		diri_fd_close(r)
	}
	testing.expect(t, true)
}

// macOS PTYs hold 1 KiB of unread output. The watch drains the PTY on a background queue, so a
// program keeps writing while no frame runs; one frame then parses what is buffered within its
// time budget.
@(test)
test_pty_watch_drains_more_than_the_kernel_buffer_between_frames :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-c", "head -c 200000 /dev/zero | tr '\\000' x; sleep 2", nil}
	pid, mfd: i32 = -1, -1
	if diri_pty_spawn(raw_data(argv), "", 120, 40, &pid, &mfd) != 0 {
		testing.fail_now(t, "pty spawn failed")
	}
	defer {diri_os_unwatch_extra_fd(mfd); diri_fd_close(mfd); posix.kill(posix.pid_t(pid), .SIGKILL)}
	diri_os_watch_extra_fd(mfd)

	// No frame and no main run loop: only the background source reads.
	sw: time.Stopwatch
	time.stopwatch_start(&sw)
	for time.duration_milliseconds(time.stopwatch_duration(sw)) < 2000 && diri_os_fd_pending(mfd) < 200000 {
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, diri_os_fd_pending(mfd) >= 200000, "watch buffered only %d bytes", diri_os_fd_pending(mfd))

	ts := term_session_create(120, 40, true)
	defer {ts.master_fd = -1; term_session_destroy(ts)}
	ts.master_fd = mfd
	_ = term_session_poll(ts, 0) // no frame deadline set: parses everything buffered
	testing.expect_value(t, diri_os_fd_pending(mfd), 0)
	testing.expect_value(t, ts.primary.cells[0].ch, 'x')
}

// The parse budget ends with the frame's poll: a terminal polled later on the same thread, outside
// a frame, reads normally (a leftover deadline used to stop it for good).
@(test)
test_term_parse_deadline_ends_with_the_frame :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	_ = poll_all_terminals(app)
	time.sleep(time.Duration(TERM_PARSE_BUDGET_MS + 1) * time.Millisecond)
	testing.expect(t, !term_parse_budget_spent())
}

// One busy tab can spend the whole frame budget. The terminals polled after it still get a bounded
// slice each frame, so they keep updating.
@(test)
test_term_gets_a_slice_when_the_frame_budget_is_spent :: proc(t: ^testing.T) {
	defer term_parse_frame_end()
	spent := time.tick_add(time.tick_now(), -time.Millisecond) // the busy tab ran first

	// A terminal the app runs itself.
	ts := term_session_create(80, 24, true)
	r, w := scroll_test_pipe()
	ts.master_fd = r
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r); term_session_destroy(ts)}
	out: [40 * 1024]u8
	for &b in out do b = 'x'
	testing.expect_value(t, diri_fd_write_all(w, raw_data(out[:]), i32(len(out))), 0)
	g_term_parse_deadline = spent
	testing.expect(t, term_session_poll(ts, 0), "reads with the budget spent")
	testing.expect_value(t, ts.primary.cells[0].ch, 'x')
	testing.expect_value(t, len(scroll_test_drain(r)), len(out) - TERM_PARSE_MIN_SLICE) // and no more than the slice

	// A terminal the daemon runs.
	dt := term_session_create(80, 24, true)
	dr, dw := scroll_test_pipe()
	dt.dterm = true
	dt.master_fd = dr
	dt.dterm_dark = dt.dark_mode_hint ? 1 : 0
	defer {diri_fd_close(dw); dt.dterm = false; dt.master_fd = -1; diri_fd_close(dr); term_session_destroy(dt)}
	frame := make([dynamic]u8, context.temp_allocator)
	dterm_frame_write(&frame, .Data, transmute([]u8)string("hello"))
	testing.expect_value(t, diri_fd_write_all(dw, raw_data(frame[:]), i32(len(frame))), 0)
	testing.expect(t, dterm_client_poll(dt, 0), "reads with the budget spent")
	testing.expect_value(t, dt.primary.cells[0].ch, 'h')
}

@(test)
test_terminal_mouse_drag_clamps_past_edges_and_release :: proc(t: ^testing.T) {
	ts, r := scroll_test_session()
	defer scroll_test_close(ts, r)
	vp := Rect{100, 60, 1000, 600}
	m := term_compute_viewport_metrics(vp)
	term_session_resize(ts, m.cols, m.rows)
	sc := term_active_screen(ts)

	// 1. Press in the middle and drag straight above the top edge: TUI must receive clamped row 1.
	start_x := m.ox + 10.5 * m.cell_w
	start_y := m.oy + 5.5 * m.cell_h
	testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = start_x, y = start_y}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<0;11;6M")

	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = start_x, y = vp.y - 40}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<32;11;1M")

	// 2. Dragging left of the viewport clamps col to 1 while still tracking row motion.
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = vp.x - 30, y = m.oy + 8.5 * m.cell_h}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<32;1;9M")

	// 3. Dragging past the bottom edge clamps row to sc.rows, and releasing outside reports that
	// same clamped edge cell instead of snapping back to (1, 1).
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = start_x, y = vp.y + vp.h + 40}))
	want_bot_drag := strings.concatenate({"\x1b[<32;11;", string(scroll_test_itoa(sc.rows)), "M"}, context.temp_allocator)
	testing.expect_value(t, scroll_test_drain(r), want_bot_drag)

	testing.expect(t, term_handle_mouse_up(ts, vp, Event{kind = .Mouse_Up, x = start_x, y = vp.y + vp.h + 40}))
	want_bot_rel := strings.concatenate({"\x1b[<0;11;", string(scroll_test_itoa(sc.rows)), "m"}, context.temp_allocator)
	testing.expect_value(t, scroll_test_drain(r), want_bot_rel)

	// 4. Free hover outside the viewport (button not held) is still ignored.
	testing.expect(t, !term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = vp.x - 20, y = vp.y - 20}))
	testing.expect_value(t, scroll_test_drain(r), "")

	// 5. Pressing directly on row 0 and dragging straight up past the top edge still emits a
	// Motion_Held report on crossing outside so TUI edge autoscroll can start.
	testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = start_x, y = m.oy + 0.5 * m.cell_h}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<0;11;1M")
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = start_x, y = vp.y - 25}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<32;11;1M")
	testing.expect(t, term_handle_mouse_up(ts, vp, Event{kind = .Mouse_Up, x = start_x, y = vp.y - 25}))
	testing.expect_value(t, scroll_test_drain(r), "\x1b[<0;11;1m")
}

@(private = "file")
scroll_test_itoa :: proc(v: int) -> string {
	buf: [16]u8
	n := v
	if n == 0 do return "0"
	i := len(buf)
	for n > 0 {
		i -= 1
		buf[i] = u8('0' + (n % 10))
		n /= 10
	}
	return strings.clone(string(buf[i:]), context.temp_allocator)
}

@(test)
test_terminal_selection_drag_autoscrolls_past_edges :: proc(t: ^testing.T) {
	ts := term_session_create(40, 10, true)
	defer term_session_destroy(ts)

	// Populate 40 lines on a 10-row primary screen -> 30 rows in scrollback.
	for i in 0 ..< 40 {
		line := strings.concatenate({"Line ", scroll_test_itoa(i), i < 39 ? "\r\n" : ""}, context.temp_allocator)
		term_feed(ts, transmute([]u8)line, 0)
	}
	testing.expect_value(t, len(ts.sb_lines), 30)

	vp := Rect{100, 60, 420, 220}
	m := term_compute_viewport_metrics(vp)
	start_x := m.ox + 5.5 * m.cell_w
	start_y := m.oy + 5.5 * m.cell_h

	// 1. Stationary click in the top padding without moving must not autoscroll.
	testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = start_x, y = vp.y + 2}))
	testing.expect(t, !term_step_drag_autoscroll(ts, vp, start_x, vp.y + 2, 0.05))
	testing.expect_value(t, ts.scroll_offset, 0)
	_ = term_handle_mouse_up(ts, vp, Event{kind = .Mouse_Up, x = start_x, y = vp.y + 2})

	// 2. Start drag in the middle and drag past the top edge: head clamps and scrollback scrolls up.
	testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = start_x, y = start_y}))
	anchor_row := ts.selection.anchor.row
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = vp.x - 10, y = vp.y - 60}))
	testing.expect_value(t, ts.selection.head.col, 0) // past left margin reaches column 0
	testing.expect_value(t, ts.selection.head.row, term_window_to_abs_row(ts, 0))

	still := false
	for _ in 0 ..< 10 {
		still = term_step_drag_autoscroll(ts, vp, vp.x - 10, vp.y - 60, 0.05)
	}
	testing.expect(t, still, "keeps scheduling frames while more scrollback remains")
	testing.expect(t, ts.scroll_offset > 0, "scrolled up into scrollback")
	testing.expect_value(t, ts.selection.anchor.row, anchor_row)
	testing.expect_value(t, ts.selection.head.row, term_window_to_abs_row(ts, 0))
	testing.expect(t, ts.selection.head.row < anchor_row, "selection extended upward into scrollback")

	// 3. Keep holding past top edge until reaching the oldest scrollback row, then stop ticking.
	for _ in 0 ..< 80 {
		still = term_step_drag_autoscroll(ts, vp, vp.x - 10, vp.y - 120, 0.05)
	}
	testing.expect_value(t, ts.scroll_offset, len(ts.sb_lines))
	testing.expect(t, !still, "stops ticking once at top of scrollback")
	testing.expect_value(t, ts.selection.head.row, i64(0))

	// 4. Drag past the bottom edge: scrolls back down toward live bottom.
	bot_y := m.oy + f32(ts.primary.rows) * m.cell_h + 60
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = start_x, y = bot_y}))
	for _ in 0 ..< 10 {
		still = term_step_drag_autoscroll(ts, vp, start_x, bot_y, 0.05)
	}
	testing.expect(t, ts.scroll_offset < len(ts.sb_lines), "scrolled back down toward live grid")
	testing.expect_value(t, ts.selection.head.row, term_window_to_abs_row(ts, ts.primary.rows - 1))

	// 5. Releasing ends dragging and stops autoscroll.
	testing.expect(t, term_handle_mouse_up(ts, vp, Event{kind = .Mouse_Up, x = start_x, y = bot_y}))
	testing.expect(t, !term_step_drag_autoscroll(ts, vp, start_x, bot_y, 0.05))

	// 6. Alt-screen local selection (Shift+drag) does not touch primary scroll_offset.
	ts.scroll_offset = 0
	term_feed(ts, transmute([]u8)string("\x1b[?1049h"), 0)
	testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = start_x, y = start_y, mods = MOD_SHIFT}))
	testing.expect(t, term_handle_mouse_move(ts, vp, Event{kind = .Mouse_Move, x = start_x, y = vp.y - 40, mods = MOD_SHIFT}))
	testing.expect(t, !term_step_drag_autoscroll(ts, vp, start_x, vp.y - 40, 0.05))
	testing.expect_value(t, ts.scroll_offset, 0)
}

@(test)
test_terminal_shift_click_extends :: proc(t: ^testing.T) {
	ts, r := scroll_test_session()
	defer scroll_test_close(ts, r)
	vp := Rect{100, 60, 1000, 600}
	m := term_compute_viewport_metrics(vp)
	term_session_resize(ts, m.cols, m.rows)
	term_feed(ts, transmute([]u8)string("\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[2J\x1b[Hone two three four\r\nfive six seven"), 0)
	press :: proc(ts: ^Term_Session, vp: Rect, col, row: int, mods: u32 = 0, clicks := 1, to := -1) {
		m := term_compute_viewport_metrics(vp)
		ev := Event{kind = .Mouse_Down, x = m.ox + (f32(col) + 0.5) * m.cell_w, y = m.oy + (f32(row) + 0.5) * m.cell_h, mods = mods}
		_ = term_handle_mouse_down(ts, vp, ev, clicks)
		ev.kind = .Mouse_Move
		ev.x += 1 // a hand is never quite still
		if clicks == 1 && mods != 0 do _ = term_handle_mouse_move(ts, vp, ev)
		if to >= 0 {
			ev.x = m.ox + (f32(to) + 0.5) * m.cell_w
			_ = term_handle_mouse_move(ts, vp, ev)
		}
		ev.kind = .Mouse_Up
		_ = term_handle_mouse_up(ts, vp, ev)
	}
	is :: proc(t: ^testing.T, ts: ^Term_Session, want: string, loc := #caller_location) {
		testing.expect_value(t, term_extract_selected_text(ts, context.temp_allocator), want, loc = loc)
	}
	press(ts, vp, 5, 0, clicks = 2)
	is(t, ts, "two")
	press(ts, vp, 12, 0, MOD_SHIFT)
	is(t, ts, "two three")
	press(ts, vp, 3, 1, MOD_SHIFT)
	is(t, ts, "two three four\nfive")
	press(ts, vp, 6, 0, MOD_SHIFT)
	is(t, ts, "two")
	press(ts, vp, 0, 0, MOD_SHIFT)
	is(t, ts, "one two")
	press(ts, vp, 4, 0)
	press(ts, vp, 12, 0, MOD_SHIFT)
	is(t, ts, "two three")
	press(ts, vp, 4, 0)
	is(t, ts, "")

	// In a program that reads the mouse ⇧ is how text is selected at all: a drag starts anew, a click extends.
	term_feed(ts, transmute([]u8)string("\x1b[?1002h\x1b[?1006h"), 0)
	press(ts, vp, 0, 0, MOD_SHIFT, to = 2)
	is(t, ts, "one")
	press(ts, vp, 6, 0, MOD_SHIFT)
	is(t, ts, "one two")
	press(ts, vp, 0, 1, MOD_SHIFT, to = 3)
	is(t, ts, "five")
	testing.expect_value(t, scroll_test_drain(r), "")
}

@(test)
test_term_autoscroll_visual :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_TERM_AUTOSCROLL_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
	}
	_ = os.make_directory_all(png)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	cap: i32
	quads := diri_os_headless_quad_buf(&cap)

	term_font_set(13.5)
	term_font_set_family("")

	tw, th_h := f32(580), f32(280)
	hdr_h := f32(36)
	vp := Rect{0, hdr_h + 1, tw, th_h - hdr_h - 1}
	m := term_compute_viewport_metrics(vp)

	make_agy_session :: proc(m: Term_Viewport_Metrics) -> ^Term_Session {
		ts := term_session_create(m.cols, m.rows, true)
		lines := [?]string{
			"\x1b[90m> Summarize the recent changes in src/api/\x1b[0m",
			"  01  src/api/client.ts       retry on 503 with backoff",
			"  02  src/api/auth.ts         refresh token before expiry",
			"  03  src/api/orders.ts       paginate list endpoints",
			"  04  src/api/orders.ts       validate currency codes",
			"  05  src/api/webhooks.ts     verify HMAC-SHA256 header",
			"  06  src/api/webhooks.ts     reject replayed timestamps",
			"  07  src/api/cache.ts        bound in-memory LRU at 512",
			"  08  src/api/cache.ts        invalidate on write",
			"  09  src/api/rate_limit.ts   respect Retry-After header",
			"  10  src/api/metrics.ts      record p95 request latency",
			"  11  src/api/metrics.ts      drop high-cardinality tags",
			"  12  src/api/stream.ts       flush SSE chunks on newline",
			"  13  src/api/stream.ts       close idle sockets at 60s",
			"  14  src/api/errors.ts       preserve upstream request ID",
			"  15  src/api/errors.ts       map 429 to RateLimitError",
			"  16  src/api/health.ts       check database read replica",
			"  17  src/api/health.ts       report build commit hash",
			"  18  src/api/config.ts       parse timeout env as ms",
			"  19  src/api/config.ts       default region to us-east",
			"  20  src/api/uploads.ts      stream multipart to storage",
			"  21  src/api/uploads.ts      enforce 25 MB part limit",
			"  22  src/api/search.ts       normalize diacritics in query",
			"  23  src/api/search.ts       highlight matched snippets",
			"  24  src/api/export.ts       write CSV with UTF-8 BOM",
			"  25  src/api/export.ts       cap synchronous export rows",
			"  26  tests/api.test.ts       42 passed (1.18s)",
			"  27  Done. All checks passed.",
			"\x1b[90m──────────────────────────────────────────────────────────\x1b[0m",
			"\x1b[32m>\x1b[0m ",
		}
		for l, idx in lines {
			term_feed(ts, transmute([]u8)l, 0)
			if idx < len(lines) - 1 do term_feed(ts, transmute([]u8)string("\r\n"), 0)
		}
		ts.cursor_visible = false
		return ts
	}

	render_frame :: proc(quads: [^]Quad, cap: i32, ts: ^Term_Session, vp: Rect, tw, th_h, hdr_h: f32, dark: bool, px, py: f32, held: bool, out_path: cstring) {
		th := theme_build(.Neutral, dark, false)
		tbg := surface_color(&th, 1); tbg[3] = 1
		hbg := surface_color(&th, 0); hbg[3] = 1
		dl := Draw_List{quads = quads, cap = cap, count = 0}
		draw_rect(&dl, Rect{0, 0, tw, th_h}, tbg, 0)
		// Window header bar above the terminal viewport so the top edge boundary is obvious.
		draw_rect(&dl, Rect{0, 0, tw, hdr_h}, hbg, 0)
		draw_rect(&dl, Rect{0, hdr_h, tw, 1}, th.border, 0)
		draw_text(&dl, "agy  —  ~/app", 16, 11, 12.5, th.text_muted, .Medium)
		_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0, nil)
		// Pointer marker showing where the drag is held (especially above the terminal edge).
		if px >= 0 && py >= 0 {
			ring := held ? Color{0.96, 0.42, 0.34, 0.95} : Color{0.55, 0.58, 0.64, 0.75}
			fill := held ? Color{0.96, 0.42, 0.34, 0.28} : Color{0.55, 0.58, 0.64, 0.16}
			r := f32(7.0)
			draw_rect(&dl, Rect{px - r, py - r, r * 2, r * 2}, fill, r, ring, 1.8)
			draw_rect(&dl, Rect{px - 2, py - 2, 4, 4}, ring, 2)
		}
		_ = diri_os_headless_render_png(out_path, dl.count, tw, th_h, &tbg[0])
	}

	start_x := m.ox + 28.5 * m.cell_w
	start_y := m.oy + f32(max(2, m.rows - 4)) * m.cell_h + 0.5 * m.cell_h
	mid_y   := m.oy + 2.5 * m.cell_h
	over_y  := f32(16.0) // inside the header bar, above term_vp.y

	// Animated frame sequence: before (main drops out-of-bounds move & never autoscrolls) vs after.
	ts_before := make_agy_session(m)
	defer term_session_destroy(ts_before)
	ts_after := make_agy_session(m)
	defer term_session_destroy(ts_after)

	_ = term_handle_mouse_down(ts_before, vp, Event{kind = .Mouse_Down, x = start_x, y = start_y})
	_ = term_handle_mouse_down(ts_after, vp, Event{kind = .Mouse_Down, x = start_x, y = start_y})

	for f in 0 ..< 24 {
		py: f32
		held := f < 20
		if f < 6 {
			frac := f32(f) / 5.0
			py = start_y + (mid_y - start_y) * frac
		} else {
			py = over_y
		}
		if held {
			// On main, move was only applied while inside vp.
			if rect_contains(vp, start_x, py) {
				_ = term_handle_mouse_move(ts_before, vp, Event{kind = .Mouse_Move, x = start_x, y = py})
			}
			_ = term_handle_mouse_move(ts_after, vp, Event{kind = .Mouse_Move, x = start_x, y = py})
			_ = term_step_drag_autoscroll(ts_after, vp, start_x, py, 0.065)
		} else if f == 20 {
			_ = term_handle_mouse_up(ts_before, vp, Event{kind = .Mouse_Up, x = start_x, y = py})
			_ = term_handle_mouse_up(ts_after, vp, Event{kind = .Mouse_Up, x = start_x, y = py})
		}
		render_frame(quads, cap, ts_before, vp, tw, th_h, hdr_h, true, start_x, py, held, fmt.ctprintf("%s/seq-before-%02d.png", png, f))
		render_frame(quads, cap, ts_after, vp, tw, th_h, hdr_h, true, start_x, py, held, fmt.ctprintf("%s/seq-after-%02d.png", png, f))
	}

	// Still before/after PNGs in dark and light themes at the peak of the drag.
	for dark in ([2]bool{true, false}) {
		tag := dark ? "dark" : "light"
		render_frame(quads, cap, ts_before, vp, tw, th_h, hdr_h, dark, start_x, over_y, true, fmt.ctprintf("%s/before-%s.png", png, tag))
		render_frame(quads, cap, ts_after, vp, tw, th_h, hdr_h, dark, start_x, over_y, true, fmt.ctprintf("%s/after-%s.png", png, tag))
	}
}

@(test)
test_term_pump_holds_split_spinner_without_drawing :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.agent_count = 1
	app.active_agent = 0
	app.elapsed_sec = 1.0

	ts := term_session_create(80, 24, true)
	r, w := scroll_test_pipe()
	diri_os_watch_extra_fd(r)
	ts.master_fd = r
	defer {
		ts.master_fd = -1
		diri_os_unwatch_extra_fd(r)
		diri_fd_close(r)
		diri_fd_close(w)
		term_session_destroy(ts)
	}
	app.terms[0] = ts
	app.agents[0].data = Terminal_Data{slot = 0}

	// 1. Initial spinner line draws normally.
	line := "Running Gradle task 'assembleRelease'...  ⣷"
	_ = diri_fd_write_all(w, raw_data(line), i32(len(line)))
	_ = diri_os_fd_watch_pump(r)
	testing.expect(t, term_pump(app), "initial spinner line triggers a draw")
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, 43)
	testing.expect_value(t, term_render_screen(ts).cells[42].ch, '⣷')

	// 2. Write #1 (`\b`): term_pump holds the snapshot and skips drawing a torn frame.
	app.elapsed_sec = 1.100
	bs := "\b"
	_ = diri_fd_write_all(w, raw_data(bs), i32(len(bs)))
	_ = diri_os_fd_watch_pump(r)
	testing.expect(t, !term_pump(app), "split \\b must not draw a torn cursor frame")
	testing.expect(t, ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, 43)
	testing.expect_value(t, term_render_screen(ts).cells[42].ch, '⣷')

	// 3. Write #2 (`⠟`): term_pump releases immediately and draws the next spinner glyph.
	app.elapsed_sec = 1.101
	nxt := "⠟"
	_ = diri_fd_write_all(w, raw_data(nxt), i32(len(nxt)))
	_ = diri_os_fd_watch_pump(r)
	testing.expect(t, term_pump(app), "replacement glyph draws immediately")
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, 43)
	testing.expect_value(t, term_render_screen(ts).cells[42].ch, '⠟')

	// 4. Standalone `\b` with no follow-up commits once TERM_IMPLICIT_SYNC_SEC elapses.
	app.elapsed_sec = 1.200
	_ = diri_fd_write_all(w, raw_data(bs), i32(len(bs)))
	_ = diri_os_fd_watch_pump(r)
	testing.expect(t, !term_pump(app), "standalone \\b held initially")
	testing.expect(t, ts.implicit_sync)
	app.elapsed_sec = 1.230
	testing.expect(t, term_pump(app), "expired hold flushes and triggers a draw")
	testing.expect(t, !ts.implicit_sync)
	testing.expect_value(t, term_render_screen(ts).cur_x, 42)
}
