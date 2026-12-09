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

// Rail item for message mi (document y and height), recorded by the last frame.
@(private = "file")
cf_item :: proc(mi: int) -> (y, h: f32, ok: bool) {
	for i in 0 ..< g_app.msg_scroller.item_count {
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
	saved, _ := os.lookup_env("HOME", context.temp_allocator)
	defer os.set_env("HOME", saved)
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
	testing.expect(t, !g_app.follow_chat_bottom && !cf_at_bottom(), "scrolled up to read")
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
	py, _, _ := cf_item(base - 1)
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
	testing.expect(t, !g_app.follow_chat_bottom, "reading above: not following")
	read_mi := -1
	read_screen: f32 = 0
	for i in 0 ..< g_app.msg_scroller.item_count {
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
	testing.expect(t, g_app.follow_chat_bottom, "at the end again: following")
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
	testing.expect(t, !g_app.follow_chat_bottom && !g_app.chat_follow.send_active, "scrolling up releases a pending send")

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

	// 7. The first message of an instant-send chat: base 0, already in the thread.
	chat_follow_on_send(&g_app, th.id, 0)
	cf_settle(2)
	testing.expect(t, cf_at_bottom() && !g_app.chat_follow.send_active, "a send whose message is present settles at the end")
}

@(test)
test_chat_follow_wheel_rules :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.chat_scroll = Scroll_Area{offset = 1000, content_h = 1600}
	// 600 tall view: the end is offset 1000.
	app.follow_chat_bottom = true
	app.chat_scroll.offset = 990
	chat_follow_on_wheel(app, 10, 600)
	testing.expect(t, !app.follow_chat_bottom, "any upward scroll releases at once (trackpad momentum never fights a pin)")
	app.chat_scroll.offset = 1000 - MSG_FOLLOW_THRESHOLD + 1
	chat_follow_on_wheel(app, -4, 600)
	testing.expect(t, app.follow_chat_bottom, "scrolling down to within the threshold follows")
	app.follow_chat_bottom = false
	app.chat_scroll.offset = 1000 - MSG_FOLLOW_THRESHOLD - 20
	chat_follow_on_wheel(app, -4, 600)
	testing.expect(t, !app.follow_chat_bottom, "farther up does not")
	testing.expect(t, MSG_FOLLOW_THRESHOLD >= 24 && MSG_FOLLOW_THRESHOLD <= 48, "about one line")
}
