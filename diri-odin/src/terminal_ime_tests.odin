package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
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

@(test)
test_terminal_ime_marked_snaps_scrollback_and_clears_selection :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	ts.scroll_offset = 5
	ts.selection = Term_Selection{
		active = true,
		anchor = {row = 0, col = 0},
		head   = {row = 0, col = 4},
	}

	// Clearing an empty composition must not jump the user out of scrollback.
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, ""))
	testing.expect_value(t, ts.scroll_offset, 5)
	testing.expect(t, ts.selection.active, "empty IME_Marked preserves selection")

	// Starting a composition jumps back to the live bottom so the preview is visible.
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "ㅎ"))
	testing.expect_value(t, ts.scroll_offset, 0)
	testing.expect(t, !ts.selection.active, "non-empty IME_Marked clears selection")
}

@(test)
test_terminal_ime_key_and_paste_clear_stale_composition :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	r, w := ime_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}

	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "한"))
	testing.expect_value(t, ts.ime_marked_len, len("한"))
	_ = term_handle_key_event(ts, Event{kind = .Key_Down, key = .Enter})
	testing.expect_value(t, ts.ime_marked_len, 0)
	testing.expect_value(t, ime_test_drain(r), "\r")

	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "글"))
	testing.expect_value(t, ts.ime_marked_len, len("글"))
	_ = term_write_paste(ts, "abc")
	testing.expect_value(t, ts.ime_marked_len, 0)
	testing.expect_value(t, ime_test_drain(r), "abc")
}

@(test)
test_terminal_ime_draw_clamps_right_edge_and_sets_ime_rect :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless init") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	vp := Rect{0, 0, 640, 240}
	m := term_compute_viewport_metrics(vp)
	ts := term_session_create(m.cols, m.rows, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("$ echo "))
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "한"))

	png, has_png := os.lookup_env("DIRI_IME_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png {
		for dark in ([]bool{true, false}) {
			th := dark ? theme_dark() : theme_light()
			dl := Draw_List{quads = quads, cap = qcap, clip = vp}
			bg := surface_color(&th, 1)
			draw_rect(&dl, vp, bg)
			ime_rect: [4]f32
			_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0, &ime_rect)
			bg[3] = 1
			cp := strings.clone_to_cstring(fmt.tprintf("%s/term-ime-%s.png", png, dark ? "dark" : "light"), context.temp_allocator)
			_ = diri_os_headless_render_png(cp, dl.count, vp.w, vp.h, &bg[0])
		}
	}

	// Move cursor to the last column and compose a wide string: the preview must shift left inside vp.
	sc := term_render_screen(ts)
	sc.cur_x = sc.cols - 1
	sc.cur_y = 0
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "한글입력"))

	th := theme_dark()
	dl := Draw_List{quads = quads, cap = qcap, clip = vp}
	ime_rect: [4]f32
	_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0, &ime_rect)

	cb := term_cell_bounds(m.ox, m.oy, m.cell_w, m.cell_h, sc.cols - 1, 0)
	testing.expect(t, ime_rect[0] >= vp.x, "IME rect stays inside left edge")
	testing.expect(t, ime_rect[0] < cb.x0, "wide composition at last column shifts left to avoid right-edge clipping")
	testing.expect(t, ime_rect[3] > 0, "IME rect height is set")
}

// Chinese Pinyin in a Pi terminal session: consecutive keystrokes update the marked text without
// auto-committing to the PTY, and a multi-chunk UTF-8 commit (> 63 bytes) lands intact.
@(test)
test_terminal_ime_chinese_pinyin_in_pi_session :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	ts.launch_agent = .Pi
	r, w := ime_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}

	// Simulate Pi startup negotiation + hidden cursor prompt at row 2.
	term_feed(ts, transmute([]u8)string("\x1b[>7u\x1b[?u\x1b[?2004h\x1b[?25lpi> "))
	_ = ime_test_drain(r)

	for step in ([?]string{"n", "ni", "ni'h", "ni'ha", "ni'hao"}) {
		_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, step))
		testing.expect_value(t, ime_test_drain(r), "")
		testing.expect_value(t, string(ts.ime_marked[:ts.ime_marked_len]), step)
	}
	// Candidate selection commits the full phrase in UTF-8 chunks without breaking codepoints.
	part1 := "你好世界，这是一段测试中文输入法连续按键"
	part2 := "提交长句子的完整内容。"
	_ = term_handle_text_event(ts, ime_test_event(.Text, part1))
	_ = term_handle_text_event(ts, ime_test_event(.Text, part2))
	testing.expect_value(t, ts.ime_marked_len, 0)
	testing.expect_value(t, ime_test_drain(r), fmt.tprintf("%s%s", part1, part2))

	// Cancelling a second composition clears the preview and writes nothing to Pi.
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, "ce'shi"))
	_ = term_handle_text_event(ts, ime_test_event(.IME_Marked, ""))
	testing.expect_value(t, ts.ime_marked_len, 0)
	testing.expect_value(t, ime_test_drain(r), "")
}

// #1613: review comments from Changes go into an agent CLI's prompt as one paste with no Enter, and
// never into a plain shell, where each line would run as a command.
@(test)
test_diff_comments_paste_into_agent_cli_only :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	defer term_session_destroy(ts)
	r, w := ime_test_pipe()
	ts.master_fd = w
	defer {diri_fd_close(w); ts.master_fd = -1; diri_fd_close(r)}
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)

	prompt := "Review comments on the diff:\n\na.odin:3\n> x := 1\nrename this\n"
	ts.bracketed_paste = true
	testing.expect(t, diff_comments_to_terminal(ts, prompt))
	testing.expect_value(t, ime_test_drain(r), "\x1b[200~Review comments on the diff:\n\na.odin:3\n> x := 1\nrename this\x1b[201~")

	ts.bracketed_paste = false
	testing.expect(t, !diff_comments_to_terminal(ts, prompt))
	testing.expect_value(t, ime_test_drain(r), "")
	n := int(diri_os_clipboard_text_len())
	testing.expect_value(t, n, len(prompt))
}
