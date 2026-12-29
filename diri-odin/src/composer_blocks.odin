package diri

import "base:runtime"
import "core:fmt"
import "core:strings"

// ── Quotes in the message box: blocks between the lines ──────────────────────
//
// In the text a quote is one character (inline_images.odin). The box draws it as a block of its own, as
// the sent bubble does (composer_quotes.odin): words before and after it are on their own rows, with no
// newline needed in the text.
//
// The wrapped lines stay what they were, byte ranges of the text: a quote's line is just its character.
// What differs is that line's height (Composer_Rows). The box's height, its scrolling, the caret and the
// pointer all ask these rows where a line is. Without quotes nothing here runs.

CQ_BLOCK_PAD :: f32(4.0) // above and below a block, between it and the words
CQ_CARET_OUT :: f32(5.0) // how far left of a block the caret stands, where no line of words ends before it
CQ_X_ROOM    :: f32(22.0) // at a block's right edge, for its ✕

// A quote that is in the box starts at byte i.
quote_tok_at :: proc(s: string, i: int) -> bool {
	if i < 0 || i >= len(s) || s[i] != 0xF4 do return false
	key, ok := inline_tok_at(s, i)
	return ok && inline_key_is_draft(key) && composer_quote_for(key) != nil
}

// Where the next one at or after `from` starts, or -1.
@(private = "file")
quote_tok_next :: proc(s: string, from: int) -> int {
	for i := from; i < len(s); i += 1 {
		j := strings.index_byte(s[i:], 0xF4)
		if j < 0 do return -1
		i += j
		if quote_tok_at(s, i) do return i
	}
	return -1
}

composer_has_blocks :: proc(f: ^Text_Field, full: string) -> bool {
	return composer_has_parts(f) && g_cq.n > 0 && quote_tok_next(full, 0) >= 0
}

// The box's text with what the input method is composing in its place.
composer_live_text :: proc(f: ^Text_Field) -> string {
	txt := field_str(f)
	if f.marked_len == 0 do return txt
	c := field_cursor(f)
	return fmt.tprintf("%s%s%s", txt[:c], field_marked(f), txt[c:])
}

// ── Lines ────────────────────────────────────────────────────────────────────

@(private = "file")
Block_Wrap :: struct {
	hash:      u64,
	keys:      int,
	n:         int,
	atlas_gen: u32,
	fonts:     u32, // text_fonts_gen
	w, pt:     f32,
	lines:     [dynamic]Composer_Wrapped_Line,
}

@(private = "file")
g_block_wrap: [6]Block_Wrap // the box's height, what it draws, a width on its way out, and the panes without the focus
@(private = "file")
g_block_wrap_next: int

// Wraps text that holds quotes. The words between two quotes wrap as they would alone; a newline right
// before a quote only ends their last line. After the last quote there is always a line to write on.
composer_wrap_around_quotes :: proc(f: ^Text_Field, full: string, max_w, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) {
	clear(out)
	avail := max(40.0, max_w)
	toks: []Mention_Token
	if f.marked_len == 0 && len(full) == f.len && raw_data(full) == raw_data(field_bytes(f)) do toks = composer_mention_tokens(f)
	keep := len(toks) == 0 && wrap_on_main_thread()
	hash: u64
	keys: int
	atlas_gen: u32
	if keep {
		hash = text_hash(full)
		atlas_gen = diri_os_atlas_gen()
		for q in g_cq.q[:g_cq.n] do keys = keys * 257 + q.key
		for &k in g_block_wrap do if k.n == len(full) && k.hash == hash && k.keys == keys && k.atlas_gen == atlas_gen && k.fonts == text_fonts_gen() && k.w == avail && k.pt == pt {
			append(out, ..k.lines[:])
			return
		}
	}
	lo := 0
	for {
		at := quote_tok_next(full, lo)
		hi := at >= 0 ? at : len(full)
		if at < 0 || hi > lo {
			if at >= 0 && full[hi - 1] == '\n' do hi -= 1
			if len(toks) > 0 {
				composer_wrap_mentions(full, lo, hi, toks, avail, pt, out)
			} else {
				from := len(out)
				composer_wrap_fresh(full[lo:hi], avail, pt, out, nil)
				for &ln in out[from:] do ln.start, ln.end = ln.start + lo, ln.end + lo
			}
		}
		if at < 0 do break
		append(out, Composer_Wrapped_Line{at, at + 4})
		lo = at + 4
	}
	if keep {
		k := &g_block_wrap[g_block_wrap_next]
		g_block_wrap_next = (g_block_wrap_next + 1) % len(g_block_wrap)
		if k.lines == nil do k.lines = make([dynamic]Composer_Wrapped_Line, 0, 32, runtime.heap_allocator())
		clear(&k.lines)
		append(&k.lines, ..out[:])
		k.hash, k.keys, k.n, k.atlas_gen, k.fonts, k.w, k.pt = hash, keys, len(full), atlas_gen, text_fonts_gen(), avail, pt
	}
}

// ── Rows ─────────────────────────────────────────────────────────────────────

Composer_Block_Row :: struct {
	line: int, // which wrapped line
	key:  int, // its quote
	h:    f32, // the row's height
}

Composer_Rows :: struct {
	lines:  int,
	blocks: [CQ_CAP]Composer_Block_Row,
	n:      int,
}

composer_rows :: proc(f: ^Text_Field, full: string, lines: []Composer_Wrapped_Line, w: f32) -> (rows: Composer_Rows) {
	rows.lines = len(lines)
	if !composer_has_parts(f) || g_cq.n == 0 do return
	for ln, i in lines {
		if ln.end - ln.start != 4 || rows.n == CQ_CAP || !quote_tok_at(full, ln.start) do continue
		key, _ := inline_tok_at(full, ln.start)
		h, _ := composer_block_size(composer_quote_for(key), w)
		rows.blocks[rows.n] = {i, key, h + CQ_BLOCK_PAD * 2}
		rows.n += 1
	}
	return
}

composer_rows_block :: proc(rows: ^Composer_Rows, line: int) -> ^Composer_Block_Row {
	for &b in rows.blocks[:rows.n] do if b.line == line do return &b
	return nil
}

// Top of a line, from the top of the text; of the line after the last, the text's height.
composer_rows_top :: proc(rows: ^Composer_Rows, line: int) -> f32 {
	y := f32(line) * COMPOSER_LINE_H
	for b in rows.blocks[:rows.n] do if b.line < line do y += b.h - COMPOSER_LINE_H
	return y
}

composer_rows_h :: proc(rows: ^Composer_Rows) -> f32 {
	return composer_rows_top(rows, max(1, rows.lines))
}

// The line at height y.
composer_rows_at :: proc(rows: ^Composer_Rows, y: f32) -> int {
	y := y
	for b in rows.blocks[:rows.n] {
		top := f32(b.line) * COMPOSER_LINE_H
		if y < top do break
		if y < top + b.h do return b.line
		y -= b.h - COMPOSER_LINE_H
	}
	return clamp(int(y / COMPOSER_LINE_H), 0, max(0, rows.lines - 1))
}

// The line the caret at byte `pos` is on, when the lines around it say `line`. Between words and a quote
// it stays after the words; left of a quote only when no words end there.
composer_rows_caret_line :: proc(rows: ^Composer_Rows, lines: []Composer_Wrapped_Line, line, pos: int) -> int {
	if line < 1 || composer_rows_block(rows, line) == nil || pos != lines[line].start do return line
	if lines[line - 1].end == pos && composer_rows_block(rows, line - 1) == nil do return line - 1
	return line
}

// Where the text may draw: with quotes, a little to the left too, for the caret beside one.
composer_text_clip :: proc(f: ^Text_Field, r: Rect) -> Rect {
	if !composer_has_parts(f) || g_cq.n == 0 do return r
	return Rect{r.x - CQ_CARET_OUT, r.y, r.w + CQ_CARET_OUT, r.h}
}

// The quote at height `y` in the text drawn at `r`: its byte, or -1.
composer_block_at_point :: proc(f: ^Text_Field, r: Rect, y: f32) -> int {
	txt := field_str(f)
	if !composer_has_blocks(f, txt) do return -1
	scratch := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	w := composer_wrap_w(r.w)
	lines := composer_wrap_slice_for_field(f, txt, w, COMPOSER_FONT_PT, &scratch)
	rows := composer_rows(f, txt, lines, w)
	b := composer_rows_block(&rows, composer_rows_at(&rows, y - r.y + f.scroll_y))
	return b != nil ? lines[b.line].start : -1
}
