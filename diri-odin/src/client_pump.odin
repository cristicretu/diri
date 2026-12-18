package diri

// Daemon stream between frames.
//
// The daemon socket used to wake a full frame (layout, draw list, Metal encode, present of the
// whole window) for every burst it delivered, up to ~66 a second, even when the only news was
// text streaming into a thread nobody was looking at. With two agents streaming in background
// threads the live app sat at 18.6 % CPU.
//
// Now the socket's read source runs app_daemon_pump on the main thread: it applies the lines to
// the client store (as the frame did) and asks for a frame only when something visible changed.
// Text streaming into a thread that isn't on screen changes nothing there; its sidebar row is
// redrawn when its state changes (the spinner runs in Core Animation).

import "base:runtime"
import "../sysport/posix"
import "core:strings"
import "core:testing"

app_daemon_pump :: proc "c" () -> bool {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if !daemon_client_connected(&g_app.client) do return true // the frame reconnects
	visible := false
	more := false
	_ = daemon_client_poll(&g_app.client, &visible, pump_thread_on_screen, DAEMON_PUMP_MAX_LINES, &more)
	if more {
		// Leave unread backlog for the next tick so macOS keyDown: events never queue behind a flood.
		diri_os_request_render_after(1)
	} else {
		diri_os_fd_watches_rearm() // socket drained: its next byte wakes us again
	}
	return visible
}

@(private = "file")
pump_thread_on_screen :: proc(tid: string) -> bool {
	app := &g_app
	if app.active_agent >= 0 && app.active_agent < app.agent_count && (agent_id(&app.agents[app.active_agent]) == tid || app_active_thread_id(app) == tid || group_shows_reply(app, app.active_agent, tid)) {
		app.pump_active_delta = true // the frame follows the bottom for it (main.odin)
	}
	return app_thread_on_screen(tid)
}

// Whether a thread's messages are on screen: the focused thread, any pane of its split, or a tagged
// agent whose reply is being written into one of those.
// Home and anything unexpected count as on screen.
app_thread_on_screen :: proc(tid: string) -> bool {
	app := &g_app
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return true
	if agent_id(&app.agents[app.active_agent]) == tid || app_active_thread_id(app) == tid || group_shows_reply(app, app.active_agent, tid) do return true
	si, _ := find_split_for_agent(app, app.active_agent)
	if si < 0 do return false
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if ai >= 0 && ai < app.agent_count && (agent_id(&app.agents[ai]) == tid || group_shows_reply(app, ai, tid)) do return true
	}
	return false
}

@(private = "file")
group_shows_reply :: proc(app: ^App_State, ai: int, tid: string) -> bool {
	live := app_store_thread_for_agent(app, ai)
	return live != nil && group_has_pending(live, tid) // group_chat_view.odin
}

@(test)
test_tagged_agent_text_draws_in_its_parent :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.agent_count = 1
	a := &app.agents[0]
	a.id_len = copy(a.id_buf[:], "parent")
	app.client.has_state = true
	append(&app.client.state.threads, Store_Thread{id = "parent"})
	defer delete(app.client.state.threads)
	pth := &app.client.state.threads[0]
	append(&pth.messages, Store_Message{})
	defer delete(pth.messages)
	pth.messages[0].mention.child_thread_id = "kid"
	testing.expect(t, !group_shows_reply(app, 0, "kid"), "its reply is done: the block's text is the parent's")
	pth.messages[0].mention.pending = true
	testing.expect(t, group_shows_reply(app, 0, "kid"), "streaming into the parent's block")
	testing.expect(t, !group_shows_reply(app, 0, "other"), "someone else")
}

@(test)
test_poll_flags_only_on_screen_changes :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	fds: [2]posix.FD
	testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
	defer posix.close(fds[1])
	diri_fd_set_blocking(i32(fds[0]), 0)
	c.fd = i32(fds[0])
	send :: proc(fd: posix.FD, s: string) {posix.write(fd, raw_data(s), uint(len(s)))}
	send(fds[1], `{"ev":"state","state":{"threads":[{"id":"shown","messages":[{"text":""},{"text":""}]},{"id":"hidden","messages":[{"text":""},{"text":""}]}]}}` + "\n")
	vis := false
	on_screen :: proc(tid: string) -> bool {return tid == "shown"}
	testing.expect(t, daemon_client_poll(&c, &vis, on_screen), "state applied")
	testing.expect(t, vis, "a new state is on screen")

	vis = false
	send(fds[1], `{"ev":"delta","thread_id":"hidden","msg_idx":1,"text":"a"}` + "\n" + `{"ev":"delta","thread_id":"hidden","msg_idx":1,"text":"b"}` + "\n")
	testing.expect(t, daemon_client_poll(&c, &vis, on_screen), "deltas applied")
	testing.expect(t, !vis, "text streaming into an off-screen thread draws nothing")
	th := &c.state.threads[store_find_thread(&c.state, "hidden")]
	testing.expect_value(t, th.messages[1].text, "ab")

	// A line split across reads is applied once it is complete.
	send(fds[1], `{"ev":"delta","thread_id":"shown","msg_idx":1,`)
	testing.expect(t, !daemon_client_poll(&c, &vis, on_screen), "half a line waits")
	send(fds[1], `"text":"x"}` + "\n")
	testing.expect(t, daemon_client_poll(&c, &vis, on_screen), "rest of the line")
	testing.expect(t, vis, "text streaming into the shown thread draws")
}

@(test)
test_fast_delta_and_amortized_append_parity :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)

	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"state","state":{"threads":[{"id":"t-stream","messages":[{"text":"hi"},{"text":""}]}]}}`))

	// 1. Plain ASCII deltas across multiple doubling reallocations (O(N) append).
	for _ in 0 ..< 120 {
		testing.expect(t, daemon_client_apply_line(&c, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"chunk-1234567890 "}`))
	}
	th := &c.state.threads[store_find_thread(&c.state, "t-stream")]
	testing.expect_value(t, len(th.messages[1].text), 120 * len("chunk-1234567890 "))

	// 2. Common JSON escapes handled on the fast path + \uXXXX fallback to json.parse.
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"line1\n\"quoted\"\\tab\t"}`))
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"\u0041\u0042"}`))
	tail := th.messages[1].text[120 * len("chunk-1234567890 "):]
	testing.expect_value(t, tail, "line1\n\"quoted\"\\tab\tAB")

	// 3. External overwrite of m.text invalidates stream_buf_ptr safely without use-after-free.
	delete(th.messages[1].text)
	th.messages[1].text = strings.clone("replaced:")
	testing.expect(t, daemon_client_apply_line(&c, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"ok"}`))
	testing.expect_value(t, th.messages[1].text, "replaced:ok")

	// 4. Text set some other way before every delta: the buffer is sized from the text, so it never
	// doubles a buffer it no longer has (that grew without bound and crashed on a long turn).
	for i in 0 ..< 64 {
		delete(th.messages[1].text)
		th.messages[1].text = strings.clone("step")
		testing.expect(t, daemon_client_apply_line(&c, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"!"}`))
	}
	testing.expect_value(t, th.messages[1].text, "step!")
	testing.expect(t, th.messages[1].stream_buf_cap <= 256)
}
