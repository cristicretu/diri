package diri

import "core:math"

// ── Canvas: every session on one plane you can zoom out of and back into ─────
// Pinch out (or ⌥⌘-) on a session and it shrinks into its tile on a plane of every session the
// sidebar lists, grouped by project. Pinch in on a tile, click it or press Return and the camera
// flies into it until the tile is the session again. A tile at zoom 1 is exactly the sheet, so the
// whole trip is one continuous camera move with no mode switch.
//
//   zoom < CANVAS_Z_CARD   cards: name and status at a readable size; waiting tiles are tinted
//   zoom ≥ CANVAS_Z_CARD   miniatures of the real chat or terminal, the name above the tile
//   zoom = 1               the session itself (the canvas closes)
//
// Cost: nothing runs while the canvas is closed (one compare per event). While it is open, frames
// come only from input, the camera animation, or data that changed a visible tile. A miniature is
// drawn once into a scratch list through the normal chat / terminal renderers, kept as quads in
// sheet coordinates (text as lines while it is too small to read), and replayed scaled every frame
// until its content changes. Tiles outside the window are skipped. Everything is freed on close.

CANVAS_Z_CARD      :: f32(0.2)   // cards below, miniatures above
CANVAS_Z_BAND      :: f32(0.05)  // cards and miniatures crossfade over this much zoom
CANVAS_Z_LAND      :: f32(0.72)  // a pinch released above this lands in a tile
CANVAS_Z_FIRST     :: f32(0.4)   // where the first zoom-out key goes
CANVAS_Z_MIN_ABS   :: f32(0.02)
CANVAS_GLYPH_PT    :: f32(5.5)   // smaller than this on screen, text draws as lines
CANVAS_GAP_X       :: f32(0.08)  // between tiles of a project, of a tile's width
CANVAS_GAP_Y       :: f32(0.16)  // of a tile's height: room for the names above the tiles
CANVAS_GROUP_GAP_X :: f32(0.20)
CANVAS_GROUP_GAP_Y :: f32(0.34)  // room for the project's name
CANVAS_ANIM_S      :: f32(0.34)
CANVAS_CACHE_QUADS :: 40_000     // ~5 MB of kept miniatures, freed when the canvas closes
CANVAS_SCRATCH     :: 24_576
CANVAS_FRAME_RESERVE :: i32(2_500) // quads left for what draws over the canvas

// Magnify event phases (Event.key, platform_macos.m magnifyWithEvent:)
CANVAS_MAG_BEGAN :: i32(1)
CANVAS_MAG_ENDED :: i32(4)
CANVAS_MAG_SMART :: i32(8) // two-finger double tap

Canvas_Level :: enum u8 {
	Card,
	Mini,
	Live,
}

// World point at the viewport's top-left, and zoom (screen points per world unit).
Canvas_Cam :: struct {
	x, y, z: f32,
}

Canvas_Tile :: struct {
	agent: i32,
	group: i32, // -1 = no project
	r:     Rect, // world
}

Canvas_Block :: struct {
	group: i32,
	r:     Rect, // world: the project's tiles
}

Canvas_Mini :: struct {
	key:   u64,
	id:    u64,
	used:  u64,
	quads: [dynamic]Quad, // sheet-relative
}

Canvas_Frame :: struct {
	vp:     Rect, // the sheet: a tile at zoom 1
	area:   Rect, // where the plane shows (the window beside the sidebar)
	hdr_h:  f32,
	hdr_cy: f32, // relative to vp.y
	bc_x:   f32, // relative to vp.x: where the header's title starts
}

Canvas_State :: struct {
	open:       bool,
	cam:        Canvas_Cam,
	// camera flight
	anim:       bool,
	anim_from:  Canvas_Cam,
	anim_to:    Canvas_Cam,
	anim_t:     f32,
	land:       i32, // agent the flight lands in (-1: none)
	// who's who
	origin_id:  [64]u8,
	origin_len: int,
	sel_id:     [64]u8,
	sel_len:    int,
	seen_id:    [64]u8, // active session last seen: another one chosen elsewhere is flown to
	seen_len:   int,
	// pointer
	gesture:    bool,
	press:      bool,
	panning:    bool,
	press_x:    f32,
	press_y:    f32,
	last_x:     f32,
	last_y:     f32,
	press_tile: i32,
	// remembered overview, in tile units (layout.json)
	saved:      Canvas_Cam,
	has_saved:  bool,
	// layout (world units: one tile = one sheet)
	tiles:      [MAX_AGENTS]Canvas_Tile,
	n:          int,
	blocks:     [MAX_GROUPS + 1]Canvas_Block,
	nb:         int,
	bounds:     Rect,
	tw, th:     f32,
	layout_fp:  u64,
	fr:         Canvas_Frame,
	// miniatures
	minis:      [dynamic]Canvas_Mini,
	mini_quads: int,
	frame_no:   u64,
	scratch:    []Quad,
	// bench counters
	stat_built:  int,
	stat_reused: int,
}

g_canvas: Canvas_State

// Set while a miniature draws a terminal: its grid keeps the size the program knows.
g_term_draw_keep_size: bool

// ── Pure math (canvas_tests.odin) ────────────────────────────────────────────

canvas_level :: proc(z: f32) -> Canvas_Level {
	if z >= 1.0 - 1e-4 do return .Live
	if z >= CANVAS_Z_CARD do return .Mini
	return .Card
}

// How much of the miniature shows (the card is the rest): 0 below the band, 1 above.
canvas_mini_alpha :: proc(z: f32) -> f32 {
	lo := CANVAS_Z_CARD - CANVAS_Z_BAND * 0.5
	t := clamp((z - lo) / CANVAS_Z_BAND, 0, 1)
	return t * t * (3 - 2 * t)
}

canvas_text_legible :: proc(z, pt: f32) -> bool {
	return z * pt >= CANVAS_GLYPH_PT
}

canvas_w2s :: proc(c: Canvas_Cam, vp: Rect, wx, wy: f32) -> (sx, sy: f32) {
	return vp.x + (wx - c.x) * c.z, vp.y + (wy - c.y) * c.z
}

canvas_s2w :: proc(c: Canvas_Cam, vp: Rect, sx, sy: f32) -> (wx, wy: f32) {
	return c.x + (sx - vp.x) / c.z, c.y + (sy - vp.y) / c.z
}

canvas_rect_w2s :: proc(c: Canvas_Cam, vp: Rect, r: Rect) -> Rect {
	x, y := canvas_w2s(c, vp, r.x, r.y)
	return Rect{x, y, r.w * c.z, r.h * c.z}
}

// Zoom by `factor` keeping the world point under (sx, sy) where it is.
canvas_zoom_about :: proc(c: Canvas_Cam, vp: Rect, sx, sy, factor, zmin, zmax: f32) -> Canvas_Cam {
	wx, wy := canvas_s2w(c, vp, sx, sy)
	z := clamp(c.z * factor, zmin, zmax)
	return Canvas_Cam{wx - (sx - vp.x) / z, wy - (sy - vp.y) / z, z}
}

// The camera that shows world point (wx, wy) at the viewport's centre.
canvas_cam_centered :: proc(wx, wy, z: f32, vp: Rect) -> Canvas_Cam {
	return Canvas_Cam{wx - vp.w * 0.5 / z, wy - vp.h * 0.5 / z, z}
}

// The camera where `tile` fills the viewport: the session itself.
canvas_cam_on_tile :: proc(tile, vp: Rect) -> Canvas_Cam {
	z := min(vp.w / max(tile.w, 1), vp.h / max(tile.h, 1))
	return canvas_cam_centered(tile.x + tile.w * 0.5, tile.y + tile.h * 0.5, z, vp)
}

canvas_cam_fit :: proc(b, vp: Rect, margin, zmax: f32) -> Canvas_Cam {
	z := min((vp.w - margin * 2) / max(b.w, 1), (vp.h - margin * 2) / max(b.h, 1))
	z = clamp(z, CANVAS_Z_MIN_ABS, zmax)
	return canvas_cam_centered(b.x + b.w * 0.5, b.y + b.h * 0.5, z, vp)
}

// Between two cameras: zoom in log space about the one point both put at the same place on the
// screen, so a flight into a tile is a single zoom, never a slide plus a zoom.
canvas_cam_lerp :: proc(a, b: Canvas_Cam, t: f32) -> Canvas_Cam {
	if t <= 0 do return a
	if t >= 1 do return b
	la, lb := math.ln(a.z), math.ln(b.z)
	if abs(lb - la) < 0.01 {
		return Canvas_Cam{a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t}
	}
	z := math.exp(la + (lb - la) * t)
	px := (b.z * b.x - a.z * a.x) / (b.z - a.z)
	py := (b.z * b.y - a.z * a.y) / (b.z - a.z)
	return Canvas_Cam{px - (px - a.x) * a.z / z, py - (py - a.y) * a.z / z, z}
}

canvas_ease :: proc(t: f32) -> f32 {
	u := 1 - clamp(t, 0, 1)
	return 1 - u * u * u * u
}

canvas_block_cols :: proc(n: int) -> int {
	return max(1, int(math.ceil(math.sqrt(f32(n)))))
}

// Projects as blocks of tiles (a near-square grid each), packed left to right in shelves. The shelf
// width is the one that lets the whole plane fit the window largest. `tiles` gets one rect per
// session, in `counts` order.
canvas_pack :: proc(counts: []int, tw, th: f32, blocks: []Rect, tiles: []Rect) -> (bounds: Rect) {
	gx := tw * CANVAS_GAP_X
	ggx := tw * CANVAS_GROUP_GAP_X
	widest, row_w: f32 = 0, 0
	for n in counts {
		if n <= 0 do continue
		cols := canvas_block_cols(n)
		bw := f32(cols) * tw + f32(cols - 1) * gx
		widest = max(widest, bw)
		row_w += bw + ggx
	}
	best_w, best_z := row_w, f32(-1)
	for k in 0 ..< 24 { // shelf widths from the widest block to one long row
		target := widest + (row_w - widest) * f32(k) / 23
		b := pack_pass(counts, tw, th, target, nil, nil)
		z := min(tw / max(b.w, 1), th / max(b.h, 1))
		if z > best_z + 1e-6 do best_w, best_z = target, z
	}
	return pack_pass(counts, tw, th, best_w, blocks, tiles)
}

@(private = "file")
pack_pass :: proc(counts: []int, tw, th, target_w: f32, blocks: []Rect, tiles: []Rect) -> Rect {
	gx, gy := tw * CANVAS_GAP_X, th * CANVAS_GAP_Y
	ggx, ggy := tw * CANVAS_GROUP_GAP_X, th * CANVAS_GROUP_GAP_Y
	x, y, shelf_h: f32 = 0, 0, 0
	ti := 0
	max_x: f32 = 0
	for n, bi in counts {
		if n <= 0 {
			if bi < len(blocks) do blocks[bi] = {}
			continue
		}
		cols := canvas_block_cols(n)
		rows := (n + cols - 1) / cols
		bw := f32(cols) * tw + f32(cols - 1) * gx
		bh := f32(rows) * th + f32(rows - 1) * gy
		if x > 0 && x + bw > target_w + 0.5 {
			x = 0
			y += shelf_h + ggy
			shelf_h = 0
		}
		if bi < len(blocks) do blocks[bi] = Rect{x, y, bw, bh}
		for k in 0 ..< n {
			if ti >= len(tiles) do break
			c, r := k % cols, k / cols
			tiles[ti] = Rect{x + f32(c) * (tw + gx), y + f32(r) * (th + gy), tw, th}
			ti += 1
		}
		max_x = max(max_x, x + bw)
		x += bw + ggx
		shelf_h = max(shelf_h, bh)
	}
	return Rect{0, 0, max_x, y + shelf_h}
}

// The tile an arrow key moves to: the nearest one whose centre lies that way, with sideways
// distance counting double so a row or column is followed before a diagonal.
canvas_neighbor :: proc(tiles: []Rect, from: int, dx, dy: f32) -> int {
	if from < 0 || from >= len(tiles) do return len(tiles) > 0 ? 0 : -1
	fx := tiles[from].x + tiles[from].w * 0.5
	fy := tiles[from].y + tiles[from].h * 0.5
	best, best_d := -1, f32(math.F32_MAX)
	for r, i in tiles {
		if i == from do continue
		cx, cy := r.x + r.w * 0.5 - fx, r.y + r.h * 0.5 - fy
		along := cx * dx + cy * dy
		if along <= 1 do continue
		side := abs(cx * dy - cy * dx)
		d := along + side * 2
		if d < best_d {
			best, best_d = i, d
		}
	}
	return best
}

// Zoom range for a plane: out to a bit past everything at once, in to the session itself.
canvas_zoom_min :: proc(bounds, vp: Rect) -> f32 {
	fit := min(vp.w / max(bounds.w, 1), vp.h / max(bounds.h, 1))
	return clamp(fit * 0.6, CANVAS_Z_MIN_ABS, 0.5)
}

// ── Layout ───────────────────────────────────────────────────────────────────

canvas_is_open :: proc() -> bool {return g_canvas.open}

@(private = "file")
fnv1 :: #force_inline proc(h: u64, v: u64) -> u64 {return (h ~ v) * 0x100000001b3}

@(private = "file")
id_hash :: proc(s: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	for c in transmute([]u8)s do h = fnv1(h, u64(c))
	return h
}

@(private = "file")
set_id :: proc(buf: ^[64]u8, n: ^int, s: string) {
	n^ = copy(buf[:], s)
}

// The sessions the sidebar lists (not snoozed, settled or hidden), by project in the sidebar's order.
canvas_layout_ensure :: proc(app: ^App_State, vp: Rect) {
	c := &g_canvas
	sb := &app.sbg
	if !sb.valid do sbg_ensure(app, {})
	fp := u64(0xcbf29ce484222325)
	fp = fnv1(fp, u64(sb.rebuilds))
	fp = fnv1(fp, u64(sb.count) << 32 | u64(app.agent_count))
	fp = fnv1(fp, u64(app.group_count))
	fp = fnv1(fp, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	if fp == c.layout_fp && c.tw > 0 do return
	c.layout_fp = fp

	// Bucket by project: no project first (as in the sidebar), then projects in order.
	order: [MAX_AGENTS]i32
	grp_of: [MAX_AGENTS]i32
	n := 0
	cur_group: i32 = -1
	for k in 0 ..< sb.count {
		it := sb.items[k]
		idx := int(it.idx)
		if idx < 0 || idx >= app.agent_count do continue
		if it.depth == 0 {
			cur_group = i32(app.agents[idx].group)
			if cur_group < 0 || int(cur_group) >= app.group_count do cur_group = -1
		}
		#partial switch it.section {
		case .Ungrouped, .Pinned, .Active:
		case:
			continue
		}
		order[n] = i32(idx)
		grp_of[n] = cur_group
		n += 1
	}
	counts: [MAX_GROUPS + 1]int
	for i in 0 ..< n do counts[grp_of[i] + 1] += 1
	start: [MAX_GROUPS + 1]int
	acc := 0
	for g in 0 ..< MAX_GROUPS + 1 {
		start[g] = acc
		acc += counts[g]
	}
	fill := start
	sorted: [MAX_AGENTS]i32
	for i in 0 ..< n {
		b := grp_of[i] + 1
		sorted[fill[b]] = order[i]
		fill[b] += 1
	}

	c.tw, c.th = max(vp.w, 100), max(vp.h, 100)
	block_r: [MAX_GROUPS + 1]Rect
	tile_r: [MAX_AGENTS]Rect
	c.bounds = canvas_pack(counts[:], c.tw, c.th, block_r[:], tile_r[:n])
	c.nb = 0
	for g in 0 ..< MAX_GROUPS + 1 {
		if counts[g] == 0 do continue
		c.blocks[c.nb] = Canvas_Block{group = i32(g - 1), r = block_r[g]}
		c.nb += 1
	}
	c.n = n
	ti := 0
	for g in 0 ..< MAX_GROUPS + 1 {
		for k in 0 ..< counts[g] {
			c.tiles[ti] = Canvas_Tile{agent = sorted[start[g] + k], group = i32(g - 1), r = tile_r[ti]}
			ti += 1
		}
	}
}

canvas_tile_of :: proc(agent: int) -> int {
	c := &g_canvas
	for i in 0 ..< c.n do if int(c.tiles[i].agent) == agent do return i
	return -1
}

@(private = "file")
tile_at :: proc(sx, sy: f32) -> int {
	c := &g_canvas
	wx, wy := canvas_s2w(c.cam, c.fr.vp, sx, sy)
	for i in 0 ..< c.n {
		if rect_contains(c.tiles[i].r, wx, wy) do return i
	}
	return -1
}

@(private = "file")
tile_nearest_center :: proc() -> int {
	c := &g_canvas
	wx, wy := canvas_s2w(c.cam, c.fr.vp, c.fr.vp.x + c.fr.vp.w * 0.5, c.fr.vp.y + c.fr.vp.h * 0.5)
	best, best_d := -1, f32(math.F32_MAX)
	for i in 0 ..< c.n {
		r := c.tiles[i].r
		dx := max(r.x - wx, 0, wx - (r.x + r.w))
		dy := max(r.y - wy, 0, wy - (r.y + r.h))
		d := dx * dx + dy * dy
		if d < best_d do best, best_d = i, d
	}
	return best
}

@(private = "file")
sel_tile :: proc(app: ^App_State) -> int {
	c := &g_canvas
	if ai := find_agent_idx_by_id(app, string(c.sel_id[:c.sel_len])); ai >= 0 {
		if t := canvas_tile_of(ai); t >= 0 do return t
	}
	return c.n > 0 ? 0 : -1
}

@(private = "file")
select_tile :: proc(app: ^App_State, t: int) {
	c := &g_canvas
	if t < 0 || t >= c.n do return
	set_id(&c.sel_id, &c.sel_len, agent_id(&app.agents[c.tiles[t].agent]))
}

@(private = "file")
zmin :: proc() -> f32 {return canvas_zoom_min(g_canvas.bounds, g_canvas.fr.vp)}

// ── Opening, flying, landing ─────────────────────────────────────────────────

canvas_can_open :: proc(app: ^App_State) -> bool {
	return !app.onboarding.active && app.beh.overlay_count == 0 && !history_is_open() && app.agent_count > 0
}

// Opens on the session in front of you: its tile exactly covers the sheet.
canvas_open_here :: proc(app: ^App_State, fr: Canvas_Frame) -> bool {
	c := &g_canvas
	c.fr = fr
	canvas_layout_ensure(app, fr.vp)
	if c.n == 0 do return false
	c.open = true
	c.anim = false
	c.land = -1
	c.gesture, c.press, c.panning = false, false, false
	active := app.active_agent
	id := active >= 0 && active < app.agent_count ? agent_id(&app.agents[active]) : ""
	set_id(&c.origin_id, &c.origin_len, id)
	set_id(&c.seen_id, &c.seen_len, id)
	if t := canvas_tile_of(active); t >= 0 {
		c.cam = canvas_cam_on_tile(c.tiles[t].r, fr.vp)
		select_tile(app, t)
	} else {
		c.cam = canvas_cam_fit(c.bounds, fr.vp, 48, 1)
		c.cam.z = min(c.cam.z, CANVAS_Z_LAND - 0.05)
		select_tile(app, 0)
	}
	return true
}

canvas_close :: proc() {
	c := &g_canvas
	c.open = false
	c.anim = false
	c.land = -1
	c.press, c.panning, c.gesture = false, false, false
	for &m in c.minis do delete(m.quads)
	delete(c.minis)
	c.minis = nil
	c.mini_quads = 0
	if c.scratch != nil {
		delete(c.scratch)
		c.scratch = nil
	}
	c.layout_fp = 0
}

@(private = "file")
fly :: proc(to: Canvas_Cam, land: i32 = -1) {
	c := &g_canvas
	c.anim_from = c.cam
	c.anim_to = to
	c.anim_t = 0
	c.anim = true
	c.land = land
}

@(private = "file")
remember :: proc() {
	c := &g_canvas
	if c.cam.z >= CANVAS_Z_LAND || c.tw <= 0 do return
	c.saved = Canvas_Cam{c.cam.x / c.tw, c.cam.y / c.th, c.cam.z}
	c.has_saved = true
}

// Flies into tile `t` and makes its session the one shown.
canvas_land_on :: proc(app: ^App_State, t: int) {
	c := &g_canvas
	if t < 0 || t >= c.n do return
	remember()
	ai := int(c.tiles[t].agent)
	select_tile(app, t)
	if ai != app.active_agent && ai >= 0 && ai < app.agent_count {
		select_agent(app, ai)
	}
	set_id(&c.seen_id, &c.seen_len, agent_id(&app.agents[ai]))
	fly(canvas_cam_on_tile(c.tiles[t].r, c.fr.vp), i32(ai))
}

// Esc: back into the session you came from.
canvas_back :: proc(app: ^App_State) {
	c := &g_canvas
	if ai := find_agent_idx_by_id(app, string(c.origin_id[:c.origin_len])); ai >= 0 {
		if t := canvas_tile_of(ai); t >= 0 {
			canvas_land_on(app, t)
			return
		}
	}
	remember()
	canvas_close()
}

// After a pinch lets go: close enough to a tile lands in it.
@(private = "file")
settle :: proc(app: ^App_State, sx, sy: f32) {
	c := &g_canvas
	if c.cam.z < CANVAS_Z_LAND do return
	t := tile_at(sx, sy)
	if t < 0 do t = tile_nearest_center()
	canvas_land_on(app, t)
}

@(private = "file")
zoom_to :: proc(app: ^App_State, z: f32) {
	c := &g_canvas
	t := sel_tile(app)
	z := clamp(z, zmin(), 1)
	if t >= 0 {
		r := c.tiles[t].r
		fly(canvas_cam_centered(r.x + r.w * 0.5, r.y + r.h * 0.5, z, c.fr.vp))
	} else {
		vp := c.fr.vp
		wx, wy := canvas_s2w(c.cam, vp, vp.x + vp.w * 0.5, vp.y + vp.h * 0.5)
		fly(canvas_cam_centered(wx, wy, z, vp))
	}
}

@(private = "file")
show_all :: proc() {
	c := &g_canvas
	fly(canvas_cam_fit(c.bounds, c.fr.vp, 48, CANVAS_Z_LAND - 0.05))
}

Canvas_Key :: enum u8 {
	Out,
	In,
	All,
	Remembered, // the palette: where you last left the canvas
}

canvas_key :: proc(app: ^App_State, k: Canvas_Key, fr: Canvas_Frame) {
	c := &g_canvas
	if !c.open {
		if k == .In || !canvas_can_open(app) do return
		if !canvas_open_here(app, fr) do return
		switch k {
		case .Out:
			zoom_to(app, c.has_saved ? min(c.saved.z, CANVAS_Z_FIRST) : CANVAS_Z_FIRST)
		case .All:
			show_all()
		case .Remembered:
			if c.has_saved {
				fly(Canvas_Cam{c.saved.x * c.tw, c.saved.y * c.th, clamp(c.saved.z, zmin(), CANVAS_Z_LAND - 0.05)})
			} else {
				show_all()
			}
		case .In:
		}
		return
	}
	cur := c.anim ? c.anim_to.z : c.cam.z
	switch k {
	case .Out:
		zoom_to(app, cur * 0.5)
	case .In:
		if cur * 2 >= CANVAS_Z_LAND {
			canvas_land_on(app, sel_tile(app))
		} else {
			zoom_to(app, cur * 2)
		}
	case .All, .Remembered:
		show_all()
	}
}

// Once per frame while open: the flight, and a session chosen elsewhere (sidebar, ⌘1…9, palette).
canvas_tick :: proc(app: ^App_State, dt: f32) -> (anim: bool) {
	c := &g_canvas
	if !c.open do return false
	c.frame_no += 1
	active := app.active_agent
	aid := active >= 0 && active < app.agent_count ? agent_id(&app.agents[active]) : ""
	if aid != string(c.seen_id[:c.seen_len]) {
		set_id(&c.seen_id, &c.seen_len, aid)
		t := canvas_tile_of(active)
		if t < 0 {
			canvas_close()
			return true
		}
		canvas_land_on(app, t)
	}
	if !c.anim do return false
	c.anim_t = min(1, c.anim_t + dt / CANVAS_ANIM_S)
	c.cam = canvas_cam_lerp(c.anim_from, c.anim_to, canvas_ease(c.anim_t))
	if c.anim_t >= 1 {
		c.cam = c.anim_to
		c.anim = false
		if c.land >= 0 do canvas_close()
	}
	return true
}

// ── Input ────────────────────────────────────────────────────────────────────

// Takes the events the canvas owns. Returns true when `ev` is used up.
canvas_event :: proc(app: ^App_State, ev: Event, fr: Canvas_Frame) -> bool {
	c := &g_canvas
	busy := app.beh.overlay_count > 0 || history_is_open()
	if ev.kind == .Magnify {
		phase := i32(ev.key)
		if busy || app.onboarding.active do return true
		if !c.open {
			if !rect_contains(fr.vp, ev.x, ev.y) do return false
			smart := phase & CANVAS_MAG_SMART != 0
			if !smart && ev.dx >= 0 do return true // pinching in on a session: nothing further in
			if !canvas_can_open(app) || !canvas_open_here(app, fr) do return true
			if smart {
				zoom_to(app, c.has_saved ? min(c.saved.z, CANVAS_Z_FIRST) : CANVAS_Z_FIRST)
				return true
			}
		}
		c.fr = fr
		if phase & CANVAS_MAG_SMART != 0 {
			t := tile_at(ev.x, ev.y)
			if t < 0 do t = tile_nearest_center()
			canvas_land_on(app, t)
			return true
		}
		if phase & CANVAS_MAG_BEGAN != 0 || !c.gesture {
			c.gesture = true
			c.anim = false
			c.land = -1
		}
		if ev.dx != 0 {
			f := clamp(1 + ev.dx, 0.5, 2)
			c.cam = canvas_zoom_about(c.cam, fr.vp, ev.x, ev.y, f, zmin(), 1)
		}
		if phase & CANVAS_MAG_ENDED != 0 {
			c.gesture = false
			settle(app, ev.x, ev.y)
		}
		return true
	}
	if !c.open || busy do return false
	c.fr = fr
	in_area := rect_contains(fr.area, ev.x, ev.y)
	#partial switch ev.kind {
	case .Mouse_Move:
		if !in_area && !c.press do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if c.press {
			if !c.panning && (abs(ev.x - c.press_x) > 4 || abs(ev.y - c.press_y) > 4) do c.panning = true
			if c.panning {
				c.anim = false
				c.cam.x -= (ev.x - c.last_x) / c.cam.z
				c.cam.y -= (ev.y - c.last_y) / c.cam.z
			}
			c.last_x, c.last_y = ev.x, ev.y
		}
		return true
	case .Mouse_Down:
		if !in_area do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		c.press, c.panning = true, false
		c.press_x, c.press_y, c.last_x, c.last_y = ev.x, ev.y, ev.x, ev.y
		c.press_tile = i32(tile_at(ev.x, ev.y))
		return true
	case .Mouse_Up:
		if !c.press do return false
		was_pan := c.panning
		c.press, c.panning = false, false
		if !was_pan && c.press_tile >= 0 && i32(tile_at(ev.x, ev.y)) == c.press_tile {
			canvas_land_on(app, int(c.press_tile))
		}
		return true
	case .Right_Mouse_Down, .Middle_Click:
		return in_area
	case .Scroll:
		if !in_area do return false
		c.anim = false
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 {
			c.cam = canvas_zoom_about(c.cam, fr.vp, ev.x, ev.y, math.exp(-ev.dy * 0.004), zmin(), 1)
		} else {
			c.cam.x -= ev.dx / c.cam.z
			c.cam.y -= ev.dy / c.cam.z
		}
		return true
	case .Text, .IME_Marked:
		return true
	case .Key_Down:
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 {
			#partial switch keys_resolve(&g_keys, ev, keys_app_ctx(app)) {
			case .Zoom_Out, .Canvas_Out:
				canvas_key(app, .Out, fr)
				return true
			case .Zoom_In, .Canvas_In:
				canvas_key(app, .In, fr)
				return true
			case .Zoom_Reset, .Canvas_All:
				canvas_key(app, .All, fr)
				return true
			}
			return false // ⌘K, ⌘N, ⌘1…9 and the rest work as everywhere
		}
		#partial switch ev.key {
		case .Escape:
			canvas_back(app)
		case .Enter:
			canvas_land_on(app, sel_tile(app))
		case .Left, .Right, .Up, .Down:
			from := sel_tile(app)
			rects: [MAX_AGENTS]Rect
			for i in 0 ..< c.n do rects[i] = c.tiles[i].r
			dx, dy: f32
			#partial switch ev.key {
			case .Left:  dx = -1
			case .Right: dx = 1
			case .Up:    dy = -1
			case .Down:  dy = 1
			}
			if to := canvas_neighbor(rects[:c.n], from, dx, dy); to >= 0 {
				select_tile(app, to)
				reveal(to)
			}
		}
		return true
	}
	return false
}

// Pans just enough to bring tile `t` into view.
@(private = "file")
reveal :: proc(t: int) {
	c := &g_canvas
	vp := c.fr.vp
	sr := canvas_rect_w2s(c.cam, vp, c.tiles[t].r)
	pad: f32 = 40
	dx, dy: f32
	if sr.x < vp.x + pad do dx = sr.x - (vp.x + pad)
	if sr.x + sr.w > vp.x + vp.w - pad do dx = (sr.x + sr.w) - (vp.x + vp.w - pad)
	if sr.y < vp.y + pad do dy = sr.y - (vp.y + pad)
	if sr.y + sr.h > vp.y + vp.h - pad do dy = (sr.y + sr.h) - (vp.y + vp.h - pad)
	if dx == 0 && dy == 0 do return
	cam := c.cam
	cam.x += dx / cam.z
	cam.y += dy / cam.z
	fly(cam)
}

canvas_cursor :: proc(mx, my: f32) -> (Cursor_Kind, bool) {
	c := &g_canvas
	if !c.open || !rect_contains(c.fr.area, mx, my) do return .Arrow, false
	if c.panning do return .Arrow, true
	return tile_at(mx, my) >= 0 ? .Pointer : .Arrow, true
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
rect_isect :: proc(a, b: Rect) -> Rect {
	x0, y0 := max(a.x, b.x), max(a.y, b.y)
	x1, y1 := min(a.x + a.w, b.x + b.w), min(a.y + a.h, b.y + b.h)
	return Rect{x0, y0, x1 - x0, y1 - y0}
}

@(private = "file")
with_alpha :: proc(c: Color, a: f32) -> Color {return Color{c[0], c[1], c[2], c[3] * a}}

@(private = "file")
is_waiting :: proc(s: Thread_Status) -> bool {
	return s == .Pending_Approval || s == .Awaiting_Input || s == .Plan_Ready
}

// A session's icon where its status has nothing to say: the agent's logo, or what kind it is.
@(private = "file")
draw_kind_icon :: proc(dl: ^Draw_List, app: ^App_State, ai: int, cx, cy: f32, th: ^Theme, color: Color) {
	a := &app.agents[ai]
	switch a.kind {
	case .Chat:
		lid := i32(app.sbg.logo[ai])
		if lid < 0 do lid = 0
		draw_agent_logo(dl, lid, cx, cy, 12.0, agent_logo_tint(lid, th))
	case .Terminal:
		if lid := tui_agent_logo_id(a.term_agent); lid >= 0 {
			draw_agent_logo(dl, lid, cx, cy, 12.0, agent_logo_tint(lid, th))
		} else {
			draw_terminal_icon(dl, cx, cy, color, 12.5)
		}
	case .Note:
		draw_notes_icon(dl, cx, cy, color, 12.5)
	case .Browser:
		draw_browser_agent_icon(dl, app, a, cx, cy, color, 12.5)
	case .Diff:
		draw_ui_icon(dl, .Git_Branch_02, cx, cy, 12.5, color)
	}
}

@(private = "file")
draw_status_or_kind :: proc(dl: ^Draw_List, app: ^App_State, ai: int, st: Thread_Status, cx, cy: f32, th: ^Theme, color: Color) {
	if st == .Idle {
		draw_kind_icon(dl, app, ai, cx, cy, th, color)
	} else {
		_ = draw_status_indicator(dl, st, cx, cy, th, app.elapsed_sec)
	}
}

canvas_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, fr: Canvas_Frame, blocked: bool) {
	c := &g_canvas
	c.fr = fr
	canvas_layout_ensure(app, fr.vp)
	vp := fr.vp
	old := clip_push(dl, fr.area)
	defer dl.clip = old

	z := c.cam.z
	ma := canvas_mini_alpha(z)
	// Landing: the canvas's own marks (waiting edge, selection ring, names) fade out on the way
	// into the session, so the last frame of the flight is the session as it then draws.
	keep := 1 - clamp((z - CANVAS_Z_LAND) / (1 - CANVAS_Z_LAND), 0, 1)
	mx, my := app.mouse_x, app.mouse_y
	hov := -1
	if !blocked && !c.panning && rect_contains(fr.area, mx, my) do hov = tile_at(mx, my)
	sel := sel_tile(app)
	sm := size_metrics(app.size_tier)

	// Project names, above their blocks; in miniature view the session names sit between them.
	for bi in 0 ..< c.nb {
		b := &c.blocks[bi]
		sr := canvas_rect_w2s(c.cam, vp, b.r)
		lift := 26 + 22 * ma
		lr := Rect{sr.x, sr.y - lift, max(sr.w, 160), 20}
		if lr.x > fr.area.x + fr.area.w || lr.x + lr.w < fr.area.x || lr.y > fr.area.y + fr.area.h || lr.y + lr.h < fr.area.y do continue
		name := b.group >= 0 ? group_label(&app.groups[b.group], app.locale) : tr(app.locale, .No_Project)
		draw_text_ellipsized(dl, name, lr.x, lr, lr.w, 13.0, th.text_secondary, .Medium)
	}

	for i in 0 ..< c.n {
		t := &c.tiles[i]
		ai := int(t.agent)
		if ai < 0 || ai >= app.agent_count do continue
		sr := canvas_rect_w2s(c.cam, vp, t.r)
		cap_room: f32 = ma > 0 ? 24 : 0
		if sr.x > fr.area.x + fr.area.w || sr.x + sr.w < fr.area.x || sr.y > fr.area.y + fr.area.h || sr.y + sr.h + 8 < fr.area.y - cap_room do continue
		a := &app.agents[ai]
		st := resolve_agent_status(a)
		waiting := is_waiting(st)
		radius := max(14.0 * z, 4.0)

		fill := surface_color(th, 1)
		border := i == hov ? th.border_strong : th.border
		bw: f32 = 1
		if waiting {
			fill = mix_rgb(fill, th.status_waiting, (1 - ma) * 0.16, fill[3])
			border = mix_rgb(border, th.status_waiting, keep, border[3] + (th.status_waiting[3] - border[3]) * keep)
			bw = 1 + keep
		}
		draw_rect(dl, sr, fill, radius, border, bw)

		mini_drawn := false
		if ma > 0.001 do mini_drawn = canvas_draw_mini(dl, app, th, sm, ai, sr, ma, fr)

		card_a := mini_drawn ? 1 - ma : f32(1)
		if card_a > 0.001 && sr.h >= 24 && sr.w >= 48 {
			// Card: status and name, a readable size whatever the zoom.
			old_c := clip_push(dl, sr)
			cy := sr.y + min(18, sr.h * 0.5)
			draw_status_or_kind(dl, app, ai, st, sr.x + 15, cy, th, with_alpha(th.text_muted, card_a))
			canvas_card_name(dl, agent_title(a, app.locale), sr.x + 28, cy - 8, sr.w - 36, sr.y + sr.h - 6, with_alpha(th.text, card_a))
			dl.clip = old_c
		} else if card_a > 0.001 && st != .Idle && sr.w >= 10 {
			_ = draw_status_indicator(dl, st, sr.x + sr.w * 0.5, sr.y + sr.h * 0.5, th, app.elapsed_sec, false, clamp(sr.h / 18, 0.5, 1))
		}

		if ma > 0.001 && sr.w >= 90 {
			// Miniature: the name above the tile, as a frame's name sits above it in a design tool.
			cy := sr.y - 12
			draw_status_or_kind(dl, app, ai, st, sr.x + 6, cy, th, with_alpha(th.text_muted, ma * keep))
			name := agent_title(a, app.locale)
			draw_text_ellipsized(dl, name, sr.x + 19, Rect{sr.x + 19, cy - 10, sr.w - 19, 20}, sr.w - 19, 12.0, with_alpha(i == sel ? th.text : th.text_secondary, ma * keep), .Regular)
		}

		if i == sel && keep > 0.001 {
			o: f32 = 4
			draw_rect(dl, Rect{sr.x - o, sr.y - o, sr.w + o * 2, sr.h + o * 2}, {}, radius + o, with_alpha(th.focus_ring, keep), 2)
		}
	}
}

// A card's name: as many whole lines as the card holds, the last one cut with an ellipsis.
@(private = "file")
canvas_card_name :: proc(dl: ^Draw_List, name: string, x, y, w, bottom: f32, color: Color) {
	PT :: 12.5
	LH :: 16.0
	if w < 12 do return
	room := max(1, int((bottom - y) / LH))
	buf: [8]Wrapped_Line
	n := wrap_text_lines(name, w, PT, .Regular, buf[:])
	if n <= 0 do return
	// A word too long for the card is cut with an ellipsis, not split across lines.
	for i in 0 ..< min(n, room) - 1 {
		e := buf[i].end
		if e > 0 && e < len(name) && name[e] != ' ' && name[e - 1] != ' ' && name[e - 1] != '-' {
			room = i + 1
			break
		}
	}
	for i in 0 ..< min(n, room) {
		ln := buf[i]
		ly := y + f32(i) * LH
		if i == room - 1 && n > room {
			draw_text_ellipsized(dl, name[ln.start:], x, Rect{x, ly - 2, w, 20}, w, PT, color, .Regular)
		} else {
			draw_text(dl, name[ln.start:ln.end], x, ly + LH * 0.5 + PT * 0.35, PT, color, .Regular)
		}
	}
}

// ── Miniatures ───────────────────────────────────────────────────────────────

@(private = "file")
theme_fp :: proc(th: ^Theme) -> u64 {
	h := u64(th.dark ? 1 : 2)
	for k in 0 ..< 4 {
		h = fnv1(h, u64(transmute(u32)th.surfaces[1][k]))
		h = fnv1(h, u64(transmute(u32)th.text[k]))
	}
	return h
}

// What a miniature shows, as a number: when it changes, the miniature is drawn again.
@(private = "file")
mini_key :: proc(app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, vp: Rect, legible: bool) -> u64 {
	a := &app.agents[ai]
	h := theme_fp(th)
	h = fnv1(h, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	h = fnv1(h, u64(transmute(u32)sm.body_pt) << 32 | u64(transmute(u32)g_term_font_pt))
	h = fnv1(h, u64(legible) | u64(a.kind) << 8 | u64(i64(a.group) + 1) << 16)
	h = fnv1(h, id_hash(agent_title(a, app.locale)))
	switch a.kind {
	case .Chat:
		if live := app_store_thread_for_agent(app, ai); live != nil {
			n := len(live.messages)
			h = fnv1(h, u64(n) | u64(live.running) << 40)
			if n > 0 do h = fnv1(h, u64(len(live.messages[n - 1].text)))
			if n > 1 do h = fnv1(h, u64(len(live.messages[n - 2].text)))
		}
	case .Terminal:
		if ts := app_term_for_agent(app, ai); ts != nil {
			h = fnv1(h, ts.content_seq)
			h = fnv1(h, u64(ts.sb_gen) | u64(ts.scroll_offset) << 32 | u64(ts.use_alt) << 62)
			sc := term_render_screen(ts)
			h = fnv1(h, u64(sc.cols) << 32 | u64(sc.rows))
		}
	case .Note, .Browser, .Diff:
	}
	return h | 1
}

@(private = "file")
mini_find :: proc(id: u64) -> int {
	for &m, i in g_canvas.minis do if m.id == id do return i
	return -1
}

// Drops the least recently shown miniatures until `need` more quads fit.
@(private = "file")
mini_make_room :: proc(need: int) {
	c := &g_canvas
	for c.mini_quads + need > CANVAS_CACHE_QUADS && len(c.minis) > 0 {
		old := 0
		for &m, i in c.minis do if m.used < c.minis[old].used do old = i
		c.mini_quads -= len(c.minis[old].quads)
		delete(c.minis[old].quads)
		unordered_remove(&c.minis, old)
	}
}

// Glyph runs on one line become one rounded bar in their colour: text too small to read keeps its
// shape and colour for a hundredth of the quads.
canvas_lines_from_glyphs :: proc(src: []Quad, dst: ^[dynamic]Quad) {
	open := -1 // index in dst of the bar being extended
	for q in src {
		if q.kind < 0.5 || q.kind > 1.5 {
			append(dst, q)
			open = -1
			continue
		}
		cy := q.y + q.h * 0.5
		if open >= 0 {
			b := &dst[open]
			bcy := b.y + b.h * 0.5
			gap := q.x - (b.x + b.w)
			if abs(cy - bcy) < max(b.h, 2) * 1.4 && gap > -2 && gap < max(b.h * 1.8, 6) && q.r == b.r && q.g == b.g && q.b == b.b && q.clip_y == b.clip_y {
				b.w = max(b.w, q.x + q.w - b.x)
				continue
			}
		}
		h := max(q.h * 0.5, 1.5)
		bar := q
		bar.kind = 0
		bar.y = cy - h * 0.5
		bar.h = h
		bar.a = q.a * 0.55
		bar.corner_radius = h * 0.5
		bar.border_a, bar.border_width = 0, 0
		bar.u0, bar.v0, bar.u1, bar.v1 = 0, 0, 0, 0
		append(dst, bar)
		open = len(dst) - 1
	}
	// A bar must cover its glyph's height in the source rows, not a single glyph's.
	for &b in dst[:] do if b.kind == 0 && b.w < 1 do b.w = 1
}

// Appends the cached quads of a miniature into `dl`, scaled from the sheet to `sr`.
@(private = "file")
mini_emit :: proc(dl: ^Draw_List, quads: []Quad, vp, sr, area: Rect, alpha: f32) {
	s := sr.w / vp.w
	box := rect_isect(sr, area)
	if box.w <= 0 || box.h <= 0 do return
	for q in quads {
		if dl.count >= dl.cap do return
		o := q
		o.x = sr.x + q.x * s
		o.y = sr.y + q.y * s
		o.w = q.w * s
		o.h = q.h * s
		o.corner_radius = q.corner_radius * s
		o.border_width = q.border_width * s
		o.shadow_blur = q.shadow_blur * s
		cl := box
		if q.clip_w > 0 && q.clip_h > 0 {
			cl = rect_isect(Rect{sr.x + q.clip_x * s, sr.y + q.clip_y * s, q.clip_w * s, q.clip_h * s}, box)
			if cl.w <= 0 || cl.h <= 0 do continue
		}
		if o.kind != 2 && (o.x > cl.x + cl.w || o.x + o.w < cl.x || o.y > cl.y + cl.h || o.y + o.h < cl.y) do continue
		o.clip_x, o.clip_y, o.clip_w, o.clip_h = cl.x, cl.y, cl.w, cl.h
		if q.fade_size > 0 {
			o.fade_y0 = sr.y + q.fade_y0 * s
			o.fade_y1 = sr.y + q.fade_y1 * s
			o.fade_size = q.fade_size * s
		}
		o.a *= alpha
		o.border_a *= alpha
		dl.quads[dl.count] = o
		dl.count += 1
	}
}

canvas_draw_mini :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, sr: Rect, alpha: f32, fr: Canvas_Frame) -> bool {
	c := &g_canvas
	vp := fr.vp
	z := sr.w / vp.w
	legible := canvas_text_legible(z, sm.body_pt)
	id := id_hash(agent_id(&app.agents[ai]))
	key := mini_key(app, th, sm, ai, vp, legible)
	mi := mini_find(id)
	if mi < 0 || c.minis[mi].key != key {
		if c.scratch == nil do c.scratch = make([]Quad, CANVAS_SCRATCH)
		sdl := Draw_List{quads = raw_data(c.scratch), cap = i32(len(c.scratch)), clip = vp}
		mini_build(&sdl, app, th, sm, ai, fr)
		src := c.scratch[:sdl.count]
		for &q in src { // sheet-relative
			q.x -= vp.x
			q.y -= vp.y
			if q.clip_w > 0 {
				q.clip_x -= vp.x
				q.clip_y -= vp.y
			}
			if q.fade_size > 0 {
				q.fade_y0 -= vp.y
				q.fade_y1 -= vp.y
			}
		}
		if mi >= 0 {
			c.mini_quads -= len(c.minis[mi].quads)
			delete(c.minis[mi].quads)
			unordered_remove(&c.minis, mi)
		}
		quads := make([dynamic]Quad, 0, legible ? len(src) : len(src) / 4 + 16)
		if legible {
			append(&quads, ..src)
		} else {
			canvas_lines_from_glyphs(src, &quads)
		}
		mini_make_room(len(quads))
		append(&c.minis, Canvas_Mini{key = key, id = id, quads = quads})
		c.mini_quads += len(quads)
		mi = len(c.minis) - 1
		c.stat_built += 1
	} else {
		c.stat_reused += 1
	}
	m := &c.minis[mi]
	m.used = c.frame_no
	if dl.cap - dl.count < i32(len(m.quads)) + CANVAS_FRAME_RESERVE do return false
	mini_emit(dl, m.quads[:], vp, sr, fr.area, alpha)
	return true
}

// Draws session `ai` as it looks in the sheet `fr.vp`, without its controls.
@(private = "file")
mini_build :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, fr: Canvas_Frame) {
	vp := fr.vp
	a := &app.agents[ai]
	hdr_y := vp.y + fr.hdr_cy
	x := vp.x + fr.bc_x
	switch a.kind {
	case .Chat:
		lid := i32(app.sbg.logo[ai])
		if lid < 0 do lid = 0
		draw_agent_logo(dl, lid, x + 7, hdr_y, 12.5, agent_logo_tint(lid, th))
	case .Terminal, .Note, .Browser, .Diff:
		draw_kind_icon(dl, app, ai, x + 7, hdr_y, th, th.text)
	}
	x += 20
	pt := sm.body_pt - 0.5
	if a.group >= 0 && a.group < app.group_count {
		g := group_label(&app.groups[a.group], app.locale)
		w := draw_text_ellipsized(dl, g, x + 8, Rect{x + 8, hdr_y - 14, 192, 28}, 192, pt, th.text_muted, .Regular)
		draw_ui_icon(dl, .Chevron_Right, x + 8 + w + 13, hdr_y, 14, th.text_muted)
		x += w + 34
	}
	title := agent_title(a, app.locale)
	draw_text_ellipsized(dl, title, x + 8, Rect{x + 8, hdr_y - 14, vp.w * 0.6, 28}, vp.x + vp.w - x - 40, pt, th.text, .Regular)
	draw_rect(dl, Rect{vp.x, vp.y + fr.hdr_h, vp.w, 1}, th.border)

	body := Rect{vp.x, vp.y + fr.hdr_h + 1, vp.w, max(0, vp.h - fr.hdr_h - 1)}
	switch a.kind {
	case .Chat:
		mini_chat(dl, app, th, sm, ai, vp, body)
	case .Terminal:
		ts := app_term_for_agent(app, ai)
		if ts == nil do return
		gv := body
		m := term_compute_viewport_metrics(gv)
		sc := term_render_screen(ts)
		if m.cols != sc.cols || m.rows != sc.rows {
			gv.w = f32(sc.cols) * m.cell_w + 28.5
			gv.h = f32(sc.rows) * m.cell_h + 20.5
		}
		old := clip_push(dl, body)
		g_term_draw_keep_size = true
		_ = draw_terminal_pane(dl, ts, gv, false, th, app.elapsed_sec)
		g_term_draw_keep_size = false
		dl.clip = old
	case .Note, .Browser, .Diff:
	}
}

@(private = "file")
mini_msg_h :: proc(m: ^Store_Message, streaming: bool, col_w: f32, sm: Size_Metrics, th: ^Theme) -> f32 {
	if m.from_user {
		max_bw := min(col_w * 0.80, 420.0)
		tw := min(measure_text(m.text, sm.body_pt, .Regular), max(60.0, max_bw - 24.0))
		_, h := measure_text_wrapped(m.text, tw + 1, sm.body_pt, 20.0, .Regular)
		return h + 16 + 14
	}
	h: f32 = 20
	if len(m.text) > 0 && m.text != STEERED_TEXT {
		h += words_layout_or_draw_metal(nil, m.text, streaming, 0, 0, col_w, sm, th, false, "", "", -1, -1, true) + 8
	}
	return h + 6
}

@(private = "file")
mini_chat :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, vp, body: Rect) {
	col_x, col_w, _ := chat_column_rect(vp, false)
	comp_h: f32 = 96
	comp := Rect{col_x, vp.y + vp.h - comp_h - 18, col_w, comp_h}
	draw_surface(dl, comp, 2, 18, th, 0)
	draw_text_ellipsized(dl, tr(app.locale, .Reply_Placeholder), comp.x + 16, Rect{comp.x + 16, comp.y + 12, comp.w - 32, 24}, comp.w - 32, sm.body_pt, th.text_muted, .Regular)

	live := app_store_thread_for_agent(app, ai)
	if live == nil do return
	area := Rect{body.x, body.y, body.w, max(0, comp.y - 12 - body.y)}
	old := clip_push(dl, area)
	defer dl.clip = old
	// From the newest message up, until the view is full: the miniature shows the end of the chat.
	n := len(live.messages)
	from := chat_from(live)
	y := area.y + area.h - 16
	first := n
	for mi := n - 1; mi >= from && y > area.y; mi -= 1 {
		m := &live.messages[mi]
		if !m.from_user && len(m.text) == 0 && !(live.running && mi == n - 1) do continue
		y -= mini_msg_h(m, live.running && mi == n - 1, col_w, sm, th)
		first = mi
	}
	if first == n do return
	cy := y > area.y + 20 ? area.y + 20 : y // a chat shorter than the view starts at the top, as the session draws it
	for mi in first ..< n {
		m := &live.messages[mi]
		streaming := live.running && mi == n - 1
		if !m.from_user && len(m.text) == 0 && !streaming do continue
		if m.from_user {
			max_bw := min(col_w * 0.80, 420.0)
			tw := min(measure_text(m.text, sm.body_pt, .Regular), max(60.0, max_bw - 24.0))
			_, th_h := measure_text_wrapped(m.text, tw + 1, sm.body_pt, 20.0, .Regular)
			bw := min(max_bw, tw + 24.0)
			bh := th_h + 16.0
			br := Rect{col_x + col_w - bw, cy, bw, bh}
			draw_surface(dl, br, 2, USER_BUBBLE_R, th, 0)
			draw_text_wrapped(dl, m.text, br.x + 12, br.y + 8, max(40, br.w - 24), sm.body_pt, 20.0, th.text, .Regular)
			cy += bh + 14
		} else {
			spec := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : live.model_id)
			draw_agent_logo(dl, spec.logo_id, col_x + 7, cy + 8, 12.5, agent_logo_tint(spec.logo_id, th))
			draw_text_ellipsized(dl, spec.label, col_x + 20, Rect{col_x + 20, cy, max(20, col_w - 20), 16}, max(20, col_w - 20), 11.5, th.text_muted, .Regular)
			cy += 20
			if len(m.text) > 0 && m.text != STEERED_TEXT {
				cy += words_layout_or_draw_metal(dl, m.text, streaming, col_x, cy, col_w, sm, th, false, "", "", -1, -1, true) + 8
			}
			cy += 6
		}
	}
}

// ── Remembered view (layout.json) ────────────────────────────────────────────

canvas_saved_sig :: proc() -> u64 {
	c := &g_canvas
	if !c.has_saved do return 0
	return u64(transmute(u32)c.saved.x) ~ u64(transmute(u32)c.saved.y) << 21 ~ u64(transmute(u32)c.saved.z) << 42 | 1
}

canvas_set_saved :: proc(x, y, z: f32) {
	if !(z > 0 && z < 1) || math.is_nan(x) || math.is_nan(y) || math.is_inf(x) || math.is_inf(y) do return
	g_canvas.saved = Canvas_Cam{clamp(x, -1e4, 1e4), clamp(y, -1e4, 1e4), clamp(z, CANVAS_Z_MIN_ABS, CANVAS_Z_LAND)}
	g_canvas.has_saved = true
}


// ── Glue for app_frame ───────────────────────────────────────────────────────

// The sheet, and the window beside the sidebar that the plane fills.
canvas_frame_make :: proc(sheet, sidebar_r: Rect, width, height, hdr_h, hdr_cy, bc_x: f32) -> Canvas_Frame {
	x0, x1 := f32(0), width
	if sidebar_r.w > 1 {
		if sidebar_r.x < sheet.x {
			x0 = sidebar_r.x + sidebar_r.w
		} else {
			x1 = sidebar_r.x
		}
	}
	return Canvas_Frame{vp = sheet, area = Rect{x0, 0, max(0, x1 - x0), height}, hdr_h = hdr_h, hdr_cy = hdr_cy - sheet.y, bc_x = bc_x - sheet.x}
}

@(private = "file")
g_canvas_pending: Maybe(Canvas_Key)

// A key or palette command; applied after the frame's events, when the palette has closed.
canvas_request :: proc(k: Canvas_Key) {g_canvas_pending = k}

canvas_apply_pending :: proc(app: ^App_State, fr: Canvas_Frame) {
	k, ok := g_canvas_pending.?
	if !ok do return
	g_canvas_pending = nil
	canvas_key(app, k, fr)
}
