package diri

import "core:strings"
import "core:sys/posix"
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
	// platform_macos.m delivers trackpad deltas as scrollingDeltaY * 1.8 with key == 1 (precise)
	return Event{kind = .Scroll, x = 400, y = 300, dy = dy * 1.8, key = Key_Code(1)}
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
	defer diri_os_unwatch_extra_fd(r)

	_ = diri_fd_write_all(w, raw_data(string("hello ")), 6)
	testing.expect_value(t, diri_os_fd_watch_pump(r), 6) // what the source handler does on wake
	_ = diri_fd_write_all(w, raw_data(string("world")), 5) // not pumped yet: still in the pipe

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
	diri_fd_close(r)
}

// macOS PTYs hold 1 KiB of unread output. Before the watch drained on wake, a frame could only
// ever see ~1 KiB of a program's output; this drives a real PTY writer and checks the watch keeps
// pulling while the program writes, and that one frame then parses up to its byte budget.
@(test)
test_pty_watch_drains_more_than_the_kernel_buffer_between_frames :: proc(t: ^testing.T) {
	argv := []cstring{"/bin/sh", "-c", "head -c 200000 /dev/zero | tr '\\000' x; sleep 2", nil}
	pid, mfd: i32 = -1, -1
	if diri_pty_spawn(raw_data(argv), "", 120, 40, &pid, &mfd) != 0 {
		testing.fail_now(t, "pty spawn failed")
	}
	defer {diri_os_unwatch_extra_fd(mfd); diri_fd_close(mfd); posix.kill(posix.pid_t(pid), .SIGKILL)}
	diri_os_watch_extra_fd(mfd)

	// 30 ms of wakeups (the dispatch source fires on every readable edge) with no frame in between.
	total := 0
	sw: time.Stopwatch
	time.stopwatch_start(&sw)
	for time.duration_milliseconds(time.stopwatch_duration(sw)) < 300 && total < 200000 {
		total += int(max(0, diri_os_fd_watch_pump(mfd)))
		time.sleep(100 * time.Microsecond)
	}
	testing.expectf(t, total >= 200000, "watch pulled only %d bytes", total)

	ts := term_session_create(120, 40, true)
	defer {ts.master_fd = -1; term_session_destroy(ts)}
	ts.master_fd = mfd
	_ = term_session_poll(ts, 0)
	left := 0
	buf: [16384]u8
	for {
		n := diri_os_fd_take(mfd, raw_data(buf[:]), i32(len(buf)))
		if n <= 0 do break
		left += int(n)
	}
	consumed := total - left
	testing.expectf(t, consumed >= TERM_POLL_BYTE_BUDGET && consumed <= TERM_POLL_BYTE_BUDGET + 16384, "one frame parsed %d bytes", consumed)
}
