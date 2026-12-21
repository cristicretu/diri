package diri

import "core:math"

// ── Feature tips drawn with diri.sh's ribbon ─────────────────────────────────
// The site draws each thing Diri does with the same ember strands (website/home.js); the first
// launch draws the d with them (welcome_ribbon.odin). These are those figures at 48×40: five of
// the seven strands, stroked by rib_stroke. `p` is the tip's cycle, 0..1; each figure has a
// resting frame (ft_rest_phase) that reads on its own.

@(private = "file")
FTR_N :: 5

@(private = "file")
FTR_K :: 48 // points along a strand

@(private = "file")
FTR_PICK := [FTR_N]int{0, 2, 3, 4, 6} // which of the site's colors

@(private = "file")
FTR_W :: f32(1.25) // strand width, pt

@(private = "file")
Ftr_Fig :: #type proc(n: int, u, p: f32) -> [2]f32 // stage-local point of strand n at u in 0..1

@(private = "file")
ftr_col :: proc(n: int, a: f32) -> Color {
	c := RIB_EMBER[FTR_PICK[clamp(n, 0, FTR_N - 1)]]
	c[3] = a
	return c
}

@(private = "file")
ftr_sm :: proc(x, a, b: f32) -> f32 {return wl_smooth((x - a) / (b - a))}

// Strand n of a figure, from u0 to u1 of its length.
@(private = "file")
ftr_strand :: proc(dl: ^Draw_List, s: Rect, fig: Ftr_Fig, n: int, p, u0, u1, a: f32, col: Color = {}, wd := FTR_W) {
	if u1 <= u0 do return
	pts: [FTR_K + 1][2]f32
	for i in 0 ..= FTR_K {
		q := fig(n, f32(i) / FTR_K, p)
		pts[i] = {s.x + q[0], s.y + q[1]}
	}
	c := col[3] > 0 ? col : ftr_col(n, a)
	if col[3] > 0 do c[3] *= a
	rib_stroke(dl, pts[:], u0 * FTR_K, u1 * FTR_K, wd, c, 1e6, 1e6)
}

// How much of a strand is drawn while it comes in, strand by strand.
@(private = "file")
ftr_in :: proc(p: f32, n: int, dur: f32 = 0.3) -> f32 {
	return ftr_sm(p, f32(n) * 0.03, dur + f32(n) * 0.03)
}

// @ another agent: the ribbon runs on; two strands leave it for another agent's dot and stay.
ftr_draw_tag :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		peel := ftr_sm(p, 0.32, 0.62)
		y := 13 + f32(n - 2) * 2.2
		if n >= 3 do y += peel * ftr_sm(u, 0.3, 0.75) * (12 + f32(n - 3) * 2)
		x := 3 + u * 45
		if n >= 3 do x = 3 + u * (45 - peel * 9)
		return {x, y}
	}
	for n in 0 ..< FTR_N do ftr_strand(dl, s, fig, n, p, 0, ftr_in(p, n), a)
	// The other agent, where the two strands land.
	k := ftr_sm(p, 0.55, 0.7)
	if k > 0 {
		c := th.text
		c[3] *= a * k
		draw_rect(dl, Rect{s.x + 36, s.y + 26.5, 7, 7}, c, 3.5)
	}
}

// Agents start agents: one ribbon comes in, opens into three lanes that each run on, and closes.
ftr_draw_many :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		open := ftr_sm(p, 0.25, 0.55)
		lane := [FTR_N]f32{-11, -9, 0, 9, 11}
		k := ftr_sm(u, 0.22, 0.42) * (1 - ftr_sm(u, 0.72, 0.92))
		y := 20 + f32(n - 2) * 1.3 + lane[n] * k * open
		return {1 + u * 46, y}
	}
	for n in 0 ..< FTR_N do ftr_strand(dl, s, fig, n, p, 0, ftr_in(p, n, 0.25), a)
}

// Start agents on events: something drops onto the ribbon's end, and it runs on from there.
ftr_draw_events :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		return {2 + u * 44, 24 + f32(n - 2) * 1.9}
	}
	AT :: f32(0.42) // where the ribbon waits, and the event lands
	drop := ftr_sm(p, 0.25, 0.5)
	run := ftr_sm(p, 0.5, 0.85)
	for n in 0 ..< FTR_N do ftr_strand(dl, s, fig, n, p, 0, AT * ftr_in(p, n, 0.2) + (1 - AT) * run, a)
	if p > 0.18 {
		c := th.text
		c[3] *= a * ftr_sm(p, 0.18, 0.26)
		x := 2 + AT * 44
		y := 5 + drop * 19
		draw_rect(dl, Rect{s.x + x - 3, s.y + y - 3, 6, 6}, c, 3)
	}
}

// Schedule a prompt: a line a day, with a loop at nine on the days it runs.
ftr_draw_scheduled :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		y := 9 + f32(n) * 6.4
		at := f32(0.5)
		sp := f32(0.09)
		x0, x1 := f32(3), f32(45)
		if n == 4 do return {x0 + u * (x1 - x0), y} // the weekend: no loop
		// The loop: a full turn between at - sp and at + sp.
		if u < at - sp do return {x0 + u / (at - sp) * (at - sp) * (x1 - x0), y}
		if u > at + sp do return {x0 + u * (x1 - x0), y}
		k := (u - (at - sp)) / (2 * sp)
		g := k * 2 * math.PI
		R := f32(2.4) * ftr_sm(p, 0.3, 0.55)
		return {x0 + u * (x1 - x0) + math.sin(g) * R * 1.2, y - (1 - math.cos(g)) * R}
	}
	for n in 0 ..< FTR_N {
		col: Color
		if n == 4 do col = th.text_muted
		ftr_strand(dl, s, fig, n, p, 0, ftr_in(p, n, 0.3), a, col)
	}
}

// Let agents use apps: rings round a window, coming round one after another.
ftr_draw_cua :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	win := Rect{s.x + 16, s.y + 13, 16, 14}
	b := th.border_strong
	b[3] *= a
	draw_rect(dl, win, Color{}, 3, b, 1)
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		q := 2 + f32(n) * 1.5
		return rib_round(16 - q, 13 - q, 16 + 2 * q, 14 + 2 * q, 3 + q, u)
	}
	for n in 0 ..< FTR_N {
		k := ftr_sm(p, 0.04 + f32(n) * 0.06, 0.5 + f32(n) * 0.06)
		ftr_strand(dl, s, fig, n, p, 0, k, a, {}, 1)
	}
}

// Keep going while you sleep: the ribbon goes from this computer to another, and runs round
// that one while this one sleeps.
ftr_draw_remote :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	here := Rect{s.x + 4, s.y + 16, 10, 10}
	there := Rect{s.x + 31, s.y + 16, 10, 10}
	sleep := ftr_sm(p, 0.6, 0.8)
	b := th.border_strong
	b[3] *= a
	dim := b
	dim[3] *= 1 - 0.65 * sleep
	draw_rect(dl, here, Color{}, 2.5, dim, 1)
	draw_rect(dl, there, Color{}, 2.5, b, 1)
	fig :: proc(n: int, u, p: f32) -> [2]f32 {
		o := f32(n - 2) * 1.3
		return {14 + u * 17, 21 + o - math.sin(u * math.PI) * 10}
	}
	for n in 0 ..< FTR_N do ftr_strand(dl, s, fig, n, p, 0, ftr_in(p, n, 0.35), a, {}, 1)
	ring :: proc(n: int, u, p: f32) -> [2]f32 {
		q := 1.6 + f32(n) * 1.1
		return rib_round(31 - q, 16 - q, 10 + 2 * q, 10 + 2 * q, 2.5 + q, u)
	}
	for n in 0 ..< FTR_N {
		k := ftr_sm(p, 0.4 + f32(n) * 0.04, 0.78 + f32(n) * 0.04)
		ftr_strand(dl, s, ring, n, p, 0, k, a, {}, 0.9)
	}
}
