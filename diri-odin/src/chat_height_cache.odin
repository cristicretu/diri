package diri

import "core:testing"

// Per-message laid-out height for the active chat, so scrolling a long thread lays out and
// shapes only the messages in (or near) the viewport. Measured on a real 41-message, 52 KB
// thread: laying out every message cost 6 ms per frame warm and 30-40 ms when the shaping
// cache missed, on every scroll frame.

CHAT_CULL_MARGIN :: 240.0

Chat_Height_Entry :: struct {
	key:     u64,
	total_h: f32, // full vertical advance of the message, including trailing gap
	rec_h:   f32, // height recorded into the message scroller (bubble / reply block)
	text_y:  f32, // where a reply's text starts in it, under its work log (chat_anchor.odin)
	look:    Chat_Msg_Look, // worked out in frame `seen`, when the chat was placed
	seen:    u32,
	waiting: bool, // laid out with an image still missing: good until the next image arrives
	img_gen: u32,
	w:       f32, // the main chat: the column it was laid out in
	inset:   f32,
}

// Markdown images laid out as their "Loading image…" row so far (words_md.odin). A message that
// moves this has no final height yet. The height is not keyed on each image being in the atlas: the
// atlas holds about a dozen large ones, and a chat with more would lay itself out forever.
g_words_img_waits: u64

Chat_Height_Cache :: struct {
	thread_id_buf: [64]u8,
	thread_id_len: int,
	entries:       [dynamic]Chat_Height_Entry,
	frame:         u32, // counts chat_place
	laid_w:        f32, // what the chat's whole height was last measured for (chat_place)
	laid_sm:       Size_Metrics,
	img_gen:       u32, // the images its heights know of (chat_images_arrived)
	slide:         bool, // the sidebar is moving: only messages near..far are laid out to the new width
	near, far:     int,
}

// One per split pane: a chat in a split skips its off-screen messages the same way.
g_split_h_cache: [MAX_SPLIT_PANES]Chat_Height_Cache

chat_height_cache_bind :: proc(c: ^Chat_Height_Cache, thread_id: string, msg_count: int) {
	if string(c.thread_id_buf[:c.thread_id_len]) != thread_id {
		clear(&c.entries)
		c.laid_w = 0
		n := min(len(thread_id), len(c.thread_id_buf))
		copy(c.thread_id_buf[:n], thread_id[:n])
		c.thread_id_len = n
	}
	if len(c.entries) != msg_count do resize(&c.entries, msg_count)
}

chat_height_cache_destroy :: proc(c: ^Chat_Height_Cache) {
	delete(c.entries)
	c.entries = nil
}

// Everything that changes a message's laid-out height, apart from images (Chat_Height_Entry.waiting).
// Any change means a fresh layout. A sent message wraps to the column, a reply to what the author's
// logo leaves of it (chat_column.odin).
chat_msg_height_key :: proc(m: ^Store_Message, col_w, body_pt: f32, live_run, steps_open: bool, reply_inset: f32 = 0) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: #force_inline proc(h: u64, v: u64) -> u64 {
		x := h ~ v
		return x * 0x100000001b3
	}
	h = mix(h, text_hash(m.text)) // every message, every frame: a long chat's text by the byte took longer than drawing it
	h = mix(h, u64(len(m.text)))
	h = mix(h, u64(transmute(u32)(m.from_user ? col_w : col_w - reply_inset)))
	h = mix(h, u64(transmute(u32)body_pt))
	h = mix(h, u64(len(m.steps)))
	h = mix(h, step_meta_hash(m.step_meta[:])) // a kind arriving regroups the work log (work_log.odin)
	if n := len(m.steps); n > 0 do h = mix(h, text_hash(m.steps[n - 1])) // a step's label upgraded in place
	h = mix(h, u64(len(m.attachments)))
	h = mix(h, u64(m.att_refs)) // images drawn in the text (inline_images.odin)
	h = mix(h, u64(len(m.mention.reply_to_sender)))
	h = mix(h, m.mention.is_cross_agent ? 1 : 0)
	h = mix(h, m.from_user ? 2 : 3)
	if m.from_user do h = mix(h, g_cmd_names_rev) // a command's badge is wider than its word (command_pill.odin)
	h = mix(h, m.user_open ? 19 : 23) // user_fold.odin
	h = mix(h, u64(transmute(u32)m.fold.h))
	h = mix(h, live_run ? 5 : 7)
	h = mix(h, steps_open ? 11 : 13)
	h = mix(h, u64(len(m.asked)) * 17) // answered-question rows (ask_ui.odin)
	h = mix(h, visual_state_rev()) // Source/Visual toggle on inline visual cards (visual_render.odin)
	h = mix(h, code_wrap_rev()) // Wrap on code blocks (words_code.odin)
	h = mix(h, tool_details_rev()) // live tool detail updates (tool_details.odin)
	h = mix(h, u64(g_code_font_gen)) // custom code font change (term_font.odin)
	h = mix(h, u64(g_app.locale) << 8 | u64(g_app.size_tier)) // the work log's words and sizes
	h = mix(h, privacy_mode_active() ? 31 : 37) // privacy_mode.odin
	return h | 1 // never 0, so 0 means "not measured"
}

// Cached height for message mi if it was laid out with the same key and no image came since that it
// may have been waiting for.
chat_height_cache_get :: proc(c: ^Chat_Height_Cache, mi: int, key: u64) -> (Chat_Height_Entry, bool) {
	if mi < 0 || mi >= len(c.entries) do return {}, false
	e := c.entries[mi]
	return e, e.key == key && (!e.waiting || e.img_gen == diri_os_image_gen())
}

chat_height_cache_put :: proc(c: ^Chat_Height_Cache, mi: int, e: Chat_Height_Entry) {
	if mi < 0 || mi >= len(c.entries) do return
	e := e
	e.look, e.seen = c.entries[mi].look, c.entries[mi].seen
	e.img_gen = e.waiting ? diri_os_image_gen() : 0
	c.entries[mi] = e
}

// True when [y, y+h] lies fully outside the viewport (plus margin), so it can be skipped.
chat_block_offscreen :: proc(y, h: f32, vp: Rect) -> bool {
	return y + h < vp.y - CHAT_CULL_MARGIN || y > vp.y + vp.h + CHAT_CULL_MARGIN
}

@(test)
test_chat_height_cache_keys_and_culling :: proc(t: ^testing.T) {
	c: Chat_Height_Cache
	defer chat_height_cache_destroy(&c)

	m := Store_Message{text = "hello world"}
	k := chat_msg_height_key(&m, 680, 14, false, false)
	chat_height_cache_bind(&c, "t-1", 3)
	_, hit := chat_height_cache_get(&c, 1, k)
	testing.expect(t, !hit, "empty cache misses")

	chat_height_cache_put(&c, 1, {key = k, total_h = 120, rec_h = 104})
	e, hit2 := chat_height_cache_get(&c, 1, k)
	testing.expect(t, hit2, "same key hits")
	testing.expect_value(t, e.total_h, f32(120))

	// Streaming text, a narrower column, or opening steps all invalidate.
	m2 := Store_Message{text = "hello world!"}
	testing.expect(t, chat_msg_height_key(&m2, 680, 14, false, false) != k, "text change")
	testing.expect(t, chat_msg_height_key(&m, 600, 14, false, false) != k, "width change")
	testing.expect(t, chat_msg_height_key(&m, 680, 14, false, true) != k, "steps open change")

	// Switching threads drops every entry.
	chat_height_cache_bind(&c, "t-2", 3)
	_, hit3 := chat_height_cache_get(&c, 1, k)
	testing.expect(t, !hit3, "thread switch clears")

	vp := Rect{0, 100, 800, 600}
	testing.expect(t, chat_block_offscreen(-500, 100, vp), "far above")
	testing.expect(t, chat_block_offscreen(1200, 100, vp), "far below")
	testing.expect(t, !chat_block_offscreen(50, 100, vp), "overlapping top edge")
	testing.expect(t, !chat_block_offscreen(650, 100, vp), "inside")
}
