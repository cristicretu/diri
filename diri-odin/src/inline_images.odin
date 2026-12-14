package diri

import "base:runtime"
import "core:strings"

// ── Inline images: a picture sits where it was put in the text ───────────────
//
// An image pasted, dropped or picked while writing shows as a small thumbnail at the caret, in the
// flow of the text, and the sent message keeps it there. The agent reads "[Image N]" at that spot,
// with N the image's number in the attached files list (prompt_with_attachments).
//
// In memory the thumbnail is one character: a private-use rune (U+10FE00 + key) that measure_text
// gives a fixed advance and draw_text draws as the picture. Wrapping, caret x, hit-testing,
// selection, bubble sizing and drawing all go through measure_text / draw_text, so they share one
// layout and the thumbnail counts in every width and height. The caret steps over it, Backspace
// takes it, undo brings it back.
//
// Keys 0x80..0xFF are the message box's: one per image, stable while the draft lives, so cut,
// paste, undo and redo carry the image with its character (g_cinline). Keys 1..0x7F are a sent
// message's attachment numbers.
//
// Stored text never holds the rune. A sent message keeps "[Image N]" in Store_Message.text (what
// the agent read, readable on the phone, in session reads and in copies) and att_refs =
// ATT_REFS_V1, stamped on the user messages with attachments the daemon writes. Messages without
// it are older and their text is drawn exactly as typed.

INLINE_TOK_BASE :: u32(0x10FE00) // Supplementary Private Use Area-B
INLINE_TOK_COMPOSER :: 0x80
INLINE_TOK_R :: f32(4.0)
ATT_REFS_V1 :: 1 // Store_Message.att_refs: "[Image N]" in the text is attachment N, shown in place

inline_tok_bytes :: proc(key: int) -> [4]u8 {
	r := INLINE_TOK_BASE + u32(key & 0xFF)
	return {0xF0 | u8(r >> 18), 0x80 | u8((r >> 12) & 0x3F), 0x80 | u8((r >> 6) & 0x3F), 0x80 | u8(r & 0x3F)}
}

// Key of the token starting at byte i, if one does.
inline_tok_at :: proc(s: string, i: int) -> (key: int, ok: bool) {
	if i < 0 || i + 4 > len(s) || s[i] != 0xF4 || s[i + 1] != 0x8F do return 0, false
	b2, b3 := s[i + 2], s[i + 3]
	if b2 < 0xB8 || b2 > 0xBB || (b3 & 0xC0) != 0x80 do return 0, false
	return int(b2 - 0xB8) << 6 | int(b3 & 0x3F), true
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

// About the text's line height, square.
inline_tok_side :: proc(pt: f32) -> f32 {
	return f32(int(pt * 1.2 + 0.5))
}

// Advance: the square plus a hairline of room on each side, like a glyph's bearings.
inline_tok_adv :: proc(pt: f32) -> f32 {
	return inline_tok_side(pt) + 4.0
}

// The thumbnail of a token whose advance starts at x, on the line whose baseline is `baseline`:
// centred on the line box (draw_text_centered_y puts the baseline pt * 0.35 under its middle).
inline_tok_rect :: proc(x, baseline, pt: f32) -> Rect {
	s := inline_tok_side(pt)
	snap :: proc(v: f32) -> f32 { return f32(int(v * 2.0 + 0.5)) * 0.5 }
	return Rect{snap(x + 2.0), snap(baseline - pt * 0.35 - s * 0.5), s, s}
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

// ── What a token shows ───────────────────────────────────────────────────────

// Set around drawing a sent message: its attachments (for keys 1..0x7F), the zoom key of the
// message (attachment_zoom.odin) and the theme's colours. Restore the returned value after.
Inline_Ctx :: struct {
	atts:      []string,
	zoom_key:  u64,
	themed:    bool,
	fill:      Color,
	border:    Color,
	border_hi: Color, // ring of a token linked to the pointer
}

inline_ctx_make :: proc(th: ^Theme, atts: []string = nil, zoom_key: u64 = 0) -> Inline_Ctx {
	return Inline_Ctx{atts = atts, zoom_key = zoom_key, themed = true, fill = th.surfaces[2], border = th.border, border_hi = th.focus_ring}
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
	if key >= INLINE_TOK_COMPOSER {
		for e in g_cinline.entries do if int(e.key) == key && !e.parked do return e.path
		return ""
	}
	if key >= 1 && key <= len(g_ictx.atts) do return g_ictx.atts[key - 1]
	return ""
}

@(private = "file")
inline_draw_token :: proc(dl: ^Draw_List, key: int, x, baseline, pt: f32, color: Color) {
	r := inline_tok_rect(x, baseline, pt)
	composer := key >= INLINE_TOK_COMPOSER
	if composer && g_cinline.hit_n < len(g_cinline.hits) {
		g_cinline.hits[g_cinline.hit_n] = Inline_Hit{r = r, key = key}
		g_cinline.hit_n += 1
	}
	fill := Color{color[0], color[1], color[2], 0.08}
	border := Color{color[0], color[1], color[2], 0.14}
	if g_ictx.themed {
		fill = g_ictx.fill
		border = g_ictx.border
	}
	path := inline_tok_path(key)
	draw_rect(dl, r, fill, INLINE_TOK_R)
	lifted := false
	if !composer && len(path) > 0 do lifted = zoom_thumb(dl, r, path, g_ictx.zoom_key | u64(0x40 + key), true, INLINE_TOK_R) // a click opens it (attachment_zoom.odin)
	if !lifted && len(path) > 0 && len(path) < 1024 {
		cbuf: [1024]u8
		copy(cbuf[:], path)
		cbuf[len(path)] = 0
		iw, ih, u0, v0, u1, v1: f32
		if diri_os_image_slot(cstring(&cbuf[0]), &iw, &ih, &u0, &v0, &u1, &v1) == 1 {
			cu0, cv0, cu1, cv1 := cover_uv(iw, ih, u0, v0, u1, v1)
			draw_image_rect(dl, r, cu0, cv0, cu1, cv1, INLINE_TOK_R, alpha = color[3])
		}
	}
	draw_rect(dl, r, Color{0, 0, 0, 0}, INLINE_TOK_R, border, 1.0)
	if composer && g_ictx.themed && key == g_cinline.hover_key do draw_rect(dl, rect_inset(r, -2.0), Color{0, 0, 0, 0}, INLINE_TOK_R + 2.0, g_ictx.border_hi, 1.5)
}

// ── Sent messages ────────────────────────────────────────────────────────────

// The text a sent message is drawn from: "[Image N]" becomes attachment N's thumbnail when the
// message was written with references and attachment N is an image. Anything else is unchanged.
user_msg_display_text :: proc(m: ^Store_Message) -> string {
	if m == nil do return ""
	if m.att_refs < ATT_REFS_V1 || len(m.attachments) == 0 do return m.text
	return inline_refs_to_runes(m.text, m.attachments[:])
}

// "[Image N]" -> token N, for N an image among `atts`. Returns `text` itself when none.
inline_refs_to_runes :: proc(text: string, atts: []string, allocator := context.temp_allocator) -> string {
	if strings.index(text, "[Image ") < 0 do return text
	sb: strings.Builder
	started := false
	p := 0
	i := 0
	for i < len(text) {
		j := strings.index(text[i:], "[Image ")
		if j < 0 do break
		at := i + j
		n, end := inline_ref_at(text, at)
		if n >= 1 && n < INLINE_TOK_COMPOSER && n <= len(atts) && att_is_image_path(atts[n - 1]) {
			if !started {
				sb = strings.builder_make_len_cap(0, len(text), allocator)
				started = true
			}
			strings.write_string(&sb, text[p:at])
			b := inline_tok_bytes(n)
			strings.write_bytes(&sb, b[:])
			p = end
			i = end
		} else {
			i = at + 1
		}
	}
	if !started do return text
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

// "[Image N]" at byte i: N and the byte after "]", or 0.
@(private = "file")
inline_ref_at :: proc(s: string, i: int) -> (n, end: int) {
	k := i + len("[Image ")
	start := k
	for k < len(s) && k - start < 4 && s[k] >= '0' && s[k] <= '9' {
		n = n * 10 + int(s[k] - '0')
		k += 1
	}
	if k == start || k >= len(s) || s[k] != ']' || s[start] == '0' do return 0, 0
	return n, k + 1
}

inline_ref_text :: proc(n: int, allocator := context.temp_allocator) -> string {
	buf: [16]u8
	sb := strings.builder_from_bytes(buf[:])
	strings.write_string(&sb, "[Image ")
	strings.write_int(&sb, n)
	strings.write_byte(&sb, ']')
	return strings.clone(strings.to_string(sb), allocator)
}

// Text that leaves the app (copy from the chat): a sent message's token goes back to "[Image N]",
// a draft's to its file path.
inline_runes_to_text :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !inline_has_tok(s) do return s
	sb := strings.builder_make_len_cap(0, len(s) + 32, allocator)
	p := 0
	i := 0
	for i < len(s) {
		j := strings.index_byte(s[i:], 0xF4)
		if j < 0 do break
		at := i + j
		if key, ok := inline_tok_at(s, at); ok {
			strings.write_string(&sb, s[p:at])
			if key >= INLINE_TOK_COMPOSER {
				strings.write_string(&sb, inline_tok_path(key))
			} else {
				strings.write_string(&sb, inline_ref_text(key))
			}
			p = at + 4
			i = p
		} else {
			i = at + 1
		}
	}
	strings.write_string(&sb, s[p:])
	return strings.to_string(sb)
}

// ── The message box ──────────────────────────────────────────────────────────

Inline_Entry :: struct {
	key:    u8,
	path:   string,
	parked: bool, // its character left the text (deleted, cut, ×): kept so undo or paste brings it back
}

Inline_Hit :: struct {
	r:   Rect,
	key: int,
}

Composer_Inline :: struct {
	entries:    [dynamic]Inline_Entry,
	next:       int,
	hover_key:  int, // token or strip thumbnail under the pointer (both light up), or -1
	hits:       [16]Inline_Hit, // tokens drawn this frame
	hit_n:      int,
	prev:       [16]Inline_Hit, // and last frame, for the pointer
	prev_n:     int,
	clip_plain: string, // the last copy out of the box, as it went to the clipboard
	clip_rich:  string, // and with its tokens
	last:       [dynamic]u8, // the text as the last sync left it: a deletion since then is found against it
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
	ordered_remove(&g_cinline.entries, i)
}

// Every draft image forgotten (the box was sent or emptied).
composer_inline_reset :: proc() {
	for e in g_cinline.entries do delete(e.path, ci_alloc())
	clear(&g_cinline.entries)
	g_cinline.hover_key = -1
	g_cinline.hit_n = 0
	g_cinline.prev_n = 0
	clear(&g_cinline.last)
}

// The text as it is now is the reference for the next sync: an undo or redo, or a prompt loaded
// back, put it there whole and it is kept exactly as it is.
composer_inline_baseline :: proc(f: ^Text_Field) {
	if g_cinline.last == nil do g_cinline.last = make([dynamic]u8, 0, 256, ci_alloc())
	clear(&g_cinline.last)
	append(&g_cinline.last, ..field_bytes(f)[:f.len])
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

// An image just left the text at byte `at`, where the text on either side now meets. The spaces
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

// Puts `path` (already in the attachment list) in the text at the caret. False when there is no
// room; the image is then attached without a place.
composer_inline_insert :: proc(app: ^App_State, path: string) -> bool {
	k := ci_new_key(path)
	if k < 0 do return false
	b := inline_tok_bytes(k)
	if !field_append_text(&app.composer_field, string(b[:]), true) {
		ci_drop_entry(len(g_cinline.entries) - 1)
		return false
	}
	return true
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
	if f.select_all && f.len == 0 do f.select_all = false
}

// Keeps the text and the attachment list in step, after any edit: a token whose character left
// the text parks its image (off the list); one that came back (undo, paste) brings it back; a
// character with no image (an edit that removed it from the list, a duplicate) leaves the text.
// Images with a place come first in the list, in text order, so "[Image N]" counts the same way.
composer_inline_sync :: proc(app: ^App_State) {
	f := &app.composer_field
	defer composer_inline_baseline(f)
	s := field_str(f)
	// An edit since the last sync that only took text out, and took an image with it (Backspace,
	// Delete, a word or selection deleted, cut): the two sides meet at the first byte that differs.
	if prev := string(g_cinline.last[:]); len(s) < len(prev) && ci_tok_count(s) < ci_tok_count(prev) {
		p := 0
		for p < len(s) && s[p] == prev[p] do p += 1
		q := 0
		for q < len(s) - p && s[len(s) - 1 - q] == prev[len(prev) - 1 - q] do q += 1
		if p + q == len(s) {
			inline_tidy_gap(f, p)
			s = field_str(f)
		}
	}
	if len(g_cinline.entries) == 0 && !inline_has_tok(s) do return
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
			ai := ci_att_index(app, e.path)
			if e.parked {
				if ai < 0 && len(app.composer_attachments) < 8 {
					append(&app.composer_attachments, strings.clone(e.path))
					ai = len(app.composer_attachments) - 1
				}
				if ai >= 0 do e.parked = false
			}
			keep = !e.parked && ai >= 0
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
		if ai := ci_att_index(app, e.path); ai >= 0 {
			delete(app.composer_attachments[ai])
			ordered_remove(&app.composer_attachments, ai)
		}
	}
	#reverse for at in strip {
		field_cut_bytes(f, at, 4)
		inline_tidy_gap(f, at)
	}

	// Placed images first, in the order they appear.
	n := len(app.composer_attachments)
	if n < 2 || len(seen) == 0 do return
	order := make([dynamic]string, 0, n, context.temp_allocator)
	for k in seen {
		if ei := ci_entry(k); ei >= 0 {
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

// The key of a placed image, or -1.
composer_inline_key_for :: proc(path: string) -> int {
	for e in g_cinline.entries do if !e.parked && e.path == path do return int(e.key)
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

// The prompt as sent: each token becomes "[Image N]", N its place in the attachment list.
composer_inline_export :: proc(app: ^App_State, text: string, allocator := context.temp_allocator) -> string {
	if !inline_has_tok(text) do return text
	sb := strings.builder_make_len_cap(0, len(text) + 16, allocator)
	p := 0
	i := 0
	for i < len(text) {
		j := strings.index_byte(text[i:], 0xF4)
		if j < 0 do break
		at := i + j
		if key, ok := inline_tok_at(text, at); ok {
			strings.write_string(&sb, text[p:at])
			if ai := ci_att_index(app, inline_tok_path(key)); ai >= 0 do strings.write_string(&sb, inline_ref_text(ai + 1))
			p = at + 4
			i = p
		} else {
			i = at + 1
		}
	}
	strings.write_string(&sb, text[p:])
	return strings.to_string(sb)
}

// Copy / cut out of the box: the clipboard gets file paths where the images were; a paste of
// that same text back into the box brings the images with it.
composer_inline_copy :: proc(sel: string) -> string {
	if !inline_has_tok(sel) do return sel
	plain := inline_runes_to_text(sel)
	delete(g_cinline.clip_plain, ci_alloc())
	delete(g_cinline.clip_rich, ci_alloc())
	g_cinline.clip_plain = strings.clone(plain, ci_alloc())
	g_cinline.clip_rich = strings.clone(sel, ci_alloc())
	return plain
}

// What a paste of `clip` puts in the box. Plain text never becomes a token: any token-like rune
// in it is dropped. The box's own copy comes back with its images: one cut (parked) returns as
// itself, one still in the text comes back as its path.
composer_inline_paste :: proc(clip: string, allocator := context.temp_allocator) -> string {
	rich := len(g_cinline.clip_rich) > 0 && clip == g_cinline.clip_plain
	src := rich ? g_cinline.clip_rich : clip
	if !inline_has_tok(src) do return clip
	sb := strings.builder_make_len_cap(0, len(src), allocator)
	p := 0
	i := 0
	for i < len(src) {
		j := strings.index_byte(src[i:], 0xF4)
		if j < 0 do break
		at := i + j
		if key, ok := inline_tok_at(src, at); ok {
			strings.write_string(&sb, src[p:at])
			if rich {
				ei := ci_entry(key)
				if ei >= 0 && g_cinline.entries[ei].parked {
					b := src[at:at + 4]
					strings.write_string(&sb, b)
				} else if ei >= 0 {
					strings.write_string(&sb, g_cinline.entries[ei].path)
				}
			}
			p = at + 4
			i = p
		} else {
			i = at + 1
		}
	}
	strings.write_string(&sb, src[p:])
	return strings.to_string(sb)
}

// A prompt back in the box (a queued message): "[Image N]" for an image among `atts` becomes its
// token again; the rest are attached without a place.
composer_load_prompt :: proc(app: ^App_State, prompt: string, atts: []string) {
	f := &app.composer_field
	field_clear(f)
	composer_clear_attachments(app)
	for a in atts do _ = composer_add_attachment(app, a, false)
	text := prompt
	if strings.index(prompt, "[Image ") >= 0 {
		sb := strings.builder_make_len_cap(0, len(prompt), context.temp_allocator)
		p := 0
		i := 0
		for i < len(prompt) {
			j := strings.index(prompt[i:], "[Image ")
			if j < 0 do break
			at := i + j
			n, end := inline_ref_at(prompt, at)
			if n >= 1 && n <= len(atts) && att_is_image_path(atts[n - 1]) && composer_inline_key_for(atts[n - 1]) < 0 && ci_att_index(app, atts[n - 1]) >= 0 {
				if k := ci_new_key(atts[n - 1]); k >= 0 {
					strings.write_string(&sb, prompt[p:at])
					b := inline_tok_bytes(k)
					strings.write_bytes(&sb, b[:])
					p = end
				}
			}
			i = max(end, at + 1)
		}
		strings.write_string(&sb, prompt[p:])
		text = strings.to_string(sb)
	}
	_ = field_append_text(f, text, true)
	composer_inline_baseline(f)
}
