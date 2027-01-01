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
	g_app.client.has_state = true
	defer {
		g_app.client.fd = nil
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

	// A follow-up in the open conversation moves from the composer to its own bubble, which is there at
	// once (send_echo.odin): this daemon never answers.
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
		live = app_active_store_thread(&g_app)
		testing.expect(t, len(live.messages) == base + 2 && live.messages[base].text == "and the signup", "in the chat in the frame it was sent")
		streaks, n := frame(&r), 0
		testing.expect(t, g_hs.found && g_hs.t > 0, "and moving there in the next")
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

	// Only what is sent from the home counts towards a surprise, or can be one (surprise.odin).
	{
		still, fixed := g_marks_still, g_marks_still_fixed
		held := g_xm // a line each: together they take minutes to compile (swap_big.odin)
		sur := g_sur
		g_marks_still, g_marks_still_fixed = false, true
		g_xm = {held = true} // not the snow week
		g_sur = {seed = 1, rolled = true, wait = 5}
		defer {
			sur_end()
			g_marks_still, g_marks_still_fixed = still, fixed
			g_xm = held
			g_sur = sur
		}
		for home, i in ([]bool{false, true, false}) {
			if home do start_new_chat_home(&g_app)
			else do app_active_store_thread(&g_app).running = false
			g_app.beh.focused_id = ID_COMPOSER_INPUT
			for _ in 0 ..< 3 do frame(&r)
			ev := Event{kind = .Text, text_len = 5}
			copy(ev.text[:], "again")
			ev.text[4] = u8('a' + i)
			frame(&r, {ev})
			frame(&r)
			frame(&r, {Event{kind = .Key_Down, key = .Enter}})
			testing.expect(t, home_send_playing() && g_hs.follow != home, "on its way")
			for n := 0; home_send_playing() && n < 60; n += 1 do frame(&r)
			testing.expect_value(t, g_sur.wait, i == 0 ? 5 : 4)
		}

		// The switch in Settings: off, and a new chat's first message has nothing to do with them; and on again.
		tab, at := g_app.settings_tab, g_app.settings_scroll.offset
		defer g_app.settings_tab, g_app.settings_scroll.offset = tab, at
		for off in ([]bool{true, false}) {
			g_app.settings_tab = .Appearance
			_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
			g_app.settings_scroll.offset = 1000 // to the end
			for _ in 0 ..< 3 do frame(&r)
			sg := compute_settings_geom(&g_app, 1280, 800)
			for k, row in sg.row_kinds[:sg.row_count] do if k == .Surprises {
				c := sg.row_sel_r[row]
				x, y := c.x + c.w * 0.5, c.y + c.h * 0.5
				frame(&r, {Event{kind = .Mouse_Move, x = x, y = y}})
				frame(&r, {Event{kind = .Mouse_Down, x = x, y = y}})
				frame(&r, {Event{kind = .Mouse_Up, x = x, y = y}})
			}
			testing.expect_value(t, g_sur.off, off)
			behavior_dismiss_top(&g_app.beh)
			frame(&r)
			g_sur.rolled, g_sur.wait = true, 3
			testing.expect(t, !sur_begin("t", true, 1, {0, 60, 100, 40}, {0, 50, 800, 600}))
			testing.expect_value(t, g_sur.wait, off ? 3 : 2)
		}
	}

	// At Christmas it is thrown as a snowball (christmas.odin): the ball alone in the air, then the
	// bubble with snow round it, one tap when it hits, and nothing of it afterwards.
	{
		still, fixed := g_marks_still, g_marks_still_fixed
		g_marks_still, g_marks_still_fixed = false, true
		g_xm = {held = true, on = true}
		defer {
			g_marks_still, g_marks_still_fixed = still, fixed
			g_xm = {}
		}
		count :: proc(r: ^Run) -> (balls, splats: int, ball: Rect) {
			for q in r.quads[:r.qc] do if q.kind == XM_BALL_KIND {
				if q.u0 < 5 {
					balls += 1
					ball = {q.x, q.y, q.w, q.h}
				} else do splats += 1
			}
			return
		}
		throw :: proc(t: ^testing.T, r: ^Run) { // on its way already; to the end
			n, balls, splats := 0, 0, 0
			for home_send_playing() && n < 90 {
				at := g_hs.t
				streaks := frame(r)
				n += 1
				testing.expect_value(t, streaks, 0)
				if !g_hs.on do break
				b, sp, ball := count(r)
				testing.expect_value(t, b, at < XM_HIT ? 1 : 0)
				testing.expect_value(t, sp, at < XM_HIT ? 0 : 1)
				if b > 0 do testing.expect(t, ball.y > 0 && ball.x > 0 && ball.x + ball.w < 1280, "it stays in the window")
				if at >= XM_HIT do for q in r.quads[:r.qc] do if q.kind == XM_BALL_KIND {
					testing.expect(t, q.clip_h > 0 && q.clip_y >= 40 && q.clip_y + q.clip_h < 760, "under the header and the composer")
				}
				balls += b
				splats += sp
			}
			testing.expect(t, balls > 20 && splats > 15 && n < 60, "thrown, and over within a second")
			testing.expect(t, abs(g_hs.now.x - g_hs.br.x) < 0.3 && abs(g_hs.now.w - g_hs.br.w) < 0.6, "at rest where the bubble is drawn from now on")
			for _ in 0 ..< 70 do frame(r)
			b, sp, _ := count(r)
			testing.expect_value(t, b + sp, 0)
			testing.expect_value(t, g_xm.n, 0)
			testing.expect_value(t, g_xm.over, [4]Rect{})
		}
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
		throw(t, &r)
		testing.expect_value(t, len(g_haptic_taps), 1)

		// A follow-up too.
		live := app_active_store_thread(&g_app)
		live.running = false
		base := len(live.messages)
		home_send_follow_start(live.id, "and the signup", base)
		append(&live.messages, Store_Message{from_user = true, text = strings.clone("and the signup")})
		throw(t, &r)
		testing.expect_value(t, len(g_haptic_taps), 1) // not from the pointer

		// One that waits for the agent isn't, sent with ⌘Enter (drawn filled) or not.
		live = app_active_store_thread(&g_app)
		live.running = true
		append(&live.queued, Queued_Message{id = strings.clone("q1"), prompt = strings.clone("then ship it"), steer = true})
		home_send_follow_start(live.id, "then ship it", len(live.messages))
		frame(&r)
		frame(&r)
		testing.expect(t, g_hs.on && g_hs.queued && !g_hs.wait_look && !g_hs.thrown, "waits, and isn't thrown")
		home_send_end()
		live = app_active_store_thread(&g_app)
		clear(&live.queued)

		// One the agent takes from the waiting ones only moves up, and so does everything with Reduce Motion.
		live = app_active_store_thread(&g_app)
		live.running = false
		home_send_taken(live.id, "and the signup", base, {700, 600, 120, 36}, 712, 608, 14, 20, true)
		frame(&r)
		testing.expect(t, g_hs.on && !g_hs.thrown, "moved")
		home_send_end()
		g_marks_still = true
		home_send_follow_start(live.id, "and the signup", base)
		frame(&r)
		testing.expect(t, g_hs.on && !g_hs.thrown, "not thrown")
		home_send_end()
		for _ in 0 ..< 70 do frame(&r)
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
