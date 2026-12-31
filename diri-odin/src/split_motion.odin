package diri

import "core:fmt"
import "core:math"

// ── The panes of the split on screen, in motion ──────────────────────────────
// split_layout.odin says where each pane belongs; its frame springs there. What is inside a pane is laid out
// for the width it is going to keep, never for one on the way: chat lines break once per change, terminals are
// resized once, and while the frame moves over them they only slide. At rest nothing here asks for a frame.

SPLIT_STEP_BACK :: f32(0.93) // the split's size while a pane is in hand
SPLIT_GAP       :: f32(10)
SPLIT_DUR       :: f32(0.24)
SPLIT_REST      :: 0.11 // seconds a divider has to rest before lines break anew

Split_Frame :: struct {
	key:    u64, // split_key; 0 = free
	sp:     [5]Spring, // x, y, w, h and scale
	body_w: f32, // the width its content is laid out for
	next_w: f32, // and the one it changes to once its old lines are kept for the fade
	fade:   f32, // seconds since the lines broke anew; < 0 = not fading
	old:    [dynamic]Quad, // the lines as they were, from the body's centre and bottom
	moving: bool,
	lands:  bool, // was in hand: over the others until it is there
}

Split_Motion :: struct {
	live:     bool, // frames move (the app's own frame loop); tests that only lay out see them in place
	frames:   [MAX_SPLIT_PANES + 2]Split_Frame,
	shown:    ^Split_Tab,
	gap_sp:   Spring, // 0 = panes touch, 1 = apart, stepped back
	lay:      Sx_Layout, // where things belong, in the sheet's own space
	tree:     Sx_Tree,
	recent:   [16]u64, // panes by last use
	enter:    u64, // a new pane grows from this side of its place
	enter_at: Split_Drop_Side,
	big:      u64, // the pane that fills the sheet; 0 = none
	hole_sp:  [4]Spring,
	hole_a:   Spring,
	grab:     Sx_Grab, // a divider in hand
	grab_at:  f64,
	grab_was: Split_Tab, // to put back with Escape
	hov:      [SX_PANES]bool, // dividers lit
	hov_n:    int,
}

split_key :: proc(sp: ^Split_Tab, pi: int) -> u64 {
	if pi < 0 || pi >= sp.pane_count do return 0
	if split_is_draft(sp, pi) do return u64(sp.draft_serial[pi])
	if id := split_pane_id(sp, pi); len(id) > 0 do return split_key_id(id)
	return u64(sp.panes[pi] + 1) << 40
}

split_key_id :: proc(id: string) -> u64 {return text_hash(id) | 1 << 63}

split_pane_of_key :: proc(sp: ^Split_Tab, key: u64) -> int {
	if key != 0 do for pi in 0 ..< sp.pane_count do if split_key(sp, pi) == key do return pi
	return -1
}

split_calm :: proc() -> bool {
	when ODIN_TEST do return false
	else do return diri_os_reduce_motion()
}

split_frame_of :: proc(vis: ^Split_Visual_State, key: u64, make := false) -> ^Split_Frame {
	if key == 0 do return nil
	free: ^Split_Frame
	for &f in vis.frames {
		if f.key == key do return &f
		if f.key == 0 && free == nil do free = &f
	}
	if !make do return nil
	if free == nil do free = &vis.frames[len(vis.frames) - 1]
	split_frame_drop(free)
	free.key, free.fade = key, -1
	return free
}

split_frame_drop :: proc(f: ^Split_Frame) {
	delete(f.old)
	f^ = {}
}

split_motion_clear :: proc(vis: ^Split_Visual_State) {
	for &f in vis.frames do split_frame_drop(&f)
	vis.big, vis.enter = 0, 0
	vis.grab.n = 0
	vis.resizing_div = -1
	vis.hov_n = 0
}

// Pane `key` is new: it grows from `side` of its place.
split_motion_enter :: proc(app: ^App_State, key: u64, side: Split_Drop_Side) {
	app.split_vis.enter, app.split_vis.enter_at = key, side
	app.split_vis.big = 0
}

split_recent_touch :: proc(vis: ^Split_Visual_State, key: u64) {
	if key == 0 || vis.recent[0] == key do return
	at := len(vis.recent) - 1
	for k, i in vis.recent do if k == key { at = i; break }
	for j := at; j > 0; j -= 1 do vis.recent[j] = vis.recent[j - 1]
	vis.recent[0] = key
}

split_age :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State) -> (age: Sx_Age) {
	for &a in age do a = 99
	for pi in 0 ..< sp.pane_count {
		k := split_key(sp, pi)
		for r, i in vis.recent do if r == k { age[pi] = i32(i); break }
	}
	if vis.hold.on do age[vis.hold.held] = 0
	return
}

// The pane used last, of those there.
split_last_used :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State) -> int {
	for r in vis.recent do if pi := split_pane_of_key(sp, r); pi >= 0 do return pi
	return clamp(sp.focused, 0, max(0, sp.pane_count - 1))
}

split_moving :: proc(vis: ^Split_Visual_State) -> bool {
	if vis.gap_sp.value != vis.gap_sp.target || vis.gap_sp.value > 0 do return true
	for &f in vis.frames do if f.key != 0 && (f.moving || f.fade >= 0) do return true
	return false
}

split_is_big :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State) -> bool {
	return sp.pane_count > 1 && !vis.hold.staged && split_pane_of_key(sp, vis.big) >= 0
}

split_toggle_big :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp, vis := &app.splits[si], &app.split_vis
	if split_is_big(sp, vis) {
		vis.big = 0
		return
	}
	if sp.pane_count < 2 || pi < 0 || pi >= sp.pane_count do return
	if pi != sp.focused do focus_split_pane(app, si, pi)
	vis.big = split_key(sp, pi)
}

// The whole sheet to a pane's place in it and back: what one spot is in the view with `big` filling it.
@(private = "file")
split_big_map :: proc(r, b, sheet: Rect) -> Rect {
	kx, ky := sheet.w / max(1, b.w), sheet.h / max(1, b.h)
	return {(r.x - b.x) * kx, (r.y - b.y) * ky, r.w * kx, r.h * ky}
}

split_compute_pane_layout :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, sheet: Rect, hdr_h, comp_h: f32) {
	if !sp.active || sp.pane_count <= 0 do return
	split_tree_ensure(sp)
	sp.focused = clamp(sp.focused, 0, sp.pane_count - 1)
	if vis.shown != sp {
		split_motion_clear(vis)
		vis.shown = sp
	}
	h := &vis.hold
	staged := h.staged
	snap := !vis.live || split_calm() || (!staged && vis.sheet != sheet) || vis.grab.n > 0
	vis.sheet = sheet
	foc := split_key(sp, sp.focused)
	if !staged do split_recent_touch(vis, foc)
	if staged {
		vis.tree = h.hit.tree
	} else {
		vis.tree = sx_from(sp)
		if sx_unfold(&vis.tree, sp.focused) && vis.grab.n == 0 do sx_to(&vis.tree, sp)
	}
	vis.lay = sx_solve(&vis.tree, sheet.w, sheet.h, split_age(sp, vis))
	big_pi := split_is_big(sp, vis) ? split_pane_of_key(sp, vis.big) : -1
	if big_pi >= 0 && big_pi != sp.focused { // focus moved while one was big: the view goes with it
		vis.big, big_pi = foc, sp.focused
	}
	if big_pi < 0 && !staged do vis.big = 0

	c := staged && !split_calm() ? SPLIT_STEP_BACK : f32(1)
	ox, oy := sheet.x + sheet.w * (1 - c) * 0.5, sheet.y + sheet.h * (1 - c) * 0.5
	if vis.gap_sp.target = staged ? 1 : 0; snap do vis.gap_sp = spring_init(vis.gap_sp.target)
	used: [len(vis.frames)]bool
	for pi in 0 ..< sp.pane_count {
		vis.pane_on[pi] = vis.lay.has[pi]
		key := split_key(sp, pi)
		in_hand := h.on && key == h.key
		if !vis.lay.has[pi] && !in_hand do continue
		f := split_frame_of(vis, key)
		fresh := f == nil
		if fresh do f = split_frame_of(vis, key, true)
		for &g, gi in vis.frames do if &g == f do used[gi] = true
		if in_hand do continue // follows the pointer (split_hold.odin)
		q := vis.lay.r[pi]
		folded := vis.lay.folded[pi]
		if big_pi >= 0 {
			q = split_big_map(q, vis.lay.r[big_pi], sheet)
			folded = false
		}
		vis.pane_folded[pi] = folded
		t := [5]f32{ox + q.x * c, oy + q.y * c, q.w, q.h, c}
		for k in 0 ..< 5 do f.sp[k].target = t[k]
		if fresh || (snap && !f.lands) {
			for k in 0 ..< 5 do f.sp[k] = spring_init(t[k])
			if fresh && !snap && vis.enter == key {
				if vis.enter_at == .Right do f.sp[0].value, f.sp[2].value = t[0] + t[2], 0
				else do f.sp[1].value, f.sp[3].value = t[1] + t[3], 0
			}
		}
		if vis.enter == key do vis.enter = 0
		f.moving = false
		for k in 0 ..< 5 do f.moving ||= f.sp[k].value != f.sp[k].target
		if !f.moving do f.lands = false
		held_lines := vis.grab.n > 0 && vis.grab_at > 0
		if !folded && q.w >= 120 && !held_lines && (big_pi < 0 || pi == big_pi) {
			if f.body_w == 0 || snap || !vis.live do f.body_w, f.next_w = q.w, q.w
			else do f.next_w = q.w
		}
		if f.body_w == 0 do f.body_w, f.next_w = max(120, q.w), max(120, q.w)

		g := SPLIT_GAP * vis.gap_sp.value
		s := f.sp[4].value
		pr := Rect{f.sp[0].value + g * 0.5 * s, f.sp[1].value + g * 0.5 * s, max(0, f.sp[2].value - g), max(0, f.sp[3].value - g)}
		if !f.moving && g == 0 do pr = {math.round(pr.x), math.round(pr.y), math.round(pr.w), math.round(pr.h)}
		split_pane_place(vis, pi, pr, f.body_w, hdr_h, split_pane_comp_h(sp, vis, pi, comp_h))
		if pi != sp.focused do vis.pane_vp_rects[pi].h = max(0, vis.pane_vp_rects[pi].h - vis.pane_rest_pad[pi])
	}
	for &f, i in vis.frames do if f.key != 0 && !used[i] && !(h.on && f.key == h.key) do split_frame_drop(&f)

	if staged && vis.lay.has[h.held] {
		r := vis.lay.r[h.held]
		to := [4]f32{ox + (r.x + SPLIT_GAP * 0.5) * c, oy + (r.y + SPLIT_GAP * 0.5) * c, (r.w - SPLIT_GAP) * c, (r.h - SPLIT_GAP) * c}
		for k in 0 ..< 4 {
			if snap || vis.hole_a.value < 0.05 do vis.hole_sp[k] = spring_init(to[k])
			else do vis.hole_sp[k].target = to[k]
		}
		vis.hole_a.target = 1
	} else do vis.hole_a.target = 0

	for k in 0 ..< MAX_SPLIT_PANES {
		vis.pane_seam_r[k], vis.seam_line[k] = {}, {}
		if k >= vis.lay.n || staged || big_pi >= 0 do continue
		v := &vis.lay.seams[k]
		vis.seam_col[k] = !v.row
		if v.row {
			// A side-by-side divider starts under the toolbar row: the row runs unbroken across panes.
			y0 := sheet.y + v.a + (v.a <= 0.5 ? hdr_h : 0)
			vis.pane_seam_r[k] = seam_grab_x(sheet.x + v.pos, y0, sheet.y + v.b - y0)
			vis.seam_line[k] = Rect{sheet.x + v.pos, y0, 1.0, sheet.y + v.b - y0}
		} else {
			vis.pane_seam_r[k] = seam_grab_y(sheet.y + v.pos, sheet.x + v.a, v.b - v.a)
			vis.seam_line[k] = Rect{sheet.x + v.a, sheet.y + v.pos, v.b - v.a, 1.0}
		}
	}
}

// The parts of a pane drawn at `pr`. The message box takes the width there is; the lines keep theirs.
split_pane_place :: proc(vis: ^Split_Visual_State, pi: int, pr: Rect, body_w, hdr_h, comp_h: f32) {
	vis.pane_rects[pi] = pr
	_, vis.pane_body_w[pi] = chat_lane_column(0, body_w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN) // chat_column.odin
	col_x, col_w := chat_lane_column(pr.x, pr.w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
	pcr := Rect{col_x, pr.y + pr.h - comp_h - 16.0, col_w, comp_h}
	vis.pane_comp_rects[pi] = pcr
	vis.pane_vp_rects[pi] = Rect{pr.x, pr.y + hdr_h + 1.0, pr.w, max(0, pcr.y - (pr.y + hdr_h + 1.0) - 10.0)}
}

// Where the lines of pane `pi` start: centred, and from the left margin once the pane is narrower than they are.
split_body_x :: proc(vis: ^Split_Visual_State, pi: int) -> f32 {
	pr, w := vis.pane_rects[pi], vis.pane_body_w[pi]
	side := (pr.w - w) * 0.5
	return pr.x + (side < CHAT_PANE_COL_MARGIN && pr.w >= CHAT_PANE_COL_MIN ? CHAT_PANE_COL_MARGIN : side)
}

// The room under a pane's title for what isn't a chat, at the width it keeps.
split_body_rect :: proc(vis: ^Split_Visual_State, pi: int, hdr_h: f32) -> Rect {
	pr := vis.pane_rects[pi]
	r := Rect{pr.x, pr.y + hdr_h + 1.0, pr.w, max(0, pr.h - hdr_h - 1.0)}
	if f := split_frame_of(vis, split_key(vis.shown, pi)); f != nil && (f.moving || vis.grab.n > 0 || vis.gap_sp.value > 0) && f.body_w > 0 do r.w = f.body_w
	return skin_page_rect(r) // skin_blades.odin
}

// A terminal keeps its rows and columns until its pane is where it stays.
split_holds_size :: proc(vis: ^Split_Visual_State, pi: int) -> bool {
	if vis.gap_sp.value > 0 || vis.gap_sp.target > 0 || (vis.grab.n > 0 && vis.grab_at > 0) || vis.pane_folded[pi] do return true
	f := split_frame_of(vis, split_key(vis.shown, pi))
	return f != nil && f.moving
}

// Once a frame, before the layout. True while anything moves.
split_motion_step :: proc(app: ^App_State, dt: f32) -> (anim: bool) {
	vis := &app.split_vis
	vis.live = true
	anim |= spring_step(&vis.gap_sp, dt, SPLIT_DUR, eps = 0.002)
	anim |= spring_step(&vis.hole_a, dt, 0.12)
	for &s in vis.hole_sp do anim |= spring_step(&s, dt, SPLIT_DUR, eps = SPRING_EPS_PX)
	for &f in vis.frames {
		if f.key == 0 do continue
		for &s, k in f.sp do anim |= spring_step(&s, dt, SPLIT_DUR, eps = k == 4 ? 0.0005 : SPRING_EPS_PX)
		if f.fade >= 0 {
			f.fade += dt
			anim = true
			if f.fade > 0.15 {
				f.fade = -1
				delete(f.old)
				f.old = nil
			}
		}
	}
	if vis.grab.n > 0 && vis.grab_at > 0 {
		left := SPLIT_REST - (app.elapsed_sec - vis.grab_at)
		if left <= 0 do vis.grab_at = 0
		else do diri_os_request_render_after(left * 1000 + 2)
	}
	split_solo_tick(app) // split_hold.odin
	return
}

// Something still has to move after this frame's layout.
split_motion_busy :: proc(vis: ^Split_Visual_State) -> bool {
	for &f in vis.frames {
		if f.key == 0 do continue
		if f.fade >= 0 || f.next_w != f.body_w do return true
		for &s in f.sp do if s.value != s.target do return true
	}
	return vis.gap_sp.value != vis.gap_sp.target || vis.hole_a.value != vis.hole_a.target
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// Panes in the order they are drawn: the one just let go last.
split_draw_order :: proc(vis: ^Split_Visual_State, sp: ^Split_Tab, at: int) -> int {
	top := -1
	for pi in 0 ..< sp.pane_count do if f := split_frame_of(vis, split_key(sp, pi)); f != nil && f.lands do top = pi
	if top < 0 do return at
	return at == sp.pane_count - 1 ? top : at < top ? at : at + 1
}

Split_Pane_Draw :: struct {
	q0:   i32,
	clip: Rect,
	s:    f32,
	on:   bool, // moving or apart: drawn as its own sheet
}

// Is pane `pi` drawn at all this frame? One in hand over the list is its row there.
split_pane_shows :: proc(app: ^App_State, sp: ^Split_Tab, pi: int) -> bool {
	vis := &app.split_vis
	if vis.hold.on && split_key(sp, pi) == vis.hold.key do return split_hold_is_card(app)
	if !vis.pane_on[pi] do return false
	pr := vis.pane_rects[pi]
	if pr.w < 1 || pr.h < 1 do return false
	s := vis.sheet
	return pr.x < s.x + s.w && pr.x + pr.w > s.x && pr.y < s.y + s.h && pr.y + pr.h > s.y
}

// Drawn as a sheet of its own: on its way, stepped back, or in hand.
split_pane_apart :: proc(vis: ^Split_Visual_State, sp: ^Split_Tab, pi: int) -> bool {
	f := split_frame_of(vis, split_key(sp, pi))
	return f != nil && (f.moving || vis.gap_sp.value > 0 || (vis.hold.on && f.key == vis.hold.key))
}

// `again`: more of a pane whose ground is drawn already.
split_pane_begin :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, sp: ^Split_Tab, pi: int, th: ^Theme, again := false) -> (d: Split_Pane_Draw) {
	f := split_frame_of(vis, split_key(sp, pi))
	d = {q0 = dl.count, clip = dl.clip, s = 1}
	if f == nil do return
	d.s = f.sp[4].value
	held := vis.hold.on && f.key == vis.hold.key
	d.on = split_pane_apart(vis, sp, pi)
	if !d.on do return
	pr := vis.pane_rects[pi]
	k := clamp(vis.gap_sp.value, 0, 1)
	if held || abs(d.s - 1) > 0.0004 do dl.clip = {} // laid out at full size: the sheet's edge cuts it once it is small
	fill := surface_color(th, 1)
	if !again && (k > 0 || f.lands || held) {
		sk := theme_skin(th)
		prad := held ? skin_pane_radius(th, 12) : skin_pane_radius(th, 10) * k
		if f.lands && !held && sk.chrome_material != .Classic_Bevel {
			draw_shadow(dl, pr, prad, 22, 8, Color{0, 0, 0, (th.dark ? f32(0.4) : 0.14) * k})
		}
		fill[3] = held || f.lands ? 1 : fill[3] + (1 - fill[3]) * k // solid while apart: the gap moves under it
		if sk.chrome_material == .Classic_Bevel {
			skin_draw_bevel_box(dl, pr, fill, sk, sunken = false)
		} else {
			draw_rect(dl, pr, fill, prad, sk.id != .Default ? th.border_strong : Color{}, sk.id != .Default ? 1.0 : 0.0)
		}
	}
	_ = clip_push(dl, pr)
	return
}

// Ends pane `pi`: dims it when another has the focus, then moves what it drew to the size and place it is at.
split_pane_end :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, sp: ^Split_Tab, pi: int, d: Split_Pane_Draw, hdr_h: f32, th: ^Theme, again := false) {
	defer dl.clip = d.clip
	pr := vis.pane_rects[pi]
	if k := clamp(vis.gap_sp.value, 0, 1); !again && k < 1 && split_moving(vis) && !(vis.hold.on && split_key(sp, pi) == vis.hold.key) { // the lines between panes go as they part
		line := th.border
		line[3] *= 1 - k
		top := pr.y <= vis.sheet.y + 0.5 ? hdr_h : 0
		if pr.x > vis.sheet.x + 1 do draw_rect(dl, Rect{pr.x, pr.y + top, 1, pr.h - top}, line)
		if pr.y > vis.sheet.y + 1 do draw_rect(dl, Rect{pr.x, pr.y, pr.w, 1}, line)
	}
	if !d.on do return
	held := vis.hold.on && split_key(sp, pi) == vis.hold.key
	if pi != sp.focused && !held && !again && theme_skin(th).id == .Default {
		veil := surface_color(th, 1)
		veil[3] = th.dark ? 0.38 : 0.32
		draw_rect(dl, pr, veil, skin_pane_radius(th, 10) * clamp(vis.gap_sp.value, 0, 1))
	}
	if held {
		split_hold_keep(dl, vis, d.q0, pr, again) // drawn later, over everything
		return
	}
	if abs(d.s - 1) > 0.0004 do split_quads_scale(dl, d.q0, pr, {pr.x, pr.y, pr.w * d.s, pr.h * d.s}, d.s, d.clip)
}

// Quads q0.. as drawn at `from`, moved onto `to` at scale `s` and clipped to `box`.
split_quads_scale :: proc(dl: ^Draw_List, q0: i32, from, to: Rect, s: f32, box: Rect) {
	new_of := make([]i32, int(dl.count - q0), context.temp_allocator)
	w := q0
	for i in q0 ..< dl.count {
		q := dl.quads[i]
		new_of[i - q0] = -1
		if !split_quad_place(&q, from, to, s, box) do continue
		dl.quads[w] = q
		new_of[i - q0] = w
		w += 1
	}
	dl.count = w
	ca_marks_moved(dl, q0, new_of, from, to, s) // ca_marks.odin
}

split_quad_place :: proc(q: ^Quad, from, to: Rect, s: f32, box: Rect) -> bool {
	q.x, q.y = to.x + (q.x - from.x) * s, to.y + (q.y - from.y) * s
	q.w *= s
	q.h *= s
	q.corner_radius *= s
	q.shadow_blur *= s
	cl := box
	if q.clip_w > 0 && q.clip_h > 0 {
		r := Rect{to.x + (q.clip_x - from.x) * s, to.y + (q.clip_y - from.y) * s, q.clip_w * s, q.clip_h * s}
		cl = box.w > 0 ? rect_intersect(r, box) : r
		if cl.w <= 0 || cl.h <= 0 do return false
	}
	if cl.w > 0 && q.kind != 2 && (q.x > cl.x + cl.w || q.x + q.w < cl.x || q.y > cl.y + cl.h || q.y + q.h < cl.y) do return false
	q.clip_x, q.clip_y, q.clip_w, q.clip_h = cl.x, cl.y, cl.w, cl.h
	if q.fade_size > 0 {
		q.fade_y0 = to.y + (q.fade_y0 - from.y) * s
		q.fade_y1 = to.y + (q.fade_y1 - from.y) * s
		q.fade_size *= s
	}
	return true
}

// The chat lines of pane `pi` were drawn, q0.. : when they are about to break for another width these are kept,
// and for a moment they go as the new ones come.
split_body_drawn :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, sp: ^Split_Tab, pi: int, q0: i32) {
	f := split_frame_of(vis, split_key(sp, pi))
	if f == nil do return
	vp := vis.pane_vp_rects[pi]
	cx, by := vp.x + vp.w * 0.5, vp.y + vp.h
	if f.next_w != f.body_w {
		_, a := chat_lane_column(0, f.body_w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
		_, b := chat_lane_column(0, f.next_w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
		f.body_w = f.next_w
		if a == b do return
		clear(&f.old)
		for q in dl.quads[q0:dl.count] {
			q := q
			q.x -= cx
			q.clip_x -= cx
			q.y -= by
			q.clip_y -= by
			q.fade_size = 0
			append(&f.old, q)
		}
		f.fade = 0
		return
	}
	if f.fade < 0 do return
	a := clamp((f.fade - 0.05) / 0.1, 0, 1)
	for &q in dl.quads[q0:dl.count] {
		q.a *= a
		q.border_a *= a
	}
	o := clamp(1 - f.fade / 0.07, 0, 1)
	if o <= 0 do return
	for q in f.old {
		q := q
		q.x += cx
		q.y += by
		cl := rect_intersect(Rect{q.clip_x + cx, q.clip_y + by, q.clip_w, q.clip_h}, vp)
		if cl.w <= 0 || cl.h <= 0 do continue
		q.clip_x, q.clip_y, q.clip_w, q.clip_h = cl.x, cl.y, cl.w, cl.h
		q.a *= o
		q.border_a *= o
		draw_push(dl, q)
	}
}

// After the panes are drawn: what had no lines to fade is laid out anew right away.
split_bodies_settle :: proc(vis: ^Split_Visual_State) {
	for &f in vis.frames do f.body_w = f.next_w
}

// A pane with room for its title only: its icon, and the name when it lies flat.
split_draw_folded :: proc(dl: ^Draw_List, app: ^App_State, sp: ^Split_Tab, pi: int, th: ^Theme, mx, my: f32) {
	pr := app.split_vis.pane_rects[pi]
	ai := sp.panes[pi]
	tall := pr.w < pr.h
	cx, cy := pr.x + (tall ? pr.w * 0.5 : 21), pr.y + (tall ? toolbar_row_center_y() - app.split_vis.sheet.y : pr.h * 0.5)
	name := tr(app.locale, .Split_New_Session)
	if ai >= 0 && ai < app.agent_count {
		name = agent_title(&app.agents[ai], app.locale)
		split_draw_mark(dl, app, ai, cx, cy, th, th.text_muted)
	} else do draw_plus_icon(dl, cx, cy, th.text_muted, 4.5)
	hov := rect_contains(pr, mx, my)
	if tall do tip_hov(hov, pr, name, "", pi)
	else if pr.w > 80 do draw_text_ellipsized(dl, name, pr.x + 36, pr, pr.w - 50, 13, hov ? th.text_secondary : th.text_muted, .Regular)
}

// What a session is, or wants: ? when it waits for you, ! when it failed, a dot when it finished and you haven't
// looked, else its own icon.
split_draw_mark :: proc(dl: ^Draw_List, app: ^App_State, ai: int, cx, cy: f32, th: ^Theme, color: Color) {
	mark :: proc(dl: ^Draw_List, s: string, cx, cy: f32, c: Color) {
		w := measure_text(s, 14, .Medium)
		draw_text(dl, s, cx - w * 0.5, cy + 5, 14, c, .Medium)
	}
	on_band := blades_panel_theme(th) // skin_blades.odin
	#partial switch resolve_agent_status(&app.agents[ai]) {
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready: mark(dl, "?", cx, cy, skin_panel_tone(&on_band, th.status_waiting, true))
	case .Failed:    mark(dl, "!", cx, cy, skin_panel_tone(&on_band, skin_danger(TOOLBAR_DEL), true))
	case .Completed: draw_rect(dl, Rect{cx - 3.5, cy - 3.5, 7, 7}, color, 3.5)
	case .Working, .Connecting: draw_working_mark(dl, cx, cy, app.elapsed_sec, color)
	case .Left_On: draw_left_on_mark(dl, cx, cy, color, 0)
	case: draw_kind_icon(dl, app, ai, cx, cy, th, color)
	}
}

// The place the pane in hand would take.
split_draw_hole :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, th: ^Theme) {
	a := clamp(vis.hole_a.value, 0, 1)
	if a < 0.01 do return
	sk := theme_skin(th)
	hr := Rect{vis.hole_sp[0].value, vis.hole_sp[1].value, vis.hole_sp[2].value, vis.hole_sp[3].value}
	rad := skin_pane_radius(th, 10)
	if sk.id != .Default {
		sel := sk.selection_top
		fill := Color{sel[0], sel[1], sel[2], 0.14 * a}
		bdr  := Color{sel[0], sel[1], sel[2], 0.72 * a}
		draw_rect(dl, hr, fill, rad, bdr, sk.chrome_material == .Classic_Bevel ? 2.0 : 1.5)
		return
	}
	fill := th.hover_fill
	fill[3] *= a
	draw_rect(dl, hr, fill, rad)
}

// ── Dividers ─────────────────────────────────────────────────────────────────

split_hover_seams :: proc(vis: ^Split_Visual_State, x, y: f32, one: bool) -> int {
	if vis.grab.n > 0 do return vis.grab.n
	vis.hov, vis.hov_n = {}, 0
	if vis.hold.on || vis.seam_line[0].w == 0 || !rect_contains(vis.sheet, x, y) do return 0
	vis.hov, vis.hov_n = sx_seams_at(&vis.lay, x - vis.sheet.x, y - vis.sheet.y, one)
	for k in 0 ..< vis.lay.n do if vis.hov[k] && vis.seam_line[k].w <= 1 && y < vis.seam_line[k].y { // the titles' row is whole
		vis.hov[k] = false
		vis.hov_n -= 1
	}
	return vis.hov_n
}

split_grab_begin :: proc(app: ^App_State, sp: ^Split_Tab, x, y: f32) {
	vis := &app.split_vis
	if vis.hov_n == 0 do return
	split_past_push(app, split_active_index(app)) // split_hold.odin
	vis.grab_was = sp^
	vis.grab = {start = sx_from(sp), on = vis.hov, n = vis.hov_n, x = x - vis.sheet.x, y = y - vis.sheet.y}
	vis.grab.lay = sx_solve(&vis.grab.start, vis.sheet.w, vis.sheet.h, split_age(sp, vis))
	sx_grab_seed(&vis.grab)
	for k in 0 ..< vis.lay.n do if vis.hov[k] do vis.resizing_div = k
}

split_grab_move :: proc(app: ^App_State, sp: ^Split_Tab, x, y: f32, fine: bool) {
	vis := &app.split_vis
	if vis.grab.n == 0 do return
	t := sx_drag(&vis.grab, x - vis.sheet.x, y - vis.sheet.y, fine)
	sx_to(&t, sp)
	if vis.grab.tap do haptic(.Alignment) // haptics.odin: once, however many lines it brings there
	vis.grab_at = max(app.elapsed_sec, 0.001)
}

split_grab_end :: proc(app: ^App_State, sp: ^Split_Tab, back := false) {
	vis := &app.split_vis
	if vis.grab.n == 0 do return
	if back && sp.pane_count == vis.grab_was.pane_count {
		sp.nodes, sp.node_count = vis.grab_was.nodes, vis.grab_was.node_count
	}
	if back || sp.nodes == vis.grab_was.nodes do split_past_pop(app)
	vis.grab = {}
	vis.resizing_div = -1
}

// Double-click on a divider: its line shares its room equally. From the menu: the line the pane is in.
split_even_at :: proc(app: ^App_State, si, seam, pane: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	t := sx_from(sp)
	line := -1
	if seam >= 0 {
		lay := sx_solve(&t, max(1, app.split_vis.sheet.w), max(1, app.split_vis.sheet.h), split_age(sp, &app.split_vis))
		if seam < lay.n do line = lay.seams[seam].node
	} else do _, line, _ = sx_find(&t, pane)
	if line < 0 do return
	split_past_push(app, si)
	sx_even_line(&t, line)
	sx_to(&t, sp)
}

// ── The title row of a pane ──────────────────────────────────────────────────

// The pane whose title row is at a point.
split_header_at :: proc(app: ^App_State, si: int, x, y, hdr_h: f32) -> int {
	if si < 0 || app.split_vis.hold.staged do return -1
	sp, vis := &app.splits[si], &app.split_vis
	for pi in 0 ..< sp.pane_count {
		if !vis.pane_on[pi] do continue
		pr := vis.pane_rects[pi]
		if rect_contains(pr, x, y) && rect_contains(vis.sheet, x, y) do return (vis.pane_folded[pi] || y < pr.y + hdr_h) ? pi : -1
	}
	return -1
}

SPLIT_TITLE_GAP :: f32(28)

// Whether a press on pane `pi`'s title is on the pane (hold, double-click to make it big) or on the window. The top
// row is where a window is taken hold of, so up there only the icon and the name are the pane; further down nothing
// competes and the whole title is.
split_title_holds :: proc(app: ^App_State, si, pi: int, x: f32) -> bool {
	vis, sp := &app.split_vis, &app.splits[si]
	if vis.pane_folded[pi] || vis.pane_rects[pi].y > vis.sheet.y + 0.5 do return true
	if split_is_draft(sp, pi) {
		n := vis.draft_name[pi]
		return x >= n.x && x < n.x + n.w + 4
	}
	s := &g_bc.slots[pi]
	if sp.panes[pi] < 0 || s.agent != sp.panes[pi] || s.lay.n == 0 do return false
	first, name := s.lay.crumbs[0].r, s.lay.crumbs[s.lay.n - 1].r
	return (x >= first.x - TOOLBAR_MARK_W - 6 && x < first.x) || (x >= name.x && x < name.x + name.w + 4)
}

// The map of the split, in the title of the one pane that fills the sheet.
@(private = "file")
split_title_map :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, sheet: Rect) -> Rect {
	if !split_is_big(sp, vis) do return {}
	c := toolbar_pane_close(sheet, sheet, vis.corner_r)
	return {c.x - 4 - 34, c.y + 1, 34, 26}
}

split_title_right :: proc(vis: ^Split_Visual_State, sp: ^Split_Tab, pr, sheet, corner: Rect) -> f32 {
	return toolbar_pane_right(pr, sheet, corner) - (split_is_big(sp, vis) ? 40 : 0)
}

// The right end of pane `pi`'s title: ✕, and the map while it is big.
split_draw_title_end :: proc(dl: ^Draw_List, app: ^App_State, si, pi: int, sheet: Rect, hdr_h: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	vis, sp := &app.split_vis, &app.splits[si]
	pr := vis.pane_rects[pi]
	mx := blocked || (vis.hold.on && !vis.hold.in_list) ? f32(-1e6) : mx
	if m := split_title_map(sp, vis, sheet); m.w > 0 && pi == sp.focused {
		if hit := split_draw_map(dl, app, si, {m.x + 4, m.y + 4, m.w - 8, m.h - 8}, th, mx, my); hit >= 0 && hit < sp.pane_count {
			ai := sp.panes[hit]
			tip_hov(true, m, ai >= 0 && ai < app.agent_count ? agent_title(&app.agents[ai], app.locale) : tr(app.locale, .Split_New_Session), "", hit)
		}
	}
	r := toolbar_pane_close(pr, sheet, vis.corner_r)
	hov := rect_contains(r, mx, my)
	br := rect_inset(r, 2.0)
	if theme_skin(th).chrome_material == .Classic_Bevel {
		bw := min(r.w, f32(20.0))
		bh := min(r.h, f32(18.0))
		br = Rect{r.x + (r.w - bw) * 0.5, r.y + (r.h - bh) * 0.5, bw, bh}
	}
	if !skin_draw_button(dl, br, 5.0, th, .Toolbar_Icon, hov, false, -1.0) {
		if hov do draw_rect(dl, r, th.hover_fill, 7)
	}
	draw_close_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, skin_is_blades(th) ? skin_titlebar_fg(th, th.text) : (hov || theme_skin(th).button_style != .Flat) ? th.text : th.text_muted)
	tip_hov(hov, r, tr(app.locale, .Ctx_Close_Session), keys_symbols(.Tab_Close), pi)
}

split_over_map :: proc(app: ^App_State, si: int, sheet: Rect, x, y: f32) -> bool {
	return rect_contains(split_title_map(&app.splits[si], &app.split_vis, sheet), x, y)
}

split_map_click :: proc(app: ^App_State, si: int, sheet: Rect, x, y: f32) -> bool {
	m := split_title_map(&app.splits[si], &app.split_vis, sheet)
	if !rect_contains(m, x, y) do return false
	hit := split_draw_map(nil, app, si, {m.x + 4, m.y + 4, m.w - 8, m.h - 8}, nil, x, y)
	if hit >= 0 && hit < app.splits[si].pane_count do focus_split_pane(app, si, hit) // the view goes with it
	return true
}

// Over a button in a pane's title.
split_title_button_at :: proc(app: ^App_State, si: int, sheet: Rect, hdr_h, x, y: f32) -> bool {
	pi := split_header_at(app, si, x, y, hdr_h)
	if pi < 0 do return false
	if app.split_vis.pane_folded[pi] do return true
	return rect_contains(toolbar_pane_close(app.split_vis.pane_rects[pi], sheet, app.split_vis.corner_r), x, y) || rect_contains(split_title_map(&app.splits[si], &app.split_vis, sheet), x, y)
}

// Under the panes while they are apart, and the place the one in hand would take.
split_draw_ground :: proc(dl: ^Draw_List, vis: ^Split_Visual_State, sheet: Rect, th: ^Theme) {
	k := clamp(vis.gap_sp.value, 0, 1)
	if k <= 0 do return
	if theme_skin(th).chrome_material != .Flat && k > 0.98 {
		_ = skin_draw_chrome_backdrop(dl, sheet, th, skin_sheet_radius(th), 0)
	} else {
		c := surface_color(th, 0)
		c[3] = k
		draw_rect(dl, sheet, c, skin_sheet_radius(th))
	}
	split_draw_hole(dl, vis, th)
}

// A pane's part of the menu on its title or its row.
split_ctx_items :: proc(app: ^App_State, si, pi: int, out: []Ctx_Menu_Item, n: ^int) {
	add :: proc(out: []Ctx_Menu_Item, n: ^int, act: Ctx_Action, label: string) {
		if n^ >= len(out) do return
		out[n^] = {act, label, false, 0}
		n^ += 1
	}
	sp := &app.splits[si]
	if sp.pane_count < 2 do return
	if split_active_index(app) == si do add(out, n, .Pane_Big, tr(app.locale, split_is_big(sp, &app.split_vis) ? .Ctx_Pane_All : .Ctx_Pane_Big))
	add(out, n, .Pane_Even, tr(app.locale, .Ctx_Pane_Even))
	add(out, n, .Unsplit_Pane, tr(app.locale, .Ctx_Unsplit_Pane))
}

// The menu on a split's map: what is done to all of it.
split_whole_ctx_items :: proc(app: ^App_State, si: int, out: []Ctx_Menu_Item, n: ^int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active || app.splits[si].pane_count < 2 do return
	sp := &app.splits[si]
	t := sx_from(sp)
	items: [5]Ctx_Menu_Item
	k := 0
	if split_active_index(app) == si && split_is_big(sp, &app.split_vis) {
		items[k] = {.Pane_Big, tr(app.locale, .Ctx_Pane_All), false, 0}
		k += 1
	}
	items[k] = {.Split_Turn, tr(app.locale, t.nodes[t.root].dir == .Row ? .Ctx_Split_Stack : .Ctx_Split_Side), false, 0}
	k += 1
	if !split_is_even(&t) {
		items[k] = {.Pane_Even, tr(app.locale, .Ctx_Pane_Even), false, 0}
		k += 1
	}
	items[k] = {.Split_Apart, tr(app.locale, .Ctx_Split_Apart), false, 0}
	k += 1
	if split_first_agent(app, si) >= 0 {
		items[k] = {.Close_Session, tr(app.locale, .Ctx_Close_All_Sessions), true, 0}
		k += 1
	}
	n^ += copy(out[n^:], items[:k])
}

// Every line of it shares its room equally, and nothing is folded.
@(private = "file")
split_is_even :: proc(t: ^Sx_Tree) -> bool {
	for &nd in t.nodes[:t.count] do if nd.dir != .Leaf {
		for k in 0 ..< int(nd.n) {
			kid := &t.nodes[nd.kids[k]]
			if kid.fold || abs(kid.w - t.nodes[nd.kids[0]].w) > 0.004 do return false
		}
	}
	return true
}

split_whole_ctx_run :: proc(app: ^App_State, si: int, act: Ctx_Action) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	shown := split_active_index(app) == si
	#partial switch act {
	case .Pane_Big:
		if shown do split_toggle_big(app, si, sp.focused)
	case .Split_Turn, .Pane_Even:
		split_past_push(app, si) // split_hold.odin
		if shown do app.split_vis.big = 0
		t := sx_from(sp)
		for i in 0 ..< t.count {
			nd := &t.nodes[i]
			if nd.dir == .Leaf do continue
			if act == .Pane_Even do sx_even_line(&t, i)
			else do nd.dir = nd.dir == .Row ? .Column : .Row
		}
		sx_to(&t, sp)
	case .Split_Apart:
		split_take_apart(app, si)
	case .Close_Session:
		ids: [MAX_SPLIT_PANES]Sbsel_Id
		n := 0
		for p in sp.panes[:sp.pane_count] do if p >= 0 && p < app.agent_count {
			sbsel_id_set(&ids[n], agent_id(&app.agents[p]))
			n += 1
		}
		sbc_close(app, ids[:n]) // sidebar_close.odin
	}
	sbg_mark_dirty(app, true)
}

// Every session goes on by itself; the one with the focus stays on screen. ⌘Z puts the split back.
split_take_apart :: proc(app: ^App_State, si: int) {
	sp := &app.splits[si]
	shown := split_active_index(app) == si
	split_past_push(app, si)
	save_current_scroll_positions(app)
	if shown do app.split_vis.big = 0
	for pi := sp.pane_count - 1; pi >= 0; pi -= 1 {
		if shown && pi == sp.focused do continue
		if split_is_draft(sp, pi) do home_draft_take_pane(app, sp.draft_serial[pi], sp.draft_group[pi], true) // home_drafts.odin
		split_drop_pane(sp, pi, shown ? &app.split_vis : nil)
	}
	if !shown do app.splits[si] = {} // on screen: once the last one fills the sheet (split_solo_tick)
}

// ── Names ────────────────────────────────────────────────────────────────────

// A title that doesn't fit, when another in its split starts the same: what they share goes from the middle, so
// the two can be told apart. Cut at a word.
split_short_name :: proc(app: ^App_State, idx: int, title: string, max_w, pt: f32, style: Font_Style) -> string {
	if measure_text(title, pt, style) <= max_w do return title
	si, _ := find_split_for_agent(app, idx)
	if si < 0 do return title
	cut, _ := text_fit_prefix(title, max_w - measure_text("…", pt, style), pt, style)
	same := false
	for p in app.splits[si].panes[:app.splits[si].pane_count] do if p >= 0 && p != idx && p < app.agent_count {
		o := agent_title(&app.agents[p], app.locale)
		same ||= o != title && len(o) >= cut && o[:cut] == title[:cut]
	}
	if !same do return title
	// The end of it, from the start of a word, and as much of the beginning as still fits.
	best := title
	for i := len(title) - 1; i > 0; i -= 1 {
		if title[i - 1] != ' ' do continue
		tail := title[i:]
		tw := measure_text(tail, pt, style) + measure_text("… ", pt, style)
		if tw > max_w * 0.62 do break
		head, _ := text_fit_prefix(title, max_w - tw, pt, style)
		for head > 0 && title[head - 1] != ' ' do head -= 1
		if head == 0 || head >= i do continue
		best = fmt.tprintf("%s… %s", title[:head - 1], tail)
	}
	return best
}
