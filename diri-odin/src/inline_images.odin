package diri

import "base:runtime"
import "core:math/bits"
import "core:strings"

// ── Inline attachments: quiet numeric footnote anchors paired with numbered tiles ─
//
// An image or file pasted, dropped or picked while writing keeps one tile in the attachment strip
// (or sent attachment row) with a corner index badge ("1", "2", ...), and places a compact numeric
// footnote anchor in the flow of the text at the caret. Hovering either the anchor or its tile
// highlights both and dims siblings; clicking a sent image's anchor or thumbnail opens zoom.
// The agent reads "[Image N]" or "[File N]" at that spot, matching the Nth entry in [Attached files].
// All kinds share one numbering, in order of appearance: an image, a file, an image are 1, 2, 3.
//
// A quote (composer_quotes.odin) is numbered with them. It is a block in the text, with its words, and
// the agent reads the quoted words themselves at that spot, as a blockquote led by the number:
//
//   Make [Image 1] match
//
//   > [2]
//   > the quoted words
//
//   but smaller, see [File 3]
//
// The number is what tells a quote from a ">" line someone typed or pasted. Attachments keep their
// own list, and its numbers skip the quotes': here 1 and 3 (inline_att_num).
//
// In memory the anchor is one character: a private-use rune that measure_text gives a constant
// advance and draw_text draws as the anchor chip. Wrapping, caret x, hit-testing, selection, bubble
// sizing and drawing all go through measure_text / draw_text, so they share one layout and
// renumbering never shifts line wraps. The caret steps over it, Backspace takes it, undo brings it back.
//
// Keys 0x80..0xFF are the message box's: one per attachment, stable while the draft lives, so cut,
// paste, undo and redo carry the attachment with its character (g_cinline). A sent message's keys
// are its kind << 8 | its number (1..0x7F); each kind has its own 256 runes, going down from
// INLINE_TOK_BASE, so text copied out of a bubble knows its kind without the message.
//
// Stored text never holds the rune. A sent message keeps "[Image N]" / "[File N]" in
// Store_Message.text (what the agent read, readable on the phone, in session reads and in copies)
// and att_refs, stamped on the user messages with attachments the daemon writes: the version says
// which references are drawn in place. Messages without it are older and their text is drawn
// exactly as typed.
//
// A new kind of attachment: a value in Inline_Kind, its word in inline_ref_open, an ATT_REFS_V* that
// admits it.

INLINE_TOK_BASE :: u32(0x10FE00) // Supplementary Private Use Area-B
INLINE_TOK_COMPOSER :: 0x80
INLINE_TOK_R :: f32(5.0)

// Store_Message.att_refs: which references in the text are attachment N, shown in place.
ATT_REFS_V1 :: 1 // "[Image N]"
ATT_REFS_V2 :: 2 // and "[File N]", for an attachment that isn't an image
ATT_REFS_V3 :: 3 // and numbered quotes in place, which attachment numbers skip
ATT_REFS_LATEST :: ATT_REFS_V3

Inline_Kind :: enum u8 {
	Image,
	File, // documents, videos, folders (their path ends in "/")
	Quote, // a sent one's key has INLINE_QUOTE_OPEN set while it is shown whole
}

INLINE_QUOTE_OPEN :: 0x40
INLINE_QUOTE_MAX  :: 31 // numbers are kept as bits of a u32

@(rodata)
inline_ref_open := [Inline_Kind]string{
	.Image = "[Image ",
	.File  = "[File ",
	.Quote = "[Quote ", // only in drafts, which keep their quotes beside the text (prompt_stash.odin)
}

inline_kind_of :: proc(path: string) -> Inline_Kind {
	return att_is_image_path(path) ? .Image : .File
}

inline_sent_key :: proc(kind: Inline_Kind, n: int) -> int {
	return int(kind) << 8 | n
}

inline_key_is_draft :: proc(key: int) -> bool {
	return key >= INLINE_TOK_COMPOSER && key <= 0xFF
}

inline_tok_bytes :: proc(key: int) -> [4]u8 {
	r := INLINE_TOK_BASE - (u32(key >> 8) << 8) + u32(key & 0xFF)
	return {0xF0 | u8(r >> 18), 0x80 | u8((r >> 12) & 0x3F), 0x80 | u8((r >> 6) & 0x3F), 0x80 | u8(r & 0x3F)}
}

// Key of the token starting at byte i, if one does.
inline_tok_at :: proc(s: string, i: int) -> (key: int, ok: bool) {
	if i < 0 || i + 4 > len(s) || s[i] != 0xF4 || s[i + 1] != 0x8F do return 0, false
	b2, b3 := s[i + 2], s[i + 3]
	if b2 < 0x80 || b2 > 0xBB || (b3 & 0xC0) != 0x80 do return 0, false
	kind := int(0xBB - b2) >> 2
	if kind >= len(Inline_Kind) do return 0, false
	return kind << 8 | int(b2 & 3) << 6 | int(b3 & 0x3F), true
}

inline_has_tok :: proc(s: string) -> bool {
	i := 0
	for i < len(s) {
		j := strings.index_byte(s[i:], 0xF4)
		if j < 0 do return false
		if _, ok := inline_tok_at(s, i + j); ok do return true
		i += j + 1
	}
	return false
}

// Compact rounded footnote chip (~18pt tall x 20pt wide at 15pt text), constant across digits so
// measure_text / draw_text share one width and renumbering never rewraps lines.
inline_tok_h :: proc(pt: f32) -> f32 {
	return f32(int(pt * 1.2 + 0.5))
}

inline_tok_w :: proc(pt: f32) -> f32 {
	return inline_tok_h(pt) + 2.0
}

// Advance: the chip plus a hairline of room on each side, like a glyph's bearings.
inline_tok_adv :: proc(pt: f32) -> f32 {
	return inline_tok_w(pt) + 4.0
}

// The anchor chip whose advance starts at x, on the line whose baseline is `baseline`:
// optically centred on the line box (draw_text_centered_y puts the baseline pt * 0.35 under its middle).
inline_tok_rect :: proc(x, baseline, pt: f32) -> Rect {
	w := inline_tok_w(pt)
	h := inline_tok_h(pt)
	snap :: proc(v: f32) -> f32 { return f32(int(v * 2.0 + 0.5)) * 0.5 }
	return Rect{snap(x + 2.0), snap(baseline - pt * 0.35 - h * 0.5), w, h}
}

// Format a small positive integer into `buf` without allocating.
inline_digits :: proc(buf: []u8, n: int) -> string {
	if n <= 0 || len(buf) == 0 do return ""
	v := n
	end := len(buf)
	for v > 0 && end > 0 {
		end -= 1
		buf[end] = u8('0' + v % 10)
		v /= 10
	}
	return string(buf[end:])
}

// Small top-left corner index badge ("1", "2", ...) over a numbered tile.
inline_draw_thumb_badge :: proc(dl: ^Draw_List, thumb: Rect, idx: int, compact: bool, alpha: f32 = 1.0) {
	if idx <= 0 do return
	nb: [8]u8
	lbl := inline_digits(nb[:], idx)
	inset: f32 = compact ? 3.0 : 5.0
	bh: f32 = compact ? 15.0 : 17.0
	pt: f32 = compact ? 10.0 : 10.5
	rad: f32 = compact ? 4.0 : 5.0
	nw := measure_text(lbl, pt, .Semibold)
	bw := max(bh, nw + 8.0)
	br := Rect{thumb.x + inset, thumb.y + inset, bw, bh}
	bg := Color{0.07, 0.07, 0.08, 0.84 * alpha}
	fg := Color{0.96, 0.96, 0.97, alpha}
	if active_skin_spec().input_style == .IOS6_Field { // Mail's count badge, ringed like the remove button
		bg = rgba_hex(0x7E8EAE, alpha)
		rad = br.h * 0.5
		draw_rect(dl, rect_inset(br, -1.5), Color{1, 1, 1, alpha}, rad + 1.5)
	}
	draw_rect(dl, br, bg, rad)
	draw_text_centered_y(dl, lbl, br.x + (br.w - nw) * 0.5, br, pt, fg, .Semibold)
}

// measure_text for text holding tokens (platform.odin): the runs between them, plus their advances.
inline_measure :: proc(text: string, size_pt: f32, style: Font_Style) -> f32 {
	w: f32 = 0
	p := 0
	i := 0
	for i < len(text) {
		j := strings.index_byte(text[i:], 0xF4)
		if j < 0 do break
		at := i + j
		if _, ok := inline_tok_at(text, at); ok {
			if at > p do w += measure_text(text[p:at], size_pt, style)
			w += inline_tok_adv(size_pt)
			p = at + 4
			i = p
		} else {
			i = at + 1
		}
	}
	if p < len(text) do w += measure_text(text[p:], size_pt, style)
	return w
}

// draw_text for text holding tokens (platform.odin).
inline_draw :: proc(dl: ^Draw_List, text: string, x, baseline_y, size_pt: f32, color: Color, style: Font_Style) -> f32 {
	w: f32 = 0
	p := 0
	i := 0
	for i < len(text) {
		j := strings.index_byte(text[i:], 0xF4)
		if j < 0 do break
		at := i + j
		if key, ok := inline_tok_at(text, at); ok {
			if at > p do w += draw_text(dl, text[p:at], x + w, baseline_y, size_pt, color, style)
			inline_draw_token(dl, key, x + w, baseline_y, size_pt, color)
			w += inline_tok_adv(size_pt)
			p = at + 4
			i = p
		} else {
			i = at + 1
		}
	}
	if p < len(text) do w += draw_text(dl, text[p:], x + w, baseline_y, size_pt, color, style)
	return w
}

// ── Bidirectional hover linking for sent messages ────────────────────────────

SENT_INLINE_MAX_HITS :: 256

Sent_Inline_Hit :: struct {
	r:       Rect,
	msg_key: u64,
	idx:     int, // 1-based attachment index
}

Sent_Inline_Hover :: struct {
	cur:       [SENT_INLINE_MAX_HITS]Sent_Inline_Hit,
	cur_n:     int,
	prev:      [SENT_INLINE_MAX_HITS]Sent_Inline_Hit,
	prev_n:    int,
	hover_msg: u64, // zoom_key of the hovered sent message, or 0
	hover_idx: int, // 1-based index of the hovered anchor or thumbnail, or 0
}

g_sinline: Sent_Inline_Hover

// Once per frame before chat / split panes draw: last frame's sent anchors and thumbnails become
// this frame's hover targets so both sides light up in the same frame.
sent_inline_frame :: proc(mx, my: f32, blocked: bool) {
	g_sinline.prev = g_sinline.cur
	g_sinline.prev_n = g_sinline.cur_n
	g_sinline.cur_n = 0
	g_sinline.hover_msg = 0
	g_sinline.hover_idx = 0
	if blocked do return
	for i := g_sinline.prev_n - 1; i >= 0; i -= 1 {
		h := g_sinline.prev[i]
		if rect_contains(h.r, mx, my) {
			g_sinline.hover_msg = h.msg_key
			g_sinline.hover_idx = h.idx
			return
		}
	}
}

sent_inline_record :: proc(dl: ^Draw_List, r: Rect, msg_key: u64, idx: int) {
	if msg_key == 0 || idx <= 0 || g_sinline.cur_n >= len(g_sinline.cur) do return
	vis := r
	if dl.clip.w < 0 || dl.clip.h < 0 {
		return
	} else if dl.clip.w > 0 && dl.clip.h > 0 {
		vis = rect_intersect(r, dl.clip)
		if vis.w <= 0 || vis.h <= 0 do return
	}
	g_sinline.cur[g_sinline.cur_n] = Sent_Inline_Hit{r = vis, msg_key = msg_key, idx = idx}
	g_sinline.cur_n += 1
}

sent_inline_is_linked :: proc(msg_key: u64, idx: int) -> bool {
	return msg_key != 0 && idx > 0 && g_sinline.hover_msg == msg_key && g_sinline.hover_idx == idx
}

sent_inline_is_dimmed :: proc(msg_key: u64, idx: int, placed_count: int) -> bool {
	return placed_count > 1 && msg_key != 0 && g_sinline.hover_msg == msg_key && g_sinline.hover_idx > 0 && g_sinline.hover_idx != idx
}

// ── What a token shows ───────────────────────────────────────────────────────

// Set around drawing a sent message: its attachments (for its own keys), the zoom key of the
// message (attachment_zoom.odin) and the theme's colours. Restore the returned value after.
Inline_Ctx :: struct {
	atts:       []string,
	quotes:     u32, // numbers its quotes have
	zoom_key:   u64,
	themed:     bool,
	fill:       Color, // default chip fill (th.hover_fill)
	border:     Color, // default chip border (th.border)
	num_col:    Color, // default numeral (th.text_secondary)
	hi_fill:    Color, // linked/hovered chip fill (th.primary_bg)
	hi_num_col: Color, // linked/hovered numeral (th.primary_fg)
}

inline_ctx_make :: proc(th: ^Theme, atts: []string = nil, zoom_key: u64 = 0, quotes: u32 = 0) -> Inline_Ctx {
	return Inline_Ctx{
		quotes     = quotes,
		atts       = atts,
		zoom_key   = zoom_key,
		themed     = true,
		fill       = th.hover_fill,
		border     = th.border,
		num_col    = th.text_secondary,
		hi_fill    = th.primary_bg,
		hi_num_col = th.primary_fg,
	}
}

@(private = "file")
g_ictx: Inline_Ctx

inline_ctx_set :: proc(ctx: Inline_Ctx) -> Inline_Ctx {
	old := g_ictx
	g_ictx = ctx
	return old
}

inline_ctx_restore :: proc(old: Inline_Ctx) {
	g_ictx = old
}

inline_tok_path :: proc(key: int) -> string {
	if inline_key_is_draft(key) {
		for e in g_cinline.entries do if int(e.key) == key && !e.parked do return e.path
		return ""
	}
	if Inline_Kind(key >> 8) == .Quote do return ""
	if i := inline_att_idx(key & 0xFF, g_ictx.quotes); i >= 0 && i < len(g_ictx.atts) do return g_ictx.atts[i]
	return ""
}

@(private = "file")
inline_scale_alpha :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}

@(private = "file")
inline_draw_token :: proc(dl: ^Draw_List, key: int, x, baseline, pt: f32, color: Color) {
	r := inline_tok_rect(x, baseline, pt)
	composer := inline_key_is_draft(key)
	sent_n := key & 0xFF
	if composer && g_cinline.hit_n < len(g_cinline.hits) {
		g_cinline.hits[g_cinline.hit_n] = Inline_Hit{r = r, key = key}
		g_cinline.hit_n += 1
	}
	path := inline_tok_path(key)
	// Sent inline anchors link with their tile both ways, and open zoom on click when there is a
	// picture or video to show, only when the caller provided a non-zero zoom_key (never in canvas mini-cards
	// or flying home-send bubbles).
	if !composer && g_ictx.zoom_key != 0 {
		sent_inline_record(dl, r, g_ictx.zoom_key, sent_n)
		if vid := att_is_video_path(path); vid || att_is_image_path(path) {
			_ = zoom_thumb(dl, r, path, g_ictx.zoom_key | u64(0x40 + sent_n), true, INLINE_TOK_R, is_video = vid)
		}
	}

	num := composer ? composer_inline_num(key) : sent_n
	linked := false
	if g_ictx.themed {
		linked = composer ? (key == g_cinline.hover_key) : sent_inline_is_linked(g_ictx.zoom_key, sent_n)
	}
	inline_draw_chip(dl, r, num, pt, linked, color)
}

// The chip itself, in the colours of the Inline_Ctx being drawn; without one, shades of `color`.
inline_draw_chip :: proc(dl: ^Draw_List, r: Rect, num: int, pt: f32, linked: bool, color: Color) {
	a := color[3]
	if skin_draw_token(dl, r, linked, a) {
		// its number goes on below
	} else if linked {
		draw_rect(dl, r, inline_scale_alpha(g_ictx.hi_fill, a), INLINE_TOK_R)
	} else {
		fill := g_ictx.themed ? g_ictx.fill : Color{color[0], color[1], color[2], 0.07}
		border := g_ictx.themed ? g_ictx.border : Color{color[0], color[1], color[2], 0.12}
		draw_rect(dl, r, inline_scale_alpha(fill, a), INLINE_TOK_R, inline_scale_alpha(border, a), 1.0)
	}

	if num > 0 {
		nb: [8]u8
		lbl := inline_digits(nb[:], num)
		num_pt := max(9.5, pt * 0.77)
		nw := measure_text(lbl, num_pt, .Semibold)
		nx := r.x + (r.w - nw) * 0.5
		ncol := linked ? g_ictx.hi_num_col : (g_ictx.themed ? g_ictx.num_col : Color{color[0], color[1], color[2], 0.72})
		draw_text_centered_y(dl, lbl, nx, r, num_pt, inline_scale_alpha(ncol, a), .Semibold)
	}
}

// ── Numbers ──────────────────────────────────────────────────────────────────
// `quotes` has bit N set when number N is a quote. Attachments take the other numbers in list order.

inline_att_num :: proc(idx: int, quotes: u32) -> int {
	left := idx
	for n := 1; ; n += 1 {
		if n <= INLINE_QUOTE_MAX && quotes & (1 << u32(n)) != 0 do continue
		if left == 0 do return n
		left -= 1
	}
}

// The 0-based attachment with number n, or -1.
inline_att_idx :: proc(n: int, quotes: u32) -> int {
	if n < 1 do return -1
	if n > INLINE_QUOTE_MAX do return n - 1 - int(bits.count_ones(quotes))
	if quotes & (1 << u32(n)) != 0 do return -1
	return n - 1 - int(bits.count_ones(quotes & (1 << u32(n) - 1)))
}

// A numbered quote starts at byte i: a blockquote whose first line is "[N]". `end`: where its words start.
inline_quote_label_at :: proc(s: string, i: int) -> (n, end: int, ok: bool) {
	if !strings.has_prefix(s[i:], "> [") || (i > 0 && s[i - 1] != '\n') do return
	if i > 0 {
		prev := strings.last_index_byte(s[:i - 1], '\n') + 1
		if s[prev] == '>' do return // inside another one
	}
	k := i + 3
	start := k
	for k < len(s) && k - start < 2 && s[k] >= '0' && s[k] <= '9' {
		n = n * 10 + int(s[k] - '0')
		k += 1
	}
	if k == start || s[start] == '0' || n > INLINE_QUOTE_MAX || !strings.has_prefix(s[k:], "]\n>") do return 0, 0, false
	return n, k + 2, true
}

// The numbers of the quotes in a sent prompt.
inline_quote_mask :: proc(s: string) -> (mask: u32) {
	i := 0
	for i < len(s) {
		j := strings.index(s[i:], "> [")
		if j < 0 do return
		i += j
		if n, _, ok := inline_quote_label_at(s, i); ok do mask |= 1 << u32(n)
		i += 3
	}
	return
}

// Byte i is in a numbered quote: what it says there are the quoted words, not references.
@(private = "file")
inline_in_quote :: proc(s: string, i: int) -> bool {
	at := strings.last_index_byte(s[:i], '\n') + 1
	if s[at] != '>' do return false
	for at > 0 {
		prev := strings.last_index_byte(s[:at - 1], '\n') + 1
		if s[prev] != '>' do break
		at = prev
	}
	_, _, ok := inline_quote_label_at(s, at)
	return ok
}

// Store_Message.att_refs for a message being written.
att_refs_for :: proc(text: string, att_count: int) -> int {
	if inline_quote_mask(text) != 0 do return ATT_REFS_V3
	return att_count > 0 ? ATT_REFS_V2 : 0
}

// ── Sent messages ────────────────────────────────────────────────────────────

// The next reference in `text` at or after byte `from` that names one of `atts`: "[Image N]" when
// attachment N is an image, "[File N]" when it is anything else, as far as `att_refs` goes.
// Anything that names nothing is text.
Inline_Ref :: struct {
	at, end: int, // its bytes
	kind:    Inline_Kind,
	n:       int, // its number
	idx:     int, // the attachment it names
}

// `quotes`: the numbers quotes have, when the text itself doesn't hold them (a draft).
inline_ref_next :: proc(text: string, from: int, atts: []string, att_refs := ATT_REFS_LATEST, quotes: Maybe(u32) = nil) -> (ref: Inline_Ref, ok: bool) {
	if len(atts) == 0 || att_refs < ATT_REFS_V1 do return
	mask, given := quotes.?
	if !given && att_refs >= ATT_REFS_V3 do mask = inline_quote_mask(text)
	for i := from; i < len(text); i += 1 {
		j := strings.index_byte(text[i:], '[')
		if j < 0 do return
		i += j
		if ref, ok = inline_ref_at(text, i, atts, att_refs, mask); ok {
			if given || mask == 0 || !inline_in_quote(text, i) do return
			ok = false
		}
	}
	return {}, false
}

inline_ref_at :: proc(s: string, i: int, atts: []string, att_refs := ATT_REFS_LATEST, quotes: u32 = 0) -> (ref: Inline_Ref, ok: bool) {
	if att_refs < ATT_REFS_V1 do return
	for open, kind in inline_ref_open {
		if kind == .Quote || (kind == .File && att_refs < ATT_REFS_V2) do continue
		if !strings.has_prefix(s[i:], open) do continue
		k := i + len(open)
		start, n := k, 0
		for k < len(s) && k - start < 4 && s[k] >= '0' && s[k] <= '9' {
			n = n * 10 + int(s[k] - '0')
			k += 1
		}
		if k == start || k >= len(s) || s[k] != ']' || s[start] == '0' do return
		idx := inline_att_idx(n, quotes)
		if idx < 0 || idx >= len(atts) || n >= INLINE_TOK_COMPOSER || inline_kind_of(atts[idx]) != kind do return
		return Inline_Ref{i, k + 1, kind, n, idx}, true
	}
	return
}

// Bitmask of 0-based attachment indices (0..127) the text refers to: their tiles show a number.
inline_ref_mask :: proc(text: string, atts: []string, att_refs := ATT_REFS_LATEST) -> (mask: u128) {
	ref, ok := inline_ref_next(text, 0, atts, att_refs)
	for ok {
		if ref.idx < 128 do mask |= u128(1) << u32(ref.idx)
		ref, ok = inline_ref_next(text, ref.end, atts, att_refs)
	}
	return
}

user_msg_ref_mask :: proc(m: ^Store_Message) -> u128 {
	return inline_ref_mask(m.text, m.attachments[:], m.att_refs)
}

user_msg_quote_mask :: proc(m: ^Store_Message) -> u32 {
	return m.att_refs >= ATT_REFS_V3 ? inline_quote_mask(m.text) : 0
}

// Whether a sent message's text is nothing but references to its attachments (and whitespace): the
// attachment row says it all, so it is drawn without a bubble. A reference the row shows no
// tile for keeps the bubble.
user_msg_only_atts :: proc(m: ^Store_Message) -> bool {
	return text_only_atts(m.text, m.attachments[:], m.att_refs)
}

text_only_atts :: proc(s: string, atts: []string, att_refs := ATT_REFS_LATEST) -> bool {
	if len(atts) == 0 do return false
	i := 0
	for i < len(s) {
		if strings.is_ascii_space(rune(s[i])) {
			i += 1
			continue
		}
		ref, ok := inline_ref_at(s, i, atts, att_refs)
		if !ok || ref.idx >= USER_ATT_MAX do return false
		i = ref.end
	}
	return true
}

// The text a sent message is drawn from: a reference becomes its attachment's anchor when the
// message was written with references of that kind. Anything else is unchanged.
// Only attachments, sent beside other panes: the bubble is just the caption naming those (side_panes.odin).
user_msg_display_text :: proc(m: ^Store_Message) -> string {
	if m == nil do return ""
	out := m.text
	if m.att_refs >= ATT_REFS_V1 && len(m.attachments) > 0 {
		if body, side := prompt_split_side(out); len(side) > 0 && text_only_atts(body, m.attachments[:], m.att_refs) {
			out = side
		} else {
			out = inline_refs_to_runes(out, m.attachments[:], m.att_refs)
		}
	}
	if m.att_refs >= ATT_REFS_V3 do out = inline_quotes_to_runes(out, m.quotes_open)
	if privacy_mode_active() {
		out = privacy_redact_text(out, context.temp_allocator)
	}
	return out
}

// Each reference -> its token. Returns `text` itself when there are none.
inline_refs_to_runes :: proc(text: string, atts: []string, att_refs := ATT_REFS_LATEST, allocator := context.temp_allocator, quotes: Maybe(u32) = nil) -> string {
	ref, ok := inline_ref_next(text, 0, atts, att_refs, quotes)
	if !ok do return text
	sb := strings.builder_make_len_cap(0, len(text), allocator)
	p := 0
	for ok {
		strings.write_string(&sb, text[p:ref.at])
		b := inline_tok_bytes(inline_sent_key(ref.kind, ref.n))
		strings.write_bytes(&sb, b[:])
		p = ref.end
		ref, ok = inline_ref_next(text, p, atts, att_refs, quotes)
	}
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

// The text for an agent that is not given `atts`: each one's path where it was, the rest at the end.
inline_refs_to_paths :: proc(text: string, atts: []string, att_refs: int, allocator := context.temp_allocator) -> string {
	if len(atts) == 0 do return text
	sb := strings.builder_make_len_cap(0, len(text) + 64, allocator)
	placed: u64
	p := 0
	ref, ok := inline_ref_next(text, 0, atts, att_refs)
	for ok {
		strings.write_string(&sb, text[p:ref.at])
		strings.write_string(&sb, atts[ref.idx])
		if ref.idx < 64 do placed |= 1 << u64(ref.idx)
		p = ref.end
		ref, ok = inline_ref_next(text, p, atts, att_refs)
	}
	strings.write_string(&sb, text[p:])
	sep := "\n\n"
	for a, i in atts do if i >= 64 || placed & (1 << u64(i)) == 0 {
		strings.write_string(&sb, sep)
		strings.write_string(&sb, a)
		sep = "\n"
	}
	return strings.to_string(sb)
}

// Each numbered quote's "[N]" -> its token, so that what draws the text (composer_quotes.odin) can tell
// it from a blockquote in a message without them. `open`: numbers of the ones shown whole.
inline_quotes_to_runes :: proc(text: string, open: u32 = 0, allocator := context.temp_allocator) -> string {
	if inline_quote_mask(text) == 0 do return text
	sb := strings.builder_make_len_cap(0, len(text) + 8, allocator)
	p, i := 0, 0
	for i < len(text) {
		j := strings.index(text[i:], "> [")
		if j < 0 do break
		i += j
		if n, end, ok := inline_quote_label_at(text, i); ok {
			strings.write_string(&sb, text[p:i + 2])
			b := inline_tok_bytes(inline_sent_key(.Quote, n | (open & (1 << u32(n)) != 0 ? INLINE_QUOTE_OPEN : 0)))
			strings.write_bytes(&sb, b[:])
			p = end - 1 // from the line break
		}
		i += 3
	}
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

// The same text once `by` numbers come before its own.
inline_refs_shift :: proc(text: string, atts: []string, by: int, allocator := context.temp_allocator) -> string {
	if by == 0 do return text
	quotes := inline_quote_mask(text)
	sb := strings.builder_make_len_cap(0, len(text) + 8, allocator)
	p := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '>' && quotes != 0 {
			if n, end, ok := inline_quote_label_at(text, i); ok {
				strings.write_string(&sb, text[p:i + 3])
				strings.write_int(&sb, n + by)
				p = end - 2 // from the "]"
			}
		} else if text[i] == '[' {
			if ref, ok := inline_ref_at(text, i, atts, quotes = quotes); ok && !(quotes != 0 && inline_in_quote(text, i)) {
				strings.write_string(&sb, text[p:i])
				strings.write_string(&sb, inline_ref_text(ref.kind, ref.n + by))
				p = ref.end
			}
		}
	}
	if p == 0 do return text
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

inline_ref_text :: proc(kind: Inline_Kind, n: int, allocator := context.temp_allocator) -> string {
	buf: [16]u8
	sb := strings.builder_from_bytes(buf[:])
	strings.write_string(&sb, inline_ref_open[kind])
	strings.write_int(&sb, n)
	strings.write_byte(&sb, ']')
	return strings.clone(strings.to_string(sb), allocator)
}

// A quote as a blockquote of its own, a blank line before it and after it. `n` > 0: led by its number.
@(private = "file")
Quote_Writer :: struct {
	sb:    strings.Builder,
	after: bool, // a quote was written last
}

@(private = "file")
qw_text :: proc(w: ^Quote_Writer, s: string) {
	s := s
	if w.after { // what follows starts a paragraph
		s = strings.trim_left(strings.trim_left(s, " \t"), "\r\n")
		if len(s) == 0 do return
		strings.write_string(&w.sb, "\n\n")
		w.after = false
	}
	strings.write_string(&w.sb, s)
}

@(private = "file")
qw_quote :: proc(w: ^Quote_Writer, text: string, n: int) {
	for len(w.sb.buf) > 0 && strings.is_ascii_space(rune(w.sb.buf[len(w.sb.buf) - 1])) do pop(&w.sb.buf)
	if len(w.sb.buf) > 0 do strings.write_string(&w.sb, "\n\n")
	if n > 0 {
		strings.write_string(&w.sb, "> [")
		strings.write_int(&w.sb, n)
		strings.write_string(&w.sb, "]\n")
	}
	rest := text
	first := true
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_right(line, "\r")
		if !first do strings.write_byte(&w.sb, '\n')
		strings.write_string(&w.sb, len(l) > 0 ? "> " : ">")
		strings.write_string(&w.sb, l)
		first = false
	}
	w.after = true
}

// Text that leaves the app (copy from the chat): a sent message's token goes back to "[Image N]"
// or "[File N]", a draft's to its file path or its quoted words.
inline_runes_to_text :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !inline_has_tok(s) do return s
	w := Quote_Writer{sb = strings.builder_make_len_cap(0, len(s) + 32, allocator)}
	p := 0
	for i := 0; i < len(s); i += 1 {
		key, ok := inline_tok_at(s, i)
		if !ok do continue
		if i > p do qw_text(&w, s[p:i])
		if !inline_key_is_draft(key) {
			qw_text(&w, inline_ref_text(Inline_Kind(key >> 8), key & 0xFF))
		} else if q := composer_quote_for(key); q != nil {
			qw_quote(&w, composer_quote_words(q), 0)
		} else {
			qw_text(&w, inline_tok_path(key))
		}
		p = i + 4
		i += 3
	}
	if p < len(s) do qw_text(&w, s[p:])
	return strings.to_string(w.sb)
}

// ── The message box ──────────────────────────────────────────────────────────

Inline_Entry :: struct {
	key:    u8,
	path:   string,
	parked: bool, // its character left the text (deleted, cut, ×): kept so undo or paste brings it back
	num:    u8, // the number it shows
	quote:  bool, // a quote: no path, its words are in g_cq
	q:      Composer_Quote, // and here once it left the box
}

Inline_Hit :: struct {
	r:   Rect,
	key: int,
}

Composer_Inline :: struct {
	entries:    [dynamic]Inline_Entry,
	next:       int,
	hover_key:  int, // token or strip tile under the pointer (both light up), or -1
	hits:       [COMPOSER_MAX_ATTACHMENTS]Inline_Hit, // tokens drawn this frame
	hit_n:      int,
	prev:       [COMPOSER_MAX_ATTACHMENTS]Inline_Hit, // and last frame, for the pointer
	prev_n:     int,
	last:         [dynamic]u8, // the text as the last sync left it (kept only when inline tokens are present)
	last_hash:    u64,
	last_len:     int,
	last_has_tok: bool,
}

g_cinline: Composer_Inline

@(private = "file")
ci_alloc :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
ci_entry :: proc(key: int) -> int {
	for e, i in g_cinline.entries do if int(e.key) == key do return i
	return -1
}

@(private = "file")
ci_att_index :: proc(app: ^App_State, path: string) -> int {
	for a, i in app.composer_attachments do if a == path do return i
	norm := att_path_trim(path)
	if len(norm) == 0 do return -1
	for a, i in app.composer_attachments do if att_path_trim(a) == norm do return i
	return -1
}

@(private = "file")
ci_new_key :: proc(path: string) -> int {
	if g_cinline.entries == nil do g_cinline.entries = make([dynamic]Inline_Entry, 0, 8, ci_alloc())
	for _ in 0 ..< 128 {
		k := INLINE_TOK_COMPOSER + g_cinline.next % 128
		g_cinline.next += 1
		if ci_entry(k) >= 0 do continue
		append(&g_cinline.entries, Inline_Entry{key = u8(k), path = strings.clone(path, ci_alloc())})
		return k
	}
	return -1
}

@(private = "file")
ci_drop_entry :: proc(i: int) {
	delete(g_cinline.entries[i].path, ci_alloc())
	composer_quote_free(&g_cinline.entries[i].q)
	ordered_remove(&g_cinline.entries, i)
}

composer_inline_num :: proc(key: int) -> int {
	i := ci_entry(key)
	return i >= 0 ? int(g_cinline.entries[i].num) : 0
}

// Numbers everything in the text by order of appearance.
@(private = "file")
ci_renumber :: proc(app: ^App_State) {composer_inline_renumber(field_str(&app.composer_field))}

composer_inline_renumber :: proc(s: string) {
	if len(g_cinline.entries) == 0 do return
	n := 0
	taken := inline_quote_mask(s) // by quotes written out in the text (composer_go.odin joins notes with theirs)
	for i := 0; i < len(s); i += 1 {
		key, ok := inline_tok_at(s, i)
		if !ok do continue
		if ei := ci_entry(key); ei >= 0 {
			g_cinline.entries[ei].num = u8(inline_att_num(n, taken))
			n += 1
		}
		i += 3
	}
}

// For a pane at rest (composer_rest.odin): the entries are made anew and their paths stay the draft's.
composer_inline_borrow_begin :: proc() {
	if g_cinline.entries == nil do g_cinline.entries = make([dynamic]Inline_Entry, 0, 8, ci_alloc())
	clear(&g_cinline.entries)
	g_cinline.hover_key, g_cinline.hit_n, g_cinline.prev_n = -1, 0, 0
}

composer_inline_borrow :: proc(path: string, quote: bool) -> (key: int) {
	key = INLINE_TOK_COMPOSER + len(g_cinline.entries)
	append(&g_cinline.entries, Inline_Entry{key = u8(key), path = path, quote = quote})
	return
}

// Every draft attachment forgotten (the box was sent or emptied).
composer_inline_reset :: proc() {
	for &e in g_cinline.entries {
		delete(e.path, ci_alloc())
		composer_quote_free(&e.q)
	}
	clear(&g_cinline.entries)
	composer_quote_words_clear()
	g_cinline.hover_key = -1
	g_cinline.hit_n = 0
	g_cinline.prev_n = 0
	clear(&g_cinline.last)
	g_cinline.last_hash = 0
	g_cinline.last_len = 0
	g_cinline.last_has_tok = false
}

// The text as it is now is the reference for the next sync: an undo or redo, or a prompt loaded
// back, put it there whole and it is kept exactly as it is.
composer_inline_baseline :: proc(f: ^Text_Field) {
	s := field_str(f)
	has_tok := false
	if ca := composer_text_analysis_for_field(f, s); ca != nil {
		has_tok = ca.has_inline_tok
	} else {
		has_tok = inline_has_tok(s)
	}
	if !has_tok && len(g_cinline.entries) == 0 {
		clear(&g_cinline.last)
		g_cinline.last_hash = 0
		g_cinline.last_len = 0
		g_cinline.last_has_tok = false
		return
	}
	if g_cinline.last == nil do g_cinline.last = make([dynamic]u8, 0, 256, ci_alloc())
	clear(&g_cinline.last)
	append(&g_cinline.last, ..field_bytes(f)[:f.len])
	g_cinline.last_hash = 0 // baseline updated (e.g. undo/redo); next sync must still reconcile entries
	g_cinline.last_len = len(s)
	g_cinline.last_has_tok = has_tok
}

@(private = "file")
ci_tok_count :: proc(s: string) -> int {
	n := 0
	for i := 0; i < len(s); i += 1 {
		if _, ok := inline_tok_at(s, i); ok {
			n += 1
			i += 3
		}
	}
	return n
}

@(private = "file")
ci_closes :: proc(b: u8) -> bool {
	switch b {
	case ',', '.', '!', '?', ':', ';', ')':
		return true
	}
	return false
}

// An attachment just left the text at byte `at`, where the text on either side now meets. The spaces
// that were around it should not stay doubled: of a space on each side one goes, and a space left
// before closing punctuation or at the start or end of a line goes too. Only the bytes right at
// `at` are looked at, so spaces typed elsewhere and newlines stay.
inline_tidy_gap :: proc(f: ^Text_Field, at: int) {
	s := field_str(f)
	if at < 0 || at > len(s) do return
	l := at > 0 ? s[at - 1] : '\n' // the start of the text is the start of a line
	r := at < len(s) ? s[at] : '\n'
	if l == ' ' && r == ' ' {
		field_cut_bytes(f, at, 1)
		s = field_str(f)
		r = at < len(s) ? s[at] : '\n'
	}
	if l == ' ' {
		ll := at >= 2 ? s[at - 2] : '\n'
		if r == '\n' || ci_closes(r) || ll == '\n' do field_cut_bytes(f, at - 1, 1)
	} else if r == ' ' {
		rr := at + 1 < len(s) ? s[at + 1] : '\n'
		if l == '\n' || rr == '\n' || ci_closes(rr) do field_cut_bytes(f, at, 1)
	}
}

// A quote just left the text at byte `at`. The words on either side had lines of their own and keep them:
// a newline stands where it was, with the spaces around it gone. Beside another quote, or where a line
// starts or ends, there is nothing to keep apart.
@(private = "file")
ci_close_quote_gap :: proc(f: ^Text_Field, at: int) {
	composer_text_frame_invalidate()
	s := field_str(f)
	lo, hi := at, at
	for lo > 0 && s[lo - 1] == ' ' do lo -= 1
	for hi < len(s) && s[hi] == ' ' do hi += 1
	if lo == 0 || hi == len(s) || s[lo - 1] == '\n' || s[hi] == '\n' || quote_tok_at(s, lo - 4) || quote_tok_at(s, hi) {
		inline_tidy_gap(f, at)
		return
	}
	before := f.shown_caret == at // the caret was in front of it (Delete): it stays there
	field_cut_bytes(f, lo, hi - lo)
	b := field_bytes(f)
	copy(b[lo + 1:f.len + 1], b[lo:f.len]) // there is room: the quote took more
	b[lo] = '\n'
	f.len += 1
	if f.cursor > lo || (f.cursor == lo && !before) do f.cursor += 1
	if f.sel_anchor > lo do f.sel_anchor += 1
}

// Puts `path` (already in the attachment list) in the text at the caret. False when there is no
// room; it is then attached without a place.
composer_inline_insert :: proc(app: ^App_State, path: string) -> bool {
	k := ci_new_key(path)
	if k < 0 do return false
	b := inline_tok_bytes(k)
	if !field_append_text(&app.composer_field, string(b[:]), true) {
		ci_drop_entry(len(g_cinline.entries) - 1)
		return false
	}
	ci_renumber(app)
	return true
}

// A key for a quote that is about to go in the text; -1 when there is none left.
composer_inline_quote_key :: proc() -> int {
	k := ci_new_key("")
	if i := ci_entry(k); i >= 0 do g_cinline.entries[i].quote = true
	return k
}

// The quote leaves the box and its words are kept for an undo. Its character leaves the text at the next sync.
composer_inline_quote_park :: proc(q: Composer_Quote) {
	q := q
	i := ci_entry(q.key)
	if i < 0 {
		composer_quote_free(&q)
		return
	}
	composer_quote_free(&g_cinline.entries[i].q)
	g_cinline.entries[i].q = q
}

// The quotes are forgotten (sent, or put away somewhere else); attachments stay. `parked`: also the
// ones that already left the text.
composer_inline_forget_quotes :: proc(parked := true) {
	#reverse for e, i in g_cinline.entries do if e.quote && (parked || !e.parked) do ci_drop_entry(i)
}

// How many numbered things are in the text.
composer_inline_placed :: proc() -> (n: int) {
	for e in g_cinline.entries do if !e.parked do n += 1
	return
}

// Whether what an entry stands for is in the box.
@(private = "file")
ci_listed :: proc(app: ^App_State, e: ^Inline_Entry) -> bool {
	return e.quote ? composer_quote_for(int(e.key)) != nil : ci_att_index(app, e.path) >= 0
}

// Removes n bytes at p, keeping the caret and selection on the same text.
@(private = "file")
field_cut_bytes :: proc(f: ^Text_Field, p, n: int) {
	if p < 0 || p + n > f.len do return
	b := field_bytes(f)
	copy(b[p:f.len - n], b[p + n:f.len])
	f.len -= n
	shift :: proc(v, p, n: int) -> int {
		if v >= p + n do return v - n
		if v > p do return p
		return v
	}
	f.cursor = shift(f.cursor, p, n)
	if f.sel_anchor >= 0 do f.sel_anchor = shift(f.sel_anchor, p, n)
}

// Keeps the text and the attachment list in step, after any edit: a token whose character left
// the text parks its attachment (off the list); one that came back (undo, paste) brings it back; a
// character with no attachment (an edit that removed it from the list, a duplicate) leaves the text.
// Those with a place come first in the list, in text order, so the numbers in the text count the same way.
composer_inline_sync :: proc(app: ^App_State) {
	f := &app.composer_field
	s := field_str(f)
	ca := composer_text_analysis_for_field(f, s)
	has_tok := ca != nil ? ca.has_inline_tok : inline_has_tok(s)

	// Common fast path: no tokens in the draft now and none in the last sync -> skip O(N)
	// copy into g_cinline.last completely.
	if len(g_cinline.entries) == 0 && !g_cinline.last_has_tok && !has_tok {
		if len(g_cinline.last) > 0 do clear(&g_cinline.last)
		return
	}

	// If text is byte-for-byte unchanged since the last sync, skip redundant scanning & copying
	// unless an entry's attachment was removed externally.
	cur_h := u64(0)
	if ca != nil {
		if ca.hash == 0 do ca.hash = text_hash(s) | 1
		cur_h = ca.hash
	} else {
		cur_h = text_hash(s) | 1
	}
	if g_cinline.last_hash != 0 && g_cinline.last_hash == cur_h && g_cinline.last_len == len(s) && g_cinline.last_has_tok == has_tok {
		all_ok := true
		for &e in g_cinline.entries {
			if !e.parked && !ci_listed(app, &e) {
				all_ok = false
				break
			}
		}
		if all_ok do return
	}

	defer {
		ci_renumber(app)
		composer_inline_baseline(f)
		if g_cinline.last_has_tok || len(g_cinline.entries) > 0 {
			s_end := field_str(f)
			g_cinline.last_hash = text_hash(s_end) | 1
			g_cinline.last_len = len(s_end)
		}
	}
	// An edit since the last sync that only took text out, and took a token with it (Backspace,
	// Delete, a word or selection deleted, cut): the two sides meet at the first byte that differs.
	if prev := string(g_cinline.last[:]); g_cinline.last_has_tok && len(s) < len(prev) && ci_tok_count(s) < ci_tok_count(prev) {
		p := 0
		for p < len(s) && s[p] == prev[p] do p += 1
		q := 0
		for q < len(s) - p && s[len(s) - 1 - q] == prev[len(prev) - 1 - q] do q += 1
		if p + q == len(s) {
			at := p // where the first byte that differs is in a character, the character's start
			for at > 0 && (prev[at] & 0xC0) == 0x80 do at -= 1
			key, is_tok := inline_tok_at(prev, at)
			ei := is_tok && len(prev) - len(s) == 4 ? ci_entry(key) : -1
			if ei >= 0 && g_cinline.entries[ei].quote {
				ci_close_quote_gap(f, at)
			} else {
				old_len := f.len
				inline_tidy_gap(f, p)
				if f.len != old_len do composer_text_frame_invalidate()
			}
			s = field_str(f)
			has_tok = inline_has_tok(s)
		}
	}
	if len(g_cinline.entries) == 0 && !has_tok do return
	seen := make([dynamic]int, 0, 8, context.temp_allocator)
	strip := make([dynamic]int, 0, 2, context.temp_allocator)
	i := 0
	for i < len(s) {
		j := strings.index_byte(s[i:], 0xF4)
		if j < 0 do break
		at := i + j
		key, ok := inline_tok_at(s, at)
		if !ok {
			i = at + 1
			continue
		}
		keep := false
		dup := false
		for k in seen do if k == key { dup = true; break }
		if ei := ci_entry(key); ei >= 0 && !dup {
			e := &g_cinline.entries[ei]
			ai := e.quote ? -1 : ci_att_index(app, e.path)
			if e.quote {
				if e.parked && composer_quote_return(e.q) {
					e.q = {}
					e.parked = false
				}
			} else if e.parked {
				if ai < 0 && len(app.composer_attachments) < COMPOSER_MAX_ATTACHMENTS {
					append(&app.composer_attachments, strings.clone(e.path))
					ai = len(app.composer_attachments) - 1
				}
				if ai >= 0 do e.parked = false
			}
			keep = !e.parked && (e.quote ? ci_listed(app, e) : ai >= 0)
		}
		if keep {
			append(&seen, key)
		} else {
			append(&strip, at)
		}
		i = at + 4
	}
	for &e in g_cinline.entries {
		if e.parked do continue
		on := false
		for k in seen do if k == int(e.key) { on = true; break }
		if on do continue
		e.parked = true
		if e.quote {
			composer_quote_take_off(int(e.key))
		} else if ai := ci_att_index(app, e.path); ai >= 0 {
			delete(app.composer_attachments[ai])
			ordered_remove(&app.composer_attachments, ai)
		}
	}
	#reverse for at in strip {
		key, _ := inline_tok_at(field_str(f), at)
		ei := ci_entry(key)
		field_cut_bytes(f, at, 4)
		if ei >= 0 && g_cinline.entries[ei].quote do ci_close_quote_gap(f, at)
		else do inline_tidy_gap(f, at)
	}

	composer_quotes_order(seen[:]) // in text order too
	// Placed ones first, in the order they appear.
	n := len(app.composer_attachments)
	if n < 2 || len(seen) == 0 do return
	order := make([dynamic]string, 0, n, context.temp_allocator)
	for k in seen {
		if ei := ci_entry(k); ei >= 0 && !g_cinline.entries[ei].quote {
			if ai := ci_att_index(app, g_cinline.entries[ei].path); ai >= 0 do append(&order, app.composer_attachments[ai])
		}
	}
	for a in app.composer_attachments {
		placed := false
		for o in order do if o == a { placed = true; break }
		if !placed do append(&order, a)
	}
	copy(app.composer_attachments[:], order[:])
}

// The key of a placed attachment, or -1.
composer_inline_key_for :: proc(path: string) -> int {
	for e in g_cinline.entries do if !e.parked && !e.quote && e.path == path do return int(e.key)
	return -1
}

// Pointer over a token drawn last frame: its key, or -1.
composer_inline_token_at :: proc(x, y: f32) -> int {
	for h in g_cinline.prev[:g_cinline.prev_n] do if rect_contains(h.r, x, y) do return h.key
	return -1
}

// Start of the message box's frame: last frame's tokens become the pointer's targets.
composer_inline_frame :: proc(mx, my: f32, blocked: bool) {
	g_cinline.prev = g_cinline.hits
	g_cinline.prev_n = g_cinline.hit_n
	g_cinline.hit_n = 0
	g_cinline.hover_key = blocked ? -1 : composer_inline_token_at(mx, my)
}

Quote_Form :: enum u8 {
	Block, // the quoted words, for the agent
	Mark, // "[Quote N]", for a draft that keeps its quotes beside the text
}

// The prompt as sent: a token becomes "[Image N]" or "[File N]", and a quote its words. One quote that
// leads a message with nothing else numbered has no number, as replies always were: there is nothing to
// tell it from, and older apps read it the same way.
composer_inline_export :: proc(app: ^App_State, text: string, form := Quote_Form.Block, allocator := context.temp_allocator) -> string {
	if !inline_has_tok(text) do return text
	alone := len(app.composer_attachments) == 0 && ci_tok_count(text) == 1
	if alone {
		key, ok := inline_tok_at(strings.trim_left_space(text), 0)
		alone = ok && composer_quote_for(key) != nil
	}
	w := Quote_Writer{sb = strings.builder_make_len_cap(0, len(text) + 16, allocator)}
	p := 0
	for i := 0; i < len(text); i += 1 {
		key, ok := inline_tok_at(text, i)
		if !ok do continue
		if i > p do qw_text(&w, text[p:i])
		p = i + 4
		i += 3
		path := inline_tok_path(key)
		if q := composer_quote_for(key); q != nil {
			if form == .Mark do qw_text(&w, inline_ref_text(.Quote, composer_inline_num(key)))
			else do qw_quote(&w, composer_quote_words(q), alone ? 0 : composer_inline_num(key))
		} else if ci_att_index(app, path) >= 0 {
			qw_text(&w, inline_ref_text(inline_kind_of(path), composer_inline_num(key)))
		}
	}
	if p < len(text) do qw_text(&w, text[p:])
	return strings.to_string(w.sb)
}

// A quote put into `text` in place of bytes [at, end).
inline_quote_put :: proc(text: string, at, end: int, words: string, n: int, allocator := context.temp_allocator) -> string {
	w := Quote_Writer{sb = strings.builder_make_len_cap(0, len(text) + len(words) + 16, allocator)}
	qw_text(&w, text[:at])
	qw_quote(&w, words, n)
	qw_text(&w, text[end:])
	return strings.to_string(w.sb)
}

// What was typed in the box, without what was quoted.
composer_inline_typed :: proc(text: string) -> string {
	if g_cq.n == 0 || !inline_has_tok(text) do return text
	sb := strings.builder_make_len_cap(0, len(text) + 16, context.temp_allocator)
	for i := 0; i < len(text); i += 1 {
		if key, ok := inline_tok_at(text, i); ok && composer_quote_for(key) != nil {
			strings.write_string(&sb, " ")
			i += 3
			continue
		}
		strings.write_byte(&sb, text[i])
	}
	return strings.to_string(sb)
}

// A draft's text with a number wherever one is, as the box showed it.
inline_draft_to_runes :: proc(text: string, atts: []string, quotes: []Stash_Quote) -> string {
	mask: u32
	for q in quotes do if q.n > 0 && q.n <= INLINE_QUOTE_MAX do mask |= 1 << u32(q.n)
	text := inline_refs_to_runes(text, atts, quotes = mask)
	for q in quotes do if q.n > 0 {
		b := inline_tok_bytes(inline_sent_key(.Quote, q.n))
		text, _ = strings.replace(text, inline_ref_text(.Quote, q.n), string(b[:]), 1, context.temp_allocator)
	}
	return text
}

// A draft's text on one line of a list, without the marks of the quotes kept beside it.
inline_drop_quote_marks :: proc(text: string, quotes: []Stash_Quote) -> string {
	text := text
	for q in quotes do if q.n > 0 do text, _ = strings.replace(text, inline_ref_text(.Quote, q.n), "", 1, context.temp_allocator)
	return text
}

// The system clipboard gets readable text. Keep paths by byte offset independently of
// the draft and the source thread, both of which may be gone by the time we paste.
Copied_Image :: struct {
	at:   int, // token in the copied text, or -1 for a thumbnail without an anchor
	path: string,
}

Copied_Images :: [dynamic; COMPOSER_MAX_ATTACHMENTS]Copied_Image

g_image_clip: struct {
	revision: i64,
	draft:    bool,
	plain:    string,
	rich:     string,
	images:   Copied_Images,
}

inline_clip_clear :: proc() {
	delete(g_image_clip.plain, ci_alloc())
	delete(g_image_clip.rich, ci_alloc())
	for img in g_image_clip.images do delete(img.path, ci_alloc())
	g_image_clip = {}
}

inline_clip_write :: proc(plain, rich: string, images: []Copied_Image, draft := false) {
	if len(plain) == 0 do return
	inline_clip_clear()
	keep := len(images) > 0 || (draft && inline_has_tok(rich))
	before := keep ? diri_os_clipboard_change() : 0
	if draft {
		diri_os_clipboard_set(raw_data(plain), i32(len(plain)))
	} else {
		clip_set_markdown(plain, typed = true)
	}
	if !keep do return
	rev := diri_os_clipboard_change()
	if rev == 0 || rev == before do return
	g_image_clip.revision = rev
	g_image_clip.draft = draft
	g_image_clip.plain = strings.clone(plain, ci_alloc())
	g_image_clip.rich = strings.clone(rich, ci_alloc())
	for img in images do append(&g_image_clip.images, Copied_Image{img.at, strings.clone(img.path, ci_alloc())})
}

inline_clip_matches :: proc(clip: string) -> bool {
	if g_image_clip.revision == 0 do return false
	// Identical text copied later, even in another app, must never attach old images.
	if diri_os_clipboard_change() != g_image_clip.revision {
		inline_clip_clear()
		return false
	}
	return clip == g_image_clip.plain
}

inline_copy_message :: proc(m: ^Store_Message) {
	plain := prompt_strip_side(m.text)
	rich := plain
	if m.att_refs >= ATT_REFS_V1 do rich = inline_refs_to_runes(plain, m.attachments[:], m.att_refs)
	quotes := user_msg_quote_mask(m)
	images: Copied_Images
	for path, i in m.attachments {
		if len(images) == cap(images) do break
		if !att_is_image_path(path) do continue
		at := -1
		if n := inline_att_num(i, quotes); m.att_refs >= ATT_REFS_V1 && n < INLINE_TOK_COMPOSER {
			tok := inline_tok_bytes(n)
			at = strings.index(rich, string(tok[:]))
		}
		append(&images, Copied_Image{at, path})
	}
	if len(plain) == 0 && len(images) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		for _, i in images {
			if i > 0 do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, inline_ref_text(.Image, i + 1))
		}
		plain = strings.to_string(sb)
	}
	inline_clip_write(plain, rich, images[:])
}

// Draft copies still give other apps file paths. A different draft can restore the
// images even after the original draft's token keys have been recycled.
composer_inline_copy :: proc(sel: string) -> string {
	images: Copied_Images
	if inline_has_tok(sel) {
		for _, at in sel {
			if len(images) == cap(images) do break
			if key, ok := inline_tok_at(sel, at); ok && inline_key_is_draft(key) {
				if path := inline_tok_path(key); att_is_image_path(path) do append(&images, Copied_Image{at, path})
			}
		}
	}
	plain := inline_runes_to_text(sel)
	inline_clip_write(plain, sel, images[:], draft = true)
	return plain
}

composer_inline_paste :: proc(clip: string, allocator := context.temp_allocator) -> string {
	src := clip
	images: []Copied_Image
	rich := inline_clip_matches(clip)
	if rich {
		src = g_image_clip.rich
		images = g_image_clip.images[:]
		for img in images {
			if img.at < 0 do _ = composer_add_attachment(&g_app, img.path, false)
		}
	}
	if !inline_has_tok(src) do return src
	sb := strings.builder_make_len_cap(0, len(src), allocator)
	p := 0
	for _, at in src {
		key, ok := inline_tok_at(src, at)
		if !ok do continue
		strings.write_string(&sb, src[p:at])
		p = at + 4
		// Private runes in arbitrary clipboard text are never draft tokens.
		if !rich || (inline_key_is_draft(key) && !g_image_clip.draft) do continue
		path := ""
		for img in images do if img.at == at { path = img.path; break }
		if len(path) == 0 {
			// A cut quote or file still belongs to this draft.
			if ei := ci_entry(key); ei >= 0 && g_cinline.entries[ei].parked {
				strings.write_string(&sb, src[at:p])
			} else {
				strings.write_string(&sb, inline_runes_to_text(src[at:p]))
			}
			continue
		}
		if composer_add_attachment(&g_app, path, false) {
			// A cut within the same draft can reuse its parked key (including for undo).
			k := -1
			for e in g_cinline.entries do if e.parked && e.path == path { k = int(e.key); break }
			if k < 0 do k = ci_new_key(path)
			if k >= 0 {
				b := inline_tok_bytes(k)
				strings.write_bytes(&sb, b[:])
				continue
			}
		}
		// Repeated reference, missing file or full attachment strip.
		strings.write_string(&sb, inline_key_is_draft(key) ? path : inline_ref_text(.Image, key))
	}
	strings.write_string(&sb, src[p:])
	return strings.to_string(sb)
}

// A prompt back in the box (a queued message, a draft): a reference to one of `atts` becomes its
// token again; the rest are attached without a place. A reference to a file that can't be attached
// any more (deleted since) becomes its path: the numbers after it move, and it would name another.
// `quotes`: as for inline_ref_next.
composer_load_prompt :: proc(app: ^App_State, prompt: string, atts: []string, quotes: Maybe(u32) = nil) {
	f := &app.composer_field
	field_clear(f)
	composer_clear_attachments(app)
	for a in atts do _ = composer_add_attachment(app, a, false)
	prompt := composer_take_pasted(composer_take_secrets(prompt)) // composer_paste.odin, composer_secrets.odin
	resolved := make([]string, len(atts), context.temp_allocator)
	for a, i in atts {
		if ai := ci_att_index(app, a); ai >= 0 do resolved[i] = app.composer_attachments[ai]
		else do resolved[i] = a
	}
	text := prompt
	if ref, ok := inline_ref_next(prompt, 0, resolved, quotes = quotes); ok {
		sb := strings.builder_make_len_cap(0, len(prompt), context.temp_allocator)
		p := 0
		for ok {
			path := resolved[ref.idx]
			if ai := ci_att_index(app, path); ai < 0 {
				strings.write_string(&sb, prompt[p:ref.at])
				strings.write_string(&sb, path)
				p = ref.end
			} else {
				stored := app.composer_attachments[ai]
				if composer_inline_key_for(stored) < 0 {
					if k := ci_new_key(stored); k >= 0 {
						strings.write_string(&sb, prompt[p:ref.at])
						b := inline_tok_bytes(k)
						strings.write_bytes(&sb, b[:])
						p = ref.end
					}
				}
			}
			ref, ok = inline_ref_next(prompt, ref.end, resolved, quotes = quotes)
		}
		strings.write_string(&sb, prompt[p:])
		text = strings.to_string(sb)
	}
	_ = field_append_text(f, text, true)
	ci_renumber(app)
	composer_inline_baseline(f)
}

// The box's text replaced by one with tokens made just now.
composer_inline_set_text :: proc(app: ^App_State, text: string) {
	f := &app.composer_field
	text := strings.clone(text, context.temp_allocator) // it may point into the box
	field_clear(f)
	_ = field_append_text(f, text, true)
	ci_renumber(app)
	composer_inline_baseline(f)
}
