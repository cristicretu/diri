package diri

import "core:fmt"

// ── A project dragged into a space ───────────────────────────────────────────
// While a project is in hand the footer shows every space by name, and a new one, in place of the cost. Over one of them the project is a chip at the pointer, the list keeps its
// place open, and letting go sends it there: the chip goes into the mark and the others close up. A new
// one takes the owner's other projects too, as the chip then says (spaces_move).

SPACES_NEW :: SPACES_MAX + 1 // an aim

spaces_can_new :: proc(app: ^App_State, grp: int) -> bool {
	return g_spaces.n < SPACES_MAX && (grp < 0 || !sp_alone(app, grp))
}

@(private = "file")
sd_held :: proc(app: ^App_State) -> bool {
	d := &app.sb_drag
	if d.kind != .Group || !sb_drag_lifted(d) || d.src_idx < 0 || d.src_idx >= app.group_count || privacy_mode_active() do return false
	return spaces_on() || spaces_can_new(app, d.src_idx)
}

// Before the sidebar is laid out.
spaces_tray_step :: proc(app: ^App_State, dt: f32) -> bool {
	s := &g_spaces
	s.tray.target = sd_held(app) ? 1 : 0
	if sb_swipe_reduce_motion() do s.tray = spring_init(s.tray.target)
	return spring_step(&s.tray, dt, 0.18)
}

// Below the list with a project in hand: the list does not scroll for it.
spaces_drag_below :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	return sg.spaces_r.w > 0 && y >= sg.spaces_r.y && x >= sg.bounds.x && x < sg.bounds.x + sg.bounds.w && sd_held(app)
}

// What letting go at (x, y) would drop it on. Everything under the row counts as the row.
spaces_aim :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> int {
	if !spaces_drag_below(app, sg, x, y) do return 0
	grp := app.sb_drag.src_idx
	for r, k in spaces_item_rects(sg) {
		if k >= g_spaces.n do break
		if x < r.x + r.w do return k == spaces_of_group(grp) ? 0 : 1 + k
	}
	return spaces_can_new(app, grp) ? SPACES_NEW : 0
}

@(private = "file")
sd_chip_text :: proc(app: ^App_State, grp: int, to_new: bool) -> string {
	name := group_label(&app.groups[grp], app.locale)
	if to_new && grp < MAX_GROUPS {
		sp_offers(app)
		if i := int(g_spaces.offer_of[grp]) - 1; i >= 0 && g_spaces.offer[i].more > 0 do return fmt.tprintf("%s +%d", name, g_spaces.offer[i].more)
	}
	return name
}

// After the sidebar is laid out: follows the pointer. True while something moves.
spaces_drag_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom, mx, my, dt: f32) -> (moving: bool) {
	s := &g_spaces
	if s.was_on {
		s.was_on = false
		if s.go == 0 && s.dir == 0 do for g in 0 ..< min(app.group_count, MAX_GROUPS) do if sg.sbg.folder_vis[g] && s.was_y[g] != 0 {
			app.groups[g].y_off_sp.value += s.was_y[g] - sg.group_lbl_y[g]
			app.groups[g].y_off_sp.target = 0
			moving = true
		}
	}
	aim := spaces_aim(app, sg, mx, my)
	if aim != s.aim {
		s.aim = aim
		if aim != 0 do haptic(.Alignment)
	}
	for &l, k in s.lit {
		to := f32(aim == k + 1 ? 1 : 0)
		if l == to do continue
		l += (to - l) * ease_k(dt, 0.05)
		if abs(l - to) < 0.01 do l = to
		moving = true
	}
	s.carry.target = aim != 0 ? 1 : 0
	moving |= spring_step(&s.carry, dt, 0.14)
	if s.fly_to > 0 {
		if !spring_step(&s.fly, dt, 0.2) do s.fly_to = 0
		moving = true
	}
	if sb_drag_is_group(&app.sb_drag) && sb_drag_lifted(&app.sb_drag) {
		s.chip_g = app.sb_drag.src_idx
		if aim != 0 {
			w := min(36 + measure_text(sd_chip_text(app, s.chip_g, aim == SPACES_NEW), 13, .Medium) + 14, sg.bounds.w - 16)
			s.chip = Rect{clamp(mx - w * 0.5, sg.bounds.x + 8, sg.bounds.x + sg.bounds.w - 8 - w), min(my - 46, sg.spaces_r.y - 32), w, 32}
		}
	}
	return
}

// How much of the project is still shown in the list while it is over a space.
spaces_block_alpha :: proc() -> f32 {
	return 1 - clamp(g_spaces.carry.value, 0, 1)
}

// Let go. False: not over a space, the drag ends as before.
spaces_drop :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	s := &g_spaces
	aim := spaces_aim(app, sg, x, y)
	if aim == 0 do return false
	d := app.sb_drag
	// Its way down the list moved it past the others: that was not meant.
	s.was_y = {}
	n := min(sg.group_count, MAX_GROUPS)
	for g in 0 ..< n do if sg.sbg.folder_vis[g] do s.was_y[g] = sg.group_lbl_y[g]
	if d.src_idx != d.orig_idx {
		held := s.was_y[d.src_idx]
		for g := d.src_idx; g > d.orig_idx; g -= 1 do s.was_y[g] = s.was_y[g - 1]
		for g := d.src_idx; g < d.orig_idx; g += 1 do s.was_y[g] = s.was_y[g + 1]
		s.was_y[d.orig_idx] = held
		reorder_project_group_local(app, d.src_idx, d.orig_idx)
		s.grp_fp = 0
	}
	s.was_on = true
	app.sb_drag = {}
	spaces_move(app, d.orig_idx, aim == SPACES_NEW ? -1 : aim - 1)
	s.chip_g, s.aim, s.carry = d.orig_idx, 0, {}
	s.fly, s.fly_to = Spring{target = 1}, aim == SPACES_NEW ? s.n : aim
	s.lit = {}
	s.lit[s.fly_to - 1] = 1
	haptic(.Generic)
	diri_os_request_render()
	return true
}

// Over the whole sidebar, last.
spaces_draw_chip :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme) {
	s := &g_spaces
	if s.chip_g < 0 || s.chip_g >= app.group_count do return
	r, al := s.chip, clamp(s.carry.value, 0, 1)
	k := f32(1)
	if s.fly_to > 0 {
		if s.fly_to > s.n || sg.spaces_r.w <= 0 do return
		to := spaces_item_rects(sg)[s.fly_to - 1]
		t := clamp(s.fly.value, 0, 1)
		k = 1 - 0.6 * t
		cx := r.x + r.w * 0.5 + (to.x + SPACES_ITEM_W * 0.5 + 1 - r.x - r.w * 0.5) * t
		cy := r.y + r.h * 0.5 + (to.y + to.h * 0.5 - r.y - r.h * 0.5) * t
		w := r.w + (SPACES_MARK - r.w) * t
		h := r.h * k
		r = Rect{cx - w * 0.5, cy - h * 0.5, w, h}
		al = clamp((1 - t) * 1.6, 0, 1)
	} else if sb_drag_lifted(&app.sb_drag) { // out of its place in the list
		d := &app.sb_drag
		r.x += (d.cur_x - r.x) * (1 - al)
		r.y += (d.cur_y - r.y) * (1 - al)
	}
	if al <= 0.01 do return
	if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = r.h * 0.5, alpha = al, shadow_tier = 2) {
		draw_shadow(dl, r, r.h * 0.5, 16 * al, 6 * al, Color{0, 0, 0, (th.dark ? f32(0.46) : f32(0.16)) * al})
		surf, bdr := surface_color(th, 3), th.border_strong
		surf[3] *= al
		bdr[3] *= al
		draw_rect(dl, r, surf, r.h * 0.5, bdr, 1)
	}
	if s.fly_to > 0 && s.fly.value > 0.7 do return // too small for words
	old := clip_push(dl, r)
	q0 := dl.count
	sbg_draw_tile(dl, app, s.chip_g, r.x + 18, r.y + r.h * 0.5, th, 1)
	draw_text_ellipsized(dl, s.fly_to > 0 ? group_label(&app.groups[s.chip_g], app.locale) : sd_chip_text(app, s.chip_g, s.aim == SPACES_NEW), r.x + 34, r, s.fly_to > 0 ? 1e4 : max(0, r.w - 44), 13, th.text, .Medium)
	arrive_fade_since(dl, q0, s.fly_to > 0 ? clamp(1 - s.fly.value * 1.4, 0, 1) : al)
	dl.clip = old
}

// The project shown above (-1) or below (1) `grp`; -1 = none.
spaces_neighbour :: proc(app: ^App_State, grp, by: int) -> int {
	for g := grp + by; g >= 0 && g < app.group_count; g += by do if spaces_lists(g) do return g
	return -1
}
