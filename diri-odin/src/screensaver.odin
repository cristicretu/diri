package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ── Screensaver ──────────────────────────────────────────────────────────────
// After SS_IDLE_SEC with Diri in front and nothing typed, clicked, scrolled or moved over it, the
// window goes black and the "d" of Diri's icon drifts across it, bouncing off the edges like an idle
// DVD logo. Each bounce lights the window's edge where it hit with the welcome wave's rim (its
// palette, band and hairline), running out both ways and fading. A corner hit is the moment
// everyone waits for: the mark stops, the welcome's wave (wave.odin, look .Corner) gathers into it
// and rings out across the whole window, and the mark sets off again as it passes. The
// mark takes a little of each hit's colour. (shader.metal kinds 23 and 24; on the other
// platforms, whose shader has neither, it is the word "diri" on black.) Any input brings the app back and is swallowed,
// so the click or key that wakes it does nothing else. On by default; Settings › Appearance.
//
// Cost. While waiting: one timed redraw at the moment the idle time runs out, nothing else. While
// showing: the app's own UI is not built, only a black rect, the mark and a rim quad per recent
// bounce (its pixels away from the edge are discarded at once), at 60 fps. It never
// starts or keeps running while another app is in front, the window is covered, or Reduce Motion
// is on.

SS_IDLE_SEC :: 5 * 60
SS_FADE_SEC :: 1.2 // fade to black; waking is instant
SS_SPEED :: f32(70) // points per second on each axis
SS_TINT_TAU :: f32(1.0 / 6.0) // the new colour is 90% in after ~0.4 s
SS_FPS :: 60

SS_HIT_SEC :: 2.6 // a bounce's light on the edge lasts this long (a corner's, the longest)
SS_HITS :: 4
SS_MARK_TINT :: f32(0.3) // how much of the last bounce's colour the white mark takes

// Where a bounce hit, along the window's edge (shader.metal ss_edge), and when.
Ss_Hit :: struct {
	along: f32,
	at:    f64,
	ring:  bool, // a corner
}

// The white ribbon "d" of the app icon, cut out by scripts/screensaver_mark.py. Drawn as a tinted mask.
SS_MARK_PNG :: #load("../assets/screensaver-mark.png")
SS_MARK_ASPECT :: f32(271.0 / 320.0)
SS_USE_MARK :: ODIN_OS == .Darwin // the other platforms' shader has no kinds 23 and 24

Screensaver :: struct {
	off:        bool, // the person turned it off (prefs: screensaver_off)
	last_input: f64, // ss clock seconds of the last input, or of the window becoming key
	was_key:    bool,
	eat_up:     bool, // woken by a press whose release is still to come: swallow that too
	on:         bool,
	since:      f64, // when it came on
	pos, vel:   [2]f32,
	hits:       [SS_HITS]Ss_Hit,
	hit_n:      int, // total so far; hits[hit_n % SS_HITS] is the next slot
	tint:       [3]f32, // the mark's colour, easing toward that of the last bounce
	tint_to:    [3]f32,
	hold_until: f64, // the mark waits here while the corner's wave gathers
	wave:       bool, // a corner's wave is ours (wave.odin)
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
		mh := clamp(min(w, h) * 0.16, 56, 190)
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
	seed := u64(now * 1000)
	x, y, dir := splitmix64(&seed), splitmix64(&seed), splitmix64(&seed) // one draw each, so the place says nothing about the way it goes
	room := ss_room(w, h)
	ss.pos = {hash_unit(u32(x >> 32)) * room[0], hash_unit(u32(y >> 32)) * room[1]}
	ss.vel = {dir & 1 == 0 ? SS_SPEED : -SS_SPEED, dir & 2 == 0 ? SS_SPEED : -SS_SPEED}
	ss.hits = {}
	ss.hit_n = 0
	ss.tint, ss.tint_to = {1, 1, 1}, {1, 1, 1}
	ss.hold_until, ss.wave = 0, false
	when SS_USE_MARK {
		wave_prepare() // the corner's wave: its pipelines compile off the main thread, long before
	}
}

ss_stop :: proc(ss: ^Screensaver, now: f64) {
	ss.on = false
	ss.last_input = now
	if ss.wave {
		ss.wave = false
		if wave_playing() do wave_finish() // the app comes back now, not after the ring
	}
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

// Perimeter of a window with corner radius r, and where a point on its edge lies along it, from
// the middle of the top, clockwise: the same measure as shader.metal's ss_edge.
ss_around :: proc(w, h, r: f32) -> f32 {
	return 4 * (max(w * 0.5 - r, 0) + max(h * 0.5 - r, 0) + 0.5 * math.PI * r)
}

ss_along :: proc(x, y, w, h, r: f32) -> f32 {
	hx, hy := w * 0.5, h * 0.5
	px, py := x - hx, y - hy
	ex, ey := max(hx - r, 0), max(hy - r, 0)
	arc := 0.5 * math.PI * r
	quarter := ex + arc + ey
	fx, fy := hx - abs(px), hy - abs(py)
	qx, qy := r - fx, r - fy
	s: f32
	if qx > 0 && qy > 0 {
		s = ex + math.atan2(qx, qy) / (0.5 * math.PI) * arc
	} else if fx < fy {
		s = quarter - abs(py)
	} else {
		s = abs(px)
	}
	if px >= 0 do return py < 0 ? s : 2 * quarter - s
	return py >= 0 ? 2 * quarter + s : 4 * quarter - s
}

// The wave palette's colour (wave.odin WAVE_COLORS) at a point of its flow, 0..1 wrapping.
ss_palette :: proc(v: f32) -> [3]f32 {
	x := (v - math.floor(v)) * f32(len(WAVE_COLORS))
	i := min(int(x), len(WAVE_COLORS) - 1)
	j := (i + 1) % len(WAVE_COLORS)
	m := x - f32(i)
	m = m * m * (3 - 2 * m)
	return (WAVE_COLORS[i] * (1 - m) + WAVE_COLORS[j] * m) / 255
}

ss_corner_radius :: proc() -> f32 {
	when ODIN_OS == .Darwin {
		return max(0, diri_os_window_corner())
	} else {
		return 0
	}
}

// Moves the mark and draws it over whatever is in `dl`. Returns true while it needs frames.
ss_draw :: proc(dl: ^Draw_List, w, h, dt: f32) -> bool {
	ss := &g_ss
	if !ss.on do return false
	a := ss_fade(ss)
	now := ss_now(ss)
	t := f32(now - ss.since)
	room := ss_room(w, h)
	box := ss_box(w, h)
	r := ss_corner_radius()
	ss.pos = {clamp(ss.pos[0], 0, room[0]), clamp(ss.pos[1], 0, room[1])} // after a resize
	if ss.wave && !wave_playing() do ss.wave = false
	if a >= 1 && now >= ss.hold_until {
		hx, hy: bool
		ss.pos, ss.vel, hx, hy = ss_bounce(ss.pos, ss.vel, room, dt)
		if hx || hy {
			ss.bounces += 1
			if hx && hy do ss.corners += 1
			// The point of the edge it touched: the wall it hit, level with the mark's middle.
			c := ss.pos + box * 0.5
			px := hx ? (ss.vel[0] < 0 ? w : 0) : c[0]
			py := hy ? (ss.vel[1] < 0 ? h : 0) : c[1]
			along := ss_along(px, py, w, h, r)
			corner_wave := false
			when SS_USE_MARK {
				if hx && hy && !wave_playing() {
					wave_start(Rect{ss.pos[0], ss.pos[1], box[0], box[1]}, nil, w, h, false, .Corner)
					if wave_playing() {
						ss.wave, corner_wave = true, true
						st := wave_look_style(.Corner, .Center)
						ss.hold_until = now + f64(st.anticipation) // gathered into the still mark, then out
					}
				}
			}
			if !corner_wave { // the wave brings its own rim round the window
				ss.hits[ss.hit_n % SS_HITS] = Ss_Hit{along = along, at = now, ring = hx && hy}
				ss.hit_n += 1
			}
			around := ss_around(w, h, r)
			col := ss_palette(along / around * max(1, math.round(around / 1400)) + t * 0.12) // kind 23's colour there
			for i in 0 ..< 3 do ss.tint_to[i] = 1 + (col[i] - 1) * SS_MARK_TINT
		}
	}
	k := ease_k(dt, SS_TINT_TAU)
	for i in 0 ..< 3 do ss.tint[i] += (ss.tint_to[i] - ss.tint[i]) * k
	ink := Color{ss.tint[0], ss.tint[1], ss.tint[2], a}
	draw_rect(dl, Rect{0, 0, w, h}, Color{0, 0, 0, a})
	when SS_USE_MARK {
		for hit in ss.hits {
			age := f32(now - hit.at)
			if hit.at <= 0 || age >= SS_HIT_SEC do continue
			draw_push(dl, Quad{
				x = 0, y = 0, w = w, h = h,
				a = a,
				border_r = hit.ring ? 1 : 0,
				border_width = r,
				shadow_blur = t,
				kind = 23,
				u0 = hit.along, v0 = age, u1 = hit.along, v1 = age,
			})
		}
		if uv, ok := ss_mark_uv(ss); ok {
			draw_push(dl, Quad{
				x = ss.pos[0], y = ss.pos[1], w = box[0], h = box[1],
				r = ink[0], g = ink[1], b = ink[2], a = ink[3],
				kind = 24,
				u0 = uv[0], v0 = uv[1], u1 = uv[2], v1 = uv[3],
			})
		}
	} else {
		pt := ss_word_size(w, h)
		draw_text(dl, "diri", ss.pos[0], ss.pos[1] + pt * 0.76, pt, ink, .Bold) // ink sits between 0.02 and 0.775 pt below pos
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
