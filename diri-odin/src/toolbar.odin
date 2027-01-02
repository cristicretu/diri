package diri

import "core:fmt"

// The sheet's toolbar row: what the session is, what it is doing, and where its work lives.
//
//   [toggle]  ◆ project / parent / Title   Running odin test · 2m 14s        ⑂ branch +42 −8 #1162
//
// The mark is the session's kind, or the working mark while the agent runs. The trail is the
// breadcrumb (breadcrumb.odin). The activity shows whole or not at all. The branch is a control
// people can read; it opens the workspace popover (ws_popover.odin). In a split every pane has its
// own, before its ✕ (split_rest.odin for the panes without the focus).
// There is no rule under the row: the conversation fades out beneath it once scrolled.

TOOLBAR_MARK_W :: f32(16) // the crumb pads its own text: the mark sits closer to its title than to anything before it
TOOLBAR_ACTIVITY_GAP :: f32(4) // after the last crumb's padding
TOOLBAR_BTN :: f32(28)
TOOLBAR_GIT_PT :: f32(12.5)
TOOLBAR_NUM_PT :: f32(11.5)
TOOLBAR_DEL :: 0xEF4444

// Header text start for a pane whose left edge is `px`: 14 in, clear of the window's buttons and of
// the sidebar toggle when the toggle sits over the pane.
toolbar_text_x :: proc(px: f32, toggle: Rect) -> f32 {
	x := header_content_x(px + 14.0)
	if toggle.x + toggle.w > px && toggle.x < px + 120 do x = max(x, toggle.x + toggle.w + 8)
	return x
}

// Right end of the sheet's toolbar row: clear of the window's buttons and of the toggle when it
// sits over the sheet's right edge.
toolbar_right :: proc(sheet: Rect, width: f32, toggle: Rect) -> f32 {
	r := sheet_header_right(sheet, width) - 8
	// The sidebar toggle in this row stops the toolbar wherever it sits: on Linux the window's own
	// buttons are on the right too, which pushes the toggle further in than 80 px from the sheet's edge.
	if toggle.x < r && toggle.x + toggle.w > r - TOOLBAR_BTN - 4 do r = min(r, toggle.x - 4)
	return r
}

// The right end of the toolbar row: where the top right pane of a split has its ✕.
toolbar_corner_rect :: proc(sheet: Rect, width: f32, toggle: Rect, cy: f32) -> Rect {
	r := toolbar_right(sheet, width, toggle)
	return Rect{r - TOOLBAR_BTN, cy - TOOLBAR_BTN * 0.5, TOOLBAR_BTN, TOOLBAR_BTN}
}

// The ✕ of a split's pane, at the right of its title.
toolbar_pane_close :: proc(pr, sheet, corner: Rect) -> Rect {
	if corner.w > 0 && pr.y <= sheet.y + 0.5 && pr.x + pr.w >= sheet.x + sheet.w - 0.5 do return corner
	cy := pr.y + toolbar_row_center_y() - sheet.y
	return Rect{pr.x + pr.w - 8 - TOOLBAR_BTN, cy - TOOLBAR_BTN * 0.5, TOOLBAR_BTN, TOOLBAR_BTN}
}

// Right end of a split pane's title.
toolbar_pane_right :: proc(pr, sheet, corner: Rect) -> f32 {return toolbar_pane_close(pr, sheet, corner).x - 4}

Toolbar_Git :: struct {
	ok:        bool,
	branch:    string,
	add:       int,
	del:       int,
	pr:        int,
	pr_state:  Pr_State,
	pr_checks: Pr_Checks_State,
	pr_review: Pr_Review_State,
	pr_watch:  bool,
	pr_url:    string,
}

toolbar_git :: proc(app: ^App_State) -> Toolbar_Git {
	if privacy_mode_active() do return {}
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return {}
	if k := row_kind(&app.agents[app.active_agent]); k != .Chat && k != .Terminal do return {} // a page or a note has no branch (ws_pop_plan)
	wi := &app.ws_inspect
	g: Toolbar_Git
	if wi.is_git_repo && wi.branch_len > 0 {
		g.ok = true
		g.branch = string(wi.branch_buf[:wi.branch_len])
		g.add = wi.additions
		g.del = wi.deletions
	}
	if st := app_store_thread_for_agent(app, app.active_agent); st != nil && pr_link_has(&st.pr) {
		l := &st.pr
		g.ok = true
		if len(g.branch) == 0 && len(l.branch) > 0 do g.branch = l.branch
		g.pr = l.number
		g.pr_state = l.state != .Unknown ? l.state : .Open
		g.pr_checks = l.checks
		g.pr_review = l.review
		g.pr_watch = l.watch && pr_link_is_active(l)
		g.pr_url = l.url
	} else if wi.has_pr && wi.pr_number > 0 {
		g.ok = true
		g.pr = wi.pr_number
		g.pr_state = wi.pr_state != .Unknown ? wi.pr_state : .Open
		g.pr_url = string(wi.pr_url_buf[:wi.pr_url_len])
		switch {
		case wi.pr_checks_failed > 0: g.pr_checks = .Failing
		case wi.pr_checks_pend > 0:   g.pr_checks = .Pending
		case wi.pr_checks_passed > 0: g.pr_checks = .Passing
		}
		g.pr_review = pr_review_state_parse(string(wi.pr_review_buf[:wi.pr_review_len]))
	}
	return g
}

// Branch, diff and PR as text runs from x; returns the width. Draws nothing when `draw` is false.
// The branch name gives way first: the numbers stay whole.
@(private = "file")
toolbar_git_runs :: proc(dl: ^Draw_List, g: Toolbar_Git, x, cy, max_w: f32, th: ^Theme, draw: bool) -> f32 {
	box := Rect{x, cy - 10, max(0, max_w), 20}
	nb: [64]u8
	has_br := len(g.branch) > 0
	a := (has_br && g.add + g.del > 0) ? fmt.bprintf(nb[:20], "+%d", g.add) : ""
	d := (has_br && g.add + g.del > 0) ? fmt.bprintf(nb[20:40], "−%d", g.del) : ""
	p := g.pr > 0 ? fmt.bprintf(nb[40:], "#%d", g.pr) : ""
	aw := len(a) > 0 ? measure_text(a, TOOLBAR_NUM_PT, .Mono) : 0
	dw := len(d) > 0 ? measure_text(d, TOOLBAR_NUM_PT, .Mono) : 0
	pw := len(p) > 0 ? measure_text(p, TOOLBAR_NUM_PT, .Mono) : 0
	dot_d := f32(5.5)
	pr_gap := (has_br || len(a) > 0) ? f32(10.0) : f32(0.0)
	eye_w := (len(p) > 0 && g.pr_watch) ? f32(15.0) : f32(0.0)
	pr_run_w := len(p) > 0 ? (pr_gap + dot_d + 5.0 + pw + eye_w) : f32(0.0)
	nums := (len(a) > 0 ? 8 + aw + 4 + dw : 0) + pr_run_w

	cx := x
	if has_br {
		bw := min(measure_text(g.branch, TOOLBAR_GIT_PT, .Regular), max(24, max_w - 17 - nums))
		if draw {
			tb_sec := skin_titlebar_fg(th, th.text_secondary)
			tb_mut := skin_toolbar_has_dark_bg(th) ? Color{tb_sec[0], tb_sec[1], tb_sec[2], 0.82} : th.text_muted
			draw_ui_icon(dl, .Git_Branch_02, x + 6, cy, 13.0, tb_mut)
			draw_text_ellipsized(dl, g.branch, x + 17, box, bw + 1, TOOLBAR_GIT_PT, tb_sec, .Regular)
		}
		cx = x + 17 + bw
	}
	if len(a) > 0 {
		cx += 8
		if draw do draw_text_ellipsized(dl, a, cx, box, aw + 2, TOOLBAR_NUM_PT, skin_is_blades(th) ? skin_titlebar_fg(th, th.text) : th.status_active, .Mono)
		cx += aw + 4
		if draw do draw_text_ellipsized(dl, d, cx, box, dw + 2, TOOLBAR_NUM_PT, skin_is_blades(th) ? skin_titlebar_fg(th, th.text) : skin_danger(TOOLBAR_DEL), .Mono)
		cx += dw
	}
	if len(p) > 0 {
		cx += pr_gap
		active_pr := g.pr_state == .Open || g.pr_state == .Draft || g.pr_state == .Unknown
		failing := active_pr && (g.pr_checks == .Failing || g.pr_review == .Changes_Requested)
		if draw {
			tb_sec := skin_titlebar_fg(th, th.text_secondary)
			tb_mut := skin_toolbar_has_dark_bg(th) ? Color{tb_sec[0], tb_sec[1], tb_sec[2], 0.82} : th.text_muted
			dot_col := pr_status_dot_color(g.pr_state, g.pr_checks, g.pr_review, th)
			draw_rect(dl, Rect{cx, cy - dot_d * 0.5, dot_d, dot_d}, dot_col, dot_d * 0.5)
			num_col := failing && !skin_is_blades(th) ? skin_danger(TOOLBAR_DEL) : (active_pr ? tb_sec : tb_mut)
			draw_text_ellipsized(dl, p, cx + dot_d + 5.0, box, pw + 3, TOOLBAR_NUM_PT, num_col, .Mono)
			if g.pr_watch {
				draw_ui_icon(dl, .Eye, cx + dot_d + 5.0 + pw + 9.0, cy, 11.0, tb_mut)
			}
		}
		cx += dot_d + 5.0 + pw + eye_w
	}
	return cx - x
}

// The workspace control ending at `right`: the branch (and/or linked PR) as text, else the
// popover's icon button. Zero when there is nothing to open. `max_w` caps the text form.
// When the active local agent subtree crosses a runaway resource threshold, appends one quiet
// static readout (e.g. "2.4 GB") so the user can inspect or stop it.
toolbar_branch_rect :: proc(app: ^App_State, right, cy, max_w: f32) -> Rect {
	g := toolbar_git(app)
	if !g.ok && !ws_pop_button_shown(app) do return {}
	runaway_extra: f32 = 0
	if pr, ok := app_active_proc_res(app); ok && pr.runaway {
		cbuf: [32]u8
		cue := proc_res_format_runaway_cue(pr.rss_bytes, pr.cpu_pct, pr.runaway_kind, cbuf[:])
		if len(cue) > 0 do runaway_extra = measure_text(cue, TOOLBAR_NUM_PT, .Mono) + 10.0
	}
	if g.ok {
		w := min(toolbar_git_runs(nil, g, 0, cy, 400, nil, false) + 20 + runaway_extra, max_w)
		min_w := len(g.branch) > 0 ? f32(80) : f32(48)
		if w >= min_w do return Rect{right - w, cy - 13, w, 26}
	}
	return Rect{right - TOOLBAR_BTN, cy - TOOLBAR_BTN * 0.5, TOOLBAR_BTN, TOOLBAR_BTN}
}

toolbar_draw_branch :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, hov, open: bool, links: int, th: ^Theme) {
	if r.w <= 0 do return
	g := toolbar_git(app)
	if !g.ok || r.w <= TOOLBAR_BTN {
		ws_pop_draw_button(dl, app, r, hov, open, links, th) // ws_popover.odin
		return
	}
	if !skin_draw_button(dl, r, r.h * 0.5, th, .Secondary, hov, open, -1.0) {
		if hov || open do draw_rect(dl, r, th.hover_fill, 7.0)
	}
	pr, has_pr := app_active_proc_res(app)
	runaway := has_pr && pr.runaway
	cbuf: [32]u8
	cue := runaway ? proc_res_format_runaway_cue(pr.rss_bytes, pr.cpu_pct, pr.runaway_kind, cbuf[:]) : ""
	cue_w: f32 = len(cue) > 0 ? measure_text(cue, TOOLBAR_NUM_PT, .Mono) + 10.0 : 0
	git_w := toolbar_git_runs(dl, g, r.x + 10, r.y + r.h * 0.5, max(0, r.w - 20 - cue_w), th, true)
	if len(cue) > 0 {
		wcol := (pr.runaway_kind == .Rss || pr.runaway_kind == .Both) ? skin_danger() : rgba_hex(0xF59E0B)
		cx := r.x + 10 + git_w + 8
		box := Rect{cx, r.y + r.h * 0.5 - 10, max(0, r.x + r.w - 8 - cx), 20}
		draw_text_ellipsized(dl, cue, cx, box, box.w, TOOLBAR_NUM_PT, wcol, .Mono)
	}
	if links > 0 && !runaway do draw_rect(dl, Rect{r.x + r.w - 6, r.y + 4, 4, 4}, th.status_active, 2)
	tbuf: [96]u8
	tip := g.pr > 0 ? pr_status_tooltip(g.pr, g.pr_state, g.pr_checks, g.pr_review, g.pr_watch, tbuf[:]) : tr(app.locale, .Tip_Workspace)
	if runaway && len(cue) > 0 {
		tip = fmt.bprintf(tbuf[:], "%s (%s)", proc_res_row_label(pr.runaway_kind), cue)
	}
	tip_hov(hov && !open, r, tip)
}

// Mark, trail and activity for one session's header row. `right` is where the row must stop.
toolbar_pane_header :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	slot, ai: int,
	x_in, right, y, h: f32,
	focused, with_project: bool,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dt: f32,
) -> (anim: bool) {
	if ai < 0 || ai >= app.agent_count do return false
	a := &app.agents[ai]
	// Top-row headers share the toolbar center (toolbar_row_center_y) so icons & titles
	// line up on the exact same vertical rail as sidebar nav buttons.
	cy := (y <= shell_top_y() + 0.5) ? toolbar_row_center_y() : (y + h * 0.5)
	x := x_in
	working := row_working(a)
	if theme_skin(th).centered_titles do x += max(0, (right - x_in - TOOLBAR_MARK_W - bc_trail_natural_w(app, ai, with_project)) * 0.5)
	tb_fg := skin_titlebar_fg(th, focused ? th.text : th.text_muted)
	tb_mut := skin_toolbar_has_dark_bg(th) ? Color{tb_fg[0], tb_fg[1], tb_fg[2], 0.96} : th.text_muted
	if right - x_in < TOOLBAR_MARK_W + 8 {
		// no room for a mark either
	} else if k := space_chat_index(space_row_id(a)); k >= 0 && !privacy_mode_active() {
		sp_mark(dl, k, x + 7, cy, 1, th)
	} else if working {
		// Animates in the drawn scene (mark_patterns.odin): no frames requested.
		draw_working_mark(dl, x + 7, cy, app.elapsed_sec, skin_toolbar_has_dark_bg(th) ? tb_fg : (focused ? th.text_secondary : th.text_muted))
	} else if slot < MAX_SPLIT_PANES {
		split_draw_mark(dl, app, ai, x + 7, cy, th, tb_fg) // split_motion.odin
	} else {
		draw_kind_icon(dl, app, ai, x + 7, cy, th, tb_fg) // canvas.odin
	}
	x += TOOLBAR_MARK_W
	// A long name at the top of a split stops short, so there is always window to take hold of beside it.
	room := right - x
	if slot < MAX_SPLIT_PANES && y <= app.split_vis.sheet.y + 0.5 do room -= SPLIT_TITLE_GAP
	anim |= bc_draw(dl, app, slot, ai, x, y, h, max(0, room), th, mx, my, blocked, !focused, dt, with_project) // breadcrumb.odin
	// Keep the conversation readable. In a narrow pane the normal move notice takes over.
	if !working && g_move_notice.chat.n > 0 && agent_id(a) == sbsel_id_str(&g_move_notice.chat) {
		ax := bc_trail_right(slot, x) + TOOLBAR_ACTIVITY_GAP
		if w := measure_text(g_move_notice.text, TOOLBAR_GIT_PT) + 2; ax + w <= right {
			tb_mut[3] *= clamp(g_move_notice.left / 0.6, 0, 1)
			draw_text_ellipsized(dl, g_move_notice.text, ax, Rect{ax, cy - 10, w, 20}, w, TOOLBAR_GIT_PT, tb_mut, .Regular)
			g_move_notice.in_header = true
		}
	}
	if !working || agent_activity_card_shown(app, ai) do return

	// The activity shows whole or not at all; the elapsed time is the first thing to go.
	ebuf: [32]u8
	label, elapsed := agent_activity_display(app, ai, ebuf[:]) // agent_activity.odin
	ax := bc_trail_right(slot, x) + TOOLBAR_ACTIVITY_GAP
	bar := Rect{ax, cy - 5.5, 58, 11}
	has_bar := skin_has_progress_bar(th) && ax + 68 <= right
	if has_bar do ax += 66
	defer if has_bar do skin_draw_progress_bar(dl, bar, th) // last: the glow behind the words stays under it, so a layer can play it
	if turn_pages_line_seen(agent_id(a)) do return // the reply's own line says it (turn_pages.odin)
	lw := measure_text(label, TOOLBAR_GIT_PT, .Regular)
	if ax + lw > right do return
	box := Rect{ax, cy - 10, lw + 2, 20}
	if theme_skin(th).titlebar_halo {
		skin_draw_etched_text(dl, label, ax, box, lw + 2, TOOLBAR_GIT_PT, th.text, .Regular, th)
	} else {
		draw_text_ellipsized(dl, label, ax, box, lw + 2, TOOLBAR_GIT_PT, tb_mut, .Regular)
	}
	if len(elapsed) == 0 do return
	mbuf: [40]u8
	meta := fmt.bprintf(mbuf[:], "· %s", elapsed)
	mx0 := ax + lw + 6
	mw := measure_text(meta, TOOLBAR_GIT_PT, .Tabular)
	if mx0 + mw > right do return
	mcol := tb_mut
	if theme_skin(th).chrome_material == .Flat do mcol[3] *= 0.72 // on a skin's bar it would no longer read
	draw_text_ellipsized(dl, meta, mx0, Rect{mx0, cy - 10, mw + 2, 20}, mw + 2, TOOLBAR_GIT_PT, mcol, .Tabular)
	return
}

// The conversation's top edge dissolves under the header once it has scrolled, in place of a rule.
// Call after chat_float_push, which set the bottom fade.
toolbar_top_fade :: proc(dl: ^Draw_List, offset: f32) {
	if dl.fade.size <= 0 do return
	top := u32(clamp(offset / 24.0, 0, 1) * 255 + 0.5)
	bot := u32(dl.fade.ab) & 0xFF
	dl.fade.ab = f32(top * 256 + bot)
}

// Moves split focus to the nearest pane in a direction (⌘⌥ arrows). dx/dy is the direction.
split_focus_toward :: proc(app: ^App_State, si, dx, dy: int) -> bool {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return false
	sp := &app.splits[si]
	vis := &app.split_vis
	if sp.pane_count < 2 do return false
	cur := vis.pane_rects[clamp(sp.focused, 0, sp.pane_count - 1)]
	ccx, ccy := cur.x + cur.w * 0.5, cur.y + cur.h * 0.5
	best, best_d := -1, f32(1e9)
	for pi in 0 ..< sp.pane_count {
		if pi == sp.focused do continue
		r := vis.pane_rects[pi]
		// Must lie beyond the current pane's edge in that direction and overlap it across the axis.
		ok := false
		d: f32
		switch {
		case dx < 0: ok = r.x + r.w <= cur.x + 1 && r.y < cur.y + cur.h && r.y + r.h > cur.y; d = cur.x - (r.x + r.w)
		case dx > 0: ok = r.x >= cur.x + cur.w - 1 && r.y < cur.y + cur.h && r.y + r.h > cur.y; d = r.x - (cur.x + cur.w)
		case dy < 0: ok = r.y + r.h <= cur.y + 1 && r.x < cur.x + cur.w && r.x + r.w > cur.x; d = cur.y - (r.y + r.h)
		case dy > 0: ok = r.y >= cur.y + cur.h - 1 && r.x < cur.x + cur.w && r.x + r.w > cur.x; d = r.y - (cur.y + cur.h)
		}
		if !ok do continue
		// Ties go to the pane closest to the current pane's centre across the axis.
		off := dx != 0 ? abs((r.y + r.h * 0.5) - ccy) : abs((r.x + r.w * 0.5) - ccx)
		score := d * 4 + off
		if score < best_d {
			best, best_d = pi, score
		}
	}
	if best < 0 do return false
	focus_split_pane(app, si, best)
	return true
}

// Where the workspace control and the corner of the toolbar row are this frame. In a split the control follows
// the focused pane's header; call after split_compute_pane_layout.
toolbar_layout :: proc(app: ^App_State, sheet: Rect, width: f32, toggle: Rect, cy: f32, active_si: int) -> (ws_btn, corner: Rect) {
	if active_si >= 0 {
		corner = toolbar_corner_rect(sheet, width, toggle, cy)
		sp := &app.splits[active_si]
		ws_btn = toolbar_pane_branch(app, sp, sp.focused, sheet, corner, cy)
		return
	}
	ws_btn = toolbar_branch_rect(app, toolbar_right(sheet, width, toggle), cy, sheet.w * 0.4)
	return
}

// The workspace control in the title of pane `pi`, whose session is the active one. `cy` is the top row's.
toolbar_pane_branch :: proc(app: ^App_State, sp: ^Split_Tab, pi: int, sheet, corner: Rect, cy: f32) -> Rect {
	if pi < 0 || pi >= sp.pane_count || sp.panes[pi] < 0 || app.split_vis.pane_folded[pi] do return {}
	pr := app.split_vis.pane_rects[pi]
	right := split_title_right(&app.split_vis, sp, pr, sheet, corner) // split_motion.odin
	return toolbar_branch_rect(app, right, pr.y + (cy - sheet.y), max(0, right - pr.x) * 0.45)
}
