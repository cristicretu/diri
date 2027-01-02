package diri

import "base:runtime"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

// ── Inline @mention tokens: agents and files ─────────────────────────────────
// A mention is stored as plain text ("@Neon", "@src/main.odin"), so copy, paste, undo and the
// sent prompt need nothing special. What makes it a token is how the composer treats it:
//   - it draws as a quiet pill: the "@" glyph's advance holds the agent logo or a file icon,
//     the rest of the text keeps its own glyphs, so widths, wrapping, caret x and hit-testing
//     are the plain-text ones and the baseline never moves;
//   - the pill's padding is drawn outward (into the neighbouring space) and its height stays
//     inside the line box, so line metrics are unchanged;
//   - backspace / forward delete at its edge removes the whole token, and the caret and
//     selection ends snap out of its interior.
// Sent bubbles use the same tokens with a shared measure/draw layout (mention_flow_layout).

Mention_Kind :: enum u8 {
	Agent,
	File,
	Thread,
	Project,
	PR,
	Issue,
	Command, // "/code-review" in a sent bubble (command_pill.odin); never a composer token
}

Mention_Token :: struct {
	start, end: int, // byte range of "@..." in the source text
	kind:       Mention_Kind,
	model:      Model_Spec, // .Agent only
}

MENTION_PILL_PAD_X    :: f32(3.0)
MENTION_PILL_GAP_X    :: f32(2.0) // outer breathing room before/after an inline pill
MENTION_PILL_PAD_L    :: f32(8.0) // Fluid ComboboxChip pl-2
MENTION_PILL_PAD_R    :: f32(9.5) // symmetric right pad when no × button (sent bubbles)
MENTION_PILL_ICON_GAP :: f32(5.0) // space between leading icon and caption text
MENTION_PILL_X_GAP    :: f32(3.0) // space between caption text and trailing circular ×
MENTION_PILL_X_INSET  :: f32(2.0) // concentric inset for circular × inside capsule (pr-0.5)

@(private = "file")
mt_boundary_before :: proc(b: u8) -> bool {
	if b <= ' ' do return true
	switch b {
	case '(', '[', '{', '"', '\'', ':', ',', ';', '!', '?', '>', '/':
		return true
	}
	return false
}

@(private = "file")
mt_agent_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.'
}

@(private = "file")
mt_path_byte :: proc(b: u8) -> bool {
	if b <= ' ' || b == 0xF4 do return false // 0xF4: an attachment or a quote in the text (inline_images.odin)
	switch b {
	case '"', '\'', '`', '(', ')', '[', ']', '{', '}', '<', '>', ',', ';', '@', '\\':
		return false
	}
	return true
}

// "src/main.odin", "README.md", "./x.ts": a slash, or a dotted name with a letter in its
// extension. Bare words ("@team") are never files.
mention_looks_like_file :: proc(p: string) -> bool {
	if len(p) < 2 do return false
	if strings.contains(p, "://") do return false
	if strings.index_byte(p, '/') >= 0 do return p[len(p) - 1] != '/' || len(p) > 1
	dot := strings.last_index_byte(p, '.')
	if dot <= 0 || dot >= len(p) - 1 do return false
	ext := p[dot + 1:]
	if len(ext) > 10 do return false
	letter := false
	for i in 0 ..< len(ext) {
		c := ext[i]
		is_l := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		if !is_l && !(c >= '0' && c <= '9') do return false
		if is_l do letter = true
	}
	return letter
}

// All agent and file mentions in `text`, skipping fenced and inline code. Appends to `out`.
mention_tokens_parse :: proc(text: string, out: ^[dynamic]Mention_Token) {
	n := len(text)
	in_fence := false
	in_code := false
	i := 0
	for i < n {
		if !in_code && strings.has_prefix(text[i:], "```") && (i == 0 || text[i - 1] == '\n' || quote_tok_at(text, i - 4)) {
			in_fence = !in_fence
			i += 3
			continue
		}
		if in_fence { i += 1; continue }
		if text[i] == '`' { in_code = !in_code; i += 1; continue }
		if in_code { i += 1; continue }
		ch := text[i]
		if ch != '@' && ch != '#' && ch != '!' && !(g_ctx_chips.n > 0 && ch >= 'A' && ch <= 'Z') {
			i += 1
			continue
		}
		if i > 0 && !mt_boundary_before(text[i - 1]) && !quote_tok_at(text, i - 4) { i += 1; continue }

		if ch == '#' || ch == '!' {
			j := i + 1
			for j < n && text[j] >= '0' && text[j] <= '9' do j += 1
			if j > i + 1 && (j >= n || !mt_agent_byte(text[j])) {
				if chip := composer_context_find_token(text[i:j]); chip != nil && (chip.kind == .PR || chip.kind == .Issue) {
					append(out, Mention_Token{start = i, end = j, kind = chip.kind == .PR ? .PR : .Issue})
					i = j
					continue
				}
			}
			i += 1
			continue
		}

		if ch >= 'A' && ch <= 'Z' {
			j := i
			for j < n && ((text[j] >= 'A' && text[j] <= 'Z') || (text[j] >= '0' && text[j] <= '9') || text[j] == '_' || text[j] == '-') {
				j += 1
			}
			if j > i + 3 && (j >= n || !mt_agent_byte(text[j])) {
				if chip := composer_context_find_token(text[i:j]); chip != nil && chip.kind == .Issue {
					append(out, Mention_Token{start = i, end = j, kind = .Issue})
					i = j
					continue
				}
			}
			i += 1
			continue
		}

		// Longest path-shaped run, minus trailing sentence punctuation.
		j := i + 1
		for j < n && mt_path_byte(text[j]) do j += 1
		for j > i + 1 && (text[j - 1] == '.' || text[j - 1] == ':' || text[j - 1] == '!' || text[j - 1] == '?') do j -= 1
		raw := text[i + 1:j]

		// Registered @thread / @project context chip token.
		if chip := composer_context_find_token(text[i:j]); chip != nil {
			if chip.kind == .Thread || chip.kind == .Project {
				append(out, Mention_Token{start = i, end = j, kind = chip.kind == .Thread ? .Thread : .Project})
				i = j
				continue
			}
		}

		if mention_looks_like_file(raw) {
			if spec, ok := mention_resolve_model(raw); !ok || !strings.equal_fold(spec.id, raw) {
				append(out, Mention_Token{start = i, end = j, kind = .File})
				i = j
				continue
			}
		}
		// Agent: the handle-shaped prefix (same rules as mention_parse_all).
		k := i + 1
		for k < n && mt_agent_byte(text[k]) do k += 1
		for k > i + 1 && (text[k - 1] == '.' || text[k - 1] == '-' || text[k - 1] == '_') do k -= 1
		if k > i + 1 && (k >= n || text[k] != '/') {
			if chip := composer_context_find_token(text[i:k]); chip != nil && (chip.kind == .Thread || chip.kind == .Project) {
				append(out, Mention_Token{start = i, end = k, kind = chip.kind == .Thread ? .Thread : .Project})
				i = k
				continue
			}
			if spec, ok := mention_resolve_model(text[i + 1:k]); ok {
				append(out, Mention_Token{start = i, end = k, kind = .Agent, model = spec})
				i = k
				continue
			}
		}
		i += 1
	}
}

// ── Cache (main thread): one entry for the composer, a few for sent bubbles ──

@(private = "file")
Mt_Cache_Entry :: struct {
	hash:    u64,
	n:       int,
	ctx_gen: u64,
	toks:    [dynamic]Mention_Token,
	used:    u64,
}

@(private = "file")
g_mt_cache: [8]Mt_Cache_Entry
@(private = "file")
g_mt_seq: u64

@(private = "file")
mt_hash :: proc(s: string) -> u64 {
	return text_hash(s) | 1
}

// Tokens for `text`, parsed once per distinct text. The slice is valid until the next call
// that misses the cache 8 times over; callers use it within the frame.
mention_tokens_cached :: proc(text: string, known_hash: u64 = 0) -> []Mention_Token {
	if len(text) == 0 || (g_ctx_chips.n == 0 && strings.index_byte(text, '@') < 0 && strings.index_byte(text, '#') < 0) do return nil
	h := known_hash != 0 ? (known_hash | 1) : mt_hash(text)
	cgen := g_ctx_chips.gen
	g_mt_seq += 1
	oldest := 0
	for &e, i in g_mt_cache {
		if e.hash == h && e.n == len(text) && e.ctx_gen == cgen {
			e.used = g_mt_seq
			return e.toks[:]
		}
		if e.used < g_mt_cache[oldest].used do oldest = i
	}
	e := &g_mt_cache[oldest]
	if e.toks == nil do e.toks = make([dynamic]Mention_Token, 0, 8, runtime.heap_allocator())
	clear(&e.toks)
	mention_tokens_parse(text, &e.toks)
	e.hash = h
	e.n = len(text)
	e.ctx_gen = cgen
	e.used = g_mt_seq
	return e.toks[:]
}

// ── Composer: tokens the editor treats atomically ────────────────────────────

// Committed tokens in the composer. A mention still being typed (the popup is open on it)
// is not a token yet, so backspace edits its query normally.
composer_mention_tokens :: proc(f: ^Text_Field) -> []Mention_Token {
	if !composer_has_parts(f) do return nil
	s := field_str(f)
	known_h: u64 = 0
	if ca := composer_text_analysis_for_field(f, s); ca != nil {
		if !ca.has_at_or_hash && g_ctx_chips.n == 0 do return nil
		if ca.hash == 0 do ca.hash = text_hash(s) | 1
		known_h = ca.hash
	}
	toks := mention_tokens_cached(s, known_h)
	st := &g_app.mention_popup
	if st.open && len(toks) > 0 && f == &g_app.composer_field {
		for t, i in toks {
			if t.start == st.trigger_start {
				// Copy out without the in-progress one (rare; temp is fine within the frame).
				out := make([dynamic]Mention_Token, 0, len(toks), context.temp_allocator)
				append(&out, ..toks[:i])
				append(&out, ..toks[i + 1:])
				return out[:]
			}
		}
	}
	return toks
}

// Token whose interior strictly contains `pos` (start < pos < end), or -1.
mention_token_inside :: proc(toks: []Mention_Token, pos: int) -> int {
	for t, i in toks {
		if pos > t.start && pos < t.end do return i
		if t.start >= pos do break
	}
	return -1
}

// Deletes a whole token at the caret for backspace-like (back) or delete-like keys. Returns
// true when it consumed the key.
mention_tokens_delete_at :: proc(f: ^Text_Field, toks: []Mention_Token, back: bool) -> bool {
	if _, _, has := field_sel_range(f); has do return false
	c := field_cursor(f)
	for t in toks {
		if (back && c == t.end) || (!back && c == t.start) {
			field_sync_cursor(f)
			return field_delete_range(f, t.start, t.end)
		}
	}
	return false
}

// Key handling before the field's own: whole-token deletion. Returns true when consumed.
mention_tokens_handle_key :: proc(f: ^Text_Field, ev: Event, toks: []Mention_Token) -> bool {
	if ev.kind != .Key_Down || len(toks) == 0 || f.marked_len > 0 do return false
	has_cmd := (ev.mods & MOD_CMD) != 0
	has_ctrl := (ev.mods & MOD_CTRL) != 0
	if has_cmd do return false
	#partial switch ev.key {
	case .Backspace:
		return mention_tokens_delete_at(f, toks, true)
	case .Delete:
		return mention_tokens_delete_at(f, toks, false)
	}
	if has_ctrl && ev.text_len > 0 {
		ch := ev.text[0] | 0x20
		if ch == 'w' || ch == 'h' do return mention_tokens_delete_at(f, toks, true)
		if ch == 'd' do return mention_tokens_delete_at(f, toks, false)
	}
	return false
}

// After any caret move: the caret and the selection anchor never rest inside a token. The
// caret leaves in the direction it was moving (from `prev`), a selection grows to cover it.
mention_tokens_snap :: proc(f: ^Text_Field, prev: int, toks: []Mention_Token) {
	if f == nil || len(toks) == 0 || !f.cursor_active do return
	c := clamp(f.cursor, 0, f.len)
	if ti := mention_token_inside(toks, c); ti >= 0 {
		t := toks[ti]
		if f.sel_anchor >= 0 && f.sel_anchor != c {
			f.cursor = f.sel_anchor < c ? t.end : t.start
		} else if prev <= t.start {
			f.cursor = t.end
		} else if prev >= t.end {
			f.cursor = t.start
		} else {
			f.cursor = (c - t.start) <= (t.end - c) ? t.start : t.end
		}
	}
	if f.sel_anchor >= 0 {
		if ai := mention_token_inside(toks, f.sel_anchor); ai >= 0 {
			t := toks[ai]
			f.sel_anchor = f.cursor >= f.sel_anchor ? t.start : t.end
		}
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
	}
}

// Composer key path: call before field_handle_event; returns true when the key was consumed.
// Always pair with composer_mentions_after(f, prev) after the field handled the event.
composer_mentions_before :: proc(f: ^Text_Field, ev: Event) -> (consumed: bool, prev: int) {
	prev = field_cursor(f)
	return mention_tokens_handle_key(f, ev, composer_mention_tokens(f)), prev
}

composer_mentions_after :: proc(f: ^Text_Field, prev: int) {
	if f == &g_app.composer_field do composer_context_prune(field_str(f))
	mention_tokens_snap(f, prev, composer_mention_tokens(f))
}

// ── Per-frame inline token click-× hit boxes (composer only) ─────────────────

MT_HIT_CAP :: 32

Mt_Token_Hit :: struct {
	start, end: int,
	pill_r:     Rect,
	x_r:        Rect,
}

g_mt_hits:   [MT_HIT_CAP]Mt_Token_Hit
g_mt_hit_n:  int

composer_mention_hits_reset :: proc() {
	g_mt_hit_n = 0
}

// Click on an inline token's × slot removes the token (and one trailing space) atomically.
composer_mention_token_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if app == nil do return false
	for i in 0 ..< g_mt_hit_n {
		h := g_mt_hits[i]
		if rect_contains(h.x_r, x, y) {
			f := &app.composer_field
			s := clamp(h.start, 0, f.len)
			e := clamp(h.end, s, f.len)
			if e < f.len && f.buf[e] == ' ' do e += 1
			if e > s {
				field_sync_cursor(f)
				_ = field_delete_range(f, s, e)
				composer_context_prune(field_str(f))
				mention_popup_sync(&app.mention_popup, field_str(f), field_cursor(f))
				app.beh.focused_id = ID_COMPOSER_INPUT
				return true
			}
		}
	}
	return false
}

// ── Pill drawing (Fluid Functionalism ComboboxChips pill preset: borderless bg-hover capsule) ─

mention_pill_font_pt :: proc(body_pt: f32) -> f32 {
	return max(11.5, body_pt - 2.5)
}

mention_pill_height :: proc(line_h, body_pt: f32) -> f32 {
	if line_h > 0 do return min(line_h - 1.0, max(21.0, body_pt + 7.0))
	return max(22.0, body_pt + 7.0)
}

// Human-friendly caption label inside a pill (threads drop slug hyphens; PRs keep "#123").
mention_pill_display_text :: proc(full: string, t: Mention_Token, allocator := context.temp_allocator) -> string {
	s := clamp(t.start, 0, len(full))
	e := clamp(t.end, s, len(full))
	if e <= s do return ""
	raw := full[s:e]
	switch t.kind {
	case .PR, .Issue, .Command:
		return raw // "#1290", "!123", "ENG-412", "/code-review"
	case .Thread:
		if chip := composer_context_find_token(raw); chip != nil && len(chip.label) > 0 {
			// Keep inline chips scannable: up to ~28 bytes on a word boundary.
			lbl := chip.label
			if len(lbl) <= 28 do return lbl
			cut := utf8_prefix_len(lbl, 27)
			if sp := strings.last_index_byte(lbl[:cut], ' '); sp >= 12 do cut = sp
			return strings.concatenate({lbl[:cut], "…"}, allocator)
		}
		body := len(raw) > 1 ? raw[1:] : raw
		if strings.index_byte(body, '-') >= 0 {
			out, _ := strings.replace_all(body, "-", " ", allocator)
			return out
		}
		return body
	case .Project:
		if chip := composer_context_find_token(raw); chip != nil && len(chip.label) > 0 {
			return chip.label
		}
		return len(raw) > 1 ? raw[1:] : raw
	case .File, .Agent:
		return len(raw) > 1 ? raw[1:] : raw
	}
	return len(raw) > 1 ? raw[1:] : raw
}

Mention_Pill_Metrics :: struct {
	pill_w:  f32, // capsule width (excluding outer MENTION_PILL_GAP_X on each side)
	advance: f32, // total inline advance = pill_w + MENTION_PILL_GAP_X * 2
	h:       f32, // capsule height
	chip_pt: f32, // Fluid caption font size
	icon_sz: f32, // leading icon size
	btn_d:   f32, // concentric circular × button diameter (0 when with_close == false)
	text_w:  f32, // measured caption label width
}

mention_pill_measure :: proc(full: string, t: Mention_Token, body_pt: f32, style: Font_Style, with_close: bool, line_h: f32 = 0) -> Mention_Pill_Metrics {
	if t.kind == .Command {
		w := cmd_pill_w(full[t.start:t.end], body_pt)
		return Mention_Pill_Metrics{pill_w = w, advance = w + MENTION_PILL_GAP_X * 2.0, chip_pt = mention_pill_font_pt(body_pt), text_w = w - CMD_PILL_PAD_X * 2.0}
	}
	chip_pt := mention_pill_font_pt(body_pt)
	h := mention_pill_height(line_h, body_pt)
	icon_sz := clamp(chip_pt * 0.92, 11.0, 12.5)
	lbl := mention_pill_display_text(full, t, context.temp_allocator)
	tw := measure_text(lbl, chip_pt, style)
	btn_d := with_close ? max(16.0, h - MENTION_PILL_X_INSET * 2.0) : f32(0)
	// Concentric left endcap: circle sits at (inset, inset) with radius = h*0.5 - inset,
	// so top, bottom, and left gaps are identically MENTION_PILL_X_INSET.
	lead_w := with_close ? (MENTION_PILL_X_INSET + btn_d + 3.5) : (h * 0.5 + icon_sz * 0.5 + MENTION_PILL_ICON_GAP)
	pill_w := lead_w + tw + MENTION_PILL_PAD_R
	return Mention_Pill_Metrics{
		pill_w  = pill_w,
		advance = pill_w + MENTION_PILL_GAP_X * 2.0,
		h       = h,
		chip_pt = chip_pt,
		icon_sz = icon_sz,
		btn_d   = btn_d,
		text_w  = tw,
	}
}

// Visual x-offset from the start of wrapped line [ls, le) to byte index `pos`, using true
// Fluid pill widths for committed inline tokens in the composer. Zero overhead when no tokens.
composer_line_x_at :: proc(f: ^Text_Field, full: string, ls, pos: int, pt: f32) -> f32 {
	if pos <= ls do return 0
	if !composer_has_parts(f) || f.marked_len > 0 || len(full) != f.len {
		return measure_text(full[ls:pos], pt, .Regular)
	}
	toks := composer_mention_tokens(f)
	if len(toks) == 0 do return measure_text(full[ls:pos], pt, .Regular)
	x: f32 = 0
	p := ls
	for t in toks {
		if t.end <= ls do continue
		if t.start >= pos do break
		if t.start > p {
			x += measure_text(full[p:t.start], pt, .Regular)
		}
		m := mention_pill_measure(full, t, pt, .Regular, true, COMPOSER_LINE_H)
		if pos >= t.end {
			x += m.advance
			p = t.end
		} else {
			// Caret/query inside token (should snap out, but interpolate cleanly just in case).
			frac := f32(pos - t.start) / f32(max(1, t.end - t.start))
			return x + m.advance * frac
		}
	}
	if pos > p do x += measure_text(full[p:pos], pt, .Regular)
	return x
}

// Borrowed-slice variant of composer_wrap_lines_for_field: avoids copying 1,000+ wrapped lines
// on every frame when there are no committed inline mention tokens.
composer_wrap_slice_for_field :: proc(f: ^Text_Field, full: string, max_w, pt: f32, scratch: ^[dynamic]Composer_Wrapped_Line) -> []Composer_Wrapped_Line {
	if composer_has_blocks(f, full) { // quotes have rows of their own (composer_blocks.odin)
		composer_wrap_around_quotes(f, full, max_w, pt, scratch)
		return scratch[:]
	}
	if !composer_has_parts(f) || f.marked_len > 0 || len(full) != f.len || (len(full) > 0 && raw_data(full) != raw_data(field_bytes(f))) {
		return composer_wrap_lines_slice(full, max_w, pt, scratch)
	}
	ca := composer_text_analysis_for_field(f, full)
	known_gen := ca != nil ? ca.text_gen : u64(0)
	append_hint := (ca != nil && ca.was_append) ? ca.same_prefix : -1
	if ca != nil && !ca.has_at_or_hash && g_ctx_chips.n == 0 {
		return composer_wrap_lines_slice(full, max_w, pt, scratch, known_gen, append_hint)
	}
	toks := composer_mention_tokens(f)
	if len(toks) == 0 {
		return composer_wrap_lines_slice(full, max_w, pt, scratch, known_gen, append_hint)
	}
	composer_wrap_lines_for_field(f, full, max_w, pt, scratch)
	return scratch[:]
}

// Wraps composer text while respecting true visual widths of inline Fluid pill tokens (never
// splitting a pill across lines). Falls back directly to `composer_wrap_lines` when there are
// no committed mention tokens.
composer_wrap_lines_for_field :: proc(f: ^Text_Field, full: string, max_w, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) {
	if !composer_has_parts(f) || f.marked_len > 0 || len(full) != f.len {
		composer_wrap_lines(full, max_w, pt, out)
		return
	}
	toks := composer_mention_tokens(f)
	if len(toks) == 0 {
		composer_wrap_lines(full, max_w, pt, out)
		return
	}
	clear(out)
	if len(full) == 0 {
		append(out, Composer_Wrapped_Line{0, 0})
		return
	}
	composer_wrap_mentions(full, 0, len(full), toks, max(40.0, max_w), pt, out)
}

// Wraps bytes [lo, hi) of `full` around its mentions, and appends to out.
composer_wrap_mentions :: proc(full: string, lo, hi: int, toks: []Mention_Token, avail, pt: f32, out: ^[dynamic]Composer_Wrapped_Line) {
	n := hi
	ti := 0
	pos := lo
	for pos <= n {
		nl := pos
		for nl < n && full[nl] != '\n' do nl += 1
		if pos == nl {
			append(out, Composer_Wrapped_Line{pos, pos})
		} else {
			cur := pos
			for cur < nl {
				for ti < len(toks) && toks[ti].end <= cur do ti += 1
				line_x: f32 = 0
				p := cur
				last_sp := -1
				k := ti
				for p < nl {
					// Keep committed token atomic on one line.
					if k < len(toks) && toks[k].start == p && toks[k].end <= nl {
						m := mention_pill_measure(full, toks[k], pt, .Regular, true, COMPOSER_LINE_H)
						if line_x > 0 && line_x + m.advance > avail {
							break
						}
						line_x += m.advance
						p = toks[k].end
						k += 1
						continue
					}
					if full[p] == ' ' || full[p] == '\t' {
						sw := measure_text(full[p:p + 1], pt, .Regular)
						if line_x > 0 && line_x + sw > avail {
							break
						}
						last_sp = p
						line_x += sw
						p += 1
						continue
					}
					// Plain run up to next whitespace or next token start.
					e := p + 1
					for e < nl && full[e] != ' ' && full[e] != '\t' {
						if k < len(toks) && e == toks[k].start do break
						e += 1
					}
					rw := measure_text(full[p:e], pt, .Regular)
					if line_x + rw <= avail {
						line_x += rw
						p = e
						continue
					}
					if last_sp >= cur {
						break
					}
					// Single word wider than avail: fit prefix by runes.
					fit, _ := text_fit_prefix(full[p:e], max(1.0, avail - line_x), pt, .Regular)
					if fit <= 0 && line_x == 0 {
						_, step := utf8.decode_rune_in_string(full[p:e])
						fit = max(1, step)
					}
					p += fit
					break
				}
				if p >= nl {
					append(out, Composer_Wrapped_Line{cur, nl})
					cur = nl
					break
				}
				if last_sp > cur {
					append(out, Composer_Wrapped_Line{cur, last_sp})
					cur = last_sp + 1
				} else {
					if p == cur {
						if k < len(toks) && toks[k].start == cur && toks[k].end <= nl {
							p = toks[k].end
						} else {
							_, step := utf8.decode_rune_in_string(full[cur:nl])
							p = cur + max(1, step)
						}
					}
					append(out, Composer_Wrapped_Line{cur, p})
					cur = p
				}
			}
		}
		if nl < n {
			pos = nl + 1
			if pos == n {
				append(out, Composer_Wrapped_Line{pos, pos})
				break
			}
		} else {
			break
		}
	}
}

@(private = "file")
mt_pill_colors :: proc(t: Mention_Token, th: ^Theme, hovered := false) -> (bg, icon: Color) {
	if t.kind != .Agent {
		// Fluid Functionalism ComboboxChip: borderless soft bg-hover capsule (no 1px border).
		if th.dark {
			bg = hovered ? Color{1, 1, 1, 0.12} : Color{1, 1, 1, 0.085}
		} else {
			bg = hovered ? Color{0, 0, 0, 0.085} : Color{0, 0, 0, 0.058}
		}
		icon = th.text_muted
		return
	}
	b, _, _, lc := mention_pill_colors(t.model.logo_id, th)
	b[3] *= hovered ? 1.05 : 0.80
	return b, lc
}

// Draws one complete Fluid Functionalism capsule pill (`preset=bb1CK`: rounded-full, borderless
// bg-hover fill, leading muted icon + breathing room, caption label; on hover in the composer
// the leading icon swaps to a crisp concentric circular × remove button).
draw_fluid_mention_chip :: proc(
	dl: ^Draw_List,
	full: string,
	t: Mention_Token,
	slot_x: f32,
	line_box: Rect,
	body_pt: f32,
	text_col: Color,
	style: Font_Style,
	th: ^Theme,
	with_close: bool,
	mx: f32 = -1e9,
	my: f32 = -1e9,
	gap_l: f32 = MENTION_PILL_GAP_X,
) -> (pill_r, x_r: Rect) {
	m := mention_pill_measure(full, t, body_pt, style, with_close, line_box.h)
	cy := line_box.y + line_box.h * 0.5 + body_pt * 0.02
	pill_r = Rect{slot_x + gap_l, cy - m.h * 0.5, m.pill_w, m.h}
	rad := m.h * 0.5

	// Exact left-endcap center: (pill_r.x + h/2, pill_r.y + h/2) so the hover × circle
	// (inset by MENTION_PILL_X_INSET on left, top, and bottom) is strictly concentric with the pill.
	icx := pill_r.x + m.h * 0.5
	icy := pill_r.y + m.h * 0.5
	if with_close {
		x_r = Rect{
			pill_r.x + MENTION_PILL_X_INSET,
			pill_r.y + MENTION_PILL_X_INSET,
			m.btn_d,
			m.btn_d,
		}
	}
	pill_hov := with_close && rect_contains(pill_r, mx, my)
	x_hov := with_close && rect_contains(x_r, mx, my)

	bg, ic := mt_pill_colors(t, th, pill_hov)
	if !skin_draw_token(dl, pill_r, pill_hov) && !skin_draw_chip(dl, pill_r, th, pill_hov) do draw_rect(dl, pill_r, bg, rad)
	text_col := skin_token_fg(pill_hov, text_col)

	// Leading icon at rest; replaced in-place by concentric × on chip hover.
	if pill_hov {
		if x_hov {
			draw_rect(dl, x_r, skin_token_fg(true, th.active_fill), m.btn_d * 0.5)
		}
		x_col := x_hov ? th.text : skin_token_fg(true, th.text_secondary)
		draw_ui_icon(dl, .X_Close, icx, icy, 9.5, x_col)
	} else {
		switch t.kind {
		case .File:    draw_ui_icon(dl, .File_06, icx, icy, m.icon_sz, ic)
		case .Thread:  draw_ui_icon(dl, .Message_Chat_Circle, icx, icy, m.icon_sz, ic)
		case .Project: draw_ui_icon(dl, .Folder, icx, icy, m.icon_sz, ic)
		case .PR:      draw_ui_icon(dl, .Git_Branch_02, icx, icy, m.icon_sz, ic)
		case .Issue:   draw_ui_icon(dl, .Info_Circle, icx, icy, m.icon_sz, ic)
		case .Command:
		case .Agent:   draw_agent_logo(dl, t.model.logo_id, icx, icy, m.icon_sz, ic)
		}
	}

	// Caption label (stepped down from body text, matching Fluid ComboboxChip).
	lbl := mention_pill_display_text(full, t, context.temp_allocator)
	lead_w := with_close ? (MENTION_PILL_X_INSET + m.btn_d + 3.5) : (m.h * 0.5 + m.icon_sz * 0.5 + MENTION_PILL_ICON_GAP)
	lbl_x := pill_r.x + lead_w
	if len(lbl) > 0 {
		draw_text_centered_y(dl, lbl, lbl_x, pill_r, m.chip_pt, text_col, style)
	}
	hat_off := pill_hov && (t.kind == .Agent || t.kind == .Thread) // it would sit on the ×
	if !hat_off do xm_dress(dl, t.kind, full[t.start:t.end], t.start, pill_r, with_close, th) // christmas.odin
	return pill_r, x_r
}

// Draws one composer line [ls, le) of `full` with any tokens as Fluid pill chips. Returns false
// (and draws nothing) when the line has no tokens, so the caller draws it the plain way.
composer_draw_line_with_mentions :: proc(dl: ^Draw_List, f: ^Text_Field, full: string, ls, le: int, x: f32, line_box: Rect, pt: f32, col: Color, th: ^Theme) -> bool {
	if !composer_has_parts(f) || f.marked_len > 0 do return false
	toks := composer_mention_tokens(f)
	if len(toks) == 0 || len(full) != f.len do return false
	any := false
	for t in toks {
		if t.end > ls && t.start < le { any = true; break }
	}
	if !any do return false
	live := f == &g_app.composer_field // a pane at rest has nothing to point at (composer_rest.odin)
	mx, my: f32 = -1e9, -1e9
	if live do mx, my = g_app.mouse_x, g_app.mouse_y
	cur_x := x
	p := ls
	for t in toks {
		if t.end <= ls || t.start >= le do continue
		if t.start > p {
			seg := full[p:t.start]
			cur_x += draw_text_centered_y(dl, seg, cur_x, line_box, pt, col, .Regular)
		}
		m := mention_pill_measure(full, t, pt, .Regular, true, line_box.h)
		pill_r, x_r := draw_fluid_mention_chip(dl, full, t, cur_x, line_box, pt, col, .Regular, th, true, mx, my)
		if live && g_mt_hit_n < MT_HIT_CAP {
			g_mt_hits[g_mt_hit_n] = Mt_Token_Hit{start = t.start, end = t.end, pill_r = pill_r, x_r = x_r}
			g_mt_hit_n += 1
		}
		cur_x += m.advance
		p = min(t.end, le)
	}
	if p < le {
		draw_text_centered_y(dl, full[p:le], cur_x, line_box, pt, col, .Regular)
	}
	return true
}

// ── Sent bubbles: one layout for measure and draw ─────────────────────────────

Mention_Flow_Item :: struct {
	start, end: int, // byte range in the text
	x:          f32, // offset from the left edge
	w:          f32, // advance, including a token's outward padding
	line:       int,
	tok:        int, // index into tokens, or -1 for plain text
}

// Lays out `text` into lines no wider than `max_w`. Breaks only at spaces and newlines
// (a word longer than a line breaks between characters); a token never splits. Tokens
// advance by their text width plus pill padding on both sides; line height is the caller's.
mention_flow_layout :: proc(text: string, toks: []Mention_Token, max_w, pt: f32, style: Font_Style, out: ^[dynamic]Mention_Flow_Item) -> (used_w: f32, lines: int) {
	clear(out)
	lines = 1
	if len(text) == 0 do return 0, 1
	x: f32 = 0
	line := 0
	ti := 0
	i := 0
	n := len(text)
	newline :: proc(x: ^f32, line: ^int, used: ^f32) {
		used^ = max(used^, x^)
		x^ = 0
		line^ += 1
	}
	for i < n {
		c := text[i]
		if c == '\n' {
			newline(&x, &line, &used_w)
			i += 1
			continue
		}
		if c == ' ' || c == '\t' {
			j := i
			for j < n && (text[j] == ' ' || text[j] == '\t') do j += 1
			if x > 0 {
				w := measure_text(text[i:j], pt, style)
				append(out, Mention_Flow_Item{start = i, end = j, x = x, w = w, line = line, tok = -1})
				x += w
			}
			i = j
			continue
		}
		// A word: plain runs and tokens up to the next space/newline, kept together.
		j := i
		for j < n && text[j] != ' ' && text[j] != '\t' && text[j] != '\n' do j += 1
		for ti < len(toks) && toks[ti].end <= i do ti += 1
		// Pieces of the word.
		Piece :: struct { s, e, tok: int, w: f32 }
		pieces: [16]Piece
		np := 0
		p := i
		k := ti
		for p < j && np < len(pieces) - 1 {
			if k < len(toks) && toks[k].start == p && toks[k].end <= j {
				t := toks[k]
				m := mention_pill_measure(text, t, pt, style, false)
				// Flush with left edge when a bubble/line opens with a pill; symmetric outer gap mid-line.
				lead := (x == 0 && np == 0) ? f32(0) : MENTION_PILL_GAP_X
				trail := (t.end < n && text[t.end] != '\n') ? MENTION_PILL_GAP_X : f32(0)
				pieces[np] = Piece{t.start, t.end, k, m.pill_w + lead + trail}
				np += 1
				p = t.end
				k += 1
				continue
			}
			e := j
			if k < len(toks) && toks[k].start > p && toks[k].start < j do e = toks[k].start
			pieces[np] = Piece{p, e, -1, measure_text(text[p:e], pt, style)}
			np += 1
			p = e
		}
		if p < j {
			pieces[np] = Piece{p, j, -1, measure_text(text[p:j], pt, style)}
			np += 1
		}
		word_w: f32 = 0
		for q in 0 ..< np do word_w += pieces[q].w
		if x > 0 && x + word_w > max_w {
			// Drop the trailing space item of this line from the width, then wrap.
			if len(out) > 0 && out[len(out) - 1].tok < 0 && out[len(out) - 1].line == line && text[out[len(out) - 1].start] == ' ' {
				x -= out[len(out) - 1].w
				pop(out)
			}
			newline(&x, &line, &used_w)
		}
		for q in 0 ..< np {
			pc := pieces[q]
			if pc.tok < 0 && pc.w > max_w - x && x + pc.w > max_w {
				// Too long for any line: break between characters.
				s := pc.s
				for s < pc.e {
					e := s
					w: f32 = 0
					for e < pc.e {
						nx := e + 1
						for nx < pc.e && (text[nx] & 0xC0) == 0x80 do nx += 1
						nw := measure_text(text[s:nx], pt, style)
						if x + nw > max_w && e > s do break
						e = nx
						w = nw
					}
					append(out, Mention_Flow_Item{start = s, end = e, x = x, w = w, line = line, tok = -1})
					x += w
					s = e
					if s < pc.e do newline(&x, &line, &used_w)
				}
				continue
			}
			append(out, Mention_Flow_Item{start = pc.s, end = pc.e, x = x, w = pc.w, line = line, tok = pc.tok})
			x += pc.w
		}
		for ti < len(toks) && toks[ti].end <= j do ti += 1
		i = j
	}
	used_w = max(used_w, x)
	return min(used_w, max_w), line + 1
}

// Draws a laid-out text with Fluid capsule pills at (x, y); line `k` has its box at y + k*line_h.
draw_mention_flow :: proc(dl: ^Draw_List, text: string, toks: []Mention_Token, items: []Mention_Flow_Item, x, y, line_h, pt: f32, col: Color, style: Font_Style, th: ^Theme, wi: ^Words_Interact = nil) {
	for it in items {
		box := Rect{x + it.x, y + f32(it.line) * line_h, it.w, line_h}
		if it.tok >= 0 {
			lead := it.x <= 0.5 ? f32(0) : MENTION_PILL_GAP_X
			if t := toks[it.tok]; t.kind == .Command {
				word := text[t.start:t.end]
				cmd_pill_draw(dl, Rect{x + it.x + lead, box.y, cmd_pill_w(word, pt), line_h}, word, pt, col[3], th)
				continue
			}
			draw_fluid_mention_chip(dl, text, toks[it.tok], x + it.x, box, pt, col, style, th, false, -1e9, -1e9, lead)
			continue
		}
		if text[it.start] != ' ' && text[it.start] != '\t' {
			a, b, url := mention_flow_link(text, it)
			if len(url) == 0 {
				draw_text_centered_y(dl, text[it.start:it.end], x + it.x, box, pt, col, style)
				continue
			}
			ink := theme_tok(th, .Link)
			x0 := box.x + measure_text(text[it.start:a], pt, style)
			x1 := box.x + measure_text(text[it.start:b], pt, style)
			if a > it.start do draw_text_centered_y(dl, text[it.start:a], box.x, box, pt, col, style)
			draw_text_centered_y(dl, text[a:b], x0, box, pt, ink, style)
			if b < it.end do draw_text_centered_y(dl, text[b:it.end], x1, box, pt, col, style)
			draw_rect(dl, Rect{x0, box.y + line_h - 3.0, x1 - x0, 1.0}, Color{ink.r, ink.g, ink.b, 0.48})
			words_record_link(wi, Rect{x0, box.y, x1 - x0, line_h}, url)
		}
	}
}

// The part of a plain item inside a web address (web_links.odin), and that address. One too long for
// a line is broken into an item per line: every line of it opens the whole address.
@(private = "file")
mention_flow_link :: proc(text: string, it: Mention_Flow_Item) -> (a, b: int, url: string) {
	ws, we := it.start, it.end
	for ws > 0 && text[ws - 1] > ' ' do ws -= 1
	for we < len(text) && text[we] > ' ' do we += 1
	la, lb, ok := web_link_in_word(text[ws:we])
	if !ok do return
	a, b = max(it.start, ws + la), min(it.end, ws + lb)
	if a >= b do return 0, 0, ""
	return a, b, text[ws + la:ws + lb]
}

// ── Sending: what each agent understands ──────────────────────────────────────

// Claude Code and Gemini CLI read "@path" as a file reference themselves. Codex has no such
// syntax, so it gets the bare path.
mention_files_for_provider :: proc(text: string, prov: Agent_Provider, allocator := context.temp_allocator) -> string {
	if prov != .Codex || strings.index_byte(text, '@') < 0 do return text
	toks := make([dynamic]Mention_Token, 0, 4, context.temp_allocator)
	mention_tokens_parse(text, &toks)
	any := false
	for t in toks do if t.kind == .File { any = true; break }
	if !any do return text
	sb := strings.builder_make(allocator)
	p := 0
	for t in toks {
		if t.kind != .File do continue
		strings.write_string(&sb, text[p:t.start])
		strings.write_string(&sb, text[t.start + 1:t.end])
		p = t.end
	}
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

// ── Project files for the @ picker (loaded off the main thread) ──────────────

MENTION_FILES_MAX :: 40_000

// 64-bit ASCII character presence bitmask (case-insensitive) for O(1) rejection in @file search.
// Non-ASCII / unmapped bytes map to 0 so queries never suffer false negatives.
mention_ascii_mask :: #force_inline proc(s: string) -> u64 {
	m: u64 = 0
	for i in 0 ..< len(s) {
		b := s[i]
		c := (b >= 'A' && b <= 'Z') ? b + 32 : b
		switch {
		case c >= 'a' && c <= 'z': m |= u64(1) << u64(c - 'a')
		case c >= '0' && c <= '9': m |= u64(1) << u64(26 + (c - '0'))
		case c == '/':             m |= u64(1) << 36
		case c == '.':             m |= u64(1) << 37
		case c == '_':             m |= u64(1) << 38
		case c == '-':             m |= u64(1) << 39
		}
	}
	return m
}

// 64-bit consecutive lowercase ASCII bigram bloom mask for 1-cycle contiguous substring rejection.
// Any two consecutive ASCII bytes hash into [0..63]; non-ASCII bytes are skipped so false negatives
// are mathematically impossible.
mention_bigram_mask :: #force_inline proc(s: string) -> u64 {
	if len(s) < 2 do return 0
	m: u64 = 0
	prev := s[0]
	if prev >= 'A' && prev <= 'Z' do prev += 32
	for i in 1 ..< len(s) {
		cur := s[i]
		if cur >= 'A' && cur <= 'Z' do cur += 32
		if prev < 128 && cur < 128 {
			m |= u64(1) << ((u32(prev) * 31 + u32(cur)) & 63)
		}
		prev = cur
	}
	return m
}

@(private = "file")
Mt_Files :: struct {
	root:        string,
	blob:        []u8,
	paths:       [dynamic]string,
	masks:       [dynamic]u64, // precomputed mention_ascii_mask per full path
	base_masks:  [dynamic]u64, // precomputed mention_ascii_mask per basename only
	path_bg:     [dynamic]u64, // precomputed mention_bigram_mask per full path
	base_bg:     [dynamic]u64, // precomputed mention_bigram_mask per basename only
	base_offs:   [dynamic]u16, // byte offset of basename start per path
	loaded_at:   i64,
}

@(private = "file")
g_mt_files: Mt_Files
@(private = "file")
g_mt_files_busy: bool
@(private = "file")
g_mt_files_req: string
@(private = "file")
g_mt_files_out: ^Mt_Files

// Repo-relative paths of the project at `root` (empty until the first load lands).
mention_project_files :: proc(root: string) -> []string {
	idx := mention_project_files_indexed(root)
	return idx.paths
}

Mention_File_Index :: struct {
	paths:      []string,
	masks:      []u64,
	base_masks: []u64,
	path_bg:    []u64,
	base_bg:    []u64,
	base_offs:  []u16,
}

// Repo-relative paths plus precomputed ASCII + bigram bloom masks & basename offsets.
mention_project_files_indexed :: proc(root: string) -> Mention_File_Index {
	if len(root) == 0 do return {}
	if g_mt_files.root == root {
		if diri_now_unix() - g_mt_files.loaded_at > 30 do mention_files_request(root)
		return Mention_File_Index{
			paths      = g_mt_files.paths[:],
			masks      = g_mt_files.masks[:],
			base_masks = g_mt_files.base_masks[:],
			path_bg    = g_mt_files.path_bg[:],
			base_bg    = g_mt_files.base_bg[:],
			base_offs  = g_mt_files.base_offs[:],
		}
	}
	mention_files_request(root)
	return {}
}

// Builds parallel char + bigram bloom masks & basename offsets (runs once off the main thread).
mention_build_file_index :: proc(paths: []string, allocator: runtime.Allocator) -> (masks, base_masks, path_bg, base_bg: [dynamic]u64, base_offs: [dynamic]u16) {
	n := len(paths)
	masks = make([dynamic]u64, n, allocator)
	base_masks = make([dynamic]u64, n, allocator)
	path_bg = make([dynamic]u64, n, allocator)
	base_bg = make([dynamic]u64, n, allocator)
	base_offs = make([dynamic]u16, n, allocator)
	for p, i in paths {
		sl := strings.last_index_byte(p, '/')
		off := sl >= 0 && sl + 1 < 65535 ? sl + 1 : 0
		base_offs[i] = u16(off)
		bm := mention_ascii_mask(p[off:])
		base_masks[i] = bm
		masks[i] = bm | mention_ascii_mask(p[:off])
		bb := mention_bigram_mask(p[off:])
		base_bg[i] = bb
		path_bg[i] = bb | mention_bigram_mask(p[:min(len(p), off + 1)])
	}
	return
}

@(private = "file")
mention_files_request :: proc(root: string) {
	if g_mt_files_busy do return
	g_mt_files_busy = true
	g_mt_files_req = strings.clone(root, runtime.heap_allocator())
	diri_os_dispatch_async_bg(mention_files_work, mention_files_done, nil)
}

// List files under root: tracked + untracked-not-ignored via git, else a bounded walk.
// `untracked` = false: only what git has in its index, which it answers at once at any size.
mention_files_list :: proc(root: string, allocator: runtime.Allocator, limit := MENTION_FILES_MAX, untracked := true) -> (blob: []u8, paths: [dynamic]string) {
	paths = make([dynamic]string, 0, 256, allocator)
	if git := workspace_find_bin("git"); len(git) > 0 {
		cmd := []string{git, "-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "ls-files", "-z", "--cached", "--others", "--exclude-standard"}
		if !untracked do cmd = cmd[:len(cmd) - 2]
		st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = root, command = cmd}, context.temp_allocator)
		if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
			blob = make([]u8, len(stdout), allocator)
			copy(blob, stdout)
			s := string(blob)
			start := 0
			for i in 0 ..< len(s) {
				if s[i] != 0 do continue
				p := s[start:i]
				start = i + 1
				if len(p) == 0 || strings.index_byte(p, ' ') >= 0 do continue
				append(&paths, p)
				if len(paths) >= limit do break
			}
			return
		}
	}
	if !untracked do return
	// No git: a shallow walk that skips dot folders and build output.
	sb := strings.builder_make(context.temp_allocator)
	Dir :: struct { rel: string, depth: int }
	queue := make([dynamic]Dir, 0, 32, context.temp_allocator)
	append(&queue, Dir{"", 0})
	rels := make([dynamic]string, 0, 256, context.temp_allocator)
	for qi := 0; qi < len(queue) && len(rels) < 5000; qi += 1 {
		d := queue[qi]
		dir := len(d.rel) > 0 ? strings.concatenate({root, "/", d.rel}, context.temp_allocator) : root
		fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do continue
		for fi in fis {
			if len(fi.name) == 0 || fi.name[0] == '.' || strings.index_byte(fi.name, ' ') >= 0 do continue
			rel := len(d.rel) > 0 ? strings.concatenate({d.rel, "/", fi.name}, context.temp_allocator) : fi.name
			if fi.type == .Directory {
				switch fi.name {
				case "node_modules", "target", "build", "dist", "out", "DerivedData", "Pods", "vendor", "venv", "__pycache__":
					continue
				}
				if d.depth < 6 do append(&queue, Dir{rel, d.depth + 1})
			} else {
				append(&rels, rel)
			}
		}
	}
	for r in rels {
		strings.write_string(&sb, r)
		strings.write_byte(&sb, 0)
	}
	raw := strings.to_string(sb)
	blob = make([]u8, len(raw), allocator)
	copy(blob, raw)
	start := 0
	for i in 0 ..< len(blob) {
		if blob[i] != 0 do continue
		append(&paths, string(blob[start:i]))
		start = i + 1
	}
	return
}

@(private = "file")
mention_files_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := runtime.heap_allocator()
	r := new(Mt_Files, h)
	r.root = strings.clone(g_mt_files_req, h)
	r.blob, r.paths = mention_files_list(g_mt_files_req, h)
	r.masks, r.base_masks, r.path_bg, r.base_bg, r.base_offs = mention_build_file_index(r.paths[:], h)
	r.loaded_at = diri_now_unix()
	g_mt_files_out = r
}

@(private = "file")
mention_files_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	h := runtime.heap_allocator()
	r := g_mt_files_out
	g_mt_files_out = nil
	g_mt_files_busy = false
	delete(g_mt_files_req, h)
	g_mt_files_req = ""
	if r != nil {
		delete(g_mt_files.root, h)
		delete(g_mt_files.blob, h)
		delete(g_mt_files.paths)
		delete(g_mt_files.masks)
		delete(g_mt_files.base_masks)
		delete(g_mt_files.path_bg)
		delete(g_mt_files.base_bg)
		delete(g_mt_files.base_offs)
		g_mt_files = r^
		free(r, h)
		// The picker may be waiting on this list.
		st := &g_app.mention_popup
		f := &g_app.composer_field
		if st.query_len > 0 || st.open do mention_popup_sync(st, field_str(f), field_cursor(f))
	}
	diri_os_request_render()
}

// Root of the project the composer is writing into (the active session's, else the new
// chat's), or "".
mention_project_root :: proc() -> string {
	app := &g_app
	gidx := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		a := &app.agents[app.active_agent]
		if id := space_row_id(a); len(id) > 0 do return space_chat_path(id)
		gidx = a.group
	}
	if k := space_draft_index(gidx); k >= 0 do return space_chat_path(space_chat_id(k))
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		return sidebar_group_path(&app.groups[gidx])
	}
	return ""
}
