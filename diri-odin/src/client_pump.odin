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
// redrawn by the running spinner's own 20 Hz frames.

import "base:runtime"
import "core:sys/posix"
import "core:testing"

app_daemon_pump :: proc "c" () -> bool {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if !g_app.client.connected do return true // the frame reconnects
	visible := false
	_ = daemon_client_poll(&g_app.client, &visible, pump_thread_on_screen)
	diri_os_fd_watches_rearm() // socket drained: its next byte wakes us again
	return visible
}

@(private = "file")
pump_thread_on_screen :: proc(tid: string) -> bool {
	app := &g_app
	if app.active_agent >= 0 && app.active_agent < app.agent_count && (agent_id(&app.agents[app.active_agent]) == tid || app_active_thread_id(app) == tid) {
		app.pump_active_delta = true // the frame follows the bottom for it (main.odin)
	}
	return app_thread_on_screen(tid)
}

// Whether a thread's messages are on screen: the focused thread, or any pane of its split.
// Home and anything unexpected count as on screen.
app_thread_on_screen :: proc(tid: string) -> bool {
	app := &g_app
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return true
	if agent_id(&app.agents[app.active_agent]) == tid || app_active_thread_id(app) == tid do return true
	si, _ := find_split_for_agent(app, app.active_agent)
	if si < 0 do return false
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if ai >= 0 && ai < app.agent_count && agent_id(&app.agents[ai]) == tid do return true
	}
	return false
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
	c.fd, c.connected = i32(fds[0]), true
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
