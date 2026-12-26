package diri

import "core:math"
import "core:time"

// ── Christmas in the app ─────────────────────────────────────────────────────
// From 20 to 26 December, by the computer's own calendar:
//
//   The composer. Opening a new chat brings a few seconds of snow, and some of it settles on the
//   box. Typing ploughs through it at the caret: what is thrown up comes down again a little further
//   along. The pointer brushes it off. Sending shakes it all off, from the send button outwards, and
//   the message is a snowball: packed, thrown and splat, it opens as its bubble (one that
//   has to wait for the agent just trails snow). It lies on whatever chat's
//   composer is up (not on the small ones of a split), and slowly builds again while the window is drawing anyway.
//
//   The sidebar. A string of lights hangs down its edge, a bulb for each chat; a bulb is lit while
//   that chat's agent works, and steady, so a working agent costs no frames. When an agent is done a
//   run of light goes along the string from its bulb. Closing a chat drops its bulb.
//
//   Mentions. An agent or a chat that is mentioned gets a Santa hat, dropped on its pill; a file, a
//   project or a pull request is tied with a ribbon. Sent messages keep them.
//
// Cost: no frames at rest. Snow in the air asks for them until it has landed. Reduce Motion: the
// snow lies there and nothing falls. Settings › Appearance has a switch, there only that week.
// The snow on the box is shader kind 28 (shader.metal, plat/quad.shader), one quad per column; the
// hat and the bow are kind 29, the snowball and its splat kind 30.

XM_FROM, XM_TILL :: 20, 26 // December
XM_COL :: f32(8) // points a column of snow is wide, at least
XM_COLS :: 128
XM_DEEP :: f32(7.5) // where it stops piling up
XM_FLURRY :: f32(4) // seconds it snows
XM_RATE :: f32(34) // flakes a second
XM_KIND :: f32(28)
XM_DRESS_KIND :: f32(29)
XM_BALL_KIND :: f32(30)
XM_PACK :: f32(0.10) // the words go into the ball
XM_HIT :: f32(0.44) // it is where it was thrown
XM_THROW_DUR :: f32(0.86) // the snow round the bubble has slid off
XM_SPLAT :: f32(26) // points round the bubble the shader has for it
XM_DRESS_DUR :: f32(0.7) // a hat falls and settles
XM_RUN_SPEED :: f32(620) // points a second, the light along the string
XM_RUN_DUR :: f32(2)
XM_RUN_REST :: f64(10) // with many agents one is always finishing: not every one gets it
XM_BULBS :: 96 // on screen at once
XM_ROOM :: f32(12) // above the box, for the snow

@(private = "file")
Xm_Flake_Kind :: enum u8 {
	Far, // falls behind everything
	Near, // falls on the box
	Grain, // thrown up by typing
	Shed, // shaken off by sending
	Puff, // off a message on its way, and where one lands
}

@(private = "file")
Xm_Flake :: struct {
	p, v:  [2]f32,
	r:     f32,
	a:     f32,
	t:     f32, // seconds it has been there; below 0 it hasn't let go yet
	phase: f32,
	kind:  Xm_Flake_Kind,
}

@(private = "file")
Xm_Lamp :: struct {
	key:   u64,
	level: f32,
	lit:   bool,
	since: f32, // since it was switched on
	at:    [2]f32, // where it hangs
	color: int,
	seen:  bool,
}

@(private = "file")
Xm_Fall :: struct { // a bulb off the string
	at, v: [2]f32,
	color: int,
	t:     f32,
}

@(private = "file")
Xm_Dress :: struct { // a mention in the composer that has its hat or bow
	key:  u64, // its words, and where it starts: it is the same one while either stays
	pos:  int,
	t:    f32,
	seen: bool,
}

Xm_State :: struct {
	off:       bool, // the person turned it off (prefs: christmas_off)
	held:      bool, // tests and renders say themselves whether it is Christmas
	on:        bool,
	checked:   f64, // when the calendar was last read
	seed:      u64,
	h:         [XM_COLS]f32, // snow on the box, points
	box:       Rect,
	cols:      int,
	was_home:  bool,
	len:       int, // of the draft, last frame
	whose:     u64, // the chat that draft is for
	sent:      bool, // a prompt just went out (submit_prompt)
	flurry:    f32, // seconds left
	due:       f32, // flakes owed
	flakes:    [640]Xm_Flake,
	n:         int,
	lamps:     [XM_BULBS]Xm_Lamp,
	lamp_n:    int,
	busy:      bool, // it wants another frame
	up:        bool, // a composer was drawn this frame
	aired:     bool, // xm_air ran this frame
	mx:        f32, // the pointer last frame, where it can brush the snow (else below 0)
	run:       bool, // light is going along the string
	run_t:     f32,
	run_y:     f32, // from here
	run_at:    f64, // when it last set off
	hits:      int, // messages thrown: each splat is another
	over:      [4]Rect, // the last bubbles that were hit: what falls passes behind them
	falls:     [8]Xm_Fall,
	fall_n:    int,
	dress:     [24]Xm_Dress,
	dress_n:   int,
}

g_xm: Xm_State

// Settings › Appearance: the row's title and its tooltip.
XM_SETTING := [Locale][2]string{
	.EN = {"Snow and lights", "Until 26 December"},
	.ES = {"Nieve y luces", "Hasta el 26 de diciembre"},
	.ZH = {"雪花和彩灯", "到 12 月 26 日"},
	.JA = {"雪とライト", "12月26日まで"},
	.KO = {"눈과 조명", "12월 26일까지"},
}

xm_season :: proc(unix, offset: i64) -> bool {
	_, m, d := sched_civil_from_days(sched_floor_div(unix + offset, 86400))
	return m == 12 && d >= XM_FROM && d <= XM_TILL
}

// Whether the calendar says so, switch or no switch.
xm_in_season :: proc() -> bool {
	g := &g_xm
	when !ODIN_TEST {
		if !g.held && !g_welcome_headless && (g.checked == 0 || g_frame_now - g.checked > 60) {
			unix := time.time_to_unix(time.now())
			on := xm_season(unix, sched_local_offset(unix, nil))
			if on && !g.on do xm_snowed()
			g.on, g.checked = on, max(g_frame_now, 0.001)
		}
	}
	return g.on
}

xm_on :: proc() -> bool {
	return xm_in_season() && !g_xm.off
}

// It has been snowing for a while.
xm_snowed :: proc() {
	for &h, i in g_xm.h do h = 4 * xm_drift(f32(i))
}

@(private = "file")
xm_rand :: proc() -> f32 {
	return hash_unit(u32(splitmix64(&g_xm.seed) >> 32))
}

// Wind leaves it uneven: about 0.55 .. 1.
@(private = "file")
xm_drift :: proc(i: f32) -> f32 {
	return 0.78 + 0.14 * math.sin(i * 0.21 + 1.3) + 0.08 * math.sin(i * 0.53)
}

// None on the round corners, where it would slide off.
@(private = "file")
xm_ends :: proc(x, w: f32) -> f32 {
	return wl_smooth((min(x, w - x) - 7) / 26)
}

@(private = "file")
xm_put :: proc(f: Xm_Flake) {
	g := &g_xm
	if g.n >= len(g.flakes) do return
	g.flakes[g.n] = f
	g.n += 1
}

// Lays `much` (points over one column) down at x, rolling to the lower neighbours when it's steep.
@(private = "file")
xm_lay :: proc(x, much: f32) {
	g := &g_xm
	if g.cols < 3 do return
	cw := g.box.w / f32(g.cols)
	i := clamp(int((x - g.box.x) / cw), 1, g.cols - 2)
	for _ in 0 ..< 4 {
		if g.h[i - 1] < g.h[i] - 0.6 && i > 1 do i -= 1
		else if g.h[i + 1] < g.h[i] - 0.6 && i < g.cols - 2 do i += 1
		else do break
	}
	deep := XM_DEEP * xm_drift(f32(i))
	for k in -1 ..= 1 do g.h[i + k] = min(g.h[i + k] + much * (k == 0 ? 0.5 : 0.25), max(deep, g.h[i + k]))
}

@(private = "file")
xm_top :: proc(x: f32) -> f32 { // of the snow at x
	g := &g_xm
	if g.cols < 1 || x < g.box.x || x > g.box.x + g.box.w do return 1e6
	i := clamp(int((x - g.box.x) / g.box.w * f32(g.cols)), 0, g.cols - 1)
	return g.box.y - g.h[i] * xm_ends(x - g.box.x, g.box.w)
}

@(private = "file")
xm_ink :: proc(th: ^Theme) -> Color {
	return th.dark ? Color{0.92, 0.95, 1, 1} : Color{0.60, 0.69, 0.82, 1}
}

@(private = "file")
xm_draw_flake :: proc(dl: ^Draw_List, f: ^Xm_Flake, a: f32, th: ^Theme) {
	if a < 0.01 do return
	c := xm_ink(th)
	c[3] = a
	draw_rect(dl, Rect{f.p.x - f.r, f.p.y - f.r, f.r * 2, f.r * 2}, c, f.r)
}

// The snow in the air over the new-chat page, drawn before its words so it falls behind them.
xm_sky :: proc(dl: ^Draw_List, sheet: Rect, box: Rect, th: ^Theme, dt: f32) {
	g := &g_xm
	if !xm_on() || g_marks_still do return
	dt := min(dt, 0.05)
	lane := Rect{max(sheet.x, box.x - 190), sheet.y, 0, sheet.h}
	lane.w = min(sheet.x + sheet.w, box.x + box.w + 190) - lane.x
	low := min(sheet.y + sheet.h, box.y + 200)
	spawn :: proc(lane, box: Rect, y: f32) {
		near := xm_rand() < 0.45
		x := near ? box.x + 16 + xm_rand() * (box.w - 32) : lane.x + xm_rand() * lane.w
		size := near ? 1.1 + xm_rand() * 0.9 : 0.6 + xm_rand() * 0.8
		xm_put({p = {x, y}, v = {0, 52 + size * 26}, r = size, a = near ? 0.9 : 0.4, phase = xm_rand() * 7, kind = near ? .Near : .Far})
	}
	if !g.was_home { // a page just opened: some of it is on its way down already
		g.flurry, g.due = XM_FLURRY, 0
		for _ in 0 ..< 70 do spawn(lane, box, sheet.y + xm_rand() * max(box.y - sheet.y - 30, 0))
	}
	g.was_home = true
	if g.flurry > 0 {
		g.flurry -= dt
		g.due += XM_RATE * dt * wl_smooth(g.flurry / 1.5)
		for g.due >= 1 {
			g.due -= 1
			spawn(lane, box, sheet.y - 4)
		}
	}
	for i := 0; i < g.n; {
		f := &g.flakes[i]
		if f.kind != .Near && f.kind != .Far {
			i += 1
			continue
		}
		f.t += dt
		f.p.y += f.v.y * dt
		f.p.x += math.sin(f.t * 1.1 + f.phase) * 9 * dt
		landed := f.kind == .Near && f.p.y >= xm_top(f.p.x)
		if landed do xm_lay(f.p.x, 1.5 + f.r)
		if landed || f.p.y > low {
			g.n -= 1
			g.flakes[i] = g.flakes[g.n]
			continue
		}
		a := f.a * wl_smooth(f.t / 0.7) * wl_smooth((f.p.y - sheet.y) / 60) * wl_smooth((low - f.p.y) / 120)
		xm_draw_flake(dl, f, a, th)
		g.busy = true
		i += 1
	}
	if g.flurry > 0 do g.busy = true
}

// The snow on the composer, over the box. `caret_x` is where the next letter goes, `n` the draft's
// length, `whose` its chat. `bare`: something else stands on the box, so there is no room for snow.
xm_composer :: proc(dl: ^Draw_List, box: Rect, radius: f32, caret_x: f32, n: int, whose: u64, bare: bool, mx, my: f32, th: ^Theme, dt: f32) {
	g := &g_xm
	sent := g.sent
	g.sent = false
	g.up = true
	was, same := g.len, g.whose == whose
	g.len, g.whose = n, whose
	if !xm_on() || box.w < 80 do return
	dt := min(dt, 0.05)
	cols := clamp(int(box.w / XM_COL), 3, XM_COLS)
	if cols != g.cols && g.cols > 0 { // another width: the same drift, stretched
		old := g.h
		for &h, i in g.h[:cols] do h = old[clamp(i * g.cols / cols, 0, g.cols - 1)]
	}
	prev := g.box
	g.box, g.cols = box, cols
	cw := box.w / f32(cols)

	if g_marks_still {
		// lies there
	} else if sent { // it all comes off where the box was, from the send button outwards
		at := prev.w > 0 ? prev : box
		cw := at.w / f32(cols)
		for &h, i in g.h[:cols] {
			x := at.x + (f32(i) + 0.5) * cw
			depth := h * xm_ends(x - at.x, at.w)
			h = 0
			for _ in 0 ..< int(depth * 0.85 + xm_rand()) {
				small := xm_rand()
				xm_put({
					p = {x + (xm_rand() - 0.5) * cw, at.y - xm_rand() * depth}, v = {(xm_rand() - 0.62) * 90, 10 - xm_rand() * 110},
					r = 0.5 + small * small * 1.8, a = 0.95, t = -(at.x + at.w - x) / 2600, kind = .Shed,
				})
			}
		}
	} else if same && n != was && n > 0 && caret_x > box.x && caret_x < box.x + box.w { // ploughing, forwards
		c := clamp(int((caret_x - box.x) / cw), 1, cols - 2)
		for i in max(c - 1, 0) ..= min(c + 1, cols - 1) {
			up := g.h[i] * (i == c ? 0.75 : 0.35)
			if up < 0.35 do continue
			g.h[i] -= up
			bits := 1 + int(up * 0.9)
			for _ in 0 ..< bits do xm_put({
				p = {box.x + (f32(i) + xm_rand()) * cw, box.y - g.h[i] - 1}, v = {(xm_rand() - 0.12) * 150, -70 - xm_rand() * 80},
				r = 0.7 + xm_rand() * 0.8, a = up / f32(bits), kind = .Grain, // a: how much of the drift it is
			})
		}
	}
	// The pointer, going over the edge: what it passes is flicked the way it goes.
	near := !bare && !g_marks_still && my > box.y - 11 && my < box.y + 4 && mx > box.x && mx < box.x + box.w
	if near && g.mx > 0 && abs(mx - g.mx) > 0.5 {
		a, b := min(mx, g.mx), max(mx, g.mx)
		way: f32 = mx > g.mx ? 1 : -1
		push := min(abs(mx - g.mx) / max(dt, 0.004), 900) * 0.18
		for i in clamp(int((a - box.x) / cw), 0, cols - 1) ..= clamp(int((b - box.x) / cw), 0, cols - 1) {
			up := g.h[i] * 0.7
			if up < 0.35 do continue
			g.h[i] -= up
			bits := 1 + int(up * 0.9)
			for _ in 0 ..< bits do xm_put({
				p = {box.x + (f32(i) + xm_rand()) * cw, box.y - g.h[i] - 1}, v = {way * (40 + push * (0.4 + xm_rand())), -50 - xm_rand() * 90},
				r = 0.7 + xm_rand() * 0.9, a = up / f32(bits), kind = .Grain,
			})
		}
	}
	g.mx = near ? mx : -1
	if !g_marks_still do for i in 0 ..< cols do if g.h[i] < XM_DEEP * 0.55 * xm_drift(f32(i)) do g.h[i] += 0.05 * dt

	if !bare do for i in 0 ..< cols {
		at :: proc(g: ^Xm_State, i: int, cw: f32) -> f32 {
			k := clamp(i, 0, g.cols - 1)
			return g.h[k] * xm_ends((f32(k) + 0.5) * cw, g.box.w)
		}
		// Heights are at the columns' middles; a quad runs from one middle to the next.
		if i == cols - 1 do break
		h0, h1, h2, h3 := at(g, i - 1, cw), at(g, i, cw), at(g, i + 1, cw), at(g, i + 2, cw)
		if h1 < 0.15 && h2 < 0.15 do continue
		x := (f32(i) + 0.5) * cw
		// Whole points: quads start on whole pixels, and a fraction would leave gaps between them.
		x0, x1 := math.floor(box.x + x), math.floor(box.x + x + cw)
		dark: f32 = th.dark ? 1 : 0
		draw_push(dl, Quad{
			x = x0, y = box.y - XM_ROOM, w = x1 - x0, h = XM_ROOM + radius,
			r = 1, g = 1, b = 1, a = 1,
			border_r = h0, border_g = h1, border_b = h2, border_a = h3,
			corner_radius = radius, border_width = x0 - box.x, shadow_blur = box.w,
			kind = XM_KIND,
			u0 = dark, u1 = dark,
		})
	}

	for i := 0; i < g.n; {
		f := &g.flakes[i]
		if f.kind != .Grain && f.kind != .Shed {
			i += 1
			continue
		}
		f.t += dt
		g.busy = true
		if f.t < 0 {
			if !bare do xm_draw_flake(dl, f, f.a, th)
			i += 1
			continue
		}
		f.v.y += (f.kind == .Grain ? 620 : 430) * dt
		f.p += f.v * dt
		gone := f.t > 0.9
		a: f32 = 0.95
		if f.kind == .Grain {
			if f.v.y > 0 && f.p.y >= xm_top(f.p.x) {
				xm_lay(f.p.x, f.a * 0.92)
				gone = true
			}
		} else do a = f.a * (1 - wl_smooth((f.t - 0.25) / 0.6))
		if gone {
			g.n -= 1
			g.flakes[i] = g.flakes[g.n]
			continue
		}
		if !bare || f.kind == .Shed do xm_draw_flake(dl, f, a, th)
		i += 1
	}
}

XM_LAMPS := [4]Color{{0.96, 0.33, 0.33, 1}, {1.0, 0.75, 0.28, 1}, {0.28, 0.78, 0.50, 1}, {0.38, 0.60, 1.0, 1}}

@(private = "file")
xm_lamp :: proc(key: u64, lit, done: bool, at: [2]f32, color: int, dt: f32) -> f32 {
	g := &g_xm
	l: ^Xm_Lamp
	for &e in g.lamps[:g.lamp_n] do if e.key == key do l = &e
	if l == nil {
		if g.lamp_n >= len(g.lamps) do return lit ? 1 : 0
		l = &g.lamps[g.lamp_n]
		l^ = {key = key, level = lit ? 1 : 0, lit = lit, since = 9}
		g.lamp_n += 1
	}
	l.seen = true
	l.at, l.color = at, color
	if l.lit && !lit && done && !g.run && !g_marks_still && (g.run_at == 0 || g_frame_now - g.run_at > XM_RUN_REST) {
		g.run, g.run_t, g.run_y, g.run_at = true, 0, at.y, g_frame_now
	}
	l.lit = lit
	if lit && l.level < 0.02 do l.since = 0
	l.since += dt
	want: f32 = lit ? 1 : 0
	if g_marks_still || abs(want - l.level) < 0.01 do l.level = want
	else {
		l.level += (want - l.level) * ease_k(dt, lit ? 0.05 : 0.18)
		g.busy = true
	}
	if lit && l.since < 0.5 && !g_marks_still { // it catches on the third try
		g.busy = true
		if l.since > 0.09 && l.since < 0.17 || l.since > 0.26 && l.since < 0.31 do return l.level * 0.2
	}
	return l.level
}

// The string of lights beside the chats' rows. `clip`: what the sidebar may draw on, its margin
// included; the list's own height comes with the current clip.
xm_lights :: proc(dl: ^Draw_List, app: ^App_State, sg: ^Sidebar_Geom, clip: Rect, th: ^Theme, dt: f32) {
	if !xm_on() do return
	vp := dl.clip
	old := dl.clip
	defer dl.clip = old
	dl.clip = {clip.x, vp.y, clip.w, vp.h}
	left := app.sidebar_side == .Left
	wire := th.text_muted
	wire[3] *= th.dark ? 0.55 : 0.7
	Bulb :: struct {
		at:    [2]f32,
		color: int,
		level: f32,
	}
	if g_xm.run {
		g_xm.run_t += min(dt, 0.05)
		g_xm.run = g_xm.run_t < XM_RUN_DUR
		g_xm.busy = true
	}
	bulbs: [XM_BULBS]Bulb // over the wire, so drawn after it
	bulb_n := 0
	from: [2]f32
	last_y := f32(-1e6)
	k := 0
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || row.agent_idx < 0 || row.agent_idx >= app.agent_count do continue
		if m := sg.sbg.meta[ri].section; m == .Settled || m == .Archived do continue
		if row.r.y < last_y && sbu_moving(app) do continue // sidebar_gather.odin: rows out of order, the wire goes down only
		last_y = row.r.y
		a := &app.agents[row.agent_idx]
		glide := a.y_off_sp.value // the row's own, and its project's (sbg_draw_agent_row_slot)
		if sg.sbg.meta[ri].in_folder && a.group >= 0 && a.group < app.group_count do glide += app.groups[a.group].y_off_sp.value
		x := left ? row.r.x + row.r.w + 5 : row.r.x - 5
		to := [2]f32{x, row.r.y + glide + row.r.h * 0.5 - 4}
		if k == 0 do from = {x + (left ? 3 : -3), min(vp.y - 4, to.y - 30)}
		if to.y > vp.y - 60 && from.y < vp.y + vp.h {
			// It hangs a little loose between two bulbs.
			slack := (left ? f32(1) : -1) * min(abs(to.y - from.y) * 0.09, 4.5)
			SEG :: 8
			prev := from
			for s in 1 ..= SEG {
				t := f32(s) / SEG
				p := from + (to - from) * t + {slack * math.sin(t * math.PI), 0}
				draw_line_piece(dl, prev, p, 1, 1, 0, 0, 1, wire)
				prev = p
			}
		}
		// The chat's own colour: a new chat above doesn't change it.
		key := ca_mark_key_for(string(a.id_buf[:a.id_len]))
		mix := key
		color := int(splitmix64(&mix) % len(XM_LAMPS))
		if to.y > vp.y - 60 && to.y < vp.y + vp.h + 20 && bulb_n < len(bulbs) {
			slot := sbg_slot_kind(resolve_agent_status(a), false)
			done := slot == .Done || slot == .None || slot == .Left_On
			bulbs[bulb_n] = {to, color, max(xm_lamp(key, slot == .Working, done, to, color, dt), xm_run_at(to.y))}
			bulb_n += 1
		}
		from = to
		k += 1
	}
	for b in bulbs[:bulb_n] do xm_bulb(dl, b.at, XM_LAMPS[b.color], b.level, th)
	for i := 0; i < g_xm.fall_n; {
		f := &g_xm.falls[i]
		f.t += min(dt, 0.05)
		f.v.y += 900 * min(dt, 0.05)
		f.at += f.v * min(dt, 0.05)
		if f.t > 1.4 || f.at.y > vp.y + vp.h + 10 {
			g_xm.fall_n -= 1
			g_xm.falls[i] = g_xm.falls[g_xm.fall_n]
			continue
		}
		c := XM_LAMPS[f.color]
		c[3] = 1 - wl_smooth((f.t - 0.9) / 0.5)
		xm_bulb(dl, f.at, c, 0, th)
		g_xm.busy = true
		i += 1
	}
}

// How bright the run of light makes a bulb at height y.
@(private = "file")
xm_run_at :: proc(y: f32) -> f32 {
	g := &g_xm
	if !g.run do return 0
	s := g.run_t - 0.12 - abs(y - g.run_y) / XM_RUN_SPEED
	return s <= 0 ? 0 : wl_smooth(s / 0.07) * math.exp(-max(s - 0.07, 0) * 4.5)
}

// A chat is being closed: its bulb comes off the string.
xm_drop :: proc(id: string) {
	g := &g_xm
	if !xm_on() || g_marks_still || g.fall_n >= len(g.falls) do return
	key := ca_mark_key_for(id)
	for l in g.lamps[:g.lamp_n] do if l.key == key {
		g.falls[g.fall_n] = {at = l.at, v = {(xm_rand() - 0.5) * 8, -90}, color = l.color}
		g.fall_n += 1
		return
	}
}

@(private = "file")
xm_bulb :: proc(dl: ^Draw_List, at: [2]f32, c: Color, level: f32, th: ^Theme) {
	W, H :: f32(5), f32(7)
	r := Rect{at.x - W * 0.5, at.y + 1.5, W, H}
	if level > 0.01 {
		glow := c
		glow[3] = (th.dark ? 0.55 : 0.45) * level
		// Kept off the row's working mark: one that is drawn over gives up its layer and costs frames
		// for as long as the agent works (ca_marks.odin).
		old := dl.clip
		x0, x1 := max(old.x, at.x - 10), min(old.x + old.w, at.x + 10)
		dl.clip = {x0, old.y, max(x1 - x0, 0), old.h}
		draw_shadow(dl, Rect{r.x - 1, r.y - 1, r.w + 2, r.h + 2}, 3.5, 4, 0, glow)
		dl.clip = old
	}
	glass := c
	dull: f32 = th.dark ? 0.42 : 0.72
	for i in 0 ..< 3 do glass[i] = c[i] * (dull + (1 - dull) * level) + 0.18 * level
	glass[3] = (0.75 + 0.25 * level) * c[3]
	draw_rect(dl, r, glass, W * 0.5)
	socket := th.text_muted
	socket[3] *= c[3]
	draw_rect(dl, Rect{at.x - 1.5, at.y - 0.5, 3, 2.5}, socket, 0.75)
	if level > 0.01 do draw_rect(dl, Rect{r.x + 1.3, r.y + 2, 1.3, 2.4}, Color{1, 1, 1, 0.8 * level}, 0.65)
}

// ── A message on its way ────────────────────────────────────────────────────

// `box`: the message's bubble, now; `v`: how far it came this frame, points; `landed`: it just did.
xm_carry :: proc(box: Rect, v: [2]f32, landed: bool) {
	if !xm_on() || g_marks_still || box.w < 4 do return
	if landed { // out from under it, to both sides
		n := clamp(int(box.w * 0.22) + 40, 50, 130)
		for i in 0 ..< n {
			u := (f32(i) + xm_rand()) / f32(n) * 2 - 1 // -1 left .. 1 right
			side := abs(u) > 0.8
			p := side ? [2]f32{u < 0 ? box.x - 2 : box.x + box.w + 2, box.y + xm_rand() * box.h} : [2]f32{box.x + box.w * (u + 1) * 0.5, box.y + box.h + 2 + xm_rand() * 7}
			size := xm_rand()
			xm_put({
				p = p, v = {u * (90 + xm_rand() * 230) + (xm_rand() - 0.5) * 50, side ? 20 - xm_rand() * 190 : 100 - xm_rand() * 100},
				r = 0.6 + size * size * 1.9, a = 0.95, kind = .Puff,
			})
		}
		return
	}
	far := math.hypot(v.x, v.y)
	if far < 1 do return
	for _ in 0 ..< min(int(far * 0.16 + xm_rand()), 12) {
		size := xm_rand()
		back := xm_rand()
		xm_put({
			p = [2]f32{box.x + xm_rand() * box.w, v.y < 0 ? box.y + box.h + 2 : box.y - 2} - v * back, // behind it, never over its words
		 v = v * 5 + {(xm_rand() - 0.5) * 50, (xm_rand() - 0.5) * 50},
			r = 0.5 + size * size * 1.7, a = 0.9, kind = .Puff,
		})
	}
}

// Whether a message that is sent now is thrown.
xm_throws :: proc() -> bool {
	return xm_on() && !g_marks_still
}

// Where the ball is, `t` seconds after it was sent: down a little while it is packed, then an arc.
@(private = "file")
xm_ball_at :: proc(from, to: [2]f32, t: f32) -> [2]f32 {
	dip := from + {0, 5}
	if t < XM_PACK do return from + {0, 5 * wl_smooth(t / XM_PACK)}
	u := clamp((t - XM_PACK) / (XM_HIT - XM_PACK), 0, 1)
	lift := clamp(math.hypot(to.x - from.x, to.y - from.y) * 0.38, 52, 200)
	for _ in 0 ..< 12 { // it stays in the window
		up := 4 * lift + to.y - dip.y
		if up <= 0 || to.y - up * up / (16 * lift) > 28 do break // its highest point
		lift *= 0.85
	}
	return dip + (to - dip) * u - {0, 4 * lift * u * (1 - u)}
}

// The snowball, until it hits: `r` its size, points.
xm_throw :: proc(dl: ^Draw_List, from, to: [2]f32, r, t: f32, th: ^Theme, dt: f32) {
	c := xm_ball_at(from, to, t)
	ink := xm_ink(th)
	pack := clamp(t / XM_PACK, 0, 1)
	if pack < 1 { // snow from the box, coming together
		for i in 0 ..< 22 {
			a := -math.PI * (0.04 + 0.92 * hash_unit(hash_u32(u32(i) * 3 + 1)))
			far := (26 + 60 * hash_unit(hash_u32(u32(i) * 3 + 2))) * (1 - pack * pack)
			size := 0.8 + 1.4 * hash_unit(hash_u32(u32(i) * 3 + 3))
			ink[3] = 0.95 * wl_smooth(pack * 3)
			draw_rect(dl, Rect{c.x + math.cos(a) * far - size, c.y + math.sin(a) * far * 0.6 - size, size * 2, size * 2}, ink, size)
		}
	}
	u := clamp((t - XM_PACK) / (XM_HIT - XM_PACK), 0, 1)
	size := r * (0.35 + 0.65 * wl_smooth(pack)) * (1 + 0.35 * math.sin(u * math.PI)) // nearer, halfway
	way: f32 = to.x < from.x ? -1 : 1
	spin := way * u * 7
	dark: f32 = th.dark ? 1 : 0
	h := size * 1.25
	draw_push(dl, Quad{
		x = c.x - h, y = c.y - h, w = h * 2, h = h * 2, r = 1, g = 1, b = 1, a = wl_smooth(pack * 1.6), kind = XM_BALL_KIND,
		u0 = dark, u1 = dark, v0 = spin, v1 = spin,
	})
	if u <= 0 do return
	v := c - xm_ball_at(from, to, max(t - min(dt, 0.05), XM_PACK))
	far := math.hypot(v.x, v.y)
	for _ in 0 ..< min(int(far * 0.13 + xm_rand()), 7) { // what doesn't hold
		small := xm_rand()
		xm_put({
			p = c - v * xm_rand() + {(xm_rand() - 0.5) * size * 1.5, (xm_rand() - 0.5) * size * 1.5},
			v = v * 8 + {(xm_rand() - 0.5) * 60, (xm_rand() - 0.5) * 60}, r = 0.5 + small * small * 1.8, a = 0.9, kind = .Puff,
		})
	}
}

// It hits, and is the message: `box` is its bubble. Which hit it is, for xm_splat.
xm_hit :: proc(from, to: [2]f32, box: Rect) -> int {
	v := (to - xm_ball_at(from, to, XM_HIT - 0.02)) / 0.02 * 0.22
	n := clamp(int((box.w + box.h) * 0.22) + 50, 70, 150)
	g_xm.hits += 1
	for _ in 0 ..< n { // off the edge all round, none over the words
		at := xm_rand() * 2 * (box.w + box.h)
		p, out: [2]f32
		switch {
		case at < box.w: p, out = {box.x + at, box.y - 1}, {0, -1}
		case at < box.w * 2: p, out = {box.x + at - box.w, box.y + box.h + 1}, {0, 1}
		case at < box.w * 2 + box.h: p, out = {box.x - 1, box.y + at - box.w * 2}, {-1, 0}
		case: p, out = {box.x + box.w + 1, box.y + at - box.w * 2 - box.h}, {1, 0}
		}
		out.x += (p.x - box.x - box.w * 0.5) / box.w * 1.2
		size := xm_rand()
		speed := 60 + 210 * xm_rand()
		w := out * speed + {(xm_rand() - 0.5) * 60, (xm_rand() - 0.5) * 60}
		if v.x * out.x + v.y * out.y > 0 do w += v
		xm_put({p = p, v = w, r = 0.6 + size * size * size * 3, a = 0.95, kind = .Puff})
	}
	return g_xm.hits
}

// The snow left round the bubble, `t` seconds after it hit.
xm_splat :: proc(dl: ^Draw_List, box: Rect, radius, t: f32, hit: int, th: ^Theme) {
	gone := wl_smooth((t - 0.14) / (XM_THROW_DUR - XM_HIT - 0.14))
	kind: f32 = th.dark ? 11 : 10
	seed := math.mod(radius + f32(hit % 7), 7)
	g_xm.over[hit % len(g_xm.over)] = box
	draw_push(dl, Quad{
		x = box.x - XM_SPLAT, y = box.y - XM_SPLAT, w = box.w + XM_SPLAT * 2, h = box.h + XM_SPLAT * 2,
		r = 1 - math.exp(-(t + 0.012) * 45), g = gone, b = radius / 64, a = 1 - gone * gone, kind = XM_BALL_KIND,
		u0 = kind, u1 = kind, v0 = seed, v1 = seed,
	})
}

// What came off messages, over the conversation.
xm_air :: proc(dl: ^Draw_List, th: ^Theme, dt: f32) {
	g := &g_xm
	g.aired = true
	if !xm_on() do return
	dt := min(dt, 0.05)
	defer if !g.busy do g.over = {}
	for i := 0; i < g.n; {
		f := &g.flakes[i]
		if f.kind != .Puff {
			i += 1
			continue
		}
		f.t += dt
		f.v.x *= math.exp(-dt * 2.2) // the air holds it back
		f.v.y += 330 * dt
		f.p += f.v * dt
		if f.t > 0.95 {
			g.n -= 1
			g.flakes[i] = g.flakes[g.n]
			continue
		}
		deep: f32 = 0 // in a bubble
		for o in g.over do deep = max(deep, min(f.p.x - o.x, o.x + o.w - f.p.x, f.p.y - o.y, o.y + o.h - f.p.y))
		xm_draw_flake(dl, f, f.a * (1 - wl_smooth((f.t - 0.35) / 0.6)) * (1 - wl_smooth(deep / 3)), th)
		g.busy = true
		i += 1
	}
}

// ── Mentions ────────────────────────────────────────────────────────────────

XM_HAT_TILT :: f32(-0.42)

// Over a mention's pill: a hat for who, a ribbon for what. `fresh`: in the composer, where it is put
// on; a sent message already has it. `label`: the mention's own words, from byte `pos` of the text.
xm_dress :: proc(dl: ^Draw_List, kind: Mention_Kind, label: string, pos: int, pill: Rect, fresh: bool, th: ^Theme) {
	if kind == .Command || !xm_on() do return
	g := &g_xm
	t: f32 = 9
	if fresh && !g_marks_still {
		key := ca_mark_key_for(label)
		d: ^Xm_Dress
		for &e in g.dress[:g.dress_n] do if !e.seen && (e.key == key || e.pos == pos) do d = &e
		if d == nil && g.dress_n < len(g.dress) {
			d = &g.dress[g.dress_n]
			d^ = {key = key}
			g.dress_n += 1
		}
		if d != nil {
			d.seen, d.key, d.pos = true, key, pos
			t = d.t
		}
	}
	old, fade := dl.clip, dl.fade
	defer dl.clip, dl.fade = old, fade
	if fresh { // it stands a little out of the composer's text area
		if old.w > 0 {
			if pill.y + pill.h * 0.5 < old.y || pill.y + pill.h * 0.5 > old.y + old.h do return
			dl.clip = {old.x - 6, old.y - 12, old.w + 12, old.h + 12}
		}
		dl.fade = {}
	}
	wobble := t > 0.2 && t < XM_DRESS_DUR ? math.exp(-(t - 0.2) * 8) * math.sin((t - 0.2) * 26) : 0
	put :: proc(dl: ^Draw_List, c: [2]f32, size, shape, tilt, flop: f32, col: Color) {
		draw_push(dl, Quad{
			x = c.x - size * 0.5, y = c.y - size * 0.5, w = size, h = size, r = col[0], g = col[1], b = col[2], a = col[3],
			kind = XM_DRESS_KIND,
			// In the uv, which nothing scales: a radius shrinks on the canvas.
			u0 = shape * 10 + flop, u1 = shape * 10 + flop, v0 = tilt, v1 = tilt,
		})
	}
	red := th.dark ? Color{0.90, 0.22, 0.22, 1} : Color{0.84, 0.15, 0.17, 1}
	if kind == .Agent || kind == .Thread {
		fall := clamp(t / 0.2, 0, 1)
		red[3] = wl_smooth(t / 0.08)
		c := [2]f32{pill.x + 5.5, pill.y + 0.5 - 18 * (1 - fall * fall)}
		put(dl, c, 22, 0, XM_HAT_TILT + wobble * 0.35, wobble * 1.2 + (fall < 1 ? -0.8 : 0), red)
		return
	}
	// The ribbon goes round the pill's end, then the bow is tied.
	r := pill.h * 0.5
	in_ := min(f32(5), r)
	half := math.sqrt(max(r * r - (r - in_) * (r - in_), 0)) // of the pill's height there
	x := pill.x + pill.w - in_
	round := wl_smooth(t / 0.16)
	band := red
	band[3] = 0.9
	draw_rect(dl, Rect{x - 1.1, pill.y + r - half, 2.2, half * 2 * round}, band)
	pop := t >= XM_DRESS_DUR ? 1 : t < 0.14 ? 0 : 1 - math.exp(-(t - 0.14) * 11) * math.cos((t - 0.14) * 20)
	if pop > 0.05 do put(dl, {x, pill.y + r - half}, 18 * pop, 1, wobble * 0.15, 0, red)
}

// End of app_frame. True while something is falling or a bulb is coming on.
xm_frame_end :: proc(home: bool, dt: f32) -> bool {
	g := &g_xm
	if !home {
		g.was_home = false
		for i := 0; i < g.n; { // what was falling there
			if k := g.flakes[i].kind; k == .Near || k == .Far {
				g.n -= 1
				g.flakes[i] = g.flakes[g.n]
			} else do i += 1
		}
	}
	if !g.up { // no composer for it: a split, a terminal, a page
		g.sent = false
		for i := 0; i < g.n; {
			if k := g.flakes[i].kind; k == .Grain || k == .Shed {
				g.n -= 1
				g.flakes[i] = g.flakes[g.n]
			} else do i += 1
		}
	}
	if !g.aired do for i := 0; i < g.n; {
		if g.flakes[i].kind == .Puff {
			g.n -= 1
			g.flakes[i] = g.flakes[g.n]
		} else do i += 1
	}
	if !g.up do g.mx = -1
	g.up, g.aired = false, false
	dn := 0
	for d in g.dress[:g.dress_n] do if d.seen {
		if d.t < XM_DRESS_DUR do g.busy = true
		g.dress[dn] = {key = d.key, pos = d.pos, t = min(d.t + min(dt, 0.05), 9)}
		dn += 1
	}
	g.dress_n = dn
	n := 0
	for l in g.lamps[:g.lamp_n] do if l.seen {
		g.lamps[n] = l
		g.lamps[n].seen = false
		n += 1
	}
	g.lamp_n = n
	busy := g.busy
	g.busy = false
	return busy && xm_on()
}

// The chat the composer's draft is for.
xm_whose :: proc(app: ^App_State) -> u64 {
	k := &app.thread_drafts.bound
	return ca_mark_key_for(string(k.buf[:k.len]))
}
