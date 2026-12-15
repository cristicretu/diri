package diri

import "core:hash/xxhash"
import "core:strings"

// ── Fenced code in chat ──────────────────────────────────────────────────────
// The body of a code block: the diff pane's tokenizer (diff_syntax.odin) picked by the fence's
// language, row tints for ```diff, sideways scroll for lines wider than the block (the table
// scroller, words_table_scroll.odin), and which block was just copied.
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
		h = (h ~ xxhash.XXH3_64(p[:n])) * 0x9E3779B97F4A7C15 + u64(i)
	}
	return h
}

// While a block streams in, only what follows the last checkpoint that still holds is read again.
@(private = "file")
code_info :: proc(key: u64, fence: string, lines: []string, pt: f32, lang: Syn_Lang, is_diff: bool) -> ^Code_Info {
	e := &g_code_info[(key >> 8) % len(g_code_info)]
	h := (xxhash.XXH3_64(transmute([]u8)fence) ~ u64(transmute(u32)pt) << 20 ~ u64(g_code_font_gen)) | 1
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

// The rows of a code block across the whole card `body` (text keeps WORDS_CODE_PAD from its
// edges). `key` names the block for its sideways scroll.
words_code_rows :: proc(dl: ^Draw_List, body: Rect, fence: string, lines: []string, pt, lh: f32, th: ^Theme, mx, my: f32, blocked: bool, wi: ^Words_Interact, sel: ^Words_Selection, key: u64) {
	if len(lines) == 0 do return
	lang, is_diff := code_fence_lang(fence)
	info := code_info(key, fence, lines, pt, lang, is_diff)
	over := max(0, info.wide + WORDS_CODE_PAD * 2 - body.w)
	scroll: f32
	if over > 0.5 do scroll = clamp(words_table_scroll_get(key), 0, over)

	old := clip_push(dl, body)
	defer dl.clip = old
	old_vp: Rect
	if wi != nil { // text scrolled out of the block can't be hit
		old_vp = wi.clip_vp
		if old_vp.w > 0 && old_vp.h > 0 do wi.clip_vp = rect_intersect(old_vp, body)
	}
	defer if wi != nil do wi.clip_vp = old_vp

	// Rows on screen; all of them while text is selected, so a copy reaches past the window.
	_, _, _, _, selecting := words_selection_bounds(sel)
	first, last := 0, len(lines)
	seen0, seen1 := first, last
	if old.w > 0 && old.h > 0 {
		seen0 = clamp(int((old.y - 4 - body.y) / lh), 0, len(lines))
		seen1 = clamp(int((old.y + old.h + 4 - body.y) / lh) + 1, seen0, len(lines))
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
	x := body.x + WORDS_CODE_PAD - scroll
	for i in first ..< last {
		ln := lines[i]
		y := body.y + f32(i) * lh
		if i >= seen0 && i < seen1 {
			clear(&toks)
			kind := code_row_step(lines, i, is_diff, &st, &toks)
			base := plain
			pos := 0
			baseline := y + lh * 0.5 + pt * 0.35
			sign: Color
			#partial switch kind {
			case .Meta, .Hunk: base = th.text_muted
			case .Add: sign = green
			case .Del: sign = red
			}
			if sign[3] > 0 do draw_rect(dl, Rect{body.x + 1, y, body.w - 2, lh}, Color{sign[0], sign[1], sign[2], th.dark ? 0.13 : 0.11})
			q0 := dl.count
			cx := x
			if sign[3] > 0 {
				cx = code_draw_run(dl, ln, 0, 1, cx, baseline, body.x, right, pt, sign)
				pos = 1
			}
			for t in toks {
				s0 := clamp(int(t.start), pos, len(ln))
				s1 := clamp(int(t.start + t.len), s0, len(ln))
				cx = code_draw_run(dl, ln, pos, s0, cx, baseline, body.x, right, pt, base)
				cx = code_draw_run(dl, ln, s0, s1, cx, baseline, body.x, right, pt, td_syn_color(th, t.class, base))
				pos = s1
				if cx >= right do break
			}
			if cx < right do code_draw_run(dl, ln, pos, len(ln), cx, baseline, body.x, right, pt, base)
			if over > 0.5 do for &q in dl.quads[q0:dl.count] do q.a *= code_fade_alpha(q.x + q.w * 0.5, body.x, right, scroll, over)
		}
		if sel == nil && wi == nil do continue
		// Reaches the right edge of the block, so a drag that ends past a short line takes all of it.
		lr := Rect{x, y, max(body.w - WORDS_CODE_PAD * 2 + scroll, info.wide), lh}
		if _, _, hx0, hx1, hit := words_run_selection_slice(lr, y + (wi != nil ? wi.scroll_off : 0), ln, pt, .Mono, sel); hit {
			draw_rect(dl, Rect{hx0, y, max(2.0, hx1 - hx0), lh}, theme_tok(th, .Selection), 1.5)
		}
		words_record_run(wi, lr, ln, pt, .Mono)
	}
	if over > 0.5 {
		words_table_record_hit(dl, body, key, over, sel != nil)
		if !blocked && rect_contains(body, mx, my) do words_table_thumb(dl, Rect{body.x, body.y, body.w, body.h + 8.0}, scroll, over, th)
	}
}

// ── "Copied" ─────────────────────────────────────────────────────────────────
// One block at a time says so: the one whose button was pressed, found again by its first lines
// and where it sits in the chat (two blocks can hold the same text). The place follows the block
// as it drifts; the label goes back by itself.

COPIED_SEC :: f32(1.8)
COPIED_DEMO_KEY :: u64(0x44454D4F) // the sample chat's itinerary block

Copied_Block :: struct {
	key:   u64,
	y_doc: f32,
	until: f32, // app time
}

g_copied_block: Copied_Block

copied_block_is :: proc(c: ^Copied_Block, key: u64, y_doc, now: f32) -> bool {
	if c.key == 0 || c.key != key || now >= c.until || abs(y_doc - c.y_doc) > 24.0 do return false
	c.y_doc = y_doc
	return true
}

words_mark_copied :: proc(key: u64, y_doc: f32) {
	g_copied_block = {key, y_doc, g_app.elapsed_sec + COPIED_SEC}
}

// `y` is the top of the block's Copy button on screen.
words_is_copied :: proc(wi: ^Words_Interact, key: u64, y: f32) -> bool {
	if wi == nil || !copied_block_is(&g_copied_block, key, y + wi.scroll_off, g_app.elapsed_sec) do return false
	diri_os_request_render_after(f64(g_copied_block.until - g_app.elapsed_sec) * 1000.0 + 4.0) // no frames in between
	return true
}
