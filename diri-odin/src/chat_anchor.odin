package diri

// The chat stays on the line being read, whatever changes height: a resize, a split divider, the
// sidebar, a reply streaming further up, older messages joining above, or another chat in between
// (scroll_anchor.odin has the rule). The anchor is the first message in view that isn't all but gone.
// Messages keep their number while their thread loads (state_tail.odin), so the number names one.
//
// A reply is often taller than the window, and then its top says little about the line at the top of the
// view. Such a message is pinned at that line: by paragraph, and by how far through the paragraph.
//
// Heights are known before anything is drawn (chat_place), so the first frame at a new width is already
// right. What was measured for that is kept, and the messages out of view are not laid out again.

CHAT_ANCHOR_TAIL :: f32(160) // a message with less than this left at the top is not the one being read

Chat_Anchor :: struct {
	using at: Scroll_Anchor, // id: the message's number + 1
	w:        f32, // the layout it was picked in
	inset:    f32, // how far its reply was indented
	sm:       Size_Metrics,
	fonts:    u32, // text_fonts_gen
	h:        f32, // the message's height there
	text_y:   f32, // and where its text began
	// The paragraph at the top edge, looked up at the first width that differs.
	cut:      bool,
	para:     int, // where it starts in the text
	para_y:   f32, // from its top to the pinned line
	para_h:   f32,
	// The last answer, until the message or the width changes.
	key:      u64,
	found:    f32,
	room:     f32, // above the first message, for the find bar
	top:      f32, // where the message's top should be on screen
	once:     bool, // set by a click (chat_anchor_hold): for one layout, then what shows is picked again
}

// After a message is laid out, in order from the top, with its top at `y` from the top of the view. The
// first one in view becomes the anchor, unless the one there is still holds. Returns true when the
// anchor's message came out somewhere else than it was placed: draw again, with the heights known now.
chat_anchor_note :: proc(a: ^Chat_Anchor, noted: ^bool, mi: int, y: f32, e: Chat_Height_Entry, offset, w: f32, sm: Size_Metrics, reading: bool) -> bool {
	if reading && a.id != 0 && a.offset == offset {
		noted^ = true
		if int(a.id) - 1 != mi do return false
		if abs(y - a.top) > 0.25 do return true
		if a.once do a.id = 0
		return false
	}
	if noted^ || e.total_h <= 0 || y + e.total_h <= (y < 0 ? CHAT_ANCHOR_TAIL : 0) do return false
	noted^ = true
	a^ = {w = w, inset = e.inset, sm = sm, fonts = text_fonts_gen(), h = e.total_h, text_y = e.text_y, room = a.room, top = y}
	scroll_anchor_pick(&a.at, u64(mi) + 1, offset + y, offset)
	return false
}

// Something in message `mi` is about to open or close: the message's top stays where it is (or with `end`
// its last line, and the rest goes up behind the top edge). Without `mi`, the message at screen `y`.
chat_anchor_hold :: proc(app: ^App_State, y: f32 = 0, mi := -1, end := false) {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return
	a := &app.agents[app.active_agent]
	live := app_store_thread_for_agent(app, app.active_agent)
	if live == nil do return
	si := split_active_index(app)
	pi := si >= 0 ? clamp(app.splits[si].focused, 0, MAX_SPLIT_PANES - 1) : 0
	c := si >= 0 ? &g_split_h_cache[pi] : &app.chat_h_cache
	sa := chat_active_scroll(app)
	vp := app.words_wi.clip_vp
	if len(c.entries) != len(live.messages) do return
	grp_live := group_live_idx(live)
	top := (si >= 0 ? f32(16) : 18) + a.anchor.room - sa.offset
	for i in chat_from(live) ..< len(live.messages) {
		last := i == len(live.messages) - 1
		if reply_steered_away(&live.messages[i], si >= 0 ? live.running && last : i == grp_live, live.id, i) do continue
		e := c.entries[i]
		if mi >= 0 ? i == mi : y - vp.y + sa.over < top + e.total_h {
			sub := end ? e.total_h : 0
			a.anchor = {w = e.w > 0 ? e.w : c.laid_w, inset = e.inset, sm = c.laid_sm, fonts = c.laid_fonts, h = e.total_h, text_y = e.text_y, room = a.anchor.room, top = top, once = true}
			a.anchor.at = {id = u64(i) + 1, sub = sub, screen_y = top + sub, offset = sa.offset}
			return
		}
		top += e.total_h
	}
}

// Paragraphs of `text` from the top until `stop` says so: where the last one starts, its top and its height.
@(private = "file")
para_at :: proc(text: string, w: f32, sm: Size_Metrics, th: ^Theme, y_stop: f32, byte_stop: int) -> (pos: int, top, h: f32) {
	rtl: i8 = words_doc_is_rtl(text) ? 1 : 0
	for at := 0; at < len(text); {
		end := at + words_segment_end(text[at:], 1)
		if at > 0 do top += h
		pos = at
		h = words_layout_or_draw_whole(nil, text[at:end], false, 0, 0, w, sm, th, false, "", "", 0, 0, true, nil, nil, at == 0, nil, {}, rtl, at)
		if (byte_stop >= 0 && end > byte_stop) || (byte_stop < 0 && top + h > y_stop) do return
		at = end
	}
	return
}

// From the message's top to the pinned point, in the layout it has now.
@(private = "file")
anchor_sub :: proc(a: ^Chat_Anchor, m: ^Store_Message, e: Chat_Height_Entry, w, inset: f32, sm: Size_Metrics, th: ^Theme) -> f32 {
	if a.sub <= 0 do return 0
	in_text := !m.from_user && a.sub > a.text_y && len(m.text) > 0
	if w == a.w && inset == a.inset && sm == a.sm && a.fonts == text_fonts_gen() do return in_text ? e.text_y + a.sub - a.text_y : min(a.sub, e.total_h)
	if !in_text do return a.sub * e.total_h / max(a.h, 1)
	if a.fonts != text_fonts_gen() do return e.text_y + (a.sub - a.text_y) * (e.total_h - e.text_y) / max(a.h - a.text_y, 1) // the old lines can't be laid out again
	if a.key == e.key do return a.found // the key has the width in it
	if !a.cut {
		top: f32
		a.para, top, a.para_h = para_at(m.text, a.w - a.inset, a.sm, th, a.sub - a.text_y, -1)
		a.para_y = a.sub - a.text_y - top
		a.cut = true
	}
	_, top, h := para_at(m.text, w - inset, sm, th, 0, a.para)
	a.key = e.key
	a.found = e.text_y + top + (a.para_y > a.para_h ? h + a.para_y - a.para_h : a.para_y * h / max(a.para_h, 1)) // past it: the buttons under the text
	return a.found
}

// ── Heights ──────────────────────────────────────────────────────────────────

// How a chat is laid out, and where its heights are kept.
Chat_Lay :: struct {
	cache:       ^Chat_Height_Cache,
	w:           f32,
	sm:          Size_Metrics,
	split:       bool,
	reply_inset: f32, // chat_column.odin
	table_wide:  Words_Wide, // words_table_scroll.odin
}

// What the main chat knows about a message before laying it out (msg_header.odin, group_chat.odin).
Chat_Msg_Look :: struct {
	key:  u64,
	live: bool,
	head: Reply_Head,
	ends: bool,
	old:  bool, // out of view while the sidebar slides: this is its key at the width it was last laid out in
}

// Reads the whole message, so it is worked out once a frame: the chat is placed with it, then drawn.
chat_msg_look :: proc(app: ^App_State, live: ^Store_Thread, mi: int, cl: ^Chat_Lay, grp_live: int) -> Chat_Msg_Look {
	c := cl.cache
	if mi >= len(c.entries) || c.frame == 0 do return msg_look(app, live, mi, cl, grp_live)
	e := &c.entries[mi]
	if e.seen != c.frame do e.look, e.seen = msg_look(app, live, mi, cl, grp_live), c.frame
	return e.look
}

// While the sidebar slides the column changes every frame. Only what is in view, or about to be, is laid
// out again each time; the rest waits for the end, so a long chat slides as smoothly as a short one.
@(private = "file")
chat_slide_range :: proc(cl: ^Chat_Lay, live: ^Store_Thread, offset, vp_h: f32) {
	c := cl.cache
	sp := &g_app.sidebar_open_sp
	c.slide = !cl.split && sp.value != sp.target
	if !c.slide do return
	c.fast.valid = false // its heights are of several widths until the slide ends
	c.near, c.far = len(live.messages), -1
	y := f32(18)
	for i in chat_from(live) ..< len(live.messages) {
		h := c.entries[i].total_h
		if y + h > offset - vp_h && y < offset + vp_h * 2 do c.near, c.far = min(c.near, i), i
		y += h
	}
}

// Its look at the width on screen, even if it was out of view when the chat was placed.
chat_msg_look_now :: proc(app: ^App_State, live: ^Store_Thread, mi: int, cl: ^Chat_Lay, grp_live: int) -> Chat_Msg_Look {
	now := cl^
	none: Chat_Height_Cache
	now.cache = &none
	return msg_look(app, live, mi, &now, grp_live)
}

@(private = "file")
msg_look :: proc(app: ^App_State, live: ^Store_Thread, mi: int, cl: ^Chat_Lay, grp_live: int) -> (k: Chat_Msg_Look) {
	m := &live.messages[mi]
	last := mi == len(live.messages) - 1
	vis_rev := visual_state_rev()
	k.live = mi == grp_live // a split's chats are drawn like the single one (chat_stream.odin)
	w, inset := cl.w, cl.reply_inset
	if c := cl.cache; c.slide && mi < len(c.entries) && (mi < c.near || mi > c.far) && c.entries[mi].w > 0 {
		w, inset, k.old = c.entries[mi].w, c.entries[mi].inset, true
	}
	k.key = chat_msg_height_key_cached(cl.cache, mi, m, w, cl.sm.body_pt, k.live, len(m.steps) > 0 && msg_steps_is_open(m, k.live), inset, vis_rev, len(m.steps) > 0 ? tool_details_msg_version(live.id, mi) : 0)
	k.key = group_height_salt(k.key, app, m, k.live && !last)
	k.head = m.from_user ? Reply_Head.First : reply_head_kind(live.messages[:], mi, live.model_id)
	k.ends = m.from_user ? true : reply_run_ends(live.messages[:], mi, live.id, live.model_id, grp_live)
	if !m.from_user do k.key = reply_meta_key(reply_head_key(k.key, k.head), k.ends)
	if len(g_subagents.msgs) > 0 do k.key = subagents_height_key(k.key, live.id, mi)
	if !m.from_user do k.key = fam_height_key(k.key, live.id, mi) // family.odin
	if len(live.setup_cards) > 0 do k.key = setup_cards_height_key(k.key, live, mi) // setup_card.odin
	if last do k.key = turn_pages_height_key(k.key, live, mi) // turn_pages.odin
	if len(m.steps) > 0 do k.key = turn_open_height_key(k.key, live, mi)
	return
}

// The message's height, measured unless it is known. Kept, except for what changes as it is drawn.
chat_msg_height :: proc(app: ^App_State, live: ^Store_Thread, mi: int, cl: ^Chat_Lay, grp_live: int, th: ^Theme) -> Chat_Height_Entry {
	m := &live.messages[mi]
	last := mi == len(live.messages) - 1
	if reply_steered_away(m, mi == grp_live, live.id, mi) {
		return {total_h = fam_result_h(live, mi)} // family.odin
	}
	k := chat_msg_look(app, live, mi, cl, grp_live)
	if e, ok := chat_height_cache_get(cl.cache, mi, k.key); ok do return e
	if k.old do k = chat_msg_look_now(app, live, mi, cl, grp_live) // it changed meanwhile
	waits := g_words_img_waits
	h, text_y := measure_chat_message(live, mi, cl.w, cl.sm, th, cl.reply_inset, grp_live)
	e := Chat_Height_Entry{key = k.key, total_h = h, rec_h = m.from_user ? h - USER_TURN_GAP : max(24.0, h), text_y = text_y, waiting = g_words_img_waits != waits, w = cl.split ? 0 : cl.w, inset = cl.reply_inset}
	if !k.live && !(live.running && last) && !m.mention.pending && !m.mention.failed {
		chat_height_cache_put(cl.cache, mi, e)
	}
	return e
}

// ── Placing ──────────────────────────────────────────────────────────────────

chat_lay :: proc(c: ^Chat_Height_Cache, w: f32, sm: Size_Metrics, split: bool, reply_inset: f32 = 0, table_wide: Words_Wide = {}) -> Chat_Lay {
	return {cache = c, w = w, sm = sm, split = split, reply_inset = reply_inset, table_wide = table_wide}
}

// An image came in: the messages that had one missing are measured again, so this frame is placed with
// their real heights. The selection moves along with what grew above the view. True when there were any.
@(private = "file")
chat_images_arrived :: proc(app: ^App_State, live: ^Store_Thread, cl: ^Chat_Lay, sa: ^Scroll_Area, sel: ^Words_Selection, th: ^Theme) -> (any: bool) {
	c := cl.cache
	gen := diri_os_image_gen()
	if c.img_gen == gen do return false
	c.img_gen = gen
	grp_live := group_live_idx(live)
	y := chat_stream_top(cl.split) - sa.offset // chat_stream.odin
	for i in chat_from(live) ..< len(live.messages) {
		was := c.entries[i]
		y += was.total_h
		if !was.waiting do continue
		any = true
		e := chat_msg_height(app, live, i, cl, grp_live, th)
		if sel != nil && y <= 0 && e.key == was.key do words_sel_shift(sel, e.total_h - was.total_h)
	}
	if any do c.fast.valid = false
	return
}

// Once a frame, before the chat is drawn: its height if that is out of date, then its offset. `follow`:
// it shows its end. `hold`: something else is moving it.
// Captures the active turn_pages slot and height right before `turn_pages_sync`, so
// `chat_follow_sync_live_h` skips `measure_chat_message` on steady frames where nothing changed.
chat_follow_tp_before :: proc(live: ^Store_Thread) -> (mi: int, h: f32) {
	if live == nil do return -1, 0
	turn_pages_pick(live.id)
	n := len(live.messages)
	if turn_pages_on(live, n) do return n, turn_pages_h()
	if n > 0 && turn_pages_on(live, n - 1) do return n - 1, turn_pages_h()
	return -1, 0
}

// Keeps `sa.content_h` in sync with the live reply's height delta before `chat_place` runs, so
// new streaming lines and `turn_pages` growth land in place on the same frame instead of lagging
// one frame behind `chat_follow_frame`. Adjusts by delta from the last drawn height so trailing
// banners/cards outside `measure_chat_message` never bounce.
chat_follow_sync_live_h :: proc(
	live: ^Store_Thread,
	cl: ^Chat_Lay,
	sa: ^Scroll_Area,
	th: ^Theme,
	tp_mi_before: int,
	tp_h_before: f32,
	daemon_synced: bool,
) {
	if live == nil || sa.content_h <= 1.0 do return
	c := cl.cache
	if string(c.thread_id_buf[:c.thread_id_len]) != live.id || c.laid_w != cl.w || c.laid_inset != cl.reply_inset || c.laid_sm != cl.sm || c.laid_fonts != text_fonts_gen() do return
	n := len(live.messages)
	if turn_pages_on(live, n) {
		if tp_mi_before == n {
			if dh := turn_pages_h() - tp_h_before; abs(dh) > 0.01 {
				sa.content_h = max(0.0, sa.content_h + dh)
			}
		}
		return
	}
	if n == 0 do return
	last_mi := n - 1
	if last_mi >= len(c.entries) do return
	prev_h := c.entries[last_mi].total_h
	if prev_h <= 0 do return
	paged := turn_pages_on(live, last_mi)
	tp_changed := paged && (tp_mi_before != last_mi || abs(turn_pages_h() - tp_h_before) > 0.01)
	done_settling := turn_pages_done_bound(live, last_mi) && (tp_mi_before == last_mi || turn_pages_thread_moving(live))
	if !daemon_synced && !tp_changed && !done_settling do return
	grp_live := group_live_idx(live)
	now_h: f32
	if reply_steered_away(&live.messages[last_mi], last_mi == grp_live, live.id, last_mi) {
		now_h = fam_result_h(live, last_mi)
	} else {
		now_h, _ = measure_chat_message(live, last_mi, cl.w, cl.sm, th, cl.reply_inset, grp_live)
	}
	if dh := now_h - prev_h; abs(dh) > 0.01 {
		sa.content_h = max(0.0, sa.content_h + dh)
		c.entries[last_mi].total_h = now_h
	}
}

chat_place :: proc(app: ^App_State, a: ^Agent_Thread, live: ^Store_Thread, cl: ^Chat_Lay, sa: ^Scroll_Area, sel: ^Words_Selection, vp_h: f32, th: ^Theme, follow, hold, measure: bool) {
	c := cl.cache
	if live != nil {
		chat_height_cache_bind(c, live.id, len(live.messages))
		c.frame = max(1, c.frame + 1)
		chat_slide_range(cl, live, sa.offset, vp_h)
		chat_open_fill(app, live, cl, th, vp_h, whole = !follow && a.has_saved_scroll) // chat_open.odin
	}
	arrived := live != nil && chat_images_arrived(app, live, cl, sa, sel, th)
	if measure || arrived || sa.content_h <= 1.0 || c.laid_w != cl.w || c.laid_inset != cl.reply_inset || c.laid_sm != cl.sm || c.laid_fonts != text_fonts_gen() {
		sa.content_h = measure_chat_content_height(app, a, live, cl.w, cl.sm, th, cl.split, cl.reply_inset, c, cl.table_wide)
		c.laid_fonts = text_fonts_gen()
		c.laid_w, c.laid_inset, c.laid_sm = c.slide ? 0 : cl.w, cl.reply_inset, cl.sm // measured again when it has stopped
	}
	max_off := max(0.0, sa.content_h - vp_h)
	if hold do return
	an := &a.anchor
	was := sa.offset
	room := live != nil ? chat_find_room(live, sa, sel) : 0 // chat_find.odin: moves the offset itself when the bar comes or goes
	room_was := an.room
	an.room = room
	if follow {
		sa.offset = max_off
		return
	}
	if sa.dragging || live == nil {
		sa.offset = clamp(sa.offset, 0.0, max_off)
		return
	}
	mi := int(an.id) - 1
	if room_d := sa.offset - was; room_d != 0 do scroll_anchor_shift(&an.at, room_d)
	else if room != room_was do an.id = 0 // at the very top, where the chat moves down to make room
	if an.id == 0 || mi < live.blank || mi >= len(live.messages) {
		sa.offset = clamp(sa.offset, 0.0, max_off)
		return
	}
	scrolled := scroll_anchor_moved(&an.at, sa.offset)
	chat_open_reach(live, mi)
	y := chat_stream_top(cl.split) + room // chat_stream.odin
	grp_live := group_live_idx(live)
	from := chat_from(live)
	e: Chat_Height_Entry
	if !cl.split && !live.running &&
	   chat_height_cache_fast_ok(c, from, len(live.messages), cl.w, cl.reply_inset, cl.sm, c.fast.find_room, cl.table_wide, app.size_tier, app.locale, privacy_mode_active(), app.client.dirty_version, visual_state_rev(), code_wrap_rev(), tool_details_version(live.id), diri_os_image_gen()) &&
	   mi >= from && mi < len(c.entries) {
		y += c.entries[mi].y_off
		e = c.entries[mi]
	} else {
		for i in from ..< mi do y += chat_msg_height(app, live, i, cl, grp_live, th).total_h
		y += cgo_room(live.id, from, mi) // composer_go.odin
		e = chat_msg_height(app, live, mi, cl, grp_live, th)
	}
	g_code_wrap_text = code_wrap_text_key(live.id, &live.messages[mi]) // its wrapped code blocks (words_code.odin)
	media := g_media
	g_media = media_chat(live) // media_paths.odin
	sub := anchor_sub(an, &live.messages[mi], e, cl.w, cl.reply_inset, cl.sm, th)
	g_media = media
	g_code_wrap_text = 0
	to := y + sub - an.screen_y
	// The end moves with what grew above, and is exact once the chat is drawn.
	sa.offset = scroll_anchor_place(&an.at, y + sub - an.sub, max(max_off, sa.content_h + to - an.offset - vp_h))
	an.top = y - sa.offset
	if scrolled do an.id = 0 // the one it was: what shows now is picked as it is drawn
}
