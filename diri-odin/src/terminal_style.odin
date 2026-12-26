package diri

import "core:testing"

// ── 8-byte cells ──────────────────────────────────────────────────────────────
// A cell is a codepoint, a 16-bit style id and 16 bits of per-cell metadata (hyperlink id, the
// two wide-character halves, and whether the row runs on into the next). Colors, attributes and underline style live once per distinct
// combination in the session's style table, which is the layout Diri 1.0's core v2 measured 1.6x
// faster than its 24-byte cell (diri/docs/core-v2.md). Odin's cell was 20 bytes: every printed
// character wrote 20 bytes and every scrolled row copied 120 x 20 into scrollback.
//
// The pen (ts.pen_fg, pen_bg, ...) stays expanded and is interned only when a cell is written, so
// an SGR flood that prints nothing interns nothing. Ids are per session: cells move between the
// session's screens, ring and scrollback freely, but never to another session without
// term_cell_attrs / term_style_intern.

Term_Style :: struct {
	fg:       u32, // 0xRRGGBB when TERM_FLAG_FG_CUSTOM is set, else 0
	bg:       u32, // 0xRRGGBB when TERM_FLAG_BG_CUSTOM is set, else 0
	ul_color: u32, // 0xRRGGBB when TERM_FLAG_UL_CUSTOM is set, else 0
	flags:    u16, // TERM_FLAG_*, never WIDE_LEAD / WIDE_CONT (those are per cell)
	ul_style: Term_Underline_Style,
	pad:      u8,
}

Term_Cell_Meta :: bit_field u16 {
	link_id:   u16  | 13, // 0 = none, 1..N index into Term_Session.hyperlinks (TERM_MAX_HYPERLINKS)
	soft_wrap: bool | 1,  // on a row's last cell: the line did not end here, it carries on in the next row
	wide_lead: bool | 1,
	wide_cont: bool | 1,
}

Term_Cell :: struct {
	ch:         rune,
	style:      u16, // index into Term_Session.styles; 0 is the default style
	using meta: Term_Cell_Meta,
}

#assert(size_of(Term_Cell) == 8)
#assert(size_of(Term_Style) == 16)
#assert(TERM_MAX_HYPERLINKS < 1 << 13)

TERM_STYLE_MAX :: 65535

TERM_FLAG_WIDE :: TERM_FLAG_WIDE_LEAD | TERM_FLAG_WIDE_CONT
TERM_FLAG_CELL :: TERM_FLAG_WIDE | TERM_FLAG_SOFT_WRAP // of a cell, never of a style

// The attributes of a cell, with the wide flags folded back into `flags`.
term_cell_attrs :: #force_inline proc(ts: ^Term_Session, c: Term_Cell) -> Term_Style {
	s := ts.styles[c.style] if int(c.style) < len(ts.styles) else Term_Style{}
	if c.wide_lead do s.flags |= TERM_FLAG_WIDE_LEAD
	if c.wide_cont do s.flags |= TERM_FLAG_WIDE_CONT
	return s
}

// Unused color slots are zeroed so equal-looking styles share one id.
term_style_normalize :: #force_inline proc(s: Term_Style) -> Term_Style {
	n := s
	n.flags &~= TERM_FLAG_CELL
	if n.flags & TERM_FLAG_FG_CUSTOM == 0 do n.fg = 0
	if n.flags & TERM_FLAG_BG_CUSTOM == 0 do n.bg = 0
	if n.flags & TERM_FLAG_UL_CUSTOM == 0 do n.ul_color = 0
	n.pad = 0
	return n
}

// Id of a style, adding it to the table. When the table is full, ids no cell uses any more are
// reclaimed; if every id is still live (65,535 distinct styles on screen and in scrollback) the
// cell falls back to the default style.
term_style_intern :: proc(ts: ^Term_Session, s: Term_Style) -> u16 {
	n := term_style_normalize(s)
	if n == {} do return 0
	if len(ts.styles) == 0 do append(&ts.styles, Term_Style{})
	if id := term_style_find(ts, n); id != 0 do return id
	if len(ts.styles) >= TERM_STYLE_MAX {
		term_style_gc(ts)
		if len(ts.styles) >= TERM_STYLE_MAX do return 0
	}
	id := u16(len(ts.styles))
	append(&ts.styles, n)
	if len(ts.style_ids) < 2 * len(ts.styles) {
		term_style_rehash(ts)
	} else {
		term_style_slot_put(ts.style_ids[:], n, id)
	}
	return id
}

// Open addressing over ids (0 = empty slot), at most half full. Odin's generic map hashed the
// 16-byte key byte by byte; this is two multiplies.
@(private = "file")
term_style_hash :: #force_inline proc(s: Term_Style) -> u64 {
	w := transmute([2]u64)s
	return ((w[0] * 0x9E3779B97F4A7C15) ~ w[1]) * 0xBF58476D1CE4E5B9
}

@(private = "file")
term_style_eq :: #force_inline proc(a, b: Term_Style) -> bool {
	wa := transmute([2]u64)a
	wb := transmute([2]u64)b
	return wa[0] == wb[0] && wa[1] == wb[1]
}

@(private = "file")
term_style_find :: proc(ts: ^Term_Session, s: Term_Style) -> u16 #no_bounds_check {
	slots := ts.style_ids[:]
	if len(slots) == 0 do return 0
	mask := u64(len(slots) - 1)
	i := (term_style_hash(s) >> 32) & mask
	for {
		id := slots[i]
		if id == 0 do return 0
		if term_style_eq(ts.styles[id], s) do return id
		i = (i + 1) & mask
	}
}

@(private = "file")
term_style_slot_put :: proc(slots: []u16, s: Term_Style, id: u16) {
	mask := u64(len(slots) - 1)
	i := (term_style_hash(s) >> 32) & mask
	for slots[i] != 0 do i = (i + 1) & mask
	slots[i] = id
}

@(private = "file")
term_style_rehash :: proc(ts: ^Term_Session) {
	n := 64
	for n < 2 * len(ts.styles) + 2 do n *= 2
	if len(ts.style_ids) != n do resize(&ts.style_ids, n)
	for &v in ts.style_ids do v = 0
	for st, id in ts.styles do if id > 0 do term_style_slot_put(ts.style_ids[:], st, u16(id))
}

// The pen's style id, interned on first use after the pen changed.
term_pen_style :: #force_inline proc(ts: ^Term_Session) -> u16 #no_bounds_check {
	flags := ts.pen_flags & ~TERM_FLAG_WIDE
	if flags == 0 && ts.pen_ul_style == .None do return 0
	p := Term_Style{
		fg       = ts.pen_fg if (flags & TERM_FLAG_FG_CUSTOM) != 0 else 0,
		bg       = ts.pen_bg if (flags & TERM_FLAG_BG_CUSTOM) != 0 else 0,
		ul_color = ts.pen_ul_color if (flags & TERM_FLAG_UL_CUSTOM) != 0 else 0,
		flags    = flags,
		ul_style = ts.pen_ul_style,
	}
	sid := ts.pen_sid
	if int(sid) < len(ts.styles) && term_style_eq(ts.styles[sid], p) do return sid
	ts.pen_sid = term_style_intern(ts, p)
	return ts.pen_sid
}

// The style erased cells take: the pen's background only (ECMA-48 / xterm "bce").
term_blank_style :: #force_inline proc(ts: ^Term_Session) -> u16 #no_bounds_check {
	if ts.pen_flags & TERM_FLAG_BG_CUSTOM == 0 do return 0
	p := Term_Style{bg = ts.pen_bg, flags = TERM_FLAG_BG_CUSTOM}
	sid := ts.blank_sid
	if int(sid) < len(ts.styles) && term_style_eq(ts.styles[sid], p) do return sid
	ts.blank_sid = term_style_intern(ts, p)
	return ts.blank_sid
}

term_styles_destroy :: proc(ts: ^Term_Session) {
	delete(ts.styles)
	delete(ts.style_ids)
	ts.styles = {}
	ts.style_ids = {}
}

// Rebuilds the table from the ids cells still use and renumbers every cell.
term_style_gc :: proc(ts: ^Term_Session) {
	live := make([]bool, len(ts.styles), context.temp_allocator)
	live[0] = true
	mark :: proc(live: []bool, cells: []Term_Cell) {
		for c in cells do if int(c.style) < len(live) do live[c.style] = true
	}
	mark(live, ts.primary.cells[:])
	mark(live, ts.alt.cells[:])
	mark(live, ts.sync_snapshot.cells[:])
	for line in ts.sb_lines do mark(live, line[:])

	remap := make([]u16, len(ts.styles), context.temp_allocator)
	next := 0
	for keep, old in live {
		if !keep do continue
		ts.styles[next] = ts.styles[old]
		remap[old] = u16(next)
		next += 1
	}
	resize(&ts.styles, next)
	term_style_rehash(ts)

	rewrite :: proc(remap: []u16, cells: []Term_Cell) {
		for &c in cells do c.style = remap[c.style] if int(c.style) < len(remap) else 0
	}
	rewrite(remap, ts.primary.cells[:])
	rewrite(remap, ts.alt.cells[:])
	rewrite(remap, ts.sync_snapshot.cells[:])
	for line in ts.sb_lines do rewrite(remap, line[:])
	// Pooled rows are overwritten whole before reuse; the ring outside the window likewise.
	ts.pen_sid = 0
	ts.blank_sid = 0
}

@(test)
test_style_table_interns_and_reclaims :: proc(t: ^testing.T) {
	ts := term_session_create(8, 2)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("\x1b[38;2;1;2;3mA\x1b[0mB\x1b[38;2;1;2;3mC"))
	sc := &ts.primary
	testing.expect_value(t, sc.cells[1].style, u16(0))
	testing.expect(t, sc.cells[0].style != 0)
	testing.expect_value(t, sc.cells[0].style, sc.cells[2].style)
	testing.expect_value(t, term_cell_attrs(ts, sc.cells[0]).fg, u32(0x010203))

	// Fill the table with styles nothing keeps (each cell is overwritten), then one more: the GC
	// reclaims the dead ids and the live ones keep their colors.
	buf: [64]u8
	for i in 0 ..< TERM_STYLE_MAX + 10 {
		s := fmt_sgr_rgb(buf[:], u32(i + 1))
		term_feed(ts, transmute([]u8)s)
	}
	testing.expect(t, len(ts.styles) < TERM_STYLE_MAX)
	last := sc.cells[sc.cur_y * sc.cols + sc.cur_x]
	_ = last
	testing.expect_value(t, term_cell_attrs(ts, sc.cells[0]).fg, u32(0x010203))
	testing.expect_value(t, sc.cells[1].style, u16(0))
}

@(private = "file")
fmt_sgr_rgb :: proc(buf: []u8, v: u32) -> string {
	// "\r\x1b[38;2;R;G;Bmx\x1b[0m" written into col 3 of row 0
	n := copy(buf, "\x1b[1;4H\x1b[38;2;")
	parts := [3]u32{(v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF}
	for p, k in parts {
		digits: [3]u8
		d := 0
		x := p
		for {
			digits[d] = u8('0' + x % 10)
			d += 1
			x /= 10
			if x == 0 do break
		}
		for j := d - 1; j >= 0; j -= 1 {
			buf[n] = digits[j]
			n += 1
		}
		buf[n] = ';' if k < 2 else 'm'
		n += 1
	}
	n += copy(buf[n:], "x\x1b[0m")
	return string(buf[:n])
}
