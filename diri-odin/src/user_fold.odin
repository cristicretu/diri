package diri

import "core:math"
import "core:math/bits"

// ── Long sent messages: shown short, with "Show more" ────────────────────────
//
// A long prompt used to push the reply, and everything before it, off the screen. A sent message
// now shows its first USER_FOLD_LINES lines, fading out, and a "Show more" row under them; opened,
// the row reads "Show less". One that is only a little longer is shown whole: the row would take
// about as much room as it saves. Copy, Edit, Retry and the rest still act on the full text.
//
// Opening and closing glide (Fold_Motion): the cut travels down or up the text, and the lines it
// passes come into focus out of the lens the sent prompt flies in with (home_send.odin): smeared
// along the way the cut moves, with red and blue a little apart (shader.metal, kind 26). All of it
// follows the cut's speed, so at rest the text is exactly the plain glyphs. Reduce Motion: no glide.
//
// Whether a message is open is kept in Store_Message.user_open while the app runs. The measure pass
// (chat_user_block_h, split_user_bubble_size) and the draw pass both ask user_fold, so they agree.

USER_FOLD_LINES :: 8 // shown while closed
USER_FOLD_SLACK :: 3 // this many more lines are still shown whole
USER_FOLD_ROW_H :: f32(26.0)
USER_FOLD_PT :: f32(12.5)
USER_FOLD_FADE :: f32(32.0)

USER_FOLD_DUR :: f32(0.36)
FOLD_LENS_BAND :: f32(72.0) // text this close above the moving cut is seen through the lens
FOLD_LENS_MAX :: f32(9.0) // the longest smear, points
FOLD_LENS_SHUTTER :: f32(0.011) // seconds of the cut's travel a smear covers

// A glide under way, kept in the message so the measure and draw passes read the same height.
Fold_Motion :: struct {
	h: f32, // how much of the text shows now; 0 = at rest
	v: f32, // points per second, down is positive
}

User_Fold :: struct {
	on:      bool, // long enough to have the row
	open:    bool,
	full_h:  f32, // the quotes and typed text, whole
	shown_h: f32, // and as much of it as shows
	short_h: f32, // as much as shows while closed
	v:       f32, // speed of the cut (Fold_Motion)
}

// `text` and `max_w` as given to user_bubble_measure.
user_fold :: proc(text: string, max_w, size_pt, line_h: f32, open: bool, motion := Fold_Motion{}) -> (f: User_Fold) {
	_, h := user_bubble_measure(text, max_w, size_pt, line_h)
	_, ch := side_caption_measure(text, max_w, size_pt) // file names under the text are never hidden
	f.full_h = h - ch
	f.shown_h = f.full_h
	f.short_h = f32(USER_FOLD_LINES) * line_h
	f.on = f.full_h > f32(USER_FOLD_LINES + USER_FOLD_SLACK) * line_h + 0.5
	f.open = f.on && open
	if f.on && !f.open do f.shown_h = f.short_h
	if f.on && motion.h > 0 {
		f.shown_h = clamp(motion.h, f.short_h, f.full_h)
		f.v = motion.v
	}
	return
}

// user_bubble_measure for what shows: the widest line and the height, the row included.
user_fold_measure :: proc(text: string, max_w, size_pt, line_h: f32, open: bool, motion := Fold_Motion{}) -> (used_w, h: f32, f: User_Fold) {
	used_w, h = user_bubble_measure(text, max_w, size_pt, line_h)
	f = user_fold(text, max_w, size_pt, line_h, open, motion)
	if !f.on do return
	h += f.shown_h - f.full_h + USER_FOLD_ROW_H
	for id in ([2]Str_Id{.User_Show_More, .Sbg_Show_Less}) {
		used_w = max(used_w, min(max_w, measure_text(tr(g_app.locale, id), USER_FOLD_PT))) // many short lines
	}
	return
}

// The fade at the end of a closed message. A quad carries one mask, so this one keeps the chat's own
// fade at the top, and its bottom edge wherever that comes first.
// `hidden`: how much text is below the cut; the fade goes as the last of it comes in.
user_fold_fade :: proc(outer: Scroll_Fade, bottom: f32, hidden: f32 = 1e5) -> Scroll_Fade {
	k := clamp(hidden / 20.0, 0, 1)
	bot := math.round(255 * k * k * (3 - 2 * k))
	if bot <= 0 do return outer
	if outer.size <= 0 do return Scroll_Fade{bottom - 1e5, bottom, USER_FOLD_FADE, bot}
	if bottom >= outer.y1 && (u32(outer.ab) & 0xFF) > 0 do return outer
	top := u32(outer.ab) >> 8
	return Scroll_Fade{outer.y0, min(bottom, outer.y1), outer.size, f32(top * 256) + bot}
}

// Drops what was recorded below `bottom`, from run `lo` on: hidden text can't be selected or found.
@(private = "file")
fold_trim_runs :: proc(wi: ^Words_Interact, lo: int, bottom: f32) {
	if wi == nil do return
	n := lo
	for i in lo ..< wi.run_count {
		r := wi.runs[i]
		if r.r.y + r.r.h * 0.5 > bottom do continue
		wi.runs[n] = r
		n += 1
	}
	wi.run_count = n
}

// Everything inside a sent bubble: quotes, typed text with its images in place, the row, file names.
// `raw` is the stored text and `disp` the same with images in place (inline_images.odin). `mi` < 0
// draws the row without making it clickable (canvas previews).
user_bubble_draw_content :: proc(
	dl: ^Draw_List, br: Rect, raw, disp: string, atts: []string, zoom_key: u64,
	x, y, max_w, size_pt, line_h: f32, f: User_Fold, th: ^Theme,
	wi: ^Words_Interact = nil, sel: ^Words_Selection = nil,
	mi := -1, mx: f32 = -1e6, my: f32 = -1e6,
) {
	outer_clip := clip_push(dl, br) // nothing draws outside the bubble
	defer dl.clip = outer_clip
	closed := f.on && f.shown_h < f.full_h - 0.01
	bottom := y + f.shown_h
	old_fade := dl.fade
	bubble_clip := dl.clip
	run0 := wi != nil ? wi.run_count : 0
	wi_vp: Rect
	if closed {
		text_r := Rect{br.x, br.y, br.w, bottom - br.y}
		_ = clip_push(dl, text_r)
		dl.fade = user_fold_fade(old_fade, bottom, f.full_h - f.shown_h)
		if wi != nil { // links and Copy buttons below the cut are not there either
			wi_vp = wi.clip_vp
			wi.clip_vp = rect_intersect(wi_vp, text_r)
		}
	}
	q0 := dl.count
	quotes := user_bubble_quotes(disp)
	ictx := inline_ctx_set(inline_ctx_make(th, atts, zoom_key, quotes))
	toggles := make([dynamic]Uq_Toggle, 0, 4, context.temp_allocator)
	quoted, words, py := quotes != 0 ? disp : raw, disp, y
	for {
		py += user_bubble_draw_quotes(dl, quoted, x, py, max_w, th, wi, sel) // composer_quotes.odin
		head, rest := user_bubble_body(words), ""
		if len(words) > 0 && words[0] == '>' do head, rest = uq_part(head)
		hh := user_bubble_draw_body(dl, head, x, py, max_w, size_pt, line_h, th, zoom_key, len(atts) + int(bits.count_ones(quotes)), wi, sel, mx, my, mi >= 0 ? &toggles : nil)
		if len(rest) == 0 do break
		py += hh + UQ_PART_GAP
		quoted, words = rest, rest
	}
	inline_ctx_restore(ictx)
	if mi >= 0 do for tg in toggles do if tg.r.y + tg.r.h <= bottom + 0.5 do user_quote_note(mi, tg)
	if closed {
		if mi >= 0 do fold_lens(dl.quads[q0:dl.count], bottom, f.v)
		dl.fade = old_fade
		dl.clip = bubble_clip
		if wi != nil do wi.clip_vp = wi_vp
		fold_trim_runs(wi, run0, bottom)
	}
	if f.on {
		r := user_fold_row_draw(dl, x, bottom, f.open, mx, my, th.text_muted, th.text)
		if mi >= 0 do user_fold_note(mi, r, br.y, f)
		bottom += USER_FOLD_ROW_H
	}
	side_caption_draw(dl, raw, x, f.full_h > 0 ? bottom : bottom - SIDE_CAPTION_GAP, max_w, size_pt, th) // side_panes.odin: no gap under no words
}

// Puts the text just above the moving cut behind the lens: those glyphs become kind 26, which reads
// the cut's y, the band and the smear (points, signed the way the cut moves) from the border colour.
@(private = "file")
fold_lens :: proc(quads: []Quad, cut, v: f32) {
	smear := clamp(v * FOLD_LENS_SHUTTER, -FOLD_LENS_MAX, FOLD_LENS_MAX)
	if abs(smear) < 0.05 do return
	for &q in quads {
		if q.kind != 1 || q.y > cut || q.y + q.h < cut - FOLD_LENS_BAND do continue
		q.kind = 26
		q.border_r, q.border_g, q.border_b = cut, FOLD_LENS_BAND, smear
		q.shadow_blur = abs(smear) // room around the glyph
	}
}

// "Show more" / "Show less" at (x, y). Returns where it can be clicked.
user_fold_row_draw :: proc(dl: ^Draw_List, x, y: f32, open: bool, mx, my: f32, ink, ink_hover: Color) -> Rect {
	label := tr(g_app.locale, open ? .Sbg_Show_Less : .User_Show_More)
	r := Rect{x - 6, y + 2, measure_text(label, USER_FOLD_PT) + 12, USER_FOLD_ROW_H - 2}
	draw_text_centered_y(dl, label, x, r, USER_FOLD_PT, rect_contains(r, mx, my) ? ink_hover : ink, .Regular)
	return r
}

// ── The row under the pointer ────────────────────────────────────────────────

@(private = "file")
Fold_Hit :: struct {
	r:   Rect,
	mi:  int,
	top: f32, // the bubble's top on screen
	f:   User_Fold,
}

// The focused chat's rows, as last drawn.
@(private = "file")
g_fold: struct {
	hits: [32]Fold_Hit,
	n:    int,
	quotes:   [32]Quote_Hit, // and its quotes' chevrons (composer_quotes.odin)
	quotes_n: int,
}

@(private = "file")
Quote_Hit :: struct {
	using tg: Uq_Toggle,
	mi:       int,
}

@(private = "file")
user_quote_note :: proc(mi: int, tg: Uq_Toggle) {
	if g_fold.quotes_n >= len(g_fold.quotes) do return
	g_fold.quotes[g_fold.quotes_n] = {tg, mi}
	g_fold.quotes_n += 1
}

// The chevron of quote `n` in message `mi`, if it was drawn.
user_quote_toggle_rect :: proc(mi, n: int) -> (Rect, bool) {
	for h in g_fold.quotes[:g_fold.quotes_n] do if h.mi == mi && h.n == n do return h.r, true
	return {}, false
}

user_fold_begin :: proc() {
	g_fold.n = 0
	g_fold.quotes_n = 0
}

@(private = "file")
user_fold_note :: proc(mi: int, r: Rect, top: f32, f: User_Fold) {
	if g_fold.n >= len(g_fold.hits) do return
	g_fold.hits[g_fold.n] = Fold_Hit{r, mi, top, f}
	g_fold.n += 1
}

// The row of message `mi` in the focused chat, if it was drawn.
user_fold_row :: proc(mi: int) -> (Rect, bool) {
	for h in g_fold.hits[:g_fold.n] do if h.mi == mi do return h.r, true
	return {}, false
}

user_fold_hovered :: proc(mx, my: f32) -> bool {
	for h in g_fold.hits[:g_fold.n] do if rect_contains(h.r, mx, my) do return true
	for h in g_fold.quotes[:g_fold.quotes_n] do if rect_contains(h.r, mx, my) do return true
	return false
}

// Opens or closes the message whose row is at (x, y). Opening grows it downward from where it is.
// Closing one whose start is above the view keeps the row under the pointer instead, so the reply
// below it stays put; otherwise the view would be left somewhere further down the chat.
user_fold_click :: proc(app: ^App_State, live: ^Store_Thread, scroll: ^Scroll_Area, vp: Rect, x, y: f32) -> bool {
	if live == nil do return false
	for h in g_fold.quotes[:g_fold.quotes_n] {
		if !rect_contains(h.r, x, y) || h.mi >= len(live.messages) do continue
		m := &live.messages[h.mi]
		m.quotes_open ~= 1 << u32(h.n)
		if m.quotes_open & (1 << u32(h.n)) != 0 do m.user_open = true // the whole quote, not up to the message's own cut
		m.fold = {}
		chat_anchor_hold(app, mi = h.mi, end = false)
		app.words_sel = {} // the text under the selection moved
		chat_follow_hold(app)
		return true
	}
	for h in g_fold.hits[:g_fold.n] {
		if !rect_contains(h.r, x, y) || h.mi >= len(live.messages) do continue
		m := &live.messages[h.mi]
		if !m.from_user || m.user_open != h.f.open do return true // clicked again before the next frame
		m.user_open = !h.f.open
		rest := m.user_open ? h.f.full_h : h.f.short_h
		content_h := scroll.content_h + rest - h.f.shown_h
		pin := h.f.open && h.top < vp.y
		if fold_motion_on() {
			fold_start(live, h.mi, h.f, vp.h, pin)
		} else {
			m.fold = {}
		}
		chat_anchor_hold(app, mi = h.mi, end = pin) // chat_anchor.odin
		app.words_sel = {} // the text under the selection moved
		chat_follow_hold(app)
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			a := &app.agents[app.active_agent]
			to := pin ? max(0, scroll.offset + rest - h.f.shown_h) : scroll.offset
			a.saved_follow = chat_follow_near_bottom(to, content_h, vp.h) // a split's chat follows by this
			a.saved_scroll_offset = scroll.offset
		}
		return true
	}
	return false
}

// ── The glide ────────────────────────────────────────────────────────────────

@(private = "file")
Fold_Glide :: struct {
	on:       bool,
	tid:      [64]u8,
	tid_n:    int,
	mi:       int,
	t:        f32,
	from, to: f32,
	pin:      bool, // closing from below: the view moves along, so the row stays put
}

@(private = "file")
g_glide: [4]Fold_Glide

g_fold_motion: bool // tests: glide like the app (they snap by default)

@(private = "file")
fold_motion_on :: proc() -> bool {
	when ODIN_TEST { return g_fold_motion } else { return !diri_os_reduce_motion() }
}

@(private = "file")
fold_message :: proc(g: ^Fold_Glide) -> ^Store_Message {
	ti := store_find_thread(&g_app.client.state, string(g.tid[:g.tid_n]))
	if ti < 0 do return nil
	msgs := &g_app.client.state.threads[ti].messages
	return g.mi < len(msgs) && msgs[g.mi].fold.h > 0 ? &msgs[g.mi] : nil // at rest again: opened by find, edited
}

// `view_h`: no glide is longer than the view. The rest of a very long message is out of sight
// anyway, and covering it would only make the part that shows race by.
@(private = "file")
fold_start :: proc(live: ^Store_Thread, mi: int, f: User_Fold, view_h: f32, pin: bool) {
	if len(live.id) > len(g_glide[0].tid) do return
	g := &g_glide[0]
	for &o in g_glide { // this message's own, a free one, or the one closest to done
		if o.on && o.mi == mi && string(o.tid[:o.tid_n]) == live.id { g = &o; break }
		if g.on && (!o.on || o.t > g.t) do g = &o
	}
	if g.on {
		if m := fold_message(g); m != nil do m.fold = {}
	}
	m := &live.messages[mi]
	reach := f.short_h + view_h
	g^ = Fold_Glide{on = true, mi = mi, from = min(f.shown_h, reach), to = min(m.user_open ? f.full_h : f.short_h, reach), pin = pin}
	g.tid_n = copy(g.tid[:], live.id)
	m.fold = {h = g.from}
}

// Once per frame, before the chat is laid out. True while a message is opening or closing.
user_fold_step :: proc(app: ^App_State, dt: f32) -> (anim: bool) {
	for &g in g_glide {
		if !g.on do continue
		m := fold_message(&g)
		if m == nil {
			g = {}
			continue
		}
		shown := string(g.tid[:g.tid_n]) == app_active_thread_id(app)
		was := m.fold.h
		g.t += dt
		h := g.from + (g.to - g.from) * wave_bezier(0.32, 0.72, 0.0, 1.0, g.t / USER_FOLD_DUR)
		m.fold = {h = h, v = dt > 0 ? (h - was) / dt : 0}
		if shown {
			chat_anchor_hold(app, mi = g.mi, end = g.pin)
			chat_follow_hold(app) // whether the end is in view is settled at the last height
		}
		anim = true
		if g.t >= USER_FOLD_DUR {
			m.fold = {}
			g = {}
		}
	}
	return
}

// Find (chat_find.odin) is at a match in this message that isn't showing: opens it if it is closed.
user_fold_reveal :: proc(live: ^Store_Thread, mi: int) -> bool {
	for h in g_fold.hits[:g_fold.n] {
		if h.mi != mi || h.f.open || mi >= len(live.messages) || live.messages[mi].user_open do continue
		live.messages[mi].user_open = true
		live.messages[mi].fold = {}
		chat_height_ui_rev_bump()
		return true
	}
	return false
}
