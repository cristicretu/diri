package diri

import "core:fmt"
import "core:testing"

// Per-message laid-out height for the active chat, so scrolling a long thread lays out and
// shapes only the messages in (or near) the viewport. Measured on a real 41-message, 52 KB
// thread: laying out every message cost 6 ms per frame warm and 30-40 ms when the shaping
// cache missed, on every scroll frame.

CHAT_CULL_MARGIN :: 240.0
CHAT_HEIGHT_POOL_MAX :: 12 // LRU pool of recently opened threads

// Bumped whenever non-append store mutations occur (state, history, replace_text, replace_step)
// so per-entry cached text/step hashes cannot alias a reused heap pointer after replacement.
g_msg_text_epoch: u64 = 1
// Bumped whenever a per-message UI disclosure (steps, work log group, subagent, user fold) changes.
g_chat_height_ui_rev: u64 = 1

chat_msg_text_epoch_bump :: proc() {
	g_msg_text_epoch += 1
}

chat_height_ui_rev_bump :: proc() {
	g_chat_height_ui_rev += 1
}

Chat_Height_Entry :: struct {
	key:      u64,
	total_h:  f32, // full vertical advance of the message, including trailing gap
	rec_h:    f32, // height recorded into the message scroller (bubble / reply block)
	text_y:   f32, // where a reply's text starts in it, under its work log (chat_anchor.odin)
	y_off:    f32, // cumulative Y from `fast.from` before this message (valid when fast.valid)
	look:     Chat_Msg_Look, // worked out in frame `seen`, when the chat was placed
	seen:     u32,
	waiting:  bool, // laid out with an image still missing: good until the next image arrives
	img_gen:  u32,
	text_ptr: rawptr,
	text_len: int,
	text_h:   u64,
	text_ver: u64,
	step_ptr: rawptr,
	step_len: int,
	step_h:   u64,
	step_ver: u64,
	w:        f32, // the main chat: the column it was laid out in
	inset:    f32,
}

// Markdown images laid out as their "Loading image…" row so far (words_md.odin). A message that
// moves this has no final height yet. The height is not keyed on each image being in the atlas: the
// atlas holds about a dozen large ones, and a chat with more would lay itself out forever.
g_words_img_waits: u64

// Settled-thread snapshot: when the whole thread [from ..< count] is laid out with unchanged
// geometry/store/UI revisions, scroll frames and warm re-opens skip all offscreen messages in
// O(log N) via binary search on `entries[mi].y_off` instead of hashing 2,000 messages per frame.
Chat_Height_Fast :: struct {
	valid:         bool,
	from:          int,
	count:         int,
	col_w:         f32,
	reply_inset:   f32,
	sm:            Size_Metrics,
	find_room:     f32,
	table_wide:    Words_Wide,
	size_tier:     Size_Tier,
	locale:        Locale,
	privacy:       bool,
	dirty_ver:     u64,
	text_epoch:    u64,
	vis_rev:       u64,
	code_wrap_rev: u64,
	tool_det_rev:  u64,
	cmd_names_rev: u64,
	code_font_gen: u32,
	ui_font_gen:   u32,
	img_gen:       u32,
	ui_rev:        u64,
	total_h:       f32,
	rail_items:    [dynamic]Msg_Rail_Item,
}

Chat_Height_Slot :: struct {
	thread_id_buf: [64]u8,
	thread_id_len: int,
	entries:       [dynamic]Chat_Height_Entry,
	fast:          Chat_Height_Fast,
	laid_w:        f32,
	laid_inset:    f32,
	laid_sm:       Size_Metrics,
	laid_fonts:    u32, // text_fonts_gen
	img_gen:       u32,
	used:          u64,
}

Chat_Height_Cache :: struct {
	thread_id_buf: [64]u8,
	thread_id_len: int,
	entries:       [dynamic]Chat_Height_Entry,
	frame:         u32, // counts chat_place
	laid_w:        f32, // what the chat's whole height was last measured for (chat_place)
	laid_inset:    f32, // the column can keep its width while only this changes
	laid_sm:       Size_Metrics,
	laid_fonts:    u32, // text_fonts_gen
	img_gen:       u32, // the images its heights know of (chat_images_arrived)
	fast:          Chat_Height_Fast,
	pool:          [CHAT_HEIGHT_POOL_MAX]Chat_Height_Slot,
	pool_clock:    u64,
	slide:         bool, // the sidebar is moving: only messages near..far are laid out to the new width
	near, far:     int,
}

// One per split pane: a chat in a split skips its off-screen messages the same way.
g_split_h_cache: [MAX_SPLIT_PANES]Chat_Height_Cache

chat_height_cache_bind :: proc(c: ^Chat_Height_Cache, thread_id: string, msg_count: int) {
	if string(c.thread_id_buf[:c.thread_id_len]) != thread_id {
		// Save active thread's entries + fast snapshot into the LRU pool (O(1) slice-header move).
		if c.thread_id_len > 0 && len(c.entries) > 0 {
			cur_id := string(c.thread_id_buf[:c.thread_id_len])
			slot := &c.pool[0]
			found := false
			for &s in c.pool {
				if s.thread_id_len == c.thread_id_len && string(s.thread_id_buf[:s.thread_id_len]) == cur_id {
					slot = &s
					found = true
					break
				}
			}
			if !found {
				for &s in c.pool {
					if s.used < slot.used do slot = &s
				}
			}
			delete(slot.entries)
			delete(slot.fast.rail_items)
			slot.entries = c.entries
			slot.fast = c.fast
			slot.laid_w, slot.laid_inset = c.laid_w, c.laid_inset
			slot.laid_sm, slot.laid_fonts = c.laid_sm, c.laid_fonts
			slot.img_gen = c.img_gen
			c.entries = nil
			c.fast = {}
			copy(slot.thread_id_buf[:c.thread_id_len], c.thread_id_buf[:c.thread_id_len])
			slot.thread_id_len = c.thread_id_len
			c.pool_clock += 1
			slot.used = c.pool_clock
		} else {
			clear(&c.entries)
			c.fast.valid = false
		}

		// Restore target thread from the LRU pool if present (O(1) slice-header move).
		restored := false
		if len(thread_id) > 0 {
			n_cmp := min(len(thread_id), len(c.thread_id_buf))
			target := thread_id[:n_cmp]
			for &s in c.pool {
				if s.thread_id_len == n_cmp && string(s.thread_id_buf[:s.thread_id_len]) == target {
					delete(c.entries)
					delete(c.fast.rail_items)
					c.entries = s.entries
					c.fast = s.fast
					c.laid_w, c.laid_inset = s.laid_w, s.laid_inset
					c.laid_sm, c.laid_fonts = s.laid_sm, s.laid_fonts
					c.img_gen = s.img_gen
					s.entries = nil
					s.fast = {}
					s.laid_w = 0
					s.laid_sm = {}
					s.img_gen = 0
					s.thread_id_len = 0
					s.used = 0
					restored = true
					break
				}
			}
		}
		if !restored {
			clear(&c.entries)
			c.fast.valid = false
			c.laid_w = 0
			c.laid_sm = {}
			c.img_gen = 0
		}
		c.frame = max(1, c.frame + 1)

		n := min(len(thread_id), len(c.thread_id_buf))
		copy(c.thread_id_buf[:n], thread_id[:n])
		c.thread_id_len = n
	}
	if len(c.entries) != msg_count {
		resize(&c.entries, msg_count)
		c.fast.valid = false
	}
}

chat_height_cache_destroy :: proc(c: ^Chat_Height_Cache) {
	delete(c.entries)
	c.entries = nil
	delete(c.fast.rail_items)
	c.fast = {}
	c.thread_id_len = 0
	c.laid_w = 0
	c.laid_sm = {}
	c.img_gen = 0
	for &s in c.pool {
		delete(s.entries)
		s.entries = nil
		delete(s.fast.rail_items)
		s.fast = {}
		s.laid_w = 0
		s.laid_sm = {}
		s.img_gen = 0
		s.thread_id_len = 0
		s.used = 0
	}
	c.pool_clock = 0
}

chat_height_cache_fast_ok :: proc(
	c: ^Chat_Height_Cache,
	from, count: int,
	col_w, reply_inset: f32,
	sm: Size_Metrics,
	find_room: f32,
	table_wide: Words_Wide,
	tier: Size_Tier,
	loc: Locale,
	privacy: bool,
	dirty_ver, vis_rev, cw_rev, td_rev: u64,
	img_gen: u32,
) -> bool {
	f := &c.fast
	return f.valid &&
		f.from == from &&
		f.count == count &&
		count <= len(c.entries) &&
		f.col_w == col_w &&
		f.reply_inset == reply_inset &&
		f.sm == sm &&
		f.find_room == find_room &&
		f.table_wide == table_wide &&
		f.size_tier == tier &&
		f.locale == loc &&
		f.privacy == privacy &&
		f.dirty_ver == dirty_ver &&
		f.text_epoch == g_msg_text_epoch &&
		f.vis_rev == vis_rev &&
		f.code_wrap_rev == cw_rev &&
		f.tool_det_rev == td_rev &&
		f.cmd_names_rev == g_cmd_names_rev &&
		f.code_font_gen == g_code_font_gen &&
		f.ui_font_gen == g_ui_font_gen &&
		f.img_gen == img_gen &&
		f.ui_rev == g_chat_height_ui_rev
}

// Lower-bound binary search for the first message `mi` in [from ..< count) whose bottom reaches
// `vp_top` (monotonically non-decreasing in `y_off + total_h`).
chat_height_cache_find_first_vis :: proc(c: ^Chat_Height_Cache, from, count: int, base_y, vp_top: f32) -> int {
	lo := clamp(from, 0, count)
	hi := count
	for lo < hi {
		mid := (lo + hi) / 2
		e := c.entries[mid]
		if base_y + e.y_off + e.total_h < vp_top {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Everything that changes a message's laid-out height, apart from images (Chat_Height_Entry.waiting).
// Uses per-entry cached text & step hashes when `c` is provided (O(1) on scroll frames instead of
// re-hashing every message's full text) and an O(1) head/tail fingerprint while streaming.
chat_msg_height_key_cached :: proc(c: ^Chat_Height_Cache, mi: int, m: ^Store_Message, col_w, body_pt: f32, live_run, steps_open: bool, reply_inset: f32, vis_rev: u64) -> u64 {
	h: u64 = 0xcbf29ce484222325
	mix :: #force_inline proc(h: u64, v: u64) -> u64 {
		x := h ~ v
		return x * 0x100000001b3
	}
	txt_h: u64
	if live_run {
		if len(m.text) <= 128 {
			txt_h = text_hash(m.text) | 1
		} else {
			txt_h = mix(text_hash(m.text[:64]), text_hash(m.text[len(m.text) - 64:]))
			txt_h = mix(txt_h, u64(uintptr(raw_data(m.text))))
			txt_h = mix(txt_h, g_msg_text_epoch) | 1
		}
	} else if c != nil && mi >= 0 && mi < len(c.entries) {
		e := &c.entries[mi]
		ptr := rawptr(raw_data(m.text))
		if e.text_h != 0 && e.text_ver == g_msg_text_epoch && e.text_ptr == ptr && e.text_len == len(m.text) {
			txt_h = e.text_h
		} else {
			txt_h = text_hash(m.text) | 1
			e.text_ptr = ptr
			e.text_len = len(m.text)
			e.text_h = txt_h
			e.text_ver = g_msg_text_epoch
		}
	} else {
		txt_h = text_hash(m.text) | 1
	}
	h = mix(h, txt_h)
	h = mix(h, u64(len(m.text)))
	h = mix(h, u64(transmute(u32)(m.from_user ? col_w : col_w - reply_inset)))
	h = mix(h, u64(transmute(u32)body_pt))
	h = mix(h, u64(len(m.steps)))
	h = mix(h, step_meta_hash(m.step_meta[:])) // a kind arriving regroups the work log (work_log.odin)
	if n := len(m.steps); n > 0 {
		last_step := m.steps[n - 1]
		step_h: u64
		if !live_run && c != nil && mi >= 0 && mi < len(c.entries) {
			e := &c.entries[mi]
			sptr := rawptr(raw_data(last_step))
			if e.step_h != 0 && e.step_ver == g_msg_text_epoch && e.step_ptr == sptr && e.step_len == len(last_step) {
				step_h = e.step_h
			} else {
				step_h = text_hash(last_step) | 1
				e.step_ptr = sptr
				e.step_len = len(last_step)
				e.step_h = step_h
				e.step_ver = g_msg_text_epoch
			}
		} else {
			step_h = text_hash(last_step) | 1
		}
		h = mix(h, step_h) // a step's label upgraded in place
	}
	h = mix(h, u64(len(m.attachments)))
	h = mix(h, u64(m.att_refs)) // images drawn in the text (inline_images.odin)
	h = mix(h, u64(len(m.mention.reply_to_sender)))
	h = mix(h, m.mention.is_cross_agent ? 1 : 0)
	h = mix(h, m.from_user ? 2 : 3)
	if m.from_user do h = mix(h, g_cmd_names_rev) // a command's badge is wider than its word (command_pill.odin)
	h = mix(h, m.user_open ? 19 : 23) // user_fold.odin
	h = mix(h, u64(transmute(u32)m.fold.h) | u64(m.quotes_open) << 32)
	h = mix(h, live_run ? 5 : 7)
	h = mix(h, steps_open ? 11 : 13)
	h = mix(h, u64(len(m.asked)) * 17) // answered-question rows (ask_ui.odin)
	h = mix(h, vis_rev) // Source/Visual toggle on inline visual cards (visual_render.odin)
	h = mix(h, code_wrap_rev()) // Wrap on code blocks (words_code.odin)
	h = mix(h, tool_details_rev()) // live tool detail updates (tool_details.odin)
	h = mix(h, u64(g_code_font_gen)) // custom code font change (term_font.odin)
	h = mix(h, u64(g_ui_font_gen)) // OS skin UI font change (skin.odin)
	h = mix(h, u64(g_app.locale) << 8 | u64(g_app.size_tier)) // the work log's words and sizes
	h = mix(h, privacy_mode_active() ? 31 : 37) // privacy_mode.odin
	if active_skin_spec().bubble_style == .Balloon do h = mix(h, 41) // a reply's balloon needs room (skin.odin)
	return h | 1 // never 0, so 0 means "not measured"
}

chat_msg_height_key :: proc(m: ^Store_Message, col_w, body_pt: f32, live_run, steps_open: bool, reply_inset: f32 = 0) -> u64 {
	return chat_msg_height_key_cached(nil, -1, m, col_w, body_pt, live_run, steps_open, reply_inset, visual_state_rev())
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
	dst := &c.entries[mi]
	dst.key = e.key
	dst.total_h = e.total_h
	dst.rec_h = e.rec_h
	dst.text_y = e.text_y
	dst.w = e.w
	dst.inset = e.inset
	dst.waiting = e.waiting
	dst.img_gen = e.waiting ? diri_os_image_gen() : 0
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

	// Switching threads drops every entry for the new thread.
	chat_height_cache_bind(&c, "t-2", 3)
	_, hit3 := chat_height_cache_get(&c, 1, k)
	testing.expect(t, !hit3, "thread switch clears")

	vp := Rect{0, 100, 800, 600}
	testing.expect(t, chat_block_offscreen(-500, 100, vp), "far above")
	testing.expect(t, chat_block_offscreen(1200, 100, vp), "far below")
	testing.expect(t, !chat_block_offscreen(50, 100, vp), "overlapping top edge")
	testing.expect(t, !chat_block_offscreen(650, 100, vp), "inside")
}

@(test)
test_chat_height_cache_lru_pool_and_invalidation :: proc(t: ^testing.T) {
	c: Chat_Height_Cache
	defer chat_height_cache_destroy(&c)

	sm := size_metrics(.Default)
	cw := code_wrap_rev()
	td := tool_details_rev()
	ig := diri_os_image_gen()

	// 1. Multi-thread LRU pool preserves recently visited threads and evicts LRU past CHAT_HEIGHT_POOL_MAX.
	total_threads := CHAT_HEIGHT_POOL_MAX + 3
	for ti in 0 ..< total_threads {
		tid := fmt.tprintf("t-lru-%d", ti)
		chat_height_cache_bind(&c, tid, 4)
		for mi in 0 ..< 4 {
			k := u64(ti * 100 + mi + 1)
			chat_height_cache_put(&c, mi, {key = k, total_h = f32(40 + ti * 10 + mi), rec_h = f32(30 + mi)})
			c.entries[mi].y_off = f32(mi * 50)
		}
		c.fast = Chat_Height_Fast{
			valid         = true,
			from          = 0,
			count         = 4,
			col_w         = 680,
			reply_inset   = 12,
			sm            = sm,
			find_room     = 0,
			size_tier     = .Default,
			locale        = .EN,
			privacy       = false,
			dirty_ver     = 7,
			text_epoch    = g_msg_text_epoch,
			vis_rev       = 1,
			code_wrap_rev = cw,
			tool_det_rev  = td,
			cmd_names_rev = g_cmd_names_rev,
			code_font_gen = g_code_font_gen,
			ui_font_gen   = g_ui_font_gen,
			img_gen       = ig,
			ui_rev        = g_chat_height_ui_rev,
			total_h       = 200,
		}
	}

	// Active thread is total_threads - 1; the previous CHAT_HEIGHT_POOL_MAX threads are in the pool,
	// while thread 0 was evicted.
	chat_height_cache_bind(&c, "t-lru-0", 4)
	_, hit_evicted := chat_height_cache_get(&c, 0, u64(1))
	testing.expect(t, !hit_evicted, "oldest thread beyond LRU pool capacity must be evicted")
	testing.expect(t, !c.fast.valid, "evicted thread has no fast snapshot")

	// Switching back to a recent thread restores both its per-message heights and its fast snapshot.
	recent := total_threads - 2
	chat_height_cache_bind(&c, fmt.tprintf("t-lru-%d", recent), 4)
	e, hit_recent := chat_height_cache_get(&c, 2, u64(recent * 100 + 2 + 1))
	testing.expect(t, hit_recent, "recent thread restored from LRU pool")
	testing.expect_value(t, e.total_h, f32(40 + recent * 10 + 2))
	testing.expect(t, chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "fast snapshot valid after LRU restore")

	// 2. Fast snapshot invalidation on geometry, locale, privacy, store epoch, UI rev, and msg count changes.
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 640, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "col_w change invalidates fast")
	sm2 := sm
	sm2.body_pt += 1
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm2, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "sm change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {10, 900}, .Default, .EN, false, 7, 1, cw, td, ig), "table_wide change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .ES, false, 7, 1, cw, td, ig), "locale change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, true, 7, 1, cw, td, ig), "privacy change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 8, 1, cw, td, ig), "dirty_ver change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 2, cw, td, ig), "vis_rev change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw + 1, td, ig), "code_wrap_rev change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td + 1, ig), "tool_det_rev change invalidates fast")
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig + 1), "img_gen change invalidates fast")

	chat_height_ui_rev_bump()
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "ui_rev bump invalidates fast")
	c.fast.ui_rev = g_chat_height_ui_rev
	testing.expect(t, chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "restored ui_rev matches")

	chat_msg_text_epoch_bump()
	testing.expect(t, !chat_height_cache_fast_ok(&c, 0, 4, 680, 12, sm, 0, {}, .Default, .EN, false, 7, 1, cw, td, ig), "text epoch bump invalidates fast")
	c.fast.text_epoch = g_msg_text_epoch

	// Appending a message invalidates fast snapshot via bind resize.
	chat_height_cache_bind(&c, fmt.tprintf("t-lru-%d", recent), 5)
	testing.expect(t, !c.fast.valid, "msg count growth invalidates fast snapshot")

	// 3. Binary search chat_height_cache_find_first_vis on cumulative y_off.
	for i in 0 ..< 5 {
		c.entries[i].y_off = f32(i) * 100.0
		c.entries[i].total_h = 80.0
	}
	testing.expect_value(t, chat_height_cache_find_first_vis(&c, 0, 5, 0, -50), 0)
	testing.expect_value(t, chat_height_cache_find_first_vis(&c, 0, 5, 0, 79), 0)
	testing.expect_value(t, chat_height_cache_find_first_vis(&c, 0, 5, 0, 81), 1)
	testing.expect_value(t, chat_height_cache_find_first_vis(&c, 0, 5, 100, 350), 2)
	testing.expect_value(t, chat_height_cache_find_first_vis(&c, 0, 5, 0, 900), 5)

	// 4. Cached key invalidates on streaming deltas and text edits.
	m := Store_Message{text = "The quick brown fox jumps over the lazy dog repeated enough times to exceed one hundred and twenty-eight bytes of content in total for streaming test."}
	k_stream_1 := chat_msg_height_key_cached(&c, 0, &m, 680, 14, true, false, 0, 1)
	m_appended := Store_Message{text = "The quick brown fox jumps over the lazy dog repeated enough times to exceed one hundred and twenty-eight bytes of content in total for streaming test. More tokens."}
	k_stream_2 := chat_msg_height_key_cached(&c, 0, &m_appended, 680, 14, true, false, 0, 1)
	testing.expect(t, k_stream_1 != k_stream_2, "streaming delta invalidates height key")

	k_settled_1 := chat_msg_height_key_cached(&c, 0, &m, 680, 14, false, false, 0, 1)
	testing.expect(t, k_settled_1 != k_stream_1, "live_run -> settled transition invalidates height key")
	k_settled_2 := chat_msg_height_key_cached(&c, 0, &m, 680, 14, false, false, 0, 1)
	testing.expect_value(t, k_settled_1, k_settled_2)

	// In-place buffer reuse after an epoch bump recomputes the hash instead of aliasing.
	buf := make([]u8, len(m.text))
	defer delete(buf)
	copy(buf, m.text)
	m_mut := Store_Message{text = string(buf)}
	k_mut_1 := chat_msg_height_key_cached(&c, 1, &m_mut, 680, 14, false, false, 0, 1)
	buf[len(buf) / 2] = 'Z'
	chat_msg_text_epoch_bump()
	k_mut_2 := chat_msg_height_key_cached(&c, 1, &m_mut, 680, 14, false, false, 0, 1)
	testing.expect(t, k_mut_1 != k_mut_2, "middle edit + epoch bump invalidates cached text hash")
}
