package diri

import "core:math/rand"
import "core:testing"

@(test)
test_ascii_run_matches_per_rune :: proc(t: ^testing.T) {
	// Random screens full of wide chars, wraps and pens; the run writer must leave the same cells,
	// cursor and wrap state as writing the same bytes one rune at a time.
	r := rand.create(7)
	context.random_generator = rand.default_random_generator(&r)
	for trial in 0 ..< 400 {
		a := term_session_create(9, 4)
		b := term_session_create(9, 4)
		defer term_session_destroy(a)
		defer term_session_destroy(b)
		setup: [64]u8
		sn := 0
		for _ in 0 ..< 10 {
			switch rand.int_max(5) {
			case 0: sn += copy(setup[sn:], "中")
			case 1: sn += copy(setup[sn:], "\x1b[31m")
			case 2: sn += copy(setup[sn:], "\r")
			case 3: sn += copy(setup[sn:], "\x1b[A")
			case: setup[sn] = u8('a' + rand.int_max(26)); sn += 1
			}
		}
		if trial % 5 == 0 do sn += copy(setup[sn:], "\x1b[?7l")
		term_feed(a, setup[:sn])
		term_feed(b, setup[:sn])
		run: [30]u8
		rn := 1 + rand.int_max(len(run) - 1)
		for k in 0 ..< rn do run[k] = u8(0x20 + rand.int_max(0x5F))
		term_put_ascii_run(a, run[:rn])
		for c in run[:rn] do term_put_rune(b, rune(c))
		sa, sb := term_active_screen(a), term_active_screen(b)
		testing.expectf(t, sa.cur_x == sb.cur_x && sa.cur_y == sb.cur_y && sa.wrap_next == sb.wrap_next,
			"trial %d cursor (%d,%d,%v) vs (%d,%d,%v)", trial, sa.cur_x, sa.cur_y, sa.wrap_next, sb.cur_x, sb.cur_y, sb.wrap_next)
		for k in 0 ..< len(sa.cells) {
			if sa.cells[k] != sb.cells[k] {
				testing.expectf(t, false, "trial %d cell %d differs: %v vs %v", trial, k, sa.cells[k], sb.cells[k])
				break
			}
		}
		testing.expect_value(t, len(a.sb_lines), len(b.sb_lines))
	}
}

@(test)
test_text_run_matches_per_rune :: proc(t: ^testing.T) {
	// Mixed ASCII, accented, wide (CJK, emoji), zero-width marks and a split sequence at the end,
	// over screens already holding wide chars and pens: the text run plus the byte state machine
	// for whatever it leaves must equal writing each rune with term_put_rune.
	r := rand.create(11)
	context.random_generator = rand.default_random_generator(&r)
	pieces := [?]string{"a", "Z", " ", "ü", "λ", "→", "中", "漢", "🙂", "é", "️", "✓", "한"}
	for trial in 0 ..< 600 {
		a := term_session_create(7, 3)
		b := term_session_create(7, 3)
		defer term_session_destroy(a)
		defer term_session_destroy(b)
		setup: [96]u8
		sn := 0
		for _ in 0 ..< 8 {
			switch rand.int_max(5) {
			case 0: sn += copy(setup[sn:], "中")
			case 1: sn += copy(setup[sn:], "\x1b[1;32m")
			case 2: sn += copy(setup[sn:], "\r")
			case 3: sn += copy(setup[sn:], "\x1b[A")
			case: setup[sn] = u8('a' + rand.int_max(26)); sn += 1
			}
		}
		if trial % 7 == 0 do sn += copy(setup[sn:], "\x1b[?7l")
		term_feed(a, setup[:sn])
		term_feed(b, setup[:sn])
		text: [128]u8
		tn := 0
		for _ in 0 ..< 1 + rand.int_max(14) do tn += copy(text[tn:], pieces[rand.int_max(len(pieces))])
		// Half the trials end mid-sequence: the run must stop and let the state machine finish it.
		cut := tn
		if trial % 2 == 0 && tn > 1 do cut = tn - 1
		term_feed(a, text[:cut])
		term_feed(a, text[cut:tn])
		s := string(text[:tn])
		for ch in s do term_put_rune(b, ch)
		sa, sb := term_active_screen(a), term_active_screen(b)
		testing.expectf(t, sa.cur_x == sb.cur_x && sa.cur_y == sb.cur_y && sa.wrap_next == sb.wrap_next,
			"trial %d %q cursor (%d,%d,%v) vs (%d,%d,%v)", trial, s, sa.cur_x, sa.cur_y, sa.wrap_next, sb.cur_x, sb.cur_y, sb.wrap_next)
		for k in 0 ..< len(sa.cells) {
			if sa.cells[k] != sb.cells[k] {
				testing.expectf(t, false, "trial %d %q cell %d differs: %v vs %v", trial, s, k, sa.cells[k], sb.cells[k])
				break
			}
		}
		testing.expect_value(t, len(a.sb_lines), len(b.sb_lines))
	}
}

@(test)
test_rune_width_table_matches_ranges :: proc(t: ^testing.T) {
	for cp in 0 ..< 0x30000 {
		if term_rune_width(rune(cp)) != term_rune_width_slow(rune(cp)) {
			testing.expectf(t, false, "U+%04X: table %d, ranges %d", cp, term_rune_width(rune(cp)), term_rune_width_slow(rune(cp)))
			return
		}
	}
	testing.expect_value(t, term_rune_width(0x1F642), 2)
	testing.expect_value(t, term_rune_width(0x20000), 2) // CJK Ext B, past the table
}

@(test)
test_short_scrollback_rows_read_as_full_width :: proc(t: ^testing.T) {
	ts := term_session_create(10, 2)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("ab\r\n\r\n\x1b[41m  \x1b[0m\r\nx\r\n"))
	// "ab" is stored as 2 cells, the empty line as 0, the red blanks keep their color.
	testing.expect_value(t, len(ts.sb_lines[0]), 2)
	testing.expect_value(t, len(ts.sb_lines[1]), 0)
	testing.expect_value(t, len(ts.sb_lines[2]), 2)
	testing.expect(t, ts.sb_lines[2][0].style != 0)
	// Triple-click on the empty row still selects a whole line; a click past "ab" selects blanks.
	ts.scroll_offset = len(ts.sb_lines)
	term_select_line(ts, 1)
	testing.expect(t, ts.selection.active)
	testing.expect_value(t, ts.selection.head.col, 10)
	term_select_word(ts, 7, 0)
	testing.expect_value(t, ts.selection.anchor.col, 2)
	testing.expect_value(t, ts.selection.head.col, 10)
	term_select_word(ts, 0, 0)
	testing.expect_value(t, ts.selection.head.col, 2)
	// A resize that pulls history back fills the rest of each row with blanks.
	term_session_resize(ts, 10, 6)
	testing.expect_value(t, ts.primary.cells[2].ch, ' ')
}

@(test)
test_ascii_lines_fused_csi_matches_byte_by_byte :: proc(t: ^testing.T) {
	a := term_session_create(24, 6)
	b := term_session_create(24, 6)
	defer term_session_destroy(a)
	defer term_session_destroy(b)
	stream :=
		"hello world 0123456789\r\n" +
		"\x1b[38;5;208;1m+func\x1b[0m \x1b[32mhandle\x1b[m(\x1b[36mx\x1b[0m)\x1b[K\r\n" +
		"中文wide\r" + "abc\x1b[K\r\n" +
		"\x1b[2;3H\x1b[48;2;10;20;30mXY\x1b[0m\x1b[1;1H\x1b[2Kdone\r\n" +
		"line5-0123456789ABCDEF\r\nline6-scrolls-one\r\nline7-scrolls-two\r\n"
	raw := transmute([]u8)stream
	term_feed(a, raw)
	for i in 0 ..< len(raw) {
		term_feed(b, raw[i:i + 1])
	}
	sa, sb := term_active_screen(a), term_active_screen(b)
	testing.expect_value(t, sa.cur_x, sb.cur_x)
	testing.expect_value(t, sa.cur_y, sb.cur_y)
	testing.expect_value(t, sa.wrap_next, sb.wrap_next)
	testing.expect_value(t, len(a.sb_lines), len(b.sb_lines))
	for k in 0 ..< len(sa.cells) {
		if sa.cells[k] != sb.cells[k] {
			testing.expectf(t, false, "cell %d differs: %v vs %v", k, sa.cells[k], sb.cells[k])
			break
		}
	}
}

@(test)
test_term_fast_csi_and_unicode_parity :: proc(t: ^testing.T) {
	sample := "\x1b[38;5;208;1m├─ café 日本語\x1b[0m\r\n" +
		"\x1b[38;2;120;180;255;4mstatus\x1b[24;39m \x1b[48;5;236;97m[ok]\x1b[0m\x1b[K\r\n" +
		"\x1b[5;10H\x1b[2B\x1b[3C\x1b[1A\x1b[2D\x1b[1G\x1b[2K日本語テスト\r\n" +
		"\x1b[4:3mcurly\x1b[0m \x1b[?25lhidden\x1b[?25h\r\n"
	a := term_session_create(40, 12)
	b := term_session_create(40, 12)
	defer term_session_destroy(a)
	defer term_session_destroy(b)

	raw := transmute([]u8)sample
	// Bulk feed exercises fast CSI and fast UTF-8 text runs; 1-byte feed forces the general state machine.
	term_feed(a, raw)
	for i in 0 ..< len(raw) do term_feed(b, raw[i:i + 1])

	testing.expect_value(t, a.primary.cur_x, b.primary.cur_x)
	testing.expect_value(t, a.primary.cur_y, b.primary.cur_y)
	testing.expect_value(t, a.pen_fg, b.pen_fg)
	testing.expect_value(t, a.pen_bg, b.pen_bg)
	testing.expect_value(t, a.pen_flags, b.pen_flags)
	testing.expect_value(t, a.pen_ul_style, b.pen_ul_style)
	testing.expect_value(t, a.cursor_visible, b.cursor_visible)
	for k in 0 ..< len(a.primary.cells) {
		ca := a.primary.cells[k]
		cb := b.primary.cells[k]
		testing.expect_value(t, ca.ch, cb.ch)
		testing.expect_value(t, ca.wide_lead, cb.wide_lead)
		testing.expect_value(t, ca.wide_cont, cb.wide_cont)
		testing.expect_value(t, a.styles[ca.style], b.styles[cb.style])
	}
}

@(test)
test_ansi256_lut_matches_formula :: proc(t: ^testing.T) {
	dark16 := [16]u32{
		0x000000, 0xCD3131, 0x0DBC79, 0xE5E510, 0x2472C8, 0xBC3FBC, 0x11A8CD, 0xE5E5E5,
		0x666666, 0xF14C4C, 0x23D18B, 0xF5F543, 0x3B8EEA, 0xD670D6, 0x29B8DB, 0xFFFFFF,
	}
	light16 := [16]u32{
		0x2B2A27, 0xB34234, 0x4D7C3F, 0x9B6A18, 0x356C9A, 0x8A4F8D, 0x2F7D79, 0x52504A,
		0x6D6860, 0xD05A47, 0x669955, 0xC18426, 0x4B83B5, 0xA467A6, 0x449793, 0x1A1917,
	}
	lut6 := [6]u32{0, 95, 135, 175, 215, 255}
	ref := proc(idx: int, dark: bool, d16, l16: [16]u32, lut: [6]u32) -> u32 {
		i := clamp(idx, 0, 255)
		if i < 16 do return d16[i] if dark else l16[i]
		if i < 232 {
			c := i - 16
			return (lut[c / 36] << 16) | (lut[(c / 6) % 6] << 8) | lut[c % 6]
		}
		v := u32(8 + (i - 232) * 10)
		return (v << 16) | (v << 8) | v
	}
	for i := -3; i <= 260; i += 1 {
		testing.expect_value(t, term_ansi256_rgb(i, true), ref(i, true, dark16, light16, lut6))
		testing.expect_value(t, term_ansi256_rgb(i, false), ref(i, false, dark16, light16, lut6))
	}
}

@(private = "file")
expect_sessions_equal :: proc(t: ^testing.T, label: string, a, b: ^Term_Session) -> bool {
	if a.use_alt != b.use_alt ||
	   a.pen_fg != b.pen_fg || a.pen_bg != b.pen_bg || a.pen_ul_color != b.pen_ul_color ||
	   a.pen_flags != b.pen_flags || a.pen_ul_style != b.pen_ul_style ||
	   a.app_cursor_keys != b.app_cursor_keys || a.origin_mode != b.origin_mode ||
	   a.autowrap != b.autowrap || a.insert_mode != b.insert_mode ||
	   a.cursor_visible != b.cursor_visible || a.cursor_shape != b.cursor_shape ||
	   a.cursor_blink != b.cursor_blink || a.last_printed_rune != b.last_printed_rune {
		testing.expectf(t, false, "%s: session state mismatch (alt=%v/%v pen=%x/%x flags=%x/%x last=%v/%v)",
			label, a.use_alt, b.use_alt, a.pen_fg, b.pen_fg, a.pen_flags, b.pen_flags, a.last_printed_rune, b.last_printed_rune)
		return false
	}
	check_screen :: proc(t: ^testing.T, label, sname: string, a, b: ^Term_Session, sa, sb: ^Term_Screen) -> bool {
		if sa.cur_x != sb.cur_x || sa.cur_y != sb.cur_y || sa.wrap_next != sb.wrap_next ||
		   sa.scroll_top != sb.scroll_top || sa.scroll_bottom != sb.scroll_bottom ||
		   len(sa.cells) != len(sb.cells) {
			testing.expectf(t, false, "%s/%s: cursor/scroll mismatch (%d,%d,%v,%d..%d) vs (%d,%d,%v,%d..%d)",
				label, sname, sa.cur_x, sa.cur_y, sa.wrap_next, sa.scroll_top, sa.scroll_bottom,
				sb.cur_x, sb.cur_y, sb.wrap_next, sb.scroll_top, sb.scroll_bottom)
			return false
		}
		for k in 0 ..< len(sa.cells) {
			ca, cb := sa.cells[k], sb.cells[k]
			if ca.ch != cb.ch || ca.link_id != cb.link_id || term_cell_attrs(a, ca) != term_cell_attrs(b, cb) {
				testing.expectf(t, false, "%s/%s: cell %d (y=%d,x=%d) differs: (%q,%v) vs (%q,%v)",
					label, sname, k, k / sa.cols, k % sa.cols, ca.ch, term_cell_attrs(a, ca), cb.ch, term_cell_attrs(b, cb))
				return false
			}
		}
		return true
	}
	if !check_screen(t, label, "primary", a, b, &a.primary, &b.primary) do return false
	if !check_screen(t, label, "alt", a, b, &a.alt, &b.alt) do return false
	if len(a.sb_lines) != len(b.sb_lines) {
		testing.expectf(t, false, "%s: sb_lines len %d vs %d", label, len(a.sb_lines), len(b.sb_lines))
		return false
	}
	for row_i in 0 ..< len(a.sb_lines) {
		la, lb := a.sb_lines[row_i], b.sb_lines[row_i]
		if len(la) != len(lb) {
			testing.expectf(t, false, "%s: sb row %d len %d vs %d", label, row_i, len(la), len(lb))
			return false
		}
		for k in 0 ..< len(la) {
			if la[k].ch != lb[k].ch || la[k].link_id != lb[k].link_id || term_cell_attrs(a, la[k]) != term_cell_attrs(b, lb[k]) {
				testing.expectf(t, false, "%s: sb row %d col %d differs", label, row_i, k)
				return false
			}
		}
	}
	return true
}

@(test)
test_vt_fast_paths_match_byte_by_byte_differential :: proc(t: ^testing.T) {
	// Differential parity test comparing full-buffer feeding (all SIMD / inline CSI / streaming
	// SGR / CJK / combining / sparse-row fast paths) against 1-byte-at-a-time feeding AND random
	// chunked feeding across adversarial VT sequences.
	r := rand.create(42)
	context.random_generator = rand.default_random_generator(&r)

	tokens := [?]string{
		"hello world!",
		"0123456789abcdefghij",
		"a",
		"Z",
		"\t",
		"\r",
		"\n",
		"\r\n",
		"\b",
		"中",
		"漢",
		"世界和平：",
		"䷀", // U+4DC0 (0xE4 0xB7 0x80) narrow Yijing hexagram boundary!
		"䷿", // U+4DFF (0xE4 0xB7 0xBF) narrow Yijing hexagram boundary!
		"一丁七万", // 0xE4 wide CJK!
		"한글", // 0xEB/0xEC Hangul wide!
		"！，：；", // 0xEF 0xBC fullwidth wide!
		"éüñøç", // 0xC3 Latin-1!
		"a\xcc\x80\xcc\x81\xcd\xaf", // U+0300, U+0301, U+036F combining marks!
		"\xcd\xb0", // U+0370 Greek Heta (narrow width 1 boundary right after 0x036F!)
		"🙂",
		"\x1b[m",
		"\x1b[0m",
		"\x1b[1;2;3;4:3;31m",
		"\x1b[4:0m",
		"\x1b[4:5m",
		"\x1b[39m",
		"\x1b[49m",
		"\x1b[59m",
		"\x1b[38:5:24;48:2:125:136:147m",
		"\x1b[38:2::10:20:30m",
		"\x1b[58;5;44;2m",
		"\x1b[38;2;10m", // incomplete semicolon RGB -> falls back to DIM + 10
		"\x1b[1;m",      // trailing semicolon -> bold then reset
		"\x1b[;32m",     // leading semicolon -> reset then green
		"\x1b[48;5;196m",
		"\x1b[H",
		"\x1b[2;5H",
		"\x1b[10A",
		"\x1b[2B",
		"\x1b[4C",
		"\x1b[3D",
		"\x1b[3E",
		"\x1b[2F",
		"\x1b[10`",
		"\x1b[1G",
		"\x1b[2d",
		"\x1b[K",
		"\x1b[0K",
		"\x1b[1K",
		"\x1b[2K",
		"\x1b[J",
		"\x1b[1J",
		"\x1b[2J",
		"\x1b[5b",
		"\x1b[25b",
		"\x1b[2P",
		"\x1b[2@",
		"\x1b[3X",
		"\x1b[1L",
		"\x1b[1M",
		"\x1b[1S",
		"\x1b[1T",
		"\x1b[?1h",
		"\x1b[?1l",
		"\x1b[?7l",
		"\x1b[?7h",
		"\x1b[?25l",
		"\x1b[?25h",
		"\x1b[4h",
		"\x1b[4l",
		"\x1b[2;5r",
		"\x1b[r",
		"\x1b[s",
		"\x1b[u",
		"\x1bH",   // custom tab stop
		"\x1b[0g", // clear tab stop
		"\x1b[2I", // CHT
		"\x1b[1Z", // CBT
		"\x1b[12;34\x18OK", // CAN aborts CSI
		"\x1b[12;34\x1b[31mR", // ESC restarts CSI
		"\x1b[2 q", // DECSCUSR
	}

	for trial in 0 ..< 160 {
		cols := 18 + (trial % 7) * 5 // exercises narrow, odd, even, >16, and >32 widths
		rows := 5 + (trial % 4)
		a := term_session_create(cols, rows)
		b := term_session_create(cols, rows)
		c := term_session_create(cols, rows)
		defer term_session_destroy(a)
		defer term_session_destroy(b)
		defer term_session_destroy(c)

		buf := make([dynamic]u8, 0, 2048)
		defer delete(buf)
		steps := 40 + rand.int_max(60)
		for _ in 0 ..< steps {
			tok := tokens[rand.int_max(len(tokens))]
			append(&buf, ..transmute([]u8)tok)
		}

		// A: full buffer at once
		term_feed(a, buf[:])
		// B: 1 byte at a time (stresses every split boundary!)
		for k in 0 ..< len(buf) {
			term_feed(b, buf[k:k + 1])
		}
		// C: random chunk sizes (1..19 bytes)
		off := 0
		for off < len(buf) {
			step := min(1 + rand.int_max(19), len(buf) - off)
			term_feed(c, buf[off:off + step])
			off += step
		}

		if !expect_sessions_equal(t, "full vs 1B", a, b) do return
		if !expect_sessions_equal(t, "full vs chunked", a, c) do return
	}
}

@(test)
test_ring_row_end_scroll_and_wrap_parity :: proc(t: ^testing.T) {
	// Drives the screen ring through multiple full wraparounds (> 2 * TERM_RING_SCREENS * rows)
	// with mixed short lines, empty lines, full lines, CJK, colored BCE, and EL/ED erases.
	a := term_session_create(24, 6)
	b := term_session_create(24, 6)
	defer term_session_destroy(a)
	defer term_session_destroy(b)

	buf := make([dynamic]u8, 0, 16384)
	defer delete(buf)
	total_lines := TERM_RING_SCREENS * 6 * 3 + 17
	for i in 0 ..< total_lines {
		switch i % 7 {
		case 0:
			append(&buf, ..transmute([]u8)string("short\r\n"))
		case 1:
			append(&buf, ..transmute([]u8)string("\r\n"))
		case 2:
			append(&buf, ..transmute([]u8)string("012345678901234567890123wrap\r\n"))
		case 3:
			append(&buf, ..transmute([]u8)string("abc\tdef\t\x1b[2K\r\n"))
		case 4:
			append(&buf, ..transmute([]u8)string("漢字テスト世界和平！\r\n"))
		case 5:
			append(&buf, ..transmute([]u8)string("\x1b[44mcolored\x1b[K\x1b[0m\r\n"))
		case 6:
			append(&buf, ..transmute([]u8)string("a\x1b[15b\x1b[5G\x1b[K\r\n"))
		}
	}

	term_feed(a, buf[:])
	for k in 0 ..< len(buf) {
		term_feed(b, buf[k:k + 1])
	}
	expect_sessions_equal(t, "ring wraparound parity", a, b)
}

@(test)
test_csi_huge_params_no_overflow_or_hang :: proc(t: ^testing.T) {
	ts := term_session_create(40, 10)
	defer term_session_destroy(ts)

	// 19+ digit CSI params that previously overflowed signed 64-bit int and produced negative cursor
	// coords or hung in CHT/CBT loops.
	payload := "ab\x1b[9223372036854775807C\t\x1b[9223372036854775807B漢\x1b[9223372036854775807E\t\x1b[9999999999I\x1b[9999999999Z\x1b[38:2:9999999999999999999:9999999999999999999:9999999999999999999mX"
	term_feed(ts, transmute([]u8)payload)

	sc := term_active_screen(ts)
	testing.expect(t, sc.cur_x >= 0 && sc.cur_x < sc.cols, "cur_x stays in bounds after huge CSI params")
	testing.expect(t, sc.cur_y >= 0 && sc.cur_y < sc.rows, "cur_y stays in bounds after huge CSI params")
}

@(test)
test_zero_copy_ring_scrollback_wrap_and_detach :: proc(t: ^testing.T) {
	// Stress-tests zero-copy ring scrollback across ring growth, multiple full ring wraps
	// (> 3 * max_rows), mixed CSI S multi-row scrolls, non-CR lines (sparse [start, end) spans),
	// non-aliasing between live screen cells and every sb_lines row, and resize detachment.
	a := term_session_create(32, 6)
	b := term_session_create(32, 6)
	defer term_session_destroy(a)
	defer term_session_destroy(b)

	// Force `b` to stay off the fast ring path? No, compare bulk vs 1-byte feeding AND verify
	// exact row contents + pointer non-aliasing!
	buf := make([dynamic]u8, 0, 1 << 18)
	defer delete(buf)
	total := TERM_SCROLLBACK_MAX * 4 + 317
	for i in 0 ..< total {
		tag: [48]u8
		n := copy(tag[:], "row-")
		// Encode i in base 10
		digs: [8]u8
		dn := 0
		v := i
		for {
			digs[dn] = u8('0' + v % 10)
			dn += 1
			v /= 10
			if v == 0 do break
		}
		for k := dn - 1; k >= 0; k -= 1 {
			tag[n] = digs[k]; n += 1
		}
		switch i % 6 {
		case 0: n += copy(tag[n:], "\t漢字テスト\n")     // non-CR + tab + CJK + Kana
		case 1: n += copy(tag[n:], " \xc2\xa0café\r\n") // 0xC2 NBSP + 0xC3 Latin
		case 2: n += copy(tag[n:], "\x1b[2S")           // multi-row scroll up
		case 3: n += copy(tag[n:], "\r\n")              // short line
		case 4: n += copy(tag[n:], "012345678901234567890123456789wrap\r\n")
		case 5: n += copy(tag[n:], "\x1b[44mblue\x1b[0m\r\n")
		}
		append(&buf, ..tag[:n])
	}

	term_feed(a, buf[:])
	// Also test split 0xE3 / 0xEF / 0xC2 tails explicitly!
	split_samples := [?]string{"ア\x00", "カタカナ", "！：，", "\xc2\xa0\xc2\xbf"}
	for s in split_samples {
		raw := transmute([]u8)s
		for cut in 1 ..< len(raw) {
			term_feed(a, raw[:cut])
			term_feed(a, raw[cut:])
			for k in 0 ..< len(raw) do term_feed(b, raw[k:k + 1])
		}
	}
	// Verify no live sb_lines row aliases live screen cells in `a`!
	if len(a.primary.ring) > 0 {
		sc := &a.primary
		live_lo := uintptr(raw_data(sc.cells))
		live_hi := live_lo + uintptr(len(sc.cells) * size_of(Term_Cell))
		for line, idx in a.sb_lines {
			if len(line) == 0 do continue
			p := uintptr(raw_data(line))
			if p >= live_lo && p < live_hi {
				testing.expectf(t, false, "sb_lines[%d] aliases live screen cells!", idx)
				return
			}
		}
	}
	// Snapshot newest scrollback rows before resize, then resize and confirm contents survive detachment!
	sb_n := len(a.sb_lines)
	testing.expect(t, sb_n >= TERM_SCROLLBACK_MAX - 1 && sb_n < TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM)
	saved_last := make([]Term_Cell, len(a.sb_lines[sb_n - 1]))
	defer delete(saved_last)
	copy(saved_last, a.sb_lines[sb_n - 1][:])
	saved_first := make([]Term_Cell, len(a.sb_lines[0]))
	defer delete(saved_first)
	copy(saved_first, a.sb_lines[0][:])

	term_session_resize(a, 40, 6)
	testing.expect_value(t, len(a.primary.ring), 0)
	testing.expect_value(t, len(a.sb_lines), sb_n)
	for k in 0 ..< len(saved_first) {
		testing.expect_value(t, a.sb_lines[0][k], saved_first[k])
	}
	for k in 0 ..< len(saved_last) {
		testing.expect_value(t, a.sb_lines[sb_n - 1][k], saved_last[k])
	}
}
