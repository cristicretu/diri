package diri

import "core:math"

// The breath: while an agent waits for the person (a tool approval or a question), its sidebar row
// ("Needs you", sidebar_g.odin) breathes very slowly with the welcome wave's rim light, a soft
// lens-bent light with a faint spectral split gathered round the words (shader.metal, kind 20). It
// means "you are the bottleneck", so nothing that is merely working or idle breathes. Once the
// agent stops waiting, the row's light settles out over BREATH_SETTLE.
//
// Cost. One quad per waiting row. The breath is slow and faint, so it needs few frames: one timed
// redraw every 1/15 s (BREATH_FPS), not the display link. A covered or minimized window gets no
// timed wakes (platform_macos.m), so it pauses there. A minute after the last agent started waiting
// it holds at its brightest and asks for nothing, until another one waits (or one scrolls back into view): each redraw is the whole
// window, and a question can stay open all day. With nothing waiting nothing is drawn and nothing
// wakes. Reduce Motion: the light is on and still.

BREATH_FPS :: 15
BREATH_PERIOD :: f32(5.2) // seconds, a slow resting breath
BREATH_REST_S :: f32(60) // since the last new wait
BREATH_RISE :: f32(1.4) // a new wait fades in over this long
BREATH_SETTLE :: f32(0.6) // the light settles out over this long once the wait is over
BREATH_KIND :: f32(20) // shader.metal
BREATH_MARGIN :: f32(10) // the light reaches this far outside the row
BREATH_KEYS :: 16

@(private = "file")
Breath_Key :: struct {
	key:   u64, // the row's thread
	since: f32, // breath clock when it started waiting (for the fade in)
	level: f32, // as last drawn
	dx:    f32, // where the light gathers, from the row's right edge
	seen:  bool, // drawn this frame
}

@(private = "file")
Breath_Settle :: struct {
	key:   u64,
	level: f32,
	dx:    f32,
	t:     f32, // seconds settling
}

Breath :: struct {
	t:        f32, // the shared breath clock: runs while anything waits, 0 when nothing does
	last:     f64, // elapsed_sec at the last frame end
	held:     bool, // tests and renders set `t` (and settle times) themselves
	drawn:    int, // waiting rows drawn this frame
	keys:     [BREATH_KEYS]Breath_Key,
	key_n:    int,
	settle:   [BREATH_KEYS]Breath_Settle,
	settle_n: int,
	settled:  int, // settling rows drawn this frame
}

g_breath: Breath

// The breath's level now: 0.6 .. 1 and back over BREATH_PERIOD, starting at the low point.
breath_level :: proc(t: f32) -> f32 {
	return 0.6 + 0.4 * (0.5 - 0.5 * math.cos(2 * math.PI * t / BREATH_PERIOD))
}

@(private = "file")
breath_smooth :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}

// One quad: the edge light of the pill `r` (or of a card with corners `radius`), gathered round
// `spot` within `reach` (0: a fifth of the width).
@(private = "file")
breath_quad :: proc(dl: ^Draw_List, r: Rect, level: f32, spot: [2]f32, th: ^Theme, radius: f32 = -1, reach: f32 = 0, band: f32 = 4) {
	if level <= 0.002 do return
	m := BREATH_MARGIN
	c := th.status_waiting
	draw_push(dl, Quad{
		x = r.x - m, y = r.y - m, w = r.w + 2 * m, h = r.h + 2 * m,
		r = c[0], g = c[1], b = c[2], a = clamp(level, 0, 1),
		border_r = spot.x - (r.x + r.w * 0.5), border_g = spot.y - (r.y + r.h * 0.5), border_b = reach > 0 ? reach : r.w * 0.22,
		corner_radius = radius >= 0 ? radius : r.h * 0.5, border_width = band, shadow_blur = m,
		kind = BREATH_KIND,
		u0 = g_breath.t, u1 = g_breath.t,
		v0 = th.dark ? 1 : 0, v1 = th.dark ? 1 : 0,
	})
}

@(private = "file")
breath_key :: proc(key: u64) -> ^Breath_Key {
	g := &g_breath
	for &e in g.keys[:g.key_n] do if e.key == key do return &e
	if g.key_n >= BREATH_KEYS do return nil
	g.keys[g.key_n] = {key = key, since = g.t}
	g.key_n += 1
	return &g.keys[g.key_n - 1]
}

// The row `r` waits on the person (`key` names its thread); the light gathers round `spot`.
// Under a skin the light is the row's own highlight, `band`, in the colour of waiting (skin_draw_state_band).
breath_row :: proc(dl: ^Draw_List, r: Rect, spot: [2]f32, key: u64, th: ^Theme, band := Rect{}) {
	if r.w < 1 || r.h < 1 do return
	g := &g_breath
	g.drawn += 1
	k := breath_key(key)
	if k == nil do return
	k.seen = true
	k.dx = r.x + r.w - spot.x
	k.level = (g_marks_still ? 0.8 : breath_level(g.t) * breath_smooth((g.t - k.since) / BREATH_RISE)) * 0.5
	if skin_draw_state_band(dl, band, r.h * 0.5, row_band_color(.Waiting, th), k.level * 2, th) do return
	breath_quad(dl, r, k.level, spot, th)
}

// A canvas card (canvas.odin, state_edge.odin) whose agent waits: the same breath, all round its
// edge and a little stronger, so it is found from far out. `alpha` fades it as the card becomes the
// session.
breath_card :: proc(dl: ^Draw_List, r: Rect, radius: f32, key: u64, th: ^Theme, alpha: f32) {
	if r.w < 1 || r.h < 1 || alpha <= 0.002 do return
	g := &g_breath
	g.drawn += 1
	rise: f32 = 1
	if k := breath_key(key); k != nil {
		k.seen = true
		rise = breath_smooth((g.t - k.since) / BREATH_RISE)
	}
	level := (g_marks_still ? 0.8 : breath_level(g.t) * rise) * 0.85 * alpha
	breath_quad(dl, r, level, {r.x + r.w * 0.5, r.y + r.h * 0.5}, th, radius, max(r.w, r.h) * 4, 5)
}

// A row that doesn't wait (any more): its light settling out, if it is.
breath_row_settle :: proc(dl: ^Draw_List, r: Rect, key: u64, th: ^Theme, band := Rect{}) {
	g := &g_breath
	if g.settle_n == 0 do return
	for &e in g.settle[:g.settle_n] {
		if e.key != key do continue
		g.settled += 1
		p := clamp(e.t / BREATH_SETTLE, 0, 1)
		if skin_draw_state_band(dl, band, r.h * 0.5, row_band_color(.Waiting, th), e.level * 2 * (1 - breath_smooth(p)), th) do return
		breath_quad(dl, r, e.level * (1 - breath_smooth(p)), {r.x + r.w - e.dx, r.y + r.h * 0.5}, th)
		return
	}
}

@(private = "file")
breath_rests :: proc() -> bool {
	g := &g_breath
	for &e in g.keys[:g.key_n] do if g.t - e.since < BREATH_REST_S do return false
	return breath_level(g.t) > 0.99
}

// End of app_frame: moves the clocks and asks for the next breath. Returns true while a light is
// settling (it wants every frame for its BREATH_SETTLE).
breath_frame_end :: proc(elapsed_sec: f64) -> bool {
	g := &g_breath
	step := f32(clamp(elapsed_sec - g.last, 0, 0.25))
	g.last = elapsed_sec
	// Settling lights age; one not drawn this frame (its row gone or off screen) is dropped.
	n := 0
	for e in g.settle[:g.settle_n] {
		e := e
		if !g.held do e.t += step
		if e.t >= BREATH_SETTLE || (g.settled == 0 && e.t > 0) do continue
		g.settle[n] = e
		n += 1
	}
	g.settle_n, g.settled = n, 0
	// What stopped waiting starts settling (Reduce Motion: it just goes).
	n = 0
	for e in g.keys[:g.key_n] {
		if e.seen {
			g.keys[n] = e
			g.keys[n].seen = false
			n += 1
		} else if !g_marks_still && e.level > 0.01 && g.settle_n < BREATH_KEYS {
			g.settle[g.settle_n] = {key = e.key, level = e.level, dx = e.dx}
			g.settle_n += 1
		}
	}
	g.key_n = n
	settling := g.settle_n > 0
	if g.drawn == 0 {
		if !g.held do g.t = 0
		return settling
	}
	g.drawn = 0
	if g_marks_still || breath_rests() do return settling
	if !g.held do g.t += step
	if !settling do diri_os_request_render_after(1000.0 / BREATH_FPS)
	return settling
}
