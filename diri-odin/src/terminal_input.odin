package diri

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// ── Diri 1.0 Keyboard, Mouse, Wheel & Selection Engine ───────────────────────
//
// Direct Odin port of:
//   - `diri/crates/diri-term/src/keys.rs`
//   - `diri/crates/diri-proto/src/terminal.rs`
//   - `diri/crates/diri-term/src/selection.rs`
//   - `diri/crates/diri-term/src/element.rs` (link / reference detection)

Term_Mouse_Tracking :: enum u8 {
	Off           = 0,
	Button_Events = 1, // DECSET ?1000
	Button_Motion = 2, // DECSET ?1002
	Any_Motion    = 3, // DECSET ?1003
}

Term_Mouse_Button :: enum u8 {
	Left   = 0,
	Middle = 1,
	Right  = 2,
}

Term_Mouse_Action :: enum u8 {
	Press,
	Release,
	Motion_Held,
	Motion_Free,
	Wheel_Up,
	Wheel_Down,
}

Term_Sel_Point :: struct {
	row: i64, // Absolute scroll-invariant row (0 = oldest scrollback row, len(sb_lines) = live row 0)
	col: int,
}

Term_Selection :: struct {
	active:   bool,
	dragging: bool,
	anchor:   Term_Sel_Point,
	head:     Term_Sel_Point,
}

// A ⇧ press, until the pointer leaves the cell it went down in.
Term_Sel_Press :: struct {
	kind: enum u8 {
		None,
		Extended, // the selection already reaches here
		Waiting, // in a program that reads the mouse: let go here it extends, a drag selects anew
	},
	at:   Term_Sel_Point,
}

// ── Viewport Layout Metrics Helper (shared by renderer + mouse hit-testing) ──

Term_Viewport_Metrics :: struct {
	ox, oy:   f32,
	cell_w:   f32,
	cell_h:   f32,
	font_pt:  f32,
	cols:     int,
	rows:     int,
}

term_compute_viewport_metrics :: proc(vp: Rect) -> Term_Viewport_Metrics {
	pad_x: f32 = 14.0
	pad_y: f32 = 10.0
	font_pt: f32 = g_term_font_pt // term_font.odin
	raw_w := measure_text("M", font_pt, .Terminal)
	if raw_w < 5.0 do raw_w = 8.4
	cell_w := max(6.0, raw_w)
	raw_h := diri_os_line_height(font_pt, i32(Font_Style.Terminal))
	if raw_h < 10.0 do raw_h = 15.0
	cell_h := max(14.0, math.round(raw_h + 2.0))
	cols := max(16, int(math.floor((vp.w - pad_x * 2.0) / cell_w)))
	rows := max(4, int(math.floor((vp.h - pad_y * 2.0) / cell_h)))
	return Term_Viewport_Metrics{
		ox      = math.floor(vp.x + pad_x),
		oy      = math.floor(vp.y + pad_y),
		cell_w  = cell_w,
		cell_h  = cell_h,
		font_pt = font_pt,
		cols    = cols,
		rows    = rows,
	}
}

term_pos_to_cell :: proc(ts: ^Term_Session, vp: Rect, px, py: f32) -> (col, row: int, inside: bool) {
	if ts == nil || !rect_contains(vp, px, py) do return 0, 0, false
	m := term_compute_viewport_metrics(vp)
	sc := term_active_screen(ts)
	c := int(math.floor((px - m.ox) / m.cell_w))
	r := int(math.floor((py - m.oy) / m.cell_h))
	return clamp(c, 0, max(0, sc.cols - 1)), clamp(r, 0, max(0, sc.rows - 1)), true
}

term_pos_to_cell_clamped :: proc(ts: ^Term_Session, vp: Rect, px, py: f32) -> (col, row: int, ok: bool) {
	if ts == nil do return 0, 0, false
	grid := term_end_grid_rect(ts, vp)
	m := term_compute_viewport_metrics(grid)
	sc := term_active_screen(ts)
	c := int(math.floor((px - m.ox) / m.cell_w))
	r := int(math.floor((py - m.oy) / m.cell_h))
	return clamp(c, 0, max(0, sc.cols - 1)), clamp(r, 0, max(0, sc.rows - 1)), true
}

term_sel_point_at_pos :: proc(ts: ^Term_Session, vp: Rect, px, py: f32) -> (pt: Term_Sel_Point, ok: bool) {
	if ts == nil do return {}, false
	grid := term_end_grid_rect(ts, vp)
	m := term_compute_viewport_metrics(grid)
	sc := term_active_screen(ts)
	raw_c := int(math.floor((px - m.ox) / m.cell_w))
	r := clamp(int(math.floor((py - m.oy) / m.cell_h)), 0, max(0, sc.rows - 1))
	// Past the left margin selects from column 0; inside or past the right reaches col + 1 (up to sc.cols).
	sel_col := (raw_c < 0) ? 0 : (clamp(raw_c, 0, max(0, sc.cols - 1)) + 1)
	return Term_Sel_Point{row = term_window_to_abs_row(ts, r), col = sel_col}, true
}

// ── Full Diri 1.0 Keyboard Encoding (`keys.rs` parity) ───────────────────────

term_xterm_modifier :: proc(mods: u32) -> int {
	shift := ((mods & MOD_SHIFT) != 0) ? 1 : 0
	alt   := ((mods & MOD_ALT) != 0) ? 1 : 0
	ctrl  := ((mods & MOD_CTRL) != 0) ? 1 : 0
	return 1 + shift + 2 * alt + 4 * ctrl
}

// Encodes a key event into `out_buf`, returning the encoded slice (pure & unit-testable!).
term_encode_key_event :: proc(ts: ^Term_Session, ev_in: Event, out_buf: []u8) -> []u8 {
	ev := ev_in
	if len(out_buf) < 16 do return nil

	shift := (ev.mods & MOD_SHIFT) != 0
	ctrl  := (ev.mods & MOD_CTRL) != 0
	alt   := (ev.mods & MOD_ALT) != 0
	cmd   := (ev.mods & MOD_CMD) != 0
	mod   := term_xterm_modifier(ev.mods)
	app_cur := (ts != nil) ? ts.app_cursor_keys : false

	// 1. Cmd+Backspace -> Ctrl+U (0x15), matching Diri 1.0 keys.rs!
	if ev.key == .Backspace && cmd && !alt && !ctrl {
		out_buf[0] = 0x15
		return out_buf[:1]
	}

	// 2. Named CSI / SS3 / Tilde navigation & control keys with full xterm modifiers
	encode_cursor :: proc(out: []u8, final: u8, m: int, app: bool) -> []u8 {
		if m == 1 {
			out[0] = 0x1B
			out[1] = app ? 'O' : '['
			out[2] = final
			return out[:3]
		}
		s := fmt.bprintf(out, "\x1b[1;%d%c", m, rune(final))
		return out[:len(s)]
	}
	encode_csi :: proc(out: []u8, final: u8, m: int) -> []u8 {
		if m == 1 {
			out[0] = 0x1B; out[1] = '['; out[2] = final
			return out[:3]
		}
		s := fmt.bprintf(out, "\x1b[1;%d%c", m, rune(final))
		return out[:len(s)]
	}
	encode_tilde :: proc(out: []u8, num, m: int) -> []u8 {
		s := (m == 1) ? fmt.bprintf(out, "\x1b[%d~", num) : fmt.bprintf(out, "\x1b[%d;%d~", num, m)
		return out[:len(s)]
	}

	#partial switch ev.key {
	case .Up:     return encode_cursor(out_buf, 'A', mod, app_cur)
	case .Down:   return encode_cursor(out_buf, 'B', mod, app_cur)
	case .Right:  return encode_cursor(out_buf, 'C', mod, app_cur)
	case .Left:   return encode_cursor(out_buf, 'D', mod, app_cur)
	case .Home:   return encode_csi(out_buf, 'H', mod)
	case .End:    return encode_csi(out_buf, 'F', mod)
	case .Page_Up:   return encode_tilde(out_buf, 5, mod)
	case .Page_Down: return encode_tilde(out_buf, 6, mod)
	case .Delete: return encode_tilde(out_buf, 3, mod)
	case .Tab:
		if shift {
			s := "\x1b[Z"
			copy(out_buf, s)
			return out_buf[:len(s)]
		}
		if alt {
			out_buf[0] = 0x1B; out_buf[1] = '\t'
			return out_buf[:2]
		}
		out_buf[0] = '\t'
		return out_buf[:1]
	case .Enter:
		// Shift+Enter -> Kitty/CSI-u `\x1b[13;<mod>u` (exact Diri 1.0 parity for Claude/Codex multiline!)
		if shift {
			s := fmt.bprintf(out_buf, "\x1b[13;%du", mod)
			return out_buf[:len(s)]
		}
		if alt {
			out_buf[0] = 0x1B; out_buf[1] = '\r'
			return out_buf[:2]
		}
		out_buf[0] = '\r'
		return out_buf[:1]
	case .Escape:
		if alt {
			out_buf[0] = 0x1B; out_buf[1] = 0x1B
			return out_buf[:2]
		}
		out_buf[0] = 0x1B
		return out_buf[:1]
	case .Backspace:
		if ctrl {
			out_buf[0] = 0x08
			return out_buf[:1]
		}
		if alt {
			out_buf[0] = 0x1B; out_buf[1] = 0x7F
			return out_buf[:2]
		}
		out_buf[0] = 0x7F
		return out_buf[:1]
	}

	// 3. Ctrl+<key> C0 control table (exact Diri 1.0 `encode_control_text` parity!)
	if ctrl && !cmd {
		if ev.key == .Space {
			out_buf[0] = 0x00
			return out_buf[:1]
		}
		if ev.text_len > 0 {
			ch := ev.text[0]
			switch {
			case ch >= 'a' && ch <= 'z':
				out_buf[0] = ch - 'a' + 1
				return out_buf[:1]
			case ch >= 'A' && ch <= 'Z':
				out_buf[0] = ch - 'A' + 1
				return out_buf[:1]
			case ch == ' ' || ch == '@':
				out_buf[0] = 0x00
				return out_buf[:1]
			case ch == '[':
				out_buf[0] = 0x1B
				return out_buf[:1]
			case ch == '\\':
				out_buf[0] = 0x1C
				return out_buf[:1]
			case ch == ']':
				out_buf[0] = 0x1D
				return out_buf[:1]
			case ch == '^':
				out_buf[0] = 0x1E
				return out_buf[:1]
			case ch == '_':
				out_buf[0] = 0x1F
				return out_buf[:1]
			case ch == '?':
				out_buf[0] = 0x7F
				return out_buf[:1]
			}
		}
	}

	// 4. Space key
	if ev.key == .Space && !cmd {
		if alt {
			out_buf[0] = 0x1B; out_buf[1] = ' '
			return out_buf[:2]
		}
		out_buf[0] = ' '
		return out_buf[:1]
	}

	// 5. Alt+<text> -> ESC prefix
	if alt && !cmd && ev.text_len > 0 {
		n := min(int(ev.text_len), len(out_buf) - 1)
		out_buf[0] = 0x1B
		copy(out_buf[1 : 1 + n], ev.text[:n])
		return out_buf[:1 + n]
	}

	return nil
}

// Public backwards-compatible keyboard event handler
term_handle_key_event :: proc(ts: ^Term_Session, ev: Event) -> bool {
	if term_end_handle_key(ts, ev) do return true // term_end.odin: Return restarts an ended tab
	if ts == nil || ts.master_fd < 0 do return false
	ts.scroll_offset = 0
	term_reducer_on_user_input(ts)

	buf: [64]u8
	seq := term_encode_key_event(ts, ev, buf[:])
	if len(seq) > 0 {
		ts.ime_marked_len = 0
		term_clear_selection(ts)
		term_write_bytes(ts, seq)
		return true
	}
	return false
}

// Public backwards-compatible text event handler (with Option/Alt ESC prefixing!)
term_handle_text_event :: proc(ts: ^Term_Session, ev_in: Event) -> bool {
	ev := ev_in
	if ts == nil do return false
	// A composition update only changes the preview at the cursor. Writing it would send every
	// intermediate step to the shell (ㅎ, 하, 한 -> "ㅎ하한").
	if ev.kind == .IME_Marked {
		n := clamp(int(ev.text_len), 0, min(len(ts.ime_marked), len(ev.text)))
		copy(ts.ime_marked[:n], ev.text[:n])
		ts.ime_marked_len = n
		if n > 0 {
			ts.scroll_offset = 0
			term_clear_selection(ts)
		}
		return true
	}
	ts.ime_marked_len = 0
	if ts.master_fd < 0 || ev.text_len <= 0 do return false
	ts.scroll_offset = 0
	term_reducer_on_user_input(ts)
	term_clear_selection(ts)
	if (ev.mods & MOD_ALT) != 0 && (ev.mods & MOD_CMD) == 0 && (ev.mods & MOD_CTRL) == 0 {
		esc := [1]u8{0x1B}
		term_write_bytes(ts, esc[:])
	}
	term_write_bytes(ts, ev.text[:ev.text_len])
	return true
}

// Port of Diri 1.0 `external_drop.rs`: escapes shell metacharacters while keeping UTF-8 & safe path chars intact!
term_escape_path_for_terminal :: proc(path: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for r in path {
		safe := (r > 127) ||
		        (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') ||
		        r == '/' || r == '.' || r == '_' || r == '-' || r == '+' || r == ',' || r == ':' || r == '@'
		if !safe {
			strings.write_byte(&sb, '\\')
		}
		strings.write_rune(&sb, r)
	}
	return strings.to_string(sb)
}

term_format_drop_paths :: proc(paths: []string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for p in paths {
		if len(p) == 0 do continue
		esc := term_escape_path_for_terminal(p, context.temp_allocator)
		strings.write_string(&sb, esc)
		strings.write_byte(&sb, ' ')
	}
	return strings.to_string(sb)
}

term_write_paste :: proc(ts: ^Term_Session, text: string, force_bracketed: bool = false) -> bool {
	if ts == nil || ts.master_fd < 0 || len(text) == 0 do return false
	ts.ime_marked_len = 0
	ts.scroll_offset = 0
	term_reducer_on_user_input(ts)
	term_clear_selection(ts)
	use_br := ts.bracketed_paste || force_bracketed
	if use_br {
		clean, _ := strings.replace_all(text, "\x1b[201~", "", context.temp_allocator)
		term_write_str(ts, "\x1b[200~")
		term_write_str(ts, clean)
		term_write_str(ts, "\x1b[201~")
	} else {
		term_write_str(ts, text)
	}
	return true
}

term_inject_dropped_paths :: proc(ts: ^Term_Session, paths: []string) -> bool {
	if ts == nil || ts.master_fd < 0 || len(paths) == 0 do return false
	formatted := term_format_drop_paths(paths, context.temp_allocator)
	if len(formatted) == 0 do return false
	// Diri 1.0 Claude Code rule: Claude Code attaches dropped/pasted paths inside its bracketed-paste handler!
	return term_write_paste(ts, formatted, ts.agent_kind == .Claude)
}

// Clipboard paste handler: extracts Finder files & clipboard screenshots (PNG/TIFF -> saved PNG path) first,
// then falls back cleanly to plain text paste honoring DECSET ?2004 bracketed paste!
term_paste_clipboard :: proc(ts: ^Term_Session) -> bool {
	if ts == nil || ts.master_fd < 0 do return false

	// 1. Check for Finder file URLs or raw clipboard image (⌘⌃⇧4 screenshot / Copy Image)
	paths := make([dynamic]string, 0, 4, context.temp_allocator)
	rest := clip_files("")
	for line in strings.split_lines_iterator(&rest) {
		tr := strings.trim_space(line)
		if len(tr) == 0 do continue
		cp := strings.clone_to_cstring(tr, context.temp_allocator)
		if diri_os_probe_path(cp) > 0 do append(&paths, tr)
	}
	if len(paths) > 0 do return term_inject_dropped_paths(ts, paths[:])

	// 2. Plain text fallback
	if int(diri_os_clipboard_text_len()) > PASTE_MAX {
		app_notice(.Paste_Too_Long)
		return false
	}
	return term_write_paste(ts, clip_text(), false)
}

// ── Mouse Reporting (?1000/?1002/?1003/?1006) & Alt-Scroll (?1007) ───────────

// Pure xterm SGR / Legacy mouse sequence encoder (exact port of `diri-proto/src/terminal.rs`)
term_encode_mouse_event :: proc(
	tracking: Term_Mouse_Tracking,
	sgr: bool,
	action: Term_Mouse_Action,
	button: Term_Mouse_Button,
	mods: u32,
	col, row: int,
	out_buf: []u8,
) -> []u8 {
	if tracking == .Off || len(out_buf) < 24 do return nil
	switch tracking {
	case .Off:
		return nil
	case .Button_Events:
		if action == .Motion_Held || action == .Motion_Free do return nil
	case .Button_Motion:
		if action == .Motion_Free do return nil
	case .Any_Motion:
	}

	mod_bits: u8 = 0
	if (mods & MOD_SHIFT) != 0 do mod_bits |= 4
	if (mods & MOD_ALT) != 0 do mod_bits |= 8
	if (mods & MOD_CTRL) != 0 do mod_bits |= 16

	btn_code: u8 = 0
	is_release := false
	switch action {
	case .Press:       btn_code = u8(button)
	case .Release:     btn_code = u8(button); is_release = true
	case .Motion_Held: btn_code = 32 + u8(button)
	case .Motion_Free: btn_code = 35
	case .Wheel_Up:    btn_code = 64
	case .Wheel_Down:  btn_code = 65
	}

	c := max(0, col)
	r := max(0, row)
	if sgr {
		final := is_release ? 'm' : 'M'
		s := fmt.bprintf(out_buf, "\x1b[<%d;%d;%d%c", int(btn_code + mod_bits), c + 1, r + 1, final)
		return out_buf[:len(s)]
	}
	// Legacy X10 encoding (coords >= 223 have no valid representation)
	if c >= 223 || r >= 223 do return nil
	cb := is_release ? (3 + mod_bits) : (btn_code + mod_bits)
	out_buf[0] = 0x1B
	out_buf[1] = '['
	out_buf[2] = 'M'
	out_buf[3] = 32 + cb
	out_buf[4] = u8(33 + c)
	out_buf[5] = u8(33 + r)
	return out_buf[:6]
}

// Encodes alternate-scroll (?1007 / alt-screen wheel) arrow keys into `out_buf`
term_encode_alt_scroll :: proc(ts: ^Term_Session, wheel_up: bool, lines: int, out_buf: []u8) -> []u8 {
	cnt := clamp(lines, 1, 10)
	if len(out_buf) < cnt * 3 do return nil
	app := (ts != nil) ? ts.app_cursor_keys : false
	mid: u8 = app ? 'O' : '['
	fin: u8 = wheel_up ? 'A' : 'B'
	pos := 0
	for _ in 0 ..< cnt {
		out_buf[pos]     = 0x1B
		out_buf[pos + 1] = mid
		out_buf[pos + 2] = fin
		pos += 3
	}
	return out_buf[:pos]
}

// ── Scroll-Invariant Selection & Word/URL/Line Selection (`selection.rs`) ────

term_live_start_row :: proc(ts: ^Term_Session) -> i64 {
	if ts == nil || ts.use_alt do return 0
	return i64(len(ts.sb_lines))
}

term_window_to_abs_row :: proc(ts: ^Term_Session, window_row: int) -> i64 {
	sb_cnt := ts.use_alt ? 0 : len(ts.sb_lines)
	sb_off := clamp(ts.scroll_offset, 0, sb_cnt)
	return i64(sb_cnt - sb_off + window_row)
}

// Whether abs_row names a scrollback or screen row (an empty scrollback row has no cells).
term_abs_row_exists :: proc(ts: ^Term_Session, abs_row: i64) -> bool {
	if ts == nil || abs_row < 0 do return false
	sb_cnt := ts.use_alt ? 0 : i64(len(ts.sb_lines))
	return abs_row < sb_cnt + i64(term_active_screen(ts).rows)
}

term_row_cells_at_abs :: proc(ts: ^Term_Session, abs_row: i64) -> []Term_Cell {
	if ts == nil || abs_row < 0 do return nil
	sc := term_active_screen(ts)
	if !ts.use_alt {
		sb_cnt := i64(len(ts.sb_lines))
		if abs_row < sb_cnt {
			return ts.sb_lines[int(abs_row)][:]
		}
		grid_y := int(abs_row - sb_cnt)
		if grid_y >= 0 && grid_y < sc.rows {
			return sc.cells[grid_y * sc.cols : (grid_y + 1) * sc.cols]
		}
		return nil
	}
	grid_y := int(abs_row)
	if grid_y >= 0 && grid_y < sc.rows {
		return sc.cells[grid_y * sc.cols : (grid_y + 1) * sc.cols]
	}
	return nil
}

term_sel_point_lt :: proc(a, b: Term_Sel_Point) -> bool {
	if a.row != b.row do return a.row < b.row
	return a.col < b.col
}

term_selection_normalized :: proc(sel: Term_Selection) -> (start, end: Term_Sel_Point, ok: bool) {
	if !sel.active do return {}, {}, false
	if sel.anchor == sel.head do return {}, {}, false
	if term_sel_point_lt(sel.anchor, sel.head) {
		return sel.anchor, sel.head, true
	}
	return sel.head, sel.anchor, true
}

term_has_selection :: proc(ts: ^Term_Session) -> bool {
	if ts == nil do return false
	_, _, ok := term_selection_normalized(ts.selection)
	return ok
}

// The first `n` rows of history went: a selection stays on the text it was made on.
term_selection_shift :: proc(ts: ^Term_Session, n: int) {
	s := &ts.selection
	if !s.active || ts.use_alt || n <= 0 do return
	s.anchor.row -= i64(n)
	s.head.row -= i64(n)
	if s.anchor.row < 0 && s.head.row < 0 {
		term_clear_selection(ts)
		return
	}
	if s.anchor.row < 0 do s.anchor = {}
	if s.head.row < 0 do s.head = {}
}

term_clear_selection :: proc(ts: ^Term_Session) {
	if ts == nil do return
	ts.selection = {}
	ts.sel_autoscroll_accum = 0
}

Term_Word_Class :: enum {
	Word,
	Whitespace,
	Punctuation,
}

term_is_word_punct :: proc(r: rune) -> bool {
	switch r {
	case '_', '-', '.', '/', '~', ':', '@', '%', '+', '=', '?':
		return true
	}
	return false
}

term_cell_word_class :: proc(c: Term_Cell) -> Term_Word_Class {
	r := c.ch
	if term_rune_is_cluster(r) do return .Word // a letter with marks on it
	if r == 0 || r == ' ' || unicode.is_space(r) do return .Whitespace
	if unicode.is_letter(r) || unicode.is_digit(r) || term_is_word_punct(r) do return .Word
	return .Punctuation
}

term_select_word :: proc(ts: ^Term_Session, col, window_row: int) {
	if ts == nil do return
	abs_row := term_window_to_abs_row(ts, window_row)
	row := term_row_cells_at_abs(ts, abs_row)
	width := max(len(row), term_active_screen(ts).cols)
	if term_abs_row_exists(ts, abs_row) && col >= len(row) && col < width {
		// Past a short scrollback row's last cell: the trailing blanks, as on a full row.
		ts.selection = Term_Selection{
			active = true,
			anchor = Term_Sel_Point{row = abs_row, col = len(row)},
			head   = Term_Sel_Point{row = abs_row, col = width},
		}
		return
	}
	if len(row) == 0 {
		term_clear_selection(ts)
		return
	}
	c := clamp(col, 0, len(row) - 1)
	cls := term_cell_word_class(row[c])
	s := c
	for s > 0 && term_cell_word_class(row[s - 1]) == cls do s -= 1
	e := c + 1
	for e < len(row) && term_cell_word_class(row[e]) == cls do e += 1
	ts.selection = Term_Selection{
		active   = true,
		dragging = false,
		anchor   = Term_Sel_Point{row = abs_row, col = s},
		head     = Term_Sel_Point{row = abs_row, col = e},
	}
}

term_select_line :: proc(ts: ^Term_Session, window_row: int) {
	if ts == nil do return
	abs_row := term_window_to_abs_row(ts, window_row)
	row := term_row_cells_at_abs(ts, abs_row)
	if !term_abs_row_exists(ts, abs_row) {
		term_clear_selection(ts)
		return
	}
	ts.selection = Term_Selection{
		active   = true,
		dragging = false,
		anchor   = Term_Sel_Point{row = abs_row, col = 0},
		head     = Term_Sel_Point{row = abs_row, col = max(len(row), term_active_screen(ts).cols)},
	}
}

// How many cells of a row belong to a line that carries on in the next row; 0 when it ends here.
term_row_soft_wrap :: proc(row: []Term_Cell) -> int {
	#reverse for c, i in row {
		if c.soft_wrap do return i + 1
		if c.ch != ' ' && c.ch != 0 || c.wide_cont do return 0
	}
	return 0
}

// Extracts selected text across scrollback + live grid (trims trailing spaces per row, skips wide continuations).
term_extract_selected_text :: proc(ts: ^Term_Session, allocator := context.temp_allocator) -> string {
	if ts == nil do return ""
	start, end, ok := term_selection_normalized(ts.selection)
	if !ok do return ""

	sc := term_active_screen(ts)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	joins := false // the row before runs on into this one
	for abs_row := start.row; abs_row <= end.row; abs_row += 1 {
		if abs_row > start.row && !joins {
			strings.write_byte(&sb, '\n')
		}
		row := term_row_cells_at_abs(ts, abs_row)
		wrap_w := term_row_soft_wrap(row)
		joins = wrap_w > 0
		if len(row) == 0 do continue
		s_col := (abs_row == start.row) ? clamp(start.col, 0, len(row)) : 0
		e_col := (abs_row == end.row) ? clamp(end.col, 0, len(row)) : min(sc.cols, len(row))
		if s_col >= e_col do continue

		// Trim trailing blank padding. Where the line runs on, a blank at the edge is a space in it,
		// unless it is there because a wide character did not fit.
		trim_e := e_col
		if joins && abs_row < end.row {
			trim_e = min(e_col, wrap_w)
			next := term_row_cells_at_abs(ts, abs_row + 1)
			if len(next) > 0 && next[0].wide_lead && trim_e > s_col && row[trim_e - 1].ch == ' ' do trim_e -= 1
		} else do for trim_e > s_col {
			cell := row[trim_e - 1]
			if cell.ch == ' ' || cell.ch == 0 || cell.wide_cont {
				trim_e -= 1
			} else {
				break
			}
		}
		for c := s_col; c < trim_e; c += 1 {
			cell := row[c]
			if cell.wide_cont do continue
			r := cell.ch
			if r == 0 do r = ' '
			term_write_cell_rune(&sb, ts, r)
		}
	}
	return strings.to_string(sb)
}

// Copies active terminal selection to the native macOS clipboard (ready for ⌘C in main.odin!).
term_copy_selection :: proc(ts: ^Term_Session) -> bool {
	if ts == nil || !term_has_selection(ts) do return false
	txt := term_extract_selected_text(ts, context.temp_allocator)
	if len(txt) == 0 do return false
	diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
	copy_sheen_start(.Term, copy_sheen_term_key(ts)) // copy_sheen.odin
	return true
}

// ── OSC 8 Hyperlink & Plain-Text URL Detection (`element.rs` parity) ─────────

Term_Link_Span :: struct {
	abs_row:   i64,
	col_start: int,
	col_end:   int, // exclusive
	is_osc8:   bool,
}

@(private = "file")
term_row_has_ascii :: proc(row: []Term_Cell, idx: int, pat: string) -> bool {
	if idx < 0 || idx + len(pat) > len(row) do return false
	for i in 0 ..< len(pat) {
		if row[idx + i].ch != rune(pat[i]) do return false
	}
	return true
}

@(private = "file")
term_is_url_trail_punct :: proc(ch: rune) -> bool {
	switch ch {
	case '.', ',', ';', ':', ')', ']', '}', '\'', '"', '>', '!', '?':
		return true
	}
	return false
}

@(private = "file")
term_trim_url_right :: proc(row: []Term_Cell, ls, le_in: int) -> int {
	le := le_in
	for le > ls {
		ch := row[le - 1].ch
		if !term_is_url_trail_punct(ch) do break
		// Keep a balanced closing ')' or ']' that belongs to the URL itself (e.g. Wikipedia links).
		if ch == ')' || ch == ']' {
			open_ch: rune = ch == ')' ? '(' : '['
			opens, closes := 0, 0
			for i in ls ..< le {
				if row[i].ch == open_ch do opens += 1
				else if row[i].ch == ch do closes += 1
			}
			if closes <= opens do break
		}
		le -= 1
	}
	return le
}

@(private = "file")
term_row_span_string :: proc(ts: ^Term_Session, row: []Term_Cell, s, e: int, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, max(0, e - s) * 2, allocator)
	for i in s ..< e {
		if row[i].wide_cont do continue
		if row[i].ch != 0 do term_write_cell_rune(&sb, ts, row[i].ch)
	}
	return strings.to_string(sb)
}

term_link_span_at_cell :: proc(ts: ^Term_Session, col, window_row: int, allocator := context.temp_allocator) -> (url: string, span: Term_Link_Span, ok: bool) {
	if ts == nil do return "", {}, false
	abs_row := term_window_to_abs_row(ts, window_row)
	row := term_row_cells_at_abs(ts, abs_row)
	if col < 0 || col >= len(row) do return "", {}, false

	// 1. Explicit OSC 8 hyperlink on this cell takes top priority.
	cidx := col
	if row[cidx].wide_cont && cidx > 0 do cidx -= 1
	lid := row[cidx].link_id
	if lid > 0 && int(lid) <= len(ts.hyperlinks) {
		uri := ts.hyperlinks[lid - 1]
		if len(uri) > 0 {
			s := cidx
			for s > 0 && row[s - 1].link_id == lid do s -= 1
			e := cidx + 1
			for e < len(row) && row[e].link_id == lid do e += 1
			return uri, Term_Link_Span{abs_row = abs_row, col_start = s, col_end = e, is_osc8 = true}, true
		}
	}

	// 2. Plain-text URL inside the whitespace-delimited token under `col`.
	cell_ch := row[col].ch
	if cell_ch == 0 || cell_ch == ' ' || unicode.is_space(cell_ch) do return "", {}, false
	tok_s := col
	for tok_s > 0 {
		ch := row[tok_s - 1].ch
		if ch == 0 || ch == ' ' || unicode.is_space(ch) do break
		tok_s -= 1
	}
	tok_e := col + 1
	for tok_e < len(row) {
		ch := row[tok_e].ch
		if ch == 0 || ch == ' ' || unicode.is_space(ch) do break
		tok_e += 1
	}

	// Prefer the rightmost explicit scheme starting at or before `col` (handles `(https://...)`,
	// `[label](https://...)`, `url="https://..."`, and comma-joined URLs cleanly).
	schemes := [3]string{"https://", "http://", "file://"}
	ls, scheme_len := -1, 0
	for i := col; i >= tok_s; i -= 1 {
		for sc in schemes {
			if term_row_has_ascii(row, i, sc) {
				ls = i
				scheme_len = len(sc)
				break
			}
		}
		if ls >= 0 do break
	}
	if ls >= 0 {
		le := ls + scheme_len
		for le < tok_e {
			ch := row[le].ch
			if ch == '"' || ch == '\'' || ch == '<' || ch == '>' || ch == '`' do break
			le += 1
		}
		le = term_trim_url_right(row, ls, le)
		if col >= ls && col < le && le > ls + scheme_len {
			cand := term_row_span_string(ts, row, ls, le, allocator)
			return cand, Term_Link_Span{abs_row = abs_row, col_start = ls, col_end = le, is_osc8 = false}, true
		}
		return "", {}, false
	}

	// Fallback: bare `www.example.com` token.
	ws := tok_s
	for ws < tok_e {
		switch row[ws].ch {
		case '(', '[', '{', '<', '\'', '"': ws += 1; continue
		}
		break
	}
	we := term_trim_url_right(row, ws, tok_e)
	if col >= ws && col < we && term_row_has_ascii(row, ws, "www.") {
		dot := -1
		for i in ws + 4 ..< we {
			if row[i].ch == '.' { dot = i; break }
		}
		if dot > ws + 4 && dot + 1 < we {
			cand := term_row_span_string(ts, row, ws, we, context.temp_allocator)
			return strings.concatenate({"https://", cand}, allocator), Term_Link_Span{abs_row = abs_row, col_start = ws, col_end = we, is_osc8 = false}, true
		}
	}
	return "", {}, false
}

term_link_at_cell :: proc(ts: ^Term_Session, col, window_row: int, allocator := context.temp_allocator) -> (string, bool) {
	url, _, ok := term_link_span_at_cell(ts, col, window_row, allocator)
	return url, ok
}

// Strict (non-clamped) link lookup for hover feedback and pointer cursor.
term_hover_link_at_pos :: proc(ts: ^Term_Session, full_vp: Rect, px, py: f32, allocator := context.temp_allocator) -> (url: string, span: Term_Link_Span, vis_row: int, ok: bool) {
	if ts == nil || ts.selection.dragging || full_vp.w < 40 || full_vp.h < 30 do return "", {}, 0, false
	vp := term_end_grid_rect(ts, full_vp)
	if !rect_contains(vp, px, py) do return "", {}, 0, false
	m := term_compute_viewport_metrics(vp)
	sc := term_render_screen(ts)
	c := int(math.floor((px - m.ox) / m.cell_w))
	r := int(math.floor((py - m.oy) / m.cell_h))
	if c < 0 || c >= sc.cols || r < 0 || r >= sc.rows do return "", {}, 0, false
	url, span, ok = term_link_span_at_cell(ts, c, r, allocator)
	return url, span, r, ok
}

// Delayed hover tooltip text: for OSC 8 links whose label hides the destination, show the target
// URL (trimmed cleanly); for plain URLs already visible under the pointer, show "Open link".
term_link_tooltip_label :: proc(ts: ^Term_Session, url: string, span: Term_Link_Span, allocator := context.temp_allocator) -> string {
	if !span.is_osc8 || ts == nil do return "Open link"
	row := term_row_cells_at_abs(ts, span.abs_row)
	if span.col_start >= 0 && span.col_end <= len(row) {
		shown := strings.trim_space(term_row_span_string(ts, row, span.col_start, span.col_end, context.temp_allocator))
		if shown == url do return "Open link"
	}
	MAX_URL_TIP :: 64
	if len(url) <= MAX_URL_TIP do return url
	// Trim on a UTF-8 rune boundary so multibyte URLs never split mid-character.
	cut := MAX_URL_TIP - 1
	for cut > 0 && (url[cut] & 0xC0) == 0x80 do cut -= 1
	return strings.concatenate({url[:cut], "…"}, allocator)
}

// The whitespace-delimited run of text under a cell (temp).
term_word_at_cell :: proc(ts: ^Term_Session, col, window_row: int) -> string {
	if ts == nil do return ""
	row := term_row_cells_at_abs(ts, term_window_to_abs_row(ts, window_row))
	if col < 0 || col >= len(row) do return ""
	if ch := row[col].ch; ch == 0 || unicode.is_space(ch) do return ""
	s, e := col, col + 1
	for s > 0 && row[s - 1].ch != 0 && !unicode.is_space(row[s - 1].ch) do s -= 1
	for e < len(row) && row[e].ch != 0 && !unicode.is_space(row[e].ch) do e += 1
	sb := strings.builder_make(context.temp_allocator)
	for i in s ..< e {
		if row[i].wide_cont do continue
		term_write_cell_rune(&sb, ts, row[i].ch)
	}
	return strings.to_string(sb)
}

term_link_at_pos :: proc(ts: ^Term_Session, vp: Rect, px, py: f32, allocator := context.temp_allocator) -> (string, bool) {
	col, row, ok := term_pos_to_cell(ts, vp, px, py)
	if !ok do return "", false
	return term_link_at_cell(ts, col, row, allocator)
}

// ── Ready-to-Wire Mouse Handlers for `main.odin` ─────────────────────────────

term_handle_mouse_down :: proc(ts: ^Term_Session, vp: Rect, ev: Event, click_count: int = 1) -> bool {
	if ts == nil do return false
	if term_end_handle_click(ts, ev.x, ev.y) do return true // term_end.odin: Restart / Close
	col, row, inside := term_pos_to_cell(ts, vp, ev.x, ev.y)
	if !inside do return false

	// Cmd+Click opens OSC 8 hyperlink or detected URL, or a file path in the Files pane.
	if (ev.mods & MOD_CMD) != 0 {
		base := term_osc_cwd(ts)
		if len(base) == 0 do base = string(ts.launch_cwd_buf[:ts.launch_cwd_len])
		if url, ok := term_link_at_cell(ts, col, row, context.temp_allocator); ok {
			if strings.has_prefix(url, "file://") && file_link_open(&g_app, url, base, .Clicked_Link, ev.mods) do return true
			page_link_open(&g_app, url, ev.mods, false)
			return true
		}
		if word := term_word_at_cell(ts, col, row); len(word) > 0 {
			if file_ref_term_word(word, base) && file_link_open(&g_app, word, base) do return true // else the click goes on
		}
	}

	// Forward mouse press to TUI if mouse reporting is enabled (unless Shift overrides for local selection!)
	if ts.mouse_tracking != .Off && (ev.mods & MOD_SHIFT) == 0 && ts.scroll_offset == 0 {
		btn := (ev.kind == .Right_Mouse_Down) ? Term_Mouse_Button.Right : Term_Mouse_Button.Left
		buf: [48]u8
		seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Press, btn, ev.mods, col, row, buf[:])
		if len(seq) > 0 {
			ts.mouse_button_held = true
			ts.mouse_held_button = btn
			ts.mouse_last_col = col
			ts.mouse_last_row = row
			ts.mouse_drag_outside = false
			term_write_bytes(ts, seq)
			return true
		}
	}

	// Local terminal text selection (click / double-click word / triple-click line)
	if ev.kind == .Right_Mouse_Down do return false
	ts.sel_press = {}
	if (ev.mods & MOD_SHIFT) != 0 && ts.selection.active {
		// ⇧ is also how text is selected at all in a program that reads the mouse, so a drag there
		// must still start a new selection.
		at := Term_Sel_Point{row = term_window_to_abs_row(ts, row), col = col}
		if ts.mouse_tracking != .Off && ts.scroll_offset == 0 {
			if click_count <= 1 && term_has_selection(ts) {
				ts.sel_press = {.Waiting, at}
				return true
			}
		} else {
			term_select_extend(ts, at)
			ts.selection.dragging = true
			ts.sel_press = {.Extended, at}
			return true
		}
	}
	if click_count >= 3 {
		term_select_line(ts, row)
	} else if click_count == 2 {
		term_select_word(ts, col, row)
	} else {
		term_select_begin(ts, col, row)
	}
	return true
}

term_select_begin :: proc(ts: ^Term_Session, col, row: int) {
	pt := Term_Sel_Point{row = term_window_to_abs_row(ts, row), col = col}
	ts.sel_autoscroll_accum = 0
	ts.selection = Term_Selection{
		active   = true,
		dragging = true,
		anchor   = pt,
		head     = pt,
	}
}

// What is selected, or the last click, now reaches to the cell `at`, that cell included. Past either end
// the other end stays; inside, the anchor stays.
term_select_extend :: proc(ts: ^Term_Session, at: Term_Sel_Point) {
	s := &ts.selection
	ts.sel_autoscroll_accum = 0
	past := Term_Sel_Point{at.row, at.col + 1}
	lo, hi := s.anchor, s.head
	if term_sel_point_lt(hi, lo) do lo, hi = hi, lo
	if term_sel_point_lt(at, lo) do s.anchor, s.head = hi, at
	else if term_sel_point_lt(hi, past) do s.anchor, s.head = lo, past
	else do s.head = s.anchor == lo ? past : at
}

term_handle_mouse_move :: proc(ts: ^Term_Session, vp: Rect, ev: Event) -> bool {
	if ts == nil do return false

	if p := ts.sel_press; p.kind != .None {
		if col, row, ok := term_pos_to_cell_clamped(ts, vp, ev.x, ev.y); ok && col == p.at.col && term_window_to_abs_row(ts, row) == p.at.row do return true
		ts.sel_press = {}
		if p.kind == .Waiting {
			ts.sel_autoscroll_accum = 0
			ts.selection = {active = true, dragging = true, anchor = p.at, head = p.at}
		}
	}

	if ts.selection.dragging {
		if head, ok := term_sel_point_at_pos(ts, vp, ev.x, ev.y); ok {
			ts.selection.head = head
		}
		return true
	}

	if ts.mouse_button_held && ts.mouse_tracking != .Off && ts.scroll_offset == 0 {
		if ts.mouse_tracking == .Button_Motion || ts.mouse_tracking == .Any_Motion {
			col, row, ok := term_pos_to_cell_clamped(ts, vp, ev.x, ev.y)
			if ok {
				outside := !rect_contains(term_end_grid_rect(ts, vp), ev.x, ev.y)
				crossed_out := outside && !ts.mouse_drag_outside
				ts.mouse_drag_outside = outside
				if col != ts.mouse_last_col || row != ts.mouse_last_row || crossed_out {
					ts.mouse_last_col = col
					ts.mouse_last_row = row
					buf: [48]u8
					seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Motion_Held, ts.mouse_held_button, ev.mods, col, row, buf[:])
					if len(seq) > 0 {
						term_write_bytes(ts, seq)
					}
				}
			}
		}
		return true
	}

	col, row, inside := term_pos_to_cell(ts, vp, ev.x, ev.y)
	if !inside do return false

	if ts.mouse_tracking == .Any_Motion && ts.scroll_offset == 0 && !ts.mouse_button_held {
		if col != ts.mouse_last_col || row != ts.mouse_last_row {
			ts.mouse_last_col = col
			ts.mouse_last_row = row
			buf: [48]u8
			seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Motion_Free, .Left, ev.mods, col, row, buf[:])
			if len(seq) > 0 {
				term_write_bytes(ts, seq)
				return true
			}
		}
	}
	return false
}

term_handle_mouse_up :: proc(ts: ^Term_Session, vp: Rect, ev: Event) -> bool {
	if ts == nil do return false
	press := ts.sel_press
	ts.sel_press = {}
	if press.kind == .Waiting {
		if ts.selection.active do term_select_extend(ts, press.at)
		return true
	}
	if ts.selection.dragging {
		ts.selection.dragging = false
		ts.sel_autoscroll_accum = 0
		return true
	}
	if ts.mouse_button_held {
		ts.mouse_button_held = false
		ts.mouse_drag_outside = false
		col, row, _ := term_pos_to_cell_clamped(ts, vp, ev.x, ev.y)
		buf: [48]u8
		seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, .Release, ts.mouse_held_button, ev.mods, col, row, buf[:])
		if len(seq) > 0 {
			term_write_bytes(ts, seq)
			return true
		}
	}
	return false
}

// Scrolls primary-screen scrollback while dragging a local terminal selection past the top or
// bottom edge of the terminal grid. Returns true while more scrollback remains in that direction.
term_step_drag_autoscroll :: proc(ts: ^Term_Session, vp: Rect, mx, my, dt: f32) -> bool {
	if ts == nil || !ts.selection.dragging || ts.use_alt || len(ts.sb_lines) == 0 {
		if ts != nil do ts.sel_autoscroll_accum = 0
		return false
	}
	grid := term_end_grid_rect(ts, vp)
	if grid.w < 40 || grid.h < 30 {
		ts.sel_autoscroll_accum = 0
		return false
	}
	// Do not auto-scroll on a stationary press inside the viewport padding before any drag move.
	if ts.selection.head == ts.selection.anchor && my >= grid.y && my < grid.y + grid.h {
		ts.sel_autoscroll_accum = 0
		return false
	}

	m := term_compute_viewport_metrics(grid)
	sc := term_active_screen(ts)
	top_y := m.oy
	bot_y := m.oy + f32(sc.rows) * m.cell_h

	dir: f32 = 0
	dist: f32 = 0
	if my < top_y {
		dir = 1
		dist = top_y - my
	} else if my >= bot_y {
		dir = -1
		dist = my - bot_y
	} else {
		ts.sel_autoscroll_accum = 0
		return false
	}

	if (dir > 0 && ts.scroll_offset >= len(ts.sb_lines)) || (dir < 0 && ts.scroll_offset <= 0) {
		ts.sel_autoscroll_accum = 0
		if head, ok := term_sel_point_at_pos(ts, vp, mx, my); ok do ts.selection.head = head
		return false
	}

	if ts.sel_autoscroll_accum != 0 && ((dir > 0) != (ts.sel_autoscroll_accum > 0)) {
		ts.sel_autoscroll_accum = 0
	}

	t := clamp(dist / 96.0, 0.0, 1.5)
	lines_per_sec := 6.0 + 30.0 * t * t
	step_dt := clamp(dt, 0.0, 0.1)
	ts.sel_autoscroll_accum += dir * lines_per_sec * step_dt

	steps := int(ts.sel_autoscroll_accum)
	if steps != 0 {
		ts.sel_autoscroll_accum -= f32(steps)
		new_off := clamp(ts.scroll_offset + steps, 0, len(ts.sb_lines))
		if new_off != ts.scroll_offset {
			ts.scroll_offset = new_off
			ts.dirty = true
		}
		if head, ok := term_sel_point_at_pos(ts, vp, mx, my); ok {
			ts.selection.head = head
		}
	}
	return (dir > 0 && ts.scroll_offset < len(ts.sb_lines)) || (dir < 0 && ts.scroll_offset > 0)
}

// Mode-aware scroll wheel handler (Diri 1.0 ScrollRouter fractional accumulator + batched SGR!):
//   1. Fractional pixel accumulation prevents 120Hz trackpad ticks from flooding Ink/Claude Code TUIs
//   2. Smooth velocity boost on fast trackpad flicks + discrete wheel ladder
//   3. Mouse reporting -> single batched write() of SGR/Legacy Wheel_Up / Wheel_Down
//   4. Alt-screen (and alt_scroll enabled) -> batched Up/Down arrow keys
//   5. Primary screen -> uncapped instant local scrollback
// A terminal scrolls by whole lines, so it can't follow the fingers point for point. This, the curve
// and the 14 pt per line below were tuned together.
TERM_TRACKPAD_GAIN :: f32(1.8)

term_handle_scroll :: proc(ts: ^Term_Session, vp: Rect, ev: Event) -> bool {
	if ts == nil || ev.dy == 0 do return false
	col, row, inside := term_pos_to_cell(ts, vp, ev.x, ev.y)
	if !inside do return false

	is_precise := (i32(ev.key) == 1)
	steps := 0
	if is_precise {
		// Flip direction cleanly without lag
		if ts.scroll_accum_px != 0 && ((ev.dy > 0) != (ts.scroll_accum_px > 0)) {
			ts.scroll_accum_px = 0
		}
		// Gentle velocity curve for fast trackpad momentum swipes
		scaled_dy := ev.dy * TERM_TRACKPAD_GAIN
		ad := math.abs(scaled_dy)
		if ad > 72.0 {
			scaled_dy *= 2.2
		} else if ad > 36.0 {
			scaled_dy *= 1.5
		}
		ts.scroll_accum_px += scaled_dy
		per_line: f32 = 14.0
		steps = int(ts.scroll_accum_px / per_line)
		if steps == 0 do return false
		ts.scroll_accum_px -= f32(steps) * per_line
	} else {
		ts.scroll_accum_px = 0
		notches := int(math.abs(ev.dy) / 28.0)
		vel := 1
		if notches > 9 {
			vel = max(term_active_screen(ts).rows, 20)
		} else if notches > 5 {
			vel = 10
		} else if notches > 1 {
			vel = 3
		} else if math.abs(ev.dy) >= 14.0 {
			vel = max(1, int(math.abs(ev.dy) / 14.0))
		}
		steps = (ev.dy > 0) ? vel : -vel
	}

	wheel_up := steps > 0
	lines := wheel_up ? steps : -steps
	if lines <= 0 do return false

	if ts.mouse_tracking != .Off && ts.scroll_offset == 0 {
		act := wheel_up ? Term_Mouse_Action.Wheel_Up : Term_Mouse_Action.Wheel_Down
		cnt := min(lines, 12)
		batch: [384]u8
		pos := 0
		one: [32]u8
		seq := term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, act, .Left, ev.mods, col, row, one[:])
		if len(seq) > 0 {
			for _ in 0 ..< cnt {
				if pos + len(seq) > len(batch) do break
				copy(batch[pos : pos + len(seq)], seq)
				pos += len(seq)
			}
			if pos > 0 do term_write_bytes(ts, batch[:pos])
		}
		return true
	}

	if ts.use_alt {
		if ts.alt_scroll {
			buf: [64]u8
			seq := term_encode_alt_scroll(ts, wheel_up, min(lines, 10), buf[:])
			if len(seq) > 0 do term_write_bytes(ts, seq)
		}
		return true
	}

	delta := wheel_up ? lines : -lines
	ts.scroll_offset = clamp(ts.scroll_offset + delta, 0, len(ts.sb_lines))
	return true
}
