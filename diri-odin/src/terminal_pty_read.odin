package diri

import "core:time"

// One PTY read for the frame's drain loop. A watched fd is read only through its buffer
// (diri_os_fd_take, see platform_macos.m): a background queue owns the fd, so reading it here too
// would reorder bytes. Unwatched fds (tests, watch table full) are read directly. Same contract as
// diri_fd_read_nonblock: n > 0 bytes, 0 nothing now, < 0 EOF / error.
term_pty_read :: proc(fd: i32, buf: []u8) -> i32 {
	if fd < 0 || len(buf) == 0 do return -1
	n := diri_os_fd_take(fd, raw_data(buf), i32(len(buf)))
	if n != -2 do return n // watched: only the background drain reads the fd
	return diri_fd_read_nonblock(fd, raw_data(buf), i32(len(buf)))
}

// Parse budget per frame, shared by every terminal. A background queue drains the PTY into a
// buffer (platform_macos.m), so the frame only parses: in 64 KiB slices until the buffer is
// empty or the frame has spent TERM_PARSE_BUDGET_MS, then it asks for the next frame. 5 ms of
// an 8.3 ms frame leaves room to draw and to handle input between frames; a `cat` of a big file
// runs at parse speed instead of the old fixed 64 KiB per frame (7.5 MB/s at 120 Hz).
TERM_PARSE_BUDGET_MS :: 5.0
TERM_PARSE_SLICE :: 64 * 1024
// The budget is shared, so one busy terminal can spend all of it, frame after frame. Every terminal
// still reads this much per frame, or the ones polled after it would freeze until it pauses.
TERM_PARSE_MIN_SLICE :: 16 * 1024

// Per thread: the app polls terminals on the frame thread; a test running app frames must not starve
// terminals that other test threads poll without a frame.
@(thread_local) g_term_parse_deadline: time.Tick

// Called once per frame before the terminals are polled; term_parse_frame_end once they all were.
term_parse_frame_begin :: proc() {
	g_term_parse_deadline = time.tick_add(time.tick_now(), time.Duration(TERM_PARSE_BUDGET_MS * f64(time.Millisecond)))
}

// The deadline belongs to this frame's poll. Left set, it makes every later poll on this thread
// that isn't part of a frame look over budget (it stopped test terminals for good).
term_parse_frame_end :: proc() {
	g_term_parse_deadline = {}
}

// What the next read may take: a full slice, or the guaranteed minimum once the budget is spent.
term_parse_slice :: proc(buf: []u8) -> []u8 {
	return term_parse_budget_spent() ? buf[:min(len(buf), TERM_PARSE_MIN_SLICE)] : buf
}

// True once this frame's parse budget is spent (no deadline outside a frame's poll).
term_parse_budget_spent :: proc() -> bool {
	if g_term_parse_deadline._nsec == 0 do return false
	return time.tick_diff(g_term_parse_deadline, time.tick_now()) >= 0
}
