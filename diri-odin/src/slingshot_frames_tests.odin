#+build darwin
package diri

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// The send button pressed, pulled, let go and taken back, through app_frame.
@(test)
sling_test_frames :: proc(t: ^testing.T) {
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
		g_hs, g_sling, g_xm = {}, {}, {}
		welcome_release()
	}
	home := wl_test_home("slingshot")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	g_app.onboarding_completed = true
	testing.expect(t, diri_os_headless_init(1, 1), "Metal headless")
	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	flags := posix.fcntl(fds[1], .GETFL)
	posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	g_app.client.fd = i32(fds[1])
	g_app.client.has_state = true
	defer {
		g_app.client.fd = nil
		posix.close(fds[0])
		posix.close(fds[1])
	}

	Run :: struct {quads: [^]Quad, cap: i32, qc: i32}
	r: Run
	r.quads = diri_os_headless_quad_buf(&r.cap)
	frame :: proc(r: ^Run, evs: ..Event) {
		bg, ime: [4]f32
		dark: bool
		g_haptic_frame += 1
		_ = app_frame(raw_data(evs), i32(len(evs)), 1280, 800, 1.0 / 60, r.quads, r.cap, &r.qc, &bg, &dark, &ime)
	}
	mouse :: proc(k: Event_Kind, d: [2]f32 = {}) -> Event {
		return {kind = k, x = g_send_r.x + g_send_r.w * 0.5 + d.x, y = g_send_r.y + g_send_r.h * 0.5 + d.y}
	}
	type :: proc(r: ^Run, s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		frame(r, ev)
		frame(r)
	}
	fresh :: proc(r: ^Run) {
		home_send_end()
		g_sling = {}
		start_new_chat_home(&g_app)
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		field_clear(&g_app.composer_field)
		for _ in 0 ..< 3 do frame(r)
		type(r, "fix the login")
		clear(&g_haptic_taps)
	}
	draft :: proc() -> string {return field_str(&g_app.composer_field)}
	asks :: proc() -> bool { // whether the pull itself wants another frame
		q: [64]Quad
		dl := Draw_List{quads = raw_data(q[:]), cap = len(q)}
		th := theme_current(&g_app)
		return sling_draw(&dl, &th, 0)
	}
	haptic_test_begin()
	defer haptic_test_end()

	// A click: held back until it is let go, then the plain send, even if the hand slipped a little.
	for slip in ([][2]f32{{}, {5, 4}, {14, 0}}) {
		fresh(&r)
		frame(&r, mouse(.Mouse_Down))
		testing.expect_value(t, draft(), "fix the login")
		testing.expect(t, g_sling.phase == .Press && !asks() && !sling_button_away())
		at := mouse(.Mouse_Up, slip)
		frame(&r, at)
		testing.expect(t, draft() == "" && g_app.active_agent >= 0 && home_send_playing())
		testing.expect(t, !g_hs.sling.on, "the plain move")
		testing.expect(t, !g_app.mouse_down)
	}
	// Down and up in the same frame.
	fresh(&r)
	frame(&r, mouse(.Mouse_Down), mouse(.Mouse_Up))
	testing.expect(t, draft() == "" && home_send_playing() && !g_hs.sling.on)

	// Enter while the button is held sends once, and letting go then does nothing.
	fresh(&r)
	frame(&r, mouse(.Mouse_Down))
	frame(&r, Event{kind = .Key_Down, key = .Enter})
	testing.expect(t, draft() == "" && g_sling.phase == .Idle)
	sent := g_app.agent_count
	frame(&r, mouse(.Mouse_Up))
	testing.expect_value(t, g_app.agent_count, sent)
	live := app_active_store_thread(&g_app)
	testing.expect(t, live != nil && live.running, "and doesn't stop it")

	// Pulled, held, launched.
	fresh(&r)
	frame(&r, mouse(.Mouse_Down))
	for i in 1 ..= 20 do frame(&r, mouse(.Mouse_Move, {-10, 6} * f32(i)))
	testing.expect(t, sling_pulling() && g_sling.armed && sling_button_away())
	testing.expect_value(t, draft(), "fix the login")
	testing.expect(t, len(g_haptic_taps) == 3, "one tick for each step")
	for tp in g_haptic_taps do testing.expect_value(t, tp.h, Haptic.Alignment)
	off := g_sling.off
	for _ in 0 ..< 30 do frame(&r)
	testing.expect(t, g_sling.off == off && !asks(), "held still, nothing asks for a frame")
	testing.expect_value(t, len(g_haptic_taps), 3)
	clear(&g_haptic_taps)
	frame(&r, mouse(.Mouse_Up, {-200, 120}))
	testing.expect(t, draft() == "" && g_app.active_agent >= 0, "sent on the frame it was let go")
	testing.expect(t, g_hs.sling.on && !g_sling.next.on && asks())
	hits := g_hs.sling.leg_n - 1
	testing.expect(t, hits >= 1)
	n := 0
	for home_send_playing() && n < 120 {
		frame(&r)
		n += 1
		if g_hs.on do testing.expect(t, g_hs.now.x >= -1 && g_hs.now.x + g_hs.now.w <= 1281 && g_hs.now.y >= -1 && g_hs.now.y + g_hs.now.h <= 801, "it stays in the window")
	}
	testing.expect(t, n > 20 && n < 70)
	testing.expect_value(t, len(g_haptic_taps), hits + 1) // each wall, then home
	testing.expect(t, abs(g_hs.now.x - g_hs.br.x) < 1 && abs(g_hs.now.w - g_hs.br.w) < 1, "at rest where its bubble is")
	for _ in 0 ..< 30 do frame(&r)
	testing.expect(t, g_sling.phase == .Idle && !asks() && !home_send_playing(), "and nothing is left running")

	// A follow-up that waits for a busy agent is in the air before the daemon shows it.
	live = app_active_store_thread(&g_app)
	live.running = true
	type(&r, "and the signup")
	frame(&r, mouse(.Mouse_Down))
	frame(&r, mouse(.Mouse_Move, {-140, 60}))
	frame(&r, mouse(.Mouse_Up, {-140, 60}))
	testing.expect(t, g_hs.follow && g_hs.sling.on && draft() == "")
	for _ in 0 ..< 4 do frame(&r)
	testing.expect(t, g_hs.t > 0.05 && !g_hs.found)
	live = app_active_store_thread(&g_app)
	live.running = false
	append(&live.messages, Store_Message{from_user = true, text = strings.clone("and the signup")})
	frame(&r)
	testing.expect(t, g_hs.found && g_hs.sling.seen)
	for n = 0; home_send_playing() && n < 120; n += 1 do frame(&r)
	testing.expect(t, n < 70)
	// One the daemon never shows lets go by itself.
	live = app_active_store_thread(&g_app)
	live.running = false
	type(&r, "never echoed")
	frame(&r, mouse(.Mouse_Down))
	frame(&r, mouse(.Mouse_Move, {-140, 60}))
	frame(&r, mouse(.Mouse_Up, {-140, 60}))
	for n = 0; home_send_playing() && n < 200; n += 1 do frame(&r)
	testing.expect(t, n < 120, "gives up")

	// Brought back to its place, or Esc: nothing is sent, and the button is back.
	for esc in ([]bool{false, true}) {
		fresh(&r)
		frame(&r, mouse(.Mouse_Down))
		frame(&r, mouse(.Mouse_Move, {-120, 40}))
		testing.expect(t, g_sling.armed)
		if esc {
			frame(&r, Event{kind = .Key_Down, key = .Escape})
		} else {
			frame(&r, mouse(.Mouse_Move, {-4, 2}))
			testing.expect(t, !g_sling.armed)
		}
		frame(&r, mouse(.Mouse_Up, esc ? [2]f32{-120, 40} : {-4, 2}))
		for _ in 0 ..< 40 do frame(&r)
		testing.expect_value(t, draft(), "fix the login")
		testing.expect(t, g_app.active_agent < 0 && !home_send_playing())
		testing.expect(t, g_sling.phase == .Idle && !sling_button_away() && !asks())
	}
	// Esc before it has moved takes the press back too.
	fresh(&r)
	frame(&r, mouse(.Mouse_Down))
	frame(&r, Event{kind = .Key_Down, key = .Escape})
	frame(&r, mouse(.Mouse_Up))
	testing.expect_value(t, draft(), "fix the login")

	// Reduce Motion: the press sends, as it always has, and nothing can be pulled.
	fresh(&r)
	g_marks_still = true
	frame(&r, mouse(.Mouse_Down))
	testing.expect(t, draft() == "" && g_sling.phase == .Idle && !g_hs.sling.on)
	frame(&r, mouse(.Mouse_Move, {-120, 40}))
	testing.expect(t, !sling_pulling())
	frame(&r, mouse(.Mouse_Up, {-120, 40}))
	g_marks_still = false

	// Nothing to send: nothing to pull.
	fresh(&r)
	field_clear(&g_app.composer_field)
	frame(&r, mouse(.Mouse_Down))
	frame(&r, mouse(.Mouse_Move, {-120, 40}))
	testing.expect(t, g_sling.phase == .Idle)
	frame(&r, mouse(.Mouse_Up, {-120, 40}))
}
