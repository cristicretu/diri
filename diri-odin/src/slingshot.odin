package diri

import "core:math"
import "core:math/linalg"

// ═════════════════════════════════════════════════════════════════════════════
// The send button is a slingshot, if you pull it.
//
// A click sends as it always has. Pressed and dragged, the button comes off its place on two strands,
// heavier the further it goes; dots show where the prompt would fly, off the edge of the window
// and on. Letting go sends the prompt that way: it leaves along the dots, hits the edge, and turns home
// into its bubble (home_send.odin draws the flight). Back on its place, or Esc: nothing is sent.
//
// To know a click from a pull, a press that could become one sends when it is let go rather than when
// it goes down. Every other press (Stop, a schedule, a split, Reduce Motion) acts at once.
//
// Nothing runs while the button is held still: it moves with the pointer's events, and only the way
// back after letting go asks for frames.
// ═════════════════════════════════════════════════════════════════════════════

SLING_DRAG :: f32(9) // the pointer has to go this far before the button comes off
SLING_ARM :: f32(15) // and this much further before letting go launches it
SLING_MAX :: f32(84) // the strands never let it go further than this
SLING_SLACK :: f32(110) // how soon they tighten: smaller is stiffer
SLING_SNAP :: f32(0.045) // from where it is let go back through its place
SLING_HOME :: f32(0.36) // from the air into its bubble
SLING_BACK :: f32(0.34) // the button springs back
SLING_RING :: f32(0.22) // the empty strands ring, and then the button is there again
SLING_KEEP :: f32(0.72) // speed kept off a wall
SLING_WALL :: f32(0.24) // the mark on the wall fades
SLING_MAX_HITS :: 2

Sling_Phase :: enum u8 {
	Idle,
	Press, // down on the button: a click so far
	Pull,
	Back, // let go: the button springs home, or its empty strands ring
}

Sling_Leg :: struct {
	t:    f32, // since it left the button's place
	p, v: [2]f32,
	wall: [2]f32, // the wall it came off, pointing into the window
}

// Where a launched prompt goes until it turns for its bubble.
Sling_Flight :: struct {
	on:       bool,
	from:     [2]f32, // where the button was let go
	win:      [2]f32,
	size:     [2]f32, // the bubble it will be, as far as is known before it is laid out
	half:     [2]f32, // how close its middle gets to a wall
	g:        f32,
	legs:     [SLING_MAX_HITS + 1]Sling_Leg,
	leg_n:    int,
	air:      f32, // it turns for its bubble after this long
	hits:     int, // walls felt so far
	seen:     bool, // its bubble has been laid out
	words:    f32, // how far its words have come in
}

Sling :: struct {
	phase:   Sling_Phase,
	btn:     Rect,
	press:   [2]f32,
	mods:    u32,
	win:     [2]f32,
	size:    [2]f32,
	off:     [2]f32, // the button, from its place
	tension: f32, // 0 to 1
	pulled:  f32, // points past SLING_DRAG
	armed:   bool, // letting go now launches it
	was:     bool, // it has been armed: letting go on its place cancels
	stage:   int, // tension steps felt
	since:   f32, // .Back: seconds
	empty:   bool, // .Back: launched, only the strands are left
	tid:     [96]u8,
	tid_n:   int,
	next:    Sling_Flight, // for the send being made right now
}

g_sling: Sling
// Tests leave it off unless they ask for it, as with home_send_enabled.
g_sling_tested: bool

@(private = "file")
SLING_STEPS := [?]f32{0.55, 0.85}

sling_enabled :: proc() -> bool {
	if g_marks_still || !home_send_enabled() do return false
	when ODIN_TEST { return g_sling_tested }
	return true
}

// ── The pull ────────────────────────────────────────────────────────────────

// Where the button is when the pointer has gone `d` from where it was pressed. It keeps the pointer's
// direction and stops short of SLING_MAX, or of the window's edge when that is nearer.
sling_pull :: proc(d, at, win: [2]f32, r: f32) -> (off: [2]f32, tension, pulled: f32) {
	l := linalg.length(d)
	if l <= SLING_DRAG do return
	pulled = l - SLING_DRAG
	dir := d / l
	tension = 1 - math.exp(-pulled / SLING_SLACK)
	room := SLING_MAX
	for a in 0 ..< 2 {
		if dir[a] > 0.001 do room = min(room, (win[a] - r - 4 - at[a]) / dir[a])
		if dir[a] < -0.001 do room = min(room, (at[a] - r - 4) / -dir[a])
	}
	return dir * max(room, 12) * tension, tension, pulled
}

// How big a bubble of `size` is in the air.
sling_scale :: proc(size: [2]f32) -> f32 {
	return min(0.72, 270 / max(size.x, 1), 84 / max(size.y, 1))
}

sling_flight :: proc(at, off: [2]f32, tension: f32, win, size: [2]f32) -> (f: Sling_Flight) {
	l := linalg.length(off)
	if l < 0.001 do return
	long := (win.x + win.y) * 0.5
	f.on = true
	f.from = at + off
	f.win = win
	f.size = size
	f.half = {max(size.x * sling_scale(size) * 0.5 * 0.75, 14), max(size.y * sling_scale(size) * 0.5, 14)}
	f.g = win.y * 2
	f.legs[0] = {p = at, v = off / -l * long * (0.8 + 2.2 * tension)}
	f.leg_n = 1
	for f.leg_n <= SLING_MAX_HITS {
		b := f.legs[f.leg_n - 1]
		e, axis := sling_wall(&f, b)
		if axis < 0 || b.t + e > 0.46 do break
		n := Sling_Leg{t = b.t + e, p = b.p + b.v * e + {0, 0.5 * f.g * e * e}, v = b.v + {0, f.g * e}}
		n.wall[axis] = n.v[axis] > 0 ? -1 : 1
		n.v[axis] *= -SLING_KEEP
		n.v[1 - axis] *= 0.94
		f.legs[f.leg_n] = n
		f.leg_n += 1
	}
	f.air = f.leg_n > 1 ? max(f.legs[1].t + 0.14, 0.34) : 0.40
	for f.leg_n > 1 && f.legs[f.leg_n - 1].t > f.air - 0.02 do f.leg_n -= 1
	return
}

// The next wall this leg meets: in how long, and which way it lies (-1: none).
@(private = "file")
sling_wall :: proc(f: ^Sling_Flight, b: Sling_Leg) -> (e: f32, axis: int) {
	e, axis = 1e6, -1
	take :: proc(e: ^f32, axis: ^int, t: f32, a: int) {
		if t > 1e-4 && t < e^ do e^, axis^ = t, a
	}
	if b.v.x > 0 do take(&e, &axis, max(f.win.x - f.half.x - b.p.x, 0) / b.v.x + 2e-4, 0)
	if b.v.x < 0 do take(&e, &axis, max(b.p.x - f.half.x, 0) / -b.v.x + 2e-4, 0)
	// y(t) = p + v t + g t² / 2
	if b.v.y < 0 {
		c := max(b.p.y - f.half.y, 0)
		if k := b.v.y * b.v.y - 2 * f.g * c; k >= 0 do take(&e, &axis, (-b.v.y - math.sqrt(k)) / f.g + 2e-4, 1)
	}
	c := max(f.win.y - f.half.y - b.p.y, 0)
	take(&e, &axis, (-b.v.y + math.sqrt(b.v.y * b.v.y + 2 * f.g * c)) / f.g + 2e-4, 1)
	return
}

// `t` seconds after it left the button's place, in the air.
sling_air_at :: proc(f: ^Sling_Flight, t: f32) -> (p, v: [2]f32) {
	i := f.leg_n - 1
	for i > 0 && t < f.legs[i].t do i -= 1
	b := f.legs[i]
	e := max(t - b.t, 0)
	return b.p + b.v * e + {0, 0.5 * f.g * e * e}, b.v + {0, f.g * e}
}

sling_dur :: proc(f: ^Sling_Flight) -> f32 {return SLING_SNAP + f.air + SLING_HOME}

// The whole way, `t` seconds after it was let go: `to` is the middle of its bubble. home: 0 in the
// air, 1 in its bubble.
sling_at :: proc(f: ^Sling_Flight, t: f32, to: [2]f32) -> (p: [2]f32, home: f32) {
	if t < SLING_SNAP {
		u := t / SLING_SNAP
		return f.from + (f.legs[0].p - f.from) * u * u, 0
	}
	if t < SLING_SNAP + f.air {
		p, _ = sling_air_at(f, t - SLING_SNAP)
		return
	}
	p0, v0 := sling_air_at(f, f.air)
	if l := linalg.length(v0) * SLING_HOME; l > 1000 do v0 *= 1000 / l
	u := clamp((t - SLING_SNAP - f.air) / SLING_HOME, 0, 1)
	u = 1 - math.pow(1 - u, 1.5) // settles rather than stops
	w := 1 - u
	v0 /= 1.5
	// Leaves with the speed it has, arrives with none.
	return p0 * (1 + 2 * u) * w * w + v0 * SLING_HOME * u * w * w + to * u * u * (3 - 2 * u), wl_smooth(u)
}

// The bubble keeps out of the walls: how much of its width and height is left at `p`.
sling_squash :: proc(f: ^Sling_Flight, p, half: [2]f32) -> (sq: [2]f32) {
	for a in 0 ..< 2 do sq[a] = clamp(min(p[a], f.win[a] - p[a]) / max(half[a], 1), 0.4, 1)
	return {sq.x * (1 + (1 - sq.y) * 0.35), sq.y * (1 + (1 - sq.x) * 0.35)}
}

// ── Events ──────────────────────────────────────────────────────────────────

sling_pulling :: proc() -> bool {return g_sling.phase == .Pull}
// The button isn't in its place: the composer leaves the place empty.
sling_button_away :: proc() -> bool {return g_sling.phase == .Pull || g_sling.phase == .Back}

// Down on the send button. False: it can't be pulled, so the press acts at once.
sling_press :: proc(app: ^App_State, btn: Rect, ev: Event, win: [2]f32) -> bool {
	if !sling_enabled() || !send_has_draft(app) || sched_composer_is_armed(app) do return false
	if split_active_index(app) >= 0 || cgo_away(app) || cgo_has_notes() || canvas_live_is_small() || g_msg_act.edit_mi >= 0 do return false
	g_sling = {phase = .Press, btn = btn, press = {ev.x, ev.y}, mods = ev.mods, win = win}
	g_sling.size = sling_bubble_size(app)
	tid := app_active_thread_id(app)
	g_sling.tid_n = copy(g_sling.tid[:], tid)
	return true
}

@(private = "file")
sling_bubble_size :: proc(app: ^App_State) -> [2]f32 {
	WRAP :: f32(520)
	s := field_str(&app.composer_field)
	w := len(s) > 600 ? WRAP * 6 : measure_text(s, COMPOSER_FONT_PT, .Regular)
	lines := clamp(math.ceil(w / WRAP), 1, 6)
	return {clamp(w, 12, WRAP) + 28, lines * COMPOSER_LINE_H + 18}
}

// Every event, before anything else sees it. `launch`: the button was let go, so send; g_sling.next is
// how, if it was pulled.
sling_event :: proc(app: ^App_State, ev: Event) -> (taken, launch: bool) {
	g := &g_sling
	if g.phase != .Press && g.phase != .Pull do return
	#partial switch ev.kind {
	case .Mouse_Move:
		sling_drag(g, {ev.x, ev.y})
		app.mouse_x, app.mouse_y = ev.x, ev.y
		return true, false
	case .Mouse_Up:
		sling_drag(g, {ev.x, ev.y})
		app.mouse_down = false
		app.beh.active_id = ID_NONE
		app.send_btn_scale.target = 1
		if !g.was { // a click
			sling_let_go(g)
			return true, true
		}
		if !g.armed {
			sling_let_go(g)
			return true, false
		}
		g.next = sling_flight(sling_place(g), g.off, g.tension, g.win, g.size)
		sling_let_go(g)
		g.empty = true
		return true, true
	case .Key_Down:
		if ev.key == .Escape {
			sling_let_go(g)
			app.send_btn_scale.target = 1
			return true, false
		}
	}
	return
}

@(private = "file")
sling_place :: proc(g: ^Sling) -> [2]f32 {return {g.btn.x + g.btn.w * 0.5, g.btn.y + g.btn.h * 0.5}}

@(private = "file")
sling_let_go :: proc(g: ^Sling) {
	g.phase = g.phase == .Pull ? .Back : .Idle
	g.since, g.empty, g.armed = 0, false, false
}

@(private = "file")
sling_drag :: proc(g: ^Sling, p: [2]f32) {
	g.off, g.tension, g.pulled = sling_pull(p - g.press, sling_place(g), g.win, g.btn.w * 0.5)
	if g.pulled > 0 do g.phase = .Pull
	g.armed = g.pulled >= SLING_ARM
	g.was |= g.armed
	stage := g.armed ? 1 : 0
	for s in SLING_STEPS do if g.tension >= s do stage += 1
	if stage > g.stage {
		haptic(.Alignment)
		g.stage = stage
	} else if stage < g.stage { // slack again by a little more than it took, so a still finger isn't a rattle
		under := g.stage == 1 ? g.pulled < SLING_ARM - 3 : g.tension < SLING_STEPS[g.stage - 2] - 0.03
		if under do g.stage = stage
	}
}

// Once a frame, after the events. Whatever took the draft, the chat or the window from under it ends it.
sling_check :: proc(app: ^App_State, win: [2]f32) {
	g := &g_sling
	if g.phase != .Press && g.phase != .Pull do return
	if app.mouse_down && sling_enabled() && win == g.win && send_has_draft(app) && app_active_thread_id(app) == string(g.tid[:g.tid_n]) && !layer_blocked(app, .Sheet) do return
	sling_let_go(g)
	app.send_btn_scale.target = 1
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Over the sheet and under the flight. Returns whether it needs another frame.
sling_draw :: proc(dl: ^Draw_List, th: ^Theme, dt: f32) -> bool {
	g := &g_sling
	at := sling_place(g)
	#partial switch g.phase {
	case .Idle, .Press:
		return false
	case .Pull:
		if g.armed do sling_draw_way(dl, g, th)
		sling_draw_strands(dl, g, at + g.off, 1, th)
		sling_draw_button(dl, g, g.off, g.tension, th)
		return false
	}
	t := g.since
	g.since += min(dt, 0.05)
	if t >= (g.empty ? SLING_RING : SLING_BACK) {
		g.phase = .Idle
		return false
	}
	if g.empty { // the strands, ringing across the way it went
		way := linalg.normalize0(g.off)
		amp := 15 * g.tension * math.exp(-t * 13) * math.cos(t * 78)
		sling_draw_strands(dl, g, at - way * amp, 1 - wl_smooth(t / SLING_RING), th)
		return true
	}
	k := math.exp(-t * 15) * math.cos(t * 27) * (1 - wl_smooth(t / SLING_BACK * 2 - 1))
	if abs(k) * linalg.length(g.off) > 3 do sling_draw_strands(dl, g, at + g.off * k, clamp(abs(k) * 3, 0, 1), th)
	sling_draw_button(dl, g, g.off * k, g.tension * max(k, 0), th)
	return true
}

@(private = "file")
sling_draw_strands :: proc(dl: ^Draw_List, g: ^Sling, to: [2]f32, alpha: f32, th: ^Theme) {
	at := sling_place(g)
	way := linalg.normalize0(g.off)
	side := [2]f32{-way.y, way.x} * (g.btn.w * 0.5 - 1)
	ink := th.text_secondary
	ink[3] *= alpha
	w := 2.4 - 0.9 * g.tension // stretched thin
	for s in ([2]f32{-1, 1}) {
		draw_line_piece(dl, at + side * s, to + side * s * (g.empty ? 0 : 0.92), w, w, 0, 0, 0, ink)
		draw_rect(dl, Rect{at.x + side.x * s - 2, at.y + side.y * s - 2, 4, 4}, ink, 2)
	}
}

// The button as the composer draws it, its arrow turning to where it would go.
@(private = "file")
sling_draw_button :: proc(dl: ^Draw_List, g: ^Sling, off: [2]f32, tension: f32, th: ^Theme) {
	c := sling_place(g) + off
	r := g.btn.w * 0.5
	turn := math.atan2(-g.off.x, g.off.y) * wl_smooth(clamp(tension * 4, 0, 1)) // from straight up
	if sp := theme_skin(th); sp.button_style == .Keycap {
		skin_draw_cap(dl, c.x, c.y, r * 2, sp.bevel_hi_inner, sp.bevel_hi, sp.bevel_lo)
		skin_draw_send_mark(dl, c, skin_send_fg(th, true), turn)
		return
	}
	draw_rect(dl, Rect{c.x - r, c.y - r, r * 2, r * 2}, th.primary_bg, r)
	sling_draw_arrow(dl, c, turn, th.primary_fg)
}

sling_draw_arrow :: proc(dl: ^Draw_List, c: [2]f32, turn: f32, ink: Color) {
	if abs(turn) < 0.001 {
		draw_arrow_up_icon(dl, c.x, c.y, ink)
		return
	}
	s, k := math.sin(turn), math.cos(turn)
	rot :: proc(c, p: [2]f32, s, k: f32) -> [2]f32 {return c + {p.x * k - p.y * s, p.x * s + p.y * k}}
	tip := rot(c, {0, -4}, s, k) // the size and weight of the icon it takes over from
	for p in ([3][2]f32{{0, 4.2}, {-3.8, -0.2}, {3.8, -0.2}}) do draw_line_piece(dl, rot(c, p, s, k), tip, 1.1, 1.1, 0, 0, 0, ink)
}

// Dots along the way it would fly, an even step apart, and where it would meet a wall.
@(private = "file")
sling_draw_way :: proc(dl: ^Draw_List, g: ^Sling, th: ^Theme) {
	STEP :: f32(14)
	at := sling_place(g)
	f := sling_flight(at, g.off, g.tension, g.win, g.size)
	come := wl_smooth(clamp((g.pulled - SLING_ARM) / 14, 0, 1)) // fades in past the point it would launch from
	ink := th.text
	prev := f.legs[0].p
	gone, next := f32(0), g.btn.w * 0.5 + 12
	for i in 1 ..= 240 {
		t := f.air * f32(i) / 240
		p, _ := sling_air_at(&f, t)
		gone += linalg.length(p - prev)
		prev = p
		if gone < next do continue
		next = gone + STEP
		p = sling_front(&f, p)
		u := t / f.air
		r := 1.9 - 0.8 * u
		ink[3] = th.text[3] * come * (0.85 - 0.7 * u)
		draw_rect(dl, Rect{p.x - r, p.y - r, r * 2, r * 2}, ink, r)
	}
	for b in f.legs[1:f.leg_n] {
		p := sling_wall_point(&f, b)
		along := [2]f32{b.wall.y, b.wall.x} * 13
		ink[3] = th.text[3] * come * 0.55
		draw_line_piece(dl, p - along, p + along, 2, 2, 0, 0, 0, ink)
	}
}

// The way is the middle's; near a wall it is about to meet the dots go by its front, so they touch it.
@(private = "file")
sling_front :: proc(f: ^Sling_Flight, p: [2]f32) -> (q: [2]f32) {
	q = p
	for b in f.legs[1:f.leg_n] do for a in 0 ..< 2 do if b.wall[a] != 0 {
		q[a] -= b.wall[a] * (f.half[a] - 4) * wl_smooth(1 - clamp(abs(p[a] - b.p[a]) / (f.half[a] * 3), 0, 1))
	}
	return
}

// Where a leg started, on the wall itself.
@(private = "file")
sling_wall_point :: proc(f: ^Sling_Flight, b: Sling_Leg) -> (p: [2]f32) {
	p = b.p
	for a in 0 ..< 2 do if b.wall[a] != 0 do p[a] = b.wall[a] > 0 ? 1.5 : f.win[a] - 1.5
	return
}

// The mark a hit leaves on the wall, `t` seconds after the button was let go.
sling_draw_hits :: proc(dl: ^Draw_List, f: ^Sling_Flight, t: f32, th: ^Theme) {
	for b in f.legs[1:f.leg_n] {
		e := t - SLING_SNAP - b.t
		if e < 0 || e >= SLING_WALL do continue
		p := sling_wall_point(f, b)
		along := [2]f32{abs(b.wall.y), abs(b.wall.x)}
		u := ease_out_cubic(e / SLING_WALL)
		ink := th.text
		ink[3] *= 1 - wl_smooth(e / SLING_WALL)
		for s in ([2]f32{-1, 1}) do draw_line_piece(dl, p, p + along * s * (18 + 62 * u), 3, 0.4, 0, 0, 0, ink)
		for i in 0 ..< 5 { // chips
			a := (f32(i) - 2) * 0.5
			way := b.wall * math.cos(a) + along * math.sin(a)
			far := 8 + (16 + 14 * hash_unit(hash_u32(u32(i) + 7))) * u
			draw_line_piece(dl, p + way * far, p + way * (far + 7 * (1 - u)), 1.5, 0.8, 0, 0, 0, ink)
		}
	}
}
