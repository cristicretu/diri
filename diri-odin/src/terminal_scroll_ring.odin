package diri

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:testing"

// ── Cheap line feeds & zero-copy ring scrollback ──────────────────────────────
// Every line feed at the bottom of the screen used to copy the whole grid up one row (120x80 cells
// x 20 B = 192 KB) and, with full scrollback, shift the 2,000 scrollback row headers left with
// ordered_remove and malloc/free one row. That held `cat`-style output to 7 MB/s (ascii) against
// Diri 1.0's 659 MB/s on the same payload (`diri-odin --bench vt`, docs/bench.md).
//
// Ring: a full-screen scroll moves the screen's `cells` window forward inside a contiguous cell
// ring and blanks only the dirty column span of the new bottom rows. `cells` stays a normal
// [dynamic] view (nil allocator), so every reader keeps indexing it as before. Anything that
// reallocates `cells` calls term_screen_unring first.
//
// Zero-copy scrollback: on the primary screen, the ring grows lazily from 4 screens up to
// TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM + 4*rows rows. Once a top row scrolls off screen,
// `sb_lines` records a trimmed [dynamic]Term_Cell view (nil allocator) pointing directly into
// `sc.ring` with zero cell copies and zero per-line allocations. When the ring eventually wraps
// back to row 0, only the surviving `rows - cnt` live screen rows are copied; the ring capacity
// guarantees live `sb_lines` rows never alias live screen rows. Before resize unrings the screen,
// `term_sb_detach_from_ring` materializes any ring-backed `sb_lines` rows into owned slices.
//
// Scrollback: rows are trimmed TERM_SCROLLBACK_TRIM at a time (history holds 2,000 to 2,255 rows).

TERM_SCROLLBACK_TRIM :: 256
TERM_RING_SCREENS    :: 4

// Per-ring-row inclusive/exclusive dirty column span [start, end) of cells that may differ from
// default blank (' ', style 0, link 0). Clean rows hold {0xFFFF, 0}.
Term_Ring_Span :: struct {
	start: u16,
	end:   u16,
}

TERM_RING_SPAN_CLEAN :: Term_Ring_Span{0xFFFF, 0}

@(private = "file")
term_screen_set_view :: #force_inline proc(sc: ^Term_Screen) #no_bounds_check {
	n := sc.rows * sc.cols
	raw := (^runtime.Raw_Dynamic_Array)(&sc.cells)
	raw.data = &sc.ring[sc.ring_base]
	raw.len = n
	raw.cap = n
	raw.allocator = mem.nil_allocator()
}

// Materializes any `ts.sb_lines` views that point into `sc.ring` into owned slices so `sc.ring`
// can be safely deleted (e.g. during resize).
term_sb_detach_from_ring :: proc(ts: ^Term_Session, sc: ^Term_Screen) {
	if ts == nil || len(sc.ring) == 0 || len(ts.sb_lines) == 0 do return
	lo := uintptr(raw_data(sc.ring))
	hi := lo + uintptr(len(sc.ring) * size_of(Term_Cell))
	for &line in ts.sb_lines {
		if len(line) == 0 do continue
		raw := (^runtime.Raw_Dynamic_Array)(&line)
		p := uintptr(raw.data)
		if p >= lo && p < hi {
			owned := make([dynamic]Term_Cell, len(line))
			copy(owned[:], line[:])
			line = owned
		}
	}
}

// Turns a ring-backed screen back into one that owns a plain `cells` array.
term_screen_unring :: proc(sc: ^Term_Screen) {
	if len(sc.ring) == 0 do return
	n := sc.rows * sc.cols
	owned := make([dynamic]Term_Cell, n)
	copy(owned[:], sc.ring[sc.ring_base:sc.ring_base + n])
	delete(sc.ring)
	delete(sc.ring_row_span)
	sc.ring = {}
	sc.ring_row_span = {}
	sc.ring_base = 0
	sc.ring_base_row = 0
	sc.cells = owned
}

term_screen_mark_row_range :: #force_inline proc(sc: ^Term_Screen, y, start_x, end_x: int) #no_bounds_check {
	if len(sc.ring_row_span) != 0 && end_x > start_x {
		r := sc.ring_base_row + y
		sp := sc.ring_row_span[r]
		sx := u16(start_x)
		ex := u16(end_x)
		if sx < sp.start do sp.start = sx
		if ex > sp.end do sp.end = ex
		sc.ring_row_span[r] = sp
	}
}

term_screen_mark_row_end :: #force_inline proc(sc: ^Term_Screen, y, end_x: int) #no_bounds_check {
	term_screen_mark_row_range(sc, y, 0, end_x)
}

term_screen_mark_all_dirty :: #force_inline proc(sc: ^Term_Screen) #no_bounds_check {
	if len(sc.ring_row_span) != 0 {
		sp := Term_Ring_Span{0, u16(sc.cols)}
		for y in 0 ..< sc.rows do sc.ring_row_span[sc.ring_base_row + y] = sp
	}
}

term_screen_mark_all_clean :: #force_inline proc(sc: ^Term_Screen) #no_bounds_check {
	if len(sc.ring_row_span) != 0 {
		for y in 0 ..< sc.rows do sc.ring_row_span[sc.ring_base_row + y] = TERM_RING_SPAN_CLEAN
	}
}

// Primary-screen full-screen scroll up by `cnt`: pushes evicted top rows as zero-copy views into
// `ts.sb_lines`, advances the ring window, and sparsely blanks only the dirty span of the new bottom rows.
term_screen_ring_scroll_primary :: #force_inline proc(ts: ^Term_Session, sc: ^Term_Screen, cnt: int, blank: Term_Cell) -> bool #no_bounds_check {
	cols := sc.cols
	rows := sc.rows
	n := rows * cols
	if n <= 0 || cnt <= 0 || cnt >= rows || len(sc.cells) != n do return false
	if len(sc.ring) == 0 {
		term_screen_ring_init(sc, n)
	}
	total_rows := len(sc.ring_row_span)
	if sc.ring_base_row + cnt + rows > total_rows {
		max_rows := TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM + 4 * rows
		if total_rows < max_rows {
			new_rows := min(max_rows, max(total_rows * 4, sc.ring_base_row + cnt + rows))
			term_screen_ring_grow(ts, sc, new_rows)
		}
	}

	// Push top `cnt` rows as zero-copy views pointing directly into `sc.ring`.
	ring_data := raw_data(sc.ring)
	for k in 0 ..< cnt {
		r := sc.ring_base_row + k
		sp := sc.ring_row_span[r]
		lim := min(int(sp.end), cols)
		row_off := r * cols
		trimmed := 0
		if lim > 0 {
			trimmed = term_cells_trimmed_len(sc.ring[row_off : row_off + lim])
		}
		line: [dynamic]Term_Cell
		if trimmed > 0 {
			raw_l := (^runtime.Raw_Dynamic_Array)(&line)
			raw_l.data = &ring_data[row_off]
			raw_l.len = trimmed
			raw_l.cap = trimmed
			raw_l.allocator = mem.nil_allocator()
		}
		if len(ts.sb_lines) >= TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM do term_sb_trim(ts)
		if len(ts.sb_lines) < cap(ts.sb_lines) {
			raw_sb := (^runtime.Raw_Dynamic_Array)(&ts.sb_lines)
			(([^][dynamic]Term_Cell)(raw_sb.data))[raw_sb.len] = line
			raw_sb.len += 1
		} else {
			append(&ts.sb_lines, line)
		}
		if ts.scroll_offset > 0 {
			ts.scroll_offset = min(ts.scroll_offset + 1, len(ts.sb_lines))
		}
	}

	step := cnt * cols
	if sc.ring_base + step + n <= len(sc.ring) {
		sc.ring_base += step
		sc.ring_base_row += cnt
	} else {
		if len(ts.sb_lines) >= TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM do term_sb_trim(ts)
		term_screen_ring_wrap(sc, n, step, cnt)
	}
	term_screen_set_view(sc)

	is_default_blank := (transmute(u64)blank) == (transmute(u64)Term_Cell{ch = ' '})
	if is_default_blank {
		base_r := sc.ring_base_row + rows - cnt
		for k in 0 ..< cnt {
			r := base_r + k
			sp := sc.ring_row_span[r]
			if sp.end > sp.start {
				s := int(sp.start)
				e := min(int(sp.end), cols)
				if e > s do term_cells_fill(sc.ring[r * cols + s : r * cols + e], blank)
				sc.ring_row_span[r] = TERM_RING_SPAN_CLEAN
			}
		}
	} else {
		term_cells_fill(sc.cells[n - step : n], blank)
		sp := Term_Ring_Span{0, u16(cols)}
		base_r := sc.ring_base_row + rows - cnt
		for k in 0 ..< cnt do sc.ring_row_span[base_r + k] = sp
	}
	return true
}

// Scrolls rows [0, rows) up by `cnt` without scrollback (alternate screen) and blanks the bottom rows.
term_screen_ring_scroll :: #force_inline proc(sc: ^Term_Screen, cnt: int, blank: Term_Cell) -> bool #no_bounds_check {
	n := sc.rows * sc.cols
	if n <= 0 || cnt <= 0 || cnt >= sc.rows || len(sc.cells) != n do return false
	if len(sc.ring) == 0 {
		term_screen_ring_init(sc, n)
	}
	step := cnt * sc.cols
	if sc.ring_base + step + n <= len(sc.ring) {
		sc.ring_base += step
		sc.ring_base_row += cnt
	} else {
		term_screen_ring_wrap(sc, n, step, cnt)
	}
	term_screen_set_view(sc)
	is_default_blank := (transmute(u64)blank) == (transmute(u64)Term_Cell{ch = ' '})
	if is_default_blank && len(sc.ring_row_span) != 0 {
		cols := sc.cols
		base_r := sc.ring_base_row + sc.rows - cnt
		for k in 0 ..< cnt {
			r := base_r + k
			sp := sc.ring_row_span[r]
			if sp.end > sp.start {
				s := int(sp.start)
				e := min(int(sp.end), cols)
				if e > s do term_cells_fill(sc.ring[r * cols + s : r * cols + e], blank)
				sc.ring_row_span[r] = TERM_RING_SPAN_CLEAN
			}
		}
	} else {
		term_cells_fill(sc.cells[n - step:n], blank)
		if len(sc.ring_row_span) != 0 {
			sp := TERM_RING_SPAN_CLEAN if is_default_blank else Term_Ring_Span{0, u16(sc.cols)}
			base_r := sc.ring_base_row + sc.rows - cnt
			for k in 0 ..< cnt do sc.ring_row_span[base_r + k] = sp
		}
	}
	return true
}

@(cold, private = "file")
term_screen_ring_grow :: proc(ts: ^Term_Session, sc: ^Term_Screen, new_rows: int) #no_bounds_check {
	old_cells := len(sc.ring)
	old_rows := len(sc.ring_row_span)
	old_lo := uintptr(raw_data(sc.ring))
	old_hi := old_lo + uintptr(old_cells * size_of(Term_Cell))

	new_cells := new_rows * sc.cols
	new_ring := make([dynamic]Term_Cell, new_cells)
	copy(new_ring[:old_cells], sc.ring[:])
	term_cells_fill(new_ring[old_cells:], Term_Cell{ch = ' '})

	new_lo := uintptr(raw_data(new_ring))
	if ts != nil {
		for &line in ts.sb_lines {
			if len(line) == 0 do continue
			raw := (^runtime.Raw_Dynamic_Array)(&line)
			p := uintptr(raw.data)
			if p >= old_lo && p < old_hi {
				raw.data = rawptr(new_lo + (p - old_lo))
			}
		}
	}

	delete(sc.ring)
	sc.ring = new_ring
	resize(&sc.ring_row_span, new_rows)
	for r := old_rows; r < new_rows; r += 1 {
		sc.ring_row_span[r] = TERM_RING_SPAN_CLEAN
	}
	term_screen_set_view(sc)
}

@(cold, private = "file")
term_screen_ring_wrap :: proc(sc: ^Term_Screen, n, step, cnt: int) #no_bounds_check {
	keep := n - step
	copy(sc.ring[:keep], sc.ring[sc.ring_base + step:sc.ring_base + n])
	if len(sc.ring_row_span) != 0 {
		keep_rows := sc.rows - cnt
		copy(sc.ring_row_span[:keep_rows], sc.ring_row_span[sc.ring_base_row + cnt : sc.ring_base_row + sc.rows])
	}
	sc.ring_base = 0
	sc.ring_base_row = 0
}

@(cold, private = "file")
term_screen_ring_init :: proc(sc: ^Term_Screen, n: int) #no_bounds_check {
	total_rows := sc.rows * TERM_RING_SCREENS
	sc.ring = make([dynamic]Term_Cell, n * TERM_RING_SCREENS)
	copy(sc.ring[:n], sc.cells[:])
	// Pre-blank all non-live ring rows once so TERM_RING_SPAN_CLEAN means guaranteed default blank.
	term_cells_fill(sc.ring[n:], Term_Cell{ch = ' '})
	sc.ring_row_span = make([dynamic]Term_Ring_Span, total_rows)
	dirty_all := Term_Ring_Span{0, u16(sc.cols)}
	for r in 0 ..< sc.rows do sc.ring_row_span[r] = dirty_all
	for r in sc.rows ..< total_rows do sc.ring_row_span[r] = TERM_RING_SPAN_CLEAN
	delete(sc.cells)
	sc.cells = {}
	sc.ring_base = 0
	sc.ring_base_row = 0
}

// Inline non-overlapping cell copy (8 cells = 64 bytes per SIMD step, overlapping tail: zero PLT calls).
term_cells_copy :: #force_inline proc(dst, src: []Term_Cell) #no_bounds_check {
	n := len(src)
	d := ([^]u64)(raw_data(dst))
	s := ([^]u64)(raw_data(src))
	if n >= 8 {
		i := 0
		for i + 8 < n {
			v := intrinsics.unaligned_load((^#simd[8]u64)(&s[i]))
			intrinsics.unaligned_store((^#simd[8]u64)(&d[i]), v)
			i += 8
		}
		v := intrinsics.unaligned_load((^#simd[8]u64)(&s[n - 8]))
		intrinsics.unaligned_store((^#simd[8]u64)(&d[n - 8]), v)
		return
	}
	if n >= 4 {
		v0 := intrinsics.unaligned_load((^#simd[4]u64)(&s[0]))
		v1 := intrinsics.unaligned_load((^#simd[4]u64)(&s[n - 4]))
		intrinsics.unaligned_store((^#simd[4]u64)(&d[0]), v0)
		intrinsics.unaligned_store((^#simd[4]u64)(&d[n - 4]), v1)
		return
	}
	if n >= 2 {
		d[0] = s[0]
		d[n - 1] = s[n - 1]
		if n == 3 do d[1] = s[1]
		return
	}
	if n == 1 do d[0] = s[0]
}

// Fills cells with one value: 8 cells (64 bytes = 1 cache line) per SIMD store,
// with overlapping tail store so LLVM never emits a PLT call to _memset_pattern16.
term_cells_fill :: #force_inline proc(dst: []Term_Cell, v: Term_Cell) #no_bounds_check {
	w := transmute(u64)v
	d := ([^]u64)(raw_data(dst))
	n := len(dst)
	if n >= 8 {
		vw := #simd[8]u64{w, w, w, w, w, w, w, w}
		i := 0
		for i + 8 < n {
			intrinsics.unaligned_store((^#simd[8]u64)(&d[i]), vw)
			i += 8
		}
		intrinsics.unaligned_store((^#simd[8]u64)(&d[n - 8]), vw)
		return
	}
	if n >= 4 {
		v4 := #simd[4]u64{w, w, w, w}
		intrinsics.unaligned_store((^#simd[4]u64)(&d[0]), v4)
		intrinsics.unaligned_store((^#simd[4]u64)(&d[n - 4]), v4)
		return
	}
	if n >= 2 {
		d[0] = w
		d[n - 1] = w
		if n == 3 do d[1] = w
		return
	}
	if n == 1 do d[0] = w
}

@(cold, private = "file")
term_sb_alloc_line :: proc(cols, reserve_cols: int) -> [dynamic]Term_Cell {
	line := make([dynamic]Term_Cell, 0, max(cols, reserve_cols))
	((^runtime.Raw_Dynamic_Array)(&line)).len = cols
	return line
}

@(cold, private = "file")
term_sb_grow_line :: proc(line: ^[dynamic]Term_Cell, cols, reserve_cols: int) {
	non_zero_reserve(line, max(cols, reserve_cols))
	((^runtime.Raw_Dynamic_Array)(line)).len = cols
}

term_sb_take_line :: #force_inline proc(ts: ^Term_Session, cols: int, reserve_cols: int = 128) -> [dynamic]Term_Cell #no_bounds_check {
	if cols == 0 do return {}
	if len(ts.sb_pool) > 0 {
		line := pop(&ts.sb_pool)
		if cap(line) < cols {
			term_sb_grow_line(&line, cols, reserve_cols)
		} else {
			((^runtime.Raw_Dynamic_Array)(&line)).len = cols
		}
		return line
	}
	return term_sb_alloc_line(cols, reserve_cols)
}

@(cold)
term_sb_trim :: proc(ts: ^Term_Session) #no_bounds_check {
	drop := len(ts.sb_lines) - TERM_SCROLLBACK_MAX
	if drop <= 0 do return
	nil_proc := mem.nil_allocator_proc
	for i in 0 ..< drop {
		line := ts.sb_lines[i]
		if line.allocator.procedure == nil_proc || cap(line) == 0 do continue
		if len(ts.sb_pool) < TERM_SCROLLBACK_TRIM {
			append(&ts.sb_pool, line)
		} else {
			delete(line)
		}
	}
	remove_range(&ts.sb_lines, 0, drop)
	term_selection_shift(ts, drop)
	ts.sb_gen += 1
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
