package diri

import "core:testing"

// ── Screensaver ──────────────────────────────────────────────────────────────
// After SS_IDLE_SEC with Diri in front and nothing typed, clicked, scrolled or moved over it, the
// window goes black and diri.sh's ribbon flies through it, seen from above; now and then the camera
// comes down to ride with it (screensaver_ribbon.odin), and
// at random the picture itself turns strange for a few seconds (screensaver_moments.odin). Any input brings the app back and is
// swallowed, so the click or key that wakes it does nothing else. On by default; Settings ›
// Appearance.
//
// Cost. While waiting: one timed redraw at the moment the idle time runs out, nothing else. While
// showing: the app's own UI is not built, only a black rect and the ribbon's pieces, at 60 fps. It
// never starts or keeps running while another app is in front, the window is covered, or Reduce
// Motion is on.

SS_IDLE_SEC :: 5 * 60
SS_FADE_SEC :: 1.2 // fade to black; waking is instant
SS_FPS :: 60

Screensaver :: struct {
	off:        bool, // the person turned it off (prefs: screensaver_off)
	last_input: f64, // ss clock seconds of the last input, or of the window becoming key
	was_key:    bool,
	eat_up:     bool, // woken by a press whose release is still to come: swallow that too
	on:         bool,
	since:      f64, // when it came on
	style:      Skin_Screensaver_Style, // active skin's screensaver when started
	// Headless renders and tests drive the clock themselves.
	fake_clock: bool,
	fake_now:   f64,
}

g_ss: Screensaver
g_sm: Sm_State

// Settings › Appearance: the row's title and its tooltip.
SS_SETTING := [Locale][2]string{
	.EN = {"Screensaver", "After 5 minutes without use"},
	.ES = {"Salvapantallas", "Tras 5 minutos sin uso"},
	.ZH = {"屏幕保护", "闲置 5 分钟后"},
	.JA = {"スクリーンセーバー", "5 分間操作がない場合"},
	.KO = {"화면 보호기", "5분 동안 사용하지 않을 때"},
}

ss_now :: proc(ss: ^Screensaver) -> f64 {
	if ss.fake_clock do return ss.fake_now
	return g_frame_now // frame_clock.odin
}

ss_is_input :: proc(k: Event_Kind) -> bool {
	#partial switch k {
	case .Mouse_Move, .Mouse_Down, .Mouse_Up, .Scroll, .Key_Down, .Text, .IME_Marked, .Right_Mouse_Down, .Drag_Update, .Drop_Files, .Middle_Click:
		return true
	}
	return false
}

ss_start :: proc(ss: ^Screensaver, now: f64, w, h: f32) {
	ss.on = true
	ss.since = now
	ss.style = active_skin_spec().screensaver
	seed := u64(now * 1000) // from the clock: no two flights are the same
	if ss.style == .Diri_Ribbon {
		sr_start(&g_sr, seed, w, h)
		sm_start(&g_sm, seed)
		diri_os_ribbon_fx_prepare()
	} else {
		skin_ss_start(ss.style, seed, w, h)
	}
}

ss_stop :: proc(ss: ^Screensaver, now: f64) {
	if ss.on && ss.style == .Diri_Ribbon do diri_os_ribbon_fx_release()
	ss.on = false
	ss.last_input = now
}

// Before anything reads the frame's events. Returns true when input woke the app this frame (the
// events are already turned into no-ops).
ss_frame_begin_at :: proc(ss: ^Screensaver, events: []Event, now: f64, key, allowed: bool) -> (woke: bool) {
	became_key := key && !ss.was_key
	ss.was_key = key
	if ss.eat_up {
		for &ev in events do if ev.kind == .Mouse_Up {
			ev.kind = .None
			ss.eat_up = false
		}
	}
	touched := false
	for ev in events do if ss_is_input(ev.kind) do touched = true
	if ss.on && (touched || !key || !allowed) {
		ss_stop(ss, now)
		if touched {
			for &ev in events {
				if !ss_is_input(ev.kind) do continue
				if ev.kind == .Mouse_Down do ss.eat_up = true
				if ev.kind == .Mouse_Up do ss.eat_up = false
				ev.kind = .None
			}
		}
		return touched
	}
	if touched || became_key || !key || !allowed || ss.off {
		ss.last_input = now
		return false
	}
	return false
}

ss_frame_begin :: proc(events: []Event, w, h: f32) {
	when ODIN_TEST {
		if !g_ss.fake_clock do return
	}
	now := ss_now(&g_ss)
	_ = ss_frame_begin_at(&g_ss, events, now, diri_os_window_is_key(), ss_allowed(&g_app))
	if g_ss.on || g_ss.off do return
	due := g_ss.last_input + SS_IDLE_SEC
	if now >= due {
		ss_start(&g_ss, now, w, h)
	} else if !g_ss.fake_clock && diri_os_window_is_key() && ss_allowed(&g_app) {
		diri_os_request_render_after((due - now) * 1000 + 5) // keeps the earliest wake: free when one is pending
	}
}

ss_allowed :: proc(app: ^App_State) -> bool {
	if app.onboarding.active do return false
	when ODIN_TEST {
		return true
	} else {
		return !diri_os_reduce_motion()
	}
}

// How far it has faded in, 0…1.
ss_fade :: proc(ss: ^Screensaver) -> f32 {
	if !ss.on do return 0
	t := f32(clamp((ss_now(ss) - ss.since) / SS_FADE_SEC, 0, 1))
	return t * t * (3 - 2 * t)
}

// Moves the active screensaver and draws it over whatever is in `dl`. Returns true while it needs frames.
ss_draw :: proc(dl: ^Draw_List, w, h, dt: f32) -> bool {
	ss := &g_ss
	if !ss.on do return false
	a := ss_fade(ss)
	draw_rect(dl, Rect{0, 0, w, h}, Color{0, 0, 0, a})
	if a >= 1 { // enters once the screen is black
		if ss.style == .Diri_Ribbon {
			sr_step(&g_sr, w, h, dt)
			sr_draw(&g_sr, dl, w, h, f32(ss_now(ss) - ss.since))
			fx, on := sm_step(&g_sm, w, h, min(dt, 0.05), sr_head_on_window(&g_sr)) // screensaver_moments.odin
			diri_os_ribbon_fx(on ? &fx : nil)
		} else {
			skin_ss_step_and_draw(ss.style, dl, w, h, dt, 1.0)
		}
	} else if ss.style != .Diri_Ribbon && a > 0.25 {
		skin_ss_step_and_draw(ss.style, dl, w, h, dt, (a - 0.25) / 0.75)
	}
	return true
}

// Fully black: the app under it needn't be built.
ss_covers :: proc() -> bool {
	return g_ss.on && ss_fade(&g_ss) >= 1
}

@(test)
test_ss_starts_after_idle_and_input_wakes_without_reaching_the_app :: proc(t: ^testing.T) {
	ss: Screensaver
	ss.fake_clock = true
	none: []Event
	_ = ss_frame_begin_at(&ss, none, 0, true, true)
	testing.expect(t, !ss.on)
	// Input at 100 s restarts the wait.
	mv := []Event{{kind = .Mouse_Move, x = 3, y = 3}}
	_ = ss_frame_begin_at(&ss, mv, 100, true, true)
	testing.expect_value(t, ss.last_input, 100)
	ss_start(&ss, 100 + SS_IDLE_SEC, 800, 600)
	// A click wakes it and is swallowed.
	ev := []Event{{kind = .Mouse_Down, x = 10, y = 10}, {kind = .Mouse_Up, x = 10, y = 10}}
	testing.expect(t, ss_frame_begin_at(&ss, ev, 500, true, true))
	testing.expect(t, !ss.on)
	testing.expect_value(t, ev[0].kind, Event_Kind.None)
	testing.expect_value(t, ev[1].kind, Event_Kind.None)
	testing.expect(t, !ss.eat_up, "press and release in one frame")
	// A press whose release lands a frame later: the release is swallowed too.
	ss_start(&ss, 600, 800, 600)
	_ = ss_frame_begin_at(&ss, []Event{{kind = .Mouse_Down}}, 601, true, true)
	up := []Event{{kind = .Mouse_Up}}
	_ = ss_frame_begin_at(&ss, up, 601.1, true, true)
	testing.expect_value(t, up[0].kind, Event_Kind.None)
	// A key while it is off reaches the app.
	k := []Event{{kind = .Key_Down, key = .A}}
	testing.expect(t, !ss_frame_begin_at(&ss, k, 501, true, true))
	testing.expect_value(t, k[0].kind, Event_Kind.Key_Down)
	// Another app in front ends it without eating anything, and the wait restarts on return.
	ss_start(&ss, 900, 800, 600)
	_ = ss_frame_begin_at(&ss, none, 901, false, true)
	testing.expect(t, !ss.on)
	_ = ss_frame_begin_at(&ss, none, 2000, true, true)
	testing.expect_value(t, ss.last_input, 2000)
	// Turned off: the wait never runs out.
	ss.off = true
	_ = ss_frame_begin_at(&ss, none, 9000, true, true)
	testing.expect_value(t, ss.last_input, 9000)
}
