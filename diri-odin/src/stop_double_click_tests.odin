#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// The rule alone: soon and close is a repeat; late, far, before the send or with no send is a Stop.
@(test)
test_stop_press_repeats_send_rule :: proc(t: ^testing.T) {
	last := Send_Press{at = 100, x = 500, y = 700}
	testing.expect(t, stop_press_repeats_send(last, 100.2, 500, 700))
	testing.expect(t, stop_press_repeats_send(last, 100.5, 506, 708), "10 px away, 500 ms on")
	testing.expect(t, !stop_press_repeats_send(last, 100.51, 500, 700), "later")
	testing.expect(t, !stop_press_repeats_send(last, 100.2, 512, 700), "aimed elsewhere")
	testing.expect(t, !stop_press_repeats_send(last, 99.9, 500, 700), "before the send")
	testing.expect(t, !stop_press_repeats_send({}, 0.2, 0, 0), "no send yet")
}

// A double-click on the round button while the agent works sends once and leaves the agent running;
// a later click on the same Stop, one aimed elsewhere on it, and Esc stop it at once.
@(test)
test_double_click_on_send_does_not_stop_the_agent :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	still, fixed := g_marks_still, g_marks_still_fixed
	g_home_send_tested, g_sling_tested, g_marks_still, g_marks_still_fixed = true, true, false, true
	g_xm = {held = true}
	defer {
		g_home_send_tested, g_sling_tested, g_marks_still, g_marks_still_fixed = false, false, still, fixed
		home_send_end()
		g_hs, g_sling, g_xm, g_send_press = {}, {}, {}, {}
		welcome_release()
	}
	home := wl_test_home("stop-dbl")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	g_app.onboarding_completed = true
	testing.expect(t, diri_os_headless_init(1, 1), "Metal headless")
	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	for fd in fds {
		flags := posix.fcntl(fd, .GETFL)
		posix.fcntl(fd, .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	}
	g_app.client.fd = i32(fds[1])
	g_app.client.has_state = true
	defer {
		g_app.client.fd = nil
		posix.close(fds[0])
		posix.close(fds[1])
	}

	Run :: struct {quads: [^]Quad, cap: i32, qc: i32, daemon: posix.FD, bg: [4]f32}
	r := Run{daemon = fds[0]}
	r.quads = diri_os_headless_quad_buf(&r.cap)
	frame :: proc(r: ^Run, evs: ..Event) {
		ime: [4]f32
		dark: bool
		_ = app_frame(raw_data(evs), i32(len(evs)), 1280, 800, 1.0 / 60, r.quads, r.cap, &r.qc, &r.bg, &dark, &ime)
	}
	// A press or release on the round button at `s` seconds, `d` from its centre.
	mouse :: proc(k: Event_Kind, s: f64, d: [2]f32 = {}) -> Event {
		return {kind = k, x = g_send_r.x + g_send_r.w * 0.5 + d.x, y = g_send_r.y + g_send_r.h * 0.5 + d.y, timestamp_s = 1000 + s}
	}
	type :: proc(r: ^Run, s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		frame(r, ev)
		frame(r)
	}
	// What the app asked the daemon since the last call: whether it asked to stop.
	stopped :: proc(r: ^Run) -> bool {
		buf: [8192]u8
		got := false
		for {
			n := posix.read(r.daemon, raw_data(buf[:]), len(buf))
			if n <= 0 do break
			if strings.contains(string(buf[:n]), `"op":"stop"`) do got = true
		}
		return got
	}
	// A chat whose agent is working, and a follow-up typed in its box.
	busy :: proc(r: ^Run) {
		home_send_end()
		g_sling, g_send_press = {}, {}
		start_new_chat_home(&g_app)
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		field_clear(&g_app.composer_field)
		for _ in 0 ..< 3 do frame(r)
		type(r, "fix the login")
		frame(r, Event{kind = .Key_Down, key = .Enter})
		for _ in 0 ..< 3 do frame(r)
		live := app_active_store_thread(&g_app)
		live.running = true
		type(r, "and the signup")
		for _ in 0 ..< 90 do frame(r) // the first send has landed
		_ = stopped(r)
	}
	draft :: proc() -> string {return field_str(&g_app.composer_field)}
	// DIRI_STOP_PNG=<dir>: the frames of the first double-click, for the pull request.
	png, has_png := os.lookup_env("DIRI_STOP_PNG", context.allocator)
	defer if has_png do delete(png)
	shot :: proc(r: ^Run, dir, name: string) {
		if len(dir) == 0 do return
		bg := r.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", dir, name), context.temp_allocator), r.qc, 1280, 800, &bg[0])
	}
	shots := has_png ? png : ""

	for still_motion in ([]bool{false, true}) { // sent when let go (the pull), or on the press (Reduce Motion)
		g_marks_still = still_motion
		busy(&r)
		dir := still_motion ? "" : shots
		shot(&r, dir, "1-draft")
		frame(&r, mouse(.Mouse_Down, 0))
		frame(&r, mouse(.Mouse_Up, 0.09, {3, 2}))
		testing.expect_value(t, draft(), "")
		frame(&r)
		shot(&r, dir, "2-sent")
		frame(&r, mouse(.Mouse_Down, 0.22, {2, -1}))
		shot(&r, dir, "3-second-press")
		frame(&r, mouse(.Mouse_Up, 0.30, {2, -1}))
		testing.expect(t, !stopped(&r), "the second click of a double-click is not a Stop")
		testing.expect(t, app_active_store_thread(&g_app).running)

		frame(&r, mouse(.Mouse_Down, 1.2))
		frame(&r, mouse(.Mouse_Up, 1.25))
		testing.expect(t, stopped(&r), "a later click stops")

		busy(&r)
		frame(&r, mouse(.Mouse_Down, 0), mouse(.Mouse_Up, 0.08))
		frame(&r, mouse(.Mouse_Down, 0.2, {0, 14}))
		frame(&r, mouse(.Mouse_Up, 0.25, {0, 14}))
		testing.expect(t, stopped(&r), "a press aimed elsewhere on Stop stops")

		busy(&r)
		frame(&r, mouse(.Mouse_Down, 0), mouse(.Mouse_Up, 0.08))
		frame(&r, Event{kind = .Key_Down, key = .Escape, timestamp_s = 1000.1})
		testing.expect(t, stopped(&r), "Esc right after a send stops")
	}
	g_marks_still = false
}
