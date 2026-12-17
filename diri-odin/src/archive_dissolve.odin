package diri

import "core:math"
import "core:slice"

// ── Archive dissolve ─────────────────────────────────────────────────────────
// Settling a session from the sidebar crumbles its row. A ragged front sweeps it from the right end,
// where its Settle button is, with a thin ember line riding the front; grains lift off where the front
// passes and fall into the Settled count, which ticks once when they land. The row keeps its place
// until it is gone, then the rows below close the gap with the list's usual glide. Several rows
// settled together go top to bottom a beat apart and their grains land together.
// Settled with the pointer, the landing is one tap on the trackpad (haptics.odin), however many rows.
//
// The settle is saved at once; only the row's place in the list is held (sbg_rebuild asks
// ad_held), so quitting mid-dissolve loses nothing. The row's quads are masked by the main shader
// (shader.metal, dis_mask) through a few uniforms; the grains are ordinary quads. Nothing is
// allocated and no pipeline exists for it: with no row dissolving, the shader does one compare per
// vertex and the app does one compare per frame.
//
// Plain move (today's behaviour): Reduce Motion, the Settled shelf open (the row has a place to go
// in it), a row that is not on screen, Linux and Windows.

AD_MAX :: 16 // rows at once; matches DIRI_DISSOLVE_MAX (shader.metal, platform_macos.m)
AD_GRAINS :: 60 // grains per row
AD_FRONT_S :: f32(0.30) // the front crosses a row
AD_RELEASE_S :: f32(0.31) // the row leaves its place, the rows below start closing the gap
AD_STAGGER_S :: f32(0.06) // between rows settled together, top first
AD_STAGGER_SPAN :: f32(0.24) // many rows share this much
AD_ARRIVE_S :: f32(0.56) // after the last row's start: the grains land, the count ticks
AD_TICK_S :: f32(0.2)
AD_JAGGED :: f32(0.26) // how much of a point's turn is noise rather than distance (shader.metal: J)

Ad_Row :: struct {
	id:       [128]u8,
	id_len:   int,
	idx:      int,
	sec:      Sbg_Section, // where it stays until it is gone
	delay:    f32, // batch clock when its front starts
	rect:     Rect, // where it was drawn last, in the list's own space (y + scroll): its grains go on leaving from there while the list scrolls
	ink:      Color,
	seed:     u32,
	q0, q1:   i32,
	drawn:    bool, // drawn this frame
	placed:   bool, // seen on screen and given its start
	released: bool, // gone from its place
	grains:   bool, // it was on screen: its grains fly
	misses:   u8, // frames it was not drawn before it got its start
	pointer:  bool, // settled with the pointer: the landing is a tap on the trackpad (haptics.odin)
}

Archive_Dissolve :: struct {
	rows:      [AD_MAX]Ad_Row,
	n:         int,
	t:         f32, // batch clock
	arrive:    f32, // the grains land
	landed:    bool,
	pending:   i32, // rows already in Settled whose grains are still in the air: not counted yet
	felt:      bool, // one of them was settled with the pointer: one tap when they land, however many
	tick:      f32, // seconds since the count ticked; < 0 none
	published: bool,
	seeds:     u32,
}

g_ad := Archive_Dissolve{tick = -1}
g_ad_motion: bool // the renderer and tests: play whatever the system's Reduce Motion says
g_ad_off: bool // the renderer's "before"

when ODIN_OS == .Darwin {
	foreign import ad_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign ad_lib {
		diri_os_dissolve_set :: proc(rows: [^]f32, n: i32, ember: [^]f32) ---
	}
}

@(private = "file")
ad_find :: proc(id: string) -> int {
	for i in 0 ..< g_ad.n do if string(g_ad.rows[i].id[:g_ad.rows[i].id_len]) == id do return i
	return -1
}

// sbg_settle: the row at idx is being settled. True when it dissolves (its place is held).
ad_begin :: proc(app: ^App_State, idx: int) -> bool {
	when ODIN_OS != .Darwin do return false
	if g_ad_off do return false
	c := &app.sbg
	if !c.valid || idx < 0 || idx >= app.agent_count || idx >= MAX_AGENTS do return false
	sec := c.section[idx]
	if sec == .Settled || sec == .Hidden || sec == .Archived do return false
	if c.shelf_open[1] do return false // it shows up in the open shelf: the list's glide says where it went
	if c.row_pass[idx] != c.pass do return false // not laid out in the last pass
	id := agent_id(&app.agents[idx])
	if len(id) == 0 || len(id) > len(Ad_Row{}.id) do return false
	if ad_find(id) >= 0 do return true
	if g_ad.n >= AD_MAX do return false
	when ODIN_TEST {
		if !g_ad_motion do return false // other tests settle rows and expect them settled at once
	} else {
		if !g_ad_motion && diri_os_reduce_motion() do return false
	}
	if g_ad.n == 0 {
		g_ad.t = 0
		g_ad.arrive = 0
		g_ad.landed = false
		g_ad.pending = 0
		g_ad.felt = false
	}
	g_ad.seeds = g_ad.seeds * 747796405 + 2891336453
	r := &g_ad.rows[g_ad.n]
	r^ = Ad_Row{idx = idx, sec = sec, seed = g_ad.seeds, id_len = len(id), pointer = g_haptic_pointer}
	copy(r.id[:], id)
	g_ad.n += 1
	return true
}

// sbg_rebuild: a dissolving row keeps the section it had.
ad_held :: proc(i: int) -> (sec: Sbg_Section, ok: bool) {
	for k in 0 ..< g_ad.n {
		r := &g_ad.rows[k]
		if !r.released && r.idx == i do return r.sec, true
	}
	return
}

@(private = "file")
ad_row_of :: proc(idx: int) -> ^Ad_Row {
	for k in 0 ..< g_ad.n {
		r := &g_ad.rows[k]
		if !r.released && r.idx == idx do return r
	}
	return nil
}

// The row is crumbling: no hover, no clicks.
ad_dissolving :: proc(idx: int) -> bool {
	return g_ad.n > 0 && ad_row_of(idx) != nil
}

// The Settled count shows this many fewer until the grains land.
ad_pending :: proc() -> i32 {
	return g_ad.pending
}

// The count's tick: it dips a point and a half as the grains land, and comes back. 0..1 lift of its colour.
ad_tick :: proc() -> (dy: f32, lift: f32) {
	if g_ad.tick < 0 do return
	x := clamp(g_ad.tick / AD_TICK_S, 0, 1)
	dy = 1.5 * math.sin(x * math.PI) * (1 - x * 0.5)
	lift = 1 - x
	return
}

// The top of the frame: the clock, rows leaving their places, the grains landing.
ad_frame_begin :: proc(app: ^App_State, dt: f32) {
	when ODIN_OS == .Darwin {
		if g_ad.published {
			diri_os_dissolve_set(nil, 0, nil) // a frame that never reaches ad_frame_end masks nothing
			g_ad.published = false
		}
	}
	if g_ad.n == 0 && g_ad.tick < 0 do return
	g_ad.t += dt
	if g_ad.tick >= 0 {
		g_ad.tick += dt
		if g_ad.tick > AD_TICK_S do g_ad.tick = -1
	}
	busy := false
	for k in 0 ..< g_ad.n {
		r := &g_ad.rows[k]
		id := string(r.id[:r.id_len])
		if r.idx < 0 || r.idx >= app.agent_count || agent_id(&app.agents[r.idx]) != id {
			r.idx = -1
			for i in 0 ..< app.agent_count do if agent_id(&app.agents[i]) == id {
				r.idx = i
				break
			}
		}
		if !r.released && (r.idx < 0 || (r.placed && g_ad.t - r.delay >= AD_RELEASE_S)) {
			ad_release(app, r)
		}
		if !r.released do busy = true
	}
	if !g_ad.landed && g_ad.arrive > 0 && g_ad.t >= g_ad.arrive {
		g_ad.landed = true
		if g_ad.pending > 0 {
			g_ad.tick = 0
			if g_ad.felt do haptic(.Generic) // the frame the count ticks
		}
		g_ad.pending = 0
		g_ad.felt = false
	}
	if !busy && (g_ad.landed || g_ad.pending == 0) && g_ad.t >= g_ad.arrive + 0.06 {
		g_ad.n = 0
		g_ad.pending = 0
	}
}

@(private = "file")
ad_release :: proc(app: ^App_State, r: ^Ad_Row) {
	r.released = true
	if r.grains && !g_ad.landed {
		g_ad.pending += 1
		if r.pointer do g_ad.felt = true
	}
	if r.idx >= 0 && r.idx < MAX_AGENTS && r.idx == app.active_agent {
		app.sbg.row_pass[r.idx] = 0 // the open session is listed under Settled: it appears there, it doesn't slide
	}
	sbg_mark_dirty(app, true)
}

// sbg_draw_agent_row_slot, before the row: its backing, so the front has something to eat across the
// whole row and the ember line reads as one line. Returns the row's first quad.
ad_row_begin :: proc(dl: ^Draw_List, idx: int, r: Rect, filled: bool, th: ^Theme) -> (q0: i32, on: bool) {
	if g_ad.n == 0 do return
	if ad_row_of(idx) == nil do return
	q0 = dl.count
	if !filled do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	return q0, true
}

ad_row_end :: proc(dl: ^Draw_List, idx: int, q0: i32, r: Rect, scroll: f32, ink: Color) {
	row := ad_row_of(idx)
	if row == nil do return
	row.drawn = true
	row.rect = r
	row.rect.y += scroll
	row.q0, row.q1 = q0, dl.count
	row.ink = ink
}

// The end of the frame, after everything is drawn: new rows get their start (top to bottom), rows
// that were not on screen just move, and the platform gets this frame's masks. True while it plays.
ad_frame_end :: proc(app: ^App_State, th: ^Theme) -> bool {
	if g_ad.n == 0 do return g_ad.tick >= 0
	fresh: [AD_MAX]int
	m := 0
	for k in 0 ..< g_ad.n {
		r := &g_ad.rows[k]
		if r.placed || r.released do continue
		if !r.drawn {
			r.misses += 1
			if r.misses >= 2 {
				r.grains = false
				ad_release(app, r) // off screen, or not drawn as a row (a split pill): today's move
			}
			continue
		}
		fresh[m] = k
		m += 1
	}
	if m > 0 {
		Ad_By_Y :: struct {
			k: int,
			y: f32,
		}
		order: [AD_MAX]Ad_By_Y
		for i in 0 ..< m do order[i] = {fresh[i], g_ad.rows[fresh[i]].rect.y}
		slice.sort_by(order[:m], proc(a, b: Ad_By_Y) -> bool {return a.y < b.y})
		step := m > 1 ? min(AD_STAGGER_S, AD_STAGGER_SPAN / f32(m - 1)) : 0
		for i in 0 ..< m {
			r := &g_ad.rows[order[i].k]
			r.placed = true
			r.grains = true
			r.delay = g_ad.t + f32(i) * step
		}
		g_ad.arrive = max(g_ad.arrive, g_ad.t + f32(m - 1) * step + AD_ARRIVE_S)
		g_ad.landed = false
	}
	when ODIN_OS == .Darwin {
		buf: [AD_MAX * 8]f32
		n := 0
		for k in 0 ..< g_ad.n {
			r := &g_ad.rows[k]
			if !r.drawn || r.released || !r.placed do continue
			p := clamp((g_ad.t - r.delay) / AD_FRONT_S, 0, 1)
			if p <= 0 do continue
			o := buf[n * 8:]
			o[0], o[1], o[2], o[3] = r.rect.x, r.rect.y - scroll_shown(&app.sidebar_scroll), r.rect.w, r.rect.h
			o[4], o[5] = f32(r.q0), f32(r.q1)
			o[6], o[7] = p, f32(r.seed % 1000) / 1000
			n += 1
		}
		ember := ad_ember(th)
		if n > 0 {
			diri_os_dissolve_set(&buf[0], i32(n), &ember[0])
			g_ad.published = true
		}
	}
	for k in 0 ..< g_ad.n do g_ad.rows[k].drawn = false
	return true
}

ad_ember :: proc(th: ^Theme) -> Color {
	return th.dark ? Color{1.0, 0.6, 0.3, 0.95} : Color{0.9, 0.36, 0.06, 0.9}
}

// Where the grains land: the Settled count, or the bottom of the list when it is out of view.
ad_target :: proc(sg: ^Sidebar_Geom, app: ^App_State, sm: Size_Metrics) -> [2]f32 {
	vp := sg.list_vp_r
	r := sg.sbg.shelf_r[1]
	if r.w <= 0 do return {vp.x + vp.w - 40, vp.y + vp.h - 4}
	buf: [12]u8
	w := measure_text(ad_count_text(buf[:], sg.sbg.shelf_n[1]), sm.cap_pt, .Regular)
	p := [2]f32{r.x + r.w - 32 - w * 0.5, r.y + r.h * 0.5}
	p.y = clamp(p.y, vp.y + 4, vp.y + vp.h - 4)
	return p
}

ad_count_text :: proc(buf: []u8, n: i32) -> string {
	v := max(0, n - g_ad.pending)
	i := len(buf)
	for {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 || i == 0 do break
	}
	return string(buf[i:])
}

@(private = "file")
ad_hash :: proc(seed: u32, j, k: int) -> f32 {
	h := hash_u32(seed ~ (u32(j) * 0x9e3779b9) ~ (u32(k) * 0x85ebca6b))
	return f32(h & 0xffffff) / f32(0x1000000)
}

// One grain at batch time t with the list scrolled by `scroll`, in window points, or ok = false while it hasn't lifted off or after it landed.
Ad_Grain :: struct {
	x, y, size: f32,
	color:      Color,
}

ad_grain :: proc(r: ^Ad_Row, j: int, t, arrive, scroll: f32, target: [2]f32, ember: Color) -> (g: Ad_Grain, ok: bool) {
	h :: proc(r: ^Ad_Row, j, k: int) -> f32 {return ad_hash(r.seed, j, k)}
	u := h(r, j, 0) // 0 at the right end
	x0 := r.rect.x + r.rect.h * 0.3 + (1 - u) * (r.rect.w - r.rect.h * 0.6)
	y0 := r.rect.y - scroll + r.rect.h * (0.24 + 0.52 * h(r, j, 1))
	turn := clamp(u * (1 - AD_JAGGED) + h(r, j, 2) * AD_JAGGED, 0, 1) // the shader's f for this point, roughly
	ts := r.delay + (turn + 0.02) / 1.04 * AD_FRONT_S
	te := arrive + (h(r, j, 3) - 0.6) * 0.08
	if t < ts || t >= te do return
	lift := 0.07 + 0.06 * h(r, j, 4)
	k := t - ts
	p1 := [2]f32{x0 + 2 + (h(r, j, 5) - 0.5) * 7, y0 - 4 - 7 * h(r, j, 4)} // up, away from the front
	pos: [2]f32
	e: f32 = 0
	if k < lift {
		q := 1 - k / lift
		pos = {x0, y0} + ([2]f32{p1.x, p1.y} - {x0, y0}) * (1 - q * q)
	} else {
		v := clamp((k - lift) / max(te - ts - lift, 0.05), 0, 1)
		e = v * v * (3 - 2 * v)
		// Falls into the count from above.
		drop := min(abs(target.y - p1.y) * 0.45 + 10, 60)
		b1 := p1 + {0, -6}
		b2 := [2]f32{target.x + (p1.x - target.x) * 0.25, target.y - drop}
		a := 1 - e
		pos = p1 * (a * a * a) + b1 * (3 * a * a * e) + b2 * (3 * a * e * e) + target * (e * e * e)
	}
	cool := clamp(k / 0.16, 0, 1)
	c := Color{
		ember[0] + (r.ink[0] - ember[0]) * cool,
		ember[1] + (r.ink[1] - ember[1]) * cool,
		ember[2] + (r.ink[2] - ember[2]) * cool,
		r.ink[3] * (0.6 + 0.4 * h(r, j, 6)),
	}
	c[3] *= clamp(k / 0.03, 0, 1) * clamp((1 - e) / 0.08, 0, 1)
	g = Ad_Grain{pos.x, pos.y, (1.1 + 0.8 * h(r, j, 7)) * (1 - 0.35 * e), c}
	return g, c[3] > 0.004
}

// draw_sidebar_contents, after the rows: the grains in the air, inside the list's clip.
ad_draw_grains :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, sm: Size_Metrics) {
	if g_ad.n == 0 || g_ad.landed do return
	target := ad_target(sg, app, sm)
	ember := ad_ember(th)
	for k in 0 ..< g_ad.n {
		r := &g_ad.rows[k]
		if !r.grains || !r.placed do continue
		for j in 0 ..< AD_GRAINS {
			g, ok := ad_grain(r, j, g_ad.t, g_ad.arrive, scroll_shown(&app.sidebar_scroll), target, ember)
			if !ok do continue
			s := g.size
			draw_rect(dl, Rect{g.x - s * 0.5, g.y - s * 0.5, s, s}, g.color, s * 0.3)
		}
	}
}
