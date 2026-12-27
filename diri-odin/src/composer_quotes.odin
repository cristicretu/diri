package diri

// Reply / Quote in the composer.
//
// Reply on an assistant message, or Quote on a transcript selection, puts the quoted words where the caret
// is, as one block: a thin left bar, a number (inline_images.odin: one numbering with images and files) and
// the quoted markdown rendered by the chat renderer (tables, code, links). A long one shows its first lines
// with a fade; the chevron opens it. ✕ comes with the pointer. The words typed around it have their own
// lines (composer_blocks.odin).
//
// In the text the block is one character, so the caret steps over it, Backspace takes it, and cut, paste
// and undo carry it whole.
//
// On send a quote becomes a markdown blockquote where it was, led by its number. The sent bubble draws each
// with the same code as the box, so a quoted table stays a table. Messages from before this have their
// quotes first, without numbers, and are drawn as they were.
//
// Cost: nothing when there are no quotes. With quotes, each one's full height is measured once per
// width; drawing parses only the visible quotes, like an on-screen reply.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"

CQ_CAP       :: 8
CQ_TEXT_MAX  :: 2000
CQ_BLOCK_H   :: f32(44.0) // a quote in the message box, until it is opened (~2 lines)
UQ_MAX_H     :: f32(128.0) // a quote inside a sent bubble
UQ_GAP       :: f32(8.0)
CQ_DIM       :: f32(0.48) // the others, while the pointer is on one (as the attachment tiles)

Composer_Quote :: struct {
	text:      string, // heap
	key:       int, // its character in the text (inline_images.odin)
	who:       string, // heap; "" = unknown (restored from markdown)
	prefix:    string, // heap; optional line prepended when serialized to prompt (e.g. file:line)
	selection: bool,
	full_h:         f32, // rendered height at full_w, full_tier, full_atlas_gen and full_fonts
	full_w:         f32,
	full_tier:      Size_Tier,
	full_atlas_gen: u32,
	full_fonts:     u32, // text_fonts_gen
}

Composer_Quotes :: struct {
	q:      [CQ_CAP]Composer_Quote,
	n:      int,
	open:   int, // key of the expanded quote (0 = none)
	mx, my: f32, // the pointer, for the blocks drawn this frame
	x_r:    [CQ_CAP]Rect,
	tog_r:  [CQ_CAP]Rect,
	hit_key: [CQ_CAP]int,
	hit_y:  [CQ_CAP]f32, // its row's top, from the top of the box's text
	hit_n:  int,
	hold:   int, // key of the one whose chevron was just pressed: its row stays at hold_y
	hold_y: f32,
	hold_caret: bool, // and the caret in view, as it was
	caret_seen: bool, // the caret's line is in view
	view:       [2]f32, // the size of the text's view when that was so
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

// Its words only, when its character already left the text. They wait for an undo (inline_images.odin).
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

// A quote whose character the caller puts in the text. 0 = nothing to quote.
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

// Quotes `text` at the caret, between the words on either side. Words selected in the box stay: the quote
// goes after them.
composer_quote_add :: proc(text, who: string, selection: bool, prefix := "", app: ^App_State = nil) -> bool {
	app := app != nil ? app : &g_app
	f := &app.composer_field
	if len(field_bytes(f)) - f.len < 4 do return false
	key := composer_quote_new(text, who, selection, prefix)
	if key == 0 do return false
	if _, hi, has := field_sel_range(f); has do f.cursor = hi
	f.sel_anchor = -1
	field_sync_cursor(f)
	if s := field_str(f); f.cursor < len(s) && s[f.cursor] == ' ' do f.cursor += 1 // the line after it doesn't start with the gap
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

// The words alone; composer_inline_reset's half of forgetting everything.
composer_quote_words_clear :: proc() {
	for &q in g_cq.q[:g_cq.n] do composer_quote_free(&q)
	g_cq.n = 0
	g_cq.open = 0
	g_cq.hit_n = 0
}

composer_quotes_clear :: proc() {
	composer_quote_words_clear()
	composer_inline_forget_quotes()
}

// Blockquotes in the composer's text (a restored draft, an edited prompt) become quotes in the box again:
// numbered ones where they are, and any the text starts with.
composer_quotes_absorb :: proc(app: ^App_State) {
	composer_quote_words_clear()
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
	put :: proc(sb: ^strings.Builder, text: string) {
		key := composer_quote_new(text, "", false)
		if key == 0 do return
		b := inline_tok_bytes(key)
		strings.write_bytes(sb, b[:])
	}
	for q in lead do put(&sb, q)
	for p in parts {
		if p.n > 0 do put(&sb, p.text)
		else do strings.write_string(&sb, p.text)
	}
	composer_inline_set_text(app, strings.to_string(sb))
}

// Which block's ✕ or chevron is at (x, y).
@(private = "file")
cq_button_at :: proc(x, y: f32) -> (key: int, remove, ok: bool) {
	for k in 0 ..< g_cq.hit_n {
		if rect_contains(g_cq.x_r[k], x, y) do return g_cq.hit_key[k], true, true
		if rect_contains(g_cq.tog_r[k], x, y) do return g_cq.hit_key[k], false, true
	}
	return
}

composer_quotes_button_hovered :: proc(x, y: f32) -> bool {
	_, _, ok := cq_button_at(x, y)
	return ok
}

composer_quotes_click :: proc(app: ^App_State, x, y: f32) -> bool {
	key, remove, ok := cq_button_at(x, y)
	if !ok do return false
	if remove {
		composer_quote_remove(cq_index(key), app)
	} else {
		g_cq.open = g_cq.open == key ? 0 : key
		for k in 0 ..< g_cq.hit_n do if g_cq.hit_key[k] == key do g_cq.hold_y = g_cq.hit_y[k]
		g_cq.hold, g_cq.hold_caret = key, g_cq.caret_seen
		app.composer_field.stick_bottom = false
	}
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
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

// A quote's block in the message box, in a row `w` wide: how high it is now, and how high its words are.
composer_block_size :: proc(q: ^Composer_Quote, w: f32) -> (shown, full: f32) {
	ag, fonts := diri_os_atlas_gen(), text_fonts_gen()
	if q.full_w != w || q.full_tier != g_app.size_tier || q.full_atlas_gen != ag || q.full_fonts != fonts {
		words_w := max(60.0, w - uq_indent(COMPOSER_FONT_PT) - CQ_X_ROOM)
		q.full_h = max(cq_md_h(composer_quote_words(q), words_w), inline_tok_h(COMPOSER_FONT_PT))
		q.full_w, q.full_tier, q.full_atlas_gen, q.full_fonts = w, g_app.size_tier, ag, fonts
	}
	return g_cq.open == q.key ? q.full_h : min(q.full_h, CQ_BLOCK_H), q.full_h
}

// After a chevron was pressed: its quote's row stays where it was in the box `h` high. Where that would hide a
// caret that was in view, the text moves just enough to show it, unless the chevron would go.
composer_quotes_hold :: proc(rows: ^Composer_Rows, scroll: ^f32, h, caret_top, caret_bot: f32) {
	for b in rows.blocks[:rows.n] do if b.key == g_cq.hold {
		top := composer_rows_top(rows, b.line)
		scroll^ = top - g_cq.hold_y
		top += CQ_BLOCK_PAD + 1.5 + inline_tok_h(COMPOSER_FONT_PT) + 4.0 // the chevron (uq_block_draw)
		bot := top + inline_tok_w(COMPOSER_FONT_PT)
		if !g_cq.hold_caret || max(bot, caret_bot) - min(top, caret_top) > h do return
		scroll^ = clamp(scroll^, max(bot, caret_bot) - h, min(top, caret_top))
	}
}

// Draws it in its row `r`, between the lines of the text (composer_blocks.odin); `at`: the row's top, from the
// top of the text's view. `tint`: it is selected.
composer_block_draw :: proc(dl: ^Draw_List, key: int, r: Rect, at: f32, th: ^Theme, tint: Maybe(Color)) {
	q := composer_quote_for(key)
	if q == nil || g_cq.hit_n == CQ_CAP || dl.clip.w < 0 do return // -1: nothing of it is in view
	shown, full := composer_block_size(q, r.w)
	br := Rect{r.x, r.y + CQ_BLOCK_PAD, r.w, shown}
	seen := dl.clip.w > 0 ? rect_intersect(r, dl.clip) : r
	if col, ok := tint.?; ok do draw_rect(dl, Rect{r.x, r.y + 1.0, r.w, r.h - 2.0}, col, 4.0)
	q0 := dl.count
	linked := g_cinline.hover_key == key
	chip, tog := uq_block_draw(
		dl, composer_quote_words(q), composer_inline_num(key), br, full, r.w - uq_indent(COMPOSER_FONT_PT) - CQ_X_ROOM, COMPOSER_FONT_PT,
		linked, g_cq.open == key, full > CQ_BLOCK_H + 0.5, th, g_cq.mx, g_cq.my, nil, nil,
	)
	if !linked && g_cinline.hover_key >= INLINE_TOK_COMPOSER && composer_inline_placed() > 1 do cq_dim(dl, q0)
	if vis := rect_intersect(chip, seen); vis.w > 0 && vis.h > 0 && g_cinline.hit_n < len(g_cinline.hits) {
		g_cinline.hits[g_cinline.hit_n] = Inline_Hit{r = vis, key = key}
		g_cinline.hit_n += 1
	}
	xr := Rect{r.x + r.w - 18.0, br.y + 1.5, 18.0, 18.0}
	if rect_contains(seen, g_cq.mx, g_cq.my) {
		hov := rect_contains(xr, g_cq.mx, g_cq.my)
		if hov do draw_rect(dl, xr, th.hover_fill, 9.0)
		draw_ui_icon(dl, .X_Close, xr.x + 9.0, xr.y + 9.0, 9.5, hov ? th.text : th.text_muted)
	}
	k := g_cq.hit_n
	g_cq.hit_key[k] = key
	g_cq.hit_y[k] = at
	g_cq.x_r[k] = rect_intersect(xr, seen)
	g_cq.tog_r[k] = tog.w > 0 ? rect_intersect(tog, seen) : {}
	g_cq.hit_n += 1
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
uq_block_h :: proc(p: Uq_Part, w, size_pt, cap: f32) -> (shown, full: f32) {
	full = max(cq_md_h(p.text, w - uq_indent(size_pt)), inline_tok_h(size_pt))
	return p.open ? full : min(full, cap), full
}

// One quote in `r`: the bar, its number, its words `words_w` wide, cut with a fade where `r` ends, and a
// chevron when it `can_open`. The bubble and the message box both draw theirs here.
@(private = "file")
uq_block_draw :: proc(
	dl: ^Draw_List, text: string, num: int, r: Rect, full, words_w, size_pt: f32, linked, open, can_open: bool, th: ^Theme,
	mx, my: f32, wi: ^Words_Interact, sel: ^Words_Selection,
) -> (chip, tog: Rect) {
	draw_rect(dl, Rect{r.x, r.y + 2.0, 2.0, r.h - 4.0}, linked ? th.text : th.border_strong, 1.0)
	chip = Rect{r.x + 10.0, r.y + 1.5, inline_tok_w(size_pt), inline_tok_h(size_pt)}
	inline_draw_chip(dl, chip, num, size_pt, linked, th.text)
	if can_open {
		tog = Rect{chip.x, chip.y + chip.h + 4.0, chip.w, chip.w}
		hov := rect_contains(tog, mx, my)
		if hov do draw_rect(dl, tog, th.hover_fill, tog.h * 0.5)
		draw_chevron_down(dl, tog.x + tog.w * 0.5, tog.y + tog.h * 0.5, hov ? th.text : th.text_muted, open)
	}
	br := Rect{r.x + uq_indent(size_pt), r.y, words_w, r.h}
	old_clip := clip_push(dl, br)
	old_fade := dl.fade
	if full > r.h + 0.5 do dl.fade = scroll_fade_make(br, 0, full)
	qth := cq_quote_theme(th)
	words_layout_or_draw_metal(dl, text, false, br.x, r.y, br.w, cq_metrics(), &qth, false, "", "", -1, -1, true, wi, sel)
	dl.fade = old_fade
	dl.clip = old_clip
	return
}

// Typed text with its numbered quotes in place; `cap`: how much of a closed one shows.
uq_parts_h :: proc(parts: []Uq_Part, max_w, size_pt, line_h: f32, cap := UQ_MAX_H) -> (h: f32) {
	for p, i in parts {
		if i > 0 do h += UQ_GAP
		if p.n > 0 {
			bh, _ := uq_block_h(p, max_w, size_pt, cap)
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
	return uq_parts_draw(dl, uq_parts(body), x, y, w, size_pt, line_h, th, zoom_key, total, wi, sel, mx, my, toggles)
}

uq_parts_draw :: proc(
	dl: ^Draw_List, parts: []Uq_Part, x, y, w, size_pt, line_h: f32, th: ^Theme, zoom_key: u64 = 0, total := 0,
	wi: ^Words_Interact = nil, sel: ^Words_Selection = nil, mx: f32 = -1e6, my: f32 = -1e6, toggles: ^[dynamic]Uq_Toggle = nil, cap := UQ_MAX_H,
) -> f32 {
	cy := y
	for p, i in parts {
		if i > 0 do cy += UQ_GAP
		if p.n == 0 {
			_, _ = user_text_layout(dl, p.text, x, cy, w, size_pt, line_h, th.text, th, wi, sel)
			_, ph := user_text_measure(p.text, w, size_pt, line_h)
			cy += ph
			continue
		}
		bh, full := uq_block_h(p, w, size_pt, cap)
		q0 := dl.count
		chip, tog := uq_block_draw(
			dl, p.text, p.n, Rect{x, cy, w, bh}, full, w - uq_indent(size_pt), size_pt, sent_inline_is_linked(zoom_key, p.n), p.open,
			toggles != nil && full > cap + 0.5, th, mx, my, wi, sel,
		)
		sent_inline_record(dl, chip, zoom_key, p.n)
		if tog.w > 0 do append(toggles, Uq_Toggle{tog, p.n})
		if sent_inline_is_dimmed(zoom_key, p.n, total) do cq_dim(dl, q0)
		cy += bh
	}
	return cy - y
}

// A draft's text as inline_draft_to_runes gives it, with the words of the quotes kept beside it.
uq_parts_of_draft :: proc(s: string, quotes: []Stash_Quote) -> []Uq_Part {
	out := make([dynamic]Uq_Part, 0, 8, context.temp_allocator)
	p := 0
	for i := 0; i <= len(s); i += 1 {
		key, ok := inline_tok_at(s, i)
		ok = ok && Inline_Kind(key >> 8) == .Quote
		if !ok && i < len(s) do continue
		if t := strings.trim_space(s[p:i]); len(t) > 0 do append(&out, Uq_Part{text = t})
		if !ok do break
		for q in quotes do if q.n == key & 0xFF {
			append(&out, Uq_Part{text = len(q.prefix) > 0 ? fmt.tprintf("%s\n%s", q.prefix, q.text) : q.text, n = q.n})
			break
		}
		p = i + 4
		i += 3
	}
	return out[:]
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
	// One too many: the first goes.
	for i in 0 ..< CQ_CAP + 2 do composer_quote_add(fmt.tprintf("q%d", i), "", false)
	testing.expect_value(t, g_cq.n, CQ_CAP)
	testing.expect_value(t, g_cq.q[CQ_CAP - 1].text, fmt.tprintf("q%d", CQ_CAP + 1))
	testing.expect_value(t, f.len, len("thanks") + 4 * CQ_CAP)
}
