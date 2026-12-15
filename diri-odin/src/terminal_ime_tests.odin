package diri

import "core:strings"
import "../sysport/posix"
import "core:testing"

@(private = "file")
ime_test_pipe :: proc() -> (r, w: i32) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return -1, -1
	for fd in fds {
		fl := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, fl | i32(posix.O_Flags{.NONBLOCK}))
		posix.fcntl(fd, .SETFD, i32(posix.FD_CLOEXEC))
	}
	return i32(fds[0]), i32(fds[1])
}

@(private = "file")
ime_test_drain :: proc(fd: i32) -> string {
	sb := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n := diri_fd_read_nonblock(fd, raw_data(buf[:]), i32(len(buf)))
		if n <= 0 do break
		strings.write_bytes(&sb, buf[:n])
	}
	return strings.to_string(sb)
}

@(private = "file")
ime_test_event :: proc(kind: Event_Kind, s: string) -> Event {
	ev := Event{kind = kind}
	n := copy(ev.text[:], s)
	ev.text_len = i32(n)
	return ev
}

// Typing 한글 with the macOS Korean input method: each keystroke updates the composition, and a
// syllable is committed when the next one starts or when the word ends.
@(test)
test_terminal_ime_composition_is_not_written_to_the_pty :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	r, w := ime_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}

	steps := [?]Event{
		ime_test_event(.IME_Marked, "ㅎ"),
		ime_test_event(.IME_Marked, "하"),
		ime_test_event(.IME_Marked, "한"),
		ime_test_event(.Text, "한"),
		ime_test_event(.IME_Marked, "ㄱ"),
		ime_test_event(.IME_Marked, "그"),
		ime_test_event(.IME_Marked, "글"),
	}
	for ev in steps do _ = term_handle_text_event(ts, ev)
	testing.expect_value(t, ime_test_drain(r), "한")
	testing.expect_value(t, string(ts.ime_marked[:ts.ime_marked_len]), "글")

	_ = term_handle_text_event(ts, ime_test_event(.Text, "글"))
	testing.expect_value(t, ime_test_drain(r), "글")
	testing.expect_value(t, ts.ime_marked_len, 0)
}

@(test)
test_terminal_ime_cancelled_composition_clears_the_preview :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	r, w := ime_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}

	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "ㅎ"))
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "")) // Backspace past the last jamo
	testing.expect_value(t, ts.ime_marked_len, 0)
	testing.expect_value(t, ime_test_drain(r), "")
}
