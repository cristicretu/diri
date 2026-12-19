package diri

import "core:strings"

foreign import libc_bubble { SYSTEM_LIB }

@(private = "file")
foreign libc_bubble {
	pthread_main_np :: proc() -> i32 ---
}

// ── Sent bubble text: one layout for measure and draw ────────────────────────
// The bubble used to be sized by measure_text_wrapped (a 32-line buffer, so a long prompt
// measured 32 lines) and drawn by words_layout_or_draw_spans (no cap, and "\n" was not a line
// break). A long pasted prompt drew past its bubble, and its headings and list items ran
// together. Both passes now go through user_text_layout at the same width, so the bubble is
// exactly as tall as the text it draws.

// Plain "\n" line breaks: "\r\n", a lone "\r", and U+2028 / U+2029 (line and paragraph
// separators some web pages and editors put on the pasteboard) become "\n". Returns `s` itself
// when there is nothing to change.
text_lf :: proc(s: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(s, '\r') < 0 && strings.index(s, " ") < 0 && strings.index(s, " ") < 0 do return s
	sb := strings.builder_make_len_cap(0, len(s), allocator)
	i := 0
	for i < len(s) {
		b := s[i]
		if b == '\r' {
			strings.write_byte(&sb, '\n')
			i += (i + 1 < len(s) && s[i + 1] == '\n') ? 2 : 1
			continue
		}
		if b == 0xE2 && i + 2 < len(s) && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9) {
			strings.write_byte(&sb, '\n')
			i += 3
			continue
		}
		strings.write_byte(&sb, b)
		i += 1
	}
	return strings.to_string(sb)
}

// Lays out (and, with `dl`, draws) a bubble's typed text at (x, y), wrapped at `max_w`.
// Returns the widest line and the height. Text with @mention pills uses mention_flow_layout,
// plain text uses words_layout_or_draw_spans; both honour line breaks and have no line cap.
// Commands ("/code-review") draw as badges in either (command_pill.odin).
user_text_layout :: proc(
	dl: ^Draw_List, // nil: measure only
	text: string,
	x, y, max_w, size_pt, line_h: f32,
	color: Color,
	th: ^Theme,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
) -> (used_w, h: f32) {
	if len(text) == 0 || max_w <= 0 do return 0, 0
	t := text_lf(text)
	cmds := g_words_cmds
	g_words_cmds = true
	defer g_words_cmds = cmds
	if toks := mention_tokens_cached(t); len(toks) > 0 {
		toks = cmd_tokens_merge(t, toks)
		items := make([dynamic]Mention_Flow_Item, 0, 32, context.temp_allocator)
		w, lines := mention_flow_layout(t, toks, max_w, size_pt, .Regular, &items)
		if dl != nil do draw_mention_flow(dl, t, toks, items[:], x, y, line_h, size_pt, color, .Regular, th, wi)
		return w, f32(lines) * line_h
	}
	if user_text_is_markdown(t) {
		sm := size_metrics(g_app.size_tier)
		sm.body_pt = size_pt
		md_th := th^
		md_th.text = color
		bub: Words_Bubble
		if dl != nil && bidi_has_rtl_candidate(t) {
			bub.align_w, _ = user_text_measure(text, max_w, size_pt, line_h)
		}
		h = words_layout_or_draw_whole(dl, t, false, x, y, max_w, sm, &md_th, false, "", "", -1, -1, true, wi, sel, true, &bub)
		return bub.used_w, max(line_h, h - 10.0) // the renderer's trailing block gap
	}
	sp := [1]Words_Span{{text = t}}
	rtl := words_spans_is_rtl(sp[:], false)
	align_w: f32 = 0
	if dl != nil && rtl {
		align_w, _ = user_text_measure(text, max_w, size_pt, line_h)
	}
	h = words_layout_or_draw_spans(dl, sp[:], x, y, max_w, size_pt, line_h, .Regular, color, th, wi, sel, &used_w, false, 0, rtl, rtl, align_w)
	return
}

// Whether a typed prompt uses markdown worth rendering: a heading, list, quote, fence, table,
// rule or math at the start of a line, or bold, inline code, a link or strikethrough inline.
// Anything else stays plain text, exactly as typed.
user_text_is_markdown :: proc(t: string) -> bool {
	if strings.contains(t, "**") || strings.contains(t, "__") || strings.contains(t, "~~") || strings.contains(t, "](") || strings.index_byte(t, '`') >= 0 do return true
	rest := t
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := nl < 0 ? rest : rest[:nl]
		rest = nl < 0 ? "" : rest[nl + 1:]
		l := strings.trim_left(line, " \t")
		if len(l) < 2 do continue
		switch {
		case l[0] == '#':
			i := 0
			for i < len(l) && i < 6 && l[i] == '#' do i += 1
			if i < len(l) && l[i] == ' ' do return true
		case (l[0] == '-' || l[0] == '*' || l[0] == '+' || l[0] == '>') && l[1] == ' ':
			return true
		case l[0] == '|' && strings.count(l, "|") >= 2, strings.has_prefix(l, "$$"), strings.has_prefix(l, "---"), strings.has_prefix(l, "***"):
			return true
		case l[0] >= '0' && l[0] <= '9':
			i := 0
			for i < len(l) && l[i] >= '0' && l[i] <= '9' do i += 1
			if i + 1 < len(l) && (l[i] == '.' || l[i] == ')') && l[i + 1] == ' ' do return true
		}
	}
	return false
}

// Measure side of user_text_layout, cached by content: a long prompt on screen is measured
// every frame for its bubble and the chat height, and shaping it word by word is not free.
// Used on the main thread only (the UI); other threads measure uncached.
@(private = "file")
Bubble_Measure :: struct {
	hash:                 u64,
	n:                    int,
	max_w, pt, lh, w, h: f32,
	cmds:                 u64, // g_cmd_names_rev
}

@(private = "file")
g_bubble_measure: [8]Bubble_Measure

@(private = "file")
g_bubble_measure_next: int

user_text_measure :: proc(text: string, max_w, size_pt, line_h: f32) -> (used_w, h: f32) {
	if len(text) == 0 || max_w <= 0 do return 0, 0
	th: Theme // measuring draws nothing; the layout only reads theme tokens
	if pthread_main_np() == 0 do return user_text_layout(nil, text, 0, 0, max_w, size_pt, line_h, Color{}, &th)
	hh := text_hash(text)
	for &e in g_bubble_measure {
		if e.hash == hh && e.n == len(text) && e.max_w == max_w && e.pt == size_pt && e.lh == line_h && e.cmds == g_cmd_names_rev do return e.w, e.h
	}
	used_w, h = user_text_layout(nil, text, 0, 0, max_w, size_pt, line_h, Color{}, &th)
	g_bubble_measure[g_bubble_measure_next] = Bubble_Measure{hh, len(text), max_w, size_pt, line_h, used_w, h, g_cmd_names_rev}
	g_bubble_measure_next = (g_bubble_measure_next + 1) % len(g_bubble_measure)
	return
}
