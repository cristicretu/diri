package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Chat scrolling through the real app_frame (headless Metal), on a fixture thread of
// variable-height turns: short and long bubbles, attachments, long replies. A scratch HOME;
// nothing reads or writes the person's ~/.diri-odin.

CF_W :: f32(1280)
CF_H :: f32(800)

@(private = "file")
g_cf: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string, // when set, frames are also written here as PNGs
}

@(private = "file")
cf_long :: proc(tag: string, paras: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for p in 0 ..< paras {
		if p > 0 do strings.write_string(&b, "\n\n")
		fmt.sbprintf(&b, "%s, part %d. The parser keeps a small table of open blocks and closes them when indentation drops; each line is measured once and the wrapped height is cached by width.", tag, p + 1)
	}
	return strings.to_string(b)
}

@(private = "file")
cf_msg_json :: proc(b: ^strings.Builder, from_user: bool, text: string, atts: []string = nil) {
	strings.write_string(b, `{"from_user":`)
	strings.write_string(b, from_user ? "true" : "false")
	strings.write_string(b, `,"model_id":"claude-opus-5-5","text":`)
	json_write_str(b, text)
	if len(atts) > 0 {
		strings.write_string(b, `,"attachments":[`)
		for a, i in atts {
			if i > 0 do strings.write_byte(b, ',')
			json_write_str(b, a)
		}
		strings.write_byte(b, ']')
	}
	strings.write_string(b, `,"steps":[]}`)
}

@(private = "file")
cf_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-cf-0"}},"groups":[{{"name":"parser","path":"%s"}}],"threads":[`, home)
	now := diri_now_unix()
	for ti in 0 ..< 2 {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"t-cf-%d","group_idx":0,"title":"Thread %d","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, ti, ti, home, now - i64(ti) * 60)
		turns := ti == 0 ? 7 : 2
		for k in 0 ..< turns {
			if k > 0 do strings.write_byte(&b, ',')
			switch k % 3 {
			case 0: cf_msg_json(&b, true, "Why does the table parser drop the last row?")
			case 1: cf_msg_json(&b, true, cf_long("Context", 3), []string{"/w/parser/notes.txt", "/w/parser/trace.log"})
			case 2: cf_msg_json(&b, true, "ok")
			}
			strings.write_byte(&b, ',')
			cf_msg_json(&b, false, cf_long("Reply", 2 + (k * 2) % 5))
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "file")
cf_frame :: proc(events: []Event = nil, dt: f32 = 1.0 / 60) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), CF_W, CF_H, dt, g_cf.quads, g_cf.qcap, &g_cf.qc, &g_cf.bg, &dark, &ime)
}

@(private = "file")
cf_settle :: proc(n := 20) {
	for _ in 0 ..< n do cf_frame()
}

@(private = "file")
cf_shot :: proc(name: string) {
	if len(g_cf.png) == 0 do return
	path := fmt.aprintf("%s/%s.png", g_cf.png, name)
	defer delete(path)
	cf_frame(nil, 0.0001)
	bg := g_cf.bg
	bg[3] = 1
	cp := strings.clone_to_cstring(path)
	defer delete(cp)
	_ = diri_os_headless_render_png(cp, g_cf.qc, CF_W, CF_H, &bg[0])
}

@(private = "file")
cf_wheel :: proc(dy: f32, times: int) {
	for _ in 0 ..< times {
		ev := [1]Event{Event{kind = .Scroll, x = 760, y = 320, dy = dy}}
		cf_frame(ev[:])
	}
	cf_frame()
}

@(private = "file")
cf_thread :: proc() -> ^Store_Thread {
	ti := store_find_thread(&g_app.client.state, "t-cf-0")
	return ti >= 0 ? &g_app.client.state.threads[ti] : nil
}

// Rail item for prompt mi (document y and height), recorded by the last frame.
@(private = "file")
cf_item :: proc(mi: int) -> (y, h: f32, ok: bool) {
	for i in 0 ..< len(g_app.msg_scroller.items) {
		it := &g_app.msg_scroller.items[i]
		if it.msg_idx == mi do return it.y_doc, it.h_doc, true
	}
	return 0, 0, false
}

@(private = "file")
cf_max_off :: proc() -> f32 {
	return max(0.0, g_app.chat_scroll.content_h - g_app.last_chat_vp_h)
}

@(private = "file")
cf_at_bottom :: proc() -> bool {
	return abs(g_app.chat_scroll.offset - cf_max_off()) < 0.6
}

@(private = "file")
cf_at_end :: proc() -> bool {
	_, ok := g_app.chat_follow.mode.(Chat_End)
	return ok
}

@(private = "file")
cf_set_text :: proc(m: ^Store_Message, text: string) {
	delete(m.text)
	m.text = strings.clone(text)
}

@(private = "file")
cf_append_msg :: proc(th: ^Store_Thread, from_user: bool, text: string, atts: []string = nil) {
	m := Store_Message{from_user = from_user, model_id = strings.clone("claude-opus-5-5"), text = strings.clone(text)}
	for a in atts do append(&m.attachments, strings.clone(a))
	append(&th.messages, m)
	g_app.client.dirty_version += 1
}

@(test)
test_chat_follow_send_stream_and_read :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator() // app state lives across frames
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-follow-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_CHAT_FOLLOW_PNG", context.allocator)
	g_cf.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)cf_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-cf-0" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_cf.quads = diri_os_headless_quad_buf(&g_cf.qcap)
	cf_settle(30)
	th := cf_thread()
	if !testing.expect(t, th != nil, "fixture thread") do return
	testing.expectf(t, cf_max_off() > 800, "fixture overflows the viewport (max offset %.0f)", cf_max_off())
	testing.expect(t, cf_at_bottom(), "a chat opens at its end")
	cf_shot("01-opened-at-end")

	// 1. Send from far up a long message with attachments. The daemon echoes it a few frames
	//    later; until then nothing about the old thread may be taken as the target.
	cf_wheel(120, 12)
	testing.expect(t, !chat_following(&g_app.chat_follow) && !cf_at_bottom(), "scrolled up to read")
	cf_shot("02-scrolled-up")
	base := len(th.messages)
	chat_follow_on_send(&g_app, th.id, base)
	cf_frame()
	cf_frame()
	cf_append_msg(th, true, cf_long("Follow-up", 4), []string{"/w/parser/screenshot.png", "/w/parser/fixture.csv"})
	cf_append_msg(th, false, "")
	th.running = true
	cf_settle(4)
	uy, uh, uok := cf_item(base)
	vp_h := g_app.last_chat_vp_h
	off := g_app.chat_scroll.offset
	testing.expect(t, uok, "the sent message is laid out")
	testing.expectf(t, uy < off + vp_h && uy + uh > off, "the sent message is in view (y %.0f h %.0f, view %.0f..%.0f)", uy, uh, off, off + vp_h)
	testing.expect(t, cf_at_bottom(), "the end of the chat shows after send")
	py, _, _ := cf_item(base - 2) // the prompt before it: the rail lists prompts only
	testing.expectf(t, py + 1 < off || uy >= off, "the view is not parked on the previous message")
	cf_shot("03-after-send")

	// 2. Streaming while at the end follows it.
	for step in 1 ..= 6 {
		cf_set_text(&th.messages[len(th.messages) - 1], cf_long("Streaming", step))
		g_app.client.dirty_version += 1
		cf_frame()
		cf_frame()
		testing.expectf(t, cf_at_bottom(), "step %d: follows new output (off %.1f max %.1f)", step, g_app.chat_scroll.offset, cf_max_off())
	}
	cf_shot("04-streaming-follows")

	// 3. Scrolled up, output grows below and a reply above the view changes height: what the
	//    person reads stays at the same place on screen.
	cf_wheel(90, 8)
	testing.expect(t, !chat_following(&g_app.chat_follow), "reading above: not following")
	read_mi := -1
	read_screen: f32 = 0
	for i in 0 ..< len(g_app.msg_scroller.items) {
		it := &g_app.msg_scroller.items[i]
		s := it.y_doc - g_app.chat_scroll.offset
		if s >= 0 && s < g_app.last_chat_vp_h * 0.6 {
			read_mi = it.msg_idx
			read_screen = s
			break
		}
	}
	if !testing.expect(t, read_mi > 1, "a message starts inside the view") do return
	cf_shot("05-reading")
	for step in 7 ..= 10 {
		cf_set_text(&th.messages[len(th.messages) - 1], cf_long("Streaming", step))
		g_app.client.dirty_version += 1
		cf_frame()
	}
	cf_set_text(&th.messages[1], cf_long("Reply rewritten above", 6)) // well above the view
	g_app.client.dirty_version += 1
	cf_settle(3)
	ry, _, _ := cf_item(read_mi)
	testing.expectf(t, abs((ry - g_app.chat_scroll.offset) - read_screen) < 0.6, "reading position held: %.1f -> %.1f", read_screen, ry - g_app.chat_scroll.offset)
	testing.expect(t, !cf_at_bottom(), "not pulled to the end")
	cf_shot("06-reading-held")

	// 4. Back to the end: following resumes.
	cf_wheel(-400, 12)
	testing.expect(t, chat_following(&g_app.chat_follow), "at the end again: following")
	cf_set_text(&th.messages[len(th.messages) - 1], cf_long("Streaming", 13))
	g_app.client.dirty_version += 1
	cf_settle(2)
	testing.expect(t, cf_at_bottom(), "following resumes")
	cf_shot("07-following-again")

	// 5. A queued follow-up sent while reading above brings the end into view right away, before
	//    the message joins the thread.
	cf_wheel(120, 6)
	testing.expect(t, !cf_at_bottom(), "reading above again")
	chat_follow_on_send(&g_app, th.id, len(th.messages))
	cf_settle(2)
	testing.expect(t, cf_at_bottom(), "a queued send shows the end")
	cf_wheel(60, 2)
	testing.expect(t, !chat_following(&g_app.chat_follow), "scrolling up releases a pending send")

	// 6. Switching chats: each keeps its own place; back here restores the reading position.
	held := g_app.chat_scroll.offset
	other := -1
	here := g_app.active_agent
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-cf-1" do other = ai
	if !testing.expect(t, other >= 0, "second thread") do return
	select_agent(&g_app, other)
	cf_settle(3)
	testing.expect(t, cf_at_bottom(), "a chat never shown opens at its end")
	select_agent(&g_app, here)
	cf_settle(3)
	testing.expectf(t, abs(g_app.chat_scroll.offset - held) < 0.6, "reading position restored: %.1f -> %.1f", held, g_app.chat_scroll.offset)
	cf_settle(30)
	testing.expect(t, g_app.msg_scroller.jump_vis_sp.value > 0.99, "reading above: Jump to latest shows")
	cf_expect_reselect_still(t, "reading above")

	// 6b. Clicking never moves the chat: part-way up, and at the end; working or not.
	cf_expect_still(t, "working, reading above")
	cf_wheel(-400, 12)
	cf_settle(10)
	cf_expect_still(t, "working, at the end")
	cf_expect_reselect_still(t, "working, at the end")
	for step in 14 ..= 16 { // the reply streams in while its row is clicked again: the chat keeps following
		cf_set_text(&th.messages[len(th.messages) - 1], cf_long("Streaming", step))
		g_app.client.dirty_version += 1
		select_agent(&g_app, g_app.active_agent)
		cf_frame()
		cf_frame()
		testing.expectf(t, cf_at_bottom() && chat_following(&g_app.chat_follow), "step %d: clicked while streaming, still following (off %.1f max %.1f)", step, g_app.chat_scroll.offset, cf_max_off())
		testing.expectf(t, g_app.msg_scroller.rail_vis_sp.value > 0.99, "step %d: the rail stays (%.2f)", step, g_app.msg_scroller.rail_vis_sp.value)
	}
	cf_wheel(60, 3)
	th.running = false
	g_app.client.dirty_version += 1
	cf_settle(30)
	cf_expect_still(t, "reading above")
	cf_wheel(-400, 12)
	cf_settle(10)
	cf_expect_still(t, "at the end")
	testing.expect(t, cf_at_bottom() && chat_following(&g_app.chat_follow), "still following after clicks")

	// 6c. Opening a steps row at the end keeps the row under the pointer; closing it follows again.
	cf_wheel(-400, 12)
	{
		m := &th.messages[len(th.messages) - 1]
		for k in 0 ..< 9 do append(&m.steps, fmt.aprintf("Edited src/table_%d.odin", k)) // nine lines: a log worth folding (reads would fold to one line)
		cf_set_text(m, "Done.")
		g_app.client.dirty_version += 1
		cf_settle(10)
		hit :: proc() -> Rect { return g_app.steps_hits[g_app.steps_hit_count - 1].toggle_r }
		if testing.expect(t, g_app.steps_hit_count > 0 && cf_at_bottom(), "a steps row at the end") {
			r0 := hit()
			cf_click(r0.x + 40, r0.y + r0.h * 0.5)
			cf_settle(25) // it opens and closes over a quarter of a second
			r1 := hit()
			testing.expect(t, msg_steps_is_open(&th.messages[len(th.messages) - 1], false), "opened")
			testing.expectf(t, abs(r1.y - r0.y) < 0.6, "the row stays put when opened: %.1f -> %.1f", r0.y, r1.y)
			cf_shot("08-steps-opened")
			cf_click(r1.x + 40, r1.y + r1.h * 0.5)
			cf_settle(25) // it opens and closes over a quarter of a second
			r2 := hit()
			testing.expectf(t, abs(r2.y - r0.y) < 0.6, "and when closed: %.1f -> %.1f", r0.y, r2.y)
			testing.expect(t, cf_at_bottom() && chat_following(&g_app.chat_follow), "closed: at the end and following")
		}
	}

	// 6d. A long chat: the rail stays at its limit.
	for k in 0 ..< 60 {
		cf_append_msg(th, true, fmt.tprintf("Question %d: which rows does the parser drop?", k + 1))
		cf_append_msg(th, false, cf_long("Reply", 1 + k % 4))
	}
	cf_settle(30)
	testing.expect(t, len(g_app.msg_scroller.items) > 60, "every prompt is on the rail")
	testing.expect_value(t, g_app.msg_scroller.mark_count, MSG_RAIL_MARKS)
	cf_expect_reselect_still(t, "a long chat at its end")
	cf_wheel(700, 12)
	cf_settle(20)
	cf_shot("09-rail-long-chat")
	{
		rr := g_app.msg_scroller.rail_rect
		mv := [1]Event{Event{kind = .Mouse_Move, x = rr.x + 18, y = rr.y + rr.h * 0.4}}
		cf_frame(mv[:])
		cf_settle(40)
		cf_shot("10-rail-hover")
		mv[0].x = 600
		cf_frame(mv[:])
	}

	// 7. The first message of an instant-send chat: base 0, already in the thread.
	chat_follow_on_send(&g_app, th.id, 0)
	cf_settle(2)
	testing.expect(t, cf_at_bottom() && cf_at_end(), "a send whose message is present settles at the end")

	// 8. A tagged agent's reply at the end of the chat: the daemon's updates never move it.
	ci := store_find_thread(&g_app.client.state, "t-cf-1")
	if !testing.expect(t, ci >= 0, "the tagged agent's thread") do return
	child := &g_app.client.state.threads[ci]
	said := &child.messages[len(child.messages) - 1]
	cf_append_msg(th, true, "@Opus look at the table parser")
	cf_set_text(said, "")
	append(&said.steps, strings.clone("Run cd ~/fun; for r in parser"))
	group_post_block(th, child.id, "claude-opus-5-6", "You", "look at the table parser", 0)
	child.running = true
	cf_expect_update_still(t, th, "tagged agent at work")
	cf_shot("11-tagged-at-work")
	cf_set_text(said, cf_long("Tagged", 2))
	cf_expect_update_still(t, th, "tagged agent writing")
	child.running = false
	group_settle_block(&th.messages[len(th.messages) - 1], said.text, 3, "", []string{"Edited src/a.odin", "Edited src/b.odin"})
	cf_expect_update_still(t, th, "tagged agent done")

	// The main agent answers while the tagged one's reply stands under it.
	cf_append_msg(th, true, "And you?")
	cf_append_msg(th, false, "")
	th.running = true
	group_post_block(th, child.id, "claude-opus-5-6", "You", "And you?", 0)
	cf_set_text(said, "")
	child.running = true
	cf_expect_update_still(t, th, "both at work")
	cf_set_text(&th.messages[len(th.messages) - 2], cf_long("Main", 2))
	cf_expect_update_still(t, th, "main agent writing above")
	child.running = false
	group_settle_block(&th.messages[len(th.messages) - 1], cf_long("Tagged", 1), 3, "", []string{"Edited src/a.odin", "Edited src/b.odin"})
	cf_expect_update_still(t, th, "tagged agent done first")
	th.running = false
	cf_expect_update_still(t, th, "both done")
}

// What a daemon update and a switch of chats measure is what was drawn: the chat does not jump for a frame.
@(private = "file")
cf_expect_update_still :: proc(t: ^testing.T, th: ^Store_Thread, label: string) {
	g_app.client.dirty_version += 1
	cf_settle(60)
	testing.expectf(t, cf_at_bottom(), "%s: at the end", label)
	c, sa := &g_app.chat_h_cache, &g_app.chat_scroll
	theme := theme_current(&g_app)
	drawn := sa.content_h
	lay := chat_lay(c, c.laid_w, c.laid_sm, false, c.laid_inset)
	mi, h := chat_follow_tp_before(th)
	chat_follow_sync_live_h(th, &lay, sa, &theme, mi, h, true)
	testing.expectf(t, abs(sa.content_h - drawn) < 0.01, "%s: an update moved the chat by %.1f", label, sa.content_h - drawn)
	whole := measure_chat_content_height(&g_app, &g_app.agents[g_app.active_agent], th, c.laid_w, c.laid_sm, &theme, false, c.laid_inset)
	testing.expectf(t, abs(whole - drawn) < 0.01, "%s: measured %.1f away from what was drawn", label, whole - drawn)
	sa.content_h = drawn
	cf_settle(2)
}

// Presses and releases at each point, then lets the frames settle; the chat must not move.
@(private = "file")
cf_click :: proc(x, y: f32, hold := 1) -> (drawn_min, drawn_max: f32) {
	down := [1]Event{Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}
	mv := [1]Event{Event{kind = .Mouse_Move, x = x, y = y}}
	cf_frame(mv[:])
	drawn_min, drawn_max = g_app.words_wi.scroll_off, g_app.words_wi.scroll_off
	up := [1]Event{Event{kind = .Mouse_Up, x = x, y = y}}
	for i in 0 ..< hold + 3 {
		cf_frame(i == 0 ? down[:] : (i == hold + 1 ? up[:] : nil))
		drawn_min = min(drawn_min, g_app.words_wi.scroll_off) // the offset this frame was drawn at
		drawn_max = max(drawn_max, g_app.words_wi.scroll_off)
	}
	return
}

@(private = "file")
cf_expect_still :: proc(t: ^testing.T, label: string) {
	// across the chat: margins, the text, the bubbles, and both edges (held, as a slow click is)
	for x in ([?]f32{270, 420, 620, 690, 1000, 1200}) { // 762 is Jump to latest
		for y in ([?]f32{70, 150, 260, 380, 500, g_app.words_wi.clip_vp.y + g_app.words_wi.clip_vp.h - 6}) {
			if user_fold_hovered(x, y) do continue // "Show more" is meant to change the height (user_fold.odin)
			off, h := g_app.chat_scroll.offset, g_app.chat_scroll.content_h
			follow := chat_following(&g_app.chat_follow)
			lo, hi := cf_click(x, y, 8)
			if cgo_away(&g_app) { // on a reply's words: the box came to them (composer_go.odin). Put back, the chat is as it was.
				cgo_go(&g_app, {})
				cf_settle(5)
				testing.expectf(t, abs(g_app.chat_scroll.content_h - h) < 0.01, "%s: opened at %.0f,%.0f and closed, the height is %.1f, was %.1f", label, x, y, g_app.chat_scroll.content_h, h)
				testing.expectf(t, chat_following(&g_app.chat_follow) == follow, "%s: opened at %.0f,%.0f and closed, following: %v", label, x, y, !follow)
				if !follow do testing.expectf(t, abs(g_app.chat_scroll.offset - off) < 120, "%s: opened at %.0f,%.0f and closed, the chat went %.1f -> %.1f", label, x, y, off, g_app.chat_scroll.offset)
				else do testing.expectf(t, cf_at_bottom(), "%s: opened at %.0f,%.0f and closed, it is at its end", label, x, y)
				g_app.chat_scroll.offset = off
				cf_settle(2)
				continue
			}
			testing.expectf(t, hi - lo < 0.01, "%s: a click at %.0f,%.0f drew the chat between %.1f and %.1f", label, x, y, lo, hi)
			testing.expectf(t, abs(g_app.chat_scroll.offset - off) < 0.01, "%s: a click at %.0f,%.0f moved the chat %.1f -> %.1f", label, x, y, off, g_app.chat_scroll.offset)
			testing.expectf(t, abs(g_app.chat_scroll.content_h - h) < 0.01, "%s: a click at %.0f,%.0f changed the height %.1f -> %.1f", label, x, y, h, g_app.chat_scroll.content_h)
		}
	}
}

// The open chat selected again, as a click on its row does: the next frame draws it as before.
cf_expect_reselect_still :: proc(t: ^testing.T, label: string) {
	ms := &g_app.msg_scroller
	rail, jump, n, off := ms.rail_vis_sp.value, ms.jump_vis_sp.value, len(ms.items), g_app.chat_scroll.offset
	select_agent(&g_app, g_app.active_agent)
	cf_frame()
	testing.expectf(t, ms.rail_vis_sp.value > rail - 0.01 && ms.jump_vis_sp.value > jump - 0.01, "%s: the rail and Jump to latest faded in again (%.2f -> %.2f, %.2f -> %.2f)", label, rail, ms.rail_vis_sp.value, jump, ms.jump_vis_sp.value)
	testing.expectf(t, len(ms.items) == n, "%s: the rail lost prompts: %d -> %d", label, n, len(ms.items))
	testing.expectf(t, abs(g_app.chat_scroll.offset - off) < 0.01, "%s: the chat moved %.1f -> %.1f", label, off, g_app.chat_scroll.offset)
}

@(test)
test_chat_follow_wheel_rules :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.chat_scroll = Scroll_Area{offset = 1000, content_h = 1600}
	// 600 tall view: the end is offset 1000.
	app.chat_follow.mode = Chat_End{}
	app.chat_scroll.offset = 990
	chat_follow_on_wheel(app, Event{kind = .Scroll, dy = 10}, 600)
	testing.expect(t, !chat_following(&app.chat_follow), "any upward scroll releases at once (trackpad momentum never fights a pin)")
	app.chat_scroll.offset = 1000 - MSG_FOLLOW_THRESHOLD + 1
	chat_follow_on_wheel(app, Event{kind = .Scroll, dy = -4}, 600)
	testing.expect(t, chat_following(&app.chat_follow), "scrolling down to within the threshold follows")
	app.chat_follow.mode = Chat_Read{}
	app.chat_scroll.offset = 1000 - MSG_FOLLOW_THRESHOLD - 20
	chat_follow_on_wheel(app, Event{kind = .Scroll, dy = -4}, 600)
	testing.expect(t, !chat_following(&app.chat_follow), "farther up does not")
	testing.expect(t, MSG_FOLLOW_THRESHOLD >= 24 && MSG_FOLLOW_THRESHOLD <= 48, "about one line")
}
