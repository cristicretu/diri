package diri

import "core:simd"
import "core:unicode/utf8"

// Writes a run of printable ASCII (0x20..0x7E) with the same effect as term_put_rune per byte,
// a row segment at a time: one cell template, wide-char orphans cleared only at the segment
// edges. Insert mode keeps the per-rune path (it shifts the row for every cell).
term_put_ascii_run :: proc(ts: ^Term_Session, run: []u8) {
	if len(run) == 0 do return
	if ts.insert_mode {
		for b in run do term_put_rune(ts, rune(b))
		return
	}
	ts.last_printed_rune = rune(run[len(run) - 1])
	sc := term_active_screen(ts)
	if sc.cols <= 0 || sc.rows <= 0 do return
	cell := Term_Cell{style = term_pen_style(ts)}
	cell.link_id = ts.active_link_id
	base := transmute(u64)cell // ch = 0: little-endian, `ch` is the low 32 bits
	k := 0
	for k < len(run) {
		if sc.wrap_next {
			if ts.autowrap {
				sc.cur_x = 0
				sc.wrap_next = false
				term_advance_line(ts, sc)
			} else {
				// No autowrap: every remaining byte overwrites the last column.
				sc.cur_x = sc.cols - 1
				sc.wrap_next = false
				k = len(run) - 1
			}
		}
		if sc.cur_y < 0 || sc.cur_y >= sc.rows || sc.cur_x < 0 || sc.cur_x >= sc.cols {
			for b in run[k:] do term_put_rune(ts, rune(b))
			return
		}
		x0 := sc.cur_x
		n := min(sc.cols - x0, len(run) - k)
		row := sc.cells[sc.cur_y * sc.cols:][:sc.cols]
		term_clear_wide_overlap(ts, sc, sc.cur_y, x0)
		if x0 + n - 1 != x0 do term_clear_wide_overlap(ts, sc, sc.cur_y, x0 + n - 1)
		// One 8-byte store per character: the template's style and link bits OR the byte.
		seg := ([^]u64)(raw_data(row[x0:]))[:n]
		src := run[k:k + n]
		for d in 0 ..< n do seg[d] = base | u64(src[d])
		k += n
		if x0 + n >= sc.cols {
			sc.cur_x = sc.cols - 1
			sc.wrap_next = true
		} else {
			sc.cur_x = x0 + n
		}
	}
}

// Length of the printable ASCII (0x20..0x7E) prefix of `data`, 16 bytes at a time.
term_ascii_printable_len :: proc(data: []u8) -> int {
	j := 0
	for j + 16 <= len(data) {
		v := simd.from_slice(#simd[16]u8, data[j:j + 16])
		bad := simd.lanes_lt(v, 0x20) | simd.lanes_ge(v, 0x7F)
		if simd.reduce_or(bad) != 0 do break
		j += 16
	}
	for j < len(data) && data[j] >= 0x20 && data[j] < 0x7F do j += 1
	return j
}

// Prints text that mixes printable ASCII and complete UTF-8 sequences, with the same effect as
// term_put_rune per rune. Stops at a control byte, an invalid or incomplete sequence (the byte
// state machine takes it from there, so a sequence split across reads still decodes) or anything
// unusual, and returns the bytes consumed. A plain cell write needs no wrap pending, the cursor
// in range and no wide character under it; everything else goes through term_put_rune.
term_put_text_run :: proc(ts: ^Term_Session, data: []u8) -> int {
	if ts.insert_mode do return 0
	sc := term_active_screen(ts)
	cols := sc.cols
	sid := term_pen_style(ts)
	tmpl := Term_Cell{style = sid}
	tmpl.link_id = ts.active_link_id
	i := 0
	for i < len(data) {
		b := data[i]
		r: rune
		n := 1
		if b < 0x80 {
			if b < 0x20 || b == 0x7F do break
			r = rune(b)
		} else {
			r, n = utf8.decode_rune(data[i:])
			if r == utf8.RUNE_ERROR do break
		}
		w := term_rune_width(r)
		i += n
		if w == 0 do continue // zero-width marks do not advance (term_put_rune)
		x, y := sc.cur_x, sc.cur_y
		if sc.wrap_next || y < 0 || y >= sc.rows || x < 0 || x + w > cols {
			term_put_rune(ts, r)
			continue
		}
		idx := y * cols + x
		row := sc.cells[idx:]
		if row[0].wide_lead || row[0].wide_cont || (w == 2 && (row[1].wide_lead || row[1].wide_cont)) {
			term_put_rune(ts, r)
			continue
		}
		c := tmpl
		c.ch = r
		if w == 2 {
			c.wide_lead = true
			row[0] = c
			cont := tmpl
			cont.wide_cont = true
			row[1] = cont
		} else {
			row[0] = c
		}
		ts.last_printed_rune = r
		if x + w >= cols {
			sc.cur_x = cols - 1
			sc.wrap_next = true
		} else {
			sc.cur_x = x + w
		}
	}
	return i
}

// Index of the first byte that can end an OSC or DCS/APC string (BEL, CAN, SUB, ESC), or len.
term_string_body_len :: proc(data: []u8) -> int {
	j := 0
	for j + 16 <= len(data) {
		v := simd.from_slice(#simd[16]u8, data[j:j + 16])
		hit := simd.lanes_eq(v, 0x07) | simd.lanes_eq(v, 0x1B) | simd.lanes_eq(v, 0x18) | simd.lanes_eq(v, 0x1A)
		if simd.reduce_or(hit) != 0 do break
		j += 16
	}
	for j < len(data) {
		b := data[j]
		if b == 0x07 || b == 0x1B || b == 0x18 || b == 0x1A do break
		j += 1
	}
	return j
}
