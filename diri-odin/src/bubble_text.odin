package diri

import "core:strings"

foreign import libc_bubble "system:c"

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
	if toks := mention_tokens_cached(t); len(toks) > 0 {
		items := make([dynamic]Mention_Flow_Item, 0, 32, context.temp_allocator)
		w, lines := mention_flow_layout(t, toks, max_w, size_pt, .Regular, &items)
		if dl != nil do draw_mention_flow(dl, t, toks, items[:], x, y, line_h, size_pt, color, .Regular, th)
		return w, f32(lines) * line_h
	}
	sp := [1]Words_Span{{text = t}}
	h = words_layout_or_draw_spans(dl, sp[:], x, y, max_w, size_pt, line_h, .Regular, color, th, wi, sel, &used_w)
	return
}

// Measure side of user_text_layout, cached by content: a long prompt on screen is measured
// every frame for its bubble and the chat height, and shaping it word by word is not free.
// Used on the main thread only (the UI); other threads measure uncached.
@(private = "file")
Bubble_Measure :: struct {
	hash:                 u64,
	n:                    int,
	max_w, pt, lh, w, h: f32,
}

@(private = "file")
g_bubble_measure: [8]Bubble_Measure

@(private = "file")
g_bubble_measure_next: int

user_text_measure :: proc(text: string, max_w, size_pt, line_h: f32) -> (used_w, h: f32) {
	if len(text) == 0 || max_w <= 0 do return 0, 0
	th: Theme // measuring draws nothing; the layout only reads theme tokens
	if pthread_main_np() == 0 do return user_text_layout(nil, text, 0, 0, max_w, size_pt, line_h, Color{}, &th)
	hh: u64 = 14695981039346656037
	for i in 0 ..< len(text) do hh = (hh ~ u64(text[i])) * 1099511628211
	for &e in g_bubble_measure {
		if e.hash == hh && e.n == len(text) && e.max_w == max_w && e.pt == size_pt && e.lh == line_h do return e.w, e.h
	}
	used_w, h = user_text_layout(nil, text, 0, 0, max_w, size_pt, line_h, Color{}, &th)
	g_bubble_measure[g_bubble_measure_next] = Bubble_Measure{hh, len(text), max_w, size_pt, line_h, used_w, h}
	g_bubble_measure_next = (g_bubble_measure_next + 1) % len(g_bubble_measure)
	return
}
