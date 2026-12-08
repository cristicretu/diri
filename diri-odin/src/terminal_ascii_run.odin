package diri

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
	cell := Term_Cell{
		fg       = ts.pen_fg,
		bg       = ts.pen_bg,
		ul_color = ts.pen_ul_color,
		flags    = ts.pen_flags,
		ul_style = ts.pen_ul_style,
		link_id  = ts.active_link_id,
	}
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
		seg := row[x0:x0 + n]
		term_cells_fill(seg, cell)
		for d in 0 ..< n do seg[d].ch = rune(run[k + d])
		k += n
		if x0 + n >= sc.cols {
			sc.cur_x = sc.cols - 1
			sc.wrap_next = true
		} else {
			sc.cur_x = x0 + n
		}
	}
}
