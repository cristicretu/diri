package diri

import "core:math"
import "core:strings"
import "core:time"

// ── New Year in the app ──────────────────────────────────────────────────────
// From 30 December to 2 January, by the computer's own calendar. Christmas is christmas.odin.
//
//   Confetti. Opening a new chat brings a few seconds of it, and what lands on the composer stays
//   there. Sending fires a popper from the send button. The pointer sweeps the composer clean, and
//   typing kicks up what lies at the caret. At midnight some falls wherever a composer is up.
//
//   Guests. The agents the person works with stand on the new-chat composer in party hats, either
//   side of the heading. More come through the evening of the 31st. They lean over to what is being
//   typed, throw confetti when it is sent, and turn a somersault when clicked. On 1 January, from
//   four in the morning, they are asleep in what is left of it: typing under one wakes it for a moment.
//
//   The sparkler. What is typed on the new-chat page is written in sparks and cools down to plain text.
//
//   The mirror ball. A small one hangs in a chat's header while its agent works. A new step gives it
//   a push, and while it turns its light goes over the top of the chat.
//
// Cost: no frames at rest, a working agent included: the ball is still between steps. Reduce Motion:
// some confetti lies there, the guests and the ball are still, and nothing falls or sparks.
// Settings › Appearance has a switch, there only those days. Everything is drawn with plain rects,
// line pieces and the agents' own logos, so it needs nothing from the shaders.

NY_COLS :: 96 // the pile's columns
NY_DEEP :: f32(11) // where it stops piling up
NY_BIT :: f32(1.2) // what one piece adds
NY_LIE :: 300 // pieces lying on the composer, at most
NY_POP :: 110 // pieces in a popper
NY_FLURRY :: f32(4)
NY_MIDNIGHT :: f32(8) // seconds it falls at midnight
NY_GUESTS :: 7
NY_WAKE :: f32(2.6) // seconds one stays up
NY_SNORE :: f32(9) // seconds of breathing after the page opens
NY_HOT :: f32(1.5) // a letter cools down in
NY_LIT :: f32(0.4) // the sparkler burns on after a key
NY_BALL_R :: f32(8)
NY_BALL_ROOM :: f32(30) // of the header

NY_HUES := [6]Color{{0.94, 0.38, 0.36, 1}, {0.96, 0.73, 0.26, 1}, {0.31, 0.75, 0.55, 1}, {0.36, 0.61, 0.96, 1}, {0.91, 0.55, 0.77, 1}, {0.95, 0.92, 0.84, 1}}

@(private = "file")
Ny_Bit_Kind :: enum u8 {
	Sky, // falls behind the new-chat page's words
	Air, // over everything
	Lying, // p is where on the composer: x in 0..1 of its width, y points over it
}

@(private = "file")
Ny_Bit :: struct {
	p, v:       [2]f32,
	r:          f32, // half its length
	turn, spin: f32,
	roll, rate: f32, // over and over: how much of its face shows
	t:          f32,
	hue:        u8,
	kind:       Ny_Bit_Kind,
}

@(private = "file")
Ny_Guest :: struct {
	logo:  Logo_Kind,
	x:     f32,
	y, v:  f32, // off its feet, up is negative
	lean:  f32,
	spin:  f32, // a somersault, radians left
	down:  f32, // 1 lying, 0 standing
	awake: f32, // seconds left
	hop:   f32, // seconds until it hops
	throw: f32, // and until it throws
	come:  f32, // and until it comes up from behind the composer; -1: it is there
}

@(private = "file")
Ny_Spark :: struct {
	p, v:    [2]f32,
	t, life: f32,
	split:   bool,
}

@(private = "file")
Ny_Hot :: struct {
	start, end: int, // bytes of the draft
	t:          f32,
}

Ny_State :: struct {
	off:      bool, // the person turned it off (prefs: new_year_off)
	held:     bool, // tests and renders say themselves which day it is (`day`, `hour`)
	day:      int, // 30, 31, 1 or 2; 0 = the rest of the year
	hour:     f32,
	zone_at:  f64, // when the time zone was last asked for
	zone:     i64,
	started:  bool,
	seed:     u64,
	bits:     [560]Ny_Bit,
	n:        int,
	h:        [NY_COLS]f32, // how high it lies
	box:      Rect,
	up:       bool, // a composer was drawn this frame
	home:     bool, // and it is the new-chat page's
	was_home: bool,
	aired:    bool,
	flurry:   f32,
	midnight: f32, // seconds left of midnight's
	due:      f32,
	sent:     bool, // a prompt just went out (submit_prompt)
	len:      int, // of the draft, last frame
	whose:    u64,
	mx:       f32, // the pointer last frame where it can sweep, else below 0
	press:    bool, // it was down last frame
	guests:   [NY_GUESTS]Ny_Guest,
	guest_n:  int,
	met:      bool, // they have been on screen since the app started
	snore:    f32, // seconds of it left
	leave:    f32, // seconds since the page they stood on was sent; below 0: they aren't leaving
	leave_y:  f32,
	leave_n:  int,
	settle:   f32, // 0..1: the pile comes in with the chat after a send from the new-chat page
	hot:      [48]Ny_Hot,
	hot_n:    int,
	hot_len:  int, // the draft as ny_typed last saw it
	hot_at:   int,
	lit:      f32,
	caret:    [4]f32,
	sparks:   [220]Ny_Spark,
	spark_n:  int,
	ball_of:  u64, // whose chat
	ball:     f32, // 0 out of sight, 1 hanging
	ball_v:   f32,
	turn:     f32,
	speed:    f32,
	push:     bool,
	busy:     bool, // it wants another frame
	moved:    bool, // it did, last frame
}

g_ny := NY_FRESH

NY_FRESH :: Ny_State{leave = -1, mx = -1, settle = 1}

// Settings › Appearance: the row's title and its tooltip.
NY_SETTING := [Locale][2]string{
	.EN = {"Confetti and guests", "Until 2 January"},
	.ES = {"Confeti e invitados", "Hasta el 2 de enero"},
	.ZH = {"彩纸和小客人", "到 1 月 2 日"},
	.JA = {"紙吹雪とゲスト", "1月2日まで"},
	.KO = {"색종이와 손님", "1월 2일까지"},
}

// The day of the season it is there (30, 31, 1, 2), 0 for the rest of the year, and the hour.
ny_season :: proc(unix, offset: i64) -> (day: int, hour: f32) {
	local := unix + offset
	days := sched_floor_div(local, 86400)
	_, m, d := sched_civil_from_days(days)
	hour = f32(local - days * 86400) / 3600
	if m == 12 && d >= 30 || m == 1 && d <= 2 do return int(d), hour
	return 0, hour
}

// Whether the calendar says so, switch or no switch.
ny_in_season :: proc() -> bool {
	return g_ny.day != 0
}

ny_on :: proc() -> bool {
	return ny_in_season() && !g_ny.off
}

// They sleep it off.
@(private = "file")
ny_asleep :: proc() -> bool {
	return g_ny.day == 1 && g_ny.hour >= 4
}

ny_guests_for :: proc(day: int, hour: f32) -> int {
	switch day {
	case 30: return 3
	case 31: return hour < 18 ? 3 : min(3 + int((hour - 18) / 1.5) + 1, NY_GUESTS)
	case 1:  return hour < 4 ? NY_GUESTS : 5
	case 2:  return 2
	}
	return 0
}

// Top of app_frame: what day it is, and midnight.
ny_frame_begin :: proc() {
	g := &g_ny
	when !ODIN_TEST {
		if !g.held && !g_welcome_headless {
			unix := time.time_to_unix(time.now())
			if g.zone_at == 0 || g_frame_now - g.zone_at > 60 || g_frame_now < g.zone_at {
				g.zone, g.zone_at = sched_local_offset(unix, nil), max(g_frame_now, 0.001)
			}
			was := g.day
			g.day, g.hour = ny_season(unix, g.zone)
			if was == 31 && g.day == 1 do ny_strike()
			// One frame at midnight, if the app is just sitting there in the last hour.
			if g.day == 31 && g.hour >= 23 && ny_on() do diri_os_request_render_after(f64((24 - g.hour) * 3600) * 1000 + 20)
		}
	}
	if ny_on() && !g.started {
		g.started = true
		ny_litter(ny_asleep() ? 150 : g_marks_still ? 90 : 0)
	}
}

// Midnight.
ny_strike :: proc() {
	g := &g_ny
	if !ny_on() || g_marks_still do return
	g.midnight = NY_MIDNIGHT
	for &q, i in g.guests[:g.guest_n] do q.throw = 0.1 + 0.13 * f32(i)
}

@(private = "file")
ny_rand :: proc() -> f32 {
	return hash_unit(u32(splitmix64(&g_ny.seed) >> 32))
}

@(private = "file")
ny_span :: proc(a, b: f32) -> f32 {
	return a + (b - a) * ny_rand()
}

// ── Confetti ────────────────────────────────────────────────────────────────

@(private = "file")
ny_put :: proc(p, v: [2]f32, r: f32, kind := Ny_Bit_Kind.Air) {
	g := &g_ny
	if g.n >= len(g.bits) do return
	g.bits[g.n] = {
		p = p, v = v, r = r, turn = ny_rand() * math.TAU, spin = ny_span(-9, 9), roll = ny_rand() * math.TAU, rate = ny_span(5, 12),
		hue = u8(min(int(ny_rand() * len(NY_HUES)), len(NY_HUES) - 1)), kind = kind,
	}
	g.n += 1
}

// `n` pieces out of `at`, between the angles a0 and a1, at up to `speed` points a second.
@(private = "file")
ny_pop :: proc(at: [2]f32, n: int, a0, a1, speed: f32) {
	for _ in 0 ..< n {
		a, s := ny_span(a0, a1), ny_span(speed * 0.25, speed)
		ny_put(at, {math.cos(a) * s * 1.15, math.sin(a) * s}, ny_span(1.9, 3.3))
	}
}

@(private = "file")
ny_col :: proc(u: f32) -> int {
	return clamp(int(u * NY_COLS), 0, NY_COLS - 1)
}

// Off the pile, from where it lay.
@(private = "file")
ny_lift :: proc(b: ^Ny_Bit, v: [2]f32) {
	g := &g_ny
	i := ny_col(b.p.x)
	g.h[i] = max(g.h[i] - NY_BIT, 0)
	b.p = {g.box.x + b.p.x * g.box.w, g.box.y - b.p.y - 1}
	b.v, b.kind, b.t = v, .Air, 0
	b.spin, b.rate = ny_span(-9, 9), ny_span(5, 12)
}

// Onto the pile at `u` (0..1 of the composer's width), rolling to the lower side when it is steep.
@(private = "file")
ny_land :: proc(b: ^Ny_Bit, u: f32) -> bool {
	g := &g_ny
	i := ny_col(u)
	for _ in 0 ..< 4 {
		if i > 2 && g.h[i - 1] < g.h[i] - NY_BIT do i -= 1
		else if i < NY_COLS - 3 && g.h[i + 1] < g.h[i] - NY_BIT do i += 1
		else do break
	}
	if g.h[i] > NY_DEEP do return false
	b.p = {(f32(i) + ny_rand()) / NY_COLS, g.h[i] + 1}
	b.turn, b.kind = ny_span(-0.5, 0.5), .Lying
	g.h[i] += NY_BIT
	return true
}

// Some of it is lying there already.
ny_litter :: proc(n: int) {
	g := &g_ny
	for _ in 0 ..< n {
		ny_put({}, {}, ny_span(1.9, 3.3), .Lying)
		if g.n > 0 && !ny_land(&g.bits[g.n - 1], ny_span(0.035, 0.965)) do g.n -= 1
	}
}

@(private = "file")
ny_hue :: proc(i: u8, th: ^Theme) -> Color {
	c := NY_HUES[i]
	if !th.dark && int(i) == len(NY_HUES) - 1 do c = {0.80, 0.68, 0.44, 1} // cream on white
	return c
}

@(private = "file")
ny_draw_bit :: proc(dl: ^Draw_List, b: ^Ny_Bit, at: [2]f32, a: f32, th: ^Theme) {
	if a < 0.01 do return
	c := ny_hue(b.hue, th)
	face := b.kind == .Lying ? 0.55 : math.cos(b.roll)
	if face < 0 do for i in 0 ..< 3 do c[i] *= 0.8 // its back
	c[3] = a
	d := [2]f32{math.cos(b.turn), math.sin(b.turn)} * b.r
	thick := b.r * 1.4 * max(abs(face), 0.14)
	draw_line_piece(dl, at - d, at + d, thick, thick, 0, 0, 1, c)
}

// One piece in the air for a frame. False: it is gone.
@(private = "file")
ny_fall :: proc(b: ^Ny_Bit, dt, low: f32) -> bool {
	g := &g_ny
	b.t += dt
	b.roll += b.rate * dt
	b.turn += b.spin * dt * 0.6
	b.v.x *= math.exp(-dt * 2.1)
	b.v.y = b.v.y * math.exp(-dt * (b.v.y > 0 ? 3.7 : 2.6)) + 330 * dt
	b.p += (b.v + {math.sin(b.roll * 0.6) * 28, 0}) * dt
	if b.v.y > 0 && (g.up || g.home) && g.box.w > 80 {
		u := (b.p.x - g.box.x) / g.box.w
		if edge := 12 / g.box.w; u > edge && u < 1 - edge && b.p.y < g.box.y + 14 && b.p.y >= g.box.y - 1 - g.h[ny_col(u)] {
			if ny_land(b, u) do return true
		}
	}
	return b.p.y < low && b.t < 9
}

// Behind the new-chat page's words.
ny_sky :: proc(dl: ^Draw_List, sheet, box: Rect, th: ^Theme, dt: f32) {
	g := &g_ny
	g.home = ny_on()
	if !g.home || g_marks_still do return
	dt := min(dt, 0.05)
	lane := Rect{max(sheet.x, box.x - 190), sheet.y, 0, sheet.h}
	lane.w = min(sheet.x + sheet.w, box.x + box.w + 190) - lane.x
	low := min(sheet.y + sheet.h, box.y + 200)
	if !g.was_home && !ny_asleep() { // a page just opened: some of it is on its way down already
		g.flurry, g.due = NY_FLURRY, 0
		for _ in 0 ..< 26 do ny_put({lane.x + ny_rand() * lane.w, sheet.y + ny_rand() * max(box.y - sheet.y - 30, 0)}, {0, 60}, ny_span(1.6, 2.7), .Sky)
	}
	if g.flurry > 0 {
		g.flurry -= dt
		g.due += 13 * dt * wl_smooth(g.flurry / 1.5)
		for g.due >= 1 {
			g.due -= 1
			ny_put({lane.x + ny_rand() * lane.w, sheet.y - 4}, {0, 60}, ny_span(1.6, 2.7), .Sky)
		}
		g.busy = true
	}
	for i := 0; i < g.n; {
		b := &g.bits[i]
		if b.kind != .Sky {
			i += 1
			continue
		}
		g.busy = true
		if !ny_fall(b, dt, low) {
			g.n -= 1
			g.bits[i] = g.bits[g.n]
			continue
		}
		if b.kind == .Sky do ny_draw_bit(dl, b, b.p, 0.85 * wl_smooth((b.p.y - sheet.y) / 40) * wl_smooth((low - b.p.y) / 120), th)
		i += 1
	}
}

// What stands and lies on the composer, over it. The arguments are xm_composer's (christmas.odin);
// `title`: the new-chat page's heading, which the guests keep clear of.
ny_composer :: proc(dl: ^Draw_List, app: ^App_State, box, title: Rect, caret: [4]f32, n: int, whose: u64, bare: bool, mx, my: f32, th: ^Theme, dt: f32) {
	g := &g_ny
	sent, press := g.sent, app.mouse_down && !g.press
	g.sent, g.press = false, app.mouse_down
	g.up = true
	typed := g.whose == whose && n != g.len && n > 0
	g.len, g.whose = n, whose
	if !ny_on() || box.w < 80 do return
	dt := min(dt, 0.05)
	prev := g.box
	g.box, g.caret = box, caret
	if sent && !g_marks_still {
		from := prev.w > 0 ? prev : box
		ny_pop({from.x + from.w - 22, from.y + 4}, NY_POP, -2.85, -1.5, 760)
	}
	if typed && !g_marks_still do ny_kick(caret[0], 5, 60)
	near := !bare && !g_marks_still && my > box.y - 16 && my < box.y + 4 && mx > box.x && mx < box.x + box.w
	if near && g.mx > 0 && abs(mx - g.mx) > 0.5 {
		way := clamp((mx - g.mx) / max(dt, 0.004) * 0.35, -300, 300)
		ny_kick((mx + g.mx) * 0.5, abs(mx - g.mx) * 0.5 + 7, way)
	}
	g.mx = near ? mx : -1

	if g.home do ny_guests(dl, app, box, title, caret[0], n, typed, sent, press, mx, my, th, dt)
	lying := 0
	for i := g.n - 1; i >= 0; i -= 1 { // the oldest go when there are too many
		b := &g.bits[i]
		if b.kind != .Lying do continue
		lying += 1
		if lying > NY_LIE {
			c := ny_col(b.p.x)
			g.h[c] = max(g.h[c] - NY_BIT, 0)
			copy(g.bits[i:g.n - 1], g.bits[i + 1:g.n])
			g.n -= 1
			continue
		}
	}
	if g.settle < 1 {
		g.settle = min(g.settle + dt / 0.35, 1)
		g.busy = true
	}
	if !bare do for &b in g.bits[:g.n] do if b.kind == .Lying do ny_draw_bit(dl, &b, {box.x + b.p.x * box.w, box.y - b.p.y}, wl_smooth(g.settle), th)
}

@(private = "file")
ny_kick :: proc(x, wide, way: f32) {
	g := &g_ny
	for &b in g.bits[:g.n] do if b.kind == .Lying && abs(g.box.x + b.p.x * g.box.w - x) < wide {
		ny_lift(&b, {way * ny_span(0.6, 1.5) + ny_span(-30, 30), -ny_span(50, 150)})
		g.busy = true
	}
}

// ── Guests ──────────────────────────────────────────────────────────────────

@(private = "file")
NY_LOOKS := [NY_GUESTS]struct {
	size, askew, dir: f32, // dir: which way it lies, off the heading
	hue:              u8,
}{{1, 0.35, -1, 1}, {1.1, -0.45, 1, 3}, {0.92, 0.2, -1, 0}, {1.04, -0.7, 1, 2}, {0.9, -0.35, -1, 4}, {1.08, -0.3, 1, 1}, {0.96, 0.3, -1, 3}}

NY_SITS :: 2 // this one dozed off on its feet

// Where they stand: either side of the heading, and nearest it first.
@(private = "file")
ny_spots :: proc(box, title: Rect, out: ^[NY_GUESTS]f32) -> (n: int) {
	STEP :: f32(44)
	mid := box.x + box.w * 0.5
	reach := max(title.w * 0.5, 20) + 30
	for k in 0 ..< NY_GUESTS {
		x := mid + (k & 1 == 0 ? f32(-1) : 1) * (reach + STEP * f32(k / 2))
		if x < box.x + 24 || x > box.x + box.w - 24 do break
		out[n] = x
		n += 1
	}
	return
}

@(private = "file")
ny_meet :: proc(app: ^App_State, i: int) -> Logo_Kind {
	seen: [3]Logo_Kind
	n := 0
	next: for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Chat do continue
		l := app.sbg.logo[ai]
		if l == .None do l = .Claude
		for s in seen[:n] do if s == l do continue next
		seen[n] = l
		n += 1
		if n == len(seen) do break
	}
	if n == 0 do seen, n = {.Claude, .Codex, .None}, 2
	return seen[(i + i / 2) % n] // not all of one kind on one side
}

@(private = "file")
ny_guests :: proc(dl: ^Draw_List, app: ^App_State, box, title: Rect, caret_x: f32, n: int, typed, sent, press: bool, mx, my: f32, th: ^Theme, dt: f32) {
	g := &g_ny
	if sent do return // the page is gone: they leave with it (ny_air)
	spots: [NY_GUESTS]f32
	want := min(ny_spots(box, title, &spots), ny_guests_for(g.day, g.hour))
	opened := !g.was_home
	asleep := ny_asleep()
	if opened do g.snore = NY_SNORE
	if opened || want < g.guest_n do g.guest_n = min(g.met ? want : 0, want)
	g.leave = -1
	for g.guest_n < want { // come up from behind it, one after the other
		i := g.guest_n
		g.guests[i] = {logo = ny_meet(app, i), come = g_marks_still || asleep ? -1 : 0.25 + 0.16 * f32(opened ? i : 0)}
		g.guest_n += 1
	}
	if opened do for &q, i in g.guests[:g.guest_n] {
		if q.come < 0 || g.met do q = {logo = ny_meet(app, i), come = -1, down = asleep && i != NY_SITS ? 1 : 0, lean = asleep && i == NY_SITS ? -0.34 : 0}
	}
	if opened && g.met && !asleep && !g_marks_still && g.guest_n > 0 do g.guests[g.guest_n - 1].come = 0.4 // there is always one more
	g.met = g.met || g.guest_n > 0
	if g.snore > 0 && asleep && !g_marks_still {
		g.snore -= dt
		g.busy = true
	}
	for &q, i in g.guests[:g.guest_n] {
		look := NY_LOOKS[i]
		q.x = spots[i]
		over := abs(mx - q.x - look.dir * 14 * q.down) < 17 && my > box.y - 50 && my < box.y
		if !g_marks_still {
			if q.come >= 0 {
				if q.come == 0 do q.come = 0.001
				q.come -= dt
				g.busy = true
				if q.come > 0 do continue
				q.come, q.y, q.v = -1, 46, -300
			}
			if asleep {
				if (typed && abs(caret_x - q.x) < 24 || press && over) {
					if q.awake <= 0 do q.v = -80
					q.awake = NY_WAKE
				}
			} else {
				if typed && q.hop <= 0 && q.y == 0 do q.hop = 0.001 + abs(q.x - caret_x) / 800
				if press && over && q.y == 0 do q.v, q.spin = -225, math.TAU * (mx > q.x ? -1 : 1)
			}
			if q.hop > 0 {
				q.hop -= dt
				g.busy = true
				if q.hop <= 0 && q.y == 0 do q.v = -ny_span(50, 95)
			}
			if q.throw > 0 {
				q.throw -= dt
				g.busy = true
				if q.throw <= 0 {
					q.v = -ny_span(140, 190)
					ny_pop({q.x, box.y - 44}, 16, -2.4, -0.75, 300)
				}
			}
			if q.v != 0 || q.y != 0 {
				g.busy = true
				below := q.y > 0
				q.v += 640 * dt
				q.y += q.v * dt
				if q.v > 0 && q.y >= 0 && !(below && q.y > 0) do q.y, q.v = 0, 0
			}
			if q.spin != 0 {
				g.busy = true
				q.spin *= math.exp(-dt * 5)
				if abs(q.spin) < 0.02 do q.spin = 0
			}
			lean: f32 = asleep ? i == NY_SITS ? -0.34 : 0 : n > 0 ? clamp((caret_x - q.x) / 260, -0.28, 0.28) : 0
			if q.awake > 0 {
				q.awake -= dt
				g.busy = true
				lean = math.sin(q.awake * 5) * 0.08
				if q.awake <= 0 do g.snore = max(g.snore, 4)
			}
			q.lean += (lean - q.lean) * ease_k(dt, 0.12)
			if abs(lean - q.lean) < 0.004 do q.lean = lean
			else do g.busy = true
			down: f32 = asleep && q.awake <= 0 && i != NY_SITS ? 1 : 0
			q.down += (down - q.down) * ease_k(dt, down > 0 ? 0.28 : 0.09)
			if abs(down - q.down) < 0.004 do q.down = down
			else do g.busy = true
		}
		old := dl.clip
		if q.y > 0 { // still behind the composer
			c := old.w > 0 ? old : Rect{0, 0, 1e5, 1e5}
			dl.clip = {c.x, c.y, c.w, max(box.y - c.y, 0)}
		}
		ny_guest(dl, &q, i, box.y, 1, th)
		dl.clip = old
		if asleep && q.awake <= 0 && g.snore > 0 && !g_marks_still && (i == NY_SITS || i == 3) do ny_snore(dl, q.x + (i == NY_SITS ? -14 : look.dir * 20), box.y - (i == NY_SITS ? 40 : 26), i == NY_SITS ? -1 : 1, th)
	}
	g.leave_y, g.leave_n = box.y, g.guest_n
}

@(private = "file")
ny_snore :: proc(dl: ^Draw_List, x, y, way: f32, th: ^Theme) { // away from the heading
	t := NY_SNORE - g_ny.snore + way * 0.5 + 0.5
	u := math.mod(t, 2.4) / 2.4
	c := th.text_secondary
	c[3] *= math.sin(u * math.PI) * 0.8 * wl_smooth(g_ny.snore / 1.2)
	if c[3] < 0.01 do return
	draw_text(dl, "z", x + math.sin(t * 2.4) * 3 + way * u * 14, y - u * 34, 9.5 + math.floor(u * 5), c, .Medium)
}

// One of them, its feet at (q.x, feet + q.y).
@(private = "file")
ny_guest :: proc(dl: ^Draw_List, q: ^Ny_Guest, i: int, feet, a: f32, th: ^Theme) {
	look := NY_LOOKS[i]
	k := look.size * 0.84
	at :: proc(o: [2]f32, turn, k: f32, p: [2]f32) -> [2]f32 {
		s, c := math.sin(turn), math.cos(turn)
		return o + [2]f32{p.x * c - p.y * s, p.x * s + p.y * c} * k
	}
	turn := q.down * 1.5 * look.dir + q.lean
	o := [2]f32{q.x, feet + q.y - q.down * 12 * k}
	page := blades_panel_theme(th) // skin_blades.odin: the page is the coloured panel
	ink := skin_logo_tone(&page, agent_logo_tint(q.logo, &page), true)
	ink[3] *= a
	for s in ([2]f32{-1, 1}) { // legs, bent a little in the air
		bend: f32 = q.y < -2 ? 3 : 0
		hip, foot := at(o, turn, k, {s * 2.8, -14}), at(o, turn, k, {s * 4 + bend * s, -bend * 0.6})
		draw_line_piece(dl, hip, foot, 1.6, 1.6, 0, 0, 1, ink)
		draw_line_piece(dl, foot + (foot - hip) * 0.04, at(o, turn, k, {s * 4 + bend * s + 3, -bend * 0.6}), 1.6, 1.6, 0, 0, 1, ink)
	}
	mid := at(o, turn, k, {0, -24})
	breath: f32 = q.down > 0.5 && !g_marks_still ? 1 + 0.03 * math.sin((NY_SNORE - g_ny.snore) * 2.6 + f32(i) * 1.7) * wl_smooth(g_ny.snore / 1.5) : 1
	draw_agent_logo(dl, q.logo, mid.x, mid.y, math.round(27 * k), ink, turn + q.spin, breath)
	ht := turn + q.spin + look.askew * q.down
	hk := k * 1.28
	hat := NY_HUES[look.hue]
	hat[3] = a
	base, tip := at(mid, ht, hk, {0, -8.2}), at(mid, ht, hk, {0, -22.5})
	draw_line_piece(dl, base, tip, 12.5 * hk, 0.6, 0, 0, 1, hat)
	shade := Color{0, 0, 0, 0.13 * a} // its far side
	draw_line_piece(dl, at(mid, ht, hk, {3.7, -8.2}), at(mid, ht, hk, {0.2, -21}), 5 * hk, 0.4, 0, 0, 1, shade)
	stripe := Color{1, 1, 1, 0.55 * a}
	draw_line_piece(dl, at(mid, ht, hk, {-3.9, -12.4}), at(mid, ht, hk, {3.7, -13.4}), 1.5 * hk, 1.5 * hk, 0, 0, 1, stripe)
	pom := 2.2 * hk
	fluff := th.dark ? Color{1, 1, 1, a} : Color{0.99, 0.86, 0.60, a}
	draw_rect(dl, Rect{tip.x - pom, tip.y - pom, pom * 2, pom * 2}, fluff, pom)
}

// ── The sparkler ────────────────────────────────────────────────────────────

@(private = "file")
ny_gold :: proc(heat: f32, th: ^Theme) -> Color {
	if !th.dark do return mix_rgb({0.80, 0.36, 0.02, 1}, {0.98, 0.62, 0.06, 1}, heat, 1)
	return heat > 0.6 ? mix_rgb({1, 0.80, 0.42, 1}, {1, 0.97, 0.87, 1}, (heat - 0.6) / 0.4, 1) : mix_rgb({1, 0.58, 0.24, 1}, {1, 0.80, 0.42, 1}, heat / 0.6, 1)
}

@(private = "file")
ny_sparks :: proc(at: [2]f32, n: int, speed: f32) {
	g := &g_ny
	for _ in 0 ..< n {
		if g.spark_n >= len(g.sparks) do return
		a, s := ny_rand() * math.TAU, ny_span(speed * 0.2, speed)
		g.sparks[g.spark_n] = {p = at, v = {math.cos(a) * s, math.sin(a) * s - 20}, life = ny_span(0.16, 0.5)}
		g.spark_n += 1
	}
}

// draw_ff_multiline_input, before the composer's lines: what was typed since the last frame.
ny_typed :: proc(field: ^Text_Field, full: string, caret: int, plain: bool) {
	g := &g_ny
	if field != &g_app.composer_field do return
	was_len, was_at := g.hot_len, g.hot_at
	g.hot_len, g.hot_at = len(full), caret
	if !g.home || !ny_on() || g_marks_still || !plain {
		g.hot_n = 0
		return
	}
	delta := len(full) - was_len
	if delta == 0 do return
	typed := delta > 0 && delta <= COMPOSER_TYPE_MAX_BYTES && caret == was_at + delta
	back := delta < 0 && caret == was_at + delta
	if !typed && !back { // a paste, undo, another draft
		g.hot_n = 0
		return
	}
	n := 0
	for h in g.hot[:g.hot_n] {
		h := h
		if typed && h.start >= was_at do h.start, h.end = h.start + delta, h.end + delta
		if back {
			if h.start >= was_at do h.start, h.end = h.start + delta, h.end + delta
			else if h.end > caret do continue
		}
		g.hot[n] = h
		n += 1
	}
	g.hot_n = n
	if !typed || len(strings.trim_space(full[was_at:caret])) == 0 do return
	if g.hot_n == len(g.hot) {
		copy(g.hot[:g.hot_n - 1], g.hot[1:])
		g.hot_n -= 1
	}
	g.hot[g.hot_n] = {start = was_at, end = caret}
	g.hot_n += 1
	g.lit = NY_LIT
}

// The line full[ls:le], drawn as dl.quads[q0:dl.count]: its new letters are still hot.
ny_line :: proc(dl: ^Draw_List, q0: i32, field: ^Text_Field, full: string, ls, le: int, x: f32, line: Rect, pt: f32, th: ^Theme) {
	g := &g_ny
	if g.hot_n == 0 || field != &g_app.composer_field do return
	q1 := dl.count
	for h in g.hot[:g.hot_n] {
		s0, s1 := max(h.start, ls), min(h.end, le)
		if s1 <= s0 do continue
		x0, x1 := x + composer_line_x_at(field, full, ls, s0, pt), x + composer_line_x_at(field, full, ls, s1, pt)
		heat := 1 - clamp(h.t / NY_HOT, 0, 1)
		c := ny_gold(heat, th)
		k := wl_smooth(heat * 1.6)
		for &q in dl.quads[q0:q1] {
			mid := q.x + q.w * 0.5
			if q.kind < 0.5 || q.kind > 1.5 || mid < x0 || mid >= x1 do continue
			q.r += (c[0] - q.r) * k
			q.g += (c[1] - q.g) * k
			q.b += (c[2] - q.b) * k
		}
		glow := Color{1, 0.60, 0.18, (th.dark ? 0.30 : 0.16) * heat * heat}
		if glow[3] > 0.01 do draw_shadow(dl, Rect{x0, line.y + line.h * 0.28, x1 - x0, line.h * 0.44}, 4, 9, 0, glow)
	}
}

@(private = "file")
ny_spark_step :: proc(dl: ^Draw_List, th: ^Theme, dt: f32) {
	g := &g_ny
	if g.lit > 0 && g.home && g.up {
		at := [2]f32{g.caret[0] + 1, g.caret[1] + g.caret[3] * 0.4}
		if g.lit == NY_LIT do ny_sparks(at, 8, 140)
		else if ny_rand() < dt * 55 do ny_sparks(at, 2, 120)
		k := wl_smooth(g.lit / NY_LIT * 1.4)
		flick := 0.8 + 0.2 * ny_rand()
		draw_shadow(dl, Rect{at.x - 5, at.y - 5, 10, 10}, 5, 16, 0, Color{1, 0.62, 0.2, (th.dark ? 0.75 : 0.5) * k * flick})
		draw_shadow(dl, Rect{at.x - 2, at.y - 2, 4, 4}, 2, 5, 0, th.dark ? Color{1, 0.97, 0.85, k} : Color{1, 0.75, 0.2, k})
		g.lit -= dt
		g.busy = true
	} else do g.lit = 0
	n := 0
	for h in g.hot[:g.hot_n] do if h.t + dt < NY_HOT {
		g.hot[n] = {h.start, h.end, h.t + dt}
		n += 1
	}
	g.hot_n = n
	if n > 0 do g.busy = true
	for i := 0; i < g.spark_n; {
		s := &g.sparks[i]
		s.t += dt
		if s.t >= s.life {
			g.spark_n -= 1
			g.sparks[i] = g.sparks[g.spark_n]
			continue
		}
		s.v *= math.exp(-dt * 3)
		s.v.y += 240 * dt
		s.p += s.v * dt
		if !s.split && s.t > s.life * 0.7 { // some burst once more
			s.split = true
			if ny_rand() < 0.35 do for _ in 0 ..< 3 do if g.spark_n < len(g.sparks) {
				g.sparks[g.spark_n] = {p = s.p, v = {ny_span(-60, 60), ny_span(-60, 40)}, life = 0.16, split = true}
				g.spark_n += 1
			}
		}
		u := 1 - s.t / s.life
		c := ny_gold(u, th)
		c[3] = u
		draw_line_piece(dl, s.p, s.p - s.v * 0.032 - {0, 0.5}, 1.2, 0.8, 0, 0, 1, c)
		g.busy = true
		i += 1
	}
}

// ── Over the sheet ──────────────────────────────────────────────────────────

ny_air :: proc(dl: ^Draw_List, sheet: Rect, th: ^Theme, dt: f32) {
	g := &g_ny
	g.aired = true
	if !ny_on() || g_marks_still do return
	dt := min(dt, 0.05)
	old := clip_push(dl, sheet)
	defer dl.clip = old
	if g.leave >= 0 && g.leave_n > 0 && !g.home {
		g.leave += dt
		for &q, i in g.guests[:g.leave_n] {
			if q.come >= 0 do continue
			q.v += 640 * dt
			q.y += q.v * dt
			ny_guest(dl, &q, i, g.leave_y, 1 - wl_smooth(g.leave / 0.4), th)
		}
		if g.leave > 0.4 do g.leave, g.leave_n, g.guest_n = -1, 0, 0
		g.busy = true
	}
	if g.midnight > 0 {
		g.midnight -= dt
		g.busy = true
		if g.up && g.box.w > 80 {
			g.due += 60 * dt * wl_smooth(g.midnight / 2)
			for g.due >= 1 {
				g.due -= 1
				ny_put({sheet.x + ny_rand() * sheet.w, sheet.y - 4}, {0, 70}, ny_span(1.9, 3.3))
			}
		}
	}
	low := sheet.y + sheet.h
	if g.home do low = min(low, g.box.y + 260)
	for i := 0; i < g.n; {
		b := &g.bits[i]
		if b.kind != .Air {
			i += 1
			continue
		}
		g.busy = true
		if !ny_fall(b, dt, low) {
			g.n -= 1
			g.bits[i] = g.bits[g.n]
			continue
		}
		if b.kind == .Air do ny_draw_bit(dl, b, b.p, wl_smooth((low - b.p.y) / 60), th)
		i += 1
	}
	ny_spark_step(dl, th, dt)
}

// submit_prompt: a popper, and the guests throw theirs.
ny_send :: proc() {
	g := &g_ny
	g.sent = true
	if !ny_on() || g_marks_still || !g.was_home || g.leave_n == 0 do return
	g.leave, g.settle = 0, 0
	for &q in g.guests[:g.leave_n] do if q.come < 0 {
		if q.down > 0.5 do continue
		q.v = -ny_span(150, 200)
		ny_pop({q.x, g.leave_y - 44}, 14, -2.4, -0.75, 300)
	}
	at := [2]f32{g.caret[0], g.caret[1] + g.caret[3] * 0.5}
	for h in g.hot[:g.hot_n] do ny_sparks(at - {ny_rand() * f32(g.hot_n) * 6, 0}, 2, 100 * (1 - h.t / NY_HOT) + 20)
	g.hot_n = 0
}

// ── The mirror ball ─────────────────────────────────────────────────────────

// The open chat's agent went on to its next step (turn_pages.odin).
ny_step :: proc() {
	g_ny.push = true
}

// In the header, left of `right`. Returns what is left of the header.
ny_ball :: proc(dl: ^Draw_List, app: ^App_State, agent: int, sheet: Rect, hdr_h, right: f32, th: ^Theme, dt: f32) -> f32 {
	g := &g_ny
	push := g.push
	g.push = false
	if !ny_on() || agent < 0 || agent >= app.agent_count || row_kind(&app.agents[agent]) != .Chat do return right
	a := &app.agents[agent]
	dt := min(dt, 0.05)
	of := ca_mark_key_for(agent_id(a))
	want: f32 = sbg_slot_kind(resolve_agent_status(a), false) == .Working ? 1 : 0
	if of != g.ball_of || g_marks_still {
		g.ball_of, g.ball, g.ball_v, g.speed = of, want, 0, 0
	}
	if g.ball != want || g.ball_v != 0 {
		if g.ball == 0 do g.speed = 3
		g.ball_v += ((want - g.ball) * 60 - g.ball_v * 11) * dt
		g.ball += g.ball_v * dt
		if abs(want - g.ball) < 0.004 && abs(g.ball_v) < 0.02 do g.ball, g.ball_v = want, 0
		g.busy = true
	}
	if g.ball <= 0 do return right
	if push && !g_marks_still do g.speed = min(g.speed + 2.4, 3.6)
	if g.speed > 0 {
		g.turn = math.mod(g.turn + g.speed * dt, math.TAU)
		g.speed *= math.exp(-dt * 1.1)
		if g.speed < 0.12 do g.speed = 0
		g.busy = true
	}
	R :: NY_BALL_R
	c := [2]f32{right - 13, sheet.y - R - 4 + (hdr_h * 0.5 + R + 5) * g.ball}
	old := clip_push(dl, Rect{sheet.x, sheet.y, sheet.w, min(sheet.h, hdr_h + 230)})
	defer dl.clip = old
	ROWS :: 7
	light := wl_smooth((g.speed - 0.12) / 1.1) * clamp(g.ball, 0, 1)
	for pass in 0 ..< 2 {
		if pass == 1 {
			string_ := th.text_muted
			draw_line_piece(dl, {c.x, sheet.y}, {c.x, c.y - R}, 1, 1, 0, 0, 1, string_)
			draw_rect(dl, Rect{c.x - 1.5, c.y - R - 1.5, 3, 2.5}, string_, 0.5)
			draw_rect(dl, Rect{c.x - R, c.y - R, R * 2, R * 2}, th.dark ? Color{0.20, 0.20, 0.24, 1} : Color{0.42, 0.44, 0.50, 1}, R)
		} else if light < 0.01 do continue
		for row in 0 ..< ROWS {
			lat := (f32(row) + 0.5) / ROWS * math.PI - math.PI * 0.5
			cosl, ny := math.cos(lat), math.sin(lat)
			cols := max(int(math.round(15 * cosl)), 4)
			for col in 0 ..< cols {
				seed := hash_u32(u32(row * 31 + col + 1))
				own := hash_unit(seed)
				lon := math.mod(f32(col) / f32(cols) * math.TAU + g.turn, math.TAU)
				nx, nz := cosl * math.sin(lon), cosl * math.cos(lon)
				tint := own > 0.55 ? NY_HUES[int(own * 97) % 5] : Color{1, 1, 1, 1}
				if pass == 0 { // what it throws, on the chat behind it
					if nz < 0.22 do continue
					p := c + [2]f32{nx / nz * 125 + (hash_unit(hash_u32(seed)) - 0.5) * 26, (ny / nz * 0.75 + 0.8) * 88 + (own - 0.5) * 26}
					w, h := 5 * math.pow(1 / nz, 0.8), 4.4 * math.pow(1 / nz, 0.5)
					tint[3] = light * (th.dark ? 0.20 : 0.26) * wl_smooth((nz - 0.22) * 3.5) * wl_smooth((hdr_h + 225 - (p.y - sheet.y)) / 90)
					if !th.dark && own <= 0.55 do tint = {0.98, 0.80, 0.36, tint[3]}
					tint[3] *= 0.4 // three, one in the other: a soft edge
					for k in 0 ..< 3 do draw_rect(dl, Rect{p.x - w + f32(k), p.y - h + f32(k), (w - f32(k)) * 2, (h - f32(k)) * 2}, tint, 3)
					continue
				}
				if nz < 0.05 do continue
				w, h := max(R * cosl * math.TAU / f32(cols) * math.cos(lon) * 0.80, 0.4), R * math.PI / ROWS * cosl * 0.5 + 0.9
				shine := clamp(0.50 - nx * 0.28 - ny * 0.30 + (own - 0.5) * 0.55, 0.12, 1)
				glint := math.pow(max(math.sin(lon * 2 + own * 30), 0), 10)
				t := Color{0, 0, 0, 1}
				lo: f32 = th.dark ? 0.30 : 0.46
				for ch in 0 ..< 3 do t[ch] = clamp(lo + (0.92 - lo) * shine + (ch == 2 ? f32(0.03) : 0), 0, 1) * (1 - glint) + tint[ch] * glint
				draw_rect(dl, Rect{c.x + nx * R - w * 0.5, c.y + ny * R - h * 0.5, w, h}, t, 0.3)
			}
		}
	}
	return right - NY_BALL_ROOM * clamp(g.ball * 1.4, 0, 1)
}

// End of app_frame. True while something moves.
ny_frame_end :: proc() -> bool {
	g := &g_ny
	if !g.home || !g.up || !g.aired do for i := 0; i < g.n; { // what fell where it isn't drawn any more
		k := g.bits[i].kind
		if k == .Sky && !g.home || k == .Air && !(g.up && g.aired) {
			g.n -= 1
			g.bits[i] = g.bits[g.n]
		} else do i += 1
	}
	if !g.up do g.sent, g.mx = false, -1
	if !g.aired do g.leave, g.leave_n, g.spark_n, g.hot_n, g.lit = -1, 0, 0, 0, 0
	g.was_home = g.home
	g.home, g.up, g.aired = false, false, false
	g.moved = g.busy && ny_on()
	g.busy = false
	return g.moved
}
