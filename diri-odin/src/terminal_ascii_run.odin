package diri

import "core:simd"
import "core:testing"

// Writes a run of printable ASCII (0x20..0x7E) with the same effect as term_put_rune per byte,
// a row segment at a time: one cell template, wide-char orphans cleared only at the segment
// edges. Insert mode keeps the per-rune path (it shifts the row for every cell).
term_put_ascii_run :: proc(ts: ^Term_Session, run: []u8) #no_bounds_check {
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
term_ascii_printable_len :: proc(data: []u8) -> int #no_bounds_check {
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
term_put_text_run :: proc(ts: ^Term_Session, data: []u8) -> int #no_bounds_check {
	if ts.insert_mode do return 0
	term_rune_width_prepare()
	sc := term_active_screen(ts)
	cols, rows := sc.cols, sc.rows
	if cols <= 0 || rows <= 0 do return 0
	sid := term_pen_style(ts)
	tmpl := Term_Cell{style = sid}
	tmpl.link_id = ts.active_link_id
	tw := transmute(u64)tmpl
	lead_bit := u64(1) << 62
	cont_bit := u64(1) << 63
	cw := ([^]u64)(raw_data(sc.cells))
	// The cursor lives in locals while cells are written directly; it is stored back before any
	// term_put_rune / term_advance_line call and at the end.
	x, y := sc.cur_x, sc.cur_y
	wrap := sc.wrap_next
	last := ts.last_printed_rune
	row_off := y * cols
	scroll_bot := sc.scroll_bottom
	n_data := len(data)
	i := 0
	for i < n_data {
		b := data[i]
		r: rune
		w: int
		n := 1
		if b < 0x80 {
			if b >= 0x20 && b < 0x7F {
				r = rune(b)
				w = 1
			} else if b == '\r' {
				x = 0
				wrap = false
				i += 1
				continue
			} else if b == '\n' {
				wrap = false
				i += 1
				if y != scroll_bot && y + 1 < rows {
					y += 1
					row_off += cols
				} else {
					sc.cur_x, sc.cur_y, sc.wrap_next = x, y, false
					ts.last_printed_rune = last
					term_advance_line(ts, sc)
					x, y, wrap = sc.cur_x, sc.cur_y, sc.wrap_next
					cw = ([^]u64)(raw_data(sc.cells))
					row_off = y * cols
				}
				continue
			} else {
				break
			}
		} else {
			// Strict decode of complete sequences only; anything else is the state machine's.
			rest := n_data - i
			if b >= 0xC2 && b < 0xE0 {
				if rest < 2 || data[i + 1] & 0xC0 != 0x80 do break
				r = rune(b & 0x1F) << 6 | rune(data[i + 1] & 0x3F)
				n = 2
			} else if b >= 0xE0 && b < 0xF0 {
				if rest < 3 || data[i + 1] & 0xC0 != 0x80 || data[i + 2] & 0xC0 != 0x80 do break
				r = rune(b & 0x0F) << 12 | rune(data[i + 1] & 0x3F) << 6 | rune(data[i + 2] & 0x3F)
				if r < 0x800 || (r >= 0xD800 && r <= 0xDFFF) do break
				n = 3
			} else if b >= 0xF0 && b < 0xF5 {
				if rest < 4 || data[i + 1] & 0xC0 != 0x80 || data[i + 2] & 0xC0 != 0x80 || data[i + 3] & 0xC0 != 0x80 do break
				r = rune(b & 0x07) << 18 | rune(data[i + 1] & 0x3F) << 12 | rune(data[i + 2] & 0x3F) << 6 | rune(data[i + 3] & 0x3F)
				if r < 0x10000 || r > 0x10FFFF do break
				n = 4
			} else {
				break
			}
			w = term_rune_width_prepared(r)
		}
		i += n
		if w == 0 do continue // zero-width marks do not advance (term_put_rune)
		idx := row_off + x
		if wrap || y < 0 || y >= rows || x < 0 || x + w > cols ||
		   cw[idx] >> 62 != 0 || (w == 2 && cw[idx + 1] >> 62 != 0) {
			sc.cur_x, sc.cur_y, sc.wrap_next = x, y, wrap
			ts.last_printed_rune = last
			term_put_rune(ts, r)
			x, y, wrap = sc.cur_x, sc.cur_y, sc.wrap_next
			last = ts.last_printed_rune
			cw = ([^]u64)(raw_data(sc.cells))
			row_off = y * cols
			continue
		}
		if w == 2 {
			cw[idx] = tw | u64(u32(r)) | lead_bit
			cw[idx + 1] = tw | cont_bit
		} else {
			cw[idx] = tw | u64(u32(r))
		}
		last = r
		if x + w >= cols {
			x = cols - 1
			wrap = true
		} else {
			x += w
		}
	}
	sc.cur_x, sc.cur_y, sc.wrap_next = x, y, wrap
	ts.last_printed_rune = last
	return i
}

// Fast single-pass CSI parser for common semicolon/digit sequences (`ESC [ ... final`)
// directly from the input slice, avoiding csi_buf copies and 1.9 KB CSI_Param arrays.
// `after_esc` starts at '['. Returns bytes consumed after ESC (including '[' and final),
// or 0 to fall back to the general byte state machine.
term_try_fast_csi :: proc(ts: ^Term_Session, after_esc: []u8) -> int #no_bounds_check {
	n := len(after_esc)
	if n < 2 || after_esc[0] != '[' do return 0
	vals: [16]int = ---
	pcount := 0
	cur := 0
	has_digit := false
	j := 1
	final: u8 = 0
	for j < n {
		c := after_esc[j]
		j += 1
		if c >= '0' && c <= '9' {
			cur = cur * 10 + int(c - '0')
			if cur > 65535 do cur = 65535
			has_digit = true
		} else if c == ';' {
			if pcount >= len(vals) do return 0
			vals[pcount] = has_digit ? cur : 0
			pcount += 1
			cur = 0
			has_digit = false
		} else if c >= 0x40 && c <= 0x7E {
			if has_digit || pcount > 0 {
				if pcount >= len(vals) do return 0
				vals[pcount] = has_digit ? cur : 0
				pcount += 1
			}
			final = c
			break
		} else {
			// Prefix ('?', '>'), colon subparams (':'), intermediate (' ', '!'), or control byte.
			return 0
		}
	}
	if final == 0 do return 0

	switch final {
	case 'm':
		if pcount == 0 {
			ts.pen_fg = 0; ts.pen_bg = 0; ts.pen_ul_color = 0
			ts.pen_flags = 0; ts.pen_ul_style = .None
			return j
		}
		k := 0
		for k < pcount {
			v := vals[k]
			switch v {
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
				ts.pen_flags |= TERM_FLAG_UNDERLINE
				ts.pen_ul_style = .Single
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
				ts.pen_fg = term_ansi256_rgb(v - 30, ts.dark_mode_hint)
				ts.pen_flags |= TERM_FLAG_FG_CUSTOM
			case 38:
				if k + 2 < pcount && vals[k + 1] == 5 {
					ts.pen_fg = term_ansi256_rgb(vals[k + 2], ts.dark_mode_hint)
					ts.pen_flags |= TERM_FLAG_FG_CUSTOM
					k += 2
				} else if k + 4 < pcount && vals[k + 1] == 2 {
					r := u32(clamp(vals[k + 2], 0, 255))
					g := u32(clamp(vals[k + 3], 0, 255))
					b := u32(clamp(vals[k + 4], 0, 255))
					ts.pen_fg = (r << 16) | (g << 8) | b
					ts.pen_flags |= TERM_FLAG_FG_CUSTOM
					k += 4
				}
			case 39:
				ts.pen_flags &= ~TERM_FLAG_FG_CUSTOM
			case 40 ..= 47:
				ts.pen_bg = term_ansi256_rgb(v - 40, ts.dark_mode_hint)
				ts.pen_flags |= TERM_FLAG_BG_CUSTOM
			case 48:
				if k + 2 < pcount && vals[k + 1] == 5 {
					ts.pen_bg = term_ansi256_rgb(vals[k + 2], ts.dark_mode_hint)
					ts.pen_flags |= TERM_FLAG_BG_CUSTOM
					k += 2
				} else if k + 4 < pcount && vals[k + 1] == 2 {
					r := u32(clamp(vals[k + 2], 0, 255))
					g := u32(clamp(vals[k + 3], 0, 255))
					b := u32(clamp(vals[k + 4], 0, 255))
					ts.pen_bg = (r << 16) | (g << 8) | b
					ts.pen_flags |= TERM_FLAG_BG_CUSTOM
					k += 4
				}
			case 49:
				ts.pen_flags &= ~TERM_FLAG_BG_CUSTOM
			case 58:
				if k + 2 < pcount && vals[k + 1] == 5 {
					ts.pen_ul_color = term_ansi256_rgb(vals[k + 2], ts.dark_mode_hint)
					ts.pen_flags |= TERM_FLAG_UL_CUSTOM
					k += 2
				} else if k + 4 < pcount && vals[k + 1] == 2 {
					r := u32(clamp(vals[k + 2], 0, 255))
					g := u32(clamp(vals[k + 3], 0, 255))
					b := u32(clamp(vals[k + 4], 0, 255))
					ts.pen_ul_color = (r << 16) | (g << 8) | b
					ts.pen_flags |= TERM_FLAG_UL_CUSTOM
					k += 4
				}
			case 59:
				ts.pen_flags &= ~TERM_FLAG_UL_CUSTOM
			case 90 ..= 97:
				ts.pen_fg = term_ansi256_rgb(8 + (v - 90), ts.dark_mode_hint)
				ts.pen_flags |= TERM_FLAG_FG_CUSTOM
			case 100 ..= 107:
				ts.pen_bg = term_ansi256_rgb(8 + (v - 100), ts.dark_mode_hint)
				ts.pen_flags |= TERM_FLAG_BG_CUSTOM
			}
			k += 1
		}
		return j

	case 'H', 'f':
		sc := term_active_screen(ts)
		row := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		col := (pcount > 1 && vals[1] > 0) ? vals[1] : 1
		base_y := ts.origin_mode ? sc.scroll_top : 0
		max_y  := ts.origin_mode ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = clamp(base_y + row - 1, base_y, max_y)
		sc.cur_x = clamp(col - 1, 0, sc.cols - 1)
		sc.wrap_next = false
		return j

	case 'A':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		top_lim := (sc.cur_y >= sc.scroll_top) ? sc.scroll_top : 0
		sc.cur_y = max(top_lim, sc.cur_y - p0_1)
		sc.wrap_next = false
		return j

	case 'B', 'e':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		bot_lim := (sc.cur_y <= sc.scroll_bottom) ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = min(bot_lim, sc.cur_y + p0_1)
		sc.wrap_next = false
		return j

	case 'C', 'a':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		sc.cur_x = min(sc.cols - 1, sc.cur_x + p0_1)
		sc.wrap_next = false
		return j

	case 'D':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		sc.cur_x = max(0, sc.cur_x - p0_1)
		sc.wrap_next = false
		return j

	case 'E':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		sc.cur_x = 0
		sc.cur_y = min(sc.rows - 1, sc.cur_y + p0_1)
		sc.wrap_next = false
		return j

	case 'F':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		sc.cur_x = 0
		sc.cur_y = max(0, sc.cur_y - p0_1)
		sc.wrap_next = false
		return j

	case 'G', '`':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		sc.cur_x = clamp(p0_1 - 1, 0, sc.cols - 1)
		sc.wrap_next = false
		return j

	case 'd':
		sc := term_active_screen(ts)
		p0_1 := (pcount > 0 && vals[0] > 0) ? vals[0] : 1
		base_y := ts.origin_mode ? sc.scroll_top : 0
		max_y  := ts.origin_mode ? sc.scroll_bottom : (sc.rows - 1)
		sc.cur_y = clamp(base_y + p0_1 - 1, base_y, max_y)
		sc.wrap_next = false
		return j

	case 'K':
		sc := term_active_screen(ts)
		if sc.cur_y < 0 || sc.cur_y >= sc.rows || sc.cur_x < 0 || sc.cur_x >= sc.cols do return j
		p0 := pcount > 0 ? vals[0] : 0
		bw := transmute(u64)term_blank_cell(ts)
		row_base := sc.cur_y * sc.cols
		cw := ([^]u64)(raw_data(sc.cells))
		switch p0 {
		case 0:
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
			for x := sc.cur_x; x < sc.cols; x += 1 do cw[row_base + x] = bw
		case 1:
			term_clear_wide_overlap(ts, sc, sc.cur_y, sc.cur_x)
			for x in 0 ..= min(sc.cur_x, sc.cols - 1) do cw[row_base + x] = bw
		case 2:
			for x in 0 ..< sc.cols do cw[row_base + x] = bw
		}
		return j
	}
	return 0
}

// Index of the first byte that can end an OSC or DCS/APC string (BEL, CAN, SUB, ESC), or len.
term_string_body_len :: proc(data: []u8) -> int #no_bounds_check {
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

// Length of `cells` without its trailing default blanks (' ', style 0, no link), 8 cells a step.
term_cells_trimmed_len :: proc(cells: []Term_Cell) -> int #no_bounds_check {
	blank := transmute(u64)Term_Cell{ch = ' '}
	words := ([^]u64)(raw_data(cells))
	n := len(cells)
	bv := #simd[8]u64{blank, blank, blank, blank, blank, blank, blank, blank}
	for n >= 8 {
		v := simd.from_slice(#simd[8]u64, words[n - 8:n])
		if simd.reduce_or(simd.lanes_ne(v, bv)) != 0 do break
		n -= 8
	}
	for n > 0 && words[n - 1] == blank do n -= 1
	return n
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
