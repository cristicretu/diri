package diri

import "core:math"

// ═════════════════════════════════════════════════════════════════════════════
// THE RIBBON: diri.sh's seven ember strands (website/home.js), drawn by the app.
//
// One path, the d of the icon: a stem from above the window, the bowl, and a tail that runs out
// past the right edge. Each strand rides it at its own offset; the strands spread in the bowl and
// fan out along the tail, as on the site. The intro writes it in from the top; the arrival
// (welcome_arrive.odin) carries every point of it to rings around the composer box.
//
// Strokes are stamped circles, a run of them merged into one rounded rect where the stroke is
// straight up or across, so the whole ribbon is a few thousand quads for a few seconds, once.
// ═════════════════════════════════════════════════════════════════════════════

RIB_N :: 7
RIB_M :: 150
RIB_A0 :: f32(0.0) // where along the path the strands start: above the window
RIB_A1 :: f32(0.93) // and end: past its right edge
RIB_CX :: f32(690) // the middle of the d's body, in path units
RIB_CY :: f32(388)

RIB_PATH := [8][4][2]f32{
	{{640, -700}, {640, -300}, {638, 20}, {640, 220}},
	{{640, 220}, {642, 420}, {648, 600}, {632, 690}},
	{{632, 690}, {612, 790}, {520, 806}, {458, 792}},
	{{458, 792}, {356, 770}, {326, 676}, {342, 598}},
	{{342, 598}, {360, 512}, {452, 470}, {532, 492}},
	{{532, 492}, {630, 520}, {700, 640}, {812, 720}},
	{{812, 720}, {900, 782}, {1010, 790}, {1150, 760}},
	{{1150, 760}, {1400, 704}, {1700, 560}, {2300, 560}},
}

// The site's EMBER, one per strand.
RIB_EMBER := [RIB_N]Color{
	{1.000, 0.702, 0.420, 1}, // #ffb36b
	{1.000, 0.561, 0.353, 1}, // #ff8f5a
	{0.949, 0.380, 0.239, 1}, // #f2613d
	{0.898, 0.271, 0.353, 1}, // #e5455a
	{0.851, 0.227, 0.416, 1}, // #d93a6a
	{0.690, 0.329, 0.604, 1}, // #b0549a
	{0.541, 0.471, 0.847, 1}, // #8a78d8
}

Rib_Path :: struct {
	ready: bool,
	p:     [RIB_M + 1][2]f32, // the path, evenly by length
	nr:    [RIB_M + 1][2]f32, // its normal
	f:     [RIB_M + 1]f32, // fraction of the whole path
}

@(private = "file")
g_rib: Rib_Path

@(private = "file")
rib_init :: proc() {
	if g_rib.ready do return
	SUB :: 200
	pts: [len(RIB_PATH) * SUB + 1][2]f32
	cum: [len(RIB_PATH) * SUB + 1]f32
	k := 0
	for s in RIB_PATH {
		for j in 0 ..< SUB {
			t := f32(j) / SUB
			u := 1 - t
			for c in 0 ..< 2 do pts[k][c] = u * u * u * s[0][c] + 3 * u * u * t * s[1][c] + 3 * u * t * t * s[2][c] + t * t * t * s[3][c]
			k += 1
		}
	}
	pts[k] = RIB_PATH[len(RIB_PATH) - 1][3]
	for i in 1 ..< len(pts) do cum[i] = cum[i - 1] + math.hypot(pts[i][0] - pts[i - 1][0], pts[i][1] - pts[i - 1][1])
	total := cum[len(cum) - 1]
	j := 1
	for i in 0 ..= RIB_M {
		f := RIB_A0 + (RIB_A1 - RIB_A0) * f32(i) / RIB_M
		d := f * total
		for j < len(cum) - 1 && cum[j] < d do j += 1
		q := (d - cum[j - 1]) / max(cum[j] - cum[j - 1], 1e-6)
		g_rib.p[i] = pts[j - 1] + (pts[j] - pts[j - 1]) * q
		g_rib.f[i] = f
	}
	for i in 0 ..= RIB_M {
		a := g_rib.p[max(0, i - 1)]
		b := g_rib.p[min(RIB_M, i + 1)]
		l := max(math.hypot(b[0] - a[0], b[1] - a[1]), 1e-6)
		g_rib.nr[i] = {-(b[1] - a[1]) / l, (b[0] - a[0]) / l}
	}
	g_rib.ready = true
}

// The d's size for a window: the site's hero at 1280×800 is about half scale.
rib_scale :: proc(w, h: f32) -> f32 {
	return max(f32(0.22), min(w / 1280, h / 800) * 0.5)
}

// How wide a strand is drawn.
rib_width :: proc(w, h: f32) -> f32 {
	return max(f32(2.2), 78 * rib_scale(w, h) / RIB_N * 0.64)
}

// Point i of strand n as the d, at time t (the strands breathe and the tail sways).
rib_pose_d :: proc(n, i: int, w, h, t: f32) -> [2]f32 {
	rib_init()
	s := rib_scale(w, h)
	F := g_rib.f[i]
	o := f32(n - 3)
	k := wl_smooth((F - 0.6) / 0.3)
	loop := math.sin(clamp((F - 0.24) / 0.34, 0, 1) * math.PI)
	off := o * 78 * s / RIB_N * (1 + loop * (0.5 + 0.06 * math.sin(t * 0.6 + f32(n) * 1.7)))
	off += o * k * h * 0.035 + k * math.sin(F * 9 + t * 0.5 + f32(n) * 2.1) * 12 * s
	p := g_rib.p[i]
	nr := g_rib.nr[i]
	return {w * 0.5 + (p[0] - RIB_CX) * s + nr[0] * off, h * 0.48 + (p[1] - RIB_CY) * s + nr[1] * off}
}

// A point along a rounded rect, f in 0..1 from the middle of its foot, round to the left.
rib_round :: proc(x, y, w, h, rad, f: f32) -> [2]f32 {
	r := min(rad, w * 0.5, h * 0.5)
	a := w - 2 * r
	b := h - 2 * r
	q := f32(math.PI) * r * 0.5
	d := clamp(f, 0, 1) * (2 * (a + b) + 4 * q)
	if d <= a * 0.5 do return {x + w * 0.5 - d, y + h}
	d -= a * 0.5
	if d <= q do return {x + r - math.sin(d / r) * r, y + h - r + math.cos(d / r) * r}
	d -= q
	if d <= b do return {x, y + h - r - d}
	d -= b
	if d <= q do return {x + r - math.cos(d / r) * r, y + r - math.sin(d / r) * r}
	d -= q
	if d <= a do return {x + r + d, y}
	d -= a
	if d <= q do return {x + w - r + math.sin(d / r) * r, y + r - math.cos(d / r) * r}
	d -= q
	if d <= b do return {x + w, y + r + d}
	d -= b
	if d <= q do return {x + w - r + math.cos(d / r) * r, y + h - r + math.sin(d / r) * r}
	d -= q
	return {x + w - r - d, y + h}
}

// ── Drawing a strand ─────────────────────────────────────────────────────────

@(private = "file")
Rib_Pen :: struct {
	dl:       ^Draw_List,
	r:        f32,
	col:      Color,
	w, h:     f32,
	on:       bool,
	mode:     u8, // 0 one dot, 1 a run straight down, 2 a run straight across
	x0, y0:   f32,
	x1, y1:   f32,
}

@(private = "file")
rib_pen_flush :: proc(p: ^Rib_Pen) {
	if !p.on do return
	p.on = false
	r := p.r
	switch p.mode {
	case 1:
		draw_rect(p.dl, Rect{p.x0 - r, min(p.y0, p.y1) - r, 2 * r, abs(p.y1 - p.y0) + 2 * r}, p.col, r)
	case 2:
		draw_rect(p.dl, Rect{min(p.x0, p.x1) - r, p.y0 - r, abs(p.x1 - p.x0) + 2 * r, 2 * r}, p.col, r)
	case:
		draw_rect(p.dl, Rect{p.x0 - r, p.y0 - r, 2 * r, 2 * r}, p.col, r)
	}
}

@(private = "file")
rib_pen_dot :: proc(p: ^Rib_Pen, x, y: f32) {
	m := p.r + 2
	if x < -m || y < -m || x > p.w + m || y > p.h + m {
		rib_pen_flush(p)
		return
	}
	EPS :: f32(0.1) // more, and a run that starts in a curve sits a pixel off
	if p.on {
		switch p.mode {
		case 0:
			if abs(x - p.x0) < EPS {p.mode = 1; p.x1, p.y1 = p.x0, y; return}
			if abs(y - p.y0) < EPS {p.mode = 2; p.x1, p.y1 = x, p.y0; return}
		case 1:
			if abs(x - p.x0) < EPS {p.y1 = y; return}
		case 2:
			if abs(y - p.y0) < EPS {p.x1 = x; return}
		}
		rib_pen_flush(p)
	}
	p.on = true
	p.mode = 0
	p.x0, p.y0, p.x1, p.y1 = x, y, x, y
}

// Draws the polyline pts from index position a to z (fractional), width wd.
rib_stroke :: proc(dl: ^Draw_List, pts: []([2]f32), a, z: f32, wd: f32, col: Color, w, h: f32) {
	if z <= a || wd < 0.3 || len(pts) < 2 do return
	pen := Rib_Pen{dl = dl, r = wd * 0.5, col = col, w = w, h = h}
	sp := max(f32(0.6), wd * 0.32)
	last := len(pts) - 1
	at :: proc(pts: []([2]f32), u: f32) -> [2]f32 {
		i := clamp(int(u), 0, len(pts) - 2)
		q := u - f32(i)
		return pts[i] + (pts[i + 1] - pts[i]) * q
	}
	a := clamp(a, 0, f32(last))
	z := clamp(z, 0, f32(last))
	prev := at(pts, a)
	rib_pen_dot(&pen, prev[0], prev[1])
	carry: f32 = 0
	u := a
	for u < z {
		nu := min(z, math.floor(u) + 1)
		nxt := at(pts, nu)
		dx, dy := nxt[0] - prev[0], nxt[1] - prev[1]
		seg := math.hypot(dx, dy)
		d := sp - carry
		for d <= seg {
			k := d / seg
			rib_pen_dot(&pen, prev[0] + dx * k, prev[1] + dy * k)
			d += sp
		}
		carry = seg - (d - sp)
		prev = nxt
		u = nu
	}
	rib_pen_dot(&pen, prev[0], prev[1])
	rib_pen_flush(&pen)
}

// The intro's ribbon: written in from the top between `from` and `from + dur`, strand by strand.
rib_draw_intro :: proc(dl: ^Draw_List, w, h, t: f32, from: f32 = 0.25, dur: f32 = 2.05) {
	pts: [RIB_M + 1][2]f32
	wd := rib_width(w, h)
	for n in 0 ..< RIB_N {
		x := clamp((t - from - f32(n) * 0.035) / dur, 0, 1)
		head := x < 0.5 ? 4 * x * x * x : 1 - math.pow(-2 * x + 2, 3) / 2
		if head <= 0 do continue
		for i in 0 ..= RIB_M do pts[i] = rib_pose_d(n, i, w, h, t)
		rib_stroke(dl, pts[:], 0, head * RIB_M, wd, RIB_EMBER[n], w, h)
	}
}
