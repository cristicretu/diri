package diri

import "core:strings"
import "core:unicode/utf8"

// ── Combining marks kept with their character ─────────────────────────────────
// A cell holds one codepoint. A character with marks on it (Thai ตู or ที่, Hindi कि, e + U+0301)
// is stored once per session as its UTF-8 text in `ts.clusters`, and the cell's `ch` holds
// TERM_CLUSTER_BASE + its index. Codepoints end at U+10FFFF, so no real character is mistaken for
// a cluster, the 8-byte cell stays as it is, and every path that copies, scrolls or trims cells
// carries the marks along for free.
//
// Read a cell's text with term_cell_text, never utf8.encode_rune(c.ch). Code that only compares
// `ch` with ASCII or box-drawing characters needs no change: a cluster equals none of them.

TERM_CLUSTER_BASE :: rune(0x110000)
// Distinct clusters a session remembers. Thai text uses a few hundred; past the cap new marks are
// dropped, which is how every mark was handled before.
TERM_CLUSTER_MAX :: 1 << 16
// Longest cluster in bytes (a base and up to about eight marks).
TERM_CLUSTER_BYTES :: 32

term_rune_is_cluster :: #force_inline proc(r: rune) -> bool {
	return r >= TERM_CLUSTER_BASE
}

// The UTF-8 text of a cell's character, marks included. `buf` backs single codepoints.
term_cell_text :: proc(ts: ^Term_Session, ch: rune, buf: ^[4]u8) -> string {
	r := ch
	if r >= TERM_CLUSTER_BASE {
		i := int(r - TERM_CLUSTER_BASE)
		if ts != nil && i < len(ts.clusters) do return ts.clusters[i]
		r = utf8.RUNE_ERROR
	}
	enc, n := utf8.encode_rune(r)
	buf^ = enc
	return string(buf[:n])
}

// The character a cluster starts with (itself for a plain codepoint).
term_cell_base_rune :: proc(ts: ^Term_Session, r: rune) -> rune {
	if r < TERM_CLUSTER_BASE do return r
	i := int(r - TERM_CLUSTER_BASE)
	if ts == nil || i >= len(ts.clusters) do return utf8.RUNE_ERROR
	b, _ := utf8.decode_rune_in_string(ts.clusters[i])
	return b
}

term_write_cell_rune :: proc(sb: ^strings.Builder, ts: ^Term_Session, r: rune) {
	if r < TERM_CLUSTER_BASE {
		strings.write_rune(sb, r)
		return
	}
	buf: [4]u8
	strings.write_string(sb, term_cell_text(ts, r, &buf))
}

term_cluster_intern :: proc(ts: ^Term_Session, s: string) -> (rune, bool) {
	if id, ok := ts.cluster_ids[s]; ok do return TERM_CLUSTER_BASE + rune(id), true
	if len(ts.clusters) >= TERM_CLUSTER_MAX do return 0, false
	c := strings.clone(s)
	id := u32(len(ts.clusters))
	append(&ts.clusters, c)
	ts.cluster_ids[c] = id
	return TERM_CLUSTER_BASE + rune(id), true
}

// `ch` with the mark added on top; `ch` unchanged when the cluster would be too long or the
// session has no room for another.
term_cluster_add_mark :: proc(ts: ^Term_Session, ch: rune, mark: rune) -> rune {
	tmp: [4]u8
	cur := term_cell_text(ts, ch, &tmp)
	enc, n := utf8.encode_rune(mark)
	if len(cur) + n > TERM_CLUSTER_BYTES do return ch
	buf: [TERM_CLUSTER_BYTES]u8
	copy(buf[:], cur)
	copy(buf[len(cur):], enc[:n])
	r, ok := term_cluster_intern(ts, string(buf[:len(cur) + n]))
	return r if ok else ch
}

// Puts a combining mark on the character just printed: the cell left of the cursor, or the cursor's
// own cell while a wrap is pending, or the lead of a wide character. A mark with nothing printed
// before it on the row is dropped, and so are variation selectors: U+FE0F would turn a 1-column ⚠
// into a 2-column emoji glyph.
term_put_mark :: proc(ts: ^Term_Session, sc: ^Term_Screen, mark: rune) #no_bounds_check {
	if (mark >= 0xFE00 && mark <= 0xFE0F) || (mark >= 0xE0100 && mark <= 0xE01EF) do return
	if sc.cur_y < 0 || sc.cur_y >= sc.rows || sc.cols <= 0 do return
	x := sc.cur_x if sc.wrap_next else sc.cur_x - 1
	if x < 0 || x >= sc.cols do return
	row := sc.cells[sc.cur_y * sc.cols:][:sc.cols]
	if row[x].wide_cont && x > 0 do x -= 1
	c := &row[x]
	if c.ch == 0 || c.wide_cont do return
	c.ch = term_cluster_add_mark(ts, c.ch, mark)
	term_screen_mark_row_range(sc, sc.cur_y, x, x + 1)
}

// A spacing character whose glyph reaches into the cell before it: SARA AM is a vowel sign plus a
// ring drawn over the previous consonant (สำ), so clipping it to its own cell loses the ring.
term_rune_hangs_left :: #force_inline proc(r: rune) -> bool {
	return r == 0x0E33 || r == 0x0EB3 // Thai, Lao
}

term_clusters_clear :: proc(ts: ^Term_Session) {
	for s in ts.clusters do delete(s)
	clear(&ts.clusters)
	clear(&ts.cluster_ids)
}

term_clusters_destroy :: proc(ts: ^Term_Session) {
	for s in ts.clusters do delete(s)
	delete(ts.clusters)
	delete(ts.cluster_ids)
}
