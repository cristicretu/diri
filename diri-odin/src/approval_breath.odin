package diri

import "core:math"

// The breath: while an agent waits for the person (a tool approval or a question, approvals_ui.odin
// and ask_ui.odin), the edge of the card it waits on breathes with the welcome wave's rim light, a
// soft lens-bent light with a faint spectral split (shader.metal, kind 20). Its sidebar row breathes
// with it, quieter, gathered at "Needs you". It means "you are the bottleneck", so nothing that is
// merely working or idle breathes. When the person answers, the card's light lets go: it settles
// out over 0.6 s with a small ripple from the option they chose.
//
// Cost. Only the card edge and the waiting rows are drawn (one quad each). The breath is slow and
// faint, so it needs few frames: one timed redraw every 1/15 s (BREATH_FPS), not the display link.
// A covered or minimized window gets no timed wakes (platform_macos.m), so it pauses there. With
// nothing waiting nothing is drawn and nothing wakes. Reduce Motion: the edge is lit and still.

BREATH_FPS :: 15
BREATH_PERIOD :: f32(5.2) // seconds, a slow resting breath
BREATH_RISE :: f32(1.4) // a new wait fades in over this long
BREATH_RELEASE :: f32(0.6) // the light settles out over this long after an answer
BREATH_KIND :: f32(20) // shader.metal
BREATH_MARGIN :: f32(10) // the light reaches this far outside the edge
BREATH_RIPPLE :: f32(64) // how far the answer's ripple spreads
BREATH_KEYS :: 16

Breath_Release :: struct {
	r:      Rect,
	corner: f32,
	from:   [2]f32, // where the answer came from: the ripple starts here
	level:  f32, // how lit the edge was
	t:      f32, // seconds since the answer; < 0 = none
}

Breath :: struct {
	t:         f32, // the shared breath clock: runs while anything waits, 0 when nothing does
	last:      f32, // elapsed_sec at the last frame end
	held:      bool, // tests and renders set `t` themselves
	drawn:     int, // edges drawn this frame
	keys:      [BREATH_KEYS]u64, // what waits, and since when (for the fade in)
	since:     [BREATH_KEYS]f32,
	seen:      [BREATH_KEYS]bool,
	key_n:     int,
	release:   Breath_Release,
}

g_breath := Breath{release = {t = -1}}

// The breath's level now: 0.6 .. 1 and back over BREATH_PERIOD, starting at the low point.
breath_level :: proc(t: f32) -> f32 {
	return 0.6 + 0.4 * (0.5 - 0.5 * math.cos(2 * math.PI * t / BREATH_PERIOD))
}

@(private = "file")
breath_smooth :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}

// How far `key`'s wait has faded in (registers it on first sight).
@(private = "file")
breath_rise :: proc(key: u64) -> f32 {
	g := &g_breath
	for i in 0 ..< g.key_n {
		if g.keys[i] != key do continue
		g.seen[i] = true
		return breath_smooth((g.t - g.since[i]) / BREATH_RISE)
	}
	if g.key_n >= BREATH_KEYS do return 1
	g.keys[g.key_n], g.since[g.key_n], g.seen[g.key_n] = key, g.t, true
	g.key_n += 1
	return 0
}

// One quad: the edge light of the rounded rect `r`. `level` 0..1. A ripple when `ripple.z` > 0
// (centre x, y, radius, strength); a spot (light gathered round a point) when strength < 0.
@(private = "file")
breath_quad :: proc(dl: ^Draw_List, r: Rect, corner, width, level: f32, th: ^Theme, ripple: [4]f32) {
	if level <= 0.002 && ripple[3] <= 0.002 do return
	m := BREATH_MARGIN
	c := th.status_waiting
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	draw_push(dl, Quad{
		x = r.x - m, y = r.y - m, w = r.w + 2 * m, h = r.h + 2 * m,
		r = c[0], g = c[1], b = c[2], a = clamp(level, 0, 1),
		border_r = ripple[0] - cx, border_g = ripple[1] - cy, border_b = ripple[2], border_a = ripple[3],
		corner_radius = corner, border_width = width, shadow_blur = m,
		kind = BREATH_KIND,
		u0 = g_breath.t, u1 = g_breath.t,
		v0 = th.dark ? 1 : 0, v1 = th.dark ? 1 : 0,
	})
}

// The card `r` is waiting on the person (`key` names what it waits for). Draw after the card.
breath_card :: proc(dl: ^Draw_List, r: Rect, corner: f32, key: u64, th: ^Theme) {
	if r.w < 1 || r.h < 1 do return
	g := &g_breath
	g.drawn += 1
	level := g_marks_still ? 0.8 : breath_level(g.t) * breath_rise(key)
	breath_quad(dl, r, corner, 6, level, th, {})
}

// A sidebar row whose agent waits on the person: the same breath, quieter, gathered round `spot`.
breath_row :: proc(dl: ^Draw_List, r: Rect, spot: [2]f32, key: u64, th: ^Theme) {
	if r.w < 1 || r.h < 1 do return
	g := &g_breath
	g.drawn += 1
	level := (g_marks_still ? 0.8 : breath_level(g.t) * breath_rise(key)) * 0.5
	breath_quad(dl, r, r.h * 0.5, 4, level, th, {spot.x, spot.y, r.w * 0.22, -1})
}

// The person answered the card `r` from `from` (the option's centre): its light lets go.
breath_answer :: proc(r: Rect, corner: f32, from: [2]f32) {
	if r.w < 1 || r.h < 1 || g_marks_still do return
	g := &g_breath
	g.release = {r = r, corner = corner, from = from, level = breath_level(g.t), t = 0}
}

// Draws a release in progress (with the card layer, so menus stay above it). True while it plays.
breath_draw_release :: proc(dl: ^Draw_List, th: ^Theme) -> bool {
	rl := &g_breath.release
	if rl.t < 0 do return false
	p := clamp(rl.t / BREATH_RELEASE, 0, 1)
	// The light settles out on an ease-out; the ripple crosses the card and thins as it goes.
	fade := 1 - breath_smooth(p)
	// A small ripple: it reaches BREATH_RIPPLE points from the option, thinning as it goes.
	ease := 1 - (1 - p) * (1 - p) * (1 - p)
	ripple := [4]f32{rl.from.x, rl.from.y, 6 + BREATH_RIPPLE * ease, 0.7 * (1 - p) * (1 - p)}
	breath_quad(dl, rl.r, rl.corner, 6 + 6 * p, rl.level * fade, th, ripple)
	return true
}

// End of app_frame: moves the clock and asks for the next breath. Returns true while a release
// plays (it wants every frame for its half second).
breath_frame_end :: proc(elapsed_sec: f32) -> bool {
	g := &g_breath
	step := clamp(elapsed_sec - g.last, 0, 0.25)
	g.last = elapsed_sec
	// Forget what no longer waits.
	n := 0
	for i in 0 ..< g.key_n {
		if !g.seen[i] do continue
		g.keys[n], g.since[n], g.seen[n] = g.keys[i], g.since[i], false
		n += 1
	}
	g.key_n = n
	releasing := false
	if g.release.t >= 0 {
		if !g.held do g.release.t += step
		if g.release.t >= BREATH_RELEASE do g.release.t = -1
		else do releasing = true
	}
	if g.drawn == 0 {
		if !g.held do g.t = 0
		return releasing
	}
	g.drawn = 0
	if g_marks_still do return releasing
	if !g.held do g.t += step
	if !releasing do diri_os_request_render_after(1000.0 / BREATH_FPS)
	return releasing
}
