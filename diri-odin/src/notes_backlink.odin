package diri

import "core:strings"

// A lookup hint, populated while reading the sidebar (including closed notes).
// The persisted handoff on the block remains the authority, even after a rename.
Note_Source :: struct {
	note, block: string,
	link: Note_Chat_Link,
}

Note_Sources :: map[[48]u8]Note_Source

note_sources_free :: proc(index: ^Note_Sources) {
	for _, s in index^ {
		delete(s.note)
		delete(s.block)
	}
	delete(index^)
	index^ = nil
}

note_source_add :: proc(index: ^Note_Sources, link: Note_Chat_Link, note, block: string) {
	if link.n == 0 || len(block) == 0 do return
	if s, has := index^[link.id]; has {
		if s.note == note && s.block == block do return
		delete(s.note)
		delete(s.block)
		index^[link.id] = {} // two owners: neither is safe
		return
	}
	index^[link.id] = {note = strings.clone(note), block = strings.clone(block), link = link}
}

// An unsaved unlink and its undo are visible immediately, in the adjacent pane too.
note_source_link :: proc(app: ^App_State, tid: string) -> Note_Chat_Link {
	s, ok := &app.note_sources[note_chat_link(tid).id]
	if !ok || s.link.n == 0 do return {}
	for ed in app.notes do if ed != nil && ed.loaded && ed.doc.id == s.note {
		if i := note_find_block(&ed.doc, s.block); i < 0 || ed.doc.blocks[i].chat != s.link do return {}
		break
	}
	return s.link
}

note_source_open :: proc(app: ^App_State, link: Note_Chat_Link) -> bool {
	s := app.note_sources[link.id] or_return
	disk: Note_Doc
	defer note_doc_destroy(&disk)
	if len(s.note) == 0 || s.link != link do return false
	if !note_doc_load(s.note, &disk, disk = true) || note_chat_target(&disk, s.block, link) < 0 {
		return false
	}
	ai := find_note_agent_by_id(app, s.note)
	if ai < 0 {
		ai = create_note_session(app, note_group_for(app, disk.project_path), s.note, disk.title, select_now = false)
	}
	ed := app_note_for_agent(app, ai)
	if ed == nil || ed.doc.id != s.note do return false
	_ = note_take_disk(ed)
	i := note_chat_target(&ed.doc, s.block, link)
	if i < 0 do return false
	select_agent(app, ai)
	note_bsel_clear(ed)
	note_focus_block(ed, i, cursor_pos = 0)
	scroll_area_still(&ed.scroll)
	ed.reveal_chat = link
	return true
}

// A rewritten message may contain the same words elsewhere. Never guess.
note_caption :: proc(text: string, c: Note_Caption) -> string {
	at, n := int(c.at), int(c.n)
	if n == 0 || at + n > len(text) || u32(text_hash(text)) != c.message do return ""
	title := text[at:at+n]
	if user_text_is_markdown(title) || strings.contains(title, "://") do return ""
	return title
}

// A split's other chats have no Words_Interact. Each pane keeps its own
// target, and a press in it still starts ordinary text selection.
Note_Hit :: struct {
	link: Note_Chat_Link,
	r: Rect,
	hover: Spring,
	last: f64,
}

note_hit_at :: proc(app: ^App_State, x, y: f32) -> Note_Chat_Link {
	for &h in app.note_hits do if h.r.w > 0 && rect_contains(h.r, x, y) do return h.link
	return {}
}

// Scoped to the first user bubble, including its measure and copy passes.
// Only the original title slice becomes a token. The label is never copied.
@(thread_local)
g_note_run: struct {
	title: string,
	salt: u64,
	hit: ^Note_Hit,
}

note_bubble_begin :: proc(app: ^App_State, live: ^Store_Thread, mi: int, hit: ^Note_Hit = nil) {
	if mi != 0 || len(app.note_sources) == 0 do return
	link := note_source_link(app, live.id)
	if link.n == 0 do return
	g_note_run.title = note_caption(user_msg_display_text(&live.messages[mi]), link.caption)
	if c := link.caption; len(g_note_run.title) > 0 {
		g_note_run.salt = u64(c.at) << 32 | u64(c.n) << 16 | u64(app.locale)
	}
	g_note_run.hit = hit
	if hit != nil {
		if hit.link != link do hit.hover = {}
		hit.link = link
	}
}

NOTE_ICON_INSET :: 22
NOTE_PILL_END :: 7

note_pill_draw :: proc(dl: ^Draw_List, box: Rect, lead, pt: f32, th: ^Theme) -> Rect {
	draw_text_centered_y(dl, note_chat_words(.From), box.x, box, pt, th.text_secondary)
	r := Rect{box.x + lead, box.y, max(0, box.w - lead - NOTE_PILL_END), box.h}
	h := g_note_run.hit
	if h != nil && box.y < dl.clip.y + dl.clip.h && box.y + box.h > dl.clip.y {
		h.r = Rect{r.x - NOTE_ICON_INSET, r.y + 0.5, r.w + NOTE_ICON_INSET + NOTE_PILL_END, r.h - 1}
	}
	ink := mln_mix(th.text_secondary, th.text, h != nil ? h.hover.value : 0)
	draw_text_ellipsized(dl, g_note_run.title, r.x, r, r.w, pt, ink)
	return r
}

note_source_draw :: proc(dl: ^Draw_List, h: ^Note_Hit, br, vp: Rect, th: ^Theme, mx, my: f32, now: f64) -> bool {
	icon := h.r.w == 0
	if icon do h.r = Rect{br.x - 30, br.y + 6, 24, 24}
	r := h.r
	h.r = rect_intersect(r, vp)
	hot := h.r.w > 0 && rect_contains(h.r, mx, my)
	if hot do tip_hov(true, h.r, note_chat_words(.Back), "", 1579)
	dt := min(FRAME_DT_MAX, f32(max(0, now - h.last)))
	h.last = now
	h.hover.target = hot ? 1 : 0
	if g_marks_still do h.hover = spring_init(h.hover.target)
	anim := spring_step(&h.hover, dt, 0.11)
	k := clamp(h.hover.value, 0, 1)
	fill := th.hover_fill
	fill[3] *= 0.85 + k
	draw_rect(dl, r, fill, 7)
	draw_notes_icon(dl, r.x + 12, r.y + r.h * 0.5, mln_mix(th.text_secondary, th.text, k), icon ? 13 : 12)
	return anim
}
