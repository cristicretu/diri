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
