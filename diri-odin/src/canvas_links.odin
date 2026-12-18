package diri

import "base:runtime"
import "core:math"

// ── Canvas links: who started whom, and who wrote to whom ──────────────────
// Lines between tiles for the relationships the app already keeps:
//   Spawned  a session's parent (Agent_Thread.parent_id: spawn, diri_set_parent). A solid line that
//            narrows from the parent to the child, so the direction reads without an arrowhead.
//   Message  one session wrote to another: a tag or report_to_parent (a cross-agent message with
//            mention.child_thread_id), or diri_send_message (Store_Thread.turn_by). A thin dashed
//            line, no direction. A pair that is already parent and child shows only that line.
//
// Lines live in world space under the tiles, so they never cover a tile's text, and leave and enter
// at tile edges: the next row from bottom to top, a neighbour side to side, a tile further along the
// same row by an arc through the gap above it. They show the fleet's shape from afar and fade out as
// the text becomes readable. Hovering a tile (or choosing it with the arrows, or selecting it)
// brightens its lines and its lineage and dims the rest. Settled, snoozed and closed sessions have no
// tile, so their lines are not drawn.
//
// Cost: the list is rebuilt only when the tiles, parents or messages change. A line that appears
// while the canvas is open draws itself in once; otherwise nothing here asks for a frame.

CANVAS_LINK_MAX    :: 2048
CANVAS_LINK_GROW_S :: f32(0.6)  // a new line drawing itself in
CANVAS_TRACE_S     :: f32(0.12) // hover tracing in and out
CANVAS_LINK_Z_LO   :: f32(0.28) // lines are whole below this zoom...
CANVAS_LINK_Z_HI   :: f32(0.6)  // ...and gone above this one, where the text is readable

Canvas_Link_Kind :: enum u8 {
	Spawned,
	Message,
}

Canvas_Link :: struct {
	from, to: i32, // tiles. Spawned: parent → child
	kind:     Canvas_Link_Kind,
	lit:      bool,
	key:      u64,
	grow:     f32, // how much of it is drawn, 0..1
}

Canvas_Link_Geom :: struct {
	from_x, from_y: f32,
	to_x, to_y:     f32,
	route_fp:       u64,
	wp0, wc1, wc2, wp3: [2]f32,
	wbx0, wby0, wbx1, wby1: f32,
	w_chord:        f32,
	segs:           int,
	w_pts:          [41][2]f32,
	w_seg_len:      [40]f32,
	w_total:        f32,
}

Canvas_Links :: struct {
	list:       [CANVAS_LINK_MAX]Canvas_Link,
	geom:       [dynamic]Canvas_Link_Geom,
	n:          int,
	fp:         u64,
	primed:     bool, // lines there when the canvas opened don't draw in
	known:      map[u64]struct{},
	growing:    bool,
	// tracing
	trace:      f32, // 0..1: how much the lit lines stand out
	trace_on:   bool,
	focus_fp:   u64,
	lit:        [MAX_AGENTS]bool, // tiles
	stat_quads: int,
}

g_links: Canvas_Links

@(private = "file")
lk_smooth :: proc(t: f32) -> f32 {
	u := clamp(t, 0, 1)
	return u * u * (3 - 2 * u)
}

@(private = "file")
lk_hash :: proc(s: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	for c in transmute([]u8)s do h = (h ~ u64(c)) * 0x100000001b3
	return h
}

@(private = "file")
lk_mix :: #force_inline proc(h, v: u64) -> u64 {return (h ~ v) * 0x100000001b3}

// The same pair gives the same key either way round; the kind keeps a spawn and a message apart.
canvas_link_key :: proc(a, b: string, kind: Canvas_Link_Kind) -> u64 {
	return (lk_hash(a) ~ lk_hash(b)) + (kind == .Spawned ? 0x9e3779b97f4a7c15 : 0)
}

canvas_links_reset :: proc() {
	l := &g_links
	l.n = 0
	l.fp = 0
	l.primed = false
	l.growing = false
	l.trace = 0
	l.trace_on = false
	l.focus_fp = 0
	clear(&l.known)
	delete(l.geom)
	l.geom = nil
}

@(private = "file")
links_fp :: proc(app: ^App_State) -> u64 {
	c := &g_canvas
	h := lk_mix(0xcbf29ce484222325, c.layout_fp)
	h = lk_mix(h, u64(c.n))
	for i in 0 ..< c.n {
		a := &app.agents[c.tiles[i].agent]
		h = lk_mix(h, u64(a.parent_id_len))
		if a.parent_id_len > 0 do h = lk_mix(h, lk_hash(string(a.parent_id_buf[:a.parent_id_len])))
	}
	if app.client.has_state {
		h = lk_mix(h, app.client.roster_version)
		for &th in app.client.state.threads {
			h = lk_mix(h, u64(len(th.messages)) << 32 | u64(len(th.turn_by)))
		}
	}
	return h
}

// Rebuilds the list when tiles, parents or messages changed. Lines new since the canvas opened grow in.
canvas_links_ensure :: proc(app: ^App_State) {
	l := &g_links
	c := &g_canvas
	fp := links_fp(app)
	if fp == l.fp && l.primed do return
	l.fp = fp

	// What was still growing keeps its progress across the rebuild.
	Grow :: struct {
		key:  u64,
		grow: f32,
	}
	old := make([dynamic]Grow, 0, 8, context.temp_allocator)
	for k in 0 ..< l.n do if l.list[k].grow < 1 do append(&old, Grow{l.list[k].key, l.list[k].grow})

	tile_of := make(map[string]i32, max(c.n, 1), context.temp_allocator)
	for i in 0 ..< c.n do tile_of[agent_id(&app.agents[c.tiles[i].agent])] = i32(i)
	seen := make(map[u64]bool, 64, context.temp_allocator)
	n := 0
	add :: proc(l: ^Canvas_Links, n: ^int, seen: ^map[u64]bool, from, to: i32, kind: Canvas_Link_Kind, key: u64) {
		if from == to || n^ >= CANVAS_LINK_MAX || key in seen^ do return
		seen[key] = true
		l.list[n^] = Canvas_Link{from = from, to = to, kind = kind, key = key, grow = 1}
		n^ += 1
	}
	for i in 0 ..< c.n {
		a := &app.agents[c.tiles[i].agent]
		if a.parent_id_len == 0 do continue
		pid := string(a.parent_id_buf[:a.parent_id_len])
		if p, ok := tile_of[pid]; ok do add(l, &n, &seen, p, i32(i), .Spawned, canvas_link_key(pid, agent_id(a), .Spawned))
	}
	if app.client.has_state {
		for &th in app.client.state.threads {
			ti, ok := tile_of[th.id]
			if !ok do continue
			for &m in th.messages {
				mi := &m.mention
				if !mi.is_cross_agent || len(mi.child_thread_id) == 0 do continue
				ci, cok := tile_of[mi.child_thread_id]
				if !cok || canvas_link_key(th.id, mi.child_thread_id, .Spawned) in seen do continue
				add(l, &n, &seen, ti, ci, .Message, canvas_link_key(th.id, mi.child_thread_id, .Message))
			}
			if len(th.turn_by) > 0 {
				if bi, bok := tile_of[th.turn_by]; bok && !(canvas_link_key(th.id, th.turn_by, .Spawned) in seen) {
					add(l, &n, &seen, bi, ti, .Message, canvas_link_key(th.turn_by, th.id, .Message))
				}
			}
		}
	}
	l.n = n
	if l.geom == nil && n > 0 {
		l.geom = make([dynamic]Canvas_Link_Geom, n, max(n, 32), runtime.heap_allocator())
	} else {
		resize(&l.geom, n)
		for k in 0 ..< n do l.geom[k].route_fp = 0
	}
	if l.known == nil && n > 0 do l.known = make(map[u64]struct{}, max(n * 2, 64), runtime.heap_allocator())
	for k in 0 ..< n {
		lk := &l.list[k]
		if !(lk.key in l.known) {
			l.known[lk.key] = {}
			if l.primed {
				lk.grow = 0
				l.growing = true
			}
			continue
		}
		for o in old do if o.key == lk.key do lk.grow = o.grow
	}
	l.primed = true
	l.focus_fp = 0 // what is lit depends on the lines
}

// The tiles whose lines stand out: the hovered one, else the one chosen with the arrows, else the
// selected ones. Lights each one's lines, its whole lineage (parents up, children down), and the
// tiles at the other end of its messages.
@(private = "file")
links_light :: proc(app: ^App_State, focus: []i32) {
	l := &g_links
	c := &g_canvas
	for i in 0 ..< c.n do l.lit[i] = false
	for k in 0 ..< l.n do l.list[k].lit = false
	l.trace_on = false
	if len(focus) == 0 do return
	in_focus: [MAX_AGENTS]bool
	for f in focus do if f >= 0 && int(f) < c.n do in_focus[f] = true
	// Lineage: up through parents, down through children.
	up, down: [MAX_AGENTS]bool
	for f in focus do if f >= 0 && int(f) < c.n do up[f], down[f] = true, true
	for changed := true; changed; {
		changed = false
		for k in 0 ..< l.n {
			lk := &l.list[k]
			if lk.kind != .Spawned do continue
			if up[lk.to] && !up[lk.from] do up[lk.from], changed = true, true
			if down[lk.from] && !down[lk.to] do down[lk.to], changed = true, true
		}
	}
	for k in 0 ..< l.n {
		lk := &l.list[k]
		on := false
		if lk.kind == .Spawned {
			on = (up[lk.to] && up[lk.from]) || (down[lk.from] && down[lk.to])
		}
		if in_focus[lk.from] || in_focus[lk.to] do on = true
		if !on do continue
		lk.lit = true
		l.lit[lk.from] = true
		l.lit[lk.to] = true
		l.trace_on = true
	}
	for f in focus do if f >= 0 && int(f) < c.n do l.lit[f] = true
}

// Once a frame while the canvas is open: growth, and tracing toward what is under the pointer.
canvas_links_tick :: proc(app: ^App_State, focus: []i32, dt: f32) -> (anim: bool) {
	l := &g_links
	canvas_links_ensure(app)
	h := lk_mix(0xcbf29ce484222325, l.fp)
	for f in focus do h = lk_mix(h, u64(f) + 1)
	if h != l.focus_fp {
		l.focus_fp = h
		links_light(app, focus)
	}
	if l.growing {
		l.growing = false
		for k in 0 ..< l.n {
			lk := &l.list[k]
			if lk.grow >= 1 do continue
			lk.grow = min(1, lk.grow + dt / CANVAS_LINK_GROW_S)
			if lk.grow < 1 do l.growing = true
		}
		anim = true
	}
	target: f32 = l.trace_on ? 1 : 0
	if l.trace != target {
		step := dt / CANVAS_TRACE_S
		l.trace = target > l.trace ? min(target, l.trace + step) : max(target, l.trace - step)
		anim = true
	}
	return anim
}

// How much a tile shows while a lineage is traced: 1 lit, less when it is not part of it.
canvas_links_tile_dim :: proc(t: int) -> f32 {
	l := &g_links
	if l.trace <= 0 || t < 0 || t >= g_canvas.n || l.lit[t] do return 0
	return l.trace
}

// How visible lines are at zoom `z`: whole far out, gone where text is readable.
canvas_links_alpha :: proc(z: f32) -> f32 {
	return 1 - lk_smooth((z - CANVAS_LINK_Z_LO) / (CANVAS_LINK_Z_HI - CANVAS_LINK_Z_LO))
}

// The curve between two tiles (world): where it leaves `a`, its two control points, where it enters `b`.
canvas_link_route :: proc(a, b: Rect) -> (p0, c1, c2, p3: [2]f32) {
	acx, acy := a.x + a.w * 0.5, a.y + a.h * 0.5
	bcx, bcy := b.x + b.w * 0.5, b.y + b.h * 0.5
	dx, dy := bcx - acx, bcy - acy
	tw, th := max(a.w, 1), max(a.h, 1)
	if abs(dy) < th * 0.5 {
		if abs(dx) < tw * 1.6 {
			// Next to each other: side to side.
			s: f32 = dx >= 0 ? 1 : -1
			p0 = {acx + s * a.w * 0.5, acy}
			p3 = {bcx - s * b.w * 0.5, bcy}
			k := max(abs(p3.x - p0.x) * 0.5, tw * 0.04)
			c1 = {p0.x + s * k, p0.y}
			c2 = {p3.x - s * k, p3.y}
			return
		}
		// Further along the same row: an arc through the gap above it.
		p0 = {acx, a.y}
		p3 = {bcx, b.y}
		h := min(abs(dx) * 0.25, th * 0.3)
		c1 = {p0.x, p0.y - h}
		c2 = {p3.x, p3.y - h}
		return
	}
	// Another row: from the edge facing it to the edge facing back, a little toward the other tile
	// along it, so a parent's lines to several children leave from different points.
	s: f32 = dy >= 0 ? 1 : -1
	lean := clamp(dx / (tw * 4), -1, 1) * 0.3
	p0 = {acx + lean * a.w, acy + s * a.h * 0.5}
	p3 = {bcx - lean * b.w, bcy - s * b.h * 0.5}
	k := max(abs(p3.y - p0.y) * 0.5, th * 0.12)
	c1 = {p0.x, p0.y + s * k}
	c2 = {p3.x, p3.y - s * k}
	return
}

@(private = "file")
bez :: #force_inline proc(p0, c1, c2, p3: [2]f32, t: f32) -> [2]f32 {
	u := 1 - t
	return p0 * (u * u * u) + c1 * (3 * u * u * t) + c2 * (3 * u * t * t) + p3 * (t * t * t)
}

// One straight piece of a line (shader kind 22): thickness w0 → w1, `s0` along the whole line where
// it starts (for dashes), `period` 0 for solid.
draw_line_piece :: proc(dl: ^Draw_List, a, b: [2]f32, w0, w1, s0, period, on: f32, color: Color) {
	pad := max(w0, w1, 1) * 0.5 + 1
	x0, y0 := min(a.x, b.x) - pad, min(a.y, b.y) - pad
	x1, y1 := max(a.x, b.x) + pad, max(a.y, b.y) + pad
	cx, cy := (x0 + x1) * 0.5, (y0 + y1) * 0.5
	draw_push(dl, Quad{
		x = x0, y = y0, w = x1 - x0, h = y1 - y0,
		r = color[0], g = color[1], b = color[2], a = color[3],
		border_r = a.x - cx, border_g = a.y - cy, border_b = b.x - cx, border_a = b.y - cy,
		corner_radius = w0, border_width = w1, shadow_blur = s0,
		kind = 22,
		u0 = period, v0 = on, u1 = period, v1 = on,
	})
}

@(private = "file")
Link_Rect :: struct {
	x0, y0, x1, y1: f32,
}

// Draws a..b except where it crosses a tile (screen rects). `seg_l` is |b - a|.
@(private = "file")
piece_outside_tiles :: proc(dl: ^Draw_List, tiles: []Link_Rect, a, b: [2]f32, seg_l, w0, w1, s0, period, on: f32, color: Color) {
	Span :: struct {
		lo, hi: f32,
	}
	spans: [8]Span
	spans[0] = {0, 1}
	ns := 1
	d := b - a
	bx0, by0 := min(a.x, b.x), min(a.y, b.y)
	bx1, by1 := max(a.x, b.x), max(a.y, b.y)
	for r in tiles {
		if bx1 < r.x0 || bx0 > r.x1 || by1 < r.y0 || by0 > r.y1 do continue
		// Liang-Barsky: the part of the piece inside r.
		lo, hi: f32 = 0, 1
		p := [4]f32{-d.x, d.x, -d.y, d.y}
		q := [4]f32{a.x - r.x0, r.x1 - a.x, a.y - r.y0, r.y1 - a.y}
		inside := true
		for k in 0 ..< 4 {
			if abs(p[k]) < 1e-6 {
				if q[k] < 0 do inside = false
				continue
			}
			t := q[k] / p[k]
			if p[k] < 0 {lo = max(lo, t)} else {hi = min(hi, t)}
		}
		if !inside || hi - lo <= 1e-4 do continue
		// Take [lo, hi] out of every span.
		out: [8]Span
		no := 0
		for sp in spans[:ns] {
			if hi <= sp.lo || lo >= sp.hi {
				if no < len(out) {out[no] = sp; no += 1}
				continue
			}
			if lo > sp.lo && no < len(out) {out[no] = {sp.lo, lo}; no += 1}
			if hi < sp.hi && no < len(out) {out[no] = {hi, sp.hi}; no += 1}
		}
		spans, ns = out, no
		if ns == 0 do return
	}
	for sp in spans[:ns] {
		if (sp.hi - sp.lo) * seg_l < 0.25 do continue
		draw_line_piece(dl, a + d * sp.lo, a + d * sp.hi, w0 + (w1 - w0) * sp.lo, w0 + (w1 - w0) * sp.hi, s0 + seg_l * sp.lo, period, on, color)
	}
}

// Every line, under the tiles. `keep` fades the canvas' own marks as the camera lands.
canvas_links_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, fr: Canvas_Frame, keep: f32) {
	l := &g_links
	c := &g_canvas
	l.stat_quads = 0
	za := canvas_links_alpha(c.cam.z) * keep
	if za < 0.004 || l.n == 0 do return
	q0 := dl.count
	area := fr.area
	area_x1, area_y1 := area.x + area.w, area.y + area.h
	// Tiles are see-through glass: a line passing behind one is cut where it crosses it.
	tiles := make([dynamic]Link_Rect, 0, c.n * 2 + c.ni, context.temp_allocator)
	for i in 0 ..< c.n {
		sr := canvas_rect_w2s(c.cam, fr.vp, c.tiles[i].r)
		sx1, sy1 := sr.x + sr.w, sr.y + sr.h
		if sr.x > area_x1 || sx1 < area.x || sr.y > area_y1 || sy1 < area.y do continue
		append(&tiles, Link_Rect{sr.x, sr.y, sx1, sy1})
		// and its name above it, once the name is there to read (canvas_draw_over fades it in from 50 to 90)
		if sr.w > 64 do append(&tiles, Link_Rect{sr.x, sr.y - 21, sx1, sr.y})
	}
	// Islands' names stay clear too.
	if keep > 0.5 {
		for ii in 0 ..< c.ni {
			r, _ := canvas_isle_name_rect(app, ii)
			append(&tiles, Link_Rect{r.x, r.y, r.x + r.w, r.y + r.h})
		}
	}
	z := c.cam.z
	ox := c.fr.vp.x - c.cam.x * z
	oy := c.fr.vp.y - c.cam.y * z
	lfp := c.layout_fp | 1
	hit_buf: [64]Link_Rect = ---
	for k in 0 ..< l.n {
		lk := &l.list[k]
		if int(lk.from) >= c.n || int(lk.to) >= c.n do continue
		fr_r := c.tiles[lk.from].r
		to_r := c.tiles[lk.to].r
		g := &l.geom[k]
		if g.route_fp != lfp || g.from_x != fr_r.x || g.from_y != fr_r.y || g.to_x != to_r.x || g.to_y != to_r.y {
			g.from_x, g.from_y = fr_r.x, fr_r.y
			g.to_x, g.to_y = to_r.x, to_r.y
			g.route_fp = lfp
			wp0, wc1, wc2, wp3 := canvas_link_route(fr_r, to_r)
			g.wp0, g.wc1, g.wc2, g.wp3 = wp0, wc1, wc2, wp3
			g.wbx0 = min(wp0.x, wc1.x, wc2.x, wp3.x)
			g.wby0 = min(wp0.y, wc1.y, wc2.y, wp3.y)
			g.wbx1 = max(wp0.x, wc1.x, wc2.x, wp3.x)
			g.wby1 = max(wp0.y, wc1.y, wc2.y, wp3.y)
			dx, dy := wp3.x - wp0.x, wp3.y - wp0.y
			g.w_chord = math.sqrt(dx * dx + dy * dy)
			g.segs = 0
		}
		// Screen AABB from cached world AABB; skip when off screen.
		bx0, by0 := ox + g.wbx0 * z, oy + g.wby0 * z
		bx1, by1 := ox + g.wbx1 * z, oy + g.wby1 * z
		if bx1 < area.x || bx0 > area_x1 || by1 < area.y || by0 > area_y1 do continue
		chord := g.w_chord * z
		segs := clamp(int(chord / 14), 3, len(g.w_pts) - 1)
		if g.segs != segs {
			inv := f32(1) / f32(segs)
			for i in 0 ..= segs do g.w_pts[i] = bez(g.wp0, g.wc1, g.wc2, g.wp3, f32(i) * inv)
			wt: f32 = 0
			for i in 0 ..< segs {
				d := g.w_pts[i + 1] - g.w_pts[i]
				sl := math.sqrt(d.x * d.x + d.y * d.y)
				g.w_seg_len[i] = sl
				wt += sl
			}
			g.w_total = wt
			g.segs = segs
		}
		total := g.w_total * z
		if total < 1 do continue
		emph: f32 = lk.lit ? 1 + 0.7 * l.trace : 1 - 0.8 * l.trace
		col: Color
		w0, w1, period, on: f32
		switch lk.kind {
		case .Spawned:
			col = th.text_secondary
			col[3] *= 0.55 * za * emph
			w0, w1 = 2.2, 1.0
		case .Message:
			col = th.text_muted
			col[3] *= 0.5 * za * emph
			w0, w1 = 1.1, 1.1
			period, on = 7, 0.45
		}
		if lk.lit && l.trace > 0 {
			w0 += 0.6 * l.trace
			w1 += 0.6 * l.trace
		}
		if col[3] < 0.004 do continue
		// Pre-filter tiles against this link's screen AABB once before the segment loop.
		nhit := 0
		overflow := false
		for r in tiles {
			if bx1 < r.x0 || bx0 > r.x1 || by1 < r.y0 || by0 > r.y1 do continue
			if nhit < len(hit_buf) {
				hit_buf[nhit] = r
				nhit += 1
			} else {
				overflow = true
				break
			}
		}
		hit := overflow ? tiles[:] : hit_buf[:nhit]
		upto := total * canvas_ease(lk.grow)
		inv_total := f32(1) / total
		run: f32 = 0
		wp := g.w_pts[0]
		a := [2]f32{ox + wp.x * z, oy + wp.y * z}
		for i in 0 ..< segs {
			wpn := g.w_pts[i + 1]
			b := [2]f32{ox + wpn.x * z, oy + wpn.y * z}
			sl := g.w_seg_len[i] * z
			if run >= upto do break
			seg_l := sl
			if run + sl > upto {
				f := (upto - run) / max(sl, 1e-3)
				b = a + (b - a) * f
				seg_l = upto - run
			}
			t0, t1 := run * inv_total, min(run + sl, total) * inv_total
			pw0, pw1 := w0 + (w1 - w0) * t0, w0 + (w1 - w0) * t1
			if len(hit) == 0 {
				if seg_l >= 0.25 do draw_line_piece(dl, a, b, pw0, pw1, run, period, on, col)
			} else {
				piece_outside_tiles(dl, hit, a, b, seg_l, pw0, pw1, run, period, on, col)
			}
			run += sl
			a = b
		}
	}
	l.stat_quads = int(dl.count - q0)
}
