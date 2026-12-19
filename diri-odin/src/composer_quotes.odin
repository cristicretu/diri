package diri

// Reply / Quote in the composer.
//
// Reply on an assistant message, or Quote on a transcript selection, puts a numbered chip in the text at
// the caret (inline_images.odin: one numbering with images and files) and a card with the same number
// above the input: a thin left bar, "Replying to <model>" and the quoted markdown rendered by the chat
// renderer (tables, code, links), clamped with a fade; the chevron expands it, ✕ removes it. Cards are
// in text order. The newest CQ_SHOW show their words, the ones before them one line each.
//
// Chip and card are one thing: deleting, cutting, pasting and undo take both, and the pointer on either
// lights up both.
//
// On send a quote becomes a markdown blockquote where its chip was, led by its number. The sent bubble
// draws each as a quote block in the same place, with the same renderer, so a quoted table stays a
// table. Messages from before this have their quotes first, without numbers, and are drawn as they were.
//
// Cost: nothing when there are no quotes. With quotes, each card's full height is measured once per
// width; drawing parses only the visible quotes, like an on-screen reply.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"

CQ_CAP       :: 8
CQ_SHOW      :: 3
CQ_TEXT_MAX  :: 2000
CQ_HEAD_H    :: f32(20.0)
CQ_BODY_ONE  :: f32(84.0) // collapsed preview, a single quote (~4 lines)
CQ_BODY_MANY :: f32(44.0) // collapsed preview when several stack (~2 lines)
CQ_BODY_MAX  :: f32(300.0)
CQ_GAP       :: f32(10.0)
UQ_MAX_H     :: f32(128.0) // a quote inside a sent bubble
UQ_GAP       :: f32(8.0)
CQ_LINE_STEP :: f32(22.0) // a card shown as one line
CQ_NUM_PT    :: f32(11.0)
CQ_DIM       :: f32(0.48) // the others, while the pointer is on one (as the attachment tiles)

Composer_Quote :: struct {
	text:      string, // heap
	key:       int, // its character in the text (inline_images.odin)
	who:       string, // heap; "" = unknown (restored from markdown)
	prefix:    string, // heap; optional line prepended when serialized to prompt (e.g. file:line)
	selection: bool,
	full_h:    f32, // rendered height at full_w
	full_w:    f32,
}

Composer_Quotes :: struct {
	q:      [CQ_CAP]Composer_Quote,
	n:      int,
	open:   int, // key of the expanded quote (0 = none)
	x_r:    [CQ_CAP]Rect,
	tog_r:  [CQ_CAP]Rect,
	body_r: [CQ_CAP]Rect,
	hit_i:  [CQ_CAP]int,
	hit_n:  int,
}

g_cq: Composer_Quotes

@(private = "file")
cq_dummy_th: Theme

// ── Markdown form ───────────────────────────────────────────────────────────

// Trims and caps a quote; an unterminated code fence left by the cut is closed.
cq_clip :: proc(text: string, allocator := context.temp_allocator) -> string {
	src := strings.trim(text, " \t\r\n")
	if len(src) <= CQ_TEXT_MAX do return strings.clone(src, allocator)
	cut := CQ_TEXT_MAX
	for cut > 0 && (src[cut] & 0xC0) == 0x80 do cut -= 1
	head := src[:cut]
	fences := 0
	rest := head
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(strings.trim_left_space(line), "```") do fences += 1
	}
	return strings.concatenate({head, "…", fences % 2 == 1 ? "\n```" : ""}, allocator)
}

// Leading blockquotes of a prompt (each with one level of '>' removed) and the text after them.
// Text that does not start with '>' is all body, and so is a numbered quote (inline_quotes_to_runes).
prompt_split_quotes :: proc(text: string, allocator := context.temp_allocator) -> (quotes: []string, body: string) {
	if len(text) == 0 || text[0] != '>' || uq_numbered(text) do return nil, text
	out := make([dynamic]string, 0, 2, allocator)
	rest := text
	for len(rest) > 0 && rest[0] == '>' && !uq_numbered(rest) {
		sb := strings.builder_make(allocator)
		first := true
		for len(rest) > 0 && rest[0] == '>' {
			nl := strings.index_byte(rest, '\n')
			line := nl >= 0 ? rest[:nl] : rest
			rest = nl >= 0 ? rest[nl + 1:] : ""
			inner := strings.trim_right(line[1:], "\r")
			if strings.has_prefix(inner, " ") do inner = inner[1:]
			if !first do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, inner)
			first = false
		}
		append(&out, strings.trim_right(strings.to_string(sb), " \t\n"))
		for len(rest) > 0 {
			nl := strings.index_byte(rest, '\n')
			line := nl >= 0 ? rest[:nl] : rest
			if len(strings.trim_space(line)) > 0 do break
			rest = nl >= 0 ? rest[nl + 1:] : ""
		}
	}
	return out[:], rest
}

// ── Numbered quotes in a sent prompt ────────────────────────────────────────

Uq_Part :: struct {
	text: string,
	n:    int, // a quote's number; 0 = typed text
	open: bool, // shown whole
}

// A quote block with a number starts `s`, as inline_quotes_to_runes leaves it.
@(private = "file")
uq_numbered :: proc(s: string) -> bool {
	if !strings.has_prefix(s, "> ") do return false
	key, ok := inline_tok_at(s, 2)
	return ok && Inline_Kind(key >> 8) == .Quote
}

// Where the first numbered quote at or after `from` starts, or -1.
@(private = "file")
uq_next :: proc(s: string, from := 0) -> int {
	for i := from; i < len(s); {
		j := strings.index(s[i:], "> \xF4")
		if j < 0 do return -1
		i += j
		if (i == 0 || s[i - 1] == '\n') && uq_numbered(s[i:]) do return i
		i += 2
	}
	return -1
}

// Typed text and numbered quotes, in order.
uq_parts :: proc(s: string, allocator := context.temp_allocator) -> []Uq_Part {
	out := make([dynamic]Uq_Part, 0, 8, allocator)
	add_text :: proc(out: ^[dynamic]Uq_Part, s: string) {
		if len(strings.trim_space(s)) > 0 do append(out, Uq_Part{text = strings.trim(s, "\r\n")})
	}
	rest := s
	for {
		at := uq_next(rest)
		if at < 0 do break
		add_text(&out, rest[:at])
		key, _ := inline_tok_at(rest, at + 2)
		rest = rest[at + 6:]
		rest = strings.trim_prefix(rest, "\n")
		sb := strings.builder_make(allocator)
		for len(rest) > 0 && rest[0] == '>' {
			nl := strings.index_byte(rest, '\n')
			line := nl >= 0 ? rest[1:nl] : rest[1:]
			rest = nl >= 0 ? rest[nl + 1:] : ""
			if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, strings.trim_prefix(line, " "))
		}
		append(&out, Uq_Part{text = strings.to_string(sb), n = key & (INLINE_QUOTE_OPEN - 1), open = key & INLINE_QUOTE_OPEN != 0})
	}
	add_text(&out, rest)
	return out[:]
}

// A sent prompt on one line of a list: its typed words without the numbered quotes, else the first quote.
prompt_preview :: proc(text: string) -> string {
	if inline_quote_mask(text) == 0 do return text
	parts := uq_parts(inline_quotes_to_runes(text))
	typed := make([dynamic]string, 0, len(parts), context.temp_allocator)
	for p in parts do if p.n == 0 do append(&typed, p.text)
	if len(typed) == 0 do return len(parts) > 0 ? parts[0].text : ""
	return strings.join(typed[:], "\n", context.temp_allocator)
}

// ── Composer state ──────────────────────────────────────────────────────────

composer_quote_free :: proc(q: ^Composer_Quote) {
	delete(q.text, runtime.heap_allocator())
	delete(q.who, runtime.heap_allocator())
	delete(q.prefix, runtime.heap_allocator())
	q^ = {}
}

@(private = "file")
cq_index :: proc(key: int) -> int {
	for &q, i in g_cq.q[:g_cq.n] do if q.key == key do return i
	return -1
}

// The quote in the box with this key; nil when it isn't one, or left the box.
composer_quote_for :: proc(key: int) -> ^Composer_Quote {
	i := cq_index(key)
	return i >= 0 ? &g_cq.q[i] : nil
}

// What the agent reads of it.
composer_quote_words :: proc(q: ^Composer_Quote) -> string {
	if len(q.prefix) == 0 do return q.text
	return strings.concatenate({q.prefix, "\n", q.text}, context.temp_allocator)
}

@(private = "file")
cq_cut :: proc(i: int) {
	copy(g_cq.q[i:g_cq.n - 1], g_cq.q[i + 1:g_cq.n])
	g_cq.q[g_cq.n - 1] = {}
	g_cq.n -= 1
	g_cq.hit_n = 0
}

// The card only, when its character already left the text. Its words wait for an undo (inline_images.odin).
composer_quote_take_off :: proc(key: int) {
	i := cq_index(key)
	if i < 0 do return
	q := g_cq.q[i]
	cq_cut(i)
	composer_inline_quote_park(q)
}

// And back.
composer_quote_return :: proc(q: Composer_Quote) -> bool {
	if g_cq.n == CQ_CAP || q.key == 0 do return false
	g_cq.q[g_cq.n] = q
	g_cq.n += 1
	return true
}

composer_quotes_order :: proc(keys: []int) {
	at := 0
	for k in keys {
		i := cq_index(k)
		if i < at do continue
		g_cq.q[at], g_cq.q[i] = g_cq.q[i], g_cq.q[at]
		at += 1
	}
}

// A card whose character the caller puts in the text. 0 = nothing to quote.
composer_quote_new :: proc(text, who: string, selection: bool, prefix := "") -> (key: int) {
	t := cq_clip(text)
	if len(t) == 0 do return 0
	if g_cq.n == CQ_CAP do composer_quote_take_off(g_cq.q[0].key)
	key = composer_inline_quote_key()
	if key < 0 do return 0
	h := runtime.heap_allocator()
	g_cq.q[g_cq.n] = Composer_Quote{
		key = key, text = strings.clone(t, h), who = strings.clone(who, h), prefix = strings.clone(prefix, h), selection = selection,
	}
	g_cq.n += 1
	g_cq.open = 0
	return
}

// Quotes `text` at the caret. Words selected in the box stay: the quote goes after them.
composer_quote_add :: proc(text, who: string, selection: bool, prefix := "", app: ^App_State = nil) -> bool {
	app := app != nil ? app : &g_app
	f := &app.composer_field
	if len(field_bytes(f)) - f.len < 4 do return false
	key := composer_quote_new(text, who, selection, prefix)
	if key == 0 do return false
	if _, hi, has := field_sel_range(f); has do f.cursor = hi
	f.sel_anchor = -1
	b := inline_tok_bytes(key)
	_ = field_append_text(f, string(b[:]), true)
	composer_inline_sync(app) // numbers it, and drops the character of one that made room for it
	return true
}

composer_quote_remove :: proc(i: int, app: ^App_State = nil) {
	if i < 0 || i >= g_cq.n do return
	composer_quote_take_off(g_cq.q[i].key)
	composer_inline_sync(app != nil ? app : &g_app) // its character goes too
}

// The cards alone; composer_inline_reset's half of forgetting everything.
composer_quote_cards_clear :: proc() {
	for &q in g_cq.q[:g_cq.n] do composer_quote_free(&q)
	g_cq.n = 0
	g_cq.open = 0
	g_cq.hit_n = 0
}

composer_quotes_clear :: proc() {
	composer_quote_cards_clear()
	composer_inline_forget_quotes()
}

// Blockquotes in the composer's text (a restored draft, an edited prompt) become chips and cards again:
// numbered ones where they are, and any the text starts with.
composer_quotes_absorb :: proc(app: ^App_State) {
	composer_quote_cards_clear()
	composer_inline_forget_quotes(parked = false) // a draft's wait for an edit to end (message_actions.odin)
	txt := field_str(&app.composer_field)
	if len(txt) == 0 || (txt[0] != '>' && inline_quote_mask(txt) == 0) do return
	lead, body := prompt_split_quotes(inline_quotes_to_runes(txt))
	parts := uq_parts(body)
	n_quotes := len(lead)
	for q in lead do if len(strings.trim_space(q)) > CQ_TEXT_MAX + 16 do return // what cq_clip adds to a cut one
	for p in parts do if p.n > 0 {
		n_quotes += 1
		if len(strings.trim_space(p.text)) > CQ_TEXT_MAX + 16 do return
	}
	if n_quotes > CQ_CAP do return // cards would lose some of it: it stays text
	sb := strings.builder_make(context.temp_allocator)
	put :: proc(sb: ^strings.Builder, text: string) { // each on a line of its own, what was said about it after it
		key := composer_quote_new(text, "", false)
		if key == 0 do return
		if strings.builder_len(sb^) > 0 do strings.write_byte(sb, '\n')
		b := inline_tok_bytes(key)
		strings.write_bytes(sb, b[:])
	}
	for q in lead do put(&sb, q)
	after := len(lead) > 0
	for p in parts {
		if p.n > 0 {
			put(&sb, p.text)
		} else {
			if after do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, p.text)
		}
		after = p.n > 0
	}
	composer_inline_set_text(app, strings.to_string(sb))
}

composer_quotes_click :: proc(app: ^App_State, x, y: f32) -> bool {
	for k in 0 ..< g_cq.hit_n {
		i := g_cq.hit_i[k]
		if rect_contains(g_cq.x_r[k], x, y) {
			composer_quote_remove(i, app)
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
		if (g_cq.tog_r[k].w > 0 && rect_contains(g_cq.tog_r[k], x, y)) || (g_cq.tog_r[k].w > 0 && rect_contains(g_cq.body_r[k], x, y)) {
			g_cq.open = g_cq.open == g_cq.q[i].key ? 0 : g_cq.q[i].key
			return true
		}
	}
	return false
}

// ── Layout + draw ───────────────────────────────────────────────────────────

@(private = "file")
cq_metrics :: proc() -> Size_Metrics {
	sm := size_metrics(g_app.size_tier) // one step down from the chat, code included
	sm.body_pt -= 1.5
	sm.code_pt = 11.0
	return sm
}

@(private = "file")
cq_md_h :: proc(text: string, w: f32) -> f32 {
	h := words_layout_or_draw_metal(nil, text, false, 0, 0, w, cq_metrics(), &cq_dummy_th, false, "", "", -1, -1, true)
	return max(16.0, h - 10.0) // the renderer's trailing paragraph gap
}

@(private = "file")
cq_full_h :: proc(q: ^Composer_Quote, w: f32) -> f32 {
	if q.full_w != w {
		q.full_h = cq_md_h(q.text, w)
		q.full_w = w
	}
	return q.full_h
}

@(private = "file")
cq_body_cap :: proc(i: int) -> f32 {
	if g_cq.open == g_cq.q[i].key do return CQ_BODY_MAX
	return g_cq.n > 1 ? CQ_BODY_MANY : CQ_BODY_ONE
}

@(private = "file")
cq_inner_w :: proc(comp_w: f32) -> f32 {return max(60.0, comp_w - 36.0 - 12.0)}

// Height the quote stack adds to the composer of width `comp_w`.
composer_quotes_area_h :: proc(comp_w: f32) -> f32 {
	if g_cq.n == 0 do return 0
	iw := cq_inner_w(comp_w)
	start := max(0, g_cq.n - CQ_SHOW)
	h: f32 = 12.0 + f32(start) * CQ_LINE_STEP
	for i in start ..< g_cq.n {
		h += CQ_HEAD_H + min(cq_full_h(&g_cq.q[i], iw), cq_body_cap(i))
		if i + 1 < g_cq.n do h += CQ_GAP
	}
	return h + 4.0
}

// Draws the stack at the top of composer `r`; returns its height. `others`: numbered attachments in the
// box, which dim with the quotes when the pointer is on one of them.
composer_quotes_draw :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, mx, my: f32, blocked: bool, others := 0) -> f32 {
	g_cq.hit_n = 0
	if g_cq.n == 0 do return 0
	x0 := r.x + 18.0
	w := max(72.0, r.w - 36.0)
	iw := cq_inner_w(r.w)
	ix := x0 + 12.0
	start := max(0, g_cq.n - CQ_SHOW)

	// Where each card goes, so the pointer on one lights up its chip in the same frame.
	cards: [CQ_CAP]Rect
	y := r.y + 12.0
	for i in 0 ..< g_cq.n {
		h := i < start ? 16.0 : CQ_HEAD_H + min(cq_full_h(&g_cq.q[i], iw), cq_body_cap(i))
		cards[i] = Rect{x0, y, w, h}
		if !blocked && rect_contains(cards[i], mx, my) do g_cinline.hover_key = g_cq.q[i].key
		if i < start do y += CQ_LINE_STEP
		else do y += h + (i + 1 < g_cq.n ? CQ_GAP : 0.0)
	}

	sm := cq_metrics()
	qth := cq_quote_theme(th)
	for i in 0 ..< g_cq.n {
		q := &g_cq.q[i]
		card := cards[i]
		q0 := dl.count
		linked := g_cinline.hover_key == q.key
		line := i < start
		full := line ? 0 : cq_full_h(q, iw)
		body_h := line ? 0 : card.h - CQ_HEAD_H
		overflow := full > (g_cq.n > 1 ? CQ_BODY_MANY : CQ_BODY_ONE) + 0.5
		draw_rect(dl, Rect{x0, card.y + (line ? 0.0 : 2.0), 2.0, card.h - (line ? 0.0 : 4.0)}, linked ? th.text : th.border_strong, 1.0)

		nr := Rect{ix, card.y, inline_tok_w(CQ_NUM_PT) + 2.0, 16.0}
		inline_draw_chip(dl, nr, composer_inline_num(q.key), CQ_NUM_PT, linked, th.text)
		lx := nr.x + nr.w + 6.0
		label := "Quote"
		if len(q.who) > 0 do label = fmt.tprintf(q.selection ? "Quoting %s" : "Replying to %s", q.who)
		if line { // the words it starts with, as there is no room for more
			first := q.text
			if nl := strings.index_byte(first, '\n'); nl >= 0 do first = first[:nl]
			label = fmt.tprintf("%s: %s", label, first)
		}
		draw_text_ellipsized(dl, label, lx, Rect{lx, card.y, iw, 16.0}, max(20.0, x0 + w - 48.0 - lx), 11.5, linked ? th.text : th.text_muted, .Regular)

		xr := Rect{x0 + w - 18.0, card.y - 1.0, 18.0, 18.0}
		x_hov := !blocked && rect_contains(xr, mx, my)
		if x_hov do draw_rect(dl, xr, th.hover_fill, 9.0)
		draw_ui_icon(dl, .X_Close, xr.x + 9.0, xr.y + 9.0, 9.5, x_hov ? th.text : th.text_muted)
		tog := Rect{}
		if overflow {
			tog = Rect{xr.x - 22.0, card.y - 1.0, 18.0, 18.0}
			t_hov := !blocked && rect_contains(tog, mx, my)
			if t_hov do draw_rect(dl, tog, th.hover_fill, 9.0)
			draw_chevron_down(dl, tog.x + 9.0, tog.y + 9.0, t_hov ? th.text : th.text_muted, g_cq.open == q.key)
		}

		br := Rect{ix, card.y + CQ_HEAD_H, iw, body_h}
		if !line {
			old_clip := clip_push(dl, br)
			old_fade := dl.fade
			if full > body_h + 0.5 do dl.fade = scroll_fade_make(br, 0, full)
			words_layout_or_draw_metal(dl, q.text, false, ix, br.y, iw, sm, &qth, false, "", "", mx, my, true)
			dl.fade = old_fade
			dl.clip = old_clip
		}
		if !linked && g_cinline.hover_key >= INLINE_TOK_COMPOSER && g_cq.n + others > 1 do cq_dim(dl, q0)

		k := g_cq.hit_n
		g_cq.hit_i[k] = i
		g_cq.x_r[k] = xr
		g_cq.tog_r[k] = tog
		g_cq.body_r[k] = br
		g_cq.hit_n += 1
	}
	return y + 4.0 - r.y
}

@(private = "file")
cq_dim :: proc(dl: ^Draw_List, from: i32) {
	for &q in dl.quads[from:dl.count] {
		q.a *= CQ_DIM
		q.border_a *= CQ_DIM
	}
}

// Quoted content reads as secondary: body, headers and table cells in the muted colour.
@(private = "file")
cq_quote_theme :: proc(th: ^Theme) -> Theme {
	q := th^
	q.text = th.text_muted
	q.text_secondary = th.text_muted
	return q
}

// ── Sent user bubble ────────────────────────────────────────────────────────

// The typed text of a prompt, without its leading quotes or trailing machine-readable blocks. Numbered
// quotes are part of it.
user_bubble_body :: proc(text_in: string) -> string {
	text := prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text_in))))
	if len(text) == 0 || text[0] != '>' do return text
	_, body := prompt_split_quotes(text)
	return strings.trim_left(body, " \t\r\n")
}

UQ_PART_GAP :: f32(12)

// The words under a bubble's first quotes, and what follows from the next quote on (a message written
// in several places, composer_go.odin). Numbered quotes are part of the words.
uq_part :: proc(body: string) -> (head, rest: string) {
	for i := 0; i < len(body); i += 2 {
		j := strings.index(body[i:], "\n\n> ")
		if j < 0 do break
		i += j
		if !uq_numbered(body[i + 2:]) do return strings.trim_right(body[:i], " \t\r\n"), body[i + 2:]
	}
	return body, ""
}

// `text` without its blockquotes.
uq_typed_lines :: proc(text: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) do if !strings.has_prefix(line, ">") {
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

@(private = "file")
uq_quotes_h :: proc(qs: []string, w: f32) -> f32 {
	h: f32 = 0
	for q, i in qs {
		h += min(cq_md_h(q, w - 12.0), UQ_MAX_H)
		if i + 1 < len(qs) do h += 6.0
	}
	return h
}

// Whether a prompt is only typed text: no quotes, and nothing hidden from its bubble.
user_bubble_plain :: proc(text: string) -> bool {
	return inline_quote_mask(text) == 0 && len(user_bubble_body(text)) == len(text)
}

// A numbered quote's words start this far in: past the bar and the number, with the chevron under it.
@(private = "file")
uq_indent :: proc(size_pt: f32) -> f32 {return 10.0 + inline_tok_w(size_pt) + 8.0}

@(private = "file")
uq_block_h :: proc(p: Uq_Part, w, size_pt: f32) -> (shown, full: f32) {
	full = max(cq_md_h(p.text, w - uq_indent(size_pt)), inline_tok_h(size_pt))
	return p.open ? full : min(full, UQ_MAX_H), full
}

// Typed text with its numbered quotes in place.
@(private = "file")
uq_parts_h :: proc(parts: []Uq_Part, max_w, size_pt, line_h: f32) -> (h: f32) {
	for p, i in parts {
		if i > 0 do h += UQ_GAP
		if p.n > 0 {
			bh, _ := uq_block_h(p, max_w, size_pt)
			h += bh
		} else {
			_, th_h := user_text_measure(p.text, max_w, size_pt, line_h)
			h += th_h
		}
	}
	return
}

// measure_text_with_mentions for a user bubble, counting its quote blocks.
user_bubble_measure :: proc(text_in: string, max_w, size_pt, line_h: f32, style: Font_Style = .Regular) -> (used_w, total_h: f32) {
	cw, ch := side_caption_measure(text_in, max_w, size_pt)
	text := prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text_in))))
	if ch > 0 {
		used_w, total_h = user_bubble_measure(text, max_w, size_pt, line_h, style)
		return max(used_w, cw), total_h + ch
	}
	numbered := uq_next(text) >= 0
	if len(text) == 0 || (text[0] != '>' && !numbered) do return user_text_measure(text, max_w, size_pt, line_h) // bubble_text.odin
	qs, body := prompt_split_quotes(text)
	body = strings.trim_left(body, " \t\r\n")
	total_h = uq_quotes_h(qs, max_w)
	rest: string
	if text[0] == '>' do body, rest = uq_part(body)
	if len(body) > 0 {
		if len(qs) > 0 do total_h += UQ_GAP
		if numbered {
			total_h += uq_parts_h(uq_parts(body), max_w, size_pt, line_h)
		} else {
			_, bh := user_text_measure(body, max_w, size_pt, line_h)
			total_h += bh
		}
	}
	if len(rest) > 0 {
		_, rh := user_bubble_measure(rest, max_w, size_pt, line_h, style)
		total_h += UQ_PART_GAP + rh
	}
	return max_w, total_h
}

// Draws a bubble's quote blocks at (x, y); returns the height before the typed text starts (0: none).
user_bubble_draw_quotes :: proc(dl: ^Draw_List, text: string, x, y, w: f32, th: ^Theme, wi: ^Words_Interact, sel: ^Words_Selection) -> f32 {
	if len(text) == 0 || text[0] != '>' do return 0
	qs, body := prompt_split_quotes(prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text)))))
	sm := cq_metrics()
	qth := cq_quote_theme(th)
	cy := y
	for q, i in qs {
		full := cq_md_h(q, w - 12.0)
		h := min(full, UQ_MAX_H)
		draw_rect(dl, Rect{x, cy + 2.0, 2.0, h - 4.0}, th.border_strong, 1.0)
		br := Rect{x + 12.0, cy, w - 12.0, h}
		old_clip := clip_push(dl, br)
		old_fade := dl.fade
		if full > h + 0.5 do dl.fade = scroll_fade_make(br, 0, full)
		words_layout_or_draw_metal(dl, q, false, br.x, cy, br.w, sm, &qth, false, "", "", -1, -1, true, wi, sel)
		dl.fade = old_fade
		dl.clip = old_clip
		cy += h + (i + 1 < len(qs) ? 6.0 : 0.0)
	}
	if len(qs) > 0 && len(strings.trim_space(body)) > 0 do cy += UQ_GAP
	return cy - y
}

// The numbers of the quotes in what a bubble draws (user_msg_display_text).
user_bubble_quotes :: proc(disp: string) -> (mask: u32) {
	for i := uq_next(disp); i >= 0; i = uq_next(disp, i + 2) {
		key, _ := inline_tok_at(disp, i + 2)
		mask |= 1 << u32(key & (INLINE_QUOTE_OPEN - 1))
	}
	return
}

// A bubble's typed text, below any leading quotes, with its numbered quotes in place; returns its height.
// Called with the message's Inline_Ctx set. `total`: how many things in the message have a number.
// `toggles` gets each chevron drawn (user_fold.odin); nil: a bubble that can't be opened has none.
user_bubble_draw_body :: proc(
	dl: ^Draw_List, body: string, x, y, w, size_pt, line_h: f32, th: ^Theme, zoom_key: u64, total: int,
	wi: ^Words_Interact, sel: ^Words_Selection, mx, my: f32, toggles: ^[dynamic]Uq_Toggle,
) -> (h: f32) {
	if uq_next(body) < 0 {
		_, h = user_text_layout(dl, body, x, y, w, size_pt, line_h, th.text, th, wi, sel) // bubble_text.odin
		return h
	}
	sm := cq_metrics()
	qth := cq_quote_theme(th)
	ind := uq_indent(size_pt)
	cy := y
	for p, i in uq_parts(body) {
		if i > 0 do cy += UQ_GAP
		if p.n == 0 {
			_, _ = user_text_layout(dl, p.text, x, cy, w, size_pt, line_h, th.text, th, wi, sel)
			_, ph := user_text_measure(p.text, w, size_pt, line_h)
			cy += ph
			continue
		}
		bh, full := uq_block_h(p, w, size_pt)
		linked := sent_inline_is_linked(zoom_key, p.n)
		q0 := dl.count
		draw_rect(dl, Rect{x, cy + 2.0, 2.0, bh - 4.0}, linked ? th.text : th.border_strong, 1.0)
		chip := Rect{x + 10.0, cy + 1.5, inline_tok_w(size_pt), inline_tok_h(size_pt)}
		sent_inline_record(dl, chip, zoom_key, p.n)
		inline_draw_chip(dl, chip, p.n, size_pt, linked, th.text)
		if toggles != nil && full > UQ_MAX_H + 0.5 {
			tr := Rect{chip.x, chip.y + chip.h + 4.0, chip.w, chip.w}
			hov := rect_contains(tr, mx, my)
			if hov do draw_rect(dl, tr, th.hover_fill, tr.h * 0.5)
			draw_chevron_down(dl, tr.x + tr.w * 0.5, tr.y + tr.h * 0.5, hov ? th.text : th.text_muted, p.open)
			append(toggles, Uq_Toggle{tr, p.n})
		}
		br := Rect{x + ind, cy, w - ind, bh}
		old_clip := clip_push(dl, br)
		old_fade := dl.fade
		if full > bh + 0.5 do dl.fade = scroll_fade_make(br, 0, full)
		words_layout_or_draw_metal(dl, p.text, false, br.x, cy, br.w, sm, &qth, false, "", "", -1, -1, true, wi, sel)
		dl.fade = old_fade
		dl.clip = old_clip
		if sent_inline_is_dimmed(zoom_key, p.n, total) do cq_dim(dl, q0)
		cy += bh
	}
	return cy - y
}

Uq_Toggle :: struct {
	r: Rect,
	n: int,
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_quotes_markdown_split :: proc(t: ^testing.T) {
	table := "Results:\n\n| Library | p50 | p90 |\n|---|---|---|\n| alpha-ux | 83 ms | 29 ms |"
	code := "Run:\n\n```sh\nodin test src\n\n# done\n```"
	md := "> Results:\n>\n> | Library | p50 | p90 |\n> |---|---|---|\n> | alpha-ux | 83 ms | 29 ms |\n\n> Run:\n>\n> ```sh\n> odin test src\n>\n> # done\n> ```\n\nWhy is p90 lower?"
	qs, body := prompt_split_quotes(md, context.temp_allocator)
	testing.expect_value(t, len(qs), 2)
	testing.expect_value(t, qs[0], table)
	testing.expect_value(t, qs[1], code)
	testing.expect_value(t, body, "Why is p90 lower?")
	testing.expect_value(t, user_bubble_body(md), "Why is p90 lower?")

	// The quote's own markdown survives parsing: a table and a code fence, not quote text.
	doc := words_parse(qs[0], false, context.temp_allocator)
	has_table := false
	for b in doc.blocks do if b.kind == .Table do has_table = true
	testing.expect(t, has_table, "quoted table parses back as a table")
	doc2 := words_parse(qs[1], false, context.temp_allocator)
	has_code := false
	for b in doc2.blocks do if b.kind == .Code_Fence do has_code = true
	testing.expect(t, has_code, "quoted code parses back as a code block")

	// Nested quotes keep one level; plain prompts are all body.
	qs3, b3 := prompt_split_quotes("> > earlier\n> now\n\nok", context.temp_allocator)
	testing.expect_value(t, len(qs3), 1)
	testing.expect_value(t, qs3[0], "> earlier\nnow")
	testing.expect_value(t, b3, "ok")
	qs4, b4 := prompt_split_quotes("plain > not a quote", context.temp_allocator)
	testing.expect_value(t, len(qs4), 0)
	testing.expect_value(t, b4, "plain > not a quote")
}

@(test)
test_quotes_clip_closes_fence :: proc(t: ^testing.T) {
	long := strings.concatenate({"```\n", strings.repeat("x", CQ_TEXT_MAX + 50, context.temp_allocator)}, context.temp_allocator)
	c := cq_clip(long)
	testing.expect(t, strings.has_suffix(c, "…\n```"), "cut inside a fence closes it")
	testing.expect_value(t, cq_clip("  hi \n"), "hi")
}

@(test)
test_composer_quotes_state :: proc(t: ^testing.T) {
	test_app_wide_lock() // g_cq adds to every composer's height, in other tests too (composer_split_tests.odin)
	defer test_app_wide_unlock()
	context.allocator = runtime.default_allocator()
	f := &g_app.composer_field
	reset :: proc() {
		field_clear(&g_app.composer_field)
		composer_quotes_clear()
		composer_clear_attachments(&g_app)
	}
	out :: proc() -> string {return composer_inline_export(&g_app, field_str(&g_app.composer_field))}
	reset()
	defer reset()
	testing.expect(t, composer_quote_add("| a | b |\n|---|---|\n| 1 | 2 |", "Opus", false))
	_ = field_append_text(f, " thanks", true)
	testing.expect_value(t, out(), "> | a | b |\n> |---|---|\n> | 1 | 2 |\n\nthanks") // a plain reply, as it always was
	testing.expect(t, composer_quote_add("picked words", "Opus", true))
	testing.expect(t, !composer_quote_add("   ", "Opus", true))
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, out(), "> [1]\n> | a | b |\n> |---|---|\n> | 1 | 2 |\n\nthanks\n\n> [2]\n> picked words")
	composer_quote_remove(0)
	testing.expect_value(t, out(), "thanks\n\n> [1]\n> picked words")
	// One too many: the first goes, card and chip.
	for i in 0 ..< CQ_CAP + 2 do composer_quote_add(fmt.tprintf("q%d", i), "", false)
	testing.expect_value(t, g_cq.n, CQ_CAP)
	testing.expect_value(t, g_cq.q[CQ_CAP - 1].text, fmt.tprintf("q%d", CQ_CAP + 1))
	testing.expect_value(t, f.len, len("thanks") + 4 * CQ_CAP)
}
