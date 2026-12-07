package diri

import "core:fmt"
import "core:strings"

MAX_SPLITS      :: 8
MAX_SPLIT_PANES :: 4

Split_Drop_Side :: enum {
	None,
	Left,
	Right,
}

Split_Tab :: struct {
	active:      bool,
	pane_ids:    [MAX_SPLIT_PANES][64]u8,
	pane_id_len: [MAX_SPLIT_PANES]int,
	panes:       [MAX_SPLIT_PANES]int, // Live indices into app.agents
	weights:     [MAX_SPLIT_PANES]f32, // Normalized horizontal width proportions (sum = 1.0)
	pane_count:  int,
	focused:     int,                  // Active pane [0 ..< pane_count]
}

Split_Visual_State :: struct {
	morph_sp:        Spring,          // 0.0 = sidebar pill -> 1.0 = mini floating preview card
	drop_side:       Split_Drop_Side, // Active drop half over workspace sheet
	zone_x_sp:       Spring,          // Slides smoothly between Left and Right halves
	zone_w_sp:       Spring,
	zone_alpha_sp:   Spring,
	zone_has_pos:    bool,
	lag_x_sp:        Spring,          // Follow-through inner lag (Dia / Raphael Salaja feel!)
	lag_y_sp:        Spring,
	pane_scrolls:    [MAX_SPLIT_PANES]Scroll_Area,
	pane_auto_scroll:[MAX_SPLIT_PANES]bool,
	pane_close_r:    [MAX_SPLIT_PANES]Rect,
	pane_rects:      [MAX_SPLIT_PANES]Rect,
	pane_vp_rects:   [MAX_SPLIT_PANES]Rect,
	pane_comp_rects: [MAX_SPLIT_PANES]Rect,
	pane_seam_r:     [MAX_SPLIT_PANES]Rect, // Interactive 8pt resize seams between pane i and i+1
	resizing_div:    int,                   // -1 when idle, else divider index [0 ..< pane_count - 1]
	hover_split_idx: int,                   // Split pill currently hovered in sidebar (-1 = none)
	hover_split_r:   Rect,
	hover_card_sp:   Spring,
}

split_reset_weights :: proc(sp: ^Split_Tab) {
	if sp.pane_count <= 0 do return
	w := 1.0 / f32(sp.pane_count)
	for i in 0 ..< sp.pane_count {
		sp.weights[i] = w
	}
}

split_normalize_weights :: proc(sp: ^Split_Tab) {
	if sp.pane_count <= 0 do return
	sum: f32 = 0
	for i in 0 ..< sp.pane_count {
		if sp.weights[i] <= 0.01 {
			split_reset_weights(sp)
			return
		}
		sum += sp.weights[i]
	}
	if sum <= 0.001 {
		split_reset_weights(sp)
		return
	}
	for i in 0 ..< sp.pane_count {
		sp.weights[i] /= sum
	}
}

split_compute_pane_layout :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, sheet: Rect, hdr_h, comp_h: f32, right_reserve: f32 = -1) {
	if !sp.active || sp.pane_count <= 0 do return
	// The last pane's close button steps left of the global sidebar toggle (right-side sidebar).
	reserve := right_reserve >= 0 ? right_reserve : split_header_right_reserve(g_app.sidebar_side)
	split_normalize_weights(sp)
	sp.focused = clamp(sp.focused, 0, sp.pane_count - 1)

	cx := sheet.x
	for pi in 0 ..< sp.pane_count {
		pw := (pi == sp.pane_count - 1) ? max(120.0, (sheet.x + sheet.w) - cx) : max(120.0, sheet.w * sp.weights[pi])
		pr := Rect{cx, sheet.y, pw, sheet.h}
		vis.pane_rects[pi] = pr
		vis.pane_close_r[pi] = Rect{pr.x + pr.w - 34.0 - (pi == sp.pane_count - 1 ? reserve : 0), sheet.y + (hdr_h - 24.0) * 0.5, 24.0, 24.0}
		col_w := min(max(160.0, pr.w - 36.0), 540.0)
		col_x := pr.x + (pr.w - col_w) * 0.5
		pcr := Rect{col_x, pr.y + pr.h - comp_h - 16.0, col_w, comp_h}
		vis.pane_comp_rects[pi] = pcr
		vis.pane_vp_rects[pi] = Rect{pr.x, pr.y + hdr_h + 1.0, pr.w, max(0, pcr.y - (pr.y + hdr_h + 1.0) - 10.0)}
		if pi < sp.pane_count - 1 {
			vis.pane_seam_r[pi] = Rect{pr.x + pr.w - 4.0, sheet.y + 8.0, 8.0, max(0, sheet.h - 16.0)}
		}
		cx += pw
	}
}

// Drag divider `div_idx` between pane `div_idx` and `div_idx + 1` smoothly 1:1 with pointer X!
split_resize_divider :: proc(sp: ^Split_Tab, sheet: Rect, div_idx: int, mouse_x: f32) {
	if !sp.active || div_idx < 0 || div_idx >= sp.pane_count - 1 || sheet.w < 100.0 do return
	split_normalize_weights(sp)

	// Sum of weights before `div_idx`
	prefix: f32 = 0
	for i in 0 ..< div_idx {
		prefix += sp.weights[i]
	}
	pair_sum := sp.weights[div_idx] + sp.weights[div_idx + 1]
	min_frac := min(pair_sum * 0.45, max(0.16, 210.0 / sheet.w))

	target_frac := (mouse_x - sheet.x) / sheet.w
	new_left := clamp(target_frac - prefix, min_frac, pair_sum - min_frac)
	sp.weights[div_idx] = new_left
	sp.weights[div_idx + 1] = pair_sum - new_left
}

split_pane_id :: proc(sp: ^Split_Tab, pi: int) -> string {
	if pi < 0 || pi >= sp.pane_count do return ""
	n := sp.pane_id_len[pi]
	if n <= 0 do return ""
	return string(sp.pane_ids[pi][:n])
}

split_set_pane_id :: proc(sp: ^Split_Tab, pi: int, id: string) {
	if pi < 0 || pi >= MAX_SPLIT_PANES do return
	n := min(len(id), len(sp.pane_ids[pi]))
	if n > 0 do copy(sp.pane_ids[pi][:n], id[:n])
	sp.pane_id_len[pi] = n
}

find_split_for_agent :: proc(app: ^App_State, agent_idx: int) -> (split_idx: int, pane_pos: int) {
	if agent_idx < 0 || agent_idx >= app.agent_count do return -1, -1
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			if sp.panes[pi] == agent_idx do return si, pi
		}
	}
	return -1, -1
}

split_primary_group :: proc(app: ^App_State, si: int) -> int {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active || app.splits[si].pane_count == 0 do return 0
	p0 := app.splits[si].panes[0]
	if p0 >= 0 && p0 < app.agent_count do return app.agents[p0].group
	return 0
}

split_sync_ids_from_agents :: proc(app: ^App_State) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if ai >= 0 && ai < app.agent_count {
				split_set_pane_id(sp, pi, agent_id(&app.agents[ai]))
			}
		}
	}
}

split_resolve_after_daemon_sync :: proc(app: ^App_State) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		new_cnt := 0
		new_focused := 0
		for pi in 0 ..< sp.pane_count {
			pid := split_pane_id(sp, pi)
			found := -1
			if len(pid) > 0 {
				for ai in 0 ..< app.agent_count {
					if agent_id(&app.agents[ai]) == pid {
						found = ai
						break
					}
				}
			} else if sp.panes[pi] >= 0 && sp.panes[pi] < app.agent_count {
				found = sp.panes[pi]
			}
			if found >= 0 {
				if pi == sp.focused do new_focused = new_cnt
				sp.panes[new_cnt] = found
				split_set_pane_id(sp, new_cnt, agent_id(&app.agents[found]))
				new_cnt += 1
			}
		}
		sp.pane_count = new_cnt
		if sp.pane_count < 2 {
			sp^ = Split_Tab{}
		} else {
			sp.focused = clamp(new_focused, 0, sp.pane_count - 1)
		}
	}
}

split_on_agent_closed :: proc(app: ^App_State, closed_idx: int) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		new_cnt := 0
		new_focused := 0
		for pi in 0 ..< sp.pane_count {
			p := sp.panes[pi]
			if p == closed_idx do continue
			if p > closed_idx do p -= 1
			if pi == sp.focused do new_focused = new_cnt
			sp.panes[new_cnt] = p
			sp.pane_ids[new_cnt] = sp.pane_ids[pi]
			sp.pane_id_len[new_cnt] = sp.pane_id_len[pi]
			new_cnt += 1
		}
		sp.pane_count = new_cnt
		if sp.pane_count < 2 {
			sp^ = Split_Tab{}
		} else {
			sp.focused = clamp(new_focused, 0, sp.pane_count - 1)
		}
	}
}

split_on_agent_reordered :: proc(app: ^App_State, src_idx, ins_idx: int) {
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		for pi in 0 ..< sp.pane_count {
			p := sp.panes[pi]
			if p == src_idx {
				p = ins_idx
			} else {
				if p > src_idx do p -= 1
				if p >= ins_idx do p += 1
			}
			sp.panes[pi] = p
		}
	}
}

split_remove_pane :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	save_current_scroll_positions(app)
	sp := &app.splits[si]
	if pi < 0 || pi >= sp.pane_count do return

	removed_agent := sp.panes[pi]
	for j := pi; j < sp.pane_count - 1; j += 1 {
		sp.panes[j] = sp.panes[j + 1]
		sp.pane_ids[j] = sp.pane_ids[j + 1]
		sp.pane_id_len[j] = sp.pane_id_len[j + 1]
		app.split_vis.pane_scrolls[j] = app.split_vis.pane_scrolls[j + 1]
	}
	sp.pane_count -= 1

	if sp.pane_count < 2 {
		rem := (sp.pane_count == 1) ? sp.panes[0] : -1
		sp^ = Split_Tab{}
		if app.active_agent == removed_agent && rem >= 0 && rem < app.agent_count {
			select_agent(app, rem)
		}
		return
	}
	split_reset_weights(sp)
	sp.focused = clamp(sp.focused, 0, sp.pane_count - 1)
	if app.active_agent == removed_agent {
		select_agent(app, sp.panes[sp.focused])
	}
}

// Add `dragged_idx` onto the Left or Right side of the current active workspace (forming or extending a Dia Split Tab!)
split_add_session :: proc(app: ^App_State, dragged_idx: int, side: Split_Drop_Side) -> bool {
	if side == .None || dragged_idx < 0 || dragged_idx >= app.agent_count do return false
	anchor := app.active_agent
	if anchor < 0 || anchor >= app.agent_count || anchor == dragged_idx do return false
	save_current_scroll_positions(app)

	// Check if anchor already lives in a split
	asi, _ := find_split_for_agent(app, anchor)
	dsi, dpi := find_split_for_agent(app, dragged_idx)

	// If dragged session was in a DIFFERENT split, detach it from there first
	if dsi >= 0 && dsi != asi {
		split_remove_pane(app, dsi, dpi)
		asi, _ = find_split_for_agent(app, anchor)
		dsi, dpi = -1, -1
	}

	if asi >= 0 {
		sp := &app.splits[asi]
		// Already in this split -> move to Left (0) or Right (end)
		if dsi == asi && dpi >= 0 {
			for j := dpi; j < sp.pane_count - 1; j += 1 {
				sp.panes[j] = sp.panes[j + 1]
				sp.pane_ids[j] = sp.pane_ids[j + 1]
				sp.pane_id_len[j] = sp.pane_id_len[j + 1]
			}
			sp.pane_count -= 1
		}
		if sp.pane_count >= MAX_SPLIT_PANES do return false
		if side == .Left {
			for j := sp.pane_count; j > 0; j -= 1 {
				sp.panes[j] = sp.panes[j - 1]
				sp.pane_ids[j] = sp.pane_ids[j - 1]
				sp.pane_id_len[j] = sp.pane_id_len[j - 1]
				app.split_vis.pane_scrolls[j] = app.split_vis.pane_scrolls[j - 1]
			}
			sp.panes[0] = dragged_idx
			split_set_pane_id(sp, 0, agent_id(&app.agents[dragged_idx]))
			app.split_vis.pane_scrolls[0] = {}
			app.split_vis.pane_auto_scroll[0] = true
			sp.pane_count += 1
			sp.focused = 0
		} else {
			idx := sp.pane_count
			sp.panes[idx] = dragged_idx
			split_set_pane_id(sp, idx, agent_id(&app.agents[dragged_idx]))
			app.split_vis.pane_scrolls[idx] = {}
			app.split_vis.pane_auto_scroll[idx] = true
			sp.pane_count += 1
			sp.focused = idx
		}
		split_reset_weights(sp)
		select_agent(app, dragged_idx)
		return true
	}

	// Create a new Split_Tab pairing `dragged_idx` and `anchor`!
	free_si := -1
	for si in 0 ..< MAX_SPLITS {
		if !app.splits[si].active {
			free_si = si
			break
		}
	}
	if free_si < 0 do return false

	sp := &app.splits[free_si]
	sp^ = Split_Tab{active = true, pane_count = 2}
	if side == .Left {
		sp.panes[0] = dragged_idx
		sp.panes[1] = anchor
		sp.focused = 0
	} else {
		sp.panes[0] = anchor
		sp.panes[1] = dragged_idx
		sp.focused = 1
	}
	split_reset_weights(sp)
	split_sync_ids_from_agents(app)
	app.split_vis.pane_scrolls = {}
	restore_split_scroll_positions(app, free_si)
	select_agent(app, dragged_idx)
	return true
}

// Helper: find Store_Thread for any sidebar agent index (returns nil for .Terminal panes!)
app_store_thread_for_agent :: proc(app: ^App_State, agent_idx: int) -> ^Store_Thread {
	if !app.client.has_state || agent_idx < 0 || agent_idx >= app.agent_count do return nil
	if app.agents[agent_idx].kind != .Chat do return nil
	aid := agent_id(&app.agents[agent_idx])
	if len(aid) > 0 {
		if ti := store_find_thread(&app.client.state, aid); ti >= 0 {
			return &app.client.state.threads[ti]
		}
		return nil
	}
	if agent_idx < len(app.client.state.threads) {
		return &app.client.state.threads[agent_idx]
	}
	return nil
}

// ── Dia-Style Unified Split Pill in Sidebar (Screenshots #2 & #3!) ───────────

split_segment_rect :: proc(pill_r: Rect, pane_count, pi: int) -> Rect {
	cnt := max(1, pane_count)
	pad: f32 = 2.0
	inner_w := max(20.0, pill_r.w - pad * 2)
	seg_w := inner_w / f32(cnt)
	return Rect{pill_r.x + pad + f32(pi) * seg_w, pill_r.y + pad, seg_w, max(16.0, pill_r.h - pad * 2)}
}

split_segment_close_rect :: proc(seg_r: Rect) -> Rect {
	return Rect{seg_r.x + seg_r.w - 18.0, seg_r.y + (seg_r.h - 16.0) * 0.5, 16.0, 16.0}
}

draw_sidebar_split_pill :: proc(
	dl: ^Draw_List,
	r: Rect,
	si: int,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
) -> bool {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return false
	sp := &app.splits[si]
	anim := false

	// Is this split currently active in the workspace?
	is_active_split := false
	for pi in 0 ..< sp.pane_count {
		if sp.panes[pi] == app.active_agent {
			is_active_split = true
			break
		}
	}
	pill_hov := !blocked && !app.sb_drag.active && rect_contains(r, mx, my)

	// Outer unified Dia container pill
	rad := r.h * 0.5
	bg := is_active_split ? th.active_fill : (pill_hov ? th.hover_fill : Color{th.hover_fill[0], th.hover_fill[1], th.hover_fill[2], th.hover_fill[3] * 0.72})
	bdr := is_active_split ? th.border_strong : th.border
	draw_rect(dl, r, bg, rad, bdr, 1.0)

	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if ai < 0 || ai >= app.agent_count do continue
		a := &app.agents[ai]
		seg := split_segment_rect(r, sp.pane_count, pi)
		seg_focused := is_active_split && (pi == sp.focused)
		seg_hov := pill_hov && rect_contains(seg, mx, my)

		if seg_focused {
			draw_rect(dl, seg, th.hover_fill, seg.h * 0.5)
		} else if seg_hov {
			draw_rect(dl, seg, Color{th.hover_fill[0], th.hover_fill[1], th.hover_fill[2], th.hover_fill[3] * 0.65}, seg.h * 0.5)
		}

		// Subtle vertical divider between segments
		if pi > 0 {
			draw_rect(dl, Rect{seg.x, r.y + 8.0, 1.0, max(4.0, r.h - 16.0)}, th.border)
		}

		mid_y := seg.y + seg.h * 0.5
		icon_cx := seg.x + 12.0
		// Show matrix loader when running, amber dot when waiting permission, green check when done,
		// or detected TUI agent logo / Untitled UI TerminalSquare!
		if seg_st := resolve_agent_status(a); seg_st != .Idle {
			anim |= draw_status_indicator(dl, seg_st, icon_cx, mid_y, th, app.elapsed_sec, seg_focused, 0.85)
		} else if a.kind == .Browser {
			draw_browser_agent_icon(dl, app, a, icon_cx, mid_y, seg_focused ? th.text : th.status_active, 12.0)
		} else if a.kind == .Terminal {
			lid := tui_agent_logo_id(a.term_agent)
			if lid >= 0 {
				draw_agent_logo(dl, lid, icon_cx, mid_y, 11.5, agent_logo_tint(lid, th))
			} else {
				draw_terminal_icon(dl, icon_cx, mid_y, seg_focused ? th.text : th.text_muted, 12.0)
			}
		} else {
			dt := app_store_thread_for_agent(app, ai)
			mspec := model_spec_by_id(dt != nil ? dt.model_id : "")
			draw_agent_logo(dl, mspec.logo_id, icon_cx, mid_y, 11.5, agent_logo_tint(mspec.logo_id, th))
		}

		// When hovering the split pill, show compact 'x' button per segment (just like Dia screenshot #3!)
		if pill_hov {
			cr := split_segment_close_rect(seg)
			c_hov := rect_contains(cr, mx, my)
			if c_hov do draw_rect(dl, cr, th.active_fill, 8.0)
			draw_close_icon(dl, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, c_hov ? th.text : th.text_muted)
			// Only draw title if segment still has room beside icon + close button
			tx := seg.x + 22.0
			tmax := (cr.x - 2.0) - tx
			if tmax > 18.0 {
				draw_text_ellipsized(dl, agent_title(a, app.locale), tx, seg, tmax, sm.cap_pt, seg_focused ? th.text : th.text_secondary, .Regular)
			}
		} else {
			tx := seg.x + 22.0
			tmax := max(0, (seg.x + seg.w - 6.0) - tx)
			if tmax > 12.0 {
				draw_text_ellipsized(dl, agent_title(a, app.locale), tx, seg, tmax, sm.cap_pt, seg_focused ? th.text : th.text_secondary, .Regular)
			}
		}
	}
	return anim
}

// ── Dia-Style Floating Hover Popover beside Sidebar Split Pill (Screenshot #3!)

draw_split_hover_card :: proc(
	dl: ^Draw_List,
	anchor_r: Rect,
	si: int,
	alpha: f32,
	width, height: f32,
	app: ^App_State,
	th: ^Theme,
) {
	if alpha < 0.02 || si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]

	row_h: f32 = 44.0
	card_w: f32 = 224.0
	card_h := f32(sp.pane_count) * row_h + 12.0
	cx := (app.sidebar_side == .Left) ? (anchor_r.x + anchor_r.w + 12.0) : (anchor_r.x - card_w - 12.0)
	cx = clamp(cx, 8.0, max(8.0, width - card_w - 8.0))
	cy := clamp(anchor_r.y - 6.0, 12.0, max(12.0, height - card_h - 12.0))
	cr := Rect{cx, cy, card_w, card_h}

	// Scale subtly on entrance
	sc := 0.96 + 0.04 * alpha
	sr := rect_scale_center(cr, sc)
	sh_a := (th.dark ? f32(0.45) : f32(0.14)) * alpha
	draw_shadow(dl, sr, 12.0, 20.0, 8.0, Color{0, 0, 0, sh_a})
	bg := surface_color(th, 4); bg[3] *= alpha
	bdr := th.border; bdr[3] *= alpha
	draw_rect(dl, sr, bg, 12.0, bdr, 1.0)

	old := clip_push(dl, sr)
	defer dl.clip = old

	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if ai < 0 || ai >= app.agent_count do continue
		a := &app.agents[ai]
		ry := sr.y + 6.0 + f32(pi) * row_h
		sub_lbl := ""
		if a.kind == .Terminal {
			sub_lbl = tui_agent_display_name(a.term_agent)
		} else {
			dt := app_store_thread_for_agent(app, ai)
			mspec := model_spec_by_id(dt != nil ? dt.model_id : "")
			sub_lbl = mspec.label
		}

		tcol := th.text; tcol[3] *= alpha
		mcol := th.text_muted; mcol[3] *= alpha
		draw_text_ellipsized(dl, agent_title(a, app.locale), sr.x + 12.0, Rect{sr.x + 12.0, ry + 4.0, sr.w - 24.0, 18.0}, sr.w - 24.0, 12.5, tcol, .Regular)
		draw_text_ellipsized(dl, sub_lbl, sr.x + 12.0, Rect{sr.x + 12.0, ry + 22.0, sr.w - 24.0, 16.0}, sr.w - 24.0, 11.0, mcol, .Regular)
		if pi < sp.pane_count - 1 {
			dc := th.border; dc[3] *= alpha
			draw_rect(dl, Rect{sr.x + 12.0, ry + row_h - 1.0, sr.w - 24.0, 1.0}, dc)
		}
	}
}

// ── Dia-Style Dashed Left / Right Split Drop-Zone Preview (CleanShot 00:02!) ─

draw_split_drop_zone_preview :: proc(
	dl: ^Draw_List,
	sheet: Rect,
	app: ^App_State,
	th: ^Theme,
) {
	alpha := clamp(app.split_vis.zone_alpha_sp.value, 0.0, 1.0)
	if alpha < 0.015 do return

	pad: f32 = 10.0
	zr := Rect{
		app.split_vis.zone_x_sp.value,
		sheet.y + pad,
		max(40.0, app.split_vis.zone_w_sp.value),
		max(40.0, sheet.h - pad * 2),
	}
	fill := surface_color(th, 2)
	fill[3] = (th.dark ? 0.62 : 0.72) * alpha
	draw_rect(dl, zr, fill, 12.0)

	dash_col := th.border_strong
	dash_col[3] = clamp(dash_col[3] * 1.4, 0.25, 0.65) * alpha
	draw_dashed_outline(dl, zr, dash_col, 7.0, 5.0, 1.25)

	// Centered split-pane glyph + "Add left split" / "Add right split"
	cx := zr.x + zr.w * 0.5
	cy := zr.y + zr.h * 0.5
	left_side := (app.split_vis.drop_side != .Right)
	icol := th.text_secondary; icol[3] *= alpha
	draw_split_pane_icon(dl, cx, cy - 12.0, left_side, icol)
	lbl := tr(app.locale, left_side ? .Split_Add_Left : .Split_Add_Right)
	tcol := th.text_secondary; tcol[3] *= alpha
	draw_text_center(dl, lbl, Rect{zr.x + 12.0, cy + 4.0, zr.w - 24.0, 22.0}, 12.5, tcol, .Regular)
}

// ── Dia Miniature Floating Tab Preview Card (CleanShot 00:08 + Follow-Through!)

draw_mini_tab_preview_card :: proc(
	dl: ^Draw_List,
	agent_idx: int,
	mx, my: f32,
	pill_x, pill_y, pill_w, pill_h: f32,
	morph: f32,
	lift: f32,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
) -> bool {
	if agent_idx < 0 || agent_idx >= app.agent_count do return false
	a := &app.agents[agent_idx]
	m := clamp(morph, 0.0, 1.0)

	// Smoothly morph geometry from sidebar pill -> crisp 196x124 mini preview window centered on cursor!
	card_w: f32 = 196.0
	card_h: f32 = 124.0
	card_x := mx - card_w * 0.5
	card_y := my - card_h * 0.32

	rx := pill_x + (card_x - pill_x) * m
	ry := pill_y + (card_y - pill_y) * m
	rw := pill_w + (card_w - pill_w) * m
	rh := pill_h + (card_h - pill_h) * m
	rad := (pill_h * 0.5) * (1.0 - m) + 12.0 * m
	r := Rect{rx, ry, rw, rh}

	// Follow-through inner displacement (Raphael Salaja's Dia Split Tabs principle!)
	lx := app.split_vis.lag_x_sp.value * m
	ly := app.split_vis.lag_y_sp.value * m

	// Deep tactile floating shadow + elevated translucent window card
	eff := max(lift, m)
	sh_a := (th.dark ? f32(0.50) : f32(0.18)) * eff
	draw_shadow(dl, r, rad, 16.0 + 10.0 * m, 6.0 + 6.0 * m, Color{0, 0, 0, sh_a})
	surf := surface_color(th, 3)
	bdr := th.border_strong
	bdr[3] = clamp(bdr[3] * (0.8 + 0.4 * m), 0.12, 0.55) * eff
	draw_rect(dl, r, surf, rad, bdr, 1.0)

	old := clip_push(dl, r)
	defer dl.clip = old

	anim := false
	if m < 0.35 {
		// Still mostly sidebar pill
		anim |= draw_sidebar_agent_row(dl, r, a, agent_idx == app.active_agent, false, 0.0, app, th, sm, mx, my)
		return anim
	}

	// Crossfade into miniature macOS-style tab preview card!
	ca := clamp((m - 0.25) / 0.75, 0.0, 1.0)
	dt := app_store_thread_for_agent(app, agent_idx)
	mspec := model_spec_by_id(dt != nil ? dt.model_id : "")

	// Mini header bar (with follow-through lag!)
	hdr_h: f32 = 28.0
	hx := r.x + lx * 0.45
	hy := r.y + ly * 0.45
	// Subtle macOS traffic dots on top-left like Raphael Salaja's Dia window preview!
	dot_y := hy + 14.0
	draw_rect(dl, Rect{hx + 10.0, dot_y - 2.5, 5.0, 5.0}, Color{0.96, 0.38, 0.36, 0.85 * ca}, 2.5)
	draw_rect(dl, Rect{hx + 18.0, dot_y - 2.5, 5.0, 5.0}, Color{0.97, 0.74, 0.24, 0.85 * ca}, 2.5)
	draw_rect(dl, Rect{hx + 26.0, dot_y - 2.5, 5.0, 5.0}, Color{0.28, 0.80, 0.40, 0.85 * ca}, 2.5)

	// Mini tab chip inside header
	if a.kind == .Terminal {
		lid := tui_agent_logo_id(a.term_agent)
		if lid >= 0 {
			draw_agent_logo(dl, lid, hx + 43.0, dot_y, 10.5, agent_logo_tint(lid, th))
		} else {
			ic := th.text_secondary; ic[3] *= ca
			draw_terminal_icon(dl, hx + 43.0, dot_y, ic, 11.0)
		}
	} else {
		draw_agent_logo(dl, mspec.logo_id, hx + 43.0, dot_y, 10.5, agent_logo_tint(mspec.logo_id, th))
	}
	tcol := th.text; tcol[3] *= ca
	draw_text_ellipsized(dl, agent_title(a, app.locale), hx + 52.0, Rect{hx + 52.0, hy + 4.0, max(20.0, r.w - 62.0), 20.0}, max(20.0, r.w - 62.0), 10.5, tcol, .Regular)

	div_c := th.border; div_c[3] *= ca
	draw_rect(dl, Rect{r.x, hy + hdr_h, r.w, 1.0}, div_c)

	// Miniature preview body (lags slightly more than header -> authentic overlapping action!)
	bx := r.x + 12.0 + lx
	by := hy + hdr_h + 10.0 + ly
	bw := max(40.0, r.w - 24.0)

	if a.kind == .Terminal {
		ts := app_term_for_agent(app, agent_idx)
		mcol := th.text_secondary; mcol[3] *= ca
		shown := 0
		if ts != nil {
			sc := term_active_screen(ts)
			for row_i in 0 ..< sc.rows {
				if shown >= 5 do break
				base := row_i * sc.cols
				end_c := sc.cols
				for end_c > 0 && (sc.cells[base + end_c - 1].ch == ' ' || sc.cells[base + end_c - 1].ch == 0) {
					end_c -= 1
				}
				if end_c == 0 do continue
				line_buf: [64]u8
				line_len := 0
				for ci in 0 ..< min(end_c, 42) {
					ch := sc.cells[base + ci].ch
					if ch >= 0x20 && ch <= 0x7E && line_len < len(line_buf) {
						line_buf[line_len] = u8(ch)
						line_len += 1
					} else if ch > 0x7E && line_len < len(line_buf) {
						line_buf[line_len] = ' '
						line_len += 1
					}
				}
				if line_len > 0 {
					draw_text_ellipsized(dl, string(line_buf[:line_len]), bx, Rect{bx, by + f32(shown) * 14.0, bw, 14.0}, bw, 8.5, mcol, .Mono)
					shown += 1
				}
			}
		}
		if shown == 0 {
			draw_text_ellipsized(dl, "$ _", bx, Rect{bx, by, bw, 14.0}, bw, 9.0, mcol, .Mono)
		}
		return anim
	}

	// Tiny user bubble on top right
	u_w := bw * 0.56
	u_bg := surface_color(th, 2); u_bg[3] *= ca
	draw_rect(dl, Rect{bx + bw - u_w, by, u_w, 16.0}, u_bg, 8.0, div_c, 1.0)
	if dt != nil && len(dt.messages) > 0 {
		mcol := th.text_secondary; mcol[3] *= ca
		draw_text_ellipsized(dl, dt.messages[0].text, bx + bw - u_w + 6.0, Rect{bx + bw - u_w + 6.0, by, u_w - 12.0, 16.0}, u_w - 12.0, 8.5, mcol, .Regular)
	}
	by += 24.0

	// Tiny assistant reply skeleton / preview snippet
	if a.is_thinking {
		draw_matrix_loader(dl, bx + 8.0, by + 6.0, app.elapsed_sec, tcol, 1.8, 1.2)
		anim = true
		mcol := th.text_muted; mcol[3] *= ca
		draw_text_ellipsized(dl, agent_activity(app, agent_idx).label, bx + 20.0, Rect{bx + 20.0, by - 2.0, bw - 22.0, 16.0}, bw - 22.0, 9.0, mcol, .Regular)
	} else {
		line_c := Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], 0.32 * ca}
		draw_rect(dl, Rect{bx, by, bw * 0.92, 4.5}, line_c, 2.25)
		draw_rect(dl, Rect{bx, by + 10.0, bw * 0.78, 4.5}, line_c, 2.25)
		draw_rect(dl, Rect{bx, by + 20.0, bw * 0.58, 4.5}, line_c, 2.25)
	}

	// Tiny bottom composer pill
	comp_bg := surface_color(th, 2); comp_bg[3] *= 0.85 * ca
	draw_rect(dl, Rect{bx, r.y + r.h - 22.0 + ly * 0.5, bw, 14.0}, comp_bg, 7.0, div_c, 1.0)
	return anim
}
