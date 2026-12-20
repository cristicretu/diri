package diri

// Reply / Quote in the composer (a reply is a context card above the editor, not editor text).
//
// Reply on an assistant message, or Quote on a transcript selection, adds a quote here. The composer
// shows each one above the input: a thin left bar, "Replying to <model>" and the quoted markdown
// rendered by the chat renderer (tables, code, links), clamped with a fade; the chevron expands it,
// ✕ removes it, Backspace in an empty input removes the last one. At most CQ_SHOW stack, older ones
// collapse into "+N earlier".
//
// On send the quotes become standard markdown blockquotes ahead of the typed text (what agents
// expect). The user bubble splits those leading blockquotes back out and draws each as a quote block
// with the same renderer, so a quoted table stays a table. Home drafts store the same markdown and
// turn it back into cards when restored.
//
// Cost: nothing when there are no quotes. With quotes, each card's full height is measured once per
// width; drawing parses only the visible quotes, like an on-screen reply.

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

Composer_Quote :: struct {
	text:      string, // heap
	who:       string, // heap; "" = unknown (restored from markdown)
	prefix:    string, // heap; optional line prepended when serialized to prompt (e.g. file:line)
	selection: bool,
	full_h:    f32, // rendered height at full_w
	full_w:    f32,
}

Composer_Quotes :: struct {
	q:      [CQ_CAP]Composer_Quote,
	n:      int,
	open1:  int,    // expanded quote + 1 (0 = none)
	ser:    string, // heap: the quotes as markdown blockquotes, rebuilt on change
	x_r:    [CQ_SHOW]Rect,
	tog_r:  [CQ_SHOW]Rect,
	body_r: [CQ_SHOW]Rect,
	hit_i:  [CQ_SHOW]int,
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

// Quotes as blockquotes (one blank line after each), then the typed text.
quotes_to_markdown :: proc(quotes: []string, body: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for q in quotes {
		rest := q
		for line in strings.split_lines_iterator(&rest) {
			l := strings.trim_right(line, "\r")
			strings.write_string(&sb, len(l) > 0 ? "> " : ">")
			strings.write_string(&sb, l)
			strings.write_byte(&sb, '\n')
		}
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, body)
	return strings.to_string(sb)
}

// Leading blockquotes of a prompt (each with one level of '>' removed) and the text after them.
// Text that does not start with '>' is all body.
prompt_split_quotes :: proc(text: string, allocator := context.temp_allocator) -> (quotes: []string, body: string) {
	if len(text) == 0 || text[0] != '>' do return nil, text
	out := make([dynamic]string, 0, 2, allocator)
	rest := text
	for len(rest) > 0 && rest[0] == '>' {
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

// ── Composer state ──────────────────────────────────────────────────────────

@(private = "file")
cq_rebuild :: proc() {
	delete(g_cq.ser)
	g_cq.ser = ""
	if g_cq.n == 0 do return
	texts: [CQ_CAP]string
	for i in 0 ..< g_cq.n {
		q := &g_cq.q[i]
		if len(q.prefix) > 0 {
			texts[i] = strings.concatenate({q.prefix, "\n", q.text}, context.temp_allocator)
		} else {
			texts[i] = q.text
		}
	}
	g_cq.ser = quotes_to_markdown(texts[:g_cq.n], "", context.allocator)
}

@(private = "file")
cq_free :: proc(q: ^Composer_Quote) {
	delete(q.text)
	delete(q.who)
	delete(q.prefix)
	q^ = {}
}

composer_quote_add :: proc(text, who: string, selection: bool, prefix := "") -> bool {
	t := cq_clip(text)
	if len(t) == 0 do return false
	if g_cq.n == CQ_CAP {
		cq_free(&g_cq.q[0])
		copy(g_cq.q[:CQ_CAP - 1], g_cq.q[1:])
		g_cq.q[CQ_CAP - 1] = {}
		g_cq.n -= 1
	}
	g_cq.q[g_cq.n] = Composer_Quote{
		text = strings.clone(t), who = strings.clone(who), prefix = strings.clone(prefix), selection = selection,
	}
	g_cq.n += 1
	g_cq.open1 = 0
	cq_rebuild()
	return true
}

composer_quote_remove :: proc(i: int) {
	if i < 0 || i >= g_cq.n do return
	cq_free(&g_cq.q[i])
	copy(g_cq.q[i:g_cq.n - 1], g_cq.q[i + 1:g_cq.n])
	g_cq.q[g_cq.n - 1] = {}
	g_cq.n -= 1
	g_cq.open1 = 0
	cq_rebuild()
}

composer_quotes_clear :: proc() {
	if g_cq.n == 0 do return
	for i in 0 ..< g_cq.n do cq_free(&g_cq.q[i])
	g_cq.n = 0
	g_cq.open1 = 0
	g_cq.hit_n = 0
	cq_rebuild()
}

// The prompt as sent: quotes as blockquotes, then the typed text.
composer_quotes_compose :: proc(body: string, allocator := context.temp_allocator) -> string {
	if g_cq.n == 0 do return body
	return strings.concatenate({g_cq.ser, body}, allocator)
}

// Composer text that starts with blockquotes (a restored draft, an edited prompt) becomes cards again.
composer_quotes_absorb :: proc(app: ^App_State) {
	composer_quotes_clear()
	txt := field_str(&app.composer_field)
	if len(txt) == 0 || txt[0] != '>' do return
	qs, body := prompt_split_quotes(txt)
	if len(qs) > CQ_CAP do return // cards would lose some of it: it stays text
	for q in qs do if len(strings.trim_space(q)) > CQ_TEXT_MAX + 16 do return // what cq_clip adds to a cut one
	b := strings.clone(body, context.temp_allocator)
	for q in qs do composer_quote_add(q, "", false)
	field_clear(&app.composer_field)
	if len(b) > 0 do _ = field_append_text(&app.composer_field, b, true)
}

// Quotes go back into the composer text (before stashing it somewhere that stores text only).
composer_quotes_flatten :: proc(app: ^App_State) {
	if g_cq.n == 0 do return
	full := composer_quotes_compose(field_str(&app.composer_field))
	field_clear(&app.composer_field)
	_ = field_append_text(&app.composer_field, full, true)
	composer_quotes_clear()
}

// Backspace with an empty input removes the last quote.
composer_quotes_backspace :: proc(app: ^App_State) -> bool {
	if g_cq.n == 0 || app.composer_field.len > 0 || app.composer_field.marked_len > 0 do return false
	composer_quote_remove(g_cq.n - 1)
	return true
}

composer_quotes_click :: proc(app: ^App_State, x, y: f32) -> bool {
	for k in 0 ..< g_cq.hit_n {
		i := g_cq.hit_i[k]
		if rect_contains(g_cq.x_r[k], x, y) {
			composer_quote_remove(i)
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
		if (g_cq.tog_r[k].w > 0 && rect_contains(g_cq.tog_r[k], x, y)) || (g_cq.tog_r[k].w > 0 && rect_contains(g_cq.body_r[k], x, y)) {
			g_cq.open1 = g_cq.open1 == i + 1 ? 0 : i + 1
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
	if g_cq.open1 == i + 1 do return CQ_BODY_MAX
	return g_cq.n > 1 ? CQ_BODY_MANY : CQ_BODY_ONE
}

@(private = "file")
cq_inner_w :: proc(comp_w: f32) -> f32 {return max(60.0, comp_w - 36.0 - 12.0)}

// Height the quote stack adds to the composer of width `comp_w`.
composer_quotes_area_h :: proc(comp_w: f32) -> f32 {
	if g_cq.n == 0 do return 0
	iw := cq_inner_w(comp_w)
	start := max(0, g_cq.n - CQ_SHOW)
	h: f32 = 12.0 + (start > 0 ? 20.0 : 0.0)
	for i in start ..< g_cq.n {
		h += CQ_HEAD_H + min(cq_full_h(&g_cq.q[i], iw), cq_body_cap(i))
		if i + 1 < g_cq.n do h += CQ_GAP
	}
	return h + 4.0
}

// Draws the stack at the top of composer `r`; returns its height.
composer_quotes_draw :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	g_cq.hit_n = 0
	if g_cq.n == 0 do return 0
	x0 := r.x + 18.0
	w := max(72.0, r.w - 36.0)
	iw := cq_inner_w(r.w)
	ix := x0 + 12.0
	y := r.y + 12.0
	start := max(0, g_cq.n - CQ_SHOW)
	if start > 0 {
		draw_text_ellipsized(dl, fmt.tprintf("%d earlier", start), ix, Rect{ix, y, iw, 16.0}, iw, 11.5, th.text_muted, .Regular)
		y += 20.0
	}
	sm := cq_metrics()
	qth := cq_quote_theme(th)
	for i in start ..< g_cq.n {
		q := &g_cq.q[i]
		full := cq_full_h(q, iw)
		cap := cq_body_cap(i)
		body_h := min(full, cap)
		overflow := full > (g_cq.n > 1 ? CQ_BODY_MANY : CQ_BODY_ONE) + 0.5
		card_h := CQ_HEAD_H + body_h
		draw_rect(dl, Rect{x0, y + 2.0, 2.0, card_h - 4.0}, th.border_strong, 1.0)

		label := "Quote"
		if len(q.who) > 0 do label = fmt.tprintf(q.selection ? "Quoting %s" : "Replying to %s", q.who)
		draw_text_ellipsized(dl, label, ix, Rect{ix, y, iw, 16.0}, max(20.0, iw - 48.0), 11.5, th.text_muted, .Regular)

		k := g_cq.hit_n
		xr := Rect{x0 + w - 18.0, y - 1.0, 18.0, 18.0}
		x_hov := !blocked && rect_contains(xr, mx, my)
		if x_hov do draw_rect(dl, xr, th.hover_fill, 9.0)
		draw_ui_icon(dl, .X_Close, xr.x + 9.0, xr.y + 9.0, 9.5, x_hov ? th.text : th.text_muted)
		tog := Rect{}
		if overflow {
			tog = Rect{xr.x - 22.0, y - 1.0, 18.0, 18.0}
			t_hov := !blocked && rect_contains(tog, mx, my)
			if t_hov do draw_rect(dl, tog, th.hover_fill, 9.0)
			draw_chevron_down(dl, tog.x + 9.0, tog.y + 9.0, t_hov ? th.text : th.text_muted, g_cq.open1 == i + 1)
		}

		br := Rect{ix, y + CQ_HEAD_H, iw, body_h}
		old_clip := clip_push(dl, br)
		old_fade := dl.fade
		if full > body_h + 0.5 do dl.fade = scroll_fade_make(br, 0, full)
		words_layout_or_draw_metal(dl, q.text, false, ix, br.y, iw, sm, &qth, false, "", "", mx, my, true)
		dl.fade = old_fade
		dl.clip = old_clip

		if k < CQ_SHOW {
			g_cq.hit_i[k] = i
			g_cq.x_r[k] = xr
			g_cq.tog_r[k] = tog
			g_cq.body_r[k] = br
			g_cq.hit_n += 1
		}
		y += card_h + (i + 1 < g_cq.n ? CQ_GAP : 0.0)
	}
	return y + 4.0 - r.y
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

// The typed text of a prompt, without its leading quotes or trailing machine-readable blocks.
user_bubble_body :: proc(text_in: string) -> string {
	text := prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text_in))))
	if len(text) == 0 || text[0] != '>' do return text
	_, body := prompt_split_quotes(text)
	return strings.trim_left(body, " \t\r\n")
}

UQ_PART_GAP :: f32(12)

// The words under a bubble's first quotes, and what follows from the next quote on (a message written
// in several places, composer_go.odin).
uq_part :: proc(body: string) -> (head, rest: string) {
	i := strings.index(body, "\n\n> ")
	if i < 0 do return body, ""
	return strings.trim_right(body[:i], " \t\r\n"), body[i + 2:]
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

// measure_text_with_mentions for a user bubble, counting its quote blocks.
user_bubble_measure :: proc(text_in: string, max_w, size_pt, line_h: f32, style: Font_Style = .Regular) -> (used_w, total_h: f32) {
	cw, ch := side_caption_measure(text_in, max_w, size_pt)
	text := prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(text_in))))
	if ch > 0 {
		used_w, total_h = user_bubble_measure(text, max_w, size_pt, line_h, style)
		return max(used_w, cw), total_h + ch
	}
	if len(text) == 0 || text[0] != '>' do return user_text_measure(text, max_w, size_pt, line_h) // bubble_text.odin
	qs, body := prompt_split_quotes(text)
	body = strings.trim_left(body, " \t\r\n")
	total_h = uq_quotes_h(qs, max_w)
	rest: string
	body, rest = uq_part(body)
	if len(body) > 0 {
		_, bh := user_text_measure(body, max_w, size_pt, line_h)
		total_h += UQ_GAP + bh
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
	if len(strings.trim_space(body)) > 0 do cy += UQ_GAP
	return cy - y
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_quotes_markdown_round_trip :: proc(t: ^testing.T) {
	table := "Results:\n\n| Library | p50 | p90 |\n|---|---|---|\n| alpha-ux | 83 ms | 29 ms |"
	code := "Run:\n\n```sh\nodin test src\n\n# done\n```"
	md := quotes_to_markdown({table, code}, "Why is p90 lower?", context.temp_allocator)
	testing.expect_value(t, md, "> Results:\n>\n> | Library | p50 | p90 |\n> |---|---|---|\n> | alpha-ux | 83 ms | 29 ms |\n\n> Run:\n>\n> ```sh\n> odin test src\n>\n> # done\n> ```\n\nWhy is p90 lower?")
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
	qs3, b3 := prompt_split_quotes(quotes_to_markdown({"> earlier\nnow"}, "ok"), context.temp_allocator)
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
	composer_quotes_clear()
	defer composer_quotes_clear()
	testing.expect(t, composer_quote_add("| a | b |\n|---|---|\n| 1 | 2 |", "Opus", false))
	testing.expect(t, composer_quote_add("picked words", "Opus", true))
	testing.expect(t, !composer_quote_add("   ", "Opus", true))
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, composer_quotes_compose("thanks"), "> | a | b |\n> |---|---|\n> | 1 | 2 |\n\n> picked words\n\nthanks")
	composer_quote_remove(0)
	testing.expect_value(t, composer_quotes_compose("x"), "> picked words\n\nx")
	for i in 0 ..< CQ_CAP + 2 do composer_quote_add(fmt.tprintf("q%d", i), "", false)
	testing.expect_value(t, g_cq.n, CQ_CAP)
	testing.expect_value(t, g_cq.q[CQ_CAP - 1].text, fmt.tprintf("q%d", CQ_CAP + 1))
}
