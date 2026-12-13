package diri

import "core:testing"
import "core:time"

// ── Screensaver ──────────────────────────────────────────────────────────────
// After SS_IDLE_SEC with Diri in front and nothing typed, clicked, scrolled or moved over it, the
// window goes black and the word "diri" drifts across it, bouncing off the edges and changing
// colour at every bounce, like an idle DVD player. Any input brings the app back and is swallowed,
// so the click or key that wakes it does nothing else. On by default; Settings › Appearance.
//
// Cost. While waiting: one timed redraw at the moment the idle time runs out, nothing else. While
// showing: the app's own UI is not built, only a black rect and one word, at 60 fps. It never
// starts or keeps running while another app is in front, the window is covered, or Reduce Motion
// is on.

SS_IDLE_SEC :: 5 * 60
SS_FADE_SEC :: 1.2 // fade to black; waking is instant
SS_SPEED :: f32(70) // points per second on each axis
SS_FPS :: 60

// Each bounce takes the next one. Saturated enough to read on black in either theme.
SS_COLORS := [?]Color{
	{0.98, 0.98, 0.98, 1}, // white
	{0.96, 0.33, 0.33, 1}, // red
	{0.99, 0.72, 0.20, 1}, // amber
	{0.38, 0.84, 0.44, 1}, // green
	{0.30, 0.78, 0.96, 1}, // cyan
	{0.45, 0.52, 0.98, 1}, // blue
	{0.92, 0.42, 0.86, 1}, // magenta
}

Screensaver :: struct {
	off:        bool, // the person turned it off (prefs: screensaver_off)
	last_input: f64, // ss clock seconds of the last input, or of the window becoming key
	was_key:    bool,
	eat_up:     bool, // woken by a press whose release is still to come: swallow that too
	on:         bool,
	since:      f64, // when it came on
	pos, vel:   [2]f32,
	color:      int,
	bounces:    int,
	corners:    int,
	// Headless renders and tests drive the clock themselves.
	fake_clock: bool,
	fake_now:   f64,
	clock_init: bool,
	clock_t0:   time.Tick,
}

g_ss: Screensaver

// Settings › Appearance: the row's title and its tooltip.
SS_SETTING := [Locale][2]string{
	.EN = {"Screensaver", "After 5 minutes without use"},
	.ES = {"Salvapantallas", "Tras 5 minutos sin uso"},
	.ZH = {"屏幕保护", "闲置 5 分钟后"},
}

ss_now :: proc(ss: ^Screensaver) -> f64 {
	if ss.fake_clock do return ss.fake_now
	if !ss.clock_init {
		ss.clock_t0 = time.tick_now()
		ss.clock_init = true
	}
	return time.duration_seconds(time.tick_since(ss.clock_t0))
}

ss_is_input :: proc(k: Event_Kind) -> bool {
	#partial switch k {
	case .Mouse_Move, .Mouse_Down, .Mouse_Up, .Scroll, .Key_Down, .Text, .IME_Marked, .Right_Mouse_Down, .Drag_Update, .Drop_Files, .Middle_Click:
		return true
	}
	return false
}

// The word's size for a window: big enough to be the only thing on screen, small enough to travel.
ss_word_size :: proc(w, h: f32) -> (pt: f32) {
	return clamp(min(w, h) * 0.11, 36, 132)
}

// One step of the bounce inside [0, room]. Returns which walls it hit.
ss_bounce :: proc(pos, vel: [2]f32, room: [2]f32, dt: f32) -> (p, v: [2]f32, hit_x, hit_y: bool) {
	p, v = pos + vel * dt, vel
	for i in 0 ..< 2 {
		lim := max(0, room[i])
		if p[i] < 0 {
			p[i], v[i] = min(-p[i], lim), abs(v[i])
		} else if p[i] > lim {
			p[i], v[i] = max(2 * lim - p[i], 0), -abs(v[i])
		} else {
			continue
		}
		if i == 0 do hit_x = true
		else do hit_y = true
	}
	return
}

ss_start :: proc(ss: ^Screensaver, now: f64, w, h: f32) {
	ss.on = true
	ss.since = now
	ss.bounces, ss.corners = 0, 0
	// A different start each time, from the clock: no two screensavers look the same.
	seed := u64(now * 1000) ~ 0x9E3779B97F4A7C15
	seed ~= seed >> 31
	seed *= 0xBF58476D1CE4E5B9
	room := ss_room(w, h)
	ss.pos = {f32(seed % 1000) / 1000 * room[0], f32((seed >> 16) % 1000) / 1000 * room[1]}
	ss.vel = {(seed & 1) == 0 ? SS_SPEED : -SS_SPEED, (seed & 2) == 0 ? SS_SPEED : -SS_SPEED}
	ss.color = int((seed >> 32) % u64(len(SS_COLORS)))
}

ss_stop :: proc(ss: ^Screensaver, now: f64) {
	ss.on = false
	ss.last_input = now
}

// Room the word's top-left corner can move in.
ss_room :: proc(w, h: f32) -> [2]f32 {
	pt := ss_word_size(w, h)
	return {max(0, w - measure_text("diri", pt, .Bold)), max(0, h - pt * 0.78)}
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

// Moves the word and draws it over whatever is in `dl`. Returns true while it needs frames.
ss_draw :: proc(dl: ^Draw_List, w, h, dt: f32) -> bool {
	ss := &g_ss
	if !ss.on do return false
	a := ss_fade(ss)
	room := ss_room(w, h)
	ss.pos = {clamp(ss.pos[0], 0, room[0]), clamp(ss.pos[1], 0, room[1])} // after a resize
	if a >= 1 {
		hx, hy: bool
		ss.pos, ss.vel, hx, hy = ss_bounce(ss.pos, ss.vel, room, dt)
		if hx || hy {
			ss.bounces += 1
			ss.color = (ss.color + 1) % len(SS_COLORS)
		}
		if hx && hy do ss.corners += 1
	}
	draw_rect(dl, Rect{0, 0, w, h}, Color{0, 0, 0, a})
	pt := ss_word_size(w, h)
	c := SS_COLORS[ss.color]
	c[3] = a
	draw_text(dl, "diri", ss.pos[0], ss.pos[1] + pt * 0.76, pt, c, .Bold) // ink sits between 0.02 and 0.775 pt below pos
	return true
}

// Fully black: the app under it needn't be built.
ss_covers :: proc() -> bool {
	return g_ss.on && ss_fade(&g_ss) >= 1
}

@(test)
test_ss_bounce_stays_in_room_and_reflects :: proc(t: ^testing.T) {
	room := [2]f32{300, 200}
	p := [2]f32{290, 5}
	v := [2]f32{70, -70}
	p2, v2, hx, hy := ss_bounce(p, v, room, 0.5)
	testing.expect(t, hx && hy, "hit both walls: a corner")
	testing.expect_value(t, p2, [2]f32{275, 30}) // 290 + 35 = 325, 25 past the wall
	testing.expect_value(t, v2, [2]f32{-70, 70})
	// A long run never leaves the room.
	p, v = {10, 10}, {SS_SPEED, SS_SPEED}
	for _ in 0 ..< 20_000 {
		p, v, _, _ = ss_bounce(p, v, room, 1.0 / 60)
		testing.expect(t, p[0] >= 0 && p[0] <= room[0] && p[1] >= 0 && p[1] <= room[1])
	}
	// A window smaller than the word pins it at the origin instead of oscillating out of view.
	p2, _, _, _ = ss_bounce({0, 0}, {70, 70}, {0, 0}, 1)
	testing.expect_value(t, p2, [2]f32{0, 0})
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

@(test)
test_ss_word_size_fits_small_and_huge_windows :: proc(t: ^testing.T) {
	testing.expect_value(t, ss_word_size(320, 240), 36)
	testing.expect_value(t, ss_word_size(6000, 4000), 132)
	testing.expect(t, abs(ss_word_size(1280, 800) - 88) < 0.01)
}
