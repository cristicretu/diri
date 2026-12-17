package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Opens a long chat whose older messages are still with the daemon, through the real app_frame.
@(test)
test_chat_opens_at_its_end_and_holds_still_while_older_messages_arrive :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-open-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	d: Daemon
	store_state_init(&d.state)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	N :: 160
	d.state.prefs.onboarding_completed = true
	append(&d.state.groups, Store_Group{name = strings.clone("parser"), path = strings.clone(home)})
	for id in ([]string{"o-long", "o-short"}) {
		th := Store_Thread{id = strings.clone(id), title = strings.clone(id), cwd = strings.clone(home), model_id = strings.clone("claude-opus-5-5"), last_provider = strings.clone("claude"), updated_at = 1, live_from = -1, steer_ok = true}
		for i in 0 ..< (id == "o-long" ? N : 2) {
			m := Store_Message{from_user = i % 2 == 0, model_id = strings.clone("claude-opus-5-5")}
			m.text = i % 2 == 0 ? fmt.aprintf("Question %d about the parser", i) : fmt.aprintf("## Answer %d\n\n%s\n\n- one\n- two with `code`\n\n```odin\nx := %d\n```", i, strings.repeat("The reader waits for more input when a line ends early. ", 3 + i % 7, context.temp_allocator), i)
			append(&th.messages, m)
		}
		append(&d.state.threads, th)
	}
	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	live :: proc() -> ^Store_Thread {return &g_app.client.state.threads[store_find_thread(&g_app.client.state, "o-long")]}
	testing.expect(t, live().load_from > N / 2, "most of it is still with the daemon")

	frame :: proc() -> f64 {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		at := time.tick_now()
		_ = app_frame(nil, 0, 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
		return time.duration_milliseconds(time.tick_since(at))
	}
	page :: proc(d: ^Daemon) -> bool {
		if live().load_from == 0 do return false
		return daemon_client_apply_line(&g_app.client, daemon_history_line(d, "o-long", live().load_from))
	}
	at_end :: proc() -> bool {return abs(g_app.chat_scroll.offset - max(0, g_app.chat_scroll.content_h - g_app.last_chat_vp_h)) < 0.6}
	// Where a question is on screen.
	screen_y :: proc(mi: int) -> f32 {
		for i in 0 ..< len(g_app.msg_scroller.items) do if g_app.msg_scroller.items[i].msg_idx == mi do return g_app.msg_scroller.items[i].y_doc - g_app.chat_scroll.offset
		return -1e9
	}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "o-long"))
	_ = frame()
	testing.expect(t, at_end() && g_app.chat_scroll.content_h > g_app.last_chat_vp_h, "the first frame shows the end")
	first_h := g_app.chat_scroll.content_h
	for _ in 0 ..< 10 do _ = frame()
	testing.expect(t, at_end(), "still at the end")

	// Reading a little above the end while the rest arrives: nothing on screen moves.
	ev := [1]Event{Event{kind = .Scroll, x = 760, y = 320, dy = 60}}
	for _ in 0 ..< 5 {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		_ = app_frame(raw_data(ev[:]), 1, 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	_ = frame()
	_ = frame()
	testing.expect(t, !chat_following(&g_app.chat_follow), "scrolled up")
	look := N - 4
	y0 := screen_y(look)
	testing.expect(t, y0 > -1e8, "the question is laid out")
	moved := f32(0)
	for _ in 0 ..< 400 {
		more := page(&d)
		_ = frame()
		moved = max(moved, abs(screen_y(look) - y0))
		if !more && !chat_open_more(live()) do break
	}
	_ = frame() // the rail lists what the frame before laid out
	testing.expect(t, live().load_from == 0 && !chat_open_more(live()), "all of it is laid out")
	testing.expectf(t, moved < 0.6, "what is on screen stayed put (moved %.1f)", moved)
	testing.expectf(t, g_app.chat_scroll.content_h > first_h * 4, "the chat is whole (%.0f, was %.0f)", g_app.chat_scroll.content_h, first_h)
	testing.expect(t, screen_y(0) > -1e8, "its first question is on the rail")

	// Left while reading: back at the same place. Left at the end: back at the end.
	off := g_app.chat_scroll.offset
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "o-short"))
	_ = frame()
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "o-long"))
	_ = frame()
	testing.expectf(t, abs(g_app.chat_scroll.offset - off) < 0.6, "same place after a visit elsewhere (%.1f, was %.1f)", g_app.chat_scroll.offset, off)
	g_app.chat_follow.mode = Chat_End{}
	_ = frame()
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "o-short"))
	_ = frame()
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "o-long"))
	_ = frame()
	testing.expect(t, at_end(), "back at the end")
	for _ in 0 ..< 60 do _ = frame()
	testing.expect(t, at_end() && !chat_open_more(live()), "still there once it is whole")
}

// Whatever the messages are made of, the first frame of a chat covers its view, at any window size, and
// the heights it was placed with are the ones it is drawn with.
@(test)
test_chat_first_frame_covers_the_view :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chat-cover-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	d: Daemon
	store_state_init(&d.state)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	// Each of these takes far less room than its text is long.
	KINDS :: [5]string{"c-folded", "c-joined", "c-short", "c-empty", "c-mixed"}
	d.state.prefs.onboarding_completed = true
	append(&d.state.groups, Store_Group{name = strings.clone("parser"), path = strings.clone(home)})
	for id, k in KINDS {
		th := Store_Thread{id = strings.clone(id), title = strings.clone(id), cwd = strings.clone(home), model_id = strings.clone("claude-opus-5-5"), last_provider = strings.clone("claude"), updated_at = 1, live_from = -1, steer_ok = true}
		for i in 0 ..< 300 {
			m := Store_Message{from_user = i % 2 == 0, model_id = strings.clone("claude-opus-5-5")}
			kind := k < 4 ? k : i / 2 % 4
			switch kind {
			case 0: // a question long enough to be shown folded, and a short answer
				m.text = strings.clone(m.from_user ? strings.repeat("a pasted line of a log\n", 400, context.temp_allocator) : "Done.")
			case 1: // single newlines, which Markdown joins into one paragraph
				m.text = strings.clone(m.from_user ? "Go on" : strings.repeat("word\n", 120, context.temp_allocator))
			case 2: m.text = strings.clone(m.from_user ? "ok" : "Yes.")
			case 3: m.text = strings.clone(m.from_user ? "ok" : "")
			}
			append(&th.messages, m)
		}
		append(&d.state.threads, th)
	}
	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = nil))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false

	frame :: proc(w, h: f32) {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, w, h, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	for size in ([3][2]f32{{900, 600}, {1600, 1000}, {3000, 2880}}) do for id in KINDS {
		chat_open_reset(id)
		ai := find_agent_idx_by_id(&g_app, id)
		g_app.agents[ai].has_saved_scroll = false
		g_app.active_agent = -1
		select_agent(&g_app, ai)
		sc := &g_app.chat_scroll
		frame(size.x, size.y)
		vp := g_app.last_chat_vp_h
		live := &g_app.client.state.threads[store_find_thread(&g_app.client.state, id)]
		testing.expectf(t, sc.content_h >= vp && sc.offset >= 0 && abs(sc.offset - (sc.content_h - vp)) < 0.6, "%s at %v: %.0f laid out for a view of %.0f, offset %.1f", id, size, sc.content_h, vp, sc.offset)
		top := chat_from(live)
		// Its lower bound is one: no message is shorter.
		for mi in max(top, 260) ..< len(live.messages) {
			e := g_app.chat_h_cache.entries[mi]
			if e.total_h > 0 do testing.expectf(t, e.total_h >= chat_open_min_h(live, mi), "%s: message %d is %.1f tall", id, mi, e.total_h)
		}
		// Measured again from nothing, the chat is as tall as it was drawn.
		for _ in 0 ..< 400 {
			frame(size.x, size.y)
			if !chat_open_more(live) do break
		}
		frame(size.x, size.y)
		th := theme_build(.Neutral, true, false)
		lines: [1]string
		got := measure_chat_content_height(&g_app, &g_app.agents[ai], live, g_app.chat_h_cache.laid_w, g_app.chat_h_cache.laid_sm, &th, false, lines[:], g_app.reply_inset)
		testing.expectf(t, abs(got - sc.content_h) < 0.6, "%s at %v: measured %.1f, drawn %.1f", id, size, got, sc.content_h)
	}
}
