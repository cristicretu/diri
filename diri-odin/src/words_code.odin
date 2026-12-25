package diri

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// ── Fenced code in chat ──────────────────────────────────────────────────────
// The body of a code block: the diff pane's tokenizer (diff_syntax.odin) picked by the fence's
// language, row tints for ```diff, sideways scroll for lines wider than the block (the table
// scroller, words_table_scroll.odin) or, in a chat reply, wrapped lines, and which block was just copied.
//
// A frame tokenizes only the rows on screen. What it needs from the rows above (an open comment,
// the file a diff is in) and the widest line are worked out once per content and kept in a small
// fixed cache, with a checkpoint every WORDS_CODE_STRIDE lines.

WORDS_CODE_PAD    :: f32(14.0)
WORDS_CODE_FADE   :: f32(40.0) // text dissolves over this much of an edge that hides more
WORDS_CODE_STRIDE :: 16
WORDS_CODE_MARKS  :: 128
WORDS_CODE_PIECE  :: 160 // bytes shaped at once; draw_text holds 256 glyphs
WORDS_CODE_LINE_MAX :: 4000 // a longer line draws without colours
WORDS_CODE_GUTTER :: f32(12.0) // between a wrapped block's line numbers and its text

Code_Row_Kind :: enum u8 {
	Plain,
	Meta, // diff headers
	Hunk, // @@ -1,3 +1,4 @@
	Add,
	Del,
}

// What a row inherits from the rows above it.
Code_State :: struct {
	syn, syn_old: Syn_State, // a diff's removed lines carry their own
	lang:         Syn_Lang,
}

@(private = "file")
Code_Mark :: struct {
	hash: u64, // of everything above line i * WORDS_CODE_STRIDE
	wide: f32, // the widest line above it
	st:   Code_State,
}

@(private = "file")
Code_Info :: struct {
	hash:  u64, // of the whole block
	wide:  f32,
	marks: [WORDS_CODE_MARKS]Code_Mark,
}

@(private = "file", thread_local)
g_code_info: [64]Code_Info // thread_local: tests draw on several threads

// Is this fence a patch, and what is the code in it? "diff-ts" names both.
code_fence_lang :: proc(fence: string) -> (lang: Syn_Lang, is_diff: bool) {
	f := fence
	for p in ([?]string{"diff", "patch", "udiff"}) {
		if len(f) < len(p) || !strings.equal_fold(f[:len(p)], p) do continue
		if len(f) == len(p) do return .None, true
		if f[len(p)] == '-' || f[len(p)] == ':' || f[len(p)] == ',' do return syn_lang_from_fence(f[len(p) + 1:]), true
	}
	return syn_lang_from_fence(f), false
}

code_diff_row_kind :: proc(lines: []string, i: int) -> Code_Row_Kind {
	ln := lines[i]
	if len(ln) == 0 do return .Plain
	switch ln[0] {
	case '+':
		if strings.has_prefix(ln, "+++ ") && i > 0 && strings.has_prefix(lines[i - 1], "--- ") do return .Meta
		return .Add
	case '-':
		// "--- a/x" only above "+++ b/x": alone it is a removed "-- " comment.
		if strings.has_prefix(ln, "--- ") && i + 1 < len(lines) && strings.has_prefix(lines[i + 1], "+++ ") do return .Meta
		return .Del
	case '@':
		if strings.has_prefix(ln, "@@") do return .Hunk
	case '\\':
		return .Meta
	case ' ':
		return .Plain
	}
	for p in ([?]string{"diff --git ", "new file mode ", "deleted file mode ", "old mode ", "new mode ", "similarity index ", "rename from ", "rename to ", "Binary files "}) {
		if strings.has_prefix(ln, p) do return .Meta
	}
	if strings.has_prefix(ln, "index ") && strings.contains(ln, "..") do return .Meta
	return .Plain
}

// Tokenizes line `i`, moving `st` past it. Spans count bytes from the start of the line, the sign
// of a diff row included.
code_row_step :: proc(lines: []string, i: int, is_diff: bool, st: ^Code_State, out: ^[dynamic]Syn_Span) -> Code_Row_Kind {
	ln := lines[i]
	if !is_diff {
		if len(ln) <= WORDS_CODE_LINE_MAX do st.syn = syn_tokenize_line(st.lang, ln, st.syn, out)
		return .Plain
	}
	kind := code_diff_row_kind(lines, i)
	#partial switch kind {
	case .Meta:
		if strings.has_prefix(ln, "--- ") || strings.has_prefix(ln, "+++ ") || strings.has_prefix(ln, "diff --git ") {
			path := ln[strings.last_index_byte(ln, ' ') + 1:]
			if ln[0] != 'd' {
				path = ln[4:]
				if tab := strings.index_byte(path, '\t'); tab >= 0 do path = path[:tab]
			}
			if l := syn_lang_for_path(strings.trim_space(path)); l != .None do st.lang = l
		}
		st.syn, st.syn_old = .None, .None
		return kind
	case .Hunk:
		st.syn, st.syn_old = .None, .None
		return kind
	}
	if len(ln) == 0 || len(ln) > WORDS_CODE_LINE_MAX do return kind
	skip := kind != .Plain || ln[0] == ' ' ? 1 : 0
	from := len(out)
	#partial switch kind {
	case .Del: st.syn_old = syn_tokenize_line(st.lang, ln[skip:], st.syn_old, out)
	case .Add: st.syn = syn_tokenize_line(st.lang, ln[skip:], st.syn, out)
	case:
		st.syn = syn_tokenize_line(st.lang, ln[skip:], st.syn, out)
		st.syn_old = st.syn
	}
	for &sp in out[from:] do sp.start += u32(skip)
	return kind
}

// The next piece of `s` from `i`: a run of tabs, or text short enough to shape in one go.
@(private = "file")
code_piece_end :: proc(s: string, i, hi: int) -> int {
	j := i
	if s[i] == '\t' {
		for j < hi && s[j] == '\t' do j += 1
		return j
	}
	for j < hi && j - i < WORDS_CODE_PIECE && s[j] != '\t' do j += 1
	for j < hi && j > i + 1 && (s[j] & 0xC0) == 0x80 do j -= 1
	return j
}

code_line_width :: proc(s: string, pt: f32) -> f32 {
	w: f32
	for i := 0; i < len(s); {
		j := code_piece_end(s, i, len(s))
		w += measure_text(s[i:j], pt, .Mono)
		i = j
	}
	return w
}

// Lines of a fence sit one after another in the reply: hashed together, not one by one.
@(private = "file")
code_hash :: proc(h: u64, lines: []string) -> u64 {
	h := h
	for i := 0; i < len(lines); {
		p := raw_data(lines[i])
		n := len(lines[i])
		i += 1
		if p != nil do for i < len(lines) && raw_data(lines[i]) == p[n + 1:] {
			n += 1 + len(lines[i])
			i += 1
		}
		h = (h ~ text_hash(string(p[:n]))) * 0x9E3779B97F4A7C15 + u64(i)
	}
	return h
}

// While a block streams in, only what follows the last checkpoint that still holds is read again.
@(private = "file")
code_info :: proc(key: u64, fence: string, lines: []string, pt: f32, lang: Syn_Lang, is_diff: bool) -> ^Code_Info {
	e := &g_code_info[(key >> 8) % len(g_code_info)]
	h := (text_hash(fence) ~ u64(transmute(u32)pt) << 20 ~ u64(g_code_font_gen)) | 1
	whole := code_hash(h, lines)
	if e.hash == whole do return e
	st := Code_State{lang = lang}
	wide: f32
	toks := make([dynamic]Syn_Span, 0, 64, context.temp_allocator)
	for from := 0; from < len(lines); from += WORDS_CODE_STRIDE {
		m := from / WORDS_CODE_STRIDE
		if m < WORDS_CODE_MARKS {
			if e.marks[m].hash == h {
				wide, st = e.marks[m].wide, e.marks[m].st
			} else {
				e.marks[m] = {h, wide, st}
			}
		}
		to := min(from + WORDS_CODE_STRIDE, len(lines))
		h = code_hash(h, lines[from:to])
		if to < len(lines) && m + 1 < WORDS_CODE_MARKS && e.marks[m + 1].hash == h do continue // the next checkpoint knows these lines
		for i in from ..< to {
			wide = max(wide, code_line_width(lines[i], pt))
			clear(&toks)
			_ = code_row_step(lines, i, is_diff, &st, &toks)
		}
	}
	e.hash, e.wide = whole, wide
	return e
}

// ── Wrapped lines ────────────────────────────────────────────────────────────
// A block in a chat reply lays a line too long for it out in rows; Wrap in its header turns that
// off, and the block scrolls sideways instead. A row ends after a space, or inside a word only when
// the word alone is wider than the block. In a block where something wraps, each line has its number
// on its first row, so a wrapped row reads apart from a real line break; a lone line needs none.
// Which blocks were unwrapped lasts for the app run. Rows are kept for the blocks seen last and
// redone from the first line that changed, so a block streaming in wraps only its last line again.

@(private = "file")
CODE_WRAP_SLOTS :: 64

@(private = "file")
Code_Wrap :: struct {
	key:    u64, // the block (code_wrap_key); 0 = free
	used:   u64,
	whole:  u64, // of the lines, width, size and font the rows are for
	w, pt:  f32, // w: a row's width
	font:   u32,
	gutter: f32, // the line numbers' room
	wraps:  bool, // some line is too long; if not, the rows are the lines and first, starts are empty
	sums:   [dynamic]u64, // of each line
	wides:  [dynamic]f32, // how wide each line is
	first:  [dynamic]u32, // each line's first row
	starts: [dynamic]u32, // the byte of its line each row starts at
}

@(private = "file", thread_local)
g_code_wraps: [CODE_WRAP_SLOTS]Code_Wrap // thread_local: tests draw on several threads
@(private = "file", thread_local)
g_code_wrap_tick: u64
@(private = "file", thread_local)
g_code_wrap_rev: u64
@(private = "file", thread_local)
g_code_unwrapped: [dynamic]u64 // the blocks Wrap was turned off for

// The chat message being laid out, for code_wrap_key; 0 outside a chat, where nothing wraps.
@(thread_local)
g_code_wrap_text: u64

// Names a chat message for its blocks' Wrap: two replies with the same block wrap on their own.
code_wrap_text_key :: proc(thread_id: string, m: ^Store_Message) -> u64 {
	h := text_hash(thread_id) ~ text_hash(m.jid) * 0x9E3779B97F4A7C15
	return (h ~ u64(m.started_at) * 0xC2B2AE3D27D4EB4F) | 1
}

// A block by where its fence starts in the message, which stays put while the message streams.
code_wrap_key :: proc(at: int) -> u64 {
	if g_code_wrap_text == 0 do return 0
	return (g_code_wrap_text ~ u64(at + 1) * 0x9E3779B97F4A7C15) | 1
}

// Changes whenever a block wraps or unwraps, for the height caches.
code_wrap_rev :: proc() -> u64 {
	return g_code_wrap_rev
}

code_wrap_on :: proc(key: u64) -> bool {
	if key == 0 do return false
	for k in g_code_unwrapped do if k == key do return false
	return true
}

code_wrap_toggle :: proc(key: u64) {
	if key == 0 do return
	g_code_wrap_rev += 1
	for k, i in g_code_unwrapped do if k == key {
		unordered_remove(&g_code_unwrapped, i)
		return
	}
	if raw_data(g_code_unwrapped) == nil do g_code_unwrapped = make([dynamic]u64, 0, 16, runtime.heap_allocator())
	append(&g_code_unwrapped, key)
}

@(private = "file")
code_gutter_w :: proc(n: int, pt: f32) -> f32 {
	digits := 1
	for m := n; m >= 10; m /= 10 do digits += 1
	return f32(digits) * measure_text("0", pt, .Mono) + WORDS_CODE_GUTTER
}

// Appends where the rows of `s` start, the first at 0.
code_wrap_line :: proc(s: string, w, pt: f32, out: ^[dynamic]u32) {
	append(out, 0)
	x: f32
	row := 0
	for i := 0; i < len(s); {
		j := i
		for j < len(s) && s[j] != ' ' && s[j] != '\t' do j += 1
		if j > i {
			ww := code_line_width(s[i:j], pt)
			if x + ww > w && i > row {
				append(out, u32(i))
				row, x = i, 0
			}
			if x + ww <= w {
				x += ww
			} else { // wider than a row: it breaks where it reaches the edge
				for k := i; k < j; {
					_, n := utf8.decode_rune_in_string(s[k:j])
					cw := measure_text(s[k:k + n], pt, .Mono)
					if x + cw > w && k > row {
						append(out, u32(k))
						row, x = k, 0
					}
					x += cw
					k += n
				}
			}
		}
		k := j // spaces stay at the end of their row, past the edge if they must
		for k < len(s) && (s[k] == ' ' || s[k] == '\t') do k += 1
		if k > j do x += code_line_width(s[j:k], pt)
		i = k
	}
}

// The rows of a block `w` wide, or nil when each line is a row: Wrap is off, or every line fits.
@(private = "file")
code_wrap_layout :: proc(key: u64, lines: []string, pt, w: f32) -> ^Code_Wrap {
	if len(lines) == 0 || !code_wrap_on(key) do return nil
	e := &g_code_wraps[0]
	for &c in g_code_wraps {
		if c.key == key {
			e = &c
			break
		}
		if c.used < e.used do e = &c // the one seen longest ago makes room
	}
	g_code_wrap_tick += 1
	e.key, e.used = key, g_code_wrap_tick
	whole := code_hash((u64(transmute(u32)w) ~ u64(transmute(u32)pt) << 32 ~ u64(g_code_font_gen) << 16) | 1, lines)
	if whole == e.whole do return e.wraps ? e : nil
	if raw_data(e.sums) == nil { // kept for the app run, not by whoever drew first
		e.sums = make([dynamic]u64, 0, 64, runtime.heap_allocator())
		e.wides = make([dynamic]f32, 0, 64, runtime.heap_allocator())
		e.first = make([dynamic]u32, 0, 64, runtime.heap_allocator())
		e.starts = make([dynamic]u32, 0, 64, runtime.heap_allocator())
	}

	// Lines that stayed keep their width, and their rows if those are as wide as before.
	keep := 0
	if e.pt == pt && e.font == g_code_font_gen {
		for keep < min(len(lines), len(e.sums)) && e.sums[keep] == text_hash(lines[keep]) do keep += 1
	}
	resize(&e.sums, keep)
	resize(&e.wides, keep)
	for ln in lines[keep:] {
		append(&e.sums, text_hash(ln))
		append(&e.wides, code_line_width(ln, pt))
	}
	widest: f32
	for x in e.wides do widest = max(widest, x)
	room := w - WORDS_CODE_PAD * 2
	e.whole, e.pt, e.font = whole, pt, g_code_font_gen
	e.wraps = widest > room + 0.5
	if !e.wraps {
		clear(&e.first)
		clear(&e.starts)
		return nil
	}
	e.gutter = len(lines) > 1 ? code_gutter_w(len(lines), pt) : 0
	rw := max(pt, room - e.gutter)
	keep = e.w == rw ? min(keep, len(e.first)) : 0
	if keep < len(e.first) do resize(&e.starts, int(e.first[keep]))
	resize(&e.first, keep)
	e.w = rw
	for i in keep ..< len(lines) {
		append(&e.first, u32(len(e.starts)))
		if e.wides[i] <= rw {
			append(&e.starts, 0)
		} else {
			code_wrap_line(lines[i], rw, pt, &e.starts)
		}
	}
	return e
}

// Rows a block `w` wide takes: one per line unless it wraps.
code_block_rows :: proc(wkey: u64, lines: []string, pt, w: f32) -> int {
	e := code_wrap_layout(wkey, lines, pt, w)
	return e != nil ? len(e.starts) : len(lines)
}

// The line row `row` belongs to.
@(private = "file")
code_wrap_line_of :: proc(e: ^Code_Wrap, row: int) -> int {
	lo, hi := 0, len(e.first)
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if int(e.first[mid]) <= row {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

// How much of an edge fade hides a glyph centred at `x`: 1 = all of it shows.
code_fade_alpha :: proc(x, left, right, scroll, over: f32) -> f32 {
	if over <= 0.5 do return 1
	kl := clamp(scroll / WORDS_CODE_FADE, 0, 1)
	kr := clamp((over - scroll) / WORDS_CODE_FADE, 0, 1)
	return (1 - kl * (1 - clamp((x - left) / WORDS_CODE_FADE, 0, 1))) * (1 - kr * (1 - clamp((right - x) / WORDS_CODE_FADE, 0, 1)))
}

@(private = "file")
code_draw_run :: proc(dl: ^Draw_List, s: string, lo, hi: int, x, baseline, left, right, pt: f32, col: Color) -> f32 {
	cx := x
	for i := lo; i < hi && cx < right; {
		j := code_piece_end(s, i, hi)
		w := measure_text(s[i:j], pt, .Mono)
		if s[i] != '\t' && cx + w > left do draw_text(dl, s[i:j], cx, baseline, pt, col, .Mono)
		cx += w
		i = j
	}
	return cx
}

// Bytes [lo, hi) of line `ln` from `x`, in the colours of its tokens; a diff's sign first.
@(private = "file")
code_draw_span :: proc(dl: ^Draw_List, ln: string, toks: []Syn_Span, lo, hi: int, x, baseline, left, right, pt: f32, base, sign: Color, th: ^Theme) {
	cx := x
	pos := lo
	if sign[3] > 0 && lo == 0 && hi > 0 {
		cx = code_draw_run(dl, ln, 0, 1, cx, baseline, left, right, pt, sign)
		pos = 1
	}
	for t in toks {
		s0 := clamp(int(t.start), pos, hi)
		s1 := clamp(int(t.start + t.len), s0, hi)
		cx = code_draw_run(dl, ln, pos, s0, cx, baseline, left, right, pt, base)
		cx = code_draw_run(dl, ln, s0, s1, cx, baseline, left, right, pt, td_syn_color(th, t.class, base))
		pos = s1
		if cx >= right do break
	}
	if cx < right do code_draw_run(dl, ln, pos, hi, cx, baseline, left, right, pt, base)
}

// The rows of a code block across the whole card `body` (text keeps WORDS_CODE_PAD from its
// edges). `key` names the block for its sideways scroll, `wkey` for its Wrap (code_wrap_key).
// Returns how much wider than the card its widest line is.
words_code_rows :: proc(dl: ^Draw_List, body: Rect, fence: string, lines: []string, pt, lh: f32, th: ^Theme, mx, my: f32, blocked: bool, wi: ^Words_Interact, sel: ^Words_Selection, key: u64, wkey: u64 = 0) -> (over: f32) {
	if len(lines) == 0 do return 0
	lang, is_diff := code_fence_lang(fence)
	info := code_info(key, fence, lines, pt, lang, is_diff)
	over = max(0, info.wide + WORDS_CODE_PAD * 2 - body.w)
	wrap := code_wrap_layout(wkey, lines, pt, body.w)
	tx := body.x + WORDS_CODE_PAD
	tw: f32 // a wrapped row's width
	if wrap != nil {
		tx += wrap.gutter
		tw = wrap.w
	}
	scroll: f32
	if wrap == nil && over > 0.5 do scroll = clamp(words_table_scroll_get(key), 0, over)

	old := clip_push(dl, body)
	defer dl.clip = old
	old_vp: Rect
	if wi != nil { // text scrolled out of the block can't be hit
		old_vp = wi.clip_vp
		if old_vp.w > 0 && old_vp.h > 0 do wi.clip_vp = rect_intersect(old_vp, body)
	}
	defer if wi != nil do wi.clip_vp = old_vp

	// Rows and lines on screen; all lines while text is selected, so a copy reaches past the
	// window. A wrapped line on screen gives all its rows, so a triple-click takes all of it.
	_, _, _, _, selecting := words_selection_bounds(sel)
	nrows := wrap != nil ? len(wrap.starts) : len(lines)
	row0, row1 := 0, nrows
	first, last := 0, len(lines)
	seen0, seen1 := first, last
	if old.w > 0 && old.h > 0 {
		row0 = clamp(int((old.y - 4 - body.y) / lh), 0, nrows)
		row1 = clamp(int((old.y + old.h + 4 - body.y) / lh) + 1, row0, nrows)
		seen0, seen1 = row0, row1
		if wrap != nil {
			seen0 = row0 < nrows ? code_wrap_line_of(wrap, row0) : len(lines)
			seen1 = row1 > row0 ? code_wrap_line_of(wrap, row1 - 1) + 1 : seen0
		}
		if !selecting do first, last = seen0, seen1
	}

	mark := min(seen0 / WORDS_CODE_STRIDE, WORDS_CODE_MARKS - 1)
	st := info.marks[mark].st
	toks := make([dynamic]Syn_Span, 0, 64, context.temp_allocator)
	if seen0 < len(lines) do for i in mark * WORDS_CODE_STRIDE ..< seen0 {
		clear(&toks)
		_ = code_row_step(lines, i, is_diff, &st, &toks)
	}

	plain := th.text_secondary
	green, red := wl_counts_colors(th)
	right := body.x + body.w
	x := tx - scroll
	for i in first ..< last {
		ln := lines[i]
		r_lo, r_hi := i, i + 1 // its rows
		if wrap != nil {
			r_lo = int(wrap.first[i])
			r_hi = i + 1 < len(wrap.first) ? int(wrap.first[i + 1]) : nrows
		}
		on := i >= seen0 && i < seen1
		base := plain
		sign: Color
		if on {
			clear(&toks)
			#partial switch code_row_step(lines, i, is_diff, &st, &toks) {
			case .Meta, .Hunk: base = th.text_muted
			case .Add: sign = green
			case .Del: sign = red
			}
		}
		for row in r_lo ..< r_hi {
			y := body.y + f32(row) * lh
			lo := wrap != nil ? int(wrap.starts[row]) : 0
			hi := row + 1 < r_hi ? int(wrap.starts[row + 1]) : len(ln)
			if on && row >= row0 && row < row1 {
				baseline := y + lh * 0.5 + pt * 0.35
				if sign[3] > 0 do draw_rect(dl, Rect{body.x + 1, y, body.w - 2, lh}, Color{sign[0], sign[1], sign[2], th.dark ? 0.13 : 0.11})
				if wrap != nil && wrap.gutter > 0 && row == r_lo {
					num := fmt.tprint(i + 1)
					draw_text(dl, num, tx - WORDS_CODE_GUTTER - measure_text(num, pt, .Mono), baseline, pt, th.text_muted, .Mono)
				}
				q0 := dl.count
				code_draw_span(dl, ln, toks[:], lo, hi, x, baseline, body.x, right, pt, base, sign, th)
				if wrap == nil && over > 0.5 do for &q in dl.quads[q0:dl.count] do q.a *= code_fade_alpha(q.x + q.w * 0.5, body.x, right, scroll, over)
			}
			if sel == nil && wi == nil do continue
			// Reaches the right edge of the block, so a drag that ends past a short line takes all of it.
			lr := Rect{x, y, wrap != nil ? tw : max(body.w - WORDS_CODE_PAD * 2 + scroll, info.wide), lh}
			if _, _, hx0, hx1, hit := words_run_selection_slice(lr, y + (wi != nil ? wi.scroll_off : 0), ln[lo:hi], pt, .Mono, sel); hit {
				draw_rect(dl, Rect{hx0, y, max(2.0, hx1 - hx0), lh}, theme_tok(th, .Selection), 1.5)
			}
			words_record_run(wi, lr, ln[lo:hi], pt, .Mono, code_line = i32(i + 1), cont = row > r_lo)
		}
	}
	if wrap == nil && over > 0.5 {
		words_table_record_hit(dl, body, key, over, sel != nil)
		if !blocked && rect_contains(body, mx, my) do words_table_thumb(dl, Rect{body.x, body.y, body.w, body.h + 8.0}, scroll, over, th)
	}
	return over
}

// ── "Copied" ─────────────────────────────────────────────────────────────────
// One block at a time says so: the one whose button was pressed, found again by its first lines
// and where it sits in the chat (two blocks can hold the same text). The place follows the block
// as it drifts; the label goes back by itself.

COPIED_SEC :: 1.8

Copied_Block :: struct {
	key:   u64,
	y_doc: f32,
	until: f64, // app time
}

g_copied_block: Copied_Block

copied_block_is :: proc(c: ^Copied_Block, key: u64, y_doc: f32, now: f64) -> bool {
	if c.key == 0 || c.key != key || now >= c.until || abs(y_doc - c.y_doc) > 24.0 do return false
	c.y_doc = y_doc
	return true
}

words_mark_copied :: proc(key: u64, y_doc: f32) {
	g_copied_block = {key, y_doc, g_app.elapsed_sec + COPIED_SEC}
	copy_sheen_start(.Card, key, y_doc) // copy_sheen.odin
}

// `y` is the top of the block's Copy button on screen.
words_is_copied :: proc(wi: ^Words_Interact, key: u64, y: f32) -> bool {
	if wi == nil || !copied_block_is(&g_copied_block, key, y + wi.scroll_off, g_app.elapsed_sec) do return false
	diri_os_request_render_after(f64(g_copied_block.until - g_app.elapsed_sec) * 1000.0 + 4.0) // no frames in between
	return true
}
