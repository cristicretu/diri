#+build darwin
package diri

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

@(test)
home_send_test_takes_only_the_first_message_of_its_session :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_hs is shared with home_send_test_run
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_hs = {}
	defer g_hs = {}
	testing.expect(t, !home_send_take_bubble("a", 0, "hi", {}, 0, 0, 100, 14.5, 20), "nothing on its way")
	g_hs.on = true
	copy(g_hs.tid_buf[:], "a")
	g_hs.tid_len = 1
	testing.expect(t, !home_send_take_bubble("b", 0, "hi", {}, 0, 0, 100, 14.5, 20), "another session")
	testing.expect(t, !home_send_take_bubble("a", 2, "hi", {}, 0, 0, 100, 14.5, 20), "a later message")
	testing.expect(t, home_send_take_bubble("a", 0, "hi", {}, 0, 0, 100, 14.5, 20))
	g_hs.t = HS_DUR
	testing.expect(t, !home_send_take_bubble("a", 0, "hi", {}, 0, 0, 100, 14.5, 20), "landed: the bubble draws itself")
}

@(test)
home_send_test_follow_up_takes_its_own_bubble :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_hs is shared with home_send_test_run
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_hs = {}
	g_home_send_tested = true
	defer {
		home_send_end()
		g_hs = {}
		g_home_send_tested = false
	}
	g_hs.rec_text = {10, 700, 400, 20}
	home_send_follow_start("a", "and now", 4)
	testing.expect(t, home_send_playing() && g_hs.follow)
	testing.expect(t, !home_send_take_bubble("a", 0, "and now", {}, 0, 0, 100, 14.5, 20), "an older message with the same words")
	testing.expect(t, !home_send_take_bubble("a", 4, "something else", {}, 0, 0, 100, 14.5, 20), "not this prompt")
	testing.expect(t, !home_send_take_bubble("b", 4, "and now", {}, 0, 0, 100, 14.5, 20), "another session")
	testing.expect(t, home_send_take_bubble("a", 5, "and now", {}, 0, 0, 100, 14.5, 20))
	home_send_end()
	testing.expect(t, g_hs.prompt == "" && !g_hs.follow)
}

// Typing on the home, Enter, the move, the conversation: through app_frame, as the window drives it.
@(test)
home_send_test_run :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	g_home_send_tested = true
	defer {
		g_home_send_tested = false
		home_send_end()
		g_hs = {}
		welcome_release()
	}
	home := wl_test_home("home-send")
	defer { wl_remove_tree(home); delete(home) }
	wl_test_app(home)
	g_app.onboarding_completed = true
	testing.expect(t, diri_os_headless_init(1, 1), "Metal headless")
	// A daemon that takes the prompt and doesn't answer: the session opens as it does at Enter.
	fds: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &fds) == .OK)
	flags := posix.fcntl(fds[1], .GETFL)
	posix.fcntl(fds[1], .SETFL, flags | i32(posix.O_Flags{.NONBLOCK}))
	g_app.client.fd = i32(fds[1])
	g_app.client.connected = true
	g_app.client.has_state = true
	defer {
		g_app.client.connected = false
		g_app.client.fd = -1
		posix.close(fds[0])
		posix.close(fds[1])
	}

	Run :: struct {quads: [^]Quad, cap: i32, qc: i32}
	r: Run
	r.quads = diri_os_headless_quad_buf(&r.cap)
	frame :: proc(r: ^Run, evs: []Event = nil) -> (streaks: int) {
		bg, ime: [4]f32
		dark: bool
		_ = app_frame(raw_data(evs), i32(len(evs)), 1280, 800, 1.0 / 60, r.quads, r.cap, &r.qc, &bg, &dark, &ime)
		for q in r.quads[:r.qc] do if q.kind == 15 do streaks += 1
		return
	}

	haptic_test_begin()
	defer haptic_test_end()
	for reduce in ([]bool{false, true}) {
		start_new_chat_home(&g_app)
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		for _ in 0 ..< 3 do frame(&r)
		ev := Event{kind = .Text, text_len = 13}
		copy(ev.text[:], "fix the login")
		frame(&r, {ev})
		testing.expect_value(t, frame(&r), 0) // at rest: nothing moving
		testing.expect(t, g_hs.rec, "the home is noted")

		frame(&r, {Event{kind = .Key_Down, key = .Enter}})
		testing.expect(t, home_send_playing(), "the prompt is on its way")
		testing.expect(t, g_app.active_agent >= 0, "the conversation is open at once")
		testing.expect_value(t, field_str(&g_app.composer_field), "")
		testing.expect(t, len(g_hs.ghost) > 0, "the home's picture, as quads")
		testing.expect(t, g_hs.found, "it knows where it lands")
		g_hs.reduce = reduce
		streaks, n := 0, 0
		for home_send_playing() && n < 60 {
			streaks += frame(&r)
			n += 1
		}
		testing.expect(t, n < 30, "a short move")
		testing.expect(t, g_hs.ghost == nil, "the home's picture is let go")
		if reduce {
			testing.expect_value(t, streaks, 0) // Reduce Motion: a fade, no smear
		} else {
			testing.expect(t, streaks > 0, "the letters smear while moving")
		}
		testing.expect_value(t, frame(&r), 0) // landed: plain text again
		testing.expect_value(t, len(g_haptic_taps), 0) // sent with Enter: nothing on the trackpad
	}

	// Sent with the pointer (the send button's click is being handled): one tap, on the frame the
	// prompt comes to rest in its bubble.
	for reduce in ([]bool{false, true}) {
		clear(&g_haptic_taps)
		start_new_chat_home(&g_app)
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		for _ in 0 ..< 3 do frame(&r)
		ev := Event{kind = .Text, text_len = 13}
		copy(ev.text[:], "fix the login")
		frame(&r, {ev})
		frame(&r)
		g_haptic_pointer = true
		submit_prompt(&g_app, field_str(&g_app.composer_field))
		g_haptic_pointer = false
		testing.expect(t, home_send_playing(), "the prompt is on its way")
		g_hs.reduce = reduce
		g_haptic_frame = 0
		at_t: f32 = -1
		for home_send_playing() && g_haptic_frame < 60 {
			g_haptic_frame += 1
			before := g_hs.t
			frame(&r)
			if len(g_haptic_taps) == 1 && at_t < 0 do at_t = before
		}
		if reduce {
			testing.expect_value(t, len(g_haptic_taps), 0) // Reduce Motion: no moment, no tap
			continue
		}
		testing.expect_value(t, len(g_haptic_taps), 1)
		testing.expect_value(t, g_haptic_taps[0].h, Haptic.Generic)
		// Its ease-out leaves the last stretch sub-point: it rests before the move's clock runs out.
		testing.expect(t, at_t > HS_DUR * 0.5 && at_t < HS_DUR, "at rest in its bubble, not at the start or after")
		for _ in 0 ..< 10 do frame(&r)
		testing.expect_value(t, len(g_haptic_taps), 1) // once
	}

	// A follow-up in the open conversation moves from the composer to its own bubble once the
	// daemon has it in the thread.
	{
		live := app_active_store_thread(&g_app)
		testing.expect(t, live != nil, "the conversation is open")
		live.running = false // its turn ended
		base := len(live.messages)
		ev := Event{kind = .Text, text_len = 14}
		copy(ev.text[:], "and the signup")
		frame(&r, {ev})
		frame(&r)
		frame(&r, {Event{kind = .Key_Down, key = .Enter}})
		testing.expect(t, home_send_playing() && g_hs.follow, "the follow-up is on its way")
		testing.expect(t, g_hs.ghost == nil, "no home to fade")
		testing.expect_value(t, frame(&r), 0) // waiting for the daemon: nothing drawn for it
		testing.expect(t, !g_hs.found && g_hs.t == 0)
		live = app_active_store_thread(&g_app)
		live.running = false
		append(&live.messages, Store_Message{from_user = true, text = strings.clone("and the signup")})
		testing.expect(t, len(live.messages) == base + 1)
		streaks, n := 0, 0
		for home_send_playing() && n < 60 {
			streaks += frame(&r)
			n += 1
		}
		testing.expect(t, g_hs.found || !home_send_playing(), "it found its bubble")
		testing.expect(t, n < 30, "a short move")
		testing.expect(t, streaks > 0, "the letters smear while moving")
		testing.expect_value(t, frame(&r), 0)

		// One the daemon never echoes lets go by itself.
		home_send_follow_start(live.id, "never echoed", len(live.messages))
		n = 0
		for home_send_playing() && n < 120 {
			frame(&r)
			n += 1
		}
		testing.expect(t, !home_send_playing(), "gives up")
	}

	// Leaving the conversation mid-move lets it go.
	start_new_chat_home(&g_app)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	for _ in 0 ..< 3 do frame(&r)
	ev := Event{kind = .Text, text_len = 2}
	copy(ev.text[:], "hi")
	frame(&r, {ev})
	frame(&r)
	frame(&r, {Event{kind = .Key_Down, key = .Enter}})
	testing.expect(t, home_send_playing())
	start_new_chat_home(&g_app)
	frame(&r)
	testing.expect(t, !home_send_playing(), "gone with its conversation")
	testing.expect(t, g_hs.ghost == nil)
}
