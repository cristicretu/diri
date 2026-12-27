package diri

import "core:math"
import "core:sync"
import "core:testing"

// The working mark (the 3x3 matrix loader) animated by Core Animation instead of by frames.
//
// A running agent's sidebar row used to keep the whole window rendering at 20 Hz: every frame laid
// out and drew the entire window to move nine dots. Besides the CPU, any frame keeps the GPU
// driver's ~193 MB per-process allocation alive (it is freed ~1 s after the last pass; docs/
// bench.md round 4). Now each frame records where loaders were drawn. A loader that nothing later
// in the frame covers is handed to the platform (with its clip and scroll-edge fade as a mask): its quads are made transparent and a layer above the Metal surface
// runs the same animation in the window server (platform_macos.m, diri_os_marks_set). The app
// renders nothing more for it, so a window whose only motion is working marks does zero frames.
// Any loader that can't be hosted (covered by a menu or card, not just dimmed) is drawn and
// animated by frames as before.
//
// Linux and Windows have no window server to run them: there the platform draws the app's last frame
// again with the marks moved on, only where they are (src/plat/plat_common.c, "Loops").

CA_MARKS_MAX :: 64

Ca_Mark :: struct {
	cx, cy:   f32,
	dot, gap: f32,
	color:    Color,
	speed:    f32, // phase rate multiplier (Connecting runs at 0.55)
	pattern:  Mark_Pattern,
	q0, q1:   i32, // the loader's quads in the frame's draw list
	dl:       uintptr, // which draw list (only the frame's main one is hosted)
	key:      u64, // owner (a sidebar row's thread id hash); 0 = keyed by draw order
}

// What the platform receives (matches DiriMark in platform.h).
Ca_Mark_Out :: struct {
	cx, cy, dot, gap: f32,
	r, g, b, a:       f32,
	speed:            f32,
	key:              u64, // the platform keeps one layer per key across frames
	keys:             ^f32, // brightness, 9 dots x (steps + 1), from the pattern's table (mark_patterns.odin)
	steps:            i32,
	period:           f32, // seconds per cycle at speed 1
	clip, fade:       [4]f32, // its quads' clip and scroll-edge fade
}

g_ca_marks: [CA_MARKS_MAX]Ca_Mark
g_ca_mark_count: int
g_ca_marks_unhosted: int // loaders this frame that still need animation frames
g_ca_marks_force := false // tests and benches: host without a window
g_ca_marks_test_view := false // tests: also hand marks to diri_os_marks_test_attach's view
// Owner of the loaders drawn next (sbg_draw_row sets it to the row's thread id), so a row's layer
// follows the row when rows above it are inserted, removed or reordered.
g_ca_mark_key: u64

// The one clock every matrix loader takes its phase from: Core Animation's media time, set once
// per frame (frame_clock.odin). The platform's layers align their animation to the same clock
// (platform_macos.m, mark_build), so a loader drawn by frames (a hover or scroll frame, a menu over
// it) and the same loader in a layer show the same dots at the same moment. Before, frames used the
// app's own start time and layers used media time: every hover frame jumped the spinner to another
// phase and the next idle frame jumped it back, which read as a restart. 0 = no clock yet (tests,
// headless): the caller's elapsed seconds are used.
g_loader_clock: f64

// Radians into the loader's wave at the current clock. Wrapped in f64 before narrowing, so the
// phase stays exact after days of uptime.
loader_phase :: proc(elapsed_sec: f64, speed: f32, base_rate: f64 = 5.2) -> f32 {
	rate := base_rate * f64(speed > 0.01 ? speed : 1.0)
	if g_loader_clock <= 0 do return f32(math.mod(elapsed_sec * rate, 2.0 * math.PI))
	period := 2.0 * math.PI / rate
	return f32(math.mod(g_loader_clock, period) * rate)
}

ca_marks_frame_begin :: proc() {
	g_ca_mark_count = 0
	g_ca_marks_unhosted = 0
	g_ca_sprite_count = 0
	g_film_count = 0
}

// Called by draw_matrix_loader after it drew quads q0 ..< dl.count.
ca_mark_record :: proc(dl: ^Draw_List, q0: i32, cx, cy, dot, gap, speed: f32, color: Color, pattern: Mark_Pattern = .Wave) {
	if g_ca_mark_count >= CA_MARKS_MAX || dl.count <= q0 {
		if dl.count > q0 do g_ca_marks_unhosted += 1
		return
	}
	g_ca_marks[g_ca_mark_count] = Ca_Mark{cx = cx, cy = cy, dot = dot, gap = gap, color = color, speed = speed, pattern = pattern, q0 = q0, q1 = dl.count, dl = uintptr(dl), key = g_ca_mark_key}
	g_ca_mark_count += 1
}

// Decides which loaders the platform animates, hides their quads, and hands them over. Returns
// true when some loader still needs frames. `main` is the frame's draw list; `moving` = this
// frame animates anyway (springs, scrolling): its loaders are drawn, since a layer would lead or
// trail the moving content by a frame, and are handed over once things settle.
ca_marks_finish :: proc(main: ^Draw_List, moving := false) -> bool {
	out: [CA_MARKS_MAX]Ca_Mark_Out
	n := 0
	can_host := !moving && (g_ca_marks_force || diri_os_marks_supported())
	for mi in 0 ..< g_ca_mark_count {
		m := &g_ca_marks[mi]
		if m.dl == 0 do continue // its quads moved apart (ca_marks_moved): drawn still
		col := m.color
		if !can_host || main == nil || m.dl != uintptr(main) || !ca_mark_hostable(main, m, &col) {
			g_ca_marks_unhosted += 1
			continue
		}
		for qi in m.q0 ..< m.q1 do main.quads[qi].a = 0
		out[n] = Ca_Mark_Out{cx = m.cx, cy = m.cy, dot = m.dot, gap = m.gap, r = col[0], g = col[1], b = col[2], a = col[3], speed = m.speed, key = m.key != 0 ? m.key : (u64(1) << 63) | u64(mi), keys = &mark_keys(m.pattern)[0][0], steps = MARK_STEPS, period = f32(MARK_PERIOD[m.pattern]), clip = quad_clip(&main.quads[m.q0]), fade = quad_fade(&main.quads[m.q0])}
		n += 1
	}
	if !g_ca_marks_force || g_ca_marks_test_view do diri_os_marks_set(raw_data(out[:]), i32(n))
	g_ca_mark_hosted_last = n
	ca_sprites_finish(main, can_host) // ca_sprites.odin
	films_finish(main, can_host) // ca_film.odin
	return g_ca_marks_unhosted > 0
}

g_ca_mark_hosted_last: int // for tests and benches

// The canvas (canvas.odin, canvas_place_live) moved quads q0.. of `dl` onto a tile: quad i is now
// `new_of[i - q0]` (-1: dropped), and a point p is now `to.xy + (p - from.xy) * s`. Loaders drawn
// there follow their quads; one that lost any of them is drawn as it is, unanimated. Without this,
// their layers kept the session's full-size places and the indices of quads that had moved or gone.
ca_marks_moved :: proc(dl: ^Draw_List, q0: i32, new_of: []i32, from, to: Rect, s: f32) {
	films_moved(dl, q0)
	for mi in 0 ..< g_ca_mark_count {
		m := &g_ca_marks[mi]
		if m.dl != uintptr(dl) || m.q1 <= q0 do continue
		n0, n1 := i32(-1), i32(-1)
		whole := m.q0 >= q0
		if whole {
			for qi in m.q0 ..< m.q1 {
				k := new_of[qi - q0]
				if k < 0 || (n1 >= 0 && k != n1) {
					whole = false
					break
				}
				if n0 < 0 do n0 = k
				n1 = k + 1
			}
		}
		if !whole {
			m.dl = 0 // ca_marks_finish leaves it alone
			continue
		}
		m.q0, m.q1 = n0, n1
		m.cx = to.x + (m.cx - from.x) * s
		m.cy = to.y + (m.cy - from.y) * s
		m.dot *= s
		m.gap *= s
	}
	ca_sprites_moved(dl, q0, new_of, from, to, s) // ca_sprites.odin
}

// A thread's mark key: its id hashed, never 0 (0 means "no owner").
ca_mark_key_for :: proc(id: string) -> u64 {
	h: u64 = 14695981039346656037
	for b in transmute([]u8)id do h = (h ~ u64(b)) * 1099511628211
	return h == 0 ? 1 : h & ~(u64(1) << 63)
}

@(private = "file")
ca_mark_hostable :: proc(dl: ^Draw_List, m: ^Ca_Mark, col: ^Color) -> bool {
	total := m.dot * 3 + m.gap * 2
	return ca_uncovered(dl, Rect{m.cx - total * 0.5 - 1, m.cy - total * 0.5 - 1, total + 2, total + 2}, m.q1, col)
}

quad_clip :: proc(q: ^Quad) -> [4]f32 {return {q.clip_x, q.clip_y, q.clip_w, q.clip_h}}
quad_fade :: proc(q: ^Quad) -> [4]f32 {return {q.fade_y0, q.fade_y1, q.fade_size, q.fade_ab}}

// Nothing drawn from quad `from` on touches r, except a see-through sheet over all of it: the dimming
// behind a dialog. A layer sits above that dimming, so its colour is dimmed instead, which looks the
// same: dim(mark over page) = dim(mark) over dim(page).
ca_uncovered :: proc(dl: ^Draw_List, r: Rect, from: i32, col: ^Color) -> bool {
	if composer_blur_covers_rect(r, from) do return false
	// Anything drawn later over its square (a menu, a card, a drag ghost) covers it.
	for qi in from ..< dl.count {
		o := &dl.quads[qi]
		if o.a <= 0.003 && o.border_a <= 0.003 do continue
		if o.kind != 2 && (o.x >= r.x + r.w || o.x + o.w <= r.x || o.y >= r.y + r.h || o.y + o.h <= r.y) do continue // most: elsewhere
		x0, y0, x1, y1 := o.x, o.y, o.x + o.w, o.y + o.h
		if o.kind == 2 { // shadows spread past their rect
			x0 -= o.shadow_blur * 2; y0 -= o.shadow_blur * 2; x1 += o.shadow_blur * 2; y1 += o.shadow_blur * 2
		}
		if o.clip_w > 0 && o.clip_h > 0 {
			x0 = max(x0, o.clip_x); y0 = max(y0, o.clip_y)
			x1 = min(x1, o.clip_x + o.clip_w); y1 = min(y1, o.clip_y + o.clip_h)
		}
		if x1 > r.x && x0 < r.x + r.w && y1 > r.y && y0 < r.y + r.h {
			// The tail of a shadow, under half a step of 255 at its closest (diri_fs, kind 2), changes nothing.
			// The Glass sheet's reaches the sidebar's marks: they were drawn by frames for as long as an agent worked.
			if o.kind == 2 {
				dx, dy := max(o.x - r.x - r.w, r.x - o.x - o.w, 0), max(o.y - r.y - r.h, r.y - o.y - o.h, 0)
				if o.a * 0.5 * math.erfc(math.sqrt(dx * dx + dy * dy) / (max(o.shadow_blur * 0.5, 0.5) * math.SQRT_TWO)) < 0.002 do continue
			}
			in_x, in_y := min(r.x - x0, x1 - r.x - r.w), min(r.y - y0, y1 - r.y - r.h)
			if o.kind != 0 || o.a > 0.95 || o.fade_size > 0 || in_x < 0 || in_y < 0 || (o.corner_radius > 0 && max(in_x, in_y) < o.corner_radius) || (o.border_a > 0 && min(in_x, in_y) < o.border_width) do return false
			for c in 0 ..< 3 do col[c] += ([3]f32{o.r, o.g, o.b}[c] - col[c]) * o.a
		}
	}
	return true
}

@(test)
test_ca_marks_host_uncovered_loaders_only :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	g_ca_marks_force = true
	defer g_ca_marks_force = false
	// Moving marks, also on a Mac with Reduce Motion on (CI's are).
	g_marks_still, g_marks_still_fixed = false, true
	defer g_marks_still, g_marks_still_fixed = false, false
	quads: [256]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = 256}
	white := Color{1, 1, 1, 1}

	// Alone: hosted, its quads hidden, no frames needed.
	ca_marks_frame_begin()
	draw_matrix_loader(&dl, 100, 100, 0, white)
	testing.expect(t, !ca_marks_finish(&dl), "nothing left to animate by frames")
	testing.expect_value(t, g_ca_mark_hosted_last, 1)
	for q in quads[:dl.count] do testing.expect_value(t, q.a, f32(0))

	// A menu drawn over it later in the frame: drawn by frames as before.
	dl.count = 0
	ca_marks_frame_begin()
	draw_matrix_loader(&dl, 100, 100, 0, white)
	n := dl.count
	draw_rect(&dl, Rect{80, 80, 60, 60}, Color{0.1, 0.1, 0.1, 1}, 6)
	testing.expect(t, ca_marks_finish(&dl), "covered loader needs frames")
	testing.expect(t, quads[0].a > 0, "covered loader stays drawn")
	_ = n

	// Clipped by its scroll viewport: frames.
	dl.count = 0
	ca_marks_frame_begin()
	dl.clip = Rect{0, 0, 200, 102}
	draw_matrix_loader(&dl, 100, 100, 0, white)
	dl.clip = {}
	testing.expect(t, !ca_marks_finish(&dl), "a half-clipped loader is cut by its layer's mask")

	// A frame that is animating anyway keeps drawing it.
	dl.count = 0
	ca_marks_frame_begin()
	draw_matrix_loader(&dl, 100, 100, 0, white)
	testing.expect(t, ca_marks_finish(&dl, moving = true), "moving frame draws the loader")
}
