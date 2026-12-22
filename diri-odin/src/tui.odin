package diri

import "core:fmt"
import "core:strings"

TUI_State :: struct {
	client:       Daemon_Client,
	active_idx:   int, // -1 = new chat
	active_id:    string,
	model_idx:    int,
	input_buf:    [512]u8,
	input_len:    int,
	scroll_lines: int,
	quit:         bool,
}

// The TUI's current model: the picked entry, else the thread's (or default) raw model ID.
tui_current_model :: proc(t: ^TUI_State) -> Model_Spec {
	cat := model_catalog_slice()
	if t.model_idx >= 0 && t.model_idx < len(cat) do return cat[t.model_idx]
	if t.active_idx >= 0 && t.active_idx < len(t.client.state.threads) do return model_spec_by_id(t.client.state.threads[t.active_idx].model_id)
	return model_spec_by_id(t.client.state.prefs.default_model)
}

tui_write_stdout :: proc(s: string) {
	if len(s) == 0 do return
	bytes := transmute([]u8)s
	_ = diri_fd_write_all(1, raw_data(bytes), i32(len(bytes)))
}

tui_sync_active :: proc(t: ^TUI_State) {
	if len(t.active_id) > 0 {
		idx := store_find_thread(&t.client.state, t.active_id)
		if idx >= 0 {
			t.active_idx = idx
			t.model_idx = model_index_by_id(t.client.state.threads[idx].model_id)
			return
		}
	}
	if len(t.client.state.threads) > 0 && t.active_idx < 0 {
		t.active_idx = 0
		delete(t.active_id)
		t.active_id = strings.clone(t.client.state.threads[0].id)
		t.model_idx = model_index_by_id(t.client.state.threads[0].model_id)
	} else if t.active_idx >= len(t.client.state.threads) {
		t.active_idx = len(t.client.state.threads) - 1
	}
}

tui_truncate :: proc(s: string, max_cols: int) -> string {
	if max_cols <= 0 do return ""
	if len(s) <= max_cols do return s
	if max_cols <= 2 do return s[:max_cols]
	return s[:max_cols - 1]
}

tui_render :: proc(t: ^TUI_State) {
	cols: i32 = 100
	rows: i32 = 30
	diri_term_size(&cols, &rows)
	w := max(int(cols), 48)
	h := max(int(rows), 14)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)

	// Hide cursor & move home
	strings.write_string(&sb, "\x1b[?25l\x1b[H")

	cur_spec := tui_current_model(t)
	active_running := false
	active_title := "New session"
	if t.active_idx >= 0 && t.active_idx < len(t.client.state.threads) {
		th := &t.client.state.threads[t.active_idx]
		active_running = thread_working(th)
		if len(th.title) > 0 do active_title = th.title
	}

	// Row 1: Top Status Bar
	strings.write_string(&sb, "\x1b[7m")
	status_txt := active_running ? "● running" : "○ live"
	hdr := fmt.tprintf(" Diri TUI │ %s │ [%s] │ %s │ Tab model  ^N new  ^Q detach ",
		tui_truncate(active_title, max(12, w - 58)), cur_spec.label, status_txt)
	if len(hdr) > w do hdr = hdr[:w]
	strings.write_string(&sb, hdr)
	for _ in len(hdr) ..< w do strings.write_byte(&sb, ' ')
	strings.write_string(&sb, "\x1b[0m\x1b[K\r\n")

	// Split layout: left sidebar + right chat area
	left_w := min(28, max(18, w / 4))
	right_w := max(20, w - left_w - 3)
	body_h := max(6, h - 4)

	// Build wrapped chat lines for right pane (using native Words ANSI renderer!)
	chat_lines := make([dynamic]string, 0, 64, context.temp_allocator)
	if t.active_idx >= 0 && t.active_idx < len(t.client.state.threads) {
		th := &t.client.state.threads[t.active_idx]
		for &m, mi in th.messages {
			if m.from_user {
				append(&chat_lines, "\x1b[36mYou:\x1b[0m")
				append(&chat_lines, fmt.tprintf("  %s", m.text))
			} else {
				mspec := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : th.model_id)
				append(&chat_lines, fmt.tprintf("\x1b[33m%s:\x1b[0m", mspec.label))
				for st0 in m.steps {
					st := subagent_step_plain(st0)
					if len(st) == 0 do continue
					append(&chat_lines, fmt.tprintf("\x1b[2m  · %s\x1b[0m", tui_truncate(st, right_w - 5)))
				}
				is_streaming := th.running && (mi == len(th.messages) - 1)
				words_append_ansi_lines(m.text, is_streaming, right_w, &chat_lines, context.temp_allocator)
			}
			append(&chat_lines, "")
		}
		if th.running {
			append(&chat_lines, "\x1b[2m  ··· streaming response (Ctrl+C to stop)\x1b[0m")
		}
		if len(th.last_error) > 0 {
			append(&chat_lines, fmt.tprintf("\x1b[31m  ! %s\x1b[0m", tui_truncate(th.last_error, right_w - 4)))
		}
	} else {
		append(&chat_lines, "\x1b[2m  Start a new conversation below.\x1b[0m")
		append(&chat_lines, "\x1b[2m  Press Tab anytime to switch Claude / Codex / Gemini mid-thread.\x1b[0m")
		append(&chat_lines, "\x1b[2m  Quitting Diri GUI or TUI leaves the daemon & running agents alive.\x1b[0m")
	}

	// Pin chat scroll to bottom cleanly
	max_scroll := max(0, len(chat_lines) - body_h)
	start_line := max(0, max_scroll - t.scroll_lines)

	// Render body rows
	for row in 0 ..< body_h {
		// Left sidebar column
		if row == 0 {
			lbl := "Sessions"
			strings.write_string(&sb, "\x1b[2m ")
			strings.write_string(&sb, lbl)
			strings.write_string(&sb, "\x1b[0m")
			for _ in (len(lbl) + 1) ..< left_w do strings.write_byte(&sb, ' ')
		} else {
			ti := row - 1
			if ti < len(t.client.state.threads) {
				th := &t.client.state.threads[ti]
				sel := (ti == t.active_idx)
				if sel do strings.write_string(&sb, "\x1b[7m")
				prefix := thread_working(th) ? " ● " : (sel ? " ▸ " : "   ")
				title := tui_truncate(len(th.title) > 0 ? th.title : "Untitled", left_w - 4)
				strings.write_string(&sb, prefix)
				strings.write_string(&sb, title)
				used := 3 + len(title)
				for _ in used ..< left_w do strings.write_byte(&sb, ' ')
				if sel do strings.write_string(&sb, "\x1b[0m")
			} else {
				for _ in 0 ..< left_w do strings.write_byte(&sb, ' ')
			}
		}

		strings.write_string(&sb, " \x1b[2m│\x1b[0m ")

		li := start_line + row
		if li < len(chat_lines) {
			strings.write_string(&sb, chat_lines[li])
		}
		strings.write_string(&sb, "\x1b[K\r\n")
	}

	// Separator
	strings.write_string(&sb, "\x1b[2m")
	for _ in 0 ..< w do strings.write_string(&sb, "─")
	strings.write_string(&sb, "\x1b[0m\x1b[K\r\n")

	// Composer input bar
	prompt_prefix := fmt.tprintf(" [%s] > ", cur_spec.short)
	vis_in := string(t.input_buf[:t.input_len])
	max_in := max(8, w - len(prompt_prefix) - 2)
	if len(vis_in) > max_in {
		vis_in = vis_in[len(vis_in) - max_in:]
	}
	strings.write_string(&sb, "\x1b[1m")
	strings.write_string(&sb, prompt_prefix)
	strings.write_string(&sb, "\x1b[0m")
	strings.write_string(&sb, vis_in)
	strings.write_string(&sb, "\x1b[K\r\n")

	// Footer hint
	hint := " Enter: send │ ↑/↓: switch thread │ Tab: switch model │ Ctrl+C: stop agent │ Ctrl+Q: detach"
	if len(hint) > w do hint = hint[:w]
	strings.write_string(&sb, "\x1b[2m")
	strings.write_string(&sb, hint)
	strings.write_string(&sb, "\x1b[0m\x1b[K")

	// Position blinking cursor in composer
	cur_col := len(prompt_prefix) + len(vis_in) + 1
	fmt.sbprintf(&sb, "\x1b[%d;%dH\x1b[?25h", h - 1, cur_col)
	tui_write_stdout(strings.to_string(sb))
}

tui_handle_input_bytes :: proc(t: ^TUI_State, data: []u8) {
	cat := model_catalog_slice()
	i := 0
	for i < len(data) {
		b := data[i]
		if b == 0x1b { // ESC sequence
			if i + 2 < len(data) && data[i + 1] == '[' {
				switch data[i + 2] {
				case 'A': // Up arrow -> previous thread
					if t.active_idx > 0 {
						t.active_idx -= 1
						delete(t.active_id)
						t.active_id = strings.clone(t.client.state.threads[t.active_idx].id)
						t.model_idx = model_index_by_id(t.client.state.threads[t.active_idx].model_id)
						t.scroll_lines = 0
					}
				case 'B': // Down arrow -> next thread
					if t.active_idx + 1 < len(t.client.state.threads) {
						t.active_idx += 1
						delete(t.active_id)
						t.active_id = strings.clone(t.client.state.threads[t.active_idx].id)
						t.model_idx = model_index_by_id(t.client.state.threads[t.active_idx].model_id)
						t.scroll_lines = 0
					}
				}
				i += 3
				continue
			}
			i += 1
			continue
		}
		switch b {
		case 17: // Ctrl+Q -> detach cleanly (daemon keeps running!)
			t.quit = true
		case 3: // Ctrl+C -> stop running agent (or detach if idle)
			if t.active_idx >= 0 && t.active_idx < len(t.client.state.threads) && thread_working(&t.client.state.threads[t.active_idx]) {
				daemon_client_stop_thread(&t.client, t.client.state.threads[t.active_idx].id)
			} else {
				t.quit = true
			}
		case 13: // Enter -> send prompt (Wait: Ctrl+M is also 13 in terminals! Let's use Ctrl+T (20) OR Tab (9) to cycle model so Enter always sends!)
			prompt := strings.trim_space(string(t.input_buf[:t.input_len]))
			if len(prompt) > 0 {
				tid := (t.active_idx >= 0 && t.active_idx < len(t.client.state.threads)) ? t.client.state.threads[t.active_idx].id : ""
				gidx := (t.active_idx >= 0 && t.active_idx < len(t.client.state.threads)) ? t.client.state.threads[t.active_idx].group_idx : 0
				mid := tui_current_model(t).id
				daemon_client_send_prompt(&t.client, tid, gidx, mid, prompt, "")
				t.input_len = 0
				t.scroll_lines = 0
			}
		case 9, 20: // Tab or Ctrl+T -> cycle model mid-thread!
			if len(cat) == 0 do break
			for _ in cat {
				t.model_idx = (t.model_idx + 1) % len(cat)
				if !cat[t.model_idx].more do break
			}
			if t.active_idx >= 0 && t.active_idx < len(t.client.state.threads) {
				daemon_client_set_thread_model(&t.client, t.client.state.threads[t.active_idx].id, cat[t.model_idx].id)
			}
		case 14: // Ctrl+N -> new thread
			t.active_idx = -1
			delete(t.active_id)
			t.active_id = ""
			t.scroll_lines = 0
		case 127, 8: // Backspace
			if t.input_len > 0 {
				t.input_len -= 1
			}
		case 21: // Ctrl+U -> clear line
			t.input_len = 0
		case:
			if b >= 0x20 && b < 0x7f && t.input_len < len(t.input_buf) - 1 {
				t.input_buf[t.input_len] = b
				t.input_len += 1
			}
		}
		i += 1
	}
}

tui_run :: proc(sock_path, state_path, log_path: string) -> int {
	t: TUI_State
	t.active_idx = -1
	daemon_client_init(&t.client, sock_path, state_path, log_path)
	defer {
		delete(t.active_id)
		daemon_client_destroy(&t.client)
	}

	if !daemon_client_connect_or_spawn(&t.client) {
		fmt.eprintln("Diri TUI: could not connect to persistent daemon.")
		return 1
	}
	daemon_client_wait_initial_state(&t.client, 1000)
	t.model_idx = model_index_by_id(t.client.state.prefs.default_model)
	tui_sync_active(&t)

	// Non-TTY clean status summary (great for scripts & CI verification!)
	if diri_term_raw_enter() != 0 {
		fmt.printf("Diri TUI connected to persistent daemon (%s)\n", sock_path)
		fmt.printf("Projects: %d | Threads: %d | Default model: %s\n",
			len(t.client.state.groups), len(t.client.state.threads),
			model_spec_by_id(t.client.state.prefs.default_model).label)
		for &th, i in t.client.state.threads {
			if i >= 10 do break
			fmt.printf("  [%d] %s (%s, %d msgs%s)\n",
				i + 1, th.title, model_spec_by_id(th.model_id).short,
				len(th.messages), th.running ? ", running" : "")
		}
		return 0
	}
	defer {
		tui_write_stdout("\x1b[?25h\x1b[?1049l")
		diri_term_raw_exit()
	}

	tui_write_stdout("\x1b[?1049h\x1b[2J")
	tui_render(&t)

	in_buf: [128]u8
	for !t.quit {
		daemon_fd, connected := t.client.fd.?
		fds := [2]i32{0, daemon_fd}
		ready: [2]u8
		nfds: i32 = connected ? 2 : 1
		_ = diri_fd_poll(&fds[0], nfds, 120, &ready[0])

		dirty := false
		if ready[0] != 0 {
			n := diri_fd_read_nonblock(0, raw_data(in_buf[:]), i32(len(in_buf)))
			if n > 0 {
				tui_handle_input_bytes(&t, in_buf[:n])
				dirty = true
			}
		}
		if nfds == 2 && ready[1] != 0 {
			if daemon_client_poll(&t.client) {
				tui_sync_active(&t)
				dirty = true
			}
		}
		if dirty && !t.quit {
			tui_render(&t)
		}
		free_all(context.temp_allocator)
	}
	return 0
}
