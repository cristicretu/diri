package diri

// One PTY read for the frame's drain loop. Bytes the platform watch already pulled off the PTY
// (diri_os_fd_take, see platform_macos.m) come first; only when none are buffered does it read
// the fd directly (unwatched fds, tests). Ordering holds because the buffer is always emptied
// before a direct read. Same contract as diri_fd_read_nonblock: n > 0 bytes, 0 nothing now,
// < 0 EOF / error.
term_pty_read :: proc(fd: i32, buf: []u8) -> i32 {
	if fd < 0 || len(buf) == 0 do return -1
	n := diri_os_fd_take(fd, raw_data(buf), i32(len(buf)))
	if n != 0 do return n
	return diri_fd_read_nonblock(fd, raw_data(buf), i32(len(buf)))
}

// Bytes one terminal parses per frame. term_feed costs ~48 us/KiB (Claude Code repaints), so
// 64 KiB is ~3 ms: whole Claude frames (4-47 KiB while scrolling) land in one frame, and a
// `cat` of a huge file cannot stall the UI. The rest stays buffered for the next frame.
TERM_POLL_BYTE_BUDGET :: 64 * 1024
