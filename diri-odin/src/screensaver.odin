package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ── Screensaver ──────────────────────────────────────────────────────────────
// After SS_IDLE_SEC with Diri in front and nothing typed, clicked, scrolled or moved over it, the
// window goes dark and Diri's mark drifts across it, bouncing off the edges and changing colour at
// every bounce, like an idle DVD player. On macOS the mark carries a light through slow smoke and
// leaves a tail behind it (shader.metal kinds 13 and 14); elsewhere it is the word on black. Any input brings the app back and is swallowed,
// so the click or key that wakes it does nothing else. On by default; Settings › Appearance.
//
// Cost. While waiting: one timed redraw at the moment the idle time runs out, nothing else. While
// showing: the app's own UI is not built, only one full-window quad and the mark, at 60 fps. It never
// starts or keeps running while another app is in front, the window is covered, or Reduce Motion
// is on.

SS_IDLE_SEC :: 5 * 60
SS_FADE_SEC :: 1.2 // fade to black; waking is instant
SS_SPEED :: f32(70) // points per second on each axis
SS_FPS :: 60

// Each bounce takes the next one: the colours of the app icon's glow, then a few past it.
SS_COLORS := [?]Color{
	{1.00, 0.62, 0.42, 1}, // ember
	{0.98, 0.48, 0.62, 1}, // rose
	{0.70, 0.56, 1.00, 1}, // lavender
	{0.46, 0.66, 1.00, 1}, // periwinkle
	{0.36, 0.88, 0.82, 1}, // sea
	{1.00, 0.80, 0.40, 1}, // gold
	{0.98, 0.98, 0.98, 1}, // white
}

// The white ribbon "d" of the app icon, cut out by scripts/screensaver_mark.py. Drawn as a tinted mask.
SS_MARK_PNG :: #load("../assets/screensaver-mark.png")
SS_MARK_ASPECT :: f32(271.0 / 320.0)
SS_USE_MARK :: ODIN_OS == .Darwin // the other platforms' shader has no kinds 13 and 14

Screensaver :: struct {
	off:        bool, // the person turned it off (prefs: screensaver_off)
	last_input: f64, // ss clock seconds of the last input, or of the window becoming key
	was_key:    bool,
	eat_up:     bool, // woken by a press whose release is still to come: swallow that too
	on:         bool,
	since:      f64, // when it came on
	pos, vel:   [2]f32,
	color:      int,
	tint:       [3]f32, // drawn colour, easing toward SS_COLORS[color]
	mark_path:  string,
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

// Size of what bounces.
ss_box :: proc(w, h: f32) -> [2]f32 {
	when SS_USE_MARK {
		mh := clamp(min(w, h) * 0.19, 64, 220)
		return {mh * SS_MARK_ASPECT, mh}
	} else {
		pt := ss_word_size(w, h)
		return {measure_text("diri", pt, .Bold), pt * 0.78}
	}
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
	c := SS_COLORS[ss.color]
	ss.tint = {c[0], c[1], c[2]}
}

ss_stop :: proc(ss: ^Screensaver, now: f64) {
	ss.on = false
	ss.last_input = now
}

// Room the top-left corner of what bounces can move in.
ss_room :: proc(w, h: f32) -> [2]f32 {
	b := ss_box(w, h)
	return {max(0, w - b[0]), max(0, h - b[1])}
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

// Moves the mark and draws it over whatever is in `dl`. Returns true while it needs frames.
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
	target := SS_COLORS[ss.color]
	k := 1 - f32(1 / (1 + 9 * f64(dt))) // ~0.3 s to the new colour: the light changes, it doesn't blink
	for i in 0 ..< 3 do ss.tint[i] += (target[i] - ss.tint[i]) * k
	tint := Color{ss.tint[0], ss.tint[1], ss.tint[2], a}
	box := ss_box(w, h)
	when SS_USE_MARK {
		centre := ss.pos + box * 0.5
		speed := max(f32(1e-3), abs(ss.vel[0]) + abs(ss.vel[1]))
		dir := ss.vel / speed * 1.41421356
		draw_push(dl, Quad{
			x = 0, y = 0, w = w, h = h,
			r = tint[0], g = tint[1], b = tint[2], a = a,
			border_r = dir[0], border_g = dir[1],
			border_width = box[1] * 1.15, // light radius
			shadow_blur = f32(ss_now(ss) - ss.since), // the smoke's clock
			kind = 13,
			u0 = centre[0], v0 = centre[1], u1 = centre[0], v1 = centre[1],
		})
		if uv, ok := ss_mark_uv(ss); ok {
			ink := Color{0, 0, 0, a}
			for i in 0 ..< 3 do ink[i] = tint[i] + (1 - tint[i]) * 0.62 // white-hot, coloured by its light
			draw_push(dl, Quad{
				x = ss.pos[0], y = ss.pos[1], w = box[0], h = box[1],
				r = ink[0], g = ink[1], b = ink[2], a = ink[3],
				kind = 14,
				u0 = uv[0], v0 = uv[1], u1 = uv[2], v1 = uv[3],
			})
		}
	} else {
		draw_rect(dl, Rect{0, 0, w, h}, Color{0, 0, 0, a})
		pt := ss_word_size(w, h)
		draw_text(dl, "diri", ss.pos[0], ss.pos[1] + pt * 0.76, pt, tint, .Bold) // ink sits between 0.02 and 0.775 pt below pos
	}
	return true
}

// The mark's place in the image atlas, once it has loaded. The PNG is written next to Diri's state
// the first time, since the atlas loads from a path.
ss_mark_uv :: proc(ss: ^Screensaver) -> (uv: [4]f32, ok: bool) {
	when SS_USE_MARK {
		if len(ss.mark_path) == 0 {
			home := os.get_env("HOME", context.temp_allocator)
			dir := fmt.tprintf("%s/.diri-odin", home)
			_ = os.make_directory_all(dir)
			ss.mark_path = fmt.aprintf("%s/screensaver-mark-1.png", dir)
			if !os.exists(ss.mark_path) do _ = os.write_entire_file(ss.mark_path, SS_MARK_PNG)
		}
		iw, ih: f32
		if diri_os_image_slot(strings.clone_to_cstring(ss.mark_path, context.temp_allocator), &iw, &ih, &uv[0], &uv[1], &uv[2], &uv[3]) == 1 do return uv, true
	}
	return {}, false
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
