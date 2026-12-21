package diri

import "core:strings"
import "core:testing"

@(private = "file")
THAI :: "Gemini คือตระกูลโมเดล ที่ ข้อมูล สำหรับ"

// Columns a terminal should give `s`: one per character that is not a combining mark.
@(private = "file")
columns_of :: proc(s: string) -> int {
	n := 0
	for r in s do if !term_is_mark(r) do n += 1
	return n
}

@(private = "file")
row_text :: proc(ts: ^Term_Session, y: int) -> string {
	return strings.trim_right_space(term_extract_screen_lines(ts, &ts.primary)[y])
}

@(test)
test_thai_marks_take_no_column_and_stay_on_their_letter :: proc(t: ^testing.T) {
	ts := term_session_create(80, 4, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string(THAI))
	testing.expect_value(t, ts.primary.cur_x, columns_of(THAI))
	testing.expect_value(t, row_text(ts, 0), THAI)
	// ตู is one cell: the letter and the vowel below it
	found := false
	for c in ts.primary.cells[:80] {
		buf: [4]u8
		if term_cell_text(ts, c.ch, &buf) == "กู" do found = true
	}
	testing.expect(t, found, "กู should be one cell")
}

@(test)
test_thai_line_that_fits_does_not_wrap :: proc(t: ^testing.T) {
	// The CLI measured this line as exactly as wide as the terminal; it must not spill onto the
	// next row (issue #1602: "Vert" / "ex").
	line := "ที่ข้อมูลสำหรับ"
	cols := columns_of(line)
	ts := term_session_create(cols, 3, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string(line))
	testing.expect_value(t, ts.primary.cur_y, 0)
	testing.expect(t, ts.primary.wrap_next, "cursor waits at the last column")
	testing.expect_value(t, row_text(ts, 0), line)
	// A mark printed with the wrap pending lands on the last cell, not the next row.
	term_feed(ts, transmute([]u8)string("\u0e48"))
	testing.expect_value(t, ts.primary.cur_y, 0)
	testing.expect_value(t, row_text(ts, 1), "")
}

@(test)
test_marks_byte_by_byte_match_one_read :: proc(t: ^testing.T) {
	text := "e\u0301 x\u0308\u0304 " + THAI + " 中\u0301"
	a := term_session_create(60, 3, true)
	defer term_session_destroy(a)
	b := term_session_create(60, 3, true)
	defer term_session_destroy(b)
	term_feed(a, transmute([]u8)string(text))
	for i in 0 ..< len(text) do term_feed(b, transmute([]u8)string(text[i:i + 1]))
	testing.expect_value(t, row_text(a, 0), text)
	testing.expect_value(t, row_text(b, 0), text)
	testing.expect_value(t, a.primary.cur_x, b.primary.cur_x)
}

@(test)
test_mark_with_nothing_before_it_is_dropped :: proc(t: ^testing.T) {
	ts := term_session_create(10, 2, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("\u0e35ab"))
	testing.expect_value(t, row_text(ts, 0), "ab")
	testing.expect_value(t, len(ts.clusters), 0)
}

@(test)
test_snapshot_keeps_marks_only_for_readers_that_ask :: proc(t: ^testing.T) {
	ts := term_session_create(40, 3, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string(THAI + "\r\nกู่"))

	full := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(ts, &full, TERM_MAX_HYPERLINKS, true)
	testing.expect_value(t, string(full[:4]), DTERM_SNAP_MAGIC_CLUSTERS)
	b := term_session_create(40, 3, true)
	defer term_session_destroy(b)
	testing.expect(t, dterm_snapshot_apply(b, full[:]))
	testing.expect_value(t, row_text(b, 0), THAI)
	testing.expect_value(t, row_text(b, 1), "กู่")
	testing.expect(t, dterm_snapshots_equal(ts, b))

	// Older apps and the saved file get DTS2: each character without its marks.
	old := make([dynamic]u8, context.temp_allocator)
	dterm_snapshot_encode(ts, &old)
	testing.expect_value(t, string(old[:4]), DTERM_SNAP_MAGIC)
	c := term_session_create(40, 3, true)
	defer term_session_destroy(c)
	testing.expect(t, dterm_snapshot_apply(c, old[:]))
	testing.expect_value(t, row_text(c, 1), "ก")
}

@(test)
test_thai_text_copies_and_selects_as_one_word :: proc(t: ^testing.T) {
	ts := term_session_create(40, 3, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("ab ข้อมูล cd"))
	testing.expect_value(t, term_word_at_cell(ts, 4, 0), "ข้อมูล")
}
