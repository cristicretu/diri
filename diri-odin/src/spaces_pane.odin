package diri

import "base:runtime"

// ── The page beside the sidebar, from one space to the next ──────────────────
// All that is open goes the way the sidebar's list goes, a third as far: its title, the chat, the message box
// and what is around it, as one. What the other space was left with comes in once it is out of the way: two
// chats over each other can't be read. Under the fingers it moves with them and only thins out: the other one
// is opened when they let go. The one that leaves is a copy of what its last frame drew, so nothing is laid
// out twice. What spans the page (a skin's bars and grounds) stays where it is.
// Between two skins nothing can slide, since every shape changes: the window fades from the one to the other
// (wave.odin has that for Reduce Motion).

SPACES_PANE_S :: f32(0.26)
SPACES_PANE_FOLLOW :: f32(0.35) // of the way the list goes
SPACES_PANE_THIN :: f32(0.7) // how much of itself a page loses on its way out of sight
SPACES_PANE_HINT :: f32(28) // how far it goes with the sidebar away

@(private = "file")
Pane_Copy :: struct {
	quads: [dynamic]Quad,
	th:    Theme,
	of:    int, // its space
	a:     f32, // how much of it there was
	ok:    bool,
}

@(private = "file")
Spaces_Pane :: struct {
	kept:  Pane_Copy, // the page as last drawn, before it was moved
	ghost: Pane_Copy, // the one that leaves
	p:     f32, // 0..1
	on:    bool,
	alone: int, // no list to go with: the way it goes
	stay:  bool, // the list goes without it
	fade:  bool, // the next frame is the other skin's
}

@(private = "file")
g_sp_pane: Spaces_Pane

spaces_pane_reset :: proc() {
	delete(g_sp_pane.kept.quads)
	delete(g_sp_pane.ghost.quads)
	g_sp_pane = {}
}

spaces_pane_moving :: proc() -> bool {
	return g_sp_pane.on || (spaces_on() && !g_sp_pane.stay && (g_spaces.hand == .Swiping || g_spaces.dir != 0 || g_spaces.off.value != 0))
}

// It has the copy it needs to go.
spaces_pane_kept :: proc() -> bool {
	return g_sp_pane.kept.ok
}

spaces_pane_step :: proc(dt: f32) -> bool {
	z := &g_sp_pane
	if g_spaces.hand == .Swiping || (g_spaces.dir == 0 && g_spaces.off.value == 0) do z.stay = false
	if !z.on do return false
	z.p += dt / SPACES_PANE_S
	if z.p < 1 do return true
	z.on, z.p, z.alone = false, 0, 0
	clear(&z.ghost.quads)
	return true
}

@(private = "file")
sp_ease :: proc(x: f32) -> f32 {
	x := clamp(x, 0, 1)
	return x * x * (3 - 2 * x)
}

@(private = "file")
sp_in :: proc() -> f32 {
	if !g_sp_pane.on do return 1
	t := 1 - clamp((g_sp_pane.p - 0.32) / 0.68, 0, 1)
	return 1 - t * t
}

@(private = "file")
sp_out :: proc() -> f32 {return g_sp_pane.ghost.a * (1 - sp_ease(g_sp_pane.p / 0.45))}

// Another space's page is about to be opened, by a press or when the fingers let go.
spaces_pane_leave :: proc(to: int, alone: bool) {
	z := &g_sp_pane
	if !z.kept.ok {
		spaces_pane_stay()
		return
	}
	// Turned round while the last one was still coming in: the one before it is what can be seen, so that goes on.
	if !z.on || z.kept.a >= sp_out() {
		z.kept, z.ghost = z.ghost, z.kept
	} else {
		z.ghost.a = sp_out()
	}
	z.kept.ok, z.stay = false, false
	z.on, z.p = true, 0
	z.alone = !alone ? 0 : to > z.ghost.of ? 1 : -1
}

spaces_pane_stay :: proc() {
	z := &g_sp_pane
	z.kept.ok, z.on, z.stay = false, false, true
	clear(&z.ghost.quads)
}

spaces_pane_forget :: proc() {
	g_sp_pane.kept.ok = false
}

// Where the page of space `k` stands, in widths of the sidebar.
@(private = "file")
sp_pane_x :: proc(k: int) -> f32 {
	s := &g_spaces
	if s.dir != 0 && k == s.shown do return s.off.value + f32(s.dir)
	return s.off.value + f32(k == s.base ? 0 : s.dir == 0 ? 0 : k > s.base ? 1 : -1)
}

@(private = "file")
sp_pane_place :: proc(q: ^Quad, dx, a: f32, sheet: Rect) -> bool {
	q.x += dx
	x0, x1 := sheet.x, sheet.x + sheet.w
	if q.clip_w > 0 && q.clip_h > 0 {
		x0, x1 = max(x0, q.clip_x + dx), min(x1, q.clip_x + q.clip_w + dx)
	} else {
		q.clip_y, q.clip_h = sheet.y, sheet.h
	}
	q.clip_x, q.clip_w = x0, x1 - x0
	line := q.kind > 21.5 && q.kind < 22.5 // on a line piece the border's alpha is a coordinate
	if x1 <= x0 {
		q.a, q.border_a, q.clip_x, q.clip_w = 0, line ? q.border_a : 0, sheet.x, 1
		return false
	}
	q.a *= a
	if !line do q.border_a *= a
	return true
}

// Right after the page is drawn, from quad `q0` on. On the canvas (canvas.odin) there is no page to move.
spaces_pane_draw :: proc(dl: ^Draw_List, q0: i32, sheet: Rect, th: ^Theme, canvas: bool) {
	z, s := &g_sp_pane, &g_spaces
	if !spaces_on() do return
	if canvas {
		clear(&z.kept.quads)
		z.kept.th, z.kept.of, z.kept.a, z.kept.ok = th^, s.cur, 0, true
		return
	}
	if s.go > 0 || s.hand == .Swiping {
		k := &z.kept
		if k.quads == nil do k.quads = make([dynamic]Quad, 0, 4096, runtime.heap_allocator())
		clear(&k.quads)
		append(&k.quads, ..dl.quads[q0:dl.count])
		// Words on their way under the composer are cut where it starts: a copy has no blur over them.
		for r in g_composer_blur_regions[:g_composer_blur_count] do if r.top_strength == 0 && r.veil == 0 && r.q0 >= q0 {
			for &q in k.quads[r.q0 - q0:min(int(r.q1 - q0), len(k.quads))] do if q.clip_h > 0 do q.clip_h = clamp(r.stack_y0 - q.clip_y, 0.01, q.clip_h)
		}
		k.th, k.of, k.a, k.ok = th^, s.cur, sp_in(), true
	}
	if !spaces_pane_moving() do return

	spans :: proc(q: Quad, sheet: Rect) -> bool {return q.kind != 1 && q.w >= sheet.w - 4}
	n := dl.count
	x, a := sp_pane_x(s.cur), sp_in()
	dx := z.alone != 0 ? f32(z.alone) * (1 - sp_ease(z.p)) * SPACES_PANE_HINT : x * s.page_w * SPACES_PANE_FOLLOW
	a *= 1 - SPACES_PANE_THIN * min(1, abs(x))
	for i in q0 ..< n do if !spans(dl.quads[i], sheet) do _ = sp_pane_place(&dl.quads[i], dx, a, sheet)
	glass_surfaces_moved(q0, n, dx, a, sheet) // glass_experiment.odin
	same := make([]i32, int(n - q0), context.temp_allocator)
	for &v, i in same do v = q0 + i32(i)
	ca_marks_moved(dl, q0, same, sheet, Rect{sheet.x + dx, sheet.y, sheet.w, sheet.h}, 1) // ca_marks.odin

	if !z.on do return
	x, a = sp_pane_x(z.ghost.of), sp_out()
	dx = z.alone != 0 ? -f32(z.alone) * sp_ease(z.p) * SPACES_PANE_HINT : x * s.page_w * SPACES_PANE_FOLLOW
	a *= 1 - SPACES_PANE_THIN * min(1, abs(x))
	if a < 0.004 do return
	ink := sp_ink_start(&z.ghost.th, th)
	for g in z.ghost.quads {
		if dl.count >= dl.cap do break
		if spans(g, sheet) do continue
		q := g
		if ink do sp_reink(&q, &z.ghost.th, th)
		if !sp_pane_place(&q, dx, a, sheet) do continue
		dl.quads[dl.count] = q
		dl.count += 1
	}
}

// The end of a frame: keeps it as a picture to fade from, when the next one has another skin.
spaces_fade_frame_end :: proc(app: ^App_State, w, h: f32) {
	z := &g_sp_pane
	if !z.fade do return
	z.fade = false
	if wave_playing() do return
	mx, my := app.mouse_x, app.mouse_y
	wave_start(Rect{0, 0, w, h}, nil, w, h, true)
	if wave_playing() do g_wave.mouse, g_wave.mouse_seen = {mx, my}, true
}

spaces_fade_ask :: proc() {
	g_sp_pane.fade = true
}
