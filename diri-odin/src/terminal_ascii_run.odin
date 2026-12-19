package diri

import "base:intrinsics"
import "core:simd"

// Index (0..15) of the first non-zero (0xFF) byte in a 16-byte SIMD mask `bad` (must be non-zero).
// Avoids ARM64 NEON's 8-instruction `extract_msbs` + constant load by viewing the 128-bit mask
// as two u64 words and using `ctz >> 3` (3 instructions on little-endian).
@(private = "file")
term_first_bad_lane16 :: #force_inline proc(bad: #simd[16]u8) -> int {
	when ODIN_ENDIAN == .Little {
		w := transmute([2]u64)bad
		if w[0] != 0 do return int(intrinsics.count_trailing_zeros(w[0]) >> 3)
		return 8 + int(intrinsics.count_trailing_zeros(w[1]) >> 3)
	} else {
		return int(intrinsics.count_trailing_zeros(transmute(u16)simd.extract_msbs(bad)))
	}
}

@(private = "file")
term_first_bad_lane8 :: #force_inline proc(bad: #simd[8]u8) -> int {
	when ODIN_ENDIAN == .Little {
		w := transmute(u64)bad
		return int(intrinsics.count_trailing_zeros(w) >> 3)
	} else {
		return int(intrinsics.count_trailing_zeros(transmute(u8)simd.extract_msbs(bad)))
	}
}
// a row segment at a time: one cell template, wide-char orphans cleared only at the segment
// edges. Insert mode keeps the per-rune path (it shifts the row for every cell).
term_put_ascii_run :: #force_no_inline proc(ts: ^Term_Session, run: []u8) #no_bounds_check {
	n_run := len(run)
	if n_run == 0 do return
	if ts.insert_mode {
		for b in run do term_put_rune(ts, rune(b))
		return
	}
	ts.last_printed_rune = rune(run[n_run - 1])
	sc := term_active_screen(ts)
	cols, rows := sc.cols, sc.rows
	if cols <= 0 || rows <= 0 do return
	cell := Term_Cell{style = term_pen_style(ts)}
	cell.link_id = ts.active_link_id
	base := transmute(u64)cell // ch = 0: little-endian, `ch` is the low 32 bits
	k := 0
	for k < n_run {
		if sc.wrap_next {
			if ts.autowrap {
				sc.cur_x = 0
				sc.wrap_next = false
				term_advance_line(ts, sc)
			} else {
				// No autowrap: every remaining byte overwrites the last column.
				sc.cur_x = cols - 1
				sc.wrap_next = false
				k = n_run - 1
			}
		}
		y := sc.cur_y
		x0 := sc.cur_x
		if y < 0 || y >= rows || x0 < 0 || x0 >= cols {
			for b in run[k:] do term_put_rune(ts, rune(b))
			return
		}
		n := min(cols - x0, n_run - k)
		row_base := y * cols
		if !sc.no_wide_cells {
			term_clear_wide_overlap(ts, sc, y, x0)
			if n > 1 do term_clear_wide_overlap(ts, sc, y, x0 + n - 1)
		}
		// One 8-byte store per character: the template's style and link bits OR the byte.
		seg := ([^]u64)(&sc.cells[row_base + x0])
		src := ([^]u8)(&run[k])
		d := 0
		if n >= 8 {
			bv := #simd[8]u64{base, base, base, base, base, base, base, base}
			for d + 8 <= n {
				v := #simd[8]u64{
					u64(src[d + 0]), u64(src[d + 1]), u64(src[d + 2]), u64(src[d + 3]),
					u64(src[d + 4]), u64(src[d + 5]), u64(src[d + 6]), u64(src[d + 7]),
				}
				intrinsics.unaligned_store((^#simd[8]u64)(&seg[d]), bv | v)
				d += 8
			}
		}
		for d < n {
			seg[d] = base | u64(src[d])
			d += 1
		}
		term_screen_mark_row_range(sc, y, x0, x0 + n)
		k += n
		if x0 + n >= cols {
			sc.cur_x = cols - 1
			sc.wrap_next = true
		} else {
			sc.cur_x = x0 + n
		}
	}
}

// Fused single-pass ASCII + line-control ground writer: validates 16 or 8 bytes with SIMD and
// widens them directly into `sc.cells` in one pass (zero double-scan), handling \n, \r, \t, \b
// inline and tracking per-row dirty extent for O(1) scrollback trimming and sparse blanking.
term_put_ascii_ground :: #force_no_inline proc(ts: ^Term_Session, data: []u8) -> int #no_bounds_check {
	if ts.insert_mode do return 0
	sc := term_active_screen(ts)
	cols, rows := sc.cols, sc.rows
	if cols <= 0 || rows <= 0 do return 0
	x, y := sc.cur_x, sc.cur_y
	if y < 0 || y >= rows || x < 0 || x >= cols do return 0

	cell := Term_Cell{style = term_pen_style(ts)}
	cell.link_id = ts.active_link_id
	base := transmute(u64)cell
	bv := #simd[8]u64{base, base, base, base, base, base, base, base}
	lead_bit :: u64(1) << 62
	cont_bit :: u64(1) << 63

	wrap := sc.wrap_next
	last := ts.last_printed_rune
	row_ptr := ([^]u64)(&sc.cells[y * cols])
	row_clean := sc.no_wide_cells
	row_min_x := cols
	row_max_x := 0
	blank_ready := false
	blank_word: u64

	get_blank :: #force_inline proc(ts: ^Term_Session, ready: ^bool, word: ^u64) -> u64 {
		if !ready^ {
			word^ = transmute(u64)term_blank_cell(ts)
			ready^ = true
		}
		return word^
	}

	n_data := len(data)
	i := 0
	for i < n_data {
		// Fast fused 16-byte SIMD printable-ASCII widen when room exists on the current row.
		hit_ctrl := false
		if !wrap {
			burst_start := i
			burst_x0 := x
			for x + 16 <= cols && i + 16 <= n_data {
				v := simd.from_slice(#simd[16]u8, data[i:i + 16])
				bad := simd.lanes_ge(v - 0x20, 0x5F)
				if simd.reduce_or(bad) != 0 {
					k := term_first_bad_lane16(bad)
					if k > 0 {
						if !row_clean {
							c0 := row_ptr[x]
							if (c0 & cont_bit) != 0 && x > 0 {
								row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
								if x - 1 < row_min_x do row_min_x = x - 1
							}
							c1 := row_ptr[x + k - 1]
							if (c1 & lead_bit) != 0 && x + k < cols {
								row_ptr[x + k] = get_blank(ts, &blank_ready, &blank_word)
								if x + k + 1 > row_max_x do row_max_x = x + k + 1
							}
						}
						seg := ([^]u64)(&row_ptr[x])
						src := ([^]u8)(&data[i])
						d := 0
						if k >= 8 {
							w0 := cast(#simd[8]u64)simd.swizzle(v, 0, 1, 2, 3, 4, 5, 6, 7)
							intrinsics.unaligned_store((^#simd[8]u64)(&seg[0]), bv | w0)
							d = 8
						}
						for d < k {
							seg[d] = base | u64(src[d])
							d += 1
						}
						x += k
						i += k
					}
					hit_ctrl = true
					break
				}
				if !row_clean {
					c0 := row_ptr[x]
					if (c0 & cont_bit) != 0 && x > 0 {
						row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
						if x - 1 < row_min_x do row_min_x = x - 1
					}
					c1 := row_ptr[x + 15]
					if (c1 & lead_bit) != 0 && x + 16 < cols {
						row_ptr[x + 16] = get_blank(ts, &blank_ready, &blank_word)
						if x + 17 > row_max_x do row_max_x = x + 17
					}
				}
				lo := cast(#simd[8]u64)simd.swizzle(v, 0, 1, 2, 3, 4, 5, 6, 7)
				hi := cast(#simd[8]u64)simd.swizzle(v, 8, 9, 10, 11, 12, 13, 14, 15)
				intrinsics.unaligned_store((^#simd[8]u64)(&row_ptr[x]), bv | lo)
				intrinsics.unaligned_store((^#simd[8]u64)(&row_ptr[x + 8]), bv | hi)
				i += 16
				x += 16
			}
			// 8-byte SIMD step for columns [cols-15 .. cols-8] (also handles partial hit before control).
			if !hit_ctrl && x + 8 <= cols && i + 8 <= n_data {
				v8 := simd.from_slice(#simd[8]u8, data[i:i + 8])
				bad8 := simd.lanes_ge(v8 - 0x20, 0x5F)
				if simd.reduce_or(bad8) == 0 {
					if !row_clean {
						c0 := row_ptr[x]
						if (c0 & cont_bit) != 0 && x > 0 {
							row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
							if x - 1 < row_min_x do row_min_x = x - 1
						}
						c1 := row_ptr[x + 7]
						if (c1 & lead_bit) != 0 && x + 8 < cols {
							row_ptr[x + 8] = get_blank(ts, &blank_ready, &blank_word)
							if x + 9 > row_max_x do row_max_x = x + 9
						}
					}
					intrinsics.unaligned_store((^#simd[8]u64)(&row_ptr[x]), bv | cast(#simd[8]u64)v8)
					i += 8
					x += 8
				} else {
					k := term_first_bad_lane8(bad8)
					if k > 0 {
						if !row_clean {
							c0 := row_ptr[x]
							if (c0 & cont_bit) != 0 && x > 0 {
								row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
								if x - 1 < row_min_x do row_min_x = x - 1
							}
							c1 := row_ptr[x + k - 1]
							if (c1 & lead_bit) != 0 && x + k < cols {
								row_ptr[x + k] = get_blank(ts, &blank_ready, &blank_word)
								if x + k + 1 > row_max_x do row_max_x = x + k + 1
							}
						}
						seg := ([^]u64)(&row_ptr[x])
						src := ([^]u8)(&data[i])
						for d in 0 ..< k do seg[d] = base | u64(src[d])
						i += k
						x += k
					}
					hit_ctrl = true
				}
			}
			if i > burst_start {
				last = rune(data[i - 1])
				if burst_x0 < row_min_x do row_min_x = burst_x0
				if x > row_max_x do row_max_x = x
			}
			if x >= cols {
				x = cols - 1
				wrap = true
			}
			if i >= n_data do break
		}

		if !hit_ctrl && (data[i] - 0x20) < 0x5F {
			if wrap {
				if row_max_x > row_min_x {
					term_screen_mark_row_range(sc, y, row_min_x, row_max_x)
					row_min_x = cols
					row_max_x = 0
				}
				if ts.autowrap {
					x = 0
					wrap = false
					if y == sc.scroll_bottom {
						sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
						term_scroll_up_one_fast(ts, sc)
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = true
					} else if y < rows - 1 {
						y += 1
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = sc.no_wide_cells
					} else {
						row_clean = sc.no_wide_cells
					}
				} else {
					x = cols - 1
					wrap = false
					row_clean = sc.no_wide_cells
				}
				// Re-enter SIMD fast path if we just wrapped to col 0!
				if x + 16 <= cols && i + 16 <= n_data do continue
			}
			avail := cols - x
			rem := n_data - i
			lim := min(avail, rem)
			k := 1
			for k < lim && (data[i + k] - 0x20) < 0x5F do k += 1
			if !row_clean {
				c0 := row_ptr[x]
				if (c0 & cont_bit) != 0 && x > 0 {
					row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
					if x - 1 < row_min_x do row_min_x = x - 1
				}
				c1 := row_ptr[x + k - 1]
				if (c1 & lead_bit) != 0 && x + k < cols {
					row_ptr[x + k] = get_blank(ts, &blank_ready, &blank_word)
					if x + k + 1 > row_max_x do row_max_x = x + k + 1
				}
			}
			seg := ([^]u64)(&row_ptr[x])
			src := ([^]u8)(&data[i])
			for d in 0 ..< k do seg[d] = base | u64(src[d])
			last = rune(src[k - 1])
			i += k
			if x < row_min_x do row_min_x = x
			if x + k > row_max_x do row_max_x = x + k
			if x + k >= cols {
				x = cols - 1
				wrap = true
			} else {
				x += k
			}
			continue
		}

		// Control byte dispatch (reached directly when SIMD stops on a non-printable byte)
		b := data[i]
		if b == '\n' || b == 0x0B || b == 0x0C {
			if row_max_x > row_min_x {
				term_screen_mark_row_range(sc, y, row_min_x, row_max_x)
				row_min_x = cols
				row_max_x = 0
			}
			wrap = false
			if y == sc.scroll_bottom {
				sc.cur_x, sc.cur_y, sc.wrap_next = x, y, false
				term_scroll_up_one_fast(ts, sc)
				row_ptr = ([^]u64)(&sc.cells[y * cols])
				row_clean = true
			} else if y < rows - 1 {
				y += 1
				row_ptr = ([^]u64)(&sc.cells[y * cols])
				row_clean = sc.no_wide_cells
			}
			i += 1
			continue
		}
		if b == '\t' {
			wrap = false
			if ts.default_tab_stops {
				nx := (x &~ 7) + 8
				x = min(nx, cols - 1) if nx < len(ts.tab_stops) else cols - 1
			} else {
				x = term_next_tab_stop(ts, x, cols)
			}
			i += 1
			continue
		}
		if b == '\r' {
			x = 0
			wrap = false
			row_clean = sc.no_wide_cells
			i += 1
			continue
		}
		if b == '\b' {
			wrap = false
			if x > 0 {
				x -= 1
				row_clean = sc.no_wide_cells
			}
			i += 1
			continue
		}
		break
	}
	if row_max_x > row_min_x do term_screen_mark_row_range(sc, y, row_min_x, row_max_x)
	sc.cur_x, sc.cur_y, sc.wrap_next = x, y, wrap
	ts.last_printed_rune = last
	return i
}

// Length of the printable ASCII (0x20..0x7E) prefix of `data`, 16 bytes at a time.
term_ascii_printable_len :: #force_inline proc(data: []u8) -> int #no_bounds_check {
	j := 0
	n := len(data)
	for j + 16 <= n {
		v := simd.from_slice(#simd[16]u8, data[j:j + 16])
		bad := simd.lanes_ge(v - 0x20, 0x5F)
		if simd.reduce_or(bad) != 0 {
			return j + term_first_bad_lane16(bad)
		}
		j += 16
	}
	for j < n && (data[j] - 0x20) < 0x5F do j += 1
	return j
}

// Prints text that mixes printable ASCII, complete UTF-8 sequences, and common line controls
// (\n, \r, \t), with the exact same effect as term_feed / term_put_rune per byte. Stops at ESC,
// other controls, or an invalid/incomplete UTF-8 sequence (the byte state machine takes over so
// sequences split across reads still decode), and returns the bytes consumed.
term_put_text_run :: #force_no_inline proc(ts: ^Term_Session, data: []u8) -> int #no_bounds_check {
	if ts.insert_mode do return 0
	sc := term_active_screen(ts)
	cols, rows := sc.cols, sc.rows
	if cols <= 0 || rows <= 0 do return 0
	sid := term_pen_style(ts)
	tmpl := Term_Cell{style = sid}
	tmpl.link_id = ts.active_link_id
	tw := transmute(u64)tmpl
	lead_bit :: u64(1) << 62
	cont_bit :: u64(1) << 63
	tw_lead := tw | lead_bit
	tw_cont := tw | cont_bit

	x, y := sc.cur_x, sc.cur_y
	if y < 0 || y >= rows || x < 0 || x >= cols do return 0
	wrap := sc.wrap_next
	last := ts.last_printed_rune
	row_ptr := ([^]u64)(&sc.cells[y * cols])
	// Invariant: row_clean == true implies every cell at index >= x on row y has no wide bits.
	row_clean := sc.no_wide_cells
	row_max_x := 0
	wrote_row := false
	width_ready := false
	blank_ready := false
	blank_word: u64

	get_blank :: #force_inline proc(ts: ^Term_Session, ready: ^bool, word: ^u64) -> u64 {
		if !ready^ {
			word^ = transmute(u64)term_blank_cell(ts)
			ready^ = true
		}
		return word^
	}

	flush_row_end :: #force_inline proc(sc: ^Term_Screen, y, x, cols: int, wrap: bool, wrote_row: ^bool, row_max_x: ^int) {
		if wrote_row^ || row_max_x^ > 0 {
			end := cols if wrap else x
			if end > row_max_x^ do row_max_x^ = end
			if row_max_x^ > 0 do term_screen_mark_row_end(sc, y, row_max_x^)
			row_max_x^ = 0
			wrote_row^ = false
		}
	}

	n_data := len(data)
	i := 0
	for i < n_data {
		b := data[i]

		// 1. ASCII fast path (printable + inline combining-mark skip + \n, \r, \t)
		if b < 0x80 {
			if b >= 0x20 && b < 0x7F {
				if !wrap && row_clean && x + 1 < cols {
					row_ptr[x] = tw | u64(b)
					last = rune(b)
					x += 1
					wrote_row = true
					i += 1
					// Skip any immediately following U+0300..U+036F combining marks in place!
					for i + 2 <= n_data {
						c0 := data[i]
						if c0 == 0xCC {
							if (data[i + 1] & 0xC0) != 0x80 do break
							i += 2
						} else if c0 == 0xCD {
							c1 := data[i + 1]
							if c1 < 0x80 || c1 >= 0xB0 do break
							i += 2
						} else {
							break
						}
					}
					continue
				}
				if wrap {
					flush_row_end(sc, y, x, cols, true, &wrote_row, &row_max_x)
					if ts.autowrap {
						x = 0
						wrap = false
						if y == sc.scroll_bottom {
							sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
							term_scroll_up_one_fast(ts, sc)
							row_ptr = ([^]u64)(&sc.cells[y * cols])
							row_clean = true
						} else if y < rows - 1 {
							y += 1
							row_ptr = ([^]u64)(&sc.cells[y * cols])
							row_clean = sc.no_wide_cells
						} else {
							row_clean = sc.no_wide_cells
						}
					} else {
						x = cols - 1
						wrap = false
						row_clean = sc.no_wide_cells
					}
				}
				if !row_clean {
					c0 := row_ptr[x]
					if (c0 >> 62) != 0 {
						bw := get_blank(ts, &blank_ready, &blank_word)
						if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = bw
						else if (c0 & lead_bit) != 0 && x + 1 < cols {
							row_ptr[x + 1] = bw
							if x + 2 > row_max_x do row_max_x = x + 2
						}
					}
				}
				row_ptr[x] = tw | u64(b)
				last = rune(b)
				wrote_row = true
				i += 1
				if x + 1 >= cols {
					x = cols - 1
					wrap = true
				} else {
					x += 1
				}
				continue
			}
			if b == '\n' || b == 0x0B || b == 0x0C {
				flush_row_end(sc, y, x, cols, wrap, &wrote_row, &row_max_x)
				wrap = false
				if y == sc.scroll_bottom {
					sc.cur_x, sc.cur_y, sc.wrap_next = x, y, false
					term_scroll_up_one_fast(ts, sc)
					row_ptr = ([^]u64)(&sc.cells[y * cols])
					row_clean = true
				} else if y < rows - 1 {
					y += 1
					row_ptr = ([^]u64)(&sc.cells[y * cols])
					row_clean = sc.no_wide_cells
				}
				i += 1
				continue
			}
			if b == '\r' {
				if wrote_row {
					end := cols if wrap else x
					if end > row_max_x do row_max_x = end
					wrote_row = false
				}
				x = 0
				wrap = false
				row_clean = sc.no_wide_cells
				i += 1
				continue
			}
			if b == '\t' {
				if wrote_row {
					end := cols if wrap else x
					if end > row_max_x do row_max_x = end
					wrote_row = false
				}
				wrap = false
				x = term_next_tab_stop(ts, x, cols)
				i += 1
				continue
			}
			break
		}

		// 2. Combining Diacritical Marks U+0300..U+036F (0xCC 0x80..0xBF, 0xCD 0x80..0xAF): width 0!
		if b == 0xCC || b == 0xCD {
			if i + 1 >= n_data do break
			b1 := data[i + 1]
			if (b1 & 0xC0) != 0x80 do break
			if b == 0xCC || b1 < 0xB0 {
				i += 2
				for i + 2 <= n_data {
					c0 := data[i]
					c1 := data[i + 1]
					if c0 == 0xCC {
						if (c1 & 0xC0) != 0x80 do break
						i += 2
					} else if c0 == 0xCD {
						if c1 < 0x80 || c1 >= 0xB0 do break
						i += 2
					} else {
						break
					}
				}
				continue
			}
			// U+0370..U+037F: always width 1
			r := rune(0x0340) | rune(b1 & 0x3F)
			i += 2
			if wrap {
				flush_row_end(sc, y, x, cols, true, &wrote_row, &row_max_x)
				if ts.autowrap {
					x = 0
					wrap = false
					if y == sc.scroll_bottom {
						sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
						term_scroll_up_one_fast(ts, sc)
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = true
					} else if y < rows - 1 {
						y += 1
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = sc.no_wide_cells
					} else {
						row_clean = sc.no_wide_cells
					}
				} else {
					x = cols - 1
					wrap = false
					row_clean = sc.no_wide_cells
				}
			}
			if !row_clean {
				c0 := row_ptr[x]
				if (c0 >> 62) != 0 {
					bw := get_blank(ts, &blank_ready, &blank_word)
					if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = bw
					else if (c0 & lead_bit) != 0 && x + 1 < cols {
						row_ptr[x + 1] = bw
						if x + 2 > row_max_x do row_max_x = x + 2
					}
				}
			}
			row_ptr[x] = tw | u64(u32(r))
			last = r
			wrote_row = true
			if x + 1 >= cols {
				x = cols - 1
				wrap = true
			} else {
				x += 1
			}
			continue
		}

		// 2b. Fast 2-byte Latin-1 / Latin Extended (`0xC3..0xCB` = U+00C0..U+02FF, plus `0xC2 0xA0..0xBF` = U+00A0..U+00BF, always width 1)
		if (b >= 0xC3 && b <= 0xCB) || (b == 0xC2 && i + 1 < n_data && data[i + 1] >= 0xA0 && data[i + 1] <= 0xBF) {
			for i + 2 <= n_data {
				b0 := data[i]
				b1 := data[i + 1]
				if b0 >= 0xC3 && b0 <= 0xCB {
					if (b1 & 0xC0) != 0x80 do break
				} else if b0 == 0xC2 {
					if b1 < 0xA0 || b1 > 0xBF do break
				} else {
					break
				}
				r := rune(b0 & 0x1F) << 6 | rune(b1 & 0x3F)
				if !wrap && row_clean && x + 1 < cols {
					row_ptr[x] = tw | u64(u32(r))
					last = r
					wrote_row = true
					x += 1
					i += 2
					continue
				}
				if wrap {
					flush_row_end(sc, y, x, cols, true, &wrote_row, &row_max_x)
					if ts.autowrap {
						x = 0
						wrap = false
						if y == sc.scroll_bottom {
							sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
							term_scroll_up_one_fast(ts, sc)
							row_ptr = ([^]u64)(&sc.cells[y * cols])
							row_clean = true
						} else if y < rows - 1 {
							y += 1
							row_ptr = ([^]u64)(&sc.cells[y * cols])
							row_clean = sc.no_wide_cells
						} else {
							row_clean = sc.no_wide_cells
						}
					} else {
						x = cols - 1
						wrap = false
						row_clean = sc.no_wide_cells
					}
				}
				if !row_clean {
					c0 := row_ptr[x]
					if (c0 >> 62) != 0 {
						bw := get_blank(ts, &blank_ready, &blank_word)
						if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = bw
						else if (c0 & lead_bit) != 0 && x + 1 < cols {
							row_ptr[x + 1] = bw
							if x + 2 > row_max_x do row_max_x = x + 2
						}
					}
				}
				row_ptr[x] = tw | u64(u32(r))
				last = r
				wrote_row = true
				i += 2
				if x + 1 >= cols {
					x = cols - 1
					wrap = true
				} else {
					x += 1
				}
			}
			if i < n_data && data[i] >= 0xC3 && data[i] <= 0xCB {
				if i + 2 > n_data || (data[i + 1] & 0xC0) != 0x80 do break
			}
			continue
		}

		// 3. Tight CJK / Hangul / Kana / Fullwidth 3-byte wide-char fast loop:
		//    - 0xE5..0xE9 (U+5000..U+9FFF), 0xEB..0xEC (U+B000..U+CFFF)
		//    - 0xE4 with b1 != 0xB7 (U+4000..U+4DBF, U+4E00..U+4FFF)
		//    - 0xE3 with b1 >= 0x82 && b1 <= 0xBF (U+3080..U+3FFF: Katakana, Bopomofo, CJK Ext A)
		//    - 0xEF 0xBC 0x81..0xBF (U+FF01..U+FF3F fullwidth ASCII/punctuation)
		if ts.autowrap && cols >= 2 && (
			(b >= 0xE5 && b <= 0xE9) || b == 0xEB || b == 0xEC ||
			(b == 0xE4 && i + 1 < n_data && data[i + 1] != 0xB7) ||
			(b == 0xE3 && i + 1 < n_data && data[i + 1] >= 0x82 && data[i + 1] <= 0xBF) ||
			(b == 0xEF && i + 2 < n_data && data[i + 1] == 0xBC && data[i + 2] >= 0x81 && data[i + 2] <= 0xBF)) {
			sc.no_wide_cells = false
			for i + 3 <= n_data {
				// Inner 2x-unrolled clean-row CJK burst (0xE5..0xE9 via single u64 load on LE):
				// checks all 4 continuation bytes in 1 mask+xor, zero wrap/overlap/0xE4-B7 branches!
				if !wrap && row_clean {
					burst_i := i
					when ODIN_ENDIAN == .Little {
						for x + 4 <= cols && i + 8 <= n_data {
							w := intrinsics.unaligned_load((^u64)(&data[i]))
							a0 := u8(w)
							c0 := u8(w >> 24)
							if (a0 - 0xE5) > 4 || (c0 - 0xE5) > 4 do break
							if ((w & 0x0000_C0C0_00C0_C000) ~ 0x0000_8080_0080_8000) != 0 do break
							r0 := u32(a0 & 0x0F) << 12 | u32((w >> 8) & 0x3F) << 6 | u32((w >> 16) & 0x3F)
							r1 := u32(c0 & 0x0F) << 12 | u32((w >> 32) & 0x3F) << 6 | u32((w >> 40) & 0x3F)
							row_ptr[x + 0] = tw_lead | u64(r0)
							row_ptr[x + 1] = tw_cont
							row_ptr[x + 2] = tw_lead | u64(r1)
							row_ptr[x + 3] = tw_cont
							last = rune(r1)
							x += 4
							i += 6
						}
					} else {
						for x + 4 <= cols && i + 6 <= n_data {
							a0 := data[i + 0]
							c0 := data[i + 3]
							if (a0 - 0xE5) > 4 || (c0 - 0xE5) > 4 do break
							a1 := data[i + 1]
							c1 := data[i + 4]
							a2 := data[i + 2]
							c2 := data[i + 5]
							if (((a1 ~ 0x80) | (a2 ~ 0x80) | (c1 ~ 0x80) | (c2 ~ 0x80)) & 0xC0) != 0 do break
							r0 := u32(a0 & 0x0F) << 12 | u32(a1 & 0x3F) << 6 | u32(a2 & 0x3F)
							r1 := u32(c0 & 0x0F) << 12 | u32(c1 & 0x3F) << 6 | u32(c2 & 0x3F)
							row_ptr[x + 0] = tw_lead | u64(r0)
							row_ptr[x + 1] = tw_cont
							row_ptr[x + 2] = tw_lead | u64(r1)
							row_ptr[x + 3] = tw_cont
							last = rune(r1)
							x += 4
							i += 6
						}
					}
					if i > burst_i do wrote_row = true
					if x >= cols {
						x = cols - 1
						wrap = true
					}
					if i + 3 > n_data do break
				}
				b0 := data[i]
				b1 := data[i + 1]
				b2 := data[i + 2]
				is_fast_wide := (b0 >= 0xE5 && b0 <= 0xE9) || b0 == 0xEB || b0 == 0xEC ||
					(b0 == 0xE4 && b1 != 0xB7) ||
					(b0 == 0xE3 && b1 >= 0x82 && b1 <= 0xBF) ||
					(b0 == 0xEF && b1 == 0xBC && b2 >= 0x81 && b2 <= 0xBF)
				if !is_fast_wide do break
				if (((b1 ~ 0x80) | (b2 ~ 0x80)) & 0xC0) != 0 do break
				r := rune(b0 & 0x0F) << 12 | rune(b1 & 0x3F) << 6 | rune(b2 & 0x3F)
				if wrap || x + 2 > cols {
					if !wrap && x < cols {
						if !row_clean {
							c0 := row_ptr[x]
							if (c0 & cont_bit) != 0 && x > 0 {
								row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
							}
						}
						bw := get_blank(ts, &blank_ready, &blank_word)
						row_ptr[x] = bw
						if bw != (transmute(u64)Term_Cell{ch = ' '}) && x + 1 > row_max_x do row_max_x = x + 1
					}
					flush_row_end(sc, y, x, cols, wrap, &wrote_row, &row_max_x)
					x = 0
					wrap = false
					if y == sc.scroll_bottom {
						sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
						term_scroll_up_one_fast(ts, sc)
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = true
					} else if y < rows - 1 {
						y += 1
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = false
					} else {
						row_clean = false
					}
				}
				if !row_clean {
					c0 := row_ptr[x]
					c1 := row_ptr[x + 1]
					if ((c0 | c1) >> 62) != 0 {
						if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
						if (c1 & lead_bit) != 0 && x + 2 < cols {
							row_ptr[x + 2] = get_blank(ts, &blank_ready, &blank_word)
							if x + 3 > row_max_x do row_max_x = x + 3
						}
					}
				}
				row_ptr[x] = tw_lead | u64(u32(r))
				row_ptr[x + 1] = tw_cont
				last = r
				wrote_row = true
				i += 3
				if x + 2 >= cols {
					x = cols - 1
					wrap = true
				} else {
					x += 2
				}
			}
			// If we broke out because of an incomplete/invalid 3-byte sequence at data[i], stop here.
			if i < n_data {
				b0 := data[i]
				if b0 >= 0xE0 && b0 < 0xF0 {
					if i + 3 > n_data || (data[i + 1] & 0xC0) != 0x80 || (data[i + 2] & 0xC0) != 0x80 do break
				}
			}
			continue
		}

		// 4. General strict UTF-8 decode + width lookup
		r: rune
		n: int
		w: int
		rest := n_data - i
		if b >= 0xC2 && b < 0xE0 {
			if rest < 2 || (data[i + 1] & 0xC0) != 0x80 do break
			r = rune(b & 0x1F) << 6 | rune(data[i + 1] & 0x3F)
			n = 2
			if b >= 0xC3 && b <= 0xCB {
				w = 1
			} else {
				if !width_ready { term_rune_width_prepare(); width_ready = true }
				w = term_rune_width_prepared(r)
			}
		} else if b >= 0xE0 && b < 0xF0 {
			if rest < 3 || (data[i + 1] & 0xC0) != 0x80 || (data[i + 2] & 0xC0) != 0x80 do break
			r = rune(b & 0x0F) << 12 | rune(data[i + 1] & 0x3F) << 6 | rune(data[i + 2] & 0x3F)
			if r < 0x800 || (r >= 0xD800 && r <= 0xDFFF) do break
			n = 3
			if !width_ready { term_rune_width_prepare(); width_ready = true }
			w = term_rune_width_prepared(r)
		} else if b >= 0xF0 && b < 0xF5 {
			if rest < 4 || (data[i + 1] & 0xC0) != 0x80 || (data[i + 2] & 0xC0) != 0x80 || (data[i + 3] & 0xC0) != 0x80 do break
			r = rune(b & 0x07) << 18 | rune(data[i + 1] & 0x3F) << 12 | rune(data[i + 2] & 0x3F) << 6 | rune(data[i + 3] & 0x3F)
			if r < 0x10000 || r > 0x10FFFF do break
			n = 4
			if !width_ready { term_rune_width_prepare(); width_ready = true }
			w = term_rune_width_prepared(r)
		} else {
			break
		}
		i += n
		if w == 0 do continue // zero-width marks do not advance (term_put_rune)

		if w == 1 {
			if wrap {
				flush_row_end(sc, y, x, cols, true, &wrote_row, &row_max_x)
				if ts.autowrap {
					x = 0
					wrap = false
					if y == sc.scroll_bottom {
						sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
						term_scroll_up_one_fast(ts, sc)
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = true
					} else if y < rows - 1 {
						y += 1
						row_ptr = ([^]u64)(&sc.cells[y * cols])
						row_clean = sc.no_wide_cells
					} else {
						row_clean = sc.no_wide_cells
					}
				} else {
					x = cols - 1
					wrap = false
					row_clean = sc.no_wide_cells
				}
			}
			if !row_clean {
				c0 := row_ptr[x]
				if (c0 >> 62) != 0 {
					bw := get_blank(ts, &blank_ready, &blank_word)
					if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = bw
					else if (c0 & lead_bit) != 0 && x + 1 < cols {
						row_ptr[x + 1] = bw
						if x + 2 > row_max_x do row_max_x = x + 2
					}
				}
			}
			row_ptr[x] = tw | u64(u32(r))
			last = r
			wrote_row = true
			if x + 1 >= cols {
				x = cols - 1
				wrap = true
			} else {
				x += 1
			}
		} else {
			// w == 2
			if !ts.autowrap || cols < 2 {
				flush_row_end(sc, y, x, cols, wrap, &wrote_row, &row_max_x)
				sc.cur_x, sc.cur_y, sc.wrap_next = x, y, wrap
				ts.last_printed_rune = last
				term_put_rune(ts, r)
				x, y, wrap = sc.cur_x, sc.cur_y, sc.wrap_next
				last = ts.last_printed_rune
				row_ptr = ([^]u64)(&sc.cells[y * cols])
				row_clean = sc.no_wide_cells
				continue
			}
			sc.no_wide_cells = false
			if wrap || x + 2 > cols {
				if !wrap && x < cols {
					if !row_clean {
						c0 := row_ptr[x]
						if (c0 & cont_bit) != 0 && x > 0 {
							row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
						}
					}
					bw := get_blank(ts, &blank_ready, &blank_word)
					row_ptr[x] = bw
					if bw != (transmute(u64)Term_Cell{ch = ' '}) && x + 1 > row_max_x do row_max_x = x + 1
				}
				flush_row_end(sc, y, x, cols, wrap, &wrote_row, &row_max_x)
				x = 0
				wrap = false
				if y == sc.scroll_bottom {
					sc.cur_x, sc.cur_y, sc.wrap_next = 0, y, false
					term_scroll_up_one_fast(ts, sc)
					row_ptr = ([^]u64)(&sc.cells[y * cols])
					row_clean = true
				} else if y < rows - 1 {
					y += 1
					row_ptr = ([^]u64)(&sc.cells[y * cols])
					row_clean = false
				} else {
					row_clean = false
				}
			}
			if !row_clean {
				c0 := row_ptr[x]
				c1 := row_ptr[x + 1]
				if ((c0 | c1) >> 62) != 0 {
					if (c0 & cont_bit) != 0 && x > 0 do row_ptr[x - 1] = get_blank(ts, &blank_ready, &blank_word)
					if (c1 & lead_bit) != 0 && x + 2 < cols {
						row_ptr[x + 2] = get_blank(ts, &blank_ready, &blank_word)
						if x + 3 > row_max_x do row_max_x = x + 3
					}
				}
			}
			row_ptr[x] = tw_lead | u64(u32(r))
			row_ptr[x + 1] = tw_cont
			last = r
			wrote_row = true
			if x + 2 >= cols {
				x = cols - 1
				wrap = true
			} else {
				x += 2
			}
		}
	}
	flush_row_end(sc, y, x, cols, wrap, &wrote_row, &row_max_x)
	sc.cur_x, sc.cur_y, sc.wrap_next = x, y, wrap
	ts.last_printed_rune = last
	return i
}

// Index of the first byte that can end an OSC or DCS/APC string (BEL, CAN, SUB, ESC), or len.
// 64 bytes per iteration (4x 16B SIMD) with a single cross-domain reduction per cache line.
term_string_body_len :: #force_no_inline proc(data: []u8) -> int #no_bounds_check {
	j := 0
	n := len(data)
	for j + 64 <= n {
		v0 := simd.from_slice(#simd[16]u8, data[j + 0:j + 16])
		v1 := simd.from_slice(#simd[16]u8, data[j + 16:j + 32])
		v2 := simd.from_slice(#simd[16]u8, data[j + 32:j + 48])
		v3 := simd.from_slice(#simd[16]u8, data[j + 48:j + 64])
		h0 := simd.lanes_eq(v0, 0x07) | simd.lanes_eq(v0, 0x1B) | simd.lanes_eq(v0, 0x18) | simd.lanes_eq(v0, 0x1A)
		h1 := simd.lanes_eq(v1, 0x07) | simd.lanes_eq(v1, 0x1B) | simd.lanes_eq(v1, 0x18) | simd.lanes_eq(v1, 0x1A)
		h2 := simd.lanes_eq(v2, 0x07) | simd.lanes_eq(v2, 0x1B) | simd.lanes_eq(v2, 0x18) | simd.lanes_eq(v2, 0x1A)
		h3 := simd.lanes_eq(v3, 0x07) | simd.lanes_eq(v3, 0x1B) | simd.lanes_eq(v3, 0x18) | simd.lanes_eq(v3, 0x1A)
		if simd.reduce_or(h0 | h1 | h2 | h3) != 0 do break
		j += 64
	}
	for j + 16 <= n {
		v := simd.from_slice(#simd[16]u8, data[j:j + 16])
		hit := simd.lanes_eq(v, 0x07) | simd.lanes_eq(v, 0x1B) | simd.lanes_eq(v, 0x18) | simd.lanes_eq(v, 0x1A)
		if simd.reduce_or(hit) != 0 do break
		j += 16
	}
	for j < n {
		b := data[j]
		if b == 0x07 || b == 0x1B || b == 0x18 || b == 0x1A do break
		j += 1
	}
	return j
}

// Length of `cells` without its trailing default blanks (' ', style 0, no link), 4 cells a step.
term_cells_trimmed_len :: #force_inline proc(cells: []Term_Cell) -> int #no_bounds_check {
	blank := transmute(u64)Term_Cell{ch = ' '}
	words := ([^]u64)(raw_data(cells))
	n := len(cells)
	if n > 0 && words[n - 1] != blank do return n
	for n >= 4 {
		diff := (words[n - 4] ~ blank) | (words[n - 3] ~ blank) | (words[n - 2] ~ blank) | (words[n - 1] ~ blank)
		if diff != 0 do break
		n -= 4
	}
	for n > 0 && words[n - 1] == blank do n -= 1
	return n
}
