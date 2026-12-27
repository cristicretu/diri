package diri

import "core:math"

// State edges: one light language for "where is each session", in the sidebar and on the canvas.
//
//   Needs you  breathes: the welcome wave's rim light, slowly in and out (approval_breath.odin).
//   Done       one light runs along the edge once, from the left end to the right, as the agent
//              finishes; the edge then keeps a still, cool ring until you open it. It never moves
//              again: still means "finished, look when you like".
//   Working    (canvas cards) a row of fine dots round the border, a few of them lit and marching,
//              the onboarding intro's dot matrix. Motion means working.
//   Idle       the plain border.
//
// They differ in shape and motion, not only hue: a lumpy band inside the edge that swells (needs
// you), a crisp continuous ring with a halo outside (done), a dotted line (working). So they read
// apart in greyscale and for colour-blind eyes. Shader: shader.metal / plat/quad.shader kind 21.
//
// Cost. One quad per lit edge. Nothing polls: a done ring is still, so it asks for no frames; the
// sweep is one second of frames once per finished turn; working dots ask for one timed frame every
// 1/15 s (EDGE_DOT_FPS) and only while a working card is on screen. Covered windows get no timed
// wakes (platform_macos.m). Reduce Motion: no sweep (the ring is simply on), the dots hold still.

EDGE_KIND :: f32(21) // shader.metal
EDGE_DOT_FPS :: 15
EDGE_SWEEP_S :: f32(1.1) // the one run along the edge
EDGE_MARGIN :: f32(9) // the halo reaches this far outside the edge
EDGE_DOT_GAP :: f32(6.5) // points between dots, on screen
EDGE_DOT_R :: f32(1.15) // a dot's radius
EDGE_DOT_SPEED :: f32(3.2) // dots a second the lit runs march (about 20 pt/s: slow)
EDGE_MODE_DOTS :: f32(0)
EDGE_MODE_DONE :: f32(1)

@(private = "file")
Edge_Mem :: struct {
	key:  u64,
	done: bool,
	at:   f64, // edge clock when it finished while we watched; -1 = it was done when first seen
	busy: f64, // edge clock when its turn began; 0 = not in one
}

Edge :: struct {
	t:        f64, // the shared clock (seconds); tests and renders hold it
	held:     bool,
	mem:      [MAX_AGENTS]Edge_Mem, // by agent index, checked by key
	sweeping: int, // sweeps drawn this frame
	dots:     int, // working borders drawn this frame
}

g_edge: Edge

// Once a frame, before anything draws: notices sessions that just finished their turn.
state_edge_track :: proc(app: ^App_State) {
	g := &g_edge
	if !g.held do g.t = app.elapsed_sec
	for i in 0 ..< min(app.agent_count, MAX_AGENTS) {
		a := &app.agents[i]
		status := resolve_agent_status(a)
		done := status == .Completed
		m := &g.mem[i]
		key := ca_mark_key_for(agent_id(a))
		row_mark_note(i, key, status, g.t) // row_marks.odin
		if m.key != key {
			m^ = {key = key, done = done, at = -1} // new here: no run for what was already done
			continue
		}
		if done && !m.done do m.at = g.t
		usage_terminal_turn(a, &m.busy, g.t) // analytics_usage.odin
		m.done = done
	}
}

// Seconds since session `ai` finished its turn while the app watched, or -1.
state_edge_done_age :: proc(ai: int) -> f32 {
	if ai < 0 || ai >= MAX_AGENTS do return -1
	m := &g_edge.mem[ai]
	if !m.done || m.at < 0 do return -1
	return f32(max(g_edge.t - m.at, 0))
}

// How far the finishing run has gone, 0..1 (1 = at rest).
state_edge_sweep :: proc(ai: int) -> f32 {
	if g_marks_still do return 1
	age := state_edge_done_age(ai)
	if age < 0 do return 1
	return clamp(age / EDGE_SWEEP_S, 0, 1)
}

// The done colour: the done dot's green, cooled toward cyan so it sits apart from the amber of
// "needs you" and the warm wave.
state_edge_done_color :: proc(th: ^Theme) -> Color {
	c := th.status_active
	cool := th.dark ? Color{0.45, 0.86, 0.95, 1} : Color{0.05, 0.55, 0.68, 1}
	return Color{c[0] + (cool[0] - c[0]) * 0.55, c[1] + (cool[1] - c[1]) * 0.55, c[2] + (cool[2] - c[2]) * 0.55, 1}
}

@(private = "file")
edge_quad :: proc(dl: ^Draw_List, r: Rect, radius: f32, c: Color, level, mode, p, gap, dot_r, inset: f32, th: ^Theme, halo_margin := EDGE_MARGIN) {
	if level <= 0.002 || r.w < 2 || r.h < 2 do return
	m := halo_margin
	dark: f32 = th.dark ? 1 : 0
	still: f32 = g_marks_still ? 1 : 0
	draw_push(dl, Quad{
		x = r.x - m, y = r.y - m, w = r.w + 2 * m, h = r.h + 2 * m,
		r = c[0], g = c[1], b = c[2], a = clamp(level, 0, 1),
		border_r = mode, border_g = p, border_b = gap, border_a = dot_r,
		corner_radius = min(radius, min(r.w, r.h) * 0.5), border_width = inset, shadow_blur = m,
		kind = EDGE_KIND,
		u0 = dark, u1 = dark,
		v0 = still, v1 = still,
	})
}

// The done edge of `r` (a sidebar row or a canvas card) for session `ai`: the run, then the ring.
state_edge_done :: proc(dl: ^Draw_List, r: Rect, radius: f32, ai: int, th: ^Theme, alpha: f32 = 1, halo_margin := EDGE_MARGIN) {
	p := state_edge_sweep(ai)
	if p < 1 do g_edge.sweeping += 1
	edge_quad(dl, r, radius, state_edge_done_color(th), alpha, EDGE_MODE_DONE, p, 0, 0, 0, th, halo_margin)
}

// The same news on a sidebar row under a skin: its highlight, `band`, comes up once and stays.
state_edge_done_band :: proc(dl: ^Draw_List, band: Rect, radius: f32, ai: int, th: ^Theme) -> bool {
	if !skin_measures_marks(th) do return false
	p := min(1, state_edge_sweep(ai) * 3)
	if p < 1 do g_edge.sweeping += 1
	return skin_draw_state_band(dl, band, radius, row_band_color(.Done, th), p, th)
}

// How far the dots have marched by `t`. It starts over every hour: the shader takes an f32, which
// after some days would move them in visible steps.
state_edge_head :: proc(t: f64) -> f32 {
	return f32(math.mod(t, 3600)) * EDGE_DOT_SPEED
}

// The working edge of a canvas card: fine dots round it, a few lit and marching.
state_edge_working :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, alpha: f32 = 1, faint := false) {
	if alpha <= 0.002 do return
	g_edge.dots += 1
	head := g_marks_still ? 0 : state_edge_head(g_edge.t)
	ink := th.text
	ink[3] = 1
	edge_quad(dl, r, radius, ink, alpha * (faint ? 0.55 : 1), EDGE_MODE_DOTS, head, EDGE_DOT_GAP, EDGE_DOT_R, 0.5, th)
}

// End of app_frame: true while a run is going (it wants every frame for its second); otherwise one
// timed frame 1/15 s on while dots march on screen, and nothing when all is still.
state_edge_frame_end :: proc() -> bool {
	g := &g_edge
	sweeping, dots := g.sweeping > 0, g.dots > 0
	g.sweeping, g.dots = 0, 0
	if sweeping do return true
	if dots && !g_marks_still do diri_os_request_render_after(1000.0 / EDGE_DOT_FPS)
	return false
}

// How bright dot `k` of `n` is with the runs `head` dots along: 1 at the head, a short tail behind it, the
// next dot fading in as the head reaches it. Two runs, half the border apart. (Mirrors the shader;
// state_edge_tests.odin.)
state_edge_dot_level :: proc(k, n: int, head: f32) -> f32 {
	if n <= 0 do return 0
	TAIL :: f32(7)
	lit: f32 = 0
	for j in 0 ..< 2 {
		h := head + f32(j) * f32(n) * 0.5
		x := h - f32(k)
		x -= f32(n) * math.floor(x / f32(n)) // 0 .. n
		if x > f32(n) - 1 {
			lit = max(lit, x - (f32(n) - 1)) // the next dot, coming up
		} else if x < TAIL {
			u := 1 - x / TAIL
			lit = max(lit, u * u)
		}
	}
	return 0.22 + 0.78 * lit
}
