package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// ── Canvas: every session on one plane you can zoom out of and back into ─────
// Pinch out (or ⌥⌘-) on a session and it shrinks into its tile on a plane of every session the
// sidebar lists, each project an island of tiles. Pinch in on a tile, click it or press Return and
// the camera flies into it until the tile is the session again.
//
// One object at every zoom. A tile is the sheet, in world units: at zoom 1 it is exactly the
// session's window. The session you are in is drawn by the session's own code and only moved and
// scaled, so the first frame of a pinch and the last frame of a landing are the session itself.
// Every other tile is a cached copy of how its session draws, scaled the same way. Nothing on a tile
// is laid out again as you zoom: text too small to read fades into lines in its place, and back.
// Only the names above the tiles keep a readable size on screen, as frame names do in a design tool.
//
// Islands sit where they were put. A tile or an island dragged somewhere stays there (layout.json);
// a new session takes the nearest free place in its project's island and nothing else moves.
//
// Cost: nothing runs while the canvas is closed (one compare per event). While it is open, frames
// come only from input, momentum, a flight, or data that changed a visible tile. Miniatures are
// kept as quads and replayed scaled; tiles outside the window are skipped; all of it is freed on close.

CANVAS_Z_LAND        :: f32(0.72) // a pinch released above this lands in a tile
CANVAS_Z_FIRST       :: f32(0.4)  // where the first zoom-out key goes
CANVAS_Z_MIN_ABS     :: f32(0.02)
CANVAS_TEXT_LO       :: f32(4.2)  // body text this small on screen (pt) is all lines...
CANVAS_TEXT_HI       :: f32(6.6)  // ...and this big, all glyphs; between, the two crossfade
CANVAS_GAP_X         :: f32(0.14) // between tiles of an island, of a tile's width
CANVAS_GAP_Y         :: f32(0.42) // of a tile's height: room for the names above the tiles
CANVAS_SEA           :: f32(1.5)  // open water between islands, in tile heights
CANVAS_LABEL_PT      :: f32(12)
CANVAS_LABEL_ROOM    :: f32(22) // screen points above a tile that its name uses
CANVAS_ISLAND_PT     :: f32(230) // an island's name, in world points; on screen kept between:
CANVAS_ISLAND_PT_MIN :: f32(13)
CANVAS_ISLAND_PT_MAX :: f32(28)
CANVAS_RASTER_PT     :: f32(28) // island names are drawn once at this size and scaled
CANVAS_ANIM_S        :: f32(0.34)
CANVAS_XFADE_S       :: f32(0.2) // a tile that becomes the session crossfades into it
CANVAS_PAN_TAU       :: f32(0.32) // momentum after a drag
CANVAS_ZOOM_TAU      :: f32(0.14) // and after a pinch
CANVAS_BAND          :: f32(0.25) // how far (ln zoom) a pinch can stretch past either end
CANVAS_DOT_MIN       :: f32(40)  // dot field spacing on screen before a coarser level takes over
CANVAS_CACHE_QUADS   :: 60_000   // ~7 MB of kept miniatures at most, freed when the canvas closes
CANVAS_SCRATCH       :: 24_576
CANVAS_FRAME_RESERVE :: i32(2_500) // quads left for what draws over the canvas

// Magnify event phases (Event.key, platform_macos.m magnifyWithEvent:)
CANVAS_MAG_BEGAN :: i32(1)
CANVAS_MAG_ENDED :: i32(4)
CANVAS_MAG_SMART :: i32(8) // two-finger double tap

// World point at the viewport's top-left, and zoom (screen points per world unit).
Canvas_Cam :: struct {
	x, y, z: f32,
}

Canvas_Tile :: struct {
	agent:            i32,
	group:            i32, // -1 = no project
	r:                Rect, // world
	store_thread_idx: i32, // cached index into app.client.state.threads (-1 = unknown, -2 = absent)
	mini_slot:        i32, // cached index into g_canvas.minis (-1 = unknown)
	sr:               Rect, // per-frame screen rect (valid when vis_frame_no == frame_no)
	vis:              bool, // per-frame visibility
	st:               Thread_Status, // per-frame resolved status
	lbl_hash:         u64, // hash of agent_title for cached label quads
	lbl_w:            f32, // max_w when cached
	lbl_full_w:       f32, // full un-ellipsized width (-1 = unknown)
	lbl_off:          i32, // offset into g_canvas.label_quads
	lbl_len:          i32, // -1 = not cached
	lbl_loc:          Locale,
}

Canvas_Island :: struct {
	group:      i32,
	r:          Rect, // world: around its tiles (a collapsed island's too)
	lx, ly:     f32, // world: where its name sits (left of the top row, its top edge)
	count:      i32, // sessions in it
	collapsed:  bool, // only its name shows (canvas_menu.odin)
	name_w:     f32, // cached measure_text(name, CANVAS_RASTER_PT, .Medium)
	name_valid: bool,
	name_loc:   Locale,
	name_hash:  u64,
	name_qoff:  i32, // offset into g_canvas.label_quads
	name_qlen:  i32, // -1 = not cached
}

// A tile whose session just left the canvas (closed, settled, snoozed): it fades where it was.
Canvas_Ghost :: struct {
	id: u64,
	r:  Rect, // world
	t:  f32, // 1 → 0
}

Canvas_Mini :: struct {
	key:        u64,
	id:         u64,
	used:       u64,
	glyphs:     bool, // the text itself is kept (else only its lines)
	waiting:    bool, // drawn while a picture in it was still loading …
	img_gen:    u32, // … when the images stood here (diri_os_image_gen)
	quads:      [dynamic]Quad, // exact painter's order (non-glyphs + glyphs when glyphs==true, else non-glyphs)
	base_quads: [dynamic]Quad, // non-glyphs only when glyphs==true, for O(1) far-zoom skip
	bars:       [dynamic]Quad, // the text as lines
}

// Where a session's tile is, in tile units (one unit = one sheet), so a resized window scales the plane.
Canvas_Spot :: struct {
	id:   [64]u8,
	n:    u8,
	x, y: f32,
}

Canvas_Frame :: struct {
	vp:     Rect, // the sheet: a tile at zoom 1
	area:   Rect, // where the plane shows (the window beside the sidebar)
	hdr_h:  f32,
	hdr_cy: f32, // relative to vp.y
	bc_x:   f32, // relative to vp.x: where the header's title starts
	tog_x:  f32, // relative to vp: the sidebar button's corner
	tog_y:  f32,
}

// Where things were drawn, for tests: a tile's screen rect, its name, its first piece of content.
Canvas_Probe :: struct {
	agent:      i32, // the session watched (-1: none)
	seen:       bool,
	tile:       Rect,
	label_x:    f32,
	label_y:    f32,
	content_x:  f32,
	content_y:  f32,
	has_content: bool,
	has_label:  bool,
}

// What moves the camera, one thing at a time (nil: it holds still). Change it with canvas_set_mode.
Canvas_Camera_Mode :: union {
	Canvas_Flight,
	Canvas_Landed,
	Canvas_Pinch,
	Canvas_Lifted,
	Canvas_Glide,
}

// On its own way to `to`, and into a session when it lands in one.
Canvas_Flight :: struct {
	from, to: Canvas_Cam,
	t:        f32, // 0 → 1
	land:     Maybe(i32), // the agent
}

// The last frame was the session at zoom 1: the next one closes the canvas.
Canvas_Landed :: struct {}

// Two fingers on the trackpad.
Canvas_Pinch :: struct {
	x, y: f32,
	raw:  f32, // ln(zoom) the fingers asked for, before the rubber band
	ln:   f32, // ln(zoom) the fingers moved since the pinch began
	vel:  Pointer_Velocity, // of `ln`
}

// The fingers just left: the next tick decides whether the zoom glides on or settles.
Canvas_Lifted :: struct {
	x, y: f32,
	raw:  f32, // as in Canvas_Pinch
	vz:   f32, // ln(zoom) per second, as they left
}

// Momentum, of a pinch and of a pan thrown while it was still going.
Canvas_Glide :: struct {
	x, y:   f32, // the zoom is about this point
	raw:    f32, // as in Canvas_Pinch
	vz:     f32, // ln(zoom) per second
	vx, vy: f32, // screen points per second
}

// What the pointer is doing on the plane (nil: the button is up).
Canvas_Interaction :: union {
	Canvas_Press,
	Canvas_Drag_Tile,
	Canvas_Drag_Isle,
	Canvas_Pan,
	Canvas_Lasso,
}

Canvas_Tile_Idx :: distinct i32
Canvas_Isle_Idx :: distinct i32

// Under a press: a tile, an island's name, or open water (nil).
Canvas_Press_Target :: union {
	Canvas_Tile_Idx,
	Canvas_Isle_Idx,
}

// Down and not moved yet: let go here, it is a click.
Canvas_Press :: struct {
	x, y: f32,
	on:   Canvas_Press_Target,
	vel:  Pointer_Velocity, // from where it went down, for the pan it may become
}

Canvas_Drag_Tile :: struct {
	tile:           i32,
	last_x, last_y: f32,
}

Canvas_Drag_Isle :: struct {
	group:          i32, // of the island (-1: no project)
	last_x, last_y: f32,
}

Canvas_Pan :: struct {
	last_x, last_y: f32,
	vel:            Pointer_Velocity, // in screen points
}

// ⇧ held over open water (canvas_menu.odin).
Canvas_Lasso :: struct {
	x, y: f32,
	r:    Maybe(Rect), // screen; none until the pointer moves
}

Canvas_State :: struct {
	open:       bool,
	cam:        Canvas_Cam,
	mode:       Canvas_Camera_Mode,
	pointer:    Canvas_Interaction,
	// who's who
	origin_id:  [64]u8,
	origin_len: int,
	sel_id:     [64]u8,
	sel_len:    int,
	seen_id:    [64]u8, // active session last seen: another one chosen elsewhere is flown to
	seen_len:   int,
	live_agent: i32, // the session drawn by its own code
	xfade:      f32, // 1 → 0: the live tile still showing its miniature over itself
	put_ids:    [MAX_AGENTS]u64, // tile_ids of what was put down last: over the rest until something else is picked up
	put_n:      int,
	// remembered overview, in tile units (layout.json)
	saved:      Maybe(Canvas_Cam),
	spots:      [dynamic]Canvas_Spot,
	spots_rev:  u64,
	// layout (world units: one tile = one sheet)
	tiles:      [MAX_AGENTS]Canvas_Tile,
	n:          int,
	islands:    [MAX_GROUPS + 1]Canvas_Island,
	ni:         int,
	bounds:     Rect,
	tw, th:     f32,
	layout_fp:  u64,
	fr:         Canvas_Frame,
	live_tile:  i32,
	tile_ids:   [MAX_AGENTS]u64, // id_hash of each tile's session
	laid_out:   bool, // tiles are from this opening
	// miniatures
	minis:        [dynamic]Canvas_Mini,
	mini_quads:   int,
	frame_no:     u64,
	vis_frame_no: u64,
	roster_ver:   u64,
	threads_len:  int,
	scratch:      []Quad,
	label_quads:  [dynamic]Quad, // cached shaped quads for tile & island labels (freed on close)
	comp_key:     u64,           // cached miniature empty composer+footer key
	comp_quads:   [dynamic]Quad, // cached miniature empty composer+footer quads (freed on close)
	atlas_gen:    u32,           // last observed diri_os_atlas_gen(); resets invalidate baked glyph UVs
	probe:        Canvas_Probe,
	// bench counters
	stat_built:  int,
	stat_reused: int,
	// selection and menus (canvas_menu.odin)
	key_focus:  bool, // the chosen tile was chosen with the keys: its lines are traced
	quiet:      bool, // a menu or key acted here: the session that becomes active is not flown to
	menu_open:  bool, // a menu was asked for this event (main.odin opens it)
	collapsed:  [dynamic]string, // project keys whose islands show only their names (layout.json)
	coll_rev:   u64,
	ghosts:     [64]Canvas_Ghost,
	nghost:     int,
}

g_canvas := Canvas_State{live_agent = -1, live_tile = -1, probe = {agent = -1}}

// Set while a miniature draws a terminal: its grid keeps the size the program knows.
g_term_draw_keep_size: bool

// ── Pure math (canvas_tests.odin) ────────────────────────────────────────────

@(private = "file")
smooth01 :: proc(t: f32) -> f32 {
	u := clamp(t, 0, 1)
	return u * u * (3 - 2 * u)
}

// How much of a tile's text shows as glyphs (the rest as lines), for body text of `pt` at zoom `z`.
canvas_text_alpha :: proc(z, pt: f32) -> f32 {
	return smooth01((z * pt - CANVAS_TEXT_LO) / (CANVAS_TEXT_HI - CANVAS_TEXT_LO))
}

// The canvas's own marks (names, edges, dots) give way as a tile becomes the session: 1 up to the
// landing zoom, 0 at zoom 1.
canvas_keep :: proc(z: f32) -> f32 {
	return 1 - clamp((z - CANVAS_Z_LAND) / (1 - CANVAS_Z_LAND), 0, 1)
}

// ln(zoom) after the rubber band: free inside [lo, hi]; past either end it gives less and less.
canvas_rubber :: proc(l, lo, hi: f32) -> f32 {
	if l > hi {
		o := l - hi
		return hi + CANVAS_BAND * o / (o + CANVAS_BAND)
	}
	if l < lo {
		o := lo - l
		return lo - CANVAS_BAND * o / (o + CANVAS_BAND)
	}
	return l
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
	if abs(tile.w - vp.w) < 1e-3 && abs(tile.h - vp.h) < 1e-3 do return Canvas_Cam{tile.x, tile.y, 1}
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

@(private = "file")
rects_touch :: proc(a, b: Rect, gx, gy: f32) -> bool {
	return a.x < b.x + b.w + gx && b.x < a.x + a.w + gx && a.y < b.y + b.h + gy && b.y < a.y + a.h + gy
}

// An island of `n` tiles: cells of a honeycomb (every other row shifted half a tile), the nearest to
// the middle first, so the first session sits in the middle and the island grows round. Top-left
// corners in tile units, relative to the middle cell. `aspect` is a tile's height over its width.
canvas_island_cells :: proc(n: int, aspect: f32, out: [][2]f32) {
	if n <= 0 do return
	Cell :: struct {
		x, y, d: f32,
		k:       int,
	}
	R := int(math.ceil(math.sqrt(f32(n)))) + 1
	cells := make([dynamic]Cell, 0, (2 * R + 1) * (2 * R + 1), context.temp_allocator)
	sx, sy := 1 + CANVAS_GAP_X, 1 + CANVAS_GAP_Y
	for j in -R ..= R {
		for i in -R ..= R {
			x := f32(i) * sx + ((j & 1) != 0 ? sx * 0.5 : 0)
			y := f32(j) * sy
			wy := y * aspect // world distance, in tile widths
			append(&cells, Cell{x, y, x * x + wy * wy, len(cells)})
		}
	}
	slice.sort_by(cells[:], proc(a, b: Cell) -> bool {
		if a.d != b.d do return a.d < b.d
		return a.k < b.k
	})
	for k in 0 ..< min(n, len(out)) do out[k] = {cells[k].x, cells[k].y}
}

// Where a new island goes: the first free place on a sunflower spiral around (cx, cy), so islands
// settle around the middle of the plane without touching what is there. Returns the offset to add to
// `cells` (tile units).
canvas_place_island :: proc(cells: [][2]f32, taken: []Rect, cx, cy, aspect: f32) -> (ox, oy: f32) {
	if len(cells) == 0 do return cx, cy
	x0, y0, x1, y1 := cells[0].x, cells[0].y, cells[0].x + 1, cells[0].y + 1
	for c in cells {
		x0, y0 = min(x0, c.x), min(y0, c.y)
		x1, y1 = max(x1, c.x + 1), max(y1, c.y + 1)
	}
	mx, my := (x0 + x1) * 0.5, (y0 + y1) * 0.5
	gy := CANVAS_SEA
	gx := CANVAS_SEA * aspect
	for k in 0 ..< 20_000 {
		rho := 0.32 * math.sqrt(f32(k)) // tile heights
		a := f32(k) * 2.39996323
		ox = cx - mx + rho * math.cos(a) * aspect
		oy = cy - my + rho * math.sin(a)
		bb := Rect{x0 + ox, y0 + oy, x1 - x0, y1 - y0}
		free := true
		outer: for t in taken {
			if !rects_touch(bb, t, gx, gy) do continue
			for c in cells {
				if rects_touch(Rect{c.x + ox, c.y + oy, 1, 1}, t, gx, gy) {
					free = false
					break outer
				}
			}
		}
		if free do return
	}
	return cx - mx, cy - my
}

// The free honeycomb cell nearest the middle of an island, for a session that joins it.
canvas_place_in_island :: proc(island: []Rect, taken: []Rect, aspect: f32) -> (x, y: f32) {
	if len(island) == 0 do return 0, 0
	ref := island[0]
	mx, my: f32
	for r in island {
		mx += r.x + 0.5
		my += r.y + 0.5
	}
	mx /= f32(len(island))
	my /= f32(len(island))
	sx, sy := 1 + CANVAS_GAP_X, 1 + CANVAS_GAP_Y
	R := int(math.ceil(math.sqrt(f32(len(island))))) + 3
	best_d := f32(math.F32_MAX)
	x, y = ref.x, ref.y + sy
	for j in -R ..= R {
		for i in -R ..= R {
			cx := ref.x + f32(i) * sx + ((j & 1) != 0 ? sx * 0.5 : 0)
			cy := ref.y + f32(j) * sy
			dx, dy := cx + 0.5 - mx, (cy + 0.5 - my) * aspect
			d := dx * dx + dy * dy
			if d >= best_d do continue
			r := Rect{cx, cy, 1, 1}
			ok := true
			for t in taken {
				if rects_touch(r, t, CANVAS_GAP_X * 0.5 - 1e-3, CANVAS_GAP_Y * 0.5 - 1e-3) {
					ok = false
					break
				}
			}
			if ok do x, y, best_d = cx, cy, d
		}
	}
	return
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

// ── Spots: where each session's tile is ──────────────────────────────────────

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

canvas_spot_find :: proc(id: string) -> int {
	for &s, i in g_canvas.spots do if string(s.id[:s.n]) == id do return i
	return -1
}

canvas_spot_set :: proc(id: string, x, y: f32) {
	c := &g_canvas
	if len(id) == 0 || len(id) > 64 do return
	if c.spots == nil do c.spots = make([dynamic]Canvas_Spot, 0, 64, runtime.heap_allocator())
	if i := canvas_spot_find(id); i >= 0 {
		c.spots[i].x, c.spots[i].y = x, y
	} else {
		s := Canvas_Spot{x = x, y = y}
		s.n = u8(copy(s.id[:], id))
		append(&c.spots, s)
	}
	c.spots_rev += 1
}

// Forgets every place (tests, a reset layout).
canvas_spots_clear :: proc() {
	clear(&g_canvas.spots)
	g_canvas.spots_rev += 1
	g_canvas.layout_fp = 0
}

// ── Layout ───────────────────────────────────────────────────────────────────

// The sessions the sidebar lists (not snoozed, settled or hidden), each where its spot says. New
// ones join their project's island, or start one; nothing that has a place moves.
canvas_layout_ensure :: proc(app: ^App_State, vp: Rect) {
	c := &g_canvas
	sb := &app.sbg
	if !sb.valid do sbg_ensure(app, {})
	fp := u64(0xcbf29ce484222325)
	fp = fnv1(fp, u64(sb.rebuilds))
	fp = fnv1(fp, u64(sb.count) << 32 | u64(app.agent_count))
	fp = fnv1(fp, u64(app.group_count))
	fp = fnv1(fp, c.spots_rev)
	fp = fnv1(fp, c.coll_rev)
	fp = fnv1(fp, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	if fp == c.layout_fp && c.tw > 0 do return

	order: [MAX_AGENTS]i32
	grp_of: [MAX_AGENTS]i32
	// Each project's sessions, chained in order: first[g + 1], then next[k], ending at -1.
	first, last: [MAX_GROUPS + 1]i32
	next: [MAX_AGENTS]i32
	for g in 0 ..= MAX_GROUPS do first[g], last[g] = -1, -1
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
		next[n] = -1
		if l := last[cur_group + 1]; l >= 0 do next[l] = i32(n)
		else do first[cur_group + 1] = i32(n)
		last[cur_group + 1] = i32(n)
		n += 1
	}

	c.tw, c.th = max(vp.w, 100), max(vp.h, 100)
	aspect := c.th / c.tw
	pos: [MAX_AGENTS][2]f32
	placed: [MAX_AGENTS]bool
	taken := make([dynamic]Rect, 0, n + 1, context.temp_allocator)
	all: Rect // around everything in `taken`
	take :: proc(taken: ^[dynamic]Rect, all: ^Rect, r: Rect) {
		all^ = len(taken) == 0 ? r : rect_union(all^, r)
		append(taken, r)
	}
	{
		spot_of := make(map[string]int, len(c.spots), context.temp_allocator)
		for &s, i in c.spots do if id := string(s.id[:s.n]); id not_in spot_of do spot_of[id] = i
		for i in 0 ..< n {
			if s, has := spot_of[agent_id(&app.agents[order[i]])]; has {
				pos[i] = {c.spots[s].x, c.spots[s].y}
				placed[i] = true
				take(&taken, &all, Rect{pos[i].x, pos[i].y, 1, 1})
			}
		}
	}
	// Projects in the sidebar's order: the ones met first are placed first, in the middle.
	for i in 0 ..< n {
		g := grp_of[i]
		if int(first[g + 1]) != i do continue
		fresh := 0
		for k := first[g + 1]; k >= 0; k = next[k] do if !placed[k] do fresh += 1
		if fresh == 0 do continue
		members := make([dynamic]int, 0, 16, context.temp_allocator)
		island := make([dynamic]Rect, 0, 16, context.temp_allocator)
		for k := first[g + 1]; k >= 0; k = next[k] {
			append(&members, int(k))
			if placed[k] do append(&island, Rect{pos[k].x, pos[k].y, 1, 1})
		}
		if len(island) == 0 {
			cells := make([][2]f32, fresh, context.temp_allocator)
			canvas_island_cells(fresh, aspect, cells)
			cx, cy: f32
			if len(taken) > 0 do cx, cy = all.x + all.w * 0.5, all.y + all.h * 0.5
			ox, oy := canvas_place_island(cells, taken[:], cx, cy, aspect)
			j := 0
			for k in members do if !placed[k] {
				pos[k] = {cells[j].x + ox, cells[j].y + oy}
				j += 1
			}
		} else {
			for k in members do if !placed[k] {
				x, y := canvas_place_in_island(island[:], taken[:], aspect)
				pos[k] = {x, y}
				append(&island, Rect{x, y, 1, 1})
				take(&taken, &all, Rect{x, y, 1, 1})
			}
		}
		for k in members do if !placed[k] {
			placed[k] = true
			canvas_spot_set(agent_id(&app.agents[order[k]]), pos[k].x, pos[k].y)
			if len(island) == 0 do take(&taken, &all, Rect{pos[k].x, pos[k].y, 1, 1})
		}
	}
	// canvas_spot_set moved the revision: fold it in so the next frame does not lay out again.
	fp = u64(0xcbf29ce484222325)
	fp = fnv1(fp, u64(sb.rebuilds))
	fp = fnv1(fp, u64(sb.count) << 32 | u64(app.agent_count))
	fp = fnv1(fp, u64(app.group_count))
	fp = fnv1(fp, c.spots_rev)
	fp = fnv1(fp, c.coll_rev)
	fp = fnv1(fp, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	c.layout_fp = fp

	// While open, a tile that goes away fades where it was (the others keep their places).
	Was :: struct {
		id: u64,
		r:  Rect,
	}
	was := make([dynamic]Was, 0, c.n, context.temp_allocator)
	if c.open && c.laid_out {
		for i in 0 ..< c.n do if ai := int(c.tiles[i].agent); ai >= 0 && ai < MAX_AGENTS {
			append(&was, Was{c.tile_ids[i], c.tiles[i].r})
		}
	}
	c.n = 0
	c.ni = 0
	isle_of: [MAX_GROUPS + 1]int // group + 1 -> its island
	for i in 0 ..< n {
		g := grp_of[i]
		r := Rect{pos[i].x * c.tw, pos[i].y * c.th, c.tw, c.th}
		ii := isle_of[g + 1]
		if int(first[g + 1]) == i {
			c.islands[c.ni] = Canvas_Island{group = g, r = r, lx = r.x, ly = r.y, collapsed = canvas_isle_is_collapsed(app, int(g)), name_qlen = -1}
			ii = c.ni
			isle_of[g + 1] = ii
			c.ni += 1
		} else {
			is := &c.islands[ii]
			is.r = rect_union(is.r, r)
			if r.y < is.ly - 1 || (abs(r.y - is.ly) <= 1 && r.x < is.lx) do is.lx, is.ly = r.x, r.y
		}
		c.islands[ii].count += 1
		c.bounds = i == 0 ? r : rect_union(c.bounds, r)
		if c.islands[ii].collapsed do continue
		c.tiles[c.n] = Canvas_Tile{agent = order[i], group = g, r = r, store_thread_idx = -1, mini_slot = -1, lbl_len = -1, lbl_full_w = -1}
		c.tile_ids[c.n] = id_hash(agent_id(&app.agents[order[i]]))
		c.n += 1
	}
	clear(&c.label_quads)
	c.vis_frame_no = 0
	if n == 0 do c.bounds = {}
	still := make(map[u64]bool, len(was) > 0 ? c.n : 0, context.temp_allocator)
	if len(was) > 0 do for id in c.tile_ids[:c.n] do still[id] = true
	for w in was {
		if !still[w.id] && c.nghost < len(c.ghosts) {
			c.ghosts[c.nghost] = Canvas_Ghost{id = w.id, r = w.r, t = 1}
			c.nghost += 1
		}
	}
	c.laid_out = c.open
}

@(private = "file")
rect_union :: proc(a, b: Rect) -> Rect {
	x0, y0 := min(a.x, b.x), min(a.y, b.y)
	x1, y1 := max(a.x + a.w, b.x + b.w), max(a.y + a.h, b.y + b.h)
	return Rect{x0, y0, x1 - x0, y1 - y0}
}

canvas_tile_of :: proc(agent: int) -> int {
	c := &g_canvas
	for i in 0 ..< c.n do if int(c.tiles[i].agent) == agent do return i
	return -1
}

// Top-most tile under a screen point: the one being dragged, then later ones over earlier ones.
@(private = "file")
tile_at :: proc(sx, sy: f32) -> int {
	c := &g_canvas
	wx, wy := canvas_s2w(c.cam, c.fr.vp, sx, sy)
	if d, ok := c.pointer.(Canvas_Drag_Tile); ok && int(d.tile) < c.n && rect_contains(c.tiles[d.tile].r, wx, wy) do return int(d.tile)
	under := -1
	for i := c.n - 1; i >= 0; i -= 1 {
		if !rect_contains(c.tiles[i].r, wx, wy) do continue
		if tile_put_down(i) do return i
		if under < 0 do under = i
	}
	return under
}

@(private = "file")
tile_put_down :: proc(i: int) -> bool {
	c := &g_canvas
	for id in c.put_ids[:c.put_n] do if id == c.tile_ids[i] do return true
	return false
}

// Tiles draw in three bands: what is being dragged, over what was put down last, over the rest. A tile
// let go half over another one stays in front instead of dropping behind it on the same frame.
Canvas_Band :: enum u8 {
	Rest,
	Put_Down,
	Dragged,
}

canvas_tile_bands :: proc(app: ^App_State, out: []Canvas_Band) {
	c := &g_canvas
	with_sel := false
	if d, ok := c.pointer.(Canvas_Drag_Tile); ok do with_sel = canvas_drag_moves_selection(app, int(d.tile))
	put := make(map[u64]bool, c.put_n, context.temp_allocator)
	for id in c.put_ids[:c.put_n] do put[id] = true
	for i in 0 ..< c.n {
		held := false
		#partial switch d in c.pointer { // every other use of the pointer holds nothing
		case Canvas_Drag_Tile: held = i32(i) == d.tile || (with_sel && canvas_tile_marked(app, i))
		case Canvas_Drag_Isle: held = i32(c.tiles[i].group) == d.group
		}
		out[i] = held ? .Dragged : put[c.tile_ids[i]] ? .Put_Down : .Rest
	}
}

// Letting go: what is in hand becomes what was put down last.
@(private = "file")
put_down :: proc(app: ^App_State) {
	c := &g_canvas
	#partial switch _ in c.pointer {
	case Canvas_Drag_Tile, Canvas_Drag_Isle:
	case: return
	}
	bands: [MAX_AGENTS]Canvas_Band
	canvas_tile_bands(app, bands[:])
	c.put_n = 0
	for i in 0 ..< c.n do if bands[i] == .Dragged {
		c.put_ids[c.put_n] = c.tile_ids[i]
		c.put_n += 1
	}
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

canvas_chosen_tile :: proc(app: ^App_State) -> int {return sel_tile(app)}
canvas_choose :: proc(app: ^App_State, t: int) {select_tile(app, t)}

@(private = "file")
zmin :: proc() -> f32 {return canvas_zoom_min(g_canvas.bounds, g_canvas.fr.vp)}

// ── Opening, flying, landing ─────────────────────────────────────────────────

canvas_can_open :: proc(app: ^App_State) -> bool {
	return !app.onboarding.active && !layer_blocked(app, .Sheet) && app.agent_count > 0
}

// Opens on the session in front of you: its tile exactly covers the sheet.
canvas_open_here :: proc(app: ^App_State, fr: Canvas_Frame) -> bool {
	c := &g_canvas
	c.fr = fr
	canvas_layout_ensure(app, fr.vp)
	if c.n == 0 do return false
	c.open = true
	c.laid_out = true // the tiles are this opening's: one that goes from here on fades
	c.mode = nil
	c.pointer = nil
	c.put_n = 0
	c.xfade = 0
	active := app.active_agent
	c.live_agent = i32(active)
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
	feature_tips_mark_used(.Pinch_Canvas)
	return true
}

canvas_close :: proc() {
	c := &g_canvas
	c.open = false
	c.mode = nil
	c.pointer = nil
	c.xfade = 0
	c.laid_out, c.quiet, c.key_focus, c.menu_open = false, false, false, false
	c.nghost = 0
	canvas_links_reset() // canvas_links.odin
	for &m in c.minis {
		delete(m.quads)
		delete(m.base_quads)
		delete(m.bars)
	}
	delete(c.minis)
	c.minis = nil
	c.mini_quads = 0
	c.vis_frame_no = 0
	c.roster_ver = 0
	c.threads_len = -1
	if c.scratch != nil {
		delete(c.scratch)
		c.scratch = nil
	}
	delete(c.label_quads)
	c.label_quads = nil
	delete(c.comp_quads)
	c.comp_quads = nil
	c.comp_key = 0
	c.layout_fp = 0
}

// Landed, the canvas is already the session: nothing that arrives before the next frame keeps it open.
canvas_set_mode :: proc(m: Canvas_Camera_Mode) {
	if _, landed := g_canvas.mode.(Canvas_Landed); !landed do g_canvas.mode = m
}

canvas_flying :: proc() -> bool {
	_, flying := g_canvas.mode.(Canvas_Flight)
	return flying
}

@(private = "file")
fly :: proc(to: Canvas_Cam, land: Maybe(i32) = nil) {
	canvas_set_mode(Canvas_Flight{from = g_canvas.cam, to = to, land = land})
}

// The plane stops sliding; a zoom still gliding goes on.
@(private = "file")
stop_slide :: proc() {
	if g, ok := g_canvas.mode.(Canvas_Glide); ok {
		g.vx, g.vy = 0, 0
		canvas_set_mode(g.vz != 0 ? g : nil)
	}
}

// Something is being moved by the pointer (a press and a lasso move nothing).
@(private = "file")
pointer_moves :: proc() -> bool {
	switch _ in g_canvas.pointer {
	case Canvas_Drag_Tile, Canvas_Drag_Isle, Canvas_Pan:
		return true
	case Canvas_Press, Canvas_Lasso:
	}
	return false
}

@(private = "file")
remember :: proc() {
	c := &g_canvas
	if c.cam.z >= CANVAS_Z_LAND || c.tw <= 0 do return
	c.saved = Canvas_Cam{c.cam.x / c.tw, c.cam.y / c.th, c.cam.z}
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

// After a pinch (and its momentum): close enough to a tile lands in it; past the far end springs back.
@(private = "file")
settle :: proc(app: ^App_State, sx, sy: f32) {
	c := &g_canvas
	if c.cam.z >= CANVAS_Z_LAND {
		t := tile_at(sx, sy)
		if t < 0 do t = tile_nearest_center()
		canvas_land_on(app, t)
		return
	}
	if lo := zmin(); c.cam.z < lo {
		fly(canvas_zoom_about(c.cam, c.fr.vp, sx, sy, lo / c.cam.z, lo, 1))
	}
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

// Where a double tap, or the first ⌘- opens to: where the canvas was left, no closer than a tile's neighbours.
@(private = "file")
first_zoom :: proc() -> f32 {
	if s, ok := g_canvas.saved.?; ok do return min(s.z, CANVAS_Z_FIRST)
	return CANVAS_Z_FIRST
}

// Moves the zoom by `d` (ln) about a screen point, through the rubber band at both ends. `raw` is the
// zoom asked for so far, which the band holds back.
@(private = "file")
zoom_step :: proc(raw: ^f32, d, sx, sy: f32) {
	c := &g_canvas
	lo, hi := math.ln(zmin()), f32(0)
	before := math.ln(c.cam.z)
	raw^ += d
	after := canvas_rubber(raw^, lo, hi)
	c.cam = canvas_zoom_about(c.cam, c.fr.vp, sx, sy, math.exp(after - before), CANVAS_Z_MIN_ABS * 0.5, 2)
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
			zoom_to(app, first_zoom())
		case .All:
			show_all()
		case .Remembered:
			if s, ok := c.saved.?; ok {
				fly(Canvas_Cam{s.x * c.tw, s.y * c.th, clamp(s.z, zmin(), CANVAS_Z_LAND - 0.05)})
			} else {
				show_all()
			}
		case .In:
		}
		return
	}
	cur := c.cam.z
	if f, ok := c.mode.(Canvas_Flight); ok do cur = f.to.z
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

// Coasting for `dt` with the speed dying away over `tau`: how far it goes, and the speed left.
canvas_coast :: proc(v, dt, tau: f32) -> (by, left: f32) {
	k := ease_k(dt, tau)
	return v * tau * k, v * (1 - k)
}

// Once per frame while open: momentum, the flight, and a session chosen elsewhere (sidebar, ⌘1…9).
canvas_tick :: proc(app: ^App_State, dt: f32) -> (anim: bool) {
	c := &g_canvas
	if !c.open do return false
	if _, landed := c.mode.(Canvas_Landed); landed {
		canvas_close()
		return true
	}
	c.frame_no += 1
	active := app.active_agent
	aid := active >= 0 && active < app.agent_count ? agent_id(&app.agents[active]) : ""
	if aid != string(c.seen_id[:c.seen_len]) {
		set_id(&c.seen_id, &c.seen_len, aid)
		t := canvas_tile_of(active)
		if c.quiet {
			// Closed or settled from here: the next session is in front now, the camera stays.
			anim = true
		} else if t < 0 {
			canvas_close()
			return true
		} else {
			canvas_land_on(app, t)
		}
	}
	if c.tw > 0 do canvas_layout_ensure(app, c.fr.vp)
	anim |= canvas_ghosts_tick(dt) // canvas_menu.odin: after the layout, so a tile that just went fades from this frame
	{
		focus: [MAX_AGENTS]i32
		nf := 0
		hov := -1
		if layer_at(app, app.mouse_x, app.mouse_y) == .Sheet && !pointer_moves() && !canvas_lassoing() && rect_contains(c.fr.area, app.mouse_x, app.mouse_y) {
			hov = tile_at(app.mouse_x, app.mouse_y)
		}
		if hov >= 0 {
			focus[0] = i32(hov)
			nf = 1
		} else if c.key_focus {
			if t := sel_tile(app); t >= 0 {
				focus[0] = i32(t)
				nf = 1
			}
		} else if app.sbsel.count > 0 {
			for i in 0 ..< c.n do if canvas_tile_marked(app, i) {
				focus[nf] = i32(i)
				nf += 1
			}
		}
		anim |= canvas_links_tick(app, focus[:nf], dt) // canvas_links.odin
	}
	if c.xfade > 0 {
		c.xfade = max(0, c.xfade - dt / CANVAS_XFADE_S)
		anim = true
	}
	dt := max(dt, 1.0 / 240)

	// `settle` may start a flight, so each case writes its own mode before calling it.
	switch m in c.mode {
	case Canvas_Lifted:
		vz := clamp(m.vz, -6, 6)
		if abs(vz) < 0.6 {
			c.mode = nil
			settle(app, m.x, m.y)
		} else {
			c.mode = Canvas_Glide{x = m.x, y = m.y, raw = m.raw, vz = vz}
		}
		anim = true
	case Canvas_Glide:
		g := m
		zoomed := g.vz != 0
		if zoomed {
			tau := (g.raw > 0 || g.raw < math.ln(zmin())) ? f32(0.05) : CANVAS_ZOOM_TAU // past an end: it stops soon
			by: f32
			by, g.vz = canvas_coast(g.vz, dt, tau)
			zoom_step(&g.raw, by, g.x, g.y)
			if abs(g.vz) < 0.08 do g.vz = 0
		}
		if g.vx != 0 || g.vy != 0 {
			by: [2]f32
			by.x, g.vx = canvas_coast(g.vx, dt, CANVAS_PAN_TAU)
			by.y, g.vy = canvas_coast(g.vy, dt, CANVAS_PAN_TAU)
			c.cam.x -= by.x / c.cam.z
			c.cam.y -= by.y / c.cam.z
			if g.vx * g.vx + g.vy * g.vy < 36 do g.vx, g.vy = 0, 0
		}
		c.mode = (g.vz != 0 || g.vx != 0 || g.vy != 0) ? g : nil
		if zoomed && g.vz == 0 do settle(app, g.x, g.y)
		anim = true
	case Canvas_Pinch, Canvas_Flight, Canvas_Landed:
	}

	if f, ok := c.mode.(Canvas_Flight); ok {
		f.t = min(1, f.t + dt / CANVAS_ANIM_S)
		if f.t < 1 {
			c.cam = canvas_cam_lerp(f.from, f.to, canvas_ease(f.t))
			c.mode = f
		} else {
			c.cam = f.to
			c.mode = f.land != nil ? Canvas_Landed{} : nil // landed, this frame draws the session at zoom 1; the next closes
		}
		anim = true
	}
	return anim
}

// ── Input ────────────────────────────────────────────────────────────────────

@(private = "file")
isle_name_rect :: proc(app: ^App_State, ii: int) -> (r: Rect, pt: f32) {
	c := &g_canvas
	is := &c.islands[ii]
	sx, sy := canvas_w2s(c.cam, c.fr.vp, is.lx, is.ly)
	pt = clamp(CANVAS_ISLAND_PT * c.cam.z, CANVAS_ISLAND_PT_MIN, CANVAS_ISLAND_PT_MAX)
	name := is.group >= 0 ? group_label(&app.groups[is.group], app.locale) : tr(app.locale, .No_Project)
	nh := id_hash(name)
	if !is.name_valid || is.name_loc != app.locale || is.name_hash != nh {
		is.name_w = measure_text(name, CANVAS_RASTER_PT, .Medium)
		is.name_valid = true
		is.name_loc = app.locale
		is.name_hash = nh
		is.name_qlen = -1
	}
	w := is.name_w * pt / CANVAS_RASTER_PT
	base := sy - CANVAS_LABEL_ROOM - 8
	return Rect{sx, base - pt * 1.05, w, pt * 1.35}, pt
}

canvas_isle_name_rect :: proc(app: ^App_State, ii: int) -> (r: Rect, pt: f32) {return isle_name_rect(app, ii)}

@(private = "file")
isle_at :: proc(app: ^App_State, sx, sy: f32) -> int {
	c := &g_canvas
	if canvas_keep(c.cam.z) < 0.5 do return -1
	for ii in 0 ..< c.ni {
		r, _ := isle_name_rect(app, ii)
		if rect_contains(r, sx, sy) do return ii
	}
	return -1
}

// An island under a screen point: its name, or the water between its tiles.
canvas_isle_at_point :: proc(app: ^App_State, sx, sy: f32) -> int {
	c := &g_canvas
	for ii in 0 ..< c.ni {
		r, _ := isle_name_rect(app, ii)
		if rect_contains(r, sx, sy) do return ii
	}
	wx, wy := canvas_s2w(c.cam, c.fr.vp, sx, sy)
	for ii in 0 ..< c.ni {
		is := &c.islands[ii]
		if is.collapsed do continue
		gx, gy := c.tw * CANVAS_GAP_X, c.th * CANVAS_GAP_Y
		if rect_contains(Rect{is.r.x - gx, is.r.y - gy, is.r.w + gx * 2, is.r.h + gy * 2}, wx, wy) do return ii
	}
	return -1
}

@(private = "file")
move_tile :: proc(app: ^App_State, t: int, dwx, dwy: f32) {
	c := &g_canvas
	ti := &c.tiles[t]
	ti.r.x += dwx
	ti.r.y += dwy
	canvas_spot_set(agent_id(&app.agents[ti.agent]), ti.r.x / c.tw, ti.r.y / c.th)
}

// A press that moved: what it holds now. Open water, and a collapsed island's name, move the plane.
@(private = "file")
pointer_grab :: proc(p: Canvas_Press) -> Canvas_Interaction {
	c := &g_canvas
	switch on in p.on {
	case Canvas_Tile_Idx:
		return Canvas_Drag_Tile{tile = i32(on), last_x = p.x, last_y = p.y}
	case Canvas_Isle_Idx:
		if is := &c.islands[on]; !is.collapsed do return Canvas_Drag_Isle{group = is.group, last_x = p.x, last_y = p.y}
	}
	return Canvas_Pan{last_x = p.x, last_y = p.y, vel = p.vel}
}

// A press let go in place: into the tile, or over the island.
@(private = "file")
pointer_click :: proc(app: ^App_State, p: Canvas_Press, x, y: f32) {
	c := &g_canvas
	tile, on_tile := p.on.(Canvas_Tile_Idx)
	on_tile &&= tile_at(x, y) == int(tile)
	if canvas_menu_click(app, on_tile ? int(tile) : -1) do return
	if on_tile {
		canvas_land_on(app, int(tile))
	} else if ii, ok := p.on.(Canvas_Isle_Idx); ok && int(ii) < c.ni {
		is := &c.islands[ii]
		if is.collapsed {
			canvas_isle_set_collapsed(app, int(is.group), false) // a collapsed island's name opens it
		} else {
			fly(canvas_cam_fit(is.r, c.fr.vp, 64, CANVAS_Z_LAND - 0.05))
		}
	}
}

// A pan let go: the plane goes on the way it was thrown, unless the camera already has somewhere to be.
@(private = "file")
pointer_throw :: proc(vx, vy: f32) {
	if vx == 0 && vy == 0 do return
	switch m in g_canvas.mode {
	case nil:
		canvas_set_mode(Canvas_Glide{vx = vx, vy = vy})
	case Canvas_Glide:
		g := m
		g.vx, g.vy = vx, vy
		canvas_set_mode(g)
	case Canvas_Flight, Canvas_Landed, Canvas_Pinch, Canvas_Lifted:
	}
}

// Takes the events the canvas owns. Returns true when `ev` is used up.
canvas_event :: proc(app: ^App_State, ev: Event, fr: Canvas_Frame) -> bool {
	c := &g_canvas
	busy := layer_blocked(app, .Sheet)
	if ev.kind == .Magnify {
		phase := i32(ev.key)
		if busy || app.onboarding.active do return true
		if !c.open {
			if !rect_contains(fr.vp, ev.x, ev.y) do return false
			if fam_zoom_pinch(app, ev) do return true // family_zoom.odin: out of an agent's chat is its parent's
			smart := phase & CANVAS_MAG_SMART != 0
			if !smart && ev.dx >= 0 do return true // pinching in on a session: nothing further in
			if !canvas_can_open(app) || !canvas_open_here(app, fr) do return true
			if smart {
				zoom_to(app, first_zoom())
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
		p, pinching := c.mode.(Canvas_Pinch)
		if phase & CANVAS_MAG_BEGAN != 0 || !pinching {
			p = Canvas_Pinch{raw = math.ln(c.cam.z)}
			if pan, ok := &c.pointer.(Canvas_Pan); ok do vel_reset(&pan.vel)
		}
		p.x, p.y = ev.x, ev.y
		if ev.dx != 0 {
			d := math.ln(clamp(1 + ev.dx, 0.5, 2))
			zoom_step(&p.raw, d, ev.x, ev.y)
			p.ln += d
			vel_push(&p.vel, p.ln, 0, event_time(ev))
		}
		if phase & CANVAS_MAG_ENDED != 0 {
			vz, _ := vel_at(&p.vel, event_time(ev)) // pointer_velocity.odin
			canvas_set_mode(Canvas_Lifted{x = p.x, y = p.y, raw = p.raw, vz = vz})
		} else {
			canvas_set_mode(p)
		}
		return true
	}
	if c.open && busy && ev.kind == .Right_Mouse_Down && rect_contains(fr.area, ev.x, ev.y) {
		// A menu already open: this click opens the one under it instead (as in the sidebar).
		if top, has_top := behavior_top_overlay(&app.beh); has_top && top.id == ID_CONTEXT_MENU && app.beh.overlay_count == 1 && !layer_blocked(app, .Overlays) {
			behavior_dismiss_top(&app.beh)
			busy = false
		}
	}
	if !c.open || busy do return false
	c.fr = fr
	in_area := rect_contains(fr.area, ev.x, ev.y) && layer_at(app, ev.x, ev.y) == .Sheet
	#partial switch ev.kind {
	case .Mouse_Move:
		if !in_area && c.pointer == nil do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		if p, ok := &c.pointer.(Canvas_Press); ok {
			if abs(ev.x - p.x) <= 4 && abs(ev.y - p.y) <= 4 {
				vel_push(&p.vel, ev.x, ev.y, event_time(ev))
				return true
			}
			press := p^ // the pan is written over it
			c.pointer = pointer_grab(press)
			if canvas_flying() do canvas_set_mode(nil)
		}
		switch &p in c.pointer {
		case Canvas_Press: // moved no further than a click may
		case Canvas_Drag_Tile:
			dx, dy := (ev.x - p.last_x) / c.cam.z, (ev.y - p.last_y) / c.cam.z
			p.last_x, p.last_y = ev.x, ev.y
			if canvas_drag_moves_selection(app, int(p.tile)) {
				for i in 0 ..< c.n do if canvas_tile_marked(app, i) do move_tile(app, i, dx, dy)
			} else {
				move_tile(app, int(p.tile), dx, dy)
			}
		case Canvas_Drag_Isle:
			dx, dy := (ev.x - p.last_x) / c.cam.z, (ev.y - p.last_y) / c.cam.z
			p.last_x, p.last_y = ev.x, ev.y
			for i in 0 ..< c.n do if c.tiles[i].group == p.group do move_tile(app, i, dx, dy)
		case Canvas_Pan:
			dx, dy := ev.x - p.last_x, ev.y - p.last_y
			p.last_x, p.last_y = ev.x, ev.y
			c.cam.x -= dx / c.cam.z
			c.cam.y -= dy / c.cam.z
			vel_push(&p.vel, ev.x, ev.y, event_time(ev))
		case Canvas_Lasso:
			if p.r != nil || abs(ev.x - p.x) > 4 || abs(ev.y - p.y) > 4 do canvas_lasso_move(app, &p, ev.x, ev.y) // canvas_menu.odin
		}
		return true
	case .Mouse_Down:
		if !in_area do return false
		app.mouse_x, app.mouse_y = ev.x, ev.y
		press := Canvas_Press{x = ev.x, y = ev.y}
		if t := tile_at(ev.x, ev.y); t >= 0 {
			press.on = Canvas_Tile_Idx(t)
		} else if ii := isle_at(app, ev.x, ev.y); ii >= 0 {
			press.on = Canvas_Isle_Idx(ii)
		}
		vel_push(&press.vel, ev.x, ev.y, event_time(ev))
		c.pointer = press
		stop_slide()
		canvas_menu_press(app, press, ev.mods) // canvas_menu.odin: ⇧ selects
		return true
	case .Mouse_Up:
		put_down(app)
		was := c.pointer
		c.pointer = nil
		switch &p in was {
		case Canvas_Press:
			pointer_click(app, p, ev.x, ev.y)
		case Canvas_Pan:
			vel_push(&p.vel, ev.x, ev.y, event_time(ev)) // the last of the throw, if no move told of it
			pointer_throw(vel_at(&p.vel, event_time(ev))) // pointer_velocity.odin
		case Canvas_Drag_Tile, Canvas_Drag_Isle, Canvas_Lasso: // what they moved or selected stays so
		case nil:
			return false
		}
		return true
	case .Right_Mouse_Down:
		if !in_area do return false
		c.pointer = nil
		canvas_menu_at(app, ev.x, ev.y) // canvas_menu.odin
		return true
	case .Middle_Click:
		if !in_area do return false
		canvas_middle_click(app, tile_at(ev.x, ev.y))
		return true
	case .Scroll:
		if !in_area do return false
		if canvas_flying() do canvas_set_mode(nil)
		stop_slide()
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 {
			c.cam = canvas_zoom_about(c.cam, fr.vp, ev.x, ev.y, math.exp(-ev.dy * 0.004), zmin(), 1)
		} else {
			c.cam.x -= ev.dx / c.cam.z // the plane follows the fingers
			c.cam.y -= ev.dy / c.cam.z
		}
		return true
	case .Text, .IME_Marked:
		return true
	case .Key_Down:
		c.quiet = false
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 {
			if ev.key == .A && ev.mods & (MOD_CMD | MOD_CTRL | MOD_SHIFT | MOD_ALT) == MOD_CMD {
				canvas_select_all(app)
				return true
			}
			#partial switch keys_resolve(&g_keys, ev, keys_app_ctx(app)) {
			case .Tab_Close:
				canvas_key_close(app) // canvas_menu.odin: the selected tiles, or the chosen one
				return true
			case .Session_Rename:
				canvas_key_rename(app)
				return true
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
			if canvas_sel_count(app) > 0 {
				sbsel_clear(app)
			} else {
				canvas_back(app)
			}
		case .Enter:
			canvas_land_on(app, sel_tile(app))
		case .Backspace, .Delete:
			canvas_key_delete(app)
		case .Left, .Right, .Up, .Down:
			c.key_focus = true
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
				if ev.mods & MOD_SHIFT != 0 { // ⇧ arrows grow the selection
					canvas_select_tile(app, from, true)
					canvas_select_tile(app, to, true)
				}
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
	if sr.y < vp.y + pad + CANVAS_LABEL_ROOM do dy = sr.y - (vp.y + pad + CANVAS_LABEL_ROOM)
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
	if pointer_moves() do return .Arrow, true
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

@(private = "file")
is_glyph :: #force_inline proc(q: ^Quad) -> bool {return q.kind > 0.5 && q.kind < 1.5}

// A session's icon where its status has nothing to say: the agent's logo, or what kind it is.
draw_kind_icon :: proc(dl: ^Draw_List, app: ^App_State, ai: int, cx, cy: f32, th: ^Theme, color: Color) {
	a := &app.agents[ai]
	// When drawing on a dark caption bar (e.g. Win95 #000080 titlebar) inside a light skin,
	// resolve agent logos against dark background polarity so monochrome marks stay white.
	logo_th := th^
	if !logo_th.dark && theme_skin(th).titlebar_fg[3] > 0.01 && (color[0] + color[1] + color[2]) > 2.2 {
		logo_th.dark = true
		logo_th.text = color
	}
	on_band := blades_panel_theme(th) // skin_blades.odin: under that skin the header is on the coloured panel
	if skin_on_panel(&on_band) do logo_th = on_band
	tint :: proc(lid: Logo_Kind, th: ^Theme, a: f32) -> Color {
		return with_alpha(skin_logo_tone(th, agent_logo_tint(lid, th), true), a)
	}
	switch row_kind(a) {
	case .Chat:
		lid := app.sbg.logo[ai]
		if lid == .None do lid = .Claude
		draw_agent_logo(dl, lid, cx, cy, 12.0, tint(lid, &logo_th, color[3]))
	case .Terminal:
		if lid := tui_agent_logo_id(row_term_agent(a)); lid != .None {
			draw_agent_logo(dl, lid, cx, cy, 12.0, tint(lid, &logo_th, color[3]))
		} else {
			draw_terminal_icon(dl, cx, cy, color, 12.5)
		}
	case .Note:
		draw_notes_icon(dl, cx, cy, color, 12.5)
	case .Browser:
		draw_browser_agent_icon(dl, app, a, cx, cy, color, 12.5)
	case .Phone:
		draw_phone_pane_icon(dl, cx, cy, color, 12.5)
	case .Diff:
		draw_ui_icon(dl, diff_pane_icon(), cx, cy, 12.5, color)
	case .Plugin:
		draw_ui_icon(dl, plugin_ui_icon(row_plugin_id(a)), cx, cy, 12.5, color)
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

@(private = "file")
canvas_label_cache_reset :: proc(c: ^Canvas_State) {
	clear(&c.label_quads)
	for i in 0 ..< c.n do c.tiles[i].lbl_len = -1
	for ii in 0 ..< c.ni do c.islands[ii].name_qlen = -1
}

@(private = "file")
canvas_draw_island_name_cached :: proc(dl: ^Draw_List, is: ^Canvas_Island, name: string, loc: Locale, x, baseline, pt: f32, color: Color) {
	if ink_shaded(dl, color) do canvas_draw_island_name_cached(dl, is, name, loc, x + 1, baseline + 1, pt, {0, 0, 0, INK_SHADOW * color[3]})
	c := &g_canvas
	nh := id_hash(name)
	if is.name_qlen < 0 || is.name_loc != loc || is.name_hash != nh || int(is.name_qoff + is.name_qlen) > len(c.label_quads) {
		if len(c.label_quads) > 16384 do canvas_label_cache_reset(c)
		buf: [192]Quad = ---
		tmp := Draw_List{quads = raw_data(buf[:]), cap = i32(len(buf)), clip = Rect{-1e5, -1e5, 2e5, 2e5}}
		w := draw_text(&tmp, name, 0, 0, CANVAS_RASTER_PT, Color{1, 1, 1, 1}, .Medium)
		is.name_w = w
		is.name_valid = true
		is.name_loc = loc
		is.name_hash = nh
		if c.label_quads == nil do c.label_quads = make([dynamic]Quad, 0, 1024, runtime.heap_allocator())
		is.name_qoff = i32(len(c.label_quads))
		is.name_qlen = tmp.count
		append(&c.label_quads, ..buf[:tmp.count])
	}
	k := pt / CANVAS_RASTER_PT
	src := c.label_quads[is.name_qoff:][:is.name_qlen]
	if dl.clip.w < 0 || dl.clip.h < 0 do return
	has_clip := dl.clip.w > 0 && dl.clip.h > 0
	cl := dl.clip
	cl_x1, cl_y1 := cl.x + cl.w, cl.y + cl.h
	w := dl.count
	cap := dl.cap
	dst := dl.quads
	for &q in src {
		if w >= cap do break
		qx, qy := x + q.x * k, baseline + q.y * k
		qw, qh := q.w * k, q.h * k
		if has_clip && (qx + qw < cl.x || qx > cl_x1 || qy + qh < cl.y || qy > cl_y1) do continue
		o := &dst[w]
		o^ = q
		o.x, o.y, o.w, o.h = qx, qy, qw, qh
		if q.kind == 3 {
			o.r, o.g, o.b, o.a = 1, 1, 1, color[3]
		} else {
			o.r, o.g, o.b, o.a = color[0], color[1], color[2], color[3]
		}
		if has_clip {
			o.clip_x, o.clip_y, o.clip_w, o.clip_h = cl.x, cl.y, cl.w, cl.h
		} else {
			o.clip_x, o.clip_y, o.clip_w, o.clip_h = 0, 0, 0, 0
		}
		if dl.fade.size > 0 {
			o.fade_y0, o.fade_y1, o.fade_size, o.fade_ab = dl.fade.y0, dl.fade.y1, dl.fade.size, dl.fade.ab
		}
		w += 1
	}
	dl.count = w
}

@(private = "file")
canvas_draw_tile_label_cached :: proc(dl: ^Draw_List, t: ^Canvas_Tile, name: string, loc: Locale, x, cy, max_w: f32, color: Color) {
	if len(name) == 0 || max_w <= 0 do return
	if ink_shaded(dl, color) do canvas_draw_tile_label_cached(dl, t, name, loc, x + 1, cy + 1, max_w, {0, 0, 0, INK_SHADOW * color[3]})
	c := &g_canvas
	h := id_hash(name)
	// Reuse cached quads when title & locale match and either max_w is unchanged or full title fits.
	fits_full := t.lbl_full_w >= 0 && max_w >= t.lbl_full_w && t.lbl_w >= t.lbl_full_w
	valid := t.lbl_len >= 0 && t.lbl_hash == h && t.lbl_loc == loc && int(t.lbl_off + t.lbl_len) <= len(c.label_quads) && (t.lbl_w == max_w || fits_full)
	if !valid {
		if len(c.label_quads) > 16384 do canvas_label_cache_reset(c)
		buf: [192]Quad = ---
		tmp := Draw_List{quads = raw_data(buf[:]), cap = i32(len(buf)), clip = Rect{-1e5, -1e5, 2e5, 2e5}}
		if t.lbl_hash != h || t.lbl_loc != loc || t.lbl_full_w < 0 {
			t.lbl_full_w = measure_text(name, CANVAS_LABEL_PT, .Regular)
		}
		if t.lbl_full_w <= max_w {
			_ = draw_text(&tmp, name, 0, CANVAS_LABEL_PT * 0.35, CANVAS_LABEL_PT, Color{1, 1, 1, 1}, .Regular)
		} else {
			_ = draw_text_ellipsized(&tmp, name, 0, Rect{0, -10, max_w, 20}, max_w, CANVAS_LABEL_PT, Color{1, 1, 1, 1}, .Regular)
		}
		if c.label_quads == nil do c.label_quads = make([dynamic]Quad, 0, 1024, runtime.heap_allocator())
		t.lbl_hash = h
		t.lbl_loc = loc
		t.lbl_w = max_w
		t.lbl_off = i32(len(c.label_quads))
		t.lbl_len = tmp.count
		append(&c.label_quads, ..buf[:tmp.count])
	}
	clip := rect_isect(dl.clip.w > 0 && dl.clip.h > 0 ? dl.clip : Rect{x, cy - 10, max_w, 20}, Rect{x, cy - 10, max_w, 20})
	if clip.w <= 0 || clip.h <= 0 do return
	cl_x1, cl_y1 := clip.x + clip.w, clip.y + clip.h
	src := c.label_quads[t.lbl_off:][:t.lbl_len]
	w := dl.count
	cap := dl.cap
	dst := dl.quads
	for &q in src {
		if w >= cap do break
		qx, qy := x + q.x, cy + q.y
		if qx + q.w < clip.x || qx > cl_x1 || qy + q.h < clip.y || qy > cl_y1 do continue
		o := &dst[w]
		o^ = q
		o.x, o.y = qx, qy
		if q.kind == 3 {
			o.r, o.g, o.b, o.a = 1, 1, 1, color[3]
		} else {
			o.r, o.g, o.b, o.a = color[0], color[1], color[2], color[3]
		}
		o.clip_x, o.clip_y, o.clip_w, o.clip_h = clip.x, clip.y, clip.w, clip.h
		if dl.fade.size > 0 {
			o.fade_y0, o.fade_y1, o.fade_size, o.fade_ab = dl.fade.y0, dl.fade.y1, dl.fade.size, dl.fade.ab
		}
		w += 1
	}
	dl.count = w
}

// Text drawn once at a fixed size and scaled to `pt`: sizes that change every frame (an island's
// name while zooming) cost no new glyphs and never step.
@(private = "file")
canvas_text_scaled :: proc(dl: ^Draw_List, s: string, x, baseline, pt: f32, color: Color, style: Font_Style) {
	buf: [192]Quad = ---
	tmp := Draw_List{quads = raw_data(buf[:]), cap = i32(len(buf)), clip = Rect{-1e5, -1e5, 2e5, 2e5}}
	_ = draw_text(&tmp, s, 0, 0, CANVAS_RASTER_PT, color, style)
	k := pt / CANVAS_RASTER_PT
	for &q in buf[:tmp.count] {
		if dl.count >= dl.cap do return
		o := q
		o.x, o.y = x + q.x * k, baseline + q.y * k
		o.w, o.h = q.w * k, q.h * k
		o.clip_x, o.clip_y, o.clip_w, o.clip_h = 0, 0, 0, 0
		draw_push(dl, o)
	}
}

// The dot field: world-space dots whose spacing doubles as you zoom out, a finer level fading in as
// you zoom in, so the plane shows it moves when there is nothing else in view.
@(private = "file")
canvas_draw_dots :: proc(dl: ^Draw_List, th: ^Theme, fr: Canvas_Frame, alpha: f32) {
	c := &g_canvas
	z := c.cam.z
	s := math.pow(2, math.ceil(math.log2(CANVAS_DOT_MIN / z))) // world spacing, CANVAS_DOT_MIN..2x on screen
	fine := s * 0.5
	fa := smooth01((fine * z - CANVAS_DOT_MIN * 0.5) / (CANVAS_DOT_MIN * 0.5))
	col := with_alpha(th.text_muted, 0.16 * alpha)
	step := fa > 0.02 ? fine : s
	a := fr.area
	wx0, wy0 := canvas_s2w(c.cam, fr.vp, a.x, a.y)
	wx1, wy1 := canvas_s2w(c.cam, fr.vp, a.x + a.w, a.y + a.h)
	ix0, iy0 := int(math.floor(wx0 / step)), int(math.floor(wy0 / step))
	ix1, iy1 := int(math.ceil(wx1 / step)), int(math.ceil(wy1 / step))
	if (ix1 - ix0) * (iy1 - iy0) > 4000 do return
	if dl.clip.w < 0 || dl.clip.h < 0 do return
	d: f32 = 1.6
	all_coarse := step == s
	has_clip := dl.clip.w > 0 && dl.clip.h > 0
	cl := dl.clip
	cl_x1, cl_y1 := cl.x + cl.w, cl.y + cl.h
	q_coarse := Quad{
		w = d, h = d,
		r = col[0], g = col[1], b = col[2], a = col[3],
		corner_radius = d * 0.5,
		kind = 0,
	}
	if has_clip {
		q_coarse.clip_x, q_coarse.clip_y, q_coarse.clip_w, q_coarse.clip_h = cl.x, cl.y, cl.w, cl.h
	}
	if dl.fade.size > 0 {
		q_coarse.fade_y0, q_coarse.fade_y1, q_coarse.fade_size, q_coarse.fade_ab = dl.fade.y0, dl.fade.y1, dl.fade.size, dl.fade.ab
	}
	q_fine := q_coarse
	q_fine.a = col[3] * fa
	w := dl.count
	cap := dl.cap
	quads := dl.quads
	cam_x, cam_y := c.cam.x, c.cam.y
	vp_x, vp_y := fr.vp.x, fr.vp.y
	half_d := d * 0.5
	for iy in iy0 ..= iy1 {
		sy := vp_y + (f32(iy) * step - cam_y) * z - half_d
		if has_clip && (sy + d < cl.y || sy > cl_y1) do continue
		y_even := (iy & 1) == 0
		for ix in ix0 ..= ix1 {
			if w >= cap {
				dl.count = w
				return
			}
			sx := vp_x + (f32(ix) * step - cam_x) * z - half_d
			if has_clip && (sx + d < cl.x || sx > cl_x1) do continue
			q := (all_coarse || (y_even && (ix & 1) == 0)) ? q_coarse : q_fine
			q.x, q.y = sx, sy
			quads[w] = q
			w += 1
		}
	}
	dl.count = w
}

// Everything under the session you are in: the dots, the islands' names, every other tile.
canvas_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, fr: Canvas_Frame, blocked: bool) {
	c := &g_canvas
	c.fr = fr
	if ag := diri_os_atlas_gen(); ag != c.atlas_gen {
		c.atlas_gen = ag
		canvas_label_cache_reset(c)
		c.comp_key = 0
		clear(&c.comp_quads)
	}
	canvas_layout_ensure(app, fr.vp)
	old := clip_push(dl, fr.area)
	defer dl.clip = old
	z := c.cam.z
	keep := canvas_keep(z)
	sm := size_metrics(app.size_tier)
	tfp := theme_fp(th)
	ta := canvas_text_alpha(z, sm.body_pt)
	c.probe.seen = false
	c.probe.has_content = false
	c.probe.has_label = false

	// The live tile: the session drawn by its own code. One that just became it crossfades.
	if c.live_agent != i32(app.active_agent) {
		if app.active_agent >= 0 && app.active_agent < app.agent_count && mini_find(id_hash(agent_id(&app.agents[app.active_agent]))) >= 0 do c.xfade = 1
		c.live_agent = i32(app.active_agent)
	}
	c.live_tile = i32(canvas_tile_of(app.active_agent))

	// Precompute screen rects, visibility, and status once for both canvas_draw and canvas_draw_over.
	for i in 0 ..< c.n {
		t := &c.tiles[i]
		sr := canvas_rect_w2s(c.cam, fr.vp, t.r)
		t.sr = sr
		t.vis = tile_visible(sr, fr.area)
		ai := int(t.agent)
		if t.vis && ai >= 0 && ai < app.agent_count {
			t.st = resolve_agent_status(&app.agents[ai])
		} else {
			t.st = .Idle
		}
	}
	c.vis_frame_no = c.frame_no

	p_th := blades_panel_theme(th) // skin_blades.odin: names, dots and links stand on the panel itself
	if keep > 0.001 do canvas_draw_dots(dl, &p_th, fr, keep)
	if keep > 0.001 do canvas_links_draw(dl, app, &p_th, fr, keep) // canvas_links.odin: under the tiles
	if keep > 0.001 {
		for ii in 0 ..< c.ni {
			r, pt := isle_name_rect(app, ii)
			if r.x > fr.area.x + fr.area.w || r.x + r.w < fr.area.x || r.y > fr.area.y + fr.area.h || r.y + r.h < fr.area.y do continue
			is := &c.islands[ii]
			name := is.group >= 0 ? group_label(&app.groups[is.group], app.locale) : tr(app.locale, .No_Project)
			canvas_draw_island_name_cached(dl, is, name, app.locale, r.x, r.y + pt * 1.05, pt, with_alpha(p_th.text_secondary, keep))
			if is.collapsed { // how many sessions it holds, after its name
				buf: [16]u8
				cnt := fmt.bprintf(buf[:], "%d", is.count)
				canvas_text_scaled(dl, cnt, r.x + r.w + pt * 0.5, r.y + pt * 1.05, pt, with_alpha(p_th.text_muted, keep), .Regular)
			}
		}
	}
	bands: [MAX_AGENTS]Canvas_Band
	canvas_tile_bands(app, bands[:])
	for band in Canvas_Band {
		for i in 0 ..< c.n do if i32(i) != c.live_tile && bands[i] == band do canvas_draw_tile_body(dl, app, th, sm, i, fr, 1, tfp, ta, keep)
	}
	// Tiles of sessions that just left, fading where they were.
	for gi in 0 ..< c.nghost {
		g := &c.ghosts[gi]
		sr := canvas_rect_w2s(c.cam, fr.vp, g.r)
		if !tile_visible(sr, fr.area) do continue
		a := canvas_ease(g.t)
		draw_rect(dl, sr, with_alpha(surface_color(th, 1), a), 14 * c.cam.z, with_alpha(th.border, a), 1)
		if mi := mini_find(g.id); mi >= 0 {
			m := &c.minis[mi]
			mini_emit_layer(dl, m, fr.vp, sr, fr.area, a, ta)
			if ta < 0.999 do mini_emit(dl, m.bars[:], fr.vp, sr, fr.area, a * (1 - ta))
		}
	}
}

@(private = "file")
tile_visible :: proc(sr: Rect, area: Rect) -> bool {
	return !(sr.x > area.x + area.w || sr.x + sr.w < area.x || sr.y - CANVAS_LABEL_ROOM > area.y + area.h || sr.y + sr.h < area.y)
}

// A tile that is not the live session: the sheet's surface at scale, and its miniature on it.
@(private = "file")
canvas_draw_tile_body :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, i: int, fr: Canvas_Frame, alpha: f32, tfp: u64, ta: f32, keep: f32) {
	c := &g_canvas
	t := &c.tiles[i]
	ai := int(t.agent)
	if ai < 0 || ai >= app.agent_count do return
	has_vis := c.vis_frame_no == c.frame_no
	sr := has_vis ? t.sr : canvas_rect_w2s(c.cam, fr.vp, t.r)
	if has_vis ? !t.vis : !tile_visible(sr, fr.area) do return
	st := has_vis ? t.st : resolve_agent_status(&app.agents[ai])
	// A working card's border is its dots (state_edge.odin), so the line steps aside for them.
	edge := thread_status_animates(st) ? alpha * (1 - keep) : alpha
	draw_rect(dl, sr, with_alpha(surface_color(th, 1), alpha), 14 * c.cam.z, with_alpha(th.border, edge), 1)
	_ = canvas_draw_mini(dl, app, th, sm, ai, sr, alpha, fr, i, tfp, ta)
}

// Over everything, the live session included: a miniature still fading out over the session that
// replaced it, the waiting tint and edge, the hovered and chosen tiles, and every tile's name.
canvas_draw_over :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, blocked: bool) {
	c := &g_canvas
	fr := c.fr
	old := clip_push(dl, fr.area)
	defer dl.clip = old
	z := c.cam.z
	keep := canvas_keep(z)
	sm := size_metrics(app.size_tier)
	if c.xfade > 0.001 && c.live_tile >= 0 {
		canvas_draw_tile_body(dl, app, th, sm, int(c.live_tile), fr, canvas_ease(c.xfade), theme_fp(th), canvas_text_alpha(z, sm.body_pt), keep)
	}
	mx, my := app.mouse_x, app.mouse_y
	hov := -1
	if !blocked && !pointer_moves() && rect_contains(fr.area, mx, my) do hov = tile_at(mx, my)
	sel := sel_tile(app)
	nsel := canvas_sel_count(app)
	far := 1 - smooth01((z - 0.1) / 0.2) // the waiting tint is for spotting from afar
	radius := 14 * z
	has_vis := c.vis_frame_no == c.frame_no
	for i in 0 ..< c.n {
		t := &c.tiles[i]
		ai := int(t.agent)
		if ai < 0 || ai >= app.agent_count do continue
		sr := has_vis ? t.sr : canvas_rect_w2s(c.cam, fr.vp, t.r)
		if ai == int(c.probe.agent) {
			c.probe.seen = true
			c.probe.tile = sr
		}
		if has_vis ? !t.vis : !tile_visible(sr, fr.area) do continue
		a := &app.agents[ai]
		st := has_vis ? t.st : resolve_agent_status(a)
		// Tracing a lineage: tiles outside it step back (canvas_links.odin).
		dim := canvas_links_tile_dim(i)
		if dim > 0.001 && keep > 0.001 {
			bg := th.surfaces[0]
			draw_rect(dl, sr, Color{bg[0], bg[1], bg[2], 0.62 * dim * keep}, radius)
		}
		if keep > 0.001 {
			// state_edge.odin: needs you breathes, done keeps a still ring (after one run along it),
			// working is a dotted border with marching lights. Same language as the sidebar.
			if is_waiting(st) {
				if far > 0.001 do draw_rect(dl, sr, with_alpha(th.status_waiting, 0.16 * far * keep), radius)
				breath_card(dl, sr, radius, ca_mark_key_for(agent_id(a)), th, keep)
			} else if thread_status_animates(st) {
				state_edge_working(dl, sr, radius, th, keep, faint = st == .Connecting)
			} else if i == hov {
				draw_rect(dl, sr, {}, radius, with_alpha(th.border_strong, keep), 1)
			}
			if st == .Completed do state_edge_done(dl, sr, radius, ai, th, keep)
			if (i == sel && nsel == 0) || canvas_tile_marked(app, i) {
				o: f32 = 4
				draw_rect(dl, Rect{sr.x - o, sr.y - o, sr.w + o * 2, sr.h + o * 2}, {}, radius + o, with_alpha(th.focus_ring, keep), 2)
			}
		}
		// The name above the tile: a readable size at any zoom, cut to the tile's width.
		la := smooth01((sr.w - 50) / 40) * keep * (1 - 0.6 * dim) // gone before names outgrow the gap between rows
		cy := sr.y - 12
		if ai == int(c.probe.agent) do c.probe.label_x, c.probe.label_y, c.probe.has_label = sr.x + 19, cy, true
		if la < 0.004 do continue
		p_th := blades_panel_theme(th) // skin_blades.odin
		draw_status_or_kind(dl, app, ai, st, sr.x + 6, cy, &p_th, with_alpha(p_th.text_muted, la))
		name := agent_title(a, app.locale)
		canvas_draw_tile_label_cached(dl, t, name, app.locale, sr.x + 19, cy, sr.w - 19, with_alpha(i == sel ? p_th.text : p_th.text_secondary, la))
	}
	canvas_draw_lasso(dl, th) // canvas_menu.odin
}

// Moves what the session drew this frame (quads q0..) from the sheet onto its tile: scaled, its
// small text turned into lines, clipped to the plane. At zoom 1 nothing changes at all.
canvas_place_live :: proc(dl: ^Draw_List, q0: i32, app: ^App_State) {
	c := &g_canvas
	t := int(c.live_tile)
	if t < 0 || t >= c.n {
		gone := make([]i32, max(0, int(dl.count - q0)), context.temp_allocator)
		slice.fill(gone, -1)
		ca_marks_moved(dl, q0, gone, {}, {}, 1) // ca_marks.odin: their quads are gone too
		dl.count = q0
		return
	}
	fr := c.fr
	vp := fr.vp
	sr := canvas_rect_w2s(c.cam, vp, c.tiles[t].r)
	s := sr.w / vp.w
	sm := size_metrics(app.size_tier)
	ta := canvas_text_alpha(c.cam.z, sm.body_pt)
	if abs(s - 1) < 1e-4 && abs(sr.x - vp.x) < 0.01 && abs(sr.y - vp.y) < 0.01 && ta >= 0.999 {
		probe_content(dl.quads[q0:dl.count], vp, vp, 1, int(c.tiles[t].agent))
		return // the session itself
	}
	composer_blur_frame_begin() // transformed tile: drop screen-space composer blur strips
	src := dl.quads[q0:dl.count]
	bars := make([dynamic]Quad, 0, ta < 0.999 ? len(src) / 4 + 16 : 0, context.temp_allocator)
	if ta < 0.999 do canvas_lines_from_glyphs(src, &bars, true)
	probe_content(src, vp, sr, s, int(c.tiles[t].agent))
	box := fr.area
	// Where each quad went, for the loaders Core Animation runs (ca_marks.odin): -1 when dropped.
	new_of := make([]i32, len(src), context.temp_allocator)
	w := q0
	for i in q0 ..< dl.count {
		new_of[i - q0] = -1
		q := dl.quads[i]
		if is_glyph(&q) {
			if ta < 0.001 do continue
			q.a *= ta
		}
		if !place_quad(&q, vp, sr, s, box) do continue
		dl.quads[w] = q
		new_of[i - q0] = w
		w += 1
	}
	dl.count = w
	ca_marks_moved(dl, q0, new_of, vp, sr, s)
	for b in bars {
		if dl.count >= dl.cap do break
		q := b
		q.a *= 1 - ta
		if !place_quad(&q, vp, sr, s, box) do continue
		dl.quads[dl.count] = q
		dl.count += 1
	}
}

// One quad from sheet `vp` (absolute) onto screen rect `sr` at scale `s`, clipped to `box`.
@(private = "file")
place_quad :: proc(q: ^Quad, vp, sr: Rect, s: f32, box: Rect) -> bool {
	q.x = sr.x + (q.x - vp.x) * s
	q.y = sr.y + (q.y - vp.y) * s
	q.w *= s
	q.h *= s
	q.corner_radius *= s
	q.border_width *= s
	q.shadow_blur *= s
	cl := box
	if q.clip_w > 0 && q.clip_h > 0 {
		cl = rect_isect(Rect{sr.x + (q.clip_x - vp.x) * s, sr.y + (q.clip_y - vp.y) * s, q.clip_w * s, q.clip_h * s}, box)
		if cl.w <= 0 || cl.h <= 0 do return false
	}
	if q.kind != 2 && (q.x > cl.x + cl.w || q.x + q.w < cl.x || q.y > cl.y + cl.h || q.y + q.h < cl.y) do return false
	q.clip_x, q.clip_y, q.clip_w, q.clip_h = cl.x, cl.y, cl.w, cl.h
	if q.fade_size > 0 {
		q.fade_y0 = sr.y + (q.fade_y0 - vp.y) * s
		q.fade_y1 = sr.y + (q.fade_y1 - vp.y) * s
		q.fade_size *= s
	}
	return true
}

// Tests: where the first piece of a tile's content (not its surface, not text) landed on screen.
@(private = "file")
probe_content :: proc(src: []Quad, vp, sr: Rect, s: f32, ai: int) {
	c := &g_canvas
	if ai != int(c.probe.agent) || c.probe.has_content do return
	for &q in src {
		if is_glyph(&q) || q.kind == 2 || q.w * q.h > vp.w * vp.h * 0.25 || q.w < 2 do continue
		c.probe.content_x = sr.x + (q.x - vp.x) * s
		c.probe.content_y = sr.y + (q.y - vp.y) * s
		c.probe.has_content = true
		return
	}
}

// ── Miniatures ───────────────────────────────────────────────────────────────

@(private = "file")
theme_fp :: proc(th: ^Theme) -> u64 {
	@(static) last: u64
	if th.mixed && last != 0 do return last // miniatures wait for the theme it is going to
	h := u64(th.dark ? 1 : 2)
	for k in 0 ..< 4 {
		h = fnv1(h, u64(transmute(u32)th.surfaces[1][k]))
		h = fnv1(h, u64(transmute(u32)th.text[k]))
	}
	last = h
	return h
}

@(private = "file")
tile_store_thread :: proc(app: ^App_State, tile_idx: int, ai: int) -> ^Store_Thread {
	if !app.client.has_state do return nil
	c := &g_canvas
	threads := app.client.state.threads[:]
	if tile_idx < 0 || tile_idx >= c.n {
		return app_store_thread_for_agent(app, ai)
	}
	if c.roster_ver != app.client.roster_version || c.threads_len != len(threads) {
		c.roster_ver = app.client.roster_version
		c.threads_len = len(threads)
		for k in 0 ..< c.n do c.tiles[k].store_thread_idx = -1
	}
	t := &c.tiles[tile_idx]
	id := agent_id(&app.agents[ai])
	idx := int(t.store_thread_idx)
	if idx >= 0 && idx < len(threads) && threads[idx].id == id do return &threads[idx]
	if idx == -2 do return nil
	found := store_find_thread(&app.client.state, id)
	t.store_thread_idx = found >= 0 ? i32(found) : -2
	return found >= 0 ? &threads[found] : nil
}

// What a miniature shows, as a number: when it changes, the miniature is drawn again.
@(private = "file")
mini_key :: proc(app: ^App_State, tfp: u64, sm: Size_Metrics, ai: int, vp: Rect, live: ^Store_Thread) -> u64 {
	a := &app.agents[ai]
	h := tfp
	h = fnv1(h, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	h = fnv1(h, u64(transmute(u32)sm.body_pt) << 32 | u64(transmute(u32)g_term_font_pt))
	h = fnv1(h, u64(g_term_font_gen) | u64(diri_os_atlas_gen()) << 32)
	h = fnv1(h, u64(row_kind(a)) << 8 | u64(i64(a.group) + 1) << 16)
	h = fnv1(h, id_hash(agent_title(a, app.locale)))
	h = fnv1(h, xm_on() ? 1 : 0) // its mentions' hats (christmas.odin)
	switch row_kind(a) {
	case .Chat:
		if live != nil {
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
	case .Note, .Browser, .Phone, .Diff, .Plugin:
	}
	return h | 1
}

@(private = "file")
mini_find :: proc(id: u64) -> int {
	for &m, i in g_canvas.minis do if m.id == id do return i
	return -1
}

@(private = "file")
tile_mini_find :: proc(tile_idx: int, id: u64) -> int {
	c := &g_canvas
	if tile_idx >= 0 && tile_idx < c.n {
		slot := int(c.tiles[tile_idx].mini_slot)
		if slot >= 0 && slot < len(c.minis) && c.minis[slot].id == id do return slot
	}
	mi := mini_find(id)
	if tile_idx >= 0 && tile_idx < c.n do c.tiles[tile_idx].mini_slot = i32(mi)
	return mi
}

@(private = "file")
mini_drop :: proc(i: int) {
	c := &g_canvas
	m := &c.minis[i]
	c.mini_quads -= len(m.quads) + len(m.bars)
	delete(m.quads)
	delete(m.base_quads)
	delete(m.bars)
	unordered_remove(&c.minis, i)
}

// Drops the least recently shown miniatures until `need` more quads fit.
@(private = "file")
mini_make_room :: proc(need: int) {
	c := &g_canvas
	for c.mini_quads + need > CANVAS_CACHE_QUADS && len(c.minis) > 0 {
		old := 0
		for &m, i in c.minis do if m.used < c.minis[old].used do old = i
		mini_drop(old)
	}
}

// Glyph runs on one line become one rounded bar in their colour: text too small to read keeps its
// shape and colour for a hundredth of the quads. `only_bars` leaves out everything that is not text.
canvas_lines_from_glyphs :: proc(src: []Quad, dst: ^[dynamic]Quad, only_bars := false) {
	open := -1 // index in dst of the bar being extended
	for &q in src {
		if q.kind < 0.5 || q.kind > 1.5 {
			if !only_bars do append(dst, q)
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
	for &b in dst[:] do if b.kind == 0 && b.w < 1 do b.w = 1
}

// Appends the cached sheet-relative quads of a miniature into `dl`, scaled from the sheet to `sr`,
// with alpha multiplied by `ga`.
@(private = "file")
mini_emit :: proc(dl: ^Draw_List, quads: []Quad, vp, sr, area: Rect, ga: f32) {
	if len(quads) == 0 || ga < 0.002 do return
	s := sr.w / vp.w
	box := rect_isect(sr, area)
	if box.w <= 0 || box.h <= 0 do return
	box_x0, box_y0 := box.x, box.y
	box_x1, box_y1 := box.x + box.w, box.y + box.h
	sr_x, sr_y := sr.x, sr.y
	scale_alpha := ga < 0.9999
	w := dl.count
	cap := dl.cap
	dst := dl.quads
	for &q in quads {
		if w >= cap do break
		qx := sr_x + q.x * s
		qy := sr_y + q.y * s
		qw := q.w * s
		qh := q.h * s
		cl_x0, cl_y0, cl_x1, cl_y1 := box_x0, box_y0, box_x1, box_y1
		if q.clip_w > 0 && q.clip_h > 0 {
			cx0 := sr_x + q.clip_x * s
			cy0 := sr_y + q.clip_y * s
			cx1 := cx0 + q.clip_w * s
			cy1 := cy0 + q.clip_h * s
			if cx0 > cl_x0 do cl_x0 = cx0
			if cy0 > cl_y0 do cl_y0 = cy0
			if cx1 < cl_x1 do cl_x1 = cx1
			if cy1 < cl_y1 do cl_y1 = cy1
			if cl_x1 <= cl_x0 || cl_y1 <= cl_y0 do continue
		}
		if q.kind != 2 && (qx > cl_x1 || qx + qw < cl_x0 || qy > cl_y1 || qy + qh < cl_y0) do continue
		o := &dst[w]
		o^ = q
		o.x, o.y, o.w, o.h = qx, qy, qw, qh
		o.corner_radius *= s
		o.border_width *= s
		o.shadow_blur *= s
		o.clip_x, o.clip_y, o.clip_w, o.clip_h = cl_x0, cl_y0, cl_x1 - cl_x0, cl_y1 - cl_y0
		if o.fade_size > 0 {
			o.fade_y0 = sr_y + o.fade_y0 * s
			o.fade_y1 = sr_y + o.fade_y1 * s
			o.fade_size *= s
		}
		if scale_alpha {
			o.a *= ga
			o.border_a *= ga
		}
		w += 1
	}
	dl.count = w
}

// Emits a miniature's content quads in exact painter's order when glyphs are visible,
// or emits only `base_quads` in O(1) at far zoom when glyphs are faded out (`alpha * ta < 0.002`).
@(private = "file")
mini_emit_layer :: proc(dl: ^Draw_List, m: ^Canvas_Mini, vp, sr, area: Rect, alpha, ta: f32) {
	if !m.glyphs {
		mini_emit(dl, m.quads[:], vp, sr, area, alpha)
		return
	}
	if alpha * ta < 0.002 {
		mini_emit(dl, m.base_quads[:], vp, sr, area, alpha)
		return
	}
	if len(m.quads) == 0 || alpha < 0.002 do return
	s := sr.w / vp.w
	box := rect_isect(sr, area)
	if box.w <= 0 || box.h <= 0 do return
	box_x0, box_y0 := box.x, box.y
	box_x1, box_y1 := box.x + box.w, box.y + box.h
	sr_x, sr_y := sr.x, sr.y
	ga_text := alpha * ta
	scale_non := alpha < 0.9999
	scale_txt := ga_text < 0.9999
	w := dl.count
	cap := dl.cap
	dst := dl.quads
	for &q in m.quads {
		if w >= cap do break
		qx := sr_x + q.x * s
		qy := sr_y + q.y * s
		qw := q.w * s
		qh := q.h * s
		cl_x0, cl_y0, cl_x1, cl_y1 := box_x0, box_y0, box_x1, box_y1
		if q.clip_w > 0 && q.clip_h > 0 {
			cx0 := sr_x + q.clip_x * s
			cy0 := sr_y + q.clip_y * s
			cx1 := cx0 + q.clip_w * s
			cy1 := cy0 + q.clip_h * s
			if cx0 > cl_x0 do cl_x0 = cx0
			if cy0 > cl_y0 do cl_y0 = cy0
			if cx1 < cl_x1 do cl_x1 = cx1
			if cy1 < cl_y1 do cl_y1 = cy1
			if cl_x1 <= cl_x0 || cl_y1 <= cl_y0 do continue
		}
		if q.kind != 2 && (qx > cl_x1 || qx + qw < cl_x0 || qy > cl_y1 || qy + qh < cl_y0) do continue
		o := &dst[w]
		o^ = q
		o.x, o.y, o.w, o.h = qx, qy, qw, qh
		o.corner_radius *= s
		o.border_width *= s
		o.shadow_blur *= s
		o.clip_x, o.clip_y, o.clip_w, o.clip_h = cl_x0, cl_y0, cl_x1 - cl_x0, cl_y1 - cl_y0
		if o.fade_size > 0 {
			o.fade_y0 = sr_y + o.fade_y0 * s
			o.fade_y1 = sr_y + o.fade_y1 * s
			o.fade_size *= s
		}
		if is_glyph(&q) {
			if scale_txt {
				o.a *= ga_text
				o.border_a *= ga_text
			}
		} else if scale_non {
			o.a *= alpha
			o.border_a *= alpha
		}
		w += 1
	}
	dl.count = w
}

canvas_draw_mini :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, sr: Rect, alpha: f32, fr: Canvas_Frame, tile_idx := -1, tfp_in: u64 = 0, ta_in: f32 = -1) -> bool {
	c := &g_canvas
	vp := fr.vp
	ta := ta_in >= 0 ? ta_in : canvas_text_alpha(c.cam.z, sm.body_pt)
	need_glyphs := ta > 0.001
	id := (tile_idx >= 0 && tile_idx < c.n) ? c.tile_ids[tile_idx] : id_hash(agent_id(&app.agents[ai]))
	tfp := tfp_in != 0 ? tfp_in : theme_fp(th)
	live := row_kind(&app.agents[ai]) == .Chat ? tile_store_thread(app, tile_idx, ai) : nil
	key := mini_key(app, tfp, sm, ai, vp, live)
	mi := tile_mini_find(tile_idx, id)
	img_gen := diri_os_image_gen()
	if mi < 0 || c.minis[mi].key != key || (need_glyphs && !c.minis[mi].glyphs) || (c.minis[mi].waiting && c.minis[mi].img_gen != img_gen) {
		if c.scratch == nil do c.scratch = make([]Quad, CANVAS_SCRATCH)
		sdl := Draw_List{quads = raw_data(c.scratch), cap = i32(len(c.scratch)), clip = vp}
		waits := g_words_img_waits + g_att_img_waits
		mini_build(&sdl, app, th, sm, ai, fr, live, tfp)
		waiting := g_words_img_waits + g_att_img_waits != waits
		src := c.scratch[:sdl.count]
		if mi >= 0 do mini_drop(mi)
		quads := make([dynamic]Quad, 0, need_glyphs ? len(src) : min(len(src), 64))
		base_quads: [dynamic]Quad
		if need_glyphs do base_quads = make([dynamic]Quad, 0, min(len(src), 64))
		bars := make([dynamic]Quad, 0, len(src) / 6 + 16)
		open := -1
		vp_x, vp_y := vp.x, vp.y
		for &sq in src {
			q := sq
			q.x -= vp_x
			q.y -= vp_y
			if q.clip_w > 0 {
				q.clip_x -= vp_x
				q.clip_y -= vp_y
				if q.clip_x == 0 && q.clip_y == 0 && q.clip_w == vp.w && q.clip_h == vp.h {
					q.clip_w, q.clip_h = 0, 0
				}
			}
			if q.fade_size > 0 {
				q.fade_y0 -= vp_y
				q.fade_y1 -= vp_y
			}
			if !is_glyph(&q) {
				append(&quads, q)
				if need_glyphs do append(&base_quads, q)
				open = -1
				continue
			}
			if need_glyphs do append(&quads, q)
			cy := q.y + q.h * 0.5
			if open >= 0 {
				b := &bars[open]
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
			append(&bars, bar)
			open = len(bars) - 1
		}
		for &b in bars do if b.w < 1 do b.w = 1
		total_q := len(quads) + len(bars)
		mini_make_room(total_q)
		append(&c.minis, Canvas_Mini{key = key, id = id, glyphs = need_glyphs, waiting = waiting, img_gen = img_gen, quads = quads, base_quads = base_quads, bars = bars})
		c.mini_quads += total_q
		mi = len(c.minis) - 1
		if tile_idx >= 0 && tile_idx < c.n do c.tiles[tile_idx].mini_slot = i32(mi)
		c.stat_built += 1
	} else {
		c.stat_reused += 1
	}
	m := &c.minis[mi]
	m.used = c.frame_no
	if dl.cap - dl.count < i32(len(m.quads) + len(m.bars)) + CANVAS_FRAME_RESERVE do return false
	s := sr.w / vp.w
	if ai == int(c.probe.agent) do probe_content(m.glyphs ? m.base_quads[:] : m.quads[:], Rect{0, 0, vp.w, vp.h}, sr, s, ai)
	mini_emit_layer(dl, m, vp, sr, fr.area, alpha, ta)
	if ta < 0.999 do mini_emit(dl, m.bars[:], vp, sr, fr.area, alpha * (1 - ta))
	return true
}

// Draws session `ai` as it looks in the sheet `fr.vp`, without its controls.
@(private = "file")
mini_build :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, ai: int, fr: Canvas_Frame, live: ^Store_Thread, tfp: u64) {
	vp := fr.vp
	a := &app.agents[ai]
	hdr_y := vp.y + fr.hdr_cy
	x := vp.x + fr.bc_x // where the session's breadcrumb starts (main.odin's header)
	if fr.tog_x >= 0 && fr.tog_x + 28 <= vp.w do draw_sidebar_icon(dl, vp.x + fr.tog_x + 14, vp.y + fr.tog_y + 14, blades_panel_theme(th).text_muted, app.sidebar_side == .Right) // the toggle over the sheet
	draw_kind_icon(dl, app, ai, x + 7, hdr_y, th, th.text) // toolbar.odin: every header leads with its mark
	x += TOOLBAR_MARK_W
	m := bc_metrics(app.size_tier)
	steps: [BC_MAX_STEPS]Bc_Crumb
	text_ws: [BC_MAX_STEPS]f32
	n := bc_build_steps(app, ai, &steps, &text_ws, m, !app.sidebar_open)
	lay: Bc_Layout
	bc_layout(steps[:n], text_ws[:n], x, vp.y, fr.hdr_h, max(0, vp.x + vp.w - 60 - x), m, &lay)
	for i in 0 ..< lay.n do bc_draw_crumb(dl, &lay.crumbs[i], m, th, 0, false)

	body := Rect{vp.x, vp.y + fr.hdr_h + 1, vp.w, max(0, vp.h - fr.hdr_h - 1)}
	switch row_kind(a) {
	case .Chat:
		mini_chat(dl, app, th, sm, live, vp, body, tfp)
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
		page_th := skin_page_theme(th) // skin_blades.odin
		if page_th.surfaces[1] != th.surfaces[1] do draw_rect(dl, body, surface_color(&page_th, 1))
		_ = draw_terminal_pane(dl, ts, gv, false, &page_th, app.elapsed_sec)
		g_term_draw_keep_size = false
		dl.clip = old
	case .Note, .Browser, .Phone, .Diff, .Plugin:
	}
}

@(private = "file")
Mini_Msg_Info :: struct {
	mi:     int,
	att_h:  f32,
	bh:     f32,
	lh:     f32,
	used_w: f32,
	head:   Reply_Head,
	spec:   Model_Spec,
	sh:     f32,
	r_ends: bool,
}

// One message as the session draws it (main.odin's chat loop, with the same helpers), without its
// hover controls. `dl` nil measures (filling `info` when provided); `dl` non-nil draws reusing `info`.
mini_msg :: proc(dl: ^Draw_List, live: ^Store_Thread, mi: int, col_x, col_w, inset, y: f32, sm: Size_Metrics, th: ^Theme, loc: Locale, info: ^Mini_Msg_Info = nil) -> f32 {
	m := &live.messages[mi]
	streaming := live.running && mi == len(live.messages) - 1
	if m.from_user {
		max_bw := user_bubble_max_w(col_w)
		att_h, bh, lh, used_w: f32
		if dl != nil && info != nil {
			att_h, bh, lh, used_w = info.att_h, info.bh, info.lh, info.used_w
		} else {
			att_h, bh, lh, used_w = chat_user_block_h(m, col_w, sm.body_pt)
			if info != nil do info.att_h, info.bh, info.lh, info.used_w = att_h, bh, lh, used_w
		}
		if dl != nil do _ = draw_user_attachments(dl, m.attachments[:], col_x + col_w, y, max_bw, th, 0, user_msg_ref_mask(m), user_msg_quote_mask(m))
		if dl != nil && bh > 0 {
			bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw) // msg_header.odin
			br := Rect{col_x + col_w - bw, y + att_h, bw, bh}
			draw_surface(dl, br, 2, USER_BUBBLE_R, th, 0)
			disp, wrap_w := user_msg_display_text(m), max(60.0, max_bw - 28.0)
			user_bubble_draw_content(dl, br, m.text, disp, m.attachments[:], 0, br.x + text_dx, br.y + 9, wrap_w, sm.body_pt, lh, user_fold(disp, wrap_w, sm.body_pt, lh, m.user_open, m.fold), th) // user_fold.odin
		}
		return att_h + bh + USER_TURN_GAP
	}
	p_th := blades_panel_theme(th) // skin_blades.odin: a reply stands on the panel itself
	th := &p_th
	rx, rw := col_x + inset, col_w - inset
	head: Reply_Head
	spec: Model_Spec
	if dl != nil && info != nil {
		head, spec = info.head, info.spec
	} else {
		head = reply_head_kind(live.messages[:], mi, live.model_id)
		spec = model_spec_by_id(len(m.model_id) > 0 ? m.model_id : live.model_id)
		if info != nil do info.head, info.spec = head, spec
	}
	cy := y
	if dl != nil {
		cy = draw_reply_head(dl, head, cy, col_x, col_w, spec.label, loc, th)
		if head != .Continue do draw_reply_logo(dl, spec, 0, rx, head == .Named ? cy - REPLY_NAME_H : cy, th, true)
	} else {
		cy += reply_head_h(head)
	}
	cy += reply_content_pad(m, len(m.steps) > 0)
	if len(m.steps) > 0 {
		wa := Work_Log_Args{worked_secs = m.worked_secs, running = streaming, show_loader = head == .Continue, locale = loc, still = true, head = turn_pages_head_words(m, loc)}
		sh: f32
		if dl != nil && info != nil {
			sh = info.sh
		} else {
			sh, _, _ = measure_work_log(m.steps[:], m.step_meta[:], rw, wa, g_app.size_tier, nil)
			if info != nil do info.sh = sh
		}
		if dl != nil do _ = draw_work_log(dl, Rect{rx, cy, rw, sh}, m.steps[:], m.step_meta[:], wa, nil, 0, 0, th, g_app.size_tier, -1e6, -1e6, true) // work_log.odin
		cy += sh + 10.0
	}
	if len(m.steps) == 0 do cy += turn_stopped_line(dl, m, rx, cy, rw, th, loc) // turn_pages.odin
	if len(m.text) > 0 && m.text != STEERED_TEXT && m.text != TURN_STOPPED_TEXT {
		cy += words_layout_or_draw_metal(dl, m.text, streaming, rx, cy, rw, sm, th, false, "", "", -1e6, -1e6, true) + 8.0
	}
	r_ends: bool
	if dl != nil && info != nil {
		r_ends = info.r_ends
	} else {
		r_ends = reply_run_ends(live.messages[:], mi, live.id, live.model_id, -1)
		if info != nil do info.r_ends = r_ends
	}
	cy += reply_meta_h(streaming || !r_ends)
	return cy - y
}

@(private = "file")
g_mini_field: Text_Field // always empty: a miniature's composer has nothing typed

// A chat as its session shows it: the column, the end of the conversation, the composer.
@(private = "file")
mini_chat :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sm: Size_Metrics, live: ^Store_Thread, vp, body: Rect, tfp: u64) {
	col_x, col_w, inset := chat_column_rect(vp, false)
	field := &g_mini_field
	comp_h := composer_desired_height(field, col_w, false, 0)
	comp := Rect{col_x, vp.y + vp.h - comp_h - 18.0, col_w, comp_h}
	spec := model_spec_by_id(live != nil ? live.model_id : "")
	// Cache the empty miniature composer + footer quads across tiles with identical composer state.
	c := &g_canvas
	live_running := live != nil && live.running
	ck := tfp
	ck = fnv1(ck, u64(diri_os_atlas_gen()))
	ck = fnv1(ck, u64(transmute(u32)vp.x) << 32 | u64(transmute(u32)vp.y))
	ck = fnv1(ck, u64(transmute(u32)vp.w) << 32 | u64(transmute(u32)vp.h))
	ck = fnv1(ck, u64(transmute(u32)col_x) << 32 | u64(transmute(u32)col_w))
	ck = fnv1(ck, u64(app.size_tier) << 16 | u64(app.locale) << 8 | (live_running ? 1 : 0))
	ck = fnv1(ck, id_hash(spec.id))
	ck = fnv1(ck, id_hash(spec.label))
	chip := model_chip(spec)
	chip.level = mln_level_in(live, spec)
	_, levels := mln_steps(spec)
	ck = fnv1(ck, u64(levels) << 8 | u64(chip.level)) // its level stands beside it (model_line.odin)
	_, perm_lbl := perm_ui_label(app, live, spec.provider)
	ck = fnv1(ck, id_hash(perm_lbl))
	ck = fnv1(ck, u64(transmute(u32)ctx_meter_w(live)))
	chip_full, chip_short, chip_armed, chip_ok := sched_chip_texts(app)
	if chip_ok {
		ck = fnv1(ck, id_hash(chip_full))
		ck = fnv1(ck, id_hash(chip_short))
		ck = fnv1(ck, chip_armed ? 1 : 0)
	}
	ck = fnv1(ck, u64(transmute(u32)prompt_stash_footer_w(app)))
	ck = fnv1(ck, u64(app.voice.stt_phase) << 4 | u64(app.voice.tts_phase))
	ck = fnv1(ck, u64(spec.provider))
	if live != nil {
		ck = fnv1(ck, u64(live.ctx_used_tokens) ~ (u64(live.ctx_window_tokens) << 32))
	}
	ck |= 1
	can_cache_comp := app.voice.stt_phase == .Idle
	if can_cache_comp && c.comp_key == ck && len(c.comp_quads) > 0 && dl.cap - dl.count >= i32(len(c.comp_quads)) {
		copy(dl.quads[dl.count:dl.cap], c.comp_quads[:])
		dl.count += i32(len(c.comp_quads))
	} else {
		q0 := dl.count
		ime: [4]f32
		// Drawn focused, as the session's own composer is once you are in it; no caret.
		voice_hit: Composer_Voice_Hit
		caret_was := g_caret_hidden
		g_caret_hidden = true
		_, _, mode_r, _ := draw_ff_input_message(dl, comp, field, tr(app.locale, .Reply_Placeholder), model_trigger_label(spec, live), spec.logo_id, live_running, true, false, 1, th, app.size_tier, -1e6, -1e6, true, &ime, nil, nil, &app.voice, &voice_hit, chip = chip)
		g_caret_hidden = caret_was
		// The footer notes where its controls are, for clicks; a miniature's aren't clickable.
		chip_r, chip_x_r, ctrl_r, meter := g_sched_ui.chip_r, g_sched_ui.chip_x_r, g_perm_ui.ctrl_r, g_ctx_meter
		composer_footer_draw(dl, app, mode_r, comp, live, false, spec.provider, th, -1e6, -1e6, true)
		g_sched_ui.chip_r, g_sched_ui.chip_x_r, g_perm_ui.ctrl_r, g_ctx_meter = chip_r, chip_x_r, ctrl_r, meter
		if can_cache_comp {
			if c.comp_quads == nil do c.comp_quads = make([dynamic]Quad, 0, int(dl.count - q0), runtime.heap_allocator())
			clear(&c.comp_quads)
			append(&c.comp_quads, ..dl.quads[q0:dl.count])
			c.comp_key = ck
		}
	}
	if live == nil do return
	area := Rect{body.x, body.y, body.w, max(0, comp.y - 12 - body.y)}
	old := clip_push(dl, area)
	defer dl.clip = old
	// From the newest message up until the view is full: the session opens at the end of its chat.
	n := len(live.messages)
	from := min(live.blank, n)
	total: f32 = 0
	first := n
	infos: [32]Mini_Msg_Info = ---
	ninfo := 0
	for mi := n - 1; mi >= from && total < area.h; mi -= 1 {
		if reply_steered_away(&live.messages[mi], false, live.id, mi) do continue
		var_info: ^Mini_Msg_Info = nil
		if ninfo < len(infos) {
			infos[ninfo] = Mini_Msg_Info{mi = mi}
			var_info = &infos[ninfo]
			ninfo += 1
		}
		total += mini_msg(nil, live, mi, col_x, col_w, inset, 0, sm, th, app.locale, var_info)
		first = mi
	}
	if first == n do return
	top := area.y + 18.0
	cy := total + 18.0 <= area.h ? top : area.y + area.h - total // short chats start at the top, as the session draws them
	if ninfo > 0 && infos[ninfo - 1].mi == first {
		for k := ninfo - 1; k >= 0; k -= 1 {
			cy += mini_msg(dl, live, infos[k].mi, col_x, col_w, inset, cy, sm, th, app.locale, &infos[k])
		}
		return
	}
	for mi in first ..< n {
		if reply_steered_away(&live.messages[mi], false, live.id, mi) do continue
		cy += mini_msg(dl, live, mi, col_x, col_w, inset, cy, sm, th, app.locale)
	}
}

// ── Remembered view and places (layout.json) ─────────────────────────────────

canvas_saved_sig :: proc() -> u64 {
	c := &g_canvas
	h := (c.spots_rev + c.coll_rev << 32) * 0x9e3779b97f4a7c15
	s, has := c.saved.?
	if !has do return h
	return h ~ (u64(transmute(u32)s.x) ~ u64(transmute(u32)s.y) << 21 ~ u64(transmute(u32)s.z) << 42 | 1)
}

canvas_set_saved :: proc(x, y, z: f32) {
	if !(z > 0 && z < 1) || math.is_nan(x) || math.is_nan(y) || math.is_inf(x) || math.is_inf(y) do return
	g_canvas.saved = Canvas_Cam{clamp(x, -1e4, 1e4), clamp(y, -1e4, 1e4), clamp(z, CANVAS_Z_MIN_ABS, CANVAS_Z_LAND)}
}

// `,"canvas":{...}` for layout.json: the overview last left, and every tile's place (tile units) for
// sessions that still exist. Nothing when there is nothing to remember.
canvas_write_json :: proc(app: ^App_State, sb: ^strings.Builder) {
	c := &g_canvas
	if c.saved == nil && len(c.spots) == 0 && len(c.collapsed) == 0 do return
	strings.write_string(sb, `,"canvas":{`)
	sep := ""
	if s, ok := c.saved.?; ok {
		fmt.sbprintf(sb, `"x":%.4f,"y":%.4f,"z":%.4f`, s.x, s.y, s.z)
		sep = ","
	}
	if len(c.collapsed) > 0 { // islands showing only their names, by project
		fmt.sbprintf(sb, `%s"collapsed":[`, sep)
		for k, i in c.collapsed {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, k)
		}
		strings.write_byte(sb, ']')
		sep = ","
	}
	wrote := false
	for &s in c.spots {
		id := string(s.id[:s.n])
		if find_agent_idx_by_id(app, id) < 0 do continue
		if !wrote {
			fmt.sbprintf(sb, `%s"tiles":[`, sep)
		} else {
			strings.write_byte(sb, ',')
		}
		wrote = true
		strings.write_byte(sb, '[')
		json_write_str(sb, id)
		fmt.sbprintf(sb, ",%.6f,%.6f]", s.x, s.y)
	}
	if wrote do strings.write_byte(sb, ']')
	strings.write_byte(sb, '}')
}

canvas_read_json :: proc(co: json.Object) {
	canvas_set_saved(json_obj_f32(co, "x", 0), json_obj_f32(co, "y", 0), json_obj_f32(co, "z", 0))
	if coll, has := co["collapsed"].(json.Array); has {
		for v in coll do if k, is_s := v.(json.String); is_s && len(k) > 0 && len(g_canvas.collapsed) < MAX_GROUPS do canvas_collapsed_add(string(k))
	}
	tiles, ok := co["tiles"].(json.Array)
	if !ok do return
	for v in tiles {
		row, is_row := v.(json.Array)
		if !is_row || len(row) != 3 do continue
		id, is_s := row[0].(json.String)
		if !is_s do continue
		x, y: f64
		#partial switch n in row[1] {
		case json.Float:   x = f64(n)
		case json.Integer: x = f64(n)
		case:              continue
		}
		#partial switch n in row[2] {
		case json.Float:   y = f64(n)
		case json.Integer: y = f64(n)
		case:              continue
		}
		if math.is_nan(x) || math.is_nan(y) || abs(x) > 1e4 || abs(y) > 1e4 do continue
		canvas_spot_set(string(id), f32(x), f32(y))
	}
}

// ── Glue for app_frame ───────────────────────────────────────────────────────

// The sheet, and the window beside the sidebar that the plane fills.
canvas_frame_make :: proc(sheet, sidebar_r: Rect, width, height, hdr_h, hdr_cy, bc_x: f32, toggle := Rect{}) -> Canvas_Frame {
	x0, x1 := f32(0), width
	if sidebar_r.w > 1 {
		if sidebar_r.x < sheet.x {
			x0 = sidebar_r.x + sidebar_r.w
		} else {
			x1 = sidebar_r.x
		}
	}
	return Canvas_Frame{vp = sheet, area = Rect{x0, 0, max(0, x1 - x0), height}, hdr_h = hdr_h, hdr_cy = hdr_cy - sheet.y, bc_x = bc_x - sheet.x, tog_x = toggle.x - sheet.x, tog_y = toggle.y - sheet.y}
}

// While the canvas is open, whether the session you are in shows (its tile is in view).
canvas_live_visible :: proc(app: ^App_State) -> bool {
	c := &g_canvas
	t := canvas_tile_of(app.active_agent)
	if t < 0 do return false
	return tile_visible(canvas_rect_w2s(c.cam, c.fr.vp, c.tiles[t].r), c.fr.area)
}

// The session drawn small: no caret blinking and nothing under a pointer that isn't on it.
canvas_live_is_small :: proc() -> bool {
	return g_canvas.open && g_canvas.cam.z < 0.999
}

@(private = "file")
g_canvas_pending: Maybe(Canvas_Key)

// A key or palette command; applied after the frame's events, when the palette has closed.
canvas_request :: proc(k: Canvas_Key) {g_canvas_pending = k}

canvas_apply_pending :: proc(app: ^App_State, fr: Canvas_Frame) {
	k, ok := g_canvas_pending.?
	if !ok do return
	g_canvas_pending = nil
	if k == .Out && fam_zoom_out(app) do return // family_zoom.odin: a level at a time
	canvas_key(app, k, fr)
}

// Toggles the canvas plane from the sidebar header button: lands smoothly on the active tile when
// open, or opens to the remembered zoom (or all sessions) when closed.
canvas_toggle :: proc(app: ^App_State, fr: Canvas_Frame) {
	c := &g_canvas
	if c.open {
		t := sel_tile(app)
		if t >= 0 do canvas_land_on(app, t)
		else do canvas_close()
		return
	}
	if !canvas_can_open(app) do return
	sched_page_close()
	feature_tips_mark_used(.Pinch_Canvas)
	canvas_key(app, .Remembered, fr)
}

// The tile under a screen point, or -1 (bench, tests).
canvas_hit :: proc(sx, sy: f32) -> int {return g_canvas.open ? tile_at(sx, sy) : -1}
