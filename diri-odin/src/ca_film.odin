package diri

import "core:hash/xxhash"
import "core:math"
import "core:mem"

// ── Skin loops run by Core Animation ────────────────────────────────────────
// A skin's progress bar and its breathing main button repeat one short cycle. Drawn by frames, a bar
// 58 points wide kept the whole window redrawing at 120 fps for as long as an agent worked, and pushed
// the working marks off their layers with it (ca_marks.odin); the button did it in an idle window.
// Here each is recorded where it is drawn. One that nothing covers is drawn once per step of its cycle
// into a small sheet of pictures, by the same shader, and a layer above the window plays the sheet: the
// app draws nothing more for it. Where it can't be a layer (a menu over it, a frame that moves anyway,
// Linux and Windows) it is drawn by frames, at the marks' own rate, on the same clock.

FILMS_MAX :: 12
FILM_STEPS_MAX :: 120
FILM_QUADS_MAX :: 64 // in one step: a classic bar is a box of nine rects and four blocks
FILM_PAD :: [Film_Kind]f32{.Bar = 1.5, .Pulse = 6.0} // room past the control: a bar's soft edge, a button's shadow
FILM_WAIT :: 3 // frames a loop looks the same before its sheet is drawn
FILM_SHEET_MAX :: 16384 // pixels: how tall a Metal texture can be

Film_Kind :: enum u8 {
	Bar,   // skin_draw_progress_bar
	Pulse, // the main button of a skin with pulse_primary_btn, with what is written on it
}

Film :: struct {
	kind:   Film_Kind,
	r:      Rect,
	q0, q1: i32,
	dl:     uintptr,
	period: f32,
	bar:    Skin_Bar,
	base:   f32, // Pulse: the shader's value at the bottom of a breath
}

Film_Out :: struct { // DiriFilm in platform.h
	x, y, w, h: f32,
	clip, fade: [4]f32,
	look:       u64,
	steps:      i32,
	period:     f32,
}

g_films: [FILMS_MAX]Film
g_film_count: int
g_films_hosted_last: int // tests and benches

@(private = "file")
film_clock :: proc() -> f64 {return g_loader_clock > 0 ? g_loader_clock : g_app.elapsed_sec}

// 0..1 through a cycle of `period` seconds, now. Under Reduce Motion the cycle stands still.
film_phase :: proc(period: f32) -> f32 {
	if g_marks_still do return 0.25
	p := f64(period)
	return f32(math.mod(film_clock(), p) / p)
}

film_breath :: #force_inline proc(u: f32) -> f32 {return 0.5 + 0.5 * math.sin(u * math.TAU)}

film_record :: proc(dl: ^Draw_List, q0: i32, f: Film) {
	if dl.count <= q0 || g_marks_still do return
	if g_film_count >= FILMS_MAX {
		g_ca_marks_unhosted += 1
		return
	}
	g_films[g_film_count] = f
	g_films[g_film_count].q0, g_films[g_film_count].q1, g_films[g_film_count].dl = q0, dl.count, uintptr(dl)
	g_film_count += 1
}

// Quads from q0 on moved (ca_marks_moved): what was recorded there is drawn by frames from now on.
films_moved :: proc(dl: ^Draw_List, q0: i32) {
	for &f in g_films[:g_film_count] do if f.dl == uintptr(dl) && f.q1 > q0 do f.dl = 0
}

// One step of the cycle, as quads around the sheet's cell at (0, y).
@(private = "file")
film_step :: proc(f: ^Film, main: ^Draw_List, u: f32, box: Rect, y: f32, out: ^Draw_List) {
	n0 := out.count
	switch f.kind {
	case .Bar:
		skin_bar_quads(out, f.r, f.bar, u)
	case .Pulse:
		for qi in f.q0 ..< f.q1 {
			q := main.quads[qi]
			if q.kind == QUAD_SKIN_GEL {
				q.v0 = f.base + film_breath(u)
				q.v1 = q.v0
			}
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = 0, 0, 0, 0 // the layer is cut and faded as a whole
			q.fade_y0, q.fade_y1, q.fade_size, q.fade_ab = 0, 0, 0, 0
			if out.count < out.cap {
				out.quads[out.count] = q
				out.count += 1
			}
		}
	}
	for &q in out.quads[n0:out.count] {
		q.x += -box.x
		q.y += y - box.y
		if q.clip_w > 0 && q.clip_h > 0 {
			q.clip_x += -box.x
			q.clip_y += y - box.y
		} else {
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = 0, y, box.w, box.h
		}
	}
}

@(private = "file")
Film_Wait :: struct {look: u64, n: int, frame: u64}
@(private = "file")
g_film_waits: [FILMS_MAX]Film_Wait
@(private = "file")
g_film_frame: u64

// Whether `look` was wanted by this many frames in a row. Two bars alike in one frame count once.
@(private = "file")
film_settled :: proc(look: u64) -> bool {
	old := 0
	for &w, i in g_film_waits {
		if w.look == look && w.n > 0 {
			if w.frame + 1 < g_film_frame do w.n = 0
			if w.frame != g_film_frame || w.n == 0 do w.n += 1
			w.frame = g_film_frame
			return w.n >= FILM_WAIT
		}
		if w.frame < g_film_waits[old].frame do old = i
	}
	g_film_waits[old] = {look, 1, g_film_frame}
	return false
}

// From ca_marks_finish, once everything is drawn.
films_finish :: proc(main: ^Draw_List, can_host: bool) {
	out: [FILMS_MAX]Film_Out
	n := 0
	g_film_frame += 1
	sc := diri_os_pixel_scale()
	for &f in g_films[:g_film_count] {
		if f.dl == 0 || main == nil || f.dl != uintptr(main) {
			g_ca_marks_unhosted += 1
			continue
		}
		if f.kind == .Pulse { // its icon or label
			for f.q1 < main.count && f.q1 - f.q0 < FILM_QUADS_MAX {
				q := &main.quads[f.q1]
				if (q.kind != 0 && q.kind != 1) || q.x < f.r.x || q.y < f.r.y || q.x + q.w > f.r.x + f.r.w || q.y + q.h > f.r.y + f.r.h do break
				f.q1 += 1
			}
		}
		seen := f.r
		clip, fade := quad_clip(&main.quads[f.q1 - 1]), quad_fade(&main.quads[f.q1 - 1])
		if f.kind == .Bar && (f.bar.style == .Classic_Blocks || f.bar.style == .Luna_Blocks) do clip = quad_clip(&main.quads[f.q0]) // its blocks have a clip of their own
		if clip[2] > 0 && clip[3] > 0 do seen = rect_intersect(seen, Rect{clip[0], clip[1], clip[2], clip[3]})
		white := Color{1, 1, 1, 1}
		if !can_host || ODIN_OS != .Darwin || f.q1 - f.q0 > FILM_QUADS_MAX || !ca_uncovered(main, seen, f.q1, &white) || white != {1, 1, 1, 1} {
			g_ca_marks_unhosted += 1
			continue
		}
		// Whole pixels, so a step in the sheet has the very pixels the window would.
		pads := FILM_PAD
		pad := pads[f.kind]
		x0, y0 := math.floor((f.r.x - pad) * sc), math.floor((f.r.y - pad) * sc)
		x1, y1 := math.ceil((f.r.x + f.r.w + pad) * sc), math.ceil((f.r.y + f.r.h + pad) * sc)
		box := Rect{x0 / sc, y0 / sc, (x1 - x0) / sc, (y1 - y0) / sc}
		steps := f.kind == .Pulse ? 28 : clamp(int(math.ceil(f.period * 60)), 24, FILM_STEPS_MAX)
		steps = min(steps, int(FILM_SHEET_MAX / max(1, y1 - y0)))
		if steps < 2 {
			g_ca_marks_unhosted += 1
			continue
		}
		first: [FILM_QUADS_MAX * 2]Quad
		one := Draw_List{quads = raw_data(first[:]), cap = len(first)}
		film_step(&f, main, 0, box, 0, &one)
		film_step(&f, main, 0.5, box, 0, &one) // a classic bar starts out empty: its blocks' colour is in here
		// Rounded: the same control a few points along gives the same picture, whatever its floats say.
		for &q in first[:one.count] do for &v in (cast(^[size_of(Quad) / 4]f32)&q) do v = math.round(v * 4096) / 4096
		seed := u64(steps) ~ u64(transmute(u32)f.period) << 32 ~ u64(transmute(u32)sc) << 8 ~ u64(diri_os_atlas_gen()) << 40
		look := xxhash.XXH3_64_with_seed(mem.slice_to_bytes(first[:one.count]), seed)
		if (!g_ca_marks_force || g_ca_marks_test_view) && !diri_os_film_ready(look) {
			// Drawn by frames until it looks the same for a few: a bar held in an overscroll or stretched
			// with a column is another picture every frame, and each sheet waits for the GPU.
			if !film_settled(look) {
				g_ca_marks_unhosted += 1
				continue
			}
			quads := make([]Quad, steps * FILM_QUADS_MAX, context.temp_allocator)
			all := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			for i in 0 ..< steps do film_step(&f, main, f32(i) / f32(steps), box, f32(i) * box.h, &all)
			if !diri_os_film_make(look, raw_data(quads), all.count, i32(x1 - x0), i32(y1 - y0), i32(steps)) {
				g_ca_marks_unhosted += 1
				continue
			}
		}
		for &q in main.quads[f.q0:f.q1] do q.a, q.border_a = 0, 0
		out[n] = Film_Out{x = box.x, y = box.y, w = box.w, h = box.h, clip = clip, fade = fade, look = look, steps = i32(steps), period = f.period}
		n += 1
	}
	g_films_hosted_last = n
	if !g_ca_marks_force || g_ca_marks_test_view do diri_os_films_set(raw_data(out[:]), i32(n))
}
