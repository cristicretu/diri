package diri

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// ── Native VT100 / xterm-256color / Truecolor / Full-OSC Terminal Emulator ───
// Diri 2.0 full-parity terminal engine matching Diri 1.0's Rust stack
// (`diri-term`, `diri-terminal-state`, `diri-engine` 22-manifest catalog & StatusReducer).

TERM_FLAG_BOLD       :: u16(1 << 0)
TERM_FLAG_DIM        :: u16(1 << 1)
TERM_FLAG_ITALIC     :: u16(1 << 2)
TERM_FLAG_UNDERLINE  :: u16(1 << 3)
TERM_FLAG_INVERSE    :: u16(1 << 4)
TERM_FLAG_STRIKE     :: u16(1 << 5)
TERM_FLAG_FG_CUSTOM  :: u16(1 << 6)
TERM_FLAG_BG_CUSTOM  :: u16(1 << 7)
TERM_FLAG_HIDDEN     :: u16(1 << 8)
TERM_FLAG_WIDE_LEAD  :: u16(1 << 9)
TERM_FLAG_WIDE_CONT  :: u16(1 << 10)
TERM_FLAG_UL_CUSTOM  :: u16(1 << 11)

TERM_SCROLLBACK_MAX    :: 2000
TERM_MAX_HYPERLINKS    :: 256
TERM_SYNC_TIMEOUT_SEC  :: 0.25
MAX_TERM_SESSIONS      :: 256

Term_Cursor_Shape :: enum u8 {
	Block     = 0,
	Underline = 1,
	Bar       = 2,
}

// Term_Cell (8 bytes) and the style table: terminal_style.odin.

Term_Parse_State :: enum {
	Ground,
	Esc,
	Esc_Charset,
	CSI,
	OSC,
	OSC_Esc,
	DCS,
	DCS_Esc,
}

Osc133_State :: enum {
	None,
	Prompt,
	Input,
	Running,
	Done,
}

// First 8 variants preserve exact ordering & compatibility with main.odin / splits.odin;
// remaining 14 cover the complete canonical 22-manifest Diri 1.0 catalog!
Tui_Agent_Kind :: enum {
	Shell,
	Claude,
	Codex,
	Pi,
	Gemini,
	OpenCode,
	Cursor,
	Amp,
	Antigravity,
	Aider,
	Cline,
	Copilot,
	Devin,
	Droid,
	Grok,
	Hermes,
	Kilo,
	Kimi,
	Kiro,
	Maki,
	Qoder,
	Generic,
}

Term_Status :: enum {
	Idle,
	Working,
	Needs_Attention,
	Done,
}

Term_Screen :: struct {
	cols:          int,
	rows:          int,
	cells:         [dynamic]Term_Cell,
	cur_x:         int,
	cur_y:         int,
	wrap_next:     bool,
	scroll_top:    int,
	scroll_bottom: int,
	saved_x:       int,
	saved_y:       int,
	saved_fg:      u32,
	saved_bg:      u32,
	saved_ul_col:  u32,
	saved_flags:   u16,
	saved_ul_sty:  Term_Underline_Style,
	ring:          [dynamic]Term_Cell, // terminal_scroll_ring.odin: when set, `cells` is a view into it
	ring_base:     int,
}

Term_Session :: struct {
	id:                  int,
	pid:                 i32,
	master_fd:           i32,
	exited:              bool,
	exit_code:           i32,

	primary:             Term_Screen,
	alt:                 Term_Screen,
	use_alt:             bool,

	// Synchronized output (?2026) render hold snapshot
	sync_snapshot:       Term_Screen,
	has_sync_snapshot:   bool,
	sync_started_sec:    f64,

	// Circular scrollback ring (primary screen, ~4 MiB cap)
	sb_lines:            [dynamic][dynamic]Term_Cell,
	scroll_offset:       int, // 0 = live bottom, >0 = lines scrolled up into history

	// Uncommitted IME composition (Korean 한, Pinyin ni hao, kana). Drawn at the cursor and never
	// written to the PTY: only the committed text from the following .Text event reaches the shell.
	ime_marked:          [64]u8,
	ime_marked_len:      int,

	// Active SGR pen
	pen_fg:              u32,
	pen_bg:              u32,
	pen_ul_color:        u32,
	pen_flags:           u16,
	pen_ul_style:        Term_Underline_Style,
	active_link_id:      u16,
	hyperlinks:          [dynamic]string,

	// Terminal modes
	cursor_visible:      bool,
	cursor_shape:        Term_Cursor_Shape,
	cursor_blink:        bool,
	app_cursor_keys:     bool, // DECSET ?1
	origin_mode:         bool, // DECSET ?6
	autowrap:            bool, // DECSET ?7 (default true)
	insert_mode:         bool, // SM/RM 4
	focus_events:        bool, // DECSET ?1004
	alt_scroll:          bool, // DECSET ?1007 (default true)
	bracketed_paste:     bool, // DECSET ?2004
	sync_output:         bool, // DECSET ?2026
	dark_mode_hint:      bool,

	// Mouse reporting, precise scroll accumulator & local selection state
	mouse_tracking:       Term_Mouse_Tracking,
	mouse_sgr:            bool,
	mouse_button_held:    bool,
	mouse_held_button:    Term_Mouse_Button,
	mouse_last_col:       int,
	mouse_last_row:       int,
	mouse_drag_outside:   bool,
	scroll_accum_px:      f32,
	sel_autoscroll_accum: f32,
	selection:            Term_Selection,

	// Tab stops & REP memory
	tab_stops:           [256]bool,
	last_printed_rune:   rune,

	// Streaming VT parser state
	parse_state:         Term_Parse_State,
	csi_buf:             [256]u8,
	csi_len:             int,
	osc_buf:             [2048]u8,
	osc_len:             int,
	utf8_buf:            [4]u8,
	utf8_len:            int,
	utf8_need:           int,

	// Parsed OSC telemetry (OSC 0/1/2, 4, 7, 8, 9/9;4, 10/11/12, 52, 99, 133, 777, 1337)
	osc_title_buf:       [256]u8,
	osc_title_len:       int,
	osc_cwd_buf:         [256]u8,
	osc_cwd_len:         int,
	osc_link_buf:        [256]u8,
	osc_link_len:        int,
	osc_notify_buf:      [256]u8,
	osc_notify_len:      int,
	has_unread_notify:   bool,
	osc_progress_state:  int, // 0=clear, 1=normal, 2=error, 3=indeterminate, 4=paused
	osc_progress_pct:    int,
	has_osc_progress:    bool,
	osc_progress_seq:    u32, // bumps on every OSC 9;4: the reducer tells which program sent the last one
	osc133_state:        Osc133_State,
	osc133_exit_code:    int,

	// Live TUI Agent recognition & Diri 1.0 StatusReducer
	launch_agent:        Tui_Agent_Kind,
	launch_cwd_buf:      [256]u8,
	launch_cwd_len:      int,
	agent_kind:          Tui_Agent_Kind,
	fg_proc_buf:         [64]u8,
	fg_proc_len:         int,
	status:              Term_Status,
	was_working:         bool,
	reducer:             Term_Status_Reducer,
	content_seq:         u64,
	last_output_sec:     f64,
	last_fg_poll_sec:    f64,
	last_screen_scan:    f64,
	dirty:               bool,
	osc_big:             [dynamic]u8, // OSC 52 payloads that outgrow osc_buf (terminal_osc52.odin)
	tn:                  Term_Fg_State, // foreground program, row label + icon (terminal_names.odin)
	remote:              bool, // master_fd is a remote host link (remote.odin): no local pid, resize, or shell fallback
	sb_pool:             [dynamic][dynamic]Term_Cell, // evicted scrollback rows kept for reuse (terminal_scroll_ring.odin)
	end:                 Term_End_State, // how the tab ended and what the pane offers (term_end.odin)
	// Daemon-owned terminals (dterm_daemon.odin, dterm_client.odin)
	headless:            bool,   // daemon copy: no platform fd watch, it reads the PTY itself
	headless_resize:     bool,   // resize the screens only (the PTY / connection is resized separately)
	spawn_session_id:    string, // Claude --session-id for the next spawn, so a restore can resume it
	dterm:               bool,   // master_fd is a connection to the daemon's copy of this terminal
	dterm_rx:            [dynamic]u8,
	dterm_feeding:       bool,   // parsing daemon output: the daemon already answered its queries
	dterm_req_cols:      int,
	dterm_req_rows:      int,
	dterm_fg:            [dynamic]u8, // latest foreground report not applied yet (json)
	dterm_hello:         string, // attach line minus size: how to reattach (or recreate) after a drop
	dterm_got_snap:      bool,
	dterm_fails:         int,
	dterm_retry_at:      f64,
	dterm_dark:          i8,     // dark hint last told to the daemon (-1 unknown)
	dterm_parked:        bool,   // hidden: only the visible grid is kept; the daemon has the history
	dterm_hidden:        bool,   // not shown on the previous poll (visibility transition)
	dterm_seen_at:       f64,
	styles:              [dynamic]Term_Style, // terminal_style.odin: what a cell's style id means
	style_ids:           [dynamic]u16, // open-addressing slots over `styles` (terminal_style.odin)
	pen_sid:             u16, // cached id of the pen (term_pen_style)
	blank_sid:           u16, // cached id of erased cells (term_blank_style)
	reply_sink:          ^[dynamic]u8, // answers to queries go here instead of the PTY (d1_holder.odin)
	d1_focus:            i8, // last told the daemon: 1 = this pane has the keyboard, -1 = it doesn't (d1_row.odin)
	open_argv:           []string, // what the first start runs instead of a login shell (open_handler.odin)
	inj:                 Term_Inject_State, // what the agent was started with (term_inject.odin)
	row_working:         bool, // last turn state seen by the sidebar row (term_family_app.odin)
	sb_gen:              u32, // history rows were trimmed or erased: their numbers shifted (phone_term.odin)
}

tui_agent_logo_id :: proc(k: Tui_Agent_Kind) -> Logo_Kind {
	switch k {
	case .Shell, .Generic: return .None
	case .Claude:          return .Claude
	case .Codex:           return .Codex
	case .Pi:              return .Pi
	case .Gemini, .Antigravity: return .Gemini
	case .OpenCode:        return .OpenCode
	case .Cursor:          return .Cursor
	case .Grok:            return .Grok
	case .Amp:             return .Amp
	case .Aider, .Cline, .Copilot, .Devin, .Droid, .Hermes, .Kilo, .Kimi, .Kiro, .Maki, .Qoder:
		return .None
	}
	return .None
}

tui_agent_display_name :: proc(k: Tui_Agent_Kind) -> string {
	switch k {
	case .Shell:       return "Terminal"
	case .Claude:      return "Claude Code"
	case .Codex:       return "Codex"
	case .Pi:          return "Pi"
	case .Gemini:      return "Gemini"
	case .Antigravity: return "Antigravity"
	case .OpenCode:    return "OpenCode"
	case .Cursor:      return "Cursor"
	case .Amp:         return "Amp"
	case .Aider:       return "Aider"
	case .Cline:       return "Cline CLI"
	case .Copilot:     return "Copilot CLI"
	case .Devin:       return "Devin"
	case .Droid:       return "Droid"
	case .Grok:        return "Grok"
	case .Hermes:      return "Hermes"
	case .Kilo:        return "Kilo Code"
	case .Kimi:        return "Kimi"
	case .Kiro:        return "Kiro"
	case .Maki:        return "Maki"
	case .Qoder:       return "Qoder CLI"
	case .Generic:     return "Agent"
	}
	return "Terminal"
}

term_osc_title :: proc(ts: ^Term_Session) -> string {
	if ts.osc_title_len <= 0 do return ""
	return string(ts.osc_title_buf[:ts.osc_title_len])
}

term_osc_cwd :: proc(ts: ^Term_Session) -> string {
	if ts.osc_cwd_len <= 0 do return ""
	return string(ts.osc_cwd_buf[:ts.osc_cwd_len])
}

term_fg_proc :: proc(ts: ^Term_Session) -> string {
	if ts.fg_proc_len <= 0 do return ""
	return string(ts.fg_proc_buf[:ts.fg_proc_len])
}

term_reset_tab_stops :: proc(ts: ^Term_Session) {
	for i in 0 ..< len(ts.tab_stops) {
		ts.tab_stops[i] = (i > 0 && (i % 8) == 0)
	}
}

term_blank_cell :: proc(ts: ^Term_Session) -> Term_Cell {
	return Term_Cell{ch = ' ', style = term_blank_style(ts)}
}

term_screen_init :: proc(sc: ^Term_Screen, cols, rows: int) {
	term_screen_unring(sc)
	c := max(4, cols)
	r := max(2, rows)
	sc.cols = c
	sc.rows = r
	sc.scroll_top = 0
	sc.scroll_bottom = r - 1
	sc.cur_x = 0
	sc.cur_y = 0
	sc.wrap_next = false
	resize(&sc.cells, c * r)
	for i in 0 ..< c * r {
		sc.cells[i] = Term_Cell{ch = ' '}
	}
}

term_screen_copy_from :: proc(dst, src: ^Term_Screen) {
	term_screen_unring(dst)
	dst.cols = src.cols
	dst.rows = src.rows
	dst.cur_x = src.cur_x
	dst.cur_y = src.cur_y
	dst.wrap_next = src.wrap_next
	dst.scroll_top = src.scroll_top
	dst.scroll_bottom = src.scroll_bottom
	resize(&dst.cells, len(src.cells))
	copy(dst.cells[:], src.cells[:])
}

term_screen_destroy :: proc(sc: ^Term_Screen) {
	term_screen_unring(sc)
	delete(sc.cells)
	sc^ = {}
}

// Primary-screen height-preserving resize (pushes top overflow rows into scrollback on shrink,
// pulls scrollback back on grow, preserves cursor row and clears orphaned wide leads at right edge!)
term_screen_resize_with_scrollback :: proc(ts: ^Term_Session, sc: ^Term_Screen, new_cols, new_rows: int, is_primary: bool) {
	nc := max(4, new_cols)
	nr := max(2, new_rows)
	if nc == sc.cols && nr == sc.rows do return
	term_screen_unring(sc)

	row_shift := 0
	if is_primary && ts != nil {
		// Shrinking height: push lines above cursor into scrollback rather than clipping cursor!
		if nr < sc.rows && sc.cur_y >= nr {
			overflow := sc.cur_y - (nr - 1)
			for k in 0 ..< overflow {
				term_push_scrollback_row(ts, sc, k)
			}
			row_shift = overflow
		}
	}

	next := make([dynamic]Term_Cell, nc * nr)
	for i in 0 ..< nc * nr do next[i] = Term_Cell{ch = ' '}

	pull_sb := 0
	if is_primary && ts != nil && nr > sc.rows && len(ts.sb_lines) > 0 {
		pull_sb = min(nr - sc.rows, len(ts.sb_lines))
		start_sb := len(ts.sb_lines) - pull_sb
		for i in 0 ..< pull_sb {
			src_line := ts.sb_lines[start_sb + i]
			copy_c := min(len(src_line), nc)
			for x in 0 ..< copy_c {
				next[i * nc + x] = src_line[x]
			}
			delete(src_line)
		}
		resize(&ts.sb_lines, start_sb)
		ts.scroll_offset = clamp(ts.scroll_offset, 0, len(ts.sb_lines))
	}

	avail_src_rows := max(0, sc.rows - row_shift)
	copy_r := min(avail_src_rows, nr - pull_sb)
	copy_c := min(sc.cols, nc)
	for y in 0 ..< copy_r {
		src_y := y + row_shift
		dst_y := y + pull_sb
		for x in 0 ..< copy_c {
			next[dst_y * nc + x] = sc.cells[src_y * sc.cols + x]
		}
		// Never leave an orphaned wide lead cell at the right edge
		if copy_c > 0 && next[dst_y * nc + copy_c - 1].wide_lead && copy_c == nc {
			next[dst_y * nc + copy_c - 1] = Term_Cell{ch = ' '}
		}
	}

	delete(sc.cells)
	sc.cells = next
	sc.cols = nc
	sc.rows = nr
	sc.scroll_top = 0
	sc.scroll_bottom = nr - 1
	sc.cur_x = clamp(sc.cur_x, 0, nc - 1)
	sc.cur_y = clamp(sc.cur_y - row_shift + pull_sb, 0, nr - 1)
	sc.wrap_next = false
}

term_active_screen :: proc(ts: ^Term_Session) -> ^Term_Screen {
	return ts.use_alt ? &ts.alt : &ts.primary
}

term_session_create :: proc(cols, rows: int, dark_mode: bool = true) -> ^Term_Session {
	ts := new(Term_Session)
	ts.master_fd = -1
	ts.pid = -1
	ts.cursor_visible = true
	ts.cursor_shape = .Block
	ts.cursor_blink = false
	ts.autowrap = true
	ts.alt_scroll = true
	ts.dark_mode_hint = dark_mode
	term_reset_tab_stops(ts)
	term_screen_init(&ts.primary, cols, rows)
	term_screen_init(&ts.alt, cols, rows)
	return ts
}

term_session_destroy :: proc(ts: ^Term_Session) {
	if ts == nil do return
	if ts.dterm do dterm_client_detach(ts) // ends the daemon's terminal unless the app is quitting
	if ts.master_fd >= 0 {
		if !ts.headless do diri_os_unwatch_extra_fd(ts.master_fd)
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
	}
	if ts.pid > 0 && !ts.exited {
		diri_proc_kill_group(ts.pid)
		ts.pid = -1
	}
	term_screen_destroy(&ts.primary)
	term_screen_destroy(&ts.alt)
	term_screen_destroy(&ts.sync_snapshot)
	delete(ts.osc_big)
	for &line in ts.sb_lines {
		delete(line)
	}
	delete(ts.sb_lines)
	for &line in ts.sb_pool do delete(line)
	delete(ts.sb_pool)
	term_styles_destroy(ts)
	for uri in ts.hyperlinks {
		delete(uri)
	}
	delete(ts.hyperlinks)
	delete(ts.dterm_rx)
	delete(ts.dterm_fg)
	delete(ts.dterm_hello)
	delete(ts.spawn_session_id)
	term_clear_open_argv(ts)
	free(ts)
}

term_session_spawn :: proc(ts: ^Term_Session, agent: Tui_Agent_Kind, cwd: string) -> bool {
	term_end_mark_spawn(ts) // term_end.odin
	ts.launch_agent = agent
	ts.agent_kind = agent
	if len(cwd) > 0 {
		cn := min(len(cwd), len(ts.launch_cwd_buf))
		copy(ts.launch_cwd_buf[:cn], cwd[:cn])
		ts.launch_cwd_len = cn
	}

	argv := make([dynamic]cstring, 0, 16, context.temp_allocator)
	used_open_argv := false
	if len(ts.open_argv) > 0 { // open_handler.odin / sandbox.odin: once, direct-exec exact argv
		for a in ts.open_argv do append(&argv, strings.clone_to_cstring(a, context.temp_allocator))
		term_clear_open_argv(ts)
		used_open_argv = true
	} else {
		switch agent {
		case .Shell, .Generic:
			shell_argv(&argv) // paths.odin
		case .Gemini:
			// Preserve historical `agy` launcher mapping for `.Gemini` in main.odin
			append(&argv, cstring("agy"))
		case .Claude, .Codex, .Pi, .OpenCode, .Cursor, .Amp, .Antigravity,
		     .Aider, .Cline, .Copilot, .Devin, .Droid, .Grok, .Hermes,
		     .Kilo, .Kimi, .Kiro, .Maki, .Qoder:
			bin := term_manifest_binary(agent)
			if len(bin) == 0 do return false
			append(&argv, bin)
			if agent == .Claude && len(ts.spawn_session_id) > 0 {
				append(&argv, cstring("--session-id"))
				append(&argv, strings.clone_to_cstring(ts.spawn_session_id, context.temp_allocator))
			}
		}
	}

	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")
	pid, mfd: i32 = -1, -1
	ts.inj.resume_len = 0
	if used_open_argv do ts.inj.plain = true // never append host MCP flags/sockets to direct-exec open/sandbox argv
	full := term_inject_argv(ts, agent, argv[:]) // term_inject.odin: Diri tools, computer use, this terminal's id
	term_pty_keep_screen(ts)
	if diri_pty_spawn(raw_data(full), ccwd, i32(ts.primary.cols), i32(ts.primary.rows), &pid, &mfd) != 0 {
		return false
	}
	ts.pid = pid
	ts.master_fd = mfd
	if !ts.headless do diri_os_watch_extra_fd(mfd)
	return true
}

// Spawn a TUI agent in its own independent PTY using safe direct-exec native CLI resume flags
// (leaving any Diri 1.0 process / holder / ~/.diri files 100% untouched!).
term_session_spawn_with_resume :: proc(ts: ^Term_Session, agent: Tui_Agent_Kind, cwd: string, resume_id: string) -> bool {
	term_end_mark_spawn(ts) // term_end.odin
	ts.launch_agent = agent
	ts.agent_kind = agent
	if len(cwd) > 0 {
		cn := min(len(cwd), len(ts.launch_cwd_buf))
		copy(ts.launch_cwd_buf[:cn], cwd[:cn])
		ts.launch_cwd_len = cn
	}
	argv_buf: [6]cstring
	argc := agent_resume_argv(agent, resume_id, &argv_buf, context.temp_allocator)
	if argc <= 0 do return false

	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")
	pid, mfd: i32 = -1, -1
	ts.inj.resume_len = copy(ts.inj.resume[:], resume_id)
	full := term_inject_argv(ts, agent, argv_buf[:argc]) // term_inject.odin
	term_pty_keep_screen(ts)
	if diri_pty_spawn(raw_data(full), ccwd, i32(ts.primary.cols), i32(ts.primary.rows), &pid, &mfd) != 0 {
		return false
	}
	ts.pid = pid
	ts.master_fd = mfd
	if !ts.headless do diri_os_watch_extra_fd(mfd)
	return true
}

term_session_resize :: proc(ts: ^Term_Session, cols, rows: int) {
	c := max(10, cols)
	r := max(4, rows)
	if c == ts.primary.cols && r == ts.primary.rows do return
	if ts.dterm && !ts.headless_resize {
		dterm_client_request_resize(ts, c, r) // the daemon resizes first; its ack resizes this copy
		return
	}
	term_screen_resize_with_scrollback(ts, &ts.primary, c, r, true)
	term_screen_resize_with_scrollback(ts, &ts.alt, c, r, false)
	if ts.has_sync_snapshot {
		ts.has_sync_snapshot = false
		ts.sync_output = false
	}
	term_clear_selection(ts)
	if ts.master_fd >= 0 && !ts.headless_resize {
		if ts.remote {
			remote_term_resize(ts.master_fd, c, r)
		} else {
			diri_pty_resize(ts.master_fd, i32(c), i32(r))
		}
	}
}

term_write_bytes :: proc(ts: ^Term_Session, data: []u8) {
	if ts != nil && ts.reply_sink != nil {
		append(ts.reply_sink, ..data)
		return
	}
	if ts == nil || ts.master_fd < 0 || len(data) == 0 do return
	if ts.dterm {
		if !ts.dterm_feeding do dterm_client_input(ts, data) // replies to queries come from the daemon's copy
		return
	}
	diri_os_fd_write(ts.master_fd, raw_data(data), i32(len(data))) // platform_macos.m: nonblocking under a streaming reader
	ts.inj.typed = true
	term_fg_note_input(ts)
}

term_write_str :: proc(ts: ^Term_Session, s: string) {
	if len(s) == 0 do return
	term_write_bytes(ts, transmute([]u8)s)
}

// ── Diri 1.0 ANSI 16 / 256 / Truecolor Palette (`diri-term/src/theme.rs`) ────

term_ansi256_rgb :: proc(idx: int, dark: bool) -> u32 {
	i := clamp(idx, 0, 255)
	if i < 16 && g_term_ansi_on do return g_term_ansi[i] // custom theme palette (themes.odin)
	if i < 16 {
		// Exact `DIRIJOR_DARK` and `DIRIJOR_LIGHT` ANSI-16 palettes from Diri 1.0!
		dark_pal := [16]u32{
			0x000000, 0xCD3131, 0x0DBC79, 0xE5E510, 0x2472C8, 0xBC3FBC, 0x11A8CD, 0xE5E5E5,
			0x666666, 0xF14C4C, 0x23D18B, 0xF5F543, 0x3B8EEA, 0xD670D6, 0x29B8DB, 0xFFFFFF,
		}
		light_pal := [16]u32{
			0x2B2A27, 0xB34234, 0x4D7C3F, 0x9B6A18, 0x356C9A, 0x8A4F8D, 0x2F7D79, 0x52504A,
			0x6D6860, 0xD05A47, 0x669955, 0xC18426, 0x4B83B5, 0xA467A6, 0x449793, 0x1A1917,
		}
		return dark ? dark_pal[i] : light_pal[i]
	}
	if i < 232 {
		c := i - 16
		r := c / 36
		g := (c / 6) % 6
		b := c % 6
		lut := [6]u32{0, 95, 135, 175, 215, 255}
		return (lut[r] << 16) | (lut[g] << 8) | lut[b]
	}
	v := u32(8 + (i - 232) * 10)
	return (v << 16) | (v << 8) | v
}

// ── Screen Scrolling, Editing & Wide-Char-Safe Cell Writes ───────────────────

term_push_scrollback_row :: proc(ts: ^Term_Session, sc: ^Term_Screen, row_idx: int) {
	if ts.use_alt || row_idx < 0 || row_idx >= sc.rows || ts.dterm_parked do return
	// Trailing default blanks are not stored: readers already treat a short row as blank past its
	// end (rows keep their old width after a resize), and most lines are far shorter than the
	// screen, so this halves the copy for typical output and shrinks history.
	src := sc.cells[row_idx * sc.cols:][:sc.cols]
	n := term_cells_trimmed_len(src)
	line := term_sb_take_line(ts, n)
	copy(line[:], src[:n])
	if len(ts.sb_lines) >= TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM do term_sb_trim(ts)
	append(&ts.sb_lines, line)
	if ts.scroll_offset > 0 {
		ts.scroll_offset = min(ts.scroll_offset + 1, len(ts.sb_lines))
	}
}

term_scroll_up :: proc(ts: ^Term_Session, sc: ^Term_Screen, n: int) {
	top := clamp(sc.scroll_top, 0, sc.rows - 1)
	bot := clamp(sc.scroll_bottom, top, sc.rows - 1)
	cnt := clamp(n, 1, bot - top + 1)
	blank := term_blank_cell(ts)

	if top == 0 && bot == sc.rows - 1 {
		for k in 0 ..< cnt {
			term_push_scrollback_row(ts, sc, k)
		}
		// Whole screen: move the window over the ring instead of copying every row up.
		if !ts.dterm_parked && term_screen_ring_scroll(sc, cnt, blank) do return // parked: no 8-screen ring
	}
	for y := top; y <= bot - cnt; y += 1 {
		copy(sc.cells[y * sc.cols : (y + 1) * sc.cols], sc.cells[(y + cnt) * sc.cols : (y + cnt + 1) * sc.cols])
	}
	term_cells_fill(sc.cells[(bot - cnt + 1) * sc.cols:(bot + 1) * sc.cols], blank)
}

term_scroll_down :: proc(ts: ^Term_Session, sc: ^Term_Screen, n: int) {
	top := clamp(sc.scroll_top, 0, sc.rows - 1)
	bot := clamp(sc.scroll_bottom, top, sc.rows - 1)
	cnt := clamp(n, 1, bot - top + 1)
	blank := term_blank_cell(ts)

	for y := bot; y >= top + cnt; y -= 1 {
		copy(sc.cells[y * sc.cols : (y + 1) * sc.cols], sc.cells[(y - cnt) * sc.cols : (y - cnt + 1) * sc.cols])
	}
	term_cells_fill(sc.cells[top * sc.cols:(top + cnt) * sc.cols], blank)
}

// Clears any orphaned half of a wide character before overwriting column `x` on row `y`.
term_clear_wide_overlap :: proc(ts: ^Term_Session, sc: ^Term_Screen, y, x: int) {
	if y < 0 || y >= sc.rows || x < 0 || x >= sc.cols do return
	idx := y * sc.cols + x
	c := sc.cells[idx]
	if c.wide_cont && x > 0 {
		sc.cells[idx - 1] = term_blank_cell(ts)
		sc.cells[idx] = term_blank_cell(ts)
	} else if c.wide_lead && x + 1 < sc.cols {
		sc.cells[idx] = term_blank_cell(ts)
		sc.cells[idx + 1] = term_blank_cell(ts)
	}
}

term_advance_line :: proc(ts: ^Term_Session, sc: ^Term_Screen) {
	if sc.cur_y == sc.scroll_bottom {
		term_scroll_up(ts, sc, 1)
	} else if sc.cur_y < sc.rows - 1 {
		sc.cur_y += 1
	}
}

term_put_rune :: proc(ts: ^Term_Session, ch: rune) {
	w := term_rune_width(ch)
	// Zero-width combining marks & variation selectors (U+FE0E/U+FE0F) do not advance columns!
	if w == 0 do return

	ts.last_printed_rune = ch
	sc := term_active_screen(ts)

	if sc.wrap_next {
		if ts.autowrap {
			sc.cur_x = 0
			sc.wrap_next = false
			term_advance_line(ts, sc)
		} else {
			sc.cur_x = sc.cols - 1
			sc.wrap_next = false
		}
	}

	// Wide character at the last column wraps to column 0 of next line
	if w == 2 && sc.cur_x >= sc.cols - 1 {
		if ts.autowrap && sc.cols >= 2 {
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
			sc.cells[sc.cur_y * sc.cols + sc.cur_x] = term_blank_cell(ts)
			sc.cur_x = 0
			term_advance_line(ts, sc)
		} else {
			return
		}
	}

	// Insert Mode (IRM, SM 4): shift row right by `w` cells before writing
	if ts.insert_mode && sc.cur_y >= 0 && sc.cur_y < sc.rows && sc.cur_x >= 0 && sc.cur_x < sc.cols {
		row_base := sc.cur_y * sc.cols
		for x := sc.cols - 1; x >= sc.cur_x + w; x -= 1 {
			sc.cells[row_base + x] = sc.cells[row_base + x - w]
		}
	}

	if sc.cur_y >= 0 && sc.cur_y < sc.rows && sc.cur_x >= 0 && sc.cur_x < sc.cols {
		term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
		if w == 2 && sc.cur_x + 1 < sc.cols {
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x + 1)
		}
		sid := term_pen_style(ts)
		cell := Term_Cell{ch = ch, style = sid}
		cell.link_id = ts.active_link_id
		cell.wide_lead = w == 2
		sc.cells[sc.cur_y * sc.cols + sc.cur_x] = cell
		if w == 2 && sc.cur_x + 1 < sc.cols {
			cont := Term_Cell{ch = 0, style = sid}
			cont.link_id = ts.active_link_id
			cont.wide_cont = true
			sc.cells[sc.cur_y * sc.cols + sc.cur_x + 1] = cont
		}
	}

	if sc.cur_x + w >= sc.cols {
		sc.cur_x = sc.cols - 1
		sc.wrap_next = true
	} else {
		sc.cur_x += w
	}
}

// ── Full SGR (semicolon & colon subparams, ITU T.416, curly/colored UL) & CSI ─

CSI_Param :: struct {
	val:      int,
	subs:     [8]int,
	sub_cnt:  int, // >= 1 when parsed; sub_cnt > 1 means colon subparameters were present
}

term_parse_csi_params :: proc(s: string, out: []CSI_Param) -> int {
	if len(s) == 0 || len(out) == 0 do return 0
	pcount := 0
	cur_p := CSI_Param{}
	cur_num := 0
	has_d := false

	flush_sub :: proc(p: ^CSI_Param, num: int, has_digit: bool) {
		v := has_digit ? num : 0
		if p.sub_cnt == 0 {
			p.val = v
		}
		if p.sub_cnt < len(p.subs) {
			p.subs[p.sub_cnt] = v
			p.sub_cnt += 1
		}
	}

	for bi in 0 ..< len(s) {
		ch := s[bi]
		if ch >= '0' && ch <= '9' {
			cur_num = cur_num * 10 + int(ch - '0')
			has_d = true
		} else if ch == ':' {
			flush_sub(&cur_p, cur_num, has_d)
			cur_num = 0
			has_d = false
		} else if ch == ';' {
			flush_sub(&cur_p, cur_num, has_d)
			if pcount < len(out) {
				out[pcount] = cur_p
				pcount += 1
			}
			cur_p = {}
			cur_num = 0
			has_d = false
		}
	}
	flush_sub(&cur_p, cur_num, has_d)
	if pcount < len(out) {
		out[pcount] = cur_p
		pcount += 1
	}
	return pcount
}

// Parses extended color from either colon form (`38:2::r:g:b`, `38:2:r:g:b`, `38:5:n`)
// or semicolon form (`38;2;r;g;b`, `38;5;n`). Returns (rgb, ok, extra_params_consumed).
term_parse_ext_color :: proc(params: []CSI_Param, idx: int, dark: bool) -> (rgb: u32, ok: bool, consumed: int) {
	p := params[idx]
	// Colon subparameter form (ITU T.416)
	if p.sub_cnt >= 3 {
		mode := p.subs[1]
		if mode == 5 {
			return term_ansi256_rgb(p.subs[2], dark), true, 0
		}
		if mode == 2 {
			if p.sub_cnt >= 6 {
				// 38:2:<colorspace>:r:g:b (including empty colorspace `38:2::r:g:b`!)
				r := u32(clamp(p.subs[3], 0, 255))
				g := u32(clamp(p.subs[4], 0, 255))
				b := u32(clamp(p.subs[5], 0, 255))
				return (r << 16) | (g << 8) | b, true, 0
			}
			if p.sub_cnt == 5 {
				// 38:2:r:g:b
				r := u32(clamp(p.subs[2], 0, 255))
				g := u32(clamp(p.subs[3], 0, 255))
				b := u32(clamp(p.subs[4], 0, 255))
				return (r << 16) | (g << 8) | b, true, 0
			}
		}
		return 0, false, 0
	}
	// Semicolon form
	if idx + 2 < len(params) && params[idx + 1].val == 5 {
		return term_ansi256_rgb(params[idx + 2].val, dark), true, 2
	}
	if idx + 4 < len(params) && params[idx + 1].val == 2 {
		r := u32(clamp(params[idx + 2].val, 0, 255))
		g := u32(clamp(params[idx + 3].val, 0, 255))
		b := u32(clamp(params[idx + 4].val, 0, 255))
		return (r << 16) | (g << 8) | b, true, 4
	}
	return 0, false, 0
}

term_apply_sgr_params :: proc(ts: ^Term_Session, params: []CSI_Param) {
	if len(params) == 0 {
		ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
		ts.pen_flags = 0; ts.pen_ul_style = .None
		return
	}
	i := 0
	for i < len(params) {
		p := params[i]
		switch p.val {
		case 0:
			ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
			ts.pen_flags = 0; ts.pen_ul_style = .None
		case 1:
			ts.pen_flags |= TERM_FLAG_BOLD
		case 2:
			ts.pen_flags |= TERM_FLAG_DIM
		case 3:
			ts.pen_flags |= TERM_FLAG_ITALIC
		case 4:
			if p.sub_cnt >= 2 {
				switch p.subs[1] {
				case 0:
					ts.pen_flags &= ~TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .None
				case 1:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Single
				case 2:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Double
				case 3:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Curly
				case 4:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Dotted
				case 5:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Dashed
				case:
					ts.pen_flags |= TERM_FLAG_UNDERLINE
					ts.pen_ul_style = .Single
				}
			} else {
				ts.pen_flags |= TERM_FLAG_UNDERLINE
				ts.pen_ul_style = .Single
			}
		case 7:
			ts.pen_flags |= TERM_FLAG_INVERSE
		case 8:
			ts.pen_flags |= TERM_FLAG_HIDDEN
		case 9:
			ts.pen_flags |= TERM_FLAG_STRIKE
		case 21:
			ts.pen_flags |= TERM_FLAG_UNDERLINE
			ts.pen_ul_style = .Double
		case 22:
			ts.pen_flags &= ~(TERM_FLAG_BOLD | TERM_FLAG_DIM)
		case 23:
			ts.pen_flags &= ~TERM_FLAG_ITALIC
		case 24:
			ts.pen_flags &= ~TERM_FLAG_UNDERLINE
			ts.pen_ul_style = .None
		case 27:
			ts.pen_flags &= ~TERM_FLAG_INVERSE
		case 28:
			ts.pen_flags &= ~TERM_FLAG_HIDDEN
		case 29:
			ts.pen_flags &= ~TERM_FLAG_STRIKE
		case 30 ..= 37:
			ts.pen_fg = term_ansi256_rgb(p.val - 30, ts.dark_mode_hint)
			ts.pen_flags |= TERM_FLAG_FG_CUSTOM
		case 38:
			if rgb, ok, extra := term_parse_ext_color(params, i, ts.dark_mode_hint); ok {
				ts.pen_fg = rgb
				ts.pen_flags |= TERM_FLAG_FG_CUSTOM
				i += extra
			}
		case 39:
			ts.pen_flags &= ~TERM_FLAG_FG_CUSTOM
		case 40 ..= 47:
			ts.pen_bg = term_ansi256_rgb(p.val - 40, ts.dark_mode_hint)
			ts.pen_flags |= TERM_FLAG_BG_CUSTOM
		case 48:
			if rgb, ok, extra := term_parse_ext_color(params, i, ts.dark_mode_hint); ok {
				ts.pen_bg = rgb
				ts.pen_flags |= TERM_FLAG_BG_CUSTOM
				i += extra
			}
		case 49:
			ts.pen_flags &= ~TERM_FLAG_BG_CUSTOM
		case 58:
			if rgb, ok, extra := term_parse_ext_color(params, i, ts.dark_mode_hint); ok {
				ts.pen_ul_color = rgb
				ts.pen_flags |= TERM_FLAG_UL_CUSTOM
				i += extra
			}
		case 59:
			ts.pen_flags &= ~TERM_FLAG_UL_CUSTOM
		case 90 ..= 97:
			ts.pen_fg = term_ansi256_rgb(8 + (p.val - 90), ts.dark_mode_hint)
			ts.pen_flags |= TERM_FLAG_FG_CUSTOM
		case 100 ..= 107:
			ts.pen_bg = term_ansi256_rgb(8 + (p.val - 100), ts.dark_mode_hint)
			ts.pen_flags |= TERM_FLAG_BG_CUSTOM
		}
		i += 1
	}
}

term_dispatch_csi :: proc(ts: ^Term_Session, final: u8, now_sec: f64) {
	raw := string(ts.csi_buf[:ts.csi_len])
	prefix: u8 = 0
	s := raw
	if len(s) > 0 && (s[0] == '?' || s[0] == '>' || s[0] == '<' || s[0] == '=') {
		prefix = s[0]
		s = s[1:]
	}

	// Separate trailing intermediate bytes (0x20..0x2F, e.g. ' ' for DECSCUSR, '!' for DECSTR)
	inter: u8 = 0
	param_end := len(s)
	for param_end > 0 && s[param_end - 1] >= 0x20 && s[param_end - 1] <= 0x2F {
		inter = s[param_end - 1]
		param_end -= 1
	}
	param_str := s[:param_end]

	params: [24]CSI_Param = --- // only [:pcount] is read; zeroing 1.9 KB per CSI was a visible cost (csi bench)
	pcount := term_parse_csi_params(param_str, params[:])

	p0 := (pcount > 0) ? params[0].val : 0
	p0_1 := (p0 > 0) ? p0 : 1
	p1 := (pcount > 1) ? params[1].val : 0
	sc := term_active_screen(ts)
	blank := term_blank_cell(ts)

	// 1. DEC Private modes (`CSI ? ...`)
	if prefix == '?' {
		if final == 'n' && p0 == 6 {
			// DECXCPR extended cursor position report
			buf: [32]u8
			resp := fmt.bprintf(buf[:], "\x1b[?%d;%dR", sc.cur_y + 1, sc.cur_x + 1)
			term_write_str(ts, resp)
			return
		}
		enable := (final == 'h')
		if final == 'h' || final == 'l' {
			for pi in 0 ..< pcount {
				switch params[pi].val {
				case 1:
					ts.app_cursor_keys = enable
				case 6:
					ts.origin_mode = enable
					sc.cur_x = 0
					sc.cur_y = enable ? sc.scroll_top : 0
					sc.wrap_next = false
				case 7:
					ts.autowrap = enable
				case 25:
					ts.cursor_visible = enable
				case 47, 1047, 1049:
					if enable && !ts.use_alt {
						if params[pi].val == 1049 {
							ts.primary.saved_x = ts.primary.cur_x
							ts.primary.saved_y = ts.primary.cur_y
							ts.primary.saved_fg = ts.pen_fg
							ts.primary.saved_bg = ts.pen_bg
							ts.primary.saved_ul_col = ts.pen_ul_color
							ts.primary.saved_flags = ts.pen_flags
							ts.primary.saved_ul_sty = ts.pen_ul_style
						}
						ts.use_alt = true
						ts.scroll_offset = 0
						term_clear_selection(ts)
						for k in 0 ..< len(ts.alt.cells) do ts.alt.cells[k] = Term_Cell{ch = ' '}
						ts.alt.cur_x = 0; ts.alt.cur_y = 0; ts.alt.wrap_next = false
						ts.alt.scroll_top = 0; ts.alt.scroll_bottom = ts.alt.rows - 1
					} else if !enable && ts.use_alt {
						ts.use_alt = false
						term_clear_selection(ts)
						if params[pi].val == 1049 {
							ts.primary.cur_x = clamp(ts.primary.saved_x, 0, ts.primary.cols - 1)
							ts.primary.cur_y = clamp(ts.primary.saved_y, 0, ts.primary.rows - 1)
							ts.pen_fg = ts.primary.saved_fg
							ts.pen_bg = ts.primary.saved_bg
							ts.pen_ul_color = ts.primary.saved_ul_col
							ts.pen_flags = ts.primary.saved_flags
							ts.pen_ul_style = ts.primary.saved_ul_sty
						}
					}
				case 1000:
					if enable {
						ts.mouse_tracking = .Button_Events
					} else if ts.mouse_tracking == .Button_Events {
						ts.mouse_tracking = .Off
					}
				case 1002:
					if enable {
						ts.mouse_tracking = .Button_Motion
					} else if ts.mouse_tracking == .Button_Motion {
						ts.mouse_tracking = .Off
					}
				case 1003:
					if enable {
						ts.mouse_tracking = .Any_Motion
					} else if ts.mouse_tracking == .Any_Motion {
						ts.mouse_tracking = .Off
					}
				case 1004:
					ts.focus_events = enable
				case 1006:
					ts.mouse_sgr = enable
				case 1007:
					ts.alt_scroll = enable
				case 2004:
					ts.bracketed_paste = enable
				case 2026:
					if enable && !ts.sync_output {
						// Capture last committed screen so rendering never sees mid-frame erases!
						term_screen_copy_from(&ts.sync_snapshot, term_active_screen(ts))
						ts.has_sync_snapshot = true
						ts.sync_output = true
						ts.sync_started_sec = now_sec
					} else if !enable && ts.sync_output {
						ts.sync_output = false
						ts.has_sync_snapshot = false
						ts.dirty = true
					}
				}
			}
		}
		return
	}

	// 2. Secondary DA (`CSI > c`) & XTVERSION (`CSI > 0 q`)
	if prefix == '>' {
		if final == 'c' {
			term_write_str(ts, "\x1b[>1;10;0c")
		} else if final == 'q' && p0 == 0 {
			term_write_str(ts, "\x1bP>|Diri 2.0\x1b\\")
		}
		return
	}

	if prefix != 0 do return

	// 3. Intermediate-byte CSI sequences
	if inter == ' ' && final == 'q' {
		// DECSCUSR: Set Cursor Style
		switch p0 {
		case 0, 1:
			ts.cursor_shape = .Block; ts.cursor_blink = true
		case 2:
			ts.cursor_shape = .Block; ts.cursor_blink = false
		case 3:
			ts.cursor_shape = .Underline; ts.cursor_blink = true
		case 4:
			ts.cursor_shape = .Underline; ts.cursor_blink = false
		case 5:
			ts.cursor_shape = .Bar; ts.cursor_blink = true
		case 6:
			ts.cursor_shape = .Bar; ts.cursor_blink = false
		}
		return
	}
	if inter == '!' && final == 'p' {
		// DECSTR: Soft Terminal Reset
		ts.cursor_visible = true
		ts.cursor_shape = .Block
		ts.app_cursor_keys = false
		ts.origin_mode = false
		ts.autowrap = true
		ts.insert_mode = false
		ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
		ts.pen_flags = 0; ts.pen_ul_style = .None
		sc.scroll_top = 0; sc.scroll_bottom = sc.rows - 1
		return
	}
	if inter != 0 do return

	// 4. Standard CSI dispatch
	switch final {
	case 'm':
		term_apply_sgr_params(ts, params[:pcount])
	case 'h', 'l': // SM / RM
		enable := (final == 'h')
		for pi in 0 ..< pcount {
			if params[pi].val == 4 {
				ts.insert_mode = enable
			}
		}
	case 'A': // CUU
		top_lim := (sc.cur_y >= sc.scroll_top) ? sc.scroll_top : 0
		sc.cur_y = max(top_lim, sc.cur_y - p0_1)
		sc.wrap_next = false
	case 'B', 'e': // CUD / VPR
		bot_lim := (sc.cur_y <= sc.scroll_bottom) ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = min(bot_lim, sc.cur_y + p0_1)
		sc.wrap_next = false
	case 'C', 'a': // CUF / HPR
		sc.cur_x = min(sc.cols - 1, sc.cur_x + p0_1)
		sc.wrap_next = false
	case 'D': // CUB
		sc.cur_x = max(0, sc.cur_x - p0_1)
		sc.wrap_next = false
	case 'E': // CNL
		sc.cur_x = 0
		sc.cur_y = min(sc.rows - 1, sc.cur_y + p0_1)
		sc.wrap_next = false
	case 'F': // CPL
		sc.cur_x = 0
		sc.cur_y = max(0, sc.cur_y - p0_1)
		sc.wrap_next = false
	case 'G', '`': // CHA / HPA
		sc.cur_x = clamp(p0_1 - 1, 0, sc.cols - 1)
		sc.wrap_next = false
	case 'd': // VPA
		base_y := ts.origin_mode ? sc.scroll_top : 0
		max_y  := ts.origin_mode ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = clamp(base_y + p0_1 - 1, base_y, max_y)
		sc.wrap_next = false
	case 'H', 'f': // CUP / HVP
		row := (p0 > 0) ? p0 : 1
		col := (p1 > 0) ? p1 : 1
		base_y := ts.origin_mode ? sc.scroll_top : 0
		max_y  := ts.origin_mode ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = clamp(base_y + row - 1, base_y, max_y)
		sc.cur_x = clamp(col - 1, 0, sc.cols - 1)
		sc.wrap_next = false
	case 'I': // CHT (Cursor Forward Tabulation)
		sc.wrap_next = false
		for _ in 0 ..< p0_1 {
			x := sc.cur_x + 1
			for x < sc.cols - 1 && (x >= len(ts.tab_stops) || !ts.tab_stops[x]) {
				x += 1
			}
			sc.cur_x = min(x, sc.cols - 1)
		}
	case 'Z': // CBT (Cursor Backward Tabulation)
		sc.wrap_next = false
		for _ in 0 ..< p0_1 {
			x := sc.cur_x - 1
			for x > 0 && (x >= len(ts.tab_stops) || !ts.tab_stops[x]) {
				x -= 1
			}
			sc.cur_x = max(0, x)
		}
	case 'g': // TBC (Tab Clear)
		if p0 == 0 && sc.cur_x >= 0 && sc.cur_x < len(ts.tab_stops) {
			ts.tab_stops[sc.cur_x] = false
		} else if p0 == 3 {
			for ti in 0 ..< len(ts.tab_stops) do ts.tab_stops[ti] = false
		}
	case 'b': // REP (Repeat Preceding Graphic Character)
		if ts.last_printed_rune >= 0x20 {
			cnt := clamp(p0_1, 1, sc.cols * sc.rows)
			for _ in 0 ..< cnt {
				term_put_rune(ts, ts.last_printed_rune)
			}
		}
	case 'J': // ED
		switch p0 {
		case 0:
			for x := sc.cur_x; x < sc.cols; x += 1 do sc.cells[sc.cur_y * sc.cols + x] = blank
			for y := sc.cur_y + 1; y < sc.rows; y += 1 {
				for x in 0 ..< sc.cols do sc.cells[y * sc.cols + x] = blank
			}
		case 1:
			for y in 0 ..< sc.cur_y {
				for x in 0 ..< sc.cols do sc.cells[y * sc.cols + x] = blank
			}
			for x in 0 ..= min(sc.cur_x, sc.cols - 1) do sc.cells[sc.cur_y * sc.cols + x] = blank
		case 2, 3:
			for k in 0 ..< len(sc.cells) do sc.cells[k] = blank
			if p0 == 3 {
				for &line in ts.sb_lines do delete(line)
				clear(&ts.sb_lines)
				ts.scroll_offset = 0
				ts.sb_gen += 1
			}
		}
	case 'K': // EL
		switch p0 {
		case 0:
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
			for x := sc.cur_x; x < sc.cols; x += 1 do sc.cells[sc.cur_y * sc.cols + x] = blank
		case 1:
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
			for x in 0 ..= min(sc.cur_x, sc.cols - 1) do sc.cells[sc.cur_y * sc.cols + x] = blank
		case 2:
			for x in 0 ..< sc.cols do sc.cells[sc.cur_y * sc.cols + x] = blank
		}
	case 'L': // IL
		if sc.cur_y >= sc.scroll_top && sc.cur_y <= sc.scroll_bottom {
			old_top := sc.scroll_top
			sc.scroll_top = sc.cur_y
			term_scroll_down(ts, sc, p0_1)
			sc.scroll_top = old_top
		}
	case 'M': // DL
		if sc.cur_y >= sc.scroll_top && sc.cur_y <= sc.scroll_bottom {
			old_top := sc.scroll_top
			sc.scroll_top = sc.cur_y
			term_scroll_up(ts, sc, p0_1)
			sc.scroll_top = old_top
		}
	case 'P': // DCH
		cnt := clamp(p0_1, 1, sc.cols - sc.cur_x)
		row_base := sc.cur_y * sc.cols
		term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
		for x := sc.cur_x; x < sc.cols - cnt; x += 1 {
			sc.cells[row_base + x] = sc.cells[row_base + x + cnt]
		}
		for x := sc.cols - cnt; x < sc.cols; x += 1 {
			sc.cells[row_base + x] = blank
		}
	case '@': // ICH
		cnt := clamp(p0_1, 1, sc.cols - sc.cur_x)
		row_base := sc.cur_y * sc.cols
		term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
		for x := sc.cols - 1; x >= sc.cur_x + cnt; x -= 1 {
			sc.cells[row_base + x] = sc.cells[row_base + x - cnt]
		}
		for x := sc.cur_x; x < min(sc.cols, sc.cur_x + cnt); x += 1 {
			sc.cells[row_base + x] = blank
		}
	case 'X': // ECH
		cnt := clamp(p0_1, 1, sc.cols - sc.cur_x)
		row_base := sc.cur_y * sc.cols
		term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
		for x := sc.cur_x; x < min(sc.cols, sc.cur_x + cnt); x += 1 {
			sc.cells[row_base + x] = blank
		}
	case 'S': // SU
		term_scroll_up(ts, sc, p0_1)
	case 'T': // SD
		term_scroll_down(ts, sc, p0_1)
	case 'r': // DECSTBM
		top := (p0 > 0) ? (p0 - 1) : 0
		bot := (p1 > 0) ? (p1 - 1) : (sc.rows - 1)
		top = clamp(top, 0, sc.rows - 1)
		bot = clamp(bot, top, sc.rows - 1)
		sc.scroll_top = top
		sc.scroll_bottom = bot
		sc.cur_x = 0
		sc.cur_y = ts.origin_mode ? top : 0
		sc.wrap_next = false
	case 's': // SCOSC
		sc.saved_x = sc.cur_x; sc.saved_y = sc.cur_y
		sc.saved_fg = ts.pen_fg; sc.saved_bg = ts.pen_bg; sc.saved_ul_col = ts.pen_ul_color
		sc.saved_flags = ts.pen_flags; sc.saved_ul_sty = ts.pen_ul_style
	case 'u': // SCORC
		sc.cur_x = clamp(sc.saved_x, 0, sc.cols - 1)
		sc.cur_y = clamp(sc.saved_y, 0, sc.rows - 1)
		ts.pen_fg = sc.saved_fg; ts.pen_bg = sc.saved_bg; ts.pen_ul_color = sc.saved_ul_col
		ts.pen_flags = sc.saved_flags; ts.pen_ul_style = sc.saved_ul_sty
		sc.wrap_next = false
	case 'n': // DSR
		if p0 == 5 {
			term_write_str(ts, "\x1b[0n")
		} else if p0 == 6 {
			buf: [32]u8
			resp := fmt.bprintf(buf[:], "\x1b[%d;%dR", sc.cur_y + 1, sc.cur_x + 1)
			typed := ts.inj.typed // an answer, not typing: a Windows console asks this as it starts (term_pty_keep_screen)
			term_write_str(ts, resp)
			ts.inj.typed = typed
		}
	case 'c': // DA1
		term_write_str(ts, "\x1b[?62;22c")
	}
}

// ── Full OSC Sequence Handler (0/1/2, 4, 7, 8, 9/9;4, 10/11/12, 52, 99, 133, 777, 1337) ──

term_copy_buf :: proc(dst: []u8, dst_len: ^int, src: string) {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	dst_len^ = n
}

term_hex_nibble :: proc(b: u8) -> (u8, bool) {
	if b >= '0' && b <= '9' do return b - '0', true
	if b >= 'a' && b <= 'f' do return b - 'a' + 10, true
	if b >= 'A' && b <= 'F' do return b - 'A' + 10, true
	return 0, false
}

term_percent_decode :: proc(s: string, out_buf: []u8) -> string {
	n := 0
	i := 0
	for i < len(s) && n < len(out_buf) {
		if s[i] == '%' && i + 2 < len(s) {
			hi, ok1 := term_hex_nibble(s[i + 1])
			lo, ok2 := term_hex_nibble(s[i + 2])
			if ok1 && ok2 {
				out_buf[n] = (hi << 4) | lo
				n += 1
				i += 3
				continue
			}
		}
		out_buf[n] = s[i]
		n += 1
		i += 1
	}
	return string(out_buf[:n])
}

term_intern_hyperlink :: proc(ts: ^Term_Session, uri: string) -> u16 {
	if len(uri) == 0 do return 0
	for existing, idx in ts.hyperlinks {
		if existing == uri do return u16(idx + 1)
	}
	if len(ts.hyperlinks) >= TERM_MAX_HYPERLINKS {
		// Reuse last slot rather than growing unboundedly
		delete(ts.hyperlinks[TERM_MAX_HYPERLINKS - 1])
		ts.hyperlinks[TERM_MAX_HYPERLINKS - 1] = strings.clone(uri)
		return u16(TERM_MAX_HYPERLINKS)
	}
	append(&ts.hyperlinks, strings.clone(uri))
	return u16(len(ts.hyperlinks))
}

term_dispatch_osc :: proc(ts: ^Term_Session) {
	payload := term_osc_payload(ts)
	semi := strings.index_byte(payload, ';')
	if semi < 0 do return
	code_str := payload[:semi]
	body := payload[semi + 1:]

	code, ok := strconv.parse_int(code_str)
	if !ok do return

	switch code {
	case 0, 1, 2:
		// Window / Icon title
		trimmed := strings.trim_space(body)
		if trimmed != term_osc_title(ts) {
			term_copy_buf(ts.osc_title_buf[:], &ts.osc_title_len, trimmed)
			ts.content_seq += 1
			ts.tn.title_set_sec = max(ts.last_output_sec, 0.001)
		}

	case 4:
		// OSC 4 ; <idx> ; ? -> reply with 16-bit RGB palette color
		if s2 := strings.index_byte(body, ';'); s2 >= 0 {
			if idx, ok_i := strconv.parse_int(body[:s2]); ok_i && idx >= 0 && idx <= 255 {
				if strings.trim_space(body[s2 + 1:]) == "?" {
					rgb := term_ansi256_rgb(idx, ts.dark_mode_hint)
					r := (rgb >> 16) & 0xFF
					g := (rgb >> 8) & 0xFF
					b := rgb & 0xFF
					buf: [64]u8
					resp := fmt.bprintf(buf[:], "\x1b]4;%d;rgb:%02x%02x/%02x%02x/%02x%02x\x1b\\", idx, r, r, g, g, b, b)
					term_write_str(ts, resp)
				}
			}
		}

	case 7:
		// Current Working Directory: file://host/path (with %XX percent-decoding!)
		p := body
		if strings.has_prefix(p, "file://") {
			p = p[7:]
			if sl := strings.index_byte(p, '/'); sl >= 0 {
				p = p[sl:]
			}
		}
		dec_buf: [256]u8
		decoded := term_percent_decode(p, dec_buf[:])
		term_copy_buf(ts.osc_cwd_buf[:], &ts.osc_cwd_len, decoded)

	case 8:
		// OSC 8 ; params ; uri -> per-cell hyperlink tracking!
		if s2 := strings.index_byte(body, ';'); s2 >= 0 {
			uri := strings.trim_space(body[s2 + 1:])
			term_copy_buf(ts.osc_link_buf[:], &ts.osc_link_len, uri)
			ts.active_link_id = term_intern_hyperlink(ts, uri)
		}

	case 9:
		// OSC 9;4;<state>[;<progress>] = ConEmu / Ghostty / Claude / Codex progress bar
		if strings.has_prefix(body, "4;") {
			rest := body[2:]
			st_str := rest
			pct := 0
			if s2 := strings.index_byte(rest, ';'); s2 >= 0 {
				st_str = rest[:s2]
				if pv, pok := strconv.parse_int(rest[s2 + 1:]); pok {
					pct = clamp(pv, 0, 100)
				}
			}
			if sv, sok := strconv.parse_int(st_str); sok {
				ts.osc_progress_state = sv
				ts.osc_progress_pct = pct
				ts.has_osc_progress = true
				ts.osc_progress_seq += 1
				ts.content_seq += 1
				if sv == 1 || sv == 3 {
					ts.was_working = true
				}
			}
		} else if len(body) > 0 {
			// OSC 9;<msg> = iTerm2 notification
			term_copy_buf(ts.osc_notify_buf[:], &ts.osc_notify_len, body)
			ts.has_unread_notify = true
		}

	case 10:
		// Foreground color query (Diri 1.0 dark/light theme colors)
		if body == "?" {
			term_write_str(ts, ts.dark_mode_hint ? "\x1b]10;rgb:e5e5/e5e5/e5e5\x1b\\" : "\x1b]10;rgb:2525/2222/1d1d\x1b\\")
		}

	case 11:
		// Background color query
		if body == "?" {
			term_write_str(ts, ts.dark_mode_hint ? "\x1b]11;rgb:1212/1313/1818\x1b\\" : "\x1b]11;rgb:f7f7/f5f5/f0f0\x1b\\")
		}

	case 12:
		// Cursor color query
		if body == "?" {
			term_write_str(ts, ts.dark_mode_hint ? "\x1b]12;rgb:e5e5/e5e5/e5e5\x1b\\" : "\x1b]12;rgb:2525/2222/1d1d\x1b\\")
		}

	case 52:
		// OSC 52 ; <selection> ; <base64> -> native macOS clipboard write
		if s2 := strings.index_byte(body, ';'); s2 >= 0 {
			b64 := strings.trim_space(body[s2 + 1:])
			if len(b64) > 0 && b64 != "?" {
				decoded, derr := base64.decode(b64, allocator = context.temp_allocator)
				if derr == nil && len(decoded) > 0 && !ts.headless { // the app's copy sets it
					diri_os_clipboard_set(raw_data(decoded), i32(len(decoded)))
				}
			}
		}

	case 99:
		// Kitty desktop notification (OSC 99;<meta>;<payload>) — matches `notifications.rs`!
		if s2 := strings.index_byte(body, ';'); s2 >= 0 {
			meta := body[:s2]
			msg := body[s2 + 1:]
			// Filter out queries (p=?) and non-plain encodings (e!=0) and non-final chunks (d=0)
			skip := false
			for part in strings.split_iterator(&meta, ":") {
				if strings.has_prefix(part, "e=") && part != "e=0" do skip = true
				if strings.has_prefix(part, "p=") && part != "p=title" && part != "p=body" do skip = true
				if part == "d=0" do skip = true
			}
			if !skip && len(msg) > 0 {
				term_copy_buf(ts.osc_notify_buf[:], &ts.osc_notify_len, msg)
				ts.has_unread_notify = true
			}
		}

	case 133:
		// FinalTerm / VS Code / Ghostty Shell Integration (A/B/C/D)
		if len(body) > 0 {
			switch body[0] {
			case 'A':
				ts.osc133_state = .Prompt
				ts.content_seq += 1
			case 'B':
				ts.osc133_state = .Input
			case 'C':
				ts.osc133_state = .Running
				ts.was_working = true
				ts.content_seq += 1
			case 'D':
				ts.osc133_state = .Done
				ts.osc133_exit_code = 0
				ts.content_seq += 1
				if len(body) >= 3 && body[1] == ';' {
					if ec, ok_ec := strconv.parse_int(body[2:]); ok_ec {
						ts.osc133_exit_code = ec
					}
				}
			}
		}

	case 777:
		// rxvt / VTE notification (OSC 777;notify;<title>;<body>)
		if strings.has_prefix(body, "notify;") {
			term_copy_buf(ts.osc_notify_buf[:], &ts.osc_notify_len, body[7:])
			ts.has_unread_notify = true
		}

	case 1337:
		// iTerm2 proprietary hints (CurrentDir=, CursorShape=)
		if strings.has_prefix(body, "CurrentDir=") {
			dir := strings.trim_space(body[len("CurrentDir="):])
			if len(dir) > 0 {
				term_copy_buf(ts.osc_cwd_buf[:], &ts.osc_cwd_len, dir)
			}
		} else if strings.has_prefix(body, "CursorShape=") {
			if sh, ok_sh := strconv.parse_int(body[len("CursorShape="):]); ok_sh {
				switch sh {
				case 0: ts.cursor_shape = .Block
				case 1: ts.cursor_shape = .Bar
				case 2: ts.cursor_shape = .Underline
				}
			}
		}
	}
}

// Feed raw PTY byte stream into the VT100/OSC state machine (handles split UTF-8 & split escapes!)
term_feed :: proc(ts: ^Term_Session, data: []u8, now_sec: f64 = 0) {
	if ts == nil || len(data) == 0 do return
	ts.dirty = true
	ts.content_seq += 1
	if now_sec > 0 do ts.last_output_sec = now_sec

	i := 0
	for i < len(data) {
		b := data[i]
		i += 1
		// Fast-path common CSI sequences (`ESC [ digits/semicolons final`) directly from the input slice.
		if b == 0x1B && ts.parse_state == .Ground && ts.utf8_need == 0 && i < len(data) && data[i] == '[' {
			if consumed := term_try_fast_csi(ts, data[i:]); consumed > 0 {
				i += consumed
				continue
			}
		}
		// Printable ASCII + CRLF runs bypass the per-byte state machine (terminal_ascii_run.odin).
		if b >= 0x20 && b < 0x7F && ts.parse_state == .Ground && ts.utf8_need == 0 {
			if consumed := term_put_ascii_lines(ts, data[i - 1:]); consumed > 0 {
				i += consumed - 1
				continue
			}
		}
		// OSC and DCS/APC bodies (inline images, long titles): skip or copy up to the terminator
		// in one step instead of a state-machine turn per byte.
		if (ts.parse_state == .OSC || ts.parse_state == .DCS) && b != 0x07 && b != 0x1B && b != 0x18 && b != 0x1A {
			n := 1 + term_string_body_len(data[i:])
			if ts.parse_state == .OSC do term_osc_push_bytes(ts, data[i - 1:i - 1 + n])
			i += n - 1
			continue
		}
		// CSI parameter bytes up to the final byte, copied in one step (same rule as .CSI below).
		if ts.parse_state == .CSI && !(b >= 0x40 && b <= 0x7E) && b != 0x1B && b != 0x18 && b != 0x1A {
			j := i
			for j < len(data) {
				c := data[j]
				if (c >= 0x40 && c <= 0x7E) || c == 0x1B || c == 0x18 || c == 0x1A do break
				j += 1
			}
			span := data[i - 1:j]
			k := min(len(span), len(ts.csi_buf) - 1 - ts.csi_len)
			if k > 0 {
				copy(ts.csi_buf[ts.csi_len:], span[:k])
				ts.csi_len += k
			}
			i = j
			continue
		}
		if b >= 0xC2 && ts.parse_state == .Ground && ts.utf8_need == 0 {
			if n := term_put_text_run(ts, data[i - 1:]); n > 0 {
				i += n - 1
				continue
			}
		}
		switch ts.parse_state {
		case .Ground:
			if ts.utf8_need > 0 {
				if (b & 0xC0) == 0x80 {
					ts.utf8_buf[ts.utf8_len] = b
					ts.utf8_len += 1
					ts.utf8_need -= 1
					if ts.utf8_need == 0 {
						r, _ := utf8.decode_rune(ts.utf8_buf[:ts.utf8_len])
						if r != utf8.RUNE_ERROR do term_put_rune(ts, r)
						ts.utf8_len = 0
					}
					continue
				} else {
					ts.utf8_len = 0
					ts.utf8_need = 0
				}
			}

			switch b {
			case 0x1B: // ESC
				ts.parse_state = .Esc
			case '\r':
				sc := term_active_screen(ts)
				sc.cur_x = 0
				sc.wrap_next = false
			case '\n', 0x0B, 0x0C:
				sc := term_active_screen(ts)
				sc.wrap_next = false
				term_advance_line(ts, sc)
			case '\b':
				sc := term_active_screen(ts)
				sc.wrap_next = false
				if sc.cur_x > 0 do sc.cur_x -= 1
			case '\t':
				sc := term_active_screen(ts)
				sc.wrap_next = false
				x := sc.cur_x + 1
				for x < sc.cols - 1 && (x >= len(ts.tab_stops) || !ts.tab_stops[x]) {
					x += 1
				}
				sc.cur_x = min(x, sc.cols - 1)
			case 0x07: // BEL (quiet)
			case 0x00 ..= 0x06, 0x0E ..= 0x1A, 0x1C ..= 0x1F, 0x7F:
				// Ignore other C0 controls
			case:
				if b < 0x80 {
					term_put_rune(ts, rune(b))
				} else if (b & 0xE0) == 0xC0 {
					ts.utf8_buf[0] = b; ts.utf8_len = 1; ts.utf8_need = 1
				} else if (b & 0xF0) == 0xE0 {
					ts.utf8_buf[0] = b; ts.utf8_len = 1; ts.utf8_need = 2
				} else if (b & 0xF8) == 0xF0 {
					ts.utf8_buf[0] = b; ts.utf8_len = 1; ts.utf8_need = 3
				}
			}

		case .Esc:
			switch b {
			case '[':
				ts.csi_len = 0
				ts.parse_state = .CSI
			case ']':
				term_osc_reset(ts)
				ts.parse_state = .OSC
			case 'P', '^', '_':
				ts.parse_state = .DCS
			case '(', ')', '*', '+', '#':
				ts.parse_state = .Esc_Charset
			case 'H': // HTS (Horizontal Tab Set)
				sc := term_active_screen(ts)
				if sc.cur_x >= 0 && sc.cur_x < len(ts.tab_stops) {
					ts.tab_stops[sc.cur_x] = true
				}
				ts.parse_state = .Ground
			case '7': // DECSC
				sc := term_active_screen(ts)
				sc.saved_x = sc.cur_x; sc.saved_y = sc.cur_y
				sc.saved_fg = ts.pen_fg; sc.saved_bg = ts.pen_bg; sc.saved_ul_col = ts.pen_ul_color
				sc.saved_flags = ts.pen_flags; sc.saved_ul_sty = ts.pen_ul_style
				ts.parse_state = .Ground
			case '8': // DECRC
				sc := term_active_screen(ts)
				sc.cur_x = clamp(sc.saved_x, 0, sc.cols - 1)
				sc.cur_y = clamp(sc.saved_y, 0, sc.rows - 1)
				sc.wrap_next = false
				ts.pen_fg = sc.saved_fg; ts.pen_bg = sc.saved_bg; ts.pen_ul_color = sc.saved_ul_col
				ts.pen_flags = sc.saved_flags; ts.pen_ul_style = sc.saved_ul_sty
				ts.parse_state = .Ground
			case 'M': // RI (Reverse Index)
				sc := term_active_screen(ts)
				sc.wrap_next = false
				if sc.cur_y == sc.scroll_top {
					term_scroll_down(ts, sc, 1)
				} else if sc.cur_y > 0 {
					sc.cur_y -= 1
				}
				ts.parse_state = .Ground
			case 'D': // IND
				sc := term_active_screen(ts)
				sc.wrap_next = false
				term_advance_line(ts, sc)
				ts.parse_state = .Ground
			case 'E': // NEL
				sc := term_active_screen(ts)
				sc.cur_x = 0
				sc.wrap_next = false
				term_advance_line(ts, sc)
				ts.parse_state = .Ground
			case 'c': // RIS (full reset)
				ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
				ts.pen_flags = 0; ts.pen_ul_style = .None
				ts.active_link_id = 0
				ts.use_alt = false
				ts.cursor_visible = true
				ts.cursor_shape = .Block
				ts.cursor_blink = false
				ts.app_cursor_keys = false
				ts.origin_mode = false
				ts.autowrap = true
				ts.insert_mode = false
				ts.mouse_tracking = .Off
				ts.mouse_sgr = false
				ts.bracketed_paste = false
				ts.sync_output = false
				ts.has_sync_snapshot = false
				term_reset_tab_stops(ts)
				sc := &ts.primary
				for k in 0 ..< len(sc.cells) do sc.cells[k] = Term_Cell{ch = ' '}
				sc.cur_x = 0; sc.cur_y = 0; sc.wrap_next = false
				sc.scroll_top = 0; sc.scroll_bottom = sc.rows - 1
				ts.parse_state = .Ground
			case:
				ts.parse_state = .Ground
			}

		case .Esc_Charset:
			ts.parse_state = .Ground

		case .CSI:
			if b >= 0x40 && b <= 0x7E {
				term_dispatch_csi(ts, b, now_sec)
				ts.parse_state = .Ground
			} else if b == 0x1B {
				ts.parse_state = .Esc
			} else if b == 0x18 || b == 0x1A { // CAN / SUB aborts CSI
				ts.parse_state = .Ground
			} else if ts.csi_len < len(ts.csi_buf) - 1 {
				ts.csi_buf[ts.csi_len] = b
				ts.csi_len += 1
			}

		case .OSC:
			if b == 0x07 { // BEL terminates OSC
				term_dispatch_osc(ts)
				ts.parse_state = .Ground
			} else if b == 0x1B {
				ts.parse_state = .OSC_Esc
			} else if b == 0x18 || b == 0x1A {
				ts.parse_state = .Ground
			} else {
				term_osc_push_byte(ts, b)
			}

		case .OSC_Esc:
			if b == '\\' { // ST terminates OSC
				term_dispatch_osc(ts)
				ts.parse_state = .Ground
			} else if b == 0x1B {
				ts.parse_state = .Esc
			} else {
				ts.parse_state = .Ground
			}

		case .DCS:
			if b == 0x1B {
				ts.parse_state = .DCS_Esc
			} else if b == 0x07 || b == 0x18 || b == 0x1A {
				ts.parse_state = .Ground
			}

		case .DCS_Esc:
			if b == '\\' {
				ts.parse_state = .Ground
			} else {
				ts.parse_state = .DCS
			}
		}
	}
}

// Releases a stalled synchronized update (?2026) once its 250ms safety deadline expires.
term_flush_expired_sync :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	if ts == nil || !ts.sync_output do return false
	if now_sec > 0 && (now_sec - ts.sync_started_sec) >= TERM_SYNC_TIMEOUT_SEC {
		ts.sync_output = false
		ts.has_sync_snapshot = false
		ts.dirty = true
		return true
	}
	return false
}

// Returns the screen safe to render (holds previous committed snapshot during ?2026 sync update!)
term_render_screen :: proc(ts: ^Term_Session) -> ^Term_Screen {
	if ts.sync_output && ts.has_sync_snapshot && len(ts.sync_snapshot.cells) > 0 {
		return &ts.sync_snapshot
	}
	return term_active_screen(ts)
}

// Clears what the previous program left in the modes and telemetry, keeping its output on screen,
// so a new process (login shell, restarted remote session) starts below it.
term_reset_for_new_process :: proc(ts: ^Term_Session) {
	// Reset TUI terminal modes cleanly while keeping primary screen output intact above prompt
	ts.use_alt = false
	ts.sync_output = false
	ts.has_sync_snapshot = false
	ts.mouse_tracking = .Off
	ts.mouse_sgr = false
	ts.mouse_button_held = false
	ts.mouse_drag_outside = false
	ts.sel_autoscroll_accum = 0
	ts.bracketed_paste = false
	ts.app_cursor_keys = false
	ts.origin_mode = false
	ts.insert_mode = false
	ts.cursor_visible = true
	ts.cursor_shape = .Block
	ts.cursor_blink = false
	ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
	ts.pen_flags = 0; ts.pen_ul_style = .None
	ts.active_link_id = 0
	ts.parse_state = .Ground
	ts.utf8_len = 0; ts.utf8_need = 0

	// Put the fresh shell prompt cleanly on the next line if the TUI left text on the current line
	if ts.primary.cur_x > 0 {
		term_feed(ts, transmute([]u8)string("\r\n"), 0)
	}

	// Clear stale TUI agent telemetry & status so sidebar returns cleanly to Terminal
	term_fg_note_exit(ts)
	ts.tn = Term_Fg_State{failed = ts.tn.failed}
	ts.exited = false
	ts.exit_code = 0
	ts.osc_title_len = 0
	ts.osc_progress_state = 0
	ts.has_osc_progress = false
	ts.osc133_state = .None
	ts.has_unread_notify = false
	ts.was_working = false
	ts.reducer = {}
	ts.fg_proc_len = 0
	ts.last_fg_poll_sec = 0
	ts.status = .Idle
	ts.dirty = true
	ts.end = {}
}

// Seamlessly transition an exited TUI agent pane back into a live interactive login shell
// in the same working directory while preserving the agent's final output above the prompt!
// `note`, when given, is a dim line between what ran before and the shell's prompt.
term_fallback_to_shell :: proc(ts: ^Term_Session, note := "") -> bool {
	if ts == nil do return false
	if ts.master_fd >= 0 {
		if !ts.headless do diri_os_unwatch_extra_fd(ts.master_fd)
		diri_fd_close(ts.master_fd)
		ts.master_fd = -1
	}
	if ts.pid > 0 {
		code: i32
		_ = diri_proc_wait_nonblock(ts.pid, &code)
		ts.pid = -1
	}

	term_reset_for_new_process(ts)
	if len(note) > 0 do term_feed(ts, transmute([]u8)fmt.tprintf("\x1b[2m%s\x1b[0m\r\n", note))

	cwd := term_osc_cwd(ts)
	if len(cwd) == 0 && ts.launch_cwd_len > 0 {
		cwd = string(ts.launch_cwd_buf[:ts.launch_cwd_len])
	}
	return term_session_spawn(ts, .Shell, cwd)
}

when ODIN_OS == .Windows {
	foreign import pty_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign pty_lib {
		diri_pty_keep_screen_once :: proc() --- // daemon_win32.c
	}
}

// The next spawn on this thread keeps what is on screen when there is already output to preserve
// (an agent's last output, a note saying why a shell took its place, restored scrollback). A fresh
// empty pane skips PSEUDOCONSOLE_INHERIT_CURSOR so ConPTY doesn't wait on an initial ESC[6n] reply.
term_pty_keep_screen :: proc(ts: ^Term_Session) {
	when ODIN_OS == .Windows {
		if ts != nil && (ts.primary.cur_y > 0 || ts.primary.cur_x > 0 || len(ts.sb_lines) > 0) {
			diri_pty_keep_screen_once()
		}
	}
}

// One plain line for an agent that ended as soon as it started, so the shell that takes its place
// isn't mistaken for it. "" when it ran for a while: quitting an agent needs no explanation.
term_agent_quit_note :: proc(agent: Tui_Agent_Kind, code: i32, lived_s: f64) -> string {
	if agent == .Shell || agent == .Generic || lived_s >= TERM_INJECT_QUICK_S do return ""
	name := tui_agent_display_name(agent)
	if code == 0 do return fmt.tprintf("%s closed right after it started.", name)
	if code < 0 do return fmt.tprintf("%s closed right after it started (exit code 0x%X).", name, u32(code)) // a Windows status
	return fmt.tprintf("%s closed right after it started (exit code %d).", name, code)
}

// Non-blocking PTY drain + exit check + sync timeout + Diri 1.0 status reduction
term_session_poll :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	if ts == nil do return false
	got_data := false
	if ts.dterm {
		got_data = dterm_client_poll(ts, now_sec) // dterm_client.odin
	} else if ts.master_fd >= 0 {
		buf: [TERM_PARSE_SLICE]u8
		probed := false
		for {
			if got_data && term_parse_budget_spent() { // the first slice is always read
				if diri_os_fd_pending(ts.master_fd) > 0 do term_parse_rest_later() // term_pump.odin
				break
			}
			n := term_pty_read(ts.master_fd, term_parse_slice(buf[:]))
			if n > 0 {
				term_feed(ts, buf[:n], now_sec)
				got_data = true
			} else if n < 0 {
				diri_os_unwatch_extra_fd(ts.master_fd)
				diri_fd_close(ts.master_fd)
				ts.master_fd = -1
				ts.exited = true
				break
			} else {
				// A macOS PTY master's read source does not fire again when the slave closes
				// right after a drain stopped at EAGAIN; once the child is reaped, read the
				// remainder (and the EIO) here.
				if !ts.exited || probed do break
				probed = true
				_ = diri_os_fd_watch_pump(ts.master_fd)
			}
		}
	}
	if ts.pid > 0 && !ts.exited {
		code: i32
		if diri_proc_wait_nonblock(ts.pid, &code) == 1 {
			ts.exited = true
			ts.exit_code = code
			ts.pid = -1
			if ts.master_fd >= 0 do diri_os_request_render() // next frame reads the PTY's EOF
		}
	}
	// When a TUI agent (Claude, Codex, Pi, etc.) exits (e.g. /exit or self-update),
	// drop straight back to an interactive login shell instead of a dead "Process exited" pane!
	if ts.exited && ts.launch_agent != .Shell && ts.launch_agent != .Generic && !ts.remote && !ts.dterm && !ts.headless {
		note := term_agent_quit_note(ts.launch_agent, ts.exit_code, term_end_now() - ts.end.spawn_s)
		if term_inject_retry_in_app(ts) || term_fallback_to_shell(ts, note) { // term_inject.odin
			got_data = true
		}
	}
	_ = term_flush_expired_sync(ts, now_sec)
	term_update_agent_and_status(ts, now_sec)
	ts.dirty = false
	return got_data
}

// ── Native Metal GPU Terminal Pane Renderer (Pixel-Snapped, Seamless Quads!) ─

term_rgb_to_color :: proc(rgb: u32, alpha: f32 = 1.0) -> Color {
	return Color{
		f32((rgb >> 16) & 0xFF) / 255.0,
		f32((rgb >> 8) & 0xFF) / 255.0,
		f32(rgb & 0xFF) / 255.0,
		alpha,
	}
}

term_resolve_cell_fg :: proc(c: Term_Style, default_fg, default_bg: Color, dark: bool) -> Color {
	if (c.flags & TERM_FLAG_HIDDEN) != 0 {
		return Color{0, 0, 0, 0}
	}
	inv := (c.flags & TERM_FLAG_INVERSE) != 0
	fg := default_fg
	if inv {
		fg = ((c.flags & TERM_FLAG_BG_CUSTOM) != 0) ? term_rgb_to_color(c.bg) : default_bg
	} else if (c.flags & TERM_FLAG_FG_CUSTOM) != 0 {
		fg = term_rgb_to_color(c.fg)
		// Diri 1.0 light-mode contrast guarantee on default background
		if !dark && (c.flags & TERM_FLAG_BG_CUSTOM) == 0 {
			fg = term_readable_light_fg(fg, default_bg, default_fg)
		}
	}
	if (c.flags & TERM_FLAG_DIM) != 0 {
		fg[3] *= 0.50
	}
	return fg
}

// Non-ASCII single-column symbols and Nerd Font icons (e.g. U+26C1 `⛁` / U+26F6 `⛶` in Claude
// Code's `/context`, or non-Mono PUA glyphs) often come from fallback fonts wider than one
// monospace cell. When followed by a blank cell, widen the clip box up to two cells so the glyph
// is not sliced off on the right (matching Terminal.app, Ghostty, and iTerm2).
term_run_clip_w :: proc(
	row_cells: []Term_Cell,
	start_x, end_x: int,
	ch: rune,
	rb_x0, rb_x1, vp_right, cell_w: f32,
) -> f32 {
	box_w := max(cell_w, rb_x1 - rb_x0)
	if end_x - start_x == 1 && ch > 0x7E && end_x < len(row_cells) {
		next := row_cells[end_x]
		if !next.wide_cont && (next.ch == ' ' || next.ch == 0) {
			box_w = min(max(box_w, vp_right - rb_x0), cell_w * 2.0)
		}
	}
	return box_w
}

draw_terminal_pane :: proc(
	dl: ^Draw_List,
	ts: ^Term_Session,
	full_vp: Rect,
	focused: bool,
	th: ^Theme,
	elapsed_sec: f64,
	out_ime_rect: ^[4]f32 = nil,
	hover_mx: f32 = -1e9,
	hover_my: f32 = -1e9,
) -> bool {
	if ts == nil || full_vp.w < 40 || full_vp.h < 30 do return false
	vp := term_end_grid_rect(ts, full_vp) // term_end.odin: room for the ended / offline line
	ts.dark_mode_hint = th.dark
	_ = term_flush_expired_sync(ts, elapsed_sec)

	m := term_compute_viewport_metrics(vp)
	if !g_term_draw_keep_size do term_session_resize(ts, m.cols, m.rows) // canvas.odin: a miniature never resizes

	old := clip_push(dl, vp)
	defer dl.clip = old

	// Subtle OSC 9;4 progress bar along the top edge of the terminal viewport
	if !g_term_draw_keep_size && (ts.osc_progress_state == 1 || ts.osc_progress_state == 2 || ts.osc_progress_state == 3) {
		pcol := (ts.osc_progress_state == 2) ? Color{0.92, 0.34, 0.34, 0.85} : th.status_active
		if ts.osc_progress_state == 3 {
			q0 := dl.count
			draw_rect(dl, Rect{vp.x, vp.y, vp.w * 0.28, 2.0}, pcol, 1.0)
			ca_sprite_record(dl, q0, ca_mark_key_for("term-sweep"), TERM_SWEEP_S, ca_curve_sweep, vp.w) // ca_sprites.odin
		} else {
			frac := clamp(f32(ts.osc_progress_pct) / 100.0, 0.04, 1.0)
			draw_rect(dl, Rect{vp.x, vp.y, vp.w * frac, 2.0}, pcol, 1.0)
		}
	}

	sc := term_render_screen(ts)
	sb_cnt := ts.use_alt ? 0 : len(ts.sb_lines)
	sb_off := clamp(ts.scroll_offset, 0, sb_cnt)

	ox := m.ox
	oy := m.oy
	cell_w := m.cell_w
	cell_h := m.cell_h
	font_pt := m.font_pt
	default_fg := th.text
	default_bg := surface_color(th, 1)
	sel_col := theme_tok(th, .Term_Selection)
	link_col := theme_tok(th, .Link)

	sel_start, sel_end, has_sel := term_selection_normalized(ts.selection)
	hov_url, hov_span, hov_vis_y, has_hov_link := "", Term_Link_Span{}, -1, false
	if hover_mx > -1e8 && !g_term_draw_keep_size {
		hov_url, hov_span, hov_vis_y, has_hov_link = term_hover_link_at_pos(ts, full_vp, hover_mx, hover_my)
	}
	find_on := chat_find_term_on(ts) // chat_find.odin: ⌘F matches
	fmask: [FIND_TERM_ROW_MAX]u8
	row_found := false

	// Draw row by row (pixel-snapped backgrounds, selection overlays, geometric blocks/boxes, coalesced text runs!)
	for vis_y in 0 ..< sc.rows {
		row_b := term_cell_bounds(ox, oy, cell_w, cell_h, 0, vis_y)
		if row_b.y1 < vp.y || row_b.y0 > vp.y + vp.h do continue

		row_cells: []Term_Cell
		if sb_off > 0 && vis_y < sb_off {
			sb_idx := sb_cnt - sb_off + vis_y
			if sb_idx >= 0 && sb_idx < sb_cnt {
				row_cells = ts.sb_lines[sb_idx][:]
			}
		} else {
			grid_y := vis_y - sb_off
			if grid_y >= 0 && grid_y < sc.rows {
				row_cells = sc.cells[grid_y * sc.cols : (grid_y + 1) * sc.cols]
			}
		}
		// Scrollback rows end at their last non-blank cell; past it they read as blanks.
		nc := min(sc.cols, len(row_cells))

		// Pass 1: Coalesced integer-snapped cell backgrounds (zero subpixel seams!)
		x := 0
		for x < nc {
			c := row_cells[x]
			ca := term_cell_attrs(ts, c)
			inv := (ca.flags & TERM_FLAG_INVERSE) != 0
			has_bg := inv || ((ca.flags & TERM_FLAG_BG_CUSTOM) != 0)
			if !has_bg {
				x += 1
				continue
			}
			bg_col := default_bg
			if inv {
				bg_col = ((ca.flags & TERM_FLAG_FG_CUSTOM) != 0) ? term_rgb_to_color(ca.fg) : default_fg
			} else {
				bg_col = term_rgb_to_color(ca.bg)
			}
			run_end := x + 1
			for run_end < nc {
				c2 := row_cells[run_end]
				c2a := term_cell_attrs(ts, c2)
				inv2 := (c2a.flags & TERM_FLAG_INVERSE) != 0
				has_bg2 := inv2 || ((c2a.flags & TERM_FLAG_BG_CUSTOM) != 0)
				if !has_bg2 || inv2 != inv || (inv ? (c2a.fg != ca.fg || ((c2a.flags & TERM_FLAG_FG_CUSTOM) != (ca.flags & TERM_FLAG_FG_CUSTOM))) : (c2a.bg != ca.bg)) {
					break
				}
				run_end += 1
			}
			span_b := term_cell_bounds(ox, oy, cell_w, cell_h, x, vis_y, run_end - x)
			draw_rect(dl, Rect{span_b.x0, span_b.y0, span_b.x1 - span_b.x0, span_b.y1 - span_b.y0}, bg_col)
			x = run_end
		}

		// Pass 1.5: Selection highlight overlay for this row
		if has_sel {
			abs_row := term_window_to_abs_row(ts, vis_y)
			if abs_row >= sel_start.row && abs_row <= sel_end.row {
				sw := sc.cols // the full width, also on short scrollback rows
				sc0 := (abs_row == sel_start.row) ? clamp(sel_start.col, 0, sw) : 0
				sc1 := (abs_row == sel_end.row) ? clamp(sel_end.col, 0, sw) : sw
				if sc0 < sc1 {
					sb := term_cell_bounds(ox, oy, cell_w, cell_h, sc0, vis_y, sc1 - sc0)
					draw_rect(dl, Rect{sb.x0, sb.y0, sb.x1 - sb.x0, sb.y1 - sb.y0}, sel_col)
				}
			}
		}

		// Pass 1.6: find matches (chat_find.odin), painted like a selection; their text turns dark
		row_found = false
		if find_on {
			fmask = {}
			row_found = chat_find_term_row(term_window_to_abs_row(ts, vis_y), fmask[:])
			if row_found {
				fx := 0
				for fx < min(sc.cols, len(fmask)) {
					v := fmask[fx]
					if v == 0 {
						fx += 1
						continue
					}
					fe := fx + 1
					for fe < min(sc.cols, len(fmask)) && fmask[fe] == v do fe += 1
					fb := term_cell_bounds(ox, oy, cell_w, cell_h, fx, vis_y, fe - fx)
					draw_rect(dl, Rect{fb.x0, fb.y0, fb.x1 - fb.x0, fb.y1 - fb.y0}, find_hit_color(th, v == 2))
					fx = fe
				}
			}
		}
		hit_at :: #force_inline proc(m: ^[FIND_TERM_ROW_MAX]u8, on: bool, x: int) -> u8 {
			return on && x >= 0 && x < FIND_TERM_ROW_MAX ? m[x] : 0
		}
		hov_at :: #force_inline proc(on: bool, s: Term_Link_Span, x: int) -> bool {
			return on && x >= s.col_start && x < s.col_end
		}
		hov_row_on := has_hov_link && vis_y == hov_vis_y

		// Pass 2: Seamless Geometric Quads (Block Elements + Box Drawing) & Coalesced Text Runs
		x = 0
		for x < nc {
			c := row_cells[x]
			if c.wide_cont {
				x += 1
				continue
			}

			ca := term_cell_attrs(ts, c)
			cell_hov_link := hov_at(hov_row_on, hov_span, x)
			fg_col := term_resolve_cell_fg(ca, default_fg, default_bg, th.dark)
			if hit_at(&fmask, row_found, x) != 0 {
				fg_col = FIND_HIT_TEXT
			} else if cell_hov_link && (ca.flags & (TERM_FLAG_BG_CUSTOM | TERM_FLAG_INVERSE)) == 0 {
				fg_col = link_col
			}
			ul_col := ((ca.flags & TERM_FLAG_UL_CUSTOM) != 0) ? term_rgb_to_color(ca.ul_color) : fg_col

			// Blank / hidden cells still draw underline/strikethrough if visible
			if c.ch == ' ' || c.ch == 0 || (ca.flags & TERM_FLAG_HIDDEN) != 0 {
				if (ca.flags & TERM_FLAG_HIDDEN) == 0 {
					cb := term_cell_bounds(ox, oy, cell_w, cell_h, x, vis_y)
					if cell_hov_link {
						term_draw_underline(dl, cb.x0, cb.x1, cb.y1, .Single, fg_col)
					} else if (ca.flags & TERM_FLAG_UNDERLINE) != 0 {
						sty := (ca.ul_style != .None) ? ca.ul_style : Term_Underline_Style.Single
						term_draw_underline(dl, cb.x0, cb.x1, cb.y1, sty, ul_col)
					} else if c.link_id > 0 {
						lcol := fg_col; lcol[3] *= 0.45
						term_draw_underline(dl, cb.x0, cb.x1, cb.y1, .Dotted, lcol)
					}
					if (ca.flags & TERM_FLAG_STRIKE) != 0 {
						sy := math.round(cb.y0 + (cb.y1 - cb.y0) * 0.54)
						term_draw_snapped_rect(dl, cb.x0, sy, cb.x1, sy + 1.0, fg_col)
					}
				}
				x += 1
				continue
			}

			// Geometric Block Elements (U+2580..U+259F) & Box Drawing (U+2500..U+257F):
			// Rendered directly as integer-snapped Metal quads -> ZERO gaps on Claude mascot & TUI boxes!
			if term_is_geometric_glyph(c.ch) {
				cb := term_cell_bounds(ox, oy, cell_w, cell_h, x, vis_y)
				_ = term_draw_geometric_glyph(dl, c.ch, cb, fg_col)
				if cell_hov_link {
					term_draw_underline(dl, cb.x0, cb.x1, cb.y1, .Single, fg_col)
				} else if (ca.flags & TERM_FLAG_UNDERLINE) != 0 {
					sty := (ca.ul_style != .None) ? ca.ul_style : Term_Underline_Style.Single
					term_draw_underline(dl, cb.x0, cb.x1, cb.y1, sty, ul_col)
				}
				if (ca.flags & TERM_FLAG_STRIKE) != 0 {
					sy := math.round(cb.y0 + (cb.y1 - cb.y0) * 0.54)
					term_draw_snapped_rect(dl, cb.x0, sy, cb.x1, sy + 1.0, fg_col)
				}
				x += 1
				continue
			}

			// Wide character (2-column CJK / Emoji)
			if c.wide_lead {
				span := (x + 1 < nc && row_cells[x + 1].wide_cont) ? 2 : 1
				cb := term_cell_bounds(ox, oy, cell_w, cell_h, x, vis_y, span)
				enc, enc_n := utf8.encode_rune(c.ch)
				draw_text_centered_y(dl, string(enc[:enc_n]), ox + f32(x) * cell_w, Rect{cb.x0, cb.y0, cb.x1 - cb.x0, cb.y1 - cb.y0}, font_pt, fg_col, .Terminal)
				if cell_hov_link {
					term_draw_underline(dl, cb.x0, cb.x1, cb.y1, .Single, fg_col)
				} else if (ca.flags & TERM_FLAG_UNDERLINE) != 0 {
					sty := (ca.ul_style != .None) ? ca.ul_style : Term_Underline_Style.Single
					term_draw_underline(dl, cb.x0, cb.x1, cb.y1, sty, ul_col)
				} else if c.link_id > 0 {
					lcol := fg_col; lcol[3] *= 0.45
					term_draw_underline(dl, cb.x0, cb.x1, cb.y1, .Dotted, lcol)
				}
				if (ca.flags & TERM_FLAG_STRIKE) != 0 {
					sy := math.round(cb.y0 + (cb.y1 - cb.y0) * 0.54)
					term_draw_snapped_rect(dl, cb.x0, sy, cb.x1, sy + 1.0, fg_col)
				}
				x += span
				continue
			}

			// Batch contiguous ASCII printable cells sharing identical style/color into one CoreText call
			run_buf: [256]u8
			run_len := 0
			start_x := x
			for x < nc && run_len < len(run_buf) - 6 {
				c2 := row_cells[x]
				if c2.ch == 0 || c2.wide_cont || c2.wide_lead || (term_cell_attrs(ts, c2).flags & TERM_FLAG_HIDDEN) != 0 do break
				if term_is_geometric_glyph(c2.ch) do break
				if x > start_x && (c2.style != c.style || c2.link_id != c.link_id) do break
				if x > start_x && hit_at(&fmask, row_found, x) != hit_at(&fmask, row_found, start_x) do break
				if x > start_x && hov_at(hov_row_on, hov_span, x) != cell_hov_link do break
				if x > start_x && (c2.ch > 0x7E || c.ch > 0x7E) do break
				enc, enc_n := utf8.encode_rune(c2.ch)
				copy(run_buf[run_len : run_len + enc_n], enc[:enc_n])
				run_len += enc_n
				x += 1
				if c2.ch > 0x7E do break
			}
			if run_len > 0 {
				rb := term_cell_bounds(ox, oy, cell_w, cell_h, start_x, vis_y, x - start_x)
				text_x := ox + f32(start_x) * cell_w
				run_str := string(run_buf[:run_len])
				box_w := term_run_clip_w(row_cells[:nc], start_x, x, c.ch, rb.x0, rb.x1, vp.x + vp.w, cell_w)
				box := Rect{rb.x0, rb.y0, box_w, rb.y1 - rb.y0}
				draw_text_centered_y(dl, run_str, text_x, box, font_pt, fg_col, .Terminal)
				if (ca.flags & TERM_FLAG_BOLD) != 0 {
					// Crisp +0.5pt Retina weight reinforcement (zero column width drift!)
					bcol := fg_col; bcol[3] *= 0.45
					draw_text_centered_y(dl, run_str, text_x + 0.5, box, font_pt, bcol, .Terminal)
				}
				if cell_hov_link {
					term_draw_underline(dl, rb.x0, rb.x1, rb.y1, .Single, fg_col)
				} else if (ca.flags & TERM_FLAG_UNDERLINE) != 0 {
					sty := (ca.ul_style != .None) ? ca.ul_style : Term_Underline_Style.Single
					term_draw_underline(dl, rb.x0, rb.x1, rb.y1, sty, ul_col)
				} else if c.link_id > 0 {
					// Subtle dotted underline for OSC 8 hyperlinks
					lcol := fg_col; lcol[3] *= 0.45
					term_draw_underline(dl, rb.x0, rb.x1, rb.y1, .Dotted, lcol)
				}
				if (ca.flags & TERM_FLAG_STRIKE) != 0 {
					sy := math.round(rb.y0 + (rb.y1 - rb.y0) * 0.54)
					term_draw_snapped_rect(dl, rb.x0, sy, rb.x1, sy + 1.0, fg_col)
				}
			}
		}
	}

	// Delayed tooltip for the hovered link (shows destination URL for OSC 8 links + click hint).
	if has_hov_link && hov_vis_y >= 0 && hov_vis_y < sc.rows {
		hb := term_cell_bounds(ox, oy, cell_w, cell_h, hov_span.col_start, hov_vis_y, max(1, hov_span.col_end - hov_span.col_start))
		hr := Rect{hb.x0, hb.y0, hb.x1 - hb.x0, hb.y1 - hb.y0}
		lbl := term_link_tooltip_label(ts, hov_url, hov_span)
		sc_hint := chrome_mac() ? "⌘ click" : "Ctrl+click"
		tip_hov(true, hr, lbl, sc_hint, 30000 + int(hov_span.abs_row) * 512 + hov_span.col_start)
	}

	// Pass 3: Live Cursor (DECSCUSR shapes: Block, Underline, Bar + steady/blinking + unfocused hollow!)
	// Skip while an IME composition is drawn over the cursor so caret_visible doesn't schedule hidden blinks.
	if ts.cursor_visible && sb_off == 0 && !ts.exited && !(focused && ts.ime_marked_len > 0) {
		cx_col := clamp(sc.cur_x, 0, sc.cols - 1)
		cy_row := clamp(sc.cur_y, 0, sc.rows - 1)
		cb := term_cell_bounds(ox, oy, cell_w, cell_h, cx_col, cy_row)
		// Blink comes from the shared caret clock (caret_blink.odin): one wake per toggle, not a
		// continuous animation. Unfocused panes and steady DECSCUSR shapes draw a steady cursor.
		show_cur := true
		if focused {
			show_cur = caret_visible(cb.x0, cb.y0, cb.x1 - cb.x0, cb.y1 - cb.y0, blink = ts.cursor_blink, keep_when_inactive = true)
		}
		if show_cur {
			cur_col := Color{th.text[0], th.text[1], th.text[2], 0.82}
			switch ts.cursor_shape {
			case .Block:
				cr := Rect{cb.x0, cb.y0, max(2.0, cb.x1 - cb.x0), max(10.0, cb.y1 - cb.y0)}
				if focused {
					draw_rect(dl, cr, cur_col, 1.5)
					cur_c := sc.cells[cy_row * sc.cols + cx_col]
					if cur_c.ch > ' ' && !cur_c.wide_cont && (term_cell_attrs(ts, cur_c).flags & TERM_FLAG_HIDDEN) == 0 {
						if term_is_geometric_glyph(cur_c.ch) {
							_ = term_draw_geometric_glyph(dl, cur_c.ch, cb, default_bg)
						} else {
							enc, enc_n := utf8.encode_rune(cur_c.ch)
							draw_text_centered_y(dl, string(enc[:enc_n]), ox + f32(cx_col) * cell_w, cr, font_pt, default_bg, .Terminal)
						}
					}
				} else {
					draw_rect(dl, cr, Color{0, 0, 0, 0}, 1.5, th.text_muted, 1.0)
				}
			case .Underline:
				ur := Rect{cb.x0, cb.y1 - 2.0, max(2.0, cb.x1 - cb.x0), 2.0}
				draw_rect(dl, ur, focused ? cur_col : th.text_muted)
			case .Bar:
				br := Rect{cb.x0, cb.y0 + 1.0, 2.0, max(10.0, cb.y1 - cb.y0 - 2.0)}
				draw_rect(dl, br, focused ? cur_col : th.text_muted, 1.0)
			}
		}
	}

	// IME composition: drawn over the cursor cell, underlined, until the input method commits it.
	if focused && sb_off == 0 && !ts.exited {
		cx_col := clamp(sc.cur_x, 0, sc.cols - 1)
		cy_row := clamp(sc.cur_y, 0, sc.rows - 1)
		cb := term_cell_bounds(ox, oy, cell_w, cell_h, cx_col, cy_row)
		ime_x := cb.x0
		if ts.ime_marked_len > 0 {
			marked := string(ts.ime_marked[:ts.ime_marked_len])
			mw := max(measure_text(marked, font_pt, .Terminal), cb.x1 - cb.x0)
			ime_x = max(vp.x, min(cb.x0, vp.x + vp.w - mw))
			mr := Rect{ime_x, cb.y0, mw, cb.y1 - cb.y0}
			draw_rect(dl, mr, default_bg)
			draw_text_centered_y(dl, marked, ime_x, mr, font_pt, th.text, .Terminal)
			draw_rect(dl, Rect{ime_x, cb.y1 - 1.5, mw, 1.5}, th.text)
		}
		// The input method places its candidate window here.
		if out_ime_rect != nil do out_ime_rect^ = {ime_x, cb.y0, 2.0, cb.y1 - cb.y0}
	}

	// Scrollback pill indicator when user scrolled up into terminal history
	if sb_off > 0 {
		pbuf: [32]u8
		plbl := fmt.bprintf(pbuf[:], "↑ %d", sb_off)
		pw := measure_text(plbl, 11.0, .Mono) + 18.0
		pr := Rect{vp.x + vp.w - pw - 12.0, vp.y + vp.h - 32.0, pw, 22.0}
		draw_surface(dl, pr, 3, 11.0, th, 1)
		draw_text_center(dl, plbl, pr, 11.0, th.text_secondary, .Mono)
	}

	dl.clip = old
	term_end_draw(dl, ts, full_vp, th) // term_end.odin: ended / offline state, never a raw exit code

	return chat_find_term_end(dl, ts, vp, th) // chat_find.odin: scroll to the current match, the bar
}
