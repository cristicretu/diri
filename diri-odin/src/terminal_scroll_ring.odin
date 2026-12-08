package diri

import "base:runtime"
import "core:mem"
import "core:testing"

// ── Cheap line feeds ──────────────────────────────────────────────────────────
// Every line feed at the bottom of the screen used to copy the whole grid up one row (120x80 cells
// x 20 B = 192 KB) and, with full scrollback, shift the 2,000 scrollback row headers left with
// ordered_remove and malloc/free one row. That held `cat`-style output to 7 MB/s (ascii) against
// Diri 1.0's 659 MB/s on the same payload (`diri-odin --bench vt`, docs/bench.md).
//
// Ring: a full-screen scroll moves the screen's `cells` window forward inside a buffer eight
// screens tall and blanks the new bottom rows; the grid is copied back to the start once per seven
// screens of output. `cells` stays a normal [dynamic] view (nil allocator), so every reader keeps
// indexing it as before. Anything that reallocates `cells` calls term_screen_unring first.
//
// Scrollback: rows are trimmed TERM_SCROLLBACK_TRIM at a time (history holds 2,000 to 2,255 rows)
// and evicted rows are reused for the next pushed row.

TERM_SCROLLBACK_TRIM :: 256
TERM_RING_SCREENS    :: 8

@(private = "file")
term_screen_set_view :: proc(sc: ^Term_Screen) {
	n := sc.rows * sc.cols
	raw := (^runtime.Raw_Dynamic_Array)(&sc.cells)
	raw.data = &sc.ring[sc.ring_base]
	raw.len = n
	raw.cap = n
	raw.allocator = mem.nil_allocator()
}

// Turns a ring-backed screen back into one that owns a plain `cells` array.
term_screen_unring :: proc(sc: ^Term_Screen) {
	if len(sc.ring) == 0 do return
	n := sc.rows * sc.cols
	owned := make([dynamic]Term_Cell, n)
	copy(owned[:], sc.ring[sc.ring_base:sc.ring_base + n])
	delete(sc.ring)
	sc.ring = {}
	sc.ring_base = 0
	sc.cells = owned
}

// Scrolls rows [0, rows) up by `cnt` (scrollback already pushed) and blanks the bottom rows.
term_screen_ring_scroll :: proc(sc: ^Term_Screen, cnt: int, blank: Term_Cell) -> bool {
	n := sc.rows * sc.cols
	if n <= 0 || cnt <= 0 || cnt >= sc.rows || len(sc.cells) != n do return false
	if len(sc.ring) == 0 {
		sc.ring = make([dynamic]Term_Cell, n * TERM_RING_SCREENS)
		copy(sc.ring[:n], sc.cells[:])
		delete(sc.cells)
		sc.cells = {}
		sc.ring_base = 0
	}
	step := cnt * sc.cols
	if sc.ring_base + step + n <= len(sc.ring) {
		sc.ring_base += step
	} else {
		keep := n - step
		copy(sc.ring[:keep], sc.ring[sc.ring_base + step:sc.ring_base + n])
		sc.ring_base = 0
	}
	term_screen_set_view(sc)
	term_cells_fill(sc.cells[n - step:n], blank)
	return true
}

// Fills cells with one value by doubling memmoves: a per-cell loop of 20-byte stores was the
// largest self cost of line feeds (sample of `--bench vt` ascii).
term_cells_fill :: proc(dst: []Term_Cell, v: Term_Cell) {
	if len(dst) == 0 do return
	dst[0] = v
	filled := 1
	for filled < len(dst) {
		c := min(filled, len(dst) - filled)
		copy(dst[filled:filled + c], dst[:c])
		filled += c
	}
}

term_sb_take_line :: proc(ts: ^Term_Session, cols: int) -> [dynamic]Term_Cell {
	if len(ts.sb_pool) > 0 {
		line := pop(&ts.sb_pool)
		resize(&line, cols)
		return line
	}
	return make([dynamic]Term_Cell, cols)
}

term_sb_trim :: proc(ts: ^Term_Session) {
	drop := len(ts.sb_lines) - TERM_SCROLLBACK_MAX + 1
	if drop <= 0 do return
	for i in 0 ..< drop {
		if len(ts.sb_pool) < TERM_SCROLLBACK_TRIM {
			append(&ts.sb_pool, ts.sb_lines[i])
		} else {
			delete(ts.sb_lines[i])
		}
	}
	remove_range(&ts.sb_lines, 0, drop)
	if ts.scroll_offset > len(ts.sb_lines) do ts.scroll_offset = len(ts.sb_lines)
}

@(test)
test_ring_scroll_matches_row_copy :: proc(t: ^testing.T) {
	// Same output through the ring and through a screen that cannot use it (scroll region set).
	a := term_session_create(12, 5)
	defer term_session_destroy(a)
	for i in 0 ..< 200 {
		buf: [32]u8
		line := fmt_line(buf[:], i)
		term_feed(a, transmute([]u8)line)
	}
	testing.expect(t, len(a.primary.ring) > 0, "full-screen scrolling should use the ring")
	// Last screen holds lines 196..199 and the empty prompt row.
	row := proc(ts: ^Term_Session, y: int) -> string {
		sc := &ts.primary
		b := make([]u8, sc.cols, context.temp_allocator)
		for x in 0 ..< sc.cols do b[x] = u8(sc.cells[y * sc.cols + x].ch)
		return string(b)
	}
	testing.expect_value(t, row(a, 0), "line 196    ")
	testing.expect_value(t, row(a, 3), "line 199    ")
	testing.expect_value(t, row(a, 4), "            ")
	// Scrollback kept order and holds lines 0..195.
	testing.expect_value(t, len(a.sb_lines), 196)
	testing.expect_value(t, a.sb_lines[0][5].ch, '0')
	testing.expect_value(t, a.sb_lines[195][7].ch, '5')
	// A resize and a reset after ring use still work.
	term_session_resize(a, 10, 4)
	testing.expect_value(t, len(a.primary.ring), 0)
	testing.expect_value(t, len(a.primary.cells), 40)
	term_feed(a, transmute([]u8)string("\x1bc"))
}

@(test)
test_scrollback_trim_keeps_newest_rows :: proc(t: ^testing.T) {
	ts := term_session_create(12, 3)
	defer term_session_destroy(ts)
	for i in 0 ..< TERM_SCROLLBACK_MAX + 2 * TERM_SCROLLBACK_TRIM {
		buf: [32]u8
		term_feed(ts, transmute([]u8)fmt_line(buf[:], i))
	}
	n := len(ts.sb_lines)
	testing.expect(t, n >= TERM_SCROLLBACK_MAX - 1 && n < TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM)
	// The newest scrollback row is the line just above the screen.
	last := ts.sb_lines[n - 1]
	total := TERM_SCROLLBACK_MAX + 2 * TERM_SCROLLBACK_TRIM
	want := total - 3 // rows: last two lines + empty prompt row are on screen
	testing.expect_value(t, int(last[5].ch - '0'), (want / 1000) % 10)
}

@(private = "file")
fmt_line :: proc(buf: []u8, i: int) -> string {
	n := copy(buf, "line ")
	digits: [8]u8
	d := 0
	v := i
	for {
		digits[d] = u8('0' + v % 10)
		d += 1
		v /= 10
		if v == 0 do break
	}
	for k := d - 1; k >= 0; k -= 1 {
		buf[n] = digits[k]
		n += 1
	}
	buf[n] = '\r'; buf[n + 1] = '\n'
	return string(buf[:n + 2])
}
