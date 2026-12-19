package diri

import "core:fmt"

// The sheet's toolbar row: what the session is, what it is doing, and where its work lives.
//
//   [toggle]  ◆ project / parent / Title   Running odin test · 2m 14s        ⑂ branch +42 −8 #1162  [⫴]
//
// The mark is the session's kind, or the working mark while the agent runs. The trail is the
// breadcrumb (breadcrumb.odin). The activity shows whole or not at all. The branch is a control
// people can read; it opens the workspace popover (ws_popover.odin). In a split it sits on the
// focused pane's header, and every pane's header ends in its own split button (Columns).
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

// The split button of the sheet's toolbar row: its right end. A split pane's button is
// toolbar_pane_btn_rect; the top-right pane's is this one.
toolbar_split_btn_rect :: proc(sheet: Rect, width: f32, toggle: Rect, cy: f32) -> Rect {
	r := toolbar_right(sheet, width, toggle)
	return Rect{r - TOOLBAR_BTN, cy - TOOLBAR_BTN * 0.5, TOOLBAR_BTN, TOOLBAR_BTN}
}

// Each split pane's own split button, at the right end of its header. Panes along the top share the
// window's row, so they also stay clear of the window's buttons and the sidebar toggle.
toolbar_pane_btn_rect :: proc(pr, sheet: Rect, width: f32, toggle: Rect, cy: f32) -> Rect {
	r := pr.x + pr.w - 8
	if pr.y <= sheet.y + 0.5 do r = min(r, toolbar_right(sheet, width, toggle))
	pcy := pr.y + (cy - sheet.y)
	return Rect{r - TOOLBAR_BTN, pcy - TOOLBAR_BTN * 0.5, TOOLBAR_BTN, TOOLBAR_BTN}
}

// Right end of a split pane's header: before its split button.
toolbar_pane_right :: proc(pr, btn: Rect) -> f32 {
	if btn.w <= 0 do return pr.x + pr.w - 8
	return btn.x - 4
}

// The pane whose split button is under the point, or -1.
split_pane_btn_at :: proc(vis: ^Split_Visual_State, sp: ^Split_Tab, x, y: f32) -> int {
	for pi in 0 ..< min(sp.pane_count, MAX_SPLIT_PANES) {
		if r := vis.pane_btn_r[pi]; r.w > 0 && rect_contains(r, x, y) do return pi
	}
	return -1
}

// The pane whose header holds the window row's right end (where the Privacy Mode pill goes).
toolbar_corner_pane :: proc(sp: ^Split_Tab, vis: ^Split_Visual_State, sheet: Rect) -> int {
	for pi in 0 ..< min(sp.pane_count, MAX_SPLIT_PANES) {
		pr := vis.pane_rects[pi]
		if pr.y <= sheet.y + 0.5 && pr.x + pr.w >= sheet.x + sheet.w - 0.5 do return pi
	}
	return -1
}

Toolbar_Git :: struct {
	ok:     bool,
	branch: string,
	add:    int,
	del:    int,
	pr:     int,
	failed: bool,
}

toolbar_git :: proc(app: ^App_State) -> Toolbar_Git {
	if privacy_mode_active() do return {}
	wi := &app.ws_inspect
	if !wi.is_git_repo || wi.branch_len <= 0 do return {}
	return {
		ok = true,
		branch = string(wi.branch_buf[:wi.branch_len]),
		add = wi.additions,
		del = wi.deletions,
		pr = wi.has_pr ? wi.pr_number : 0,
		failed = wi.pr_checks_failed > 0 && (wi.pr_state == .Open || wi.pr_state == .Draft), // history once merged
	}
}

// Branch, diff and PR as text runs from x; returns the width. Draws nothing when `draw` is false.
// The branch name gives way first: the numbers stay whole.
@(private = "file")
toolbar_git_runs :: proc(dl: ^Draw_List, g: Toolbar_Git, x, cy, max_w: f32, th: ^Theme, draw: bool) -> f32 {
	box := Rect{x, cy - 10, max(0, max_w), 20}
	nb: [64]u8
	a := g.add + g.del > 0 ? fmt.bprintf(nb[:20], "+%d", g.add) : ""
	d := g.add + g.del > 0 ? fmt.bprintf(nb[20:40], "−%d", g.del) : ""
	p := g.pr > 0 ? fmt.bprintf(nb[40:], "#%d", g.pr) : ""
	aw := len(a) > 0 ? measure_text(a, TOOLBAR_NUM_PT, .Mono) : 0
	dw := len(d) > 0 ? measure_text(d, TOOLBAR_NUM_PT, .Mono) : 0
	pw := len(p) > 0 ? measure_text(p, TOOLBAR_NUM_PT, .Mono) : 0
	nums := (len(a) > 0 ? 8 + aw + 4 + dw : 0) + (len(p) > 0 ? 8 + pw : 0)
	bw := min(measure_text(g.branch, TOOLBAR_GIT_PT, .Regular), max(24, max_w - 17 - nums))
	if draw {
		draw_ui_icon(dl, .Git_Branch_02, x + 6, cy, 13.0, th.text_muted)
		draw_text_ellipsized(dl, g.branch, x + 17, box, bw + 1, TOOLBAR_GIT_PT, th.text_secondary, .Regular)
	}
	cx := x + 17 + bw
	if len(a) > 0 {
		cx += 8
		if draw do draw_text_ellipsized(dl, a, cx, box, aw + 2, TOOLBAR_NUM_PT, th.status_active, .Mono)
		cx += aw + 4
		if draw do draw_text_ellipsized(dl, d, cx, box, dw + 2, TOOLBAR_NUM_PT, rgba_hex(TOOLBAR_DEL), .Mono)
		cx += dw
	}
	if len(p) > 0 {
		cx += 8
		if draw do draw_text_ellipsized(dl, p, cx, box, pw + 3, TOOLBAR_NUM_PT, g.failed ? rgba_hex(TOOLBAR_DEL) : th.text_muted, .Mono)
		cx += pw
	}
	return cx - x
}

// The workspace control ending at `right`: the branch as text in a git checkout, else the
// popover's icon button. Zero when there is nothing to open. `max_w` caps the text form.
toolbar_branch_rect :: proc(app: ^App_State, right, cy, max_w: f32) -> Rect {
	if !ws_pop_button_shown(app) do return {}
	if g := toolbar_git(app); g.ok {
		w := min(toolbar_git_runs(nil, g, 0, cy, 400, nil, false) + 20, max_w)
		if w >= 80 do return Rect{right - w, cy - 13, w, 26}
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
	if hov || open do draw_rect(dl, r, th.hover_fill, 7.0)
	_ = toolbar_git_runs(dl, g, r.x + 10, r.y + r.h * 0.5, r.w - 20, th, true)
	if links > 0 do draw_rect(dl, Rect{r.x + r.w - 6, r.y + 4, 4, 4}, th.status_active, 2)
	tip_hov(hov && !open, r, tr(app.locale, .Tip_Workspace))
}

toolbar_draw_split_btn :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, hov, open: bool, th: ^Theme) {
	if r.w <= 0 do return
	if hov || open do draw_rect(dl, r, th.hover_fill, 7.0)
	draw_ui_icon(dl, .Columns_02, r.x + r.w * 0.5, r.y + r.h * 0.5, 15.0, (hov || open) ? th.text : th.text_muted)
	tip_hov(hov && !open, r, tr(app.locale, .Tip_Split_Menu))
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
	cy := y + h * 0.5
	x := x_in
	working := row_working(a)
	if working {
		// Animates in the drawn scene (mark_patterns.odin): no frames requested.
		draw_working_mark(dl, x + 7, cy, app.elapsed_sec, focused ? th.text_secondary : th.text_muted)
	} else {
		draw_kind_icon(dl, app, ai, x + 7, cy, th, focused ? th.text : th.text_muted) // canvas.odin
	}
	x += TOOLBAR_MARK_W
	anim |= bc_draw(dl, app, slot, ai, x, y, h, max(0, right - x), th, mx, my, blocked, !focused, dt, with_project) // breadcrumb.odin
	if !working || agent_activity_card_shown(app, ai) do return

	// The activity shows whole or not at all; the elapsed time is the first thing to go.
	ebuf: [32]u8
	label, elapsed := agent_activity_display(app, ai, ebuf[:]) // agent_activity.odin
	ax := bc_trail_right(slot, x) + TOOLBAR_ACTIVITY_GAP
	lw := measure_text(label, TOOLBAR_GIT_PT, .Regular)
	if ax + lw > right do return
	box := Rect{ax, cy - 10, lw + 2, 20}
	draw_text_ellipsized(dl, label, ax, box, lw + 2, TOOLBAR_GIT_PT, th.text_muted, .Regular)
	if len(elapsed) == 0 do return
	mbuf: [40]u8
	meta := fmt.bprintf(mbuf[:], "· %s", elapsed)
	mx0 := ax + lw + 6
	mw := measure_text(meta, TOOLBAR_GIT_PT, .Tabular)
	if mx0 + mw > right do return
	mcol := th.text_muted
	mcol[3] *= 0.6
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

// Where the workspace control and each pane's split button sit this frame. In a split the control
// follows the focused pane's header; call after split_compute_pane_layout.
toolbar_layout :: proc(app: ^App_State, sheet: Rect, width: f32, toggle: Rect, cy: f32, active_si: int) -> (ws_btn: Rect) {
	vis := &app.split_vis
	vis.pane_btn_r = {}
	right := toolbar_right(sheet, width, toggle)
	max_w := sheet.w * 0.4
	if active_si >= 0 {
		sp := &app.splits[active_si]
		for pi in 0 ..< min(sp.pane_count, MAX_SPLIT_PANES) do vis.pane_btn_r[pi] = toolbar_pane_btn_rect(vis.pane_rects[pi], sheet, width, toggle, cy)
		if sp.focused < 0 || sp.focused >= sp.pane_count || sp.panes[sp.focused] < 0 do return
		pr := vis.pane_rects[sp.focused]
		cy := pr.y + (cy - sheet.y)
		right = toolbar_pane_right(pr, vis.pane_btn_r[sp.focused])
		max_w = max(0, right - pr.x) * 0.45
		ws_btn = toolbar_branch_rect(app, right, cy, max_w)
		return
	}
	ws_btn = toolbar_branch_rect(app, right, cy, max_w)
	return
}
