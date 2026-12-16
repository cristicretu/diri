package diri

// ── Long sent messages: shown short, with "Show more" ────────────────────────
//
// A long prompt used to push the reply, and everything before it, off the screen. A sent message
// now shows its first USER_FOLD_LINES lines, fading out, and a "Show more" row under them; opened,
// the row reads "Show less". One that is only a little longer is shown whole: the row would take
// about as much room as it saves. Copy, Edit, Retry and the rest still act on the full text.
//
// Whether a message is open is kept in Store_Message.user_open while the app runs. The measure pass
// (chat_user_block_h, split_user_bubble_size) and the draw pass both ask user_fold, so they agree.

USER_FOLD_LINES :: 8 // shown while closed
USER_FOLD_SLACK :: 3 // this many more lines are still shown whole
USER_FOLD_ROW_H :: f32(26.0)
USER_FOLD_PT :: f32(12.5)
USER_FOLD_FADE :: f32(32.0)

User_Fold :: struct {
	on:      bool, // long enough to have the row
	open:    bool,
	full_h:  f32, // the quotes and typed text, whole
	shown_h: f32, // and as much of it as shows
	short_h: f32, // as much as shows while closed
}

// `text` and `max_w` as given to user_bubble_measure.
user_fold :: proc(text: string, max_w, size_pt, line_h: f32, open: bool) -> (f: User_Fold) {
	_, h := user_bubble_measure(text, max_w, size_pt, line_h)
	_, ch := side_caption_measure(text, max_w, size_pt) // file names under the text are never hidden
	f.full_h = h - ch
	f.shown_h = f.full_h
	f.short_h = f32(USER_FOLD_LINES) * line_h
	f.on = f.full_h > f32(USER_FOLD_LINES + USER_FOLD_SLACK) * line_h + 0.5
	f.open = f.on && open
	if f.on && !f.open do f.shown_h = f.short_h
	return
}

// user_bubble_measure for what shows: the widest line and the height, the row included.
user_fold_measure :: proc(text: string, max_w, size_pt, line_h: f32, open: bool) -> (used_w, h: f32, f: User_Fold) {
	used_w, h = user_bubble_measure(text, max_w, size_pt, line_h)
	f = user_fold(text, max_w, size_pt, line_h, open)
	if !f.on do return
	h += f.shown_h - f.full_h + USER_FOLD_ROW_H
	for id in ([2]Str_Id{.User_Show_More, .Sbg_Show_Less}) {
		used_w = max(used_w, min(max_w, measure_text(tr(g_app.locale, id), USER_FOLD_PT))) // many short lines
	}
	return
}

// The fade at the end of a closed message. A quad carries one mask, so this one keeps the chat's own
// fade at the top, and its bottom edge wherever that comes first.
user_fold_fade :: proc(outer: Scroll_Fade, bottom: f32) -> Scroll_Fade {
	if outer.size <= 0 do return Scroll_Fade{bottom - 1e5, bottom, USER_FOLD_FADE, 255}
	if bottom >= outer.y1 && (u32(outer.ab) & 0xFF) > 0 do return outer
	top := u32(outer.ab) >> 8
	return Scroll_Fade{outer.y0, min(bottom, outer.y1), outer.size, f32(top * 256 + 255)}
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
	closed := f.on && !f.open
	bottom := y + f.shown_h
	old_fade := dl.fade
	bubble_clip := dl.clip
	run0 := wi != nil ? wi.run_count : 0
	wi_vp: Rect
	if closed {
		text_r := Rect{br.x, br.y, br.w, bottom - br.y}
		_ = clip_push(dl, text_r)
		dl.fade = user_fold_fade(old_fade, bottom)
		if wi != nil { // links and Copy buttons below the cut are not there either
			wi_vp = wi.clip_vp
			wi.clip_vp = rect_intersect(wi_vp, text_r)
		}
	}
	uq_h := user_bubble_draw_quotes(dl, raw, x, y, max_w, th, wi, sel) // composer_quotes.odin
	ictx := inline_ctx_set(inline_ctx_make(th, atts, zoom_key))
	_, _ = user_text_layout(dl, user_bubble_body(disp), x, y + uq_h, max_w, size_pt, line_h, th.text, th, wi, sel) // bubble_text.odin
	inline_ctx_restore(ictx)
	if closed {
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
	side_caption_draw(dl, raw, x, bottom, max_w, size_pt, th) // side_panes.odin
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
	r:     Rect,
	mi:    int,
	top:   f32, // the bubble's top on screen
	delta: f32, // how much taller the message is open
	open:  bool,
}

// The focused chat's rows, as last drawn.
@(private = "file")
g_fold: struct {
	hits: [32]Fold_Hit,
	n:    int,
}

user_fold_begin :: proc() {
	g_fold.n = 0
}

@(private = "file")
user_fold_note :: proc(mi: int, r: Rect, top: f32, f: User_Fold) {
	if g_fold.n >= len(g_fold.hits) do return
	g_fold.hits[g_fold.n] = Fold_Hit{r, mi, top, f.full_h - f.short_h, f.open}
	g_fold.n += 1
}

// The row of message `mi` in the focused chat, if it was drawn.
user_fold_row :: proc(mi: int) -> (Rect, bool) {
	for h in g_fold.hits[:g_fold.n] do if h.mi == mi do return h.r, true
	return {}, false
}

user_fold_hovered :: proc(mx, my: f32) -> bool {
	for h in g_fold.hits[:g_fold.n] do if rect_contains(h.r, mx, my) do return true
	return false
}

// Opens or closes the message whose row is at (x, y). Opening grows it downward from where it is.
// Closing one whose start is above the view keeps the row under the pointer instead, so the reply
// below it stays put; otherwise the view would be left somewhere further down the chat.
user_fold_click :: proc(app: ^App_State, live: ^Store_Thread, scroll: ^Scroll_Area, vp: Rect, x, y: f32) -> bool {
	if live == nil do return false
	for h in g_fold.hits[:g_fold.n] {
		if !rect_contains(h.r, x, y) || h.mi >= len(live.messages) do continue
		m := &live.messages[h.mi]
		if !m.from_user || m.user_open != h.open do return true // clicked again before the next frame
		m.user_open = !h.open
		content_h := scroll.content_h + (h.open ? -h.delta : h.delta)
		if h.open && h.top < vp.y do scroll.offset = max(0, scroll.offset - h.delta)
		app.words_sel = {} // the text under the selection moved
		chat_follow_hold(app)
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			a := &app.agents[app.active_agent]
			a.saved_follow = chat_follow_near_bottom(scroll.offset, content_h, vp.h) // a split's chat follows by this
			a.saved_scroll_offset = scroll.offset
		}
		return true
	}
	return false
}

// Find (chat_find.odin) is at a match in this message that isn't showing: opens it if it is closed.
user_fold_reveal :: proc(live: ^Store_Thread, mi: int) -> bool {
	for h in g_fold.hits[:g_fold.n] {
		if h.mi != mi || h.open || mi >= len(live.messages) || live.messages[mi].user_open do continue
		live.messages[mi].user_open = true
		return true
	}
	return false
}
