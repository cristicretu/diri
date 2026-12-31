package diri

import "core:math"

// New-session panes inside splits (⌘D right, ⇧⌘D below) and the per-pane drawing that the
// split tree needs (dividers in both directions, headers on any row).
//
// A draft pane holds no session: panes[pi] == -1 with a nonzero draft_serial. While a draft is the
// focused pane the app is in its ⌘T state (active_agent == -1) and app.split_home_draft names the
// draft, so the split stays on screen and the home launchpad + composer lay out inside that pane.
// The first session started from it (send, terminal, browser, note) replaces the draft in place.

// The split shown in the workspace: the active session's, or the one whose draft is focused.
split_active_index :: proc(app: ^App_State) -> int {
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		si, _ := find_split_for_agent(app, app.active_agent)
		return si
	}
	if app.split_home_draft == 0 do return -1
	si, pi := split_find_draft(app, app.split_home_draft)
	if si < 0 || app.splits[si].focused != pi do return -1
	return si
}

// The scroll position of the chat on screen: in a split, the focused pane's own.
chat_active_scroll :: proc(app: ^App_State) -> ^Scroll_Area {
	si := split_active_index(app)
	if si < 0 do return &app.chat_scroll
	return &app.split_vis.pane_scrolls[clamp(app.splits[si].focused, 0, MAX_SPLIT_PANES - 1)]
}

// The press that focused pane `pi` also starts selecting its text, so one drag is enough. Buttons and
// links, and programs that read the mouse, still wait for the next click.
split_press_select :: proc(app: ^App_State, si, pi: int, hdr_h: f32, ev: Event) {
	if ev.mods != 0 || int(ev.key) > 1 do return
	ai := app.splits[si].panes[pi]
	if ai < 0 || ai >= app.agent_count do return
	#partial switch row_kind(&app.agents[ai]) {
	case .Chat:
		vp := app.split_vis.pane_vp_rects[pi]
		if !rect_contains(vp, ev.x, ev.y) do return
		sc := &app.split_vis.pane_scrolls[pi]
		if scroll_area_pointer_down(sc, vp, ev.x, ev.y) do return
		words_sel_begin(&app.words_sel, ev.x, ev.y, sc.offset)
	case .Terminal:
		ts := app_term_for_agent(app, ai)
		if ts == nil || ts.mouse_tracking != .Off do return
		pr := app.split_vis.pane_rects[pi]
		col, row, inside := term_pos_to_cell(ts, skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)}), ev.x, ev.y)
		if inside do term_select_begin(ts, col, row)
	}
}

split_find_draft :: proc(app: ^App_State, serial: u32) -> (si, pi: int) {
	if serial == 0 do return -1, -1
	for s in 0 ..< MAX_SPLITS {
		sp := &app.splits[s]
		if !sp.active do continue
		for p in 0 ..< sp.pane_count {
			if split_is_draft(sp, p) && sp.draft_serial[p] == serial do return s, p
		}
	}
	return -1, -1
}

// Serial of the draft pane the user is typing in, or 0.
split_focused_draft :: proc(app: ^App_State) -> u32 {
	if app.active_agent >= 0 do return 0
	si := split_active_index(app)
	if si < 0 do return 0
	sp := &app.splits[si]
	return split_is_draft(sp, sp.focused) ? sp.draft_serial[sp.focused] : 0
}

split_pane_group :: proc(app: ^App_State, sp: ^Split_Tab, pi: int) -> int {
	if split_is_draft(sp, pi) do return sp.draft_group[pi]
	if pi >= 0 && pi < sp.pane_count {
		ai := sp.panes[pi]
		if ai >= 0 && ai < app.agent_count do return app.agents[ai].group
	}
	return -1
}

// Spawns the PTYs of every terminal pane in split `si` (restored terminals are lazy records).
split_spawn_visible_terms :: proc(app: ^App_State, si: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if ai >= 0 && ai < app.agent_count && row_kind(&app.agents[ai]) == .Terminal do _ = ensure_terminal_spawned(app, ai)
	}
}

// Focus a draft pane: the ⌘T view, bound to this pane and its project.
split_focus_draft :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	if !split_is_draft(sp, pi) do return
	key := td_key_pane(sp.draft_serial[pi])
	same := app.active_agent < 0 && app.split_home_draft == sp.draft_serial[pi]
	thread_draft_leave(app, key) // thread_drafts.odin
	prev_si := split_active_index(app)
	save_current_scroll_positions(app)
	if app.active_agent >= 0 && app.active_agent < app.agent_count do app.prev_active_agent = app.active_agent
	sp.focused = pi
	g := sp.draft_group[pi]
	app.new_chat_group = (g >= 0 && g < app.group_count) ? g : -1
	_ = app_set_active(app, -1)
	app.split_home_draft = sp.draft_serial[pi]
	if prev_si != si {
		restore_split_scroll_positions(app, si)
		split_spawn_visible_terms(app, si)
	}
	app.chat_scroll.offset = 0
	app.words_sel = {}
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	if !same do field_clear(&app.composer_field)
	app.beh.focused_id = ID_COMPOSER_INPUT
	thread_draft_bind(app)
}

// ⌘D (.Row) / ⇧⌘D (.Column): split the focused pane and open a new session beside / below it.
// Instant: keyboard-initiated layout changes never animate.
split_open_draft :: proc(app: ^App_State, dir: Split_Dir) -> bool {
	if dir == .Leaf do return false
	si := split_active_index(app)
	if si >= 0 {
		sp := &app.splits[si]
		if split_full(app) do return false
		split_tree_ensure(sp)
		fp := clamp(sp.focused, 0, sp.pane_count - 1)
		group := split_pane_group(app, sp, fp)
		save_current_scroll_positions(app)
		ni := sp.pane_count
		app.split_draft_seq += 1
		serial := app.split_draft_seq
		sp.panes[ni] = -1
		sp.pane_id_len[ni] = 0
		sp.draft_group[ni] = group
		sp.draft_serial[ni] = serial
		app.split_vis.pane_scrolls[ni] = {}
		app.split_vis.pane_auto_scroll[ni] = false
		if !split_tree_insert(sp, fp, ni, dir) {
			sp.draft_serial[ni] = 0
			return false
		}
		sp.pane_count += 1
		split_motion_enter(app, u64(serial), dir == .Row ? .Right : .Below)
		app.split_vis.resizing_div = -1
		split_tree_canonicalize(sp, &app.split_vis)
		_, npi := split_find_draft(app, serial)
		split_focus_draft(app, si, npi)
		return true
	}

	a := app.active_agent
	if a < 0 || a >= app.agent_count do return false
	free_si := split_free(app)
	if free_si < 0 do return false
	save_current_scroll_positions(app)
	app.split_draft_seq += 1
	sp := &app.splits[free_si]
	sp^ = Split_Tab{active = true, pane_count = 2}
	sp.panes[0] = a
	split_set_pane_id(sp, 0, agent_id(&app.agents[a]))
	sp.panes[1] = -1
	sp.draft_group[1] = app.agents[a].group
	sp.draft_serial[1] = app.split_draft_seq
	sp.nodes[0] = Split_Node{dir = dir, a = 1, b = 2, ratio = 0.5}
	sp.nodes[1] = Split_Node{dir = .Leaf, pane = 0}
	sp.nodes[2] = Split_Node{dir = .Leaf, pane = 1}
	sp.node_count = 3
	sp.lead = split_key(sp, 0)
	app.split_vis.pane_scrolls = {}
	restore_split_scroll_positions(app, free_si)
	split_focus_draft(app, free_si, 1)
	return true
}

// Puts session `idx` into draft pane `serial` and focuses it. `keep_words`: it isn't what was typed there
// being sent, so those words become the project's draft.
split_draft_fill :: proc(app: ^App_State, serial: u32, idx: int, keep_words := false) -> bool {
	if serial == 0 || idx < 0 || idx >= app.agent_count do return false
	if osi, _ := find_split_for_agent(app, idx); osi >= 0 do return false
	si, pi := split_find_draft(app, serial)
	if si < 0 do return false
	sp := &app.splits[si]
	if keep_words do home_draft_take_pane(app, serial, sp.draft_group[pi]) // home_drafts.odin
	sp.panes[pi] = idx
	split_set_pane_id(sp, pi, agent_id(&app.agents[idx]))
	sp.draft_serial[pi] = 0
	if app.split_home_draft == serial do app.split_home_draft = 0
	app.split_vis.pane_scrolls[pi] = {}
	app.split_vis.pane_auto_scroll[pi] = true
	focus_split_pane(app, si, pi)
	return true
}

// submit_prompt from a draft pane: remember which pane the new thread belongs in.
split_draft_note_submit :: proc(app: ^App_State) {
	if serial := split_focused_draft(app); serial != 0 do app.split_draft_pending = serial
}

// The thread created by a draft-pane send arrived: put it into that pane.
split_draft_claim :: proc(app: ^App_State, new_idx: int) -> bool {
	serial := app.split_draft_pending
	if serial == 0 do return false
	app.split_draft_pending = 0
	return split_draft_fill(app, serial, new_idx)
}

// ⌘W on a focused draft pane closes the pane.
split_close_focused_draft :: proc(app: ^App_State) -> bool {
	if split_focused_draft(app) == 0 do return false
	si := split_active_index(app)
	split_pane_close(app, si, app.splits[si].focused)
	return true
}

// Launchpad + composer geometry for the focused draft pane (the ⌘T layout, scaled to the pane).
split_draft_home_layout :: proc(app: ^App_State, si: int, hdr_h: f32) -> (col_x, col_w, home_top_y, comp_h: f32, comp_r: Rect, lg: Launchpad_Geom) {
	sp := &app.splits[si]
	return split_draft_pane_layout(app, app.split_vis.pane_rects[clamp(sp.focused, 0, max(0, sp.pane_count - 1))], hdr_h, &app.composer_field, app.composer_attachments[:])
}

// The ⌘T question, smaller where the column is narrower than it.
// Where the heading's words are.
home_title_rect :: proc(app: ^App_State, col_x, top_y, col_w: f32) -> Rect {
	disp := type_spec(.Display, app.size_tier)
	w := min(measure_text(tr(app.locale, .Home_Title), disp.size_pt, disp.style), max(col_w - 16, 0))
	return {col_x + (col_w - w) * 0.5, top_y, w, disp.line_h}
}

draw_home_title :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, disp: Type_Spec, th: ^Theme) {
	s := tr(app.locale, .Home_Title)
	w := measure_text(s, disp.size_pt, disp.style)
	ink := blades_panel_theme(th).text // skin_blades.odin
	ink[3] *= 1 - clip_peek_over({r.x + (r.w - w) * 0.5, r.y, w, r.h}) // clip_peek.odin
	draw_text_center(dl, s, r, w > r.w - 16 ? max(12.0, math.floor(disp.size_pt * (r.w - 16) / w)) : disp.size_pt, ink, disp.style)
}

// The ⌘T layout inside pane rect `pr`, with the composer as high as `field` and `atts` need.
split_draft_pane_layout :: proc(app: ^App_State, pr: Rect, hdr_h: f32, field: ^Text_Field, atts: []string) -> (col_x, col_w, home_top_y, comp_h: f32, comp_r: Rect, lg: Launchpad_Geom) {
	body := Rect{pr.x, pr.y + hdr_h, pr.w, max(0, pr.h - hdr_h)}
	col_x, col_w, _ = chat_column_rect(body, true)
	if col_x < pr.x + CHAT_PANE_COL_MARGIN do col_x, col_w = chat_lane_column(pr.x, pr.w, CHAT_HOME_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN) // a narrow pane
	comp_h = composer_desired_height(field, col_w, true, len(atts), atts)
	home_block_h: f32 = 32.0 + 22.0 + 112.0 + 18.0 + (32.0 * 2 + 8.0)
	floor := skin_page_floor(body.y + body.h) // skin_blades.odin
	body.h = max(0, floor - body.y)
	home_top_y = max(body.y + 42.0, body.y + (body.h - home_block_h) * 0.44)
	comp_r = Rect{col_x, home_top_y + 54.0, col_w, comp_h}
	if over := comp_r.y + comp_h + 6.0 - floor; over > 0 && floor < pr.y + pr.h { // a low pane: closer together, to stay off the footer band
		up := min(over, 4.0)
		home_top_y -= up
		comp_r.y -= up + min(over - up, 10.0)
	}
	lg = compute_launchpad_geom(app, col_x, col_w, home_top_y, comp_r.y + comp_r.h)
	// Launchers that don't fit the pane are left out; ⌘K and ⌘J start the same things.
	bottom := pr.y + pr.h - 8.0
	narrow := col_w < 280.0
	if lg.row2_count > 0 && (narrow || lg.row2[0].r.y + lg.row2[0].r.h > bottom) do lg.row2_count = 0
	if lg.row1_count > 0 && (narrow || lg.row1[0].r.y + lg.row1[0].r.h > bottom) {
		lg.row1_count = 0
		lg.more_btn_r = {}
	}
	return
}

// The full ⌘T view of an unfocused draft pane, drawn at rest (no hover, no caret). Clicking
// anywhere in the pane focuses it (split click handling), which makes it the live ⌘T view.
// `key`: its unsent draft; without one, `unsent` stands in the box. `slot`: composer_rest.odin.
split_draw_draft_body :: proc(dl: ^Draw_List, app: ^App_State, pr: Rect, g: int, key: Td_Key, slot: int, hdr_h: f32, th: ^Theme, unsent := "") {
	old := clip_push(dl, Rect{pr.x, pr.y + hdr_h + 1.0, pr.w, max(0, pr.h - hdr_h - 1.0)})
	defer dl.clip = old
	field, atts := rest_begin(app, slot, key)
	defer rest_end(slot)
	// Geometry uses the current ⌘T project so the checkout cache (git HEAD read on path change)
	// never thrashes between panes; a draft in another project shows its own project pill only.
	col_x, col_w, home_top_y, _, comp_r, lg := split_draft_pane_layout(app, pr, hdr_h, field, atts)
	same_project := g == app.new_chat_group
	grp_lbl := same_project ? new_session_project_label(app) : (g >= 0 && g < app.group_count) ? group_label(&app.groups[g], app.locale) : tr(app.locale, .No_Project)
	ppr := lg.project_pill_r
	if !same_project {
		w := min(col_w * 0.50, measure_text(grp_lbl, 11.5, .Regular) + 46.0)
		ppr = Rect{col_x + (col_w - w) * 0.5, ppr.y, w, ppr.h}
	}
	if !skin_draw_button(dl, ppr, ppr.h * 0.5, th, .Secondary, false, false, -1.0) {
		draw_rect(dl, ppr, Color{0, 0, 0, 0}, ppr.h * 0.5, th.border, 1.0)
	}
	draw_files_icon(dl, ppr.x + 13.0, ppr.y + ppr.h * 0.5, th.text_muted, 11.5)
	draw_text_ellipsized(dl, grp_lbl, ppr.x + 23.0, ppr, max(16.0, ppr.w - 45.0), 11.5, th.text_muted, .Regular)
	draw_chevron_down(dl, ppr.x + ppr.w - 12.0, ppr.y + ppr.h * 0.5, th.text_muted)
	if same_project do remote_machine_chip_draw(dl, app, lg.machine_pill_r, false, th)
	if same_project && lg.has_checkout {
		cr := lg.checkout_pill_r
		if !skin_draw_button(dl, cr, cr.h * 0.5, th, .Secondary, false, false, -1.0) {
			draw_rect(dl, cr, Color{0, 0, 0, 0}, cr.h * 0.5, th.border, 1.0)
		}
		draw_ui_icon(dl, .Git_Branch_02, cr.x + 13.0, cr.y + cr.h * 0.5, 11.5, th.text_muted)
		cbuf: [96]u8
		draw_text_ellipsized(dl, checkout_pill_label(&app.checkout, app.locale, cbuf[:]), cr.x + 23.0, cr, max(16.0, cr.w - 45.0), 11.5, th.text_muted, .Regular)
		draw_chevron_down(dl, cr.x + cr.w - 12.0, cr.y + cr.h * 0.5, th.text_muted)
	}

	disp := type_spec(.Display, app.size_tier)
	draw_home_title(dl, app, Rect{col_x, home_top_y, col_w, disp.line_h}, disp, th)
	for i in 0 ..< lg.row1_count do draw_launchpad_chip(dl, lg.row1[i], false, app.locale, th)
	for i in 0 ..< lg.row2_count do draw_launchpad_chip(dl, lg.row2[i], false, app.locale, th)

	m := model_current(app)
	chip := model_chip(m)
	chip.level = mln_level_in(nil, m) // a new chat's
	chip.live = false
	rest_box_draw(dl, app, field, atts, nil, m, chip, len(unsent) > 0 ? unsent : tr(app.locale, .Composer_Placeholder), false, comp_r, false, th)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// Header text start: top panes clear the sidebar toggle / the window's buttons.
split_pane_header_x :: proc(pr, sheet, sb_toggle_r: Rect) -> f32 {
	if pr.y > sheet.y + 0.5 do return pr.x + 14.0
	return toolbar_text_x(pr.x, sb_toggle_r) // toolbar.odin
}

// One crisp 1pt divider per seam (grip pill on hover / drag). Headers have no underline.
split_draw_dividers :: proc(dl: ^Draw_List, sp: ^Split_Tab, vis: ^Split_Visual_State, th: ^Theme) {
	for di in 0 ..< sp.pane_count - 1 {
		ln := vis.seam_line[di]
		if ln.w <= 0 || ln.h <= 0 do continue
		act := vis.grab.n > 0 && vis.grab.on[di]
		hov := vis.hov_n > 0 && vis.hov[di]
		if skin_draw_split_divider(dl, ln, vis.seam_col[di], act, hov, th) do continue
		draw_rect(dl, ln, (act || hov) ? th.border_strong : th.border)
		if !act && !hov do continue
		gcol := act ? th.text_muted : th.border_strong
		if vis.seam_col[di] {
			w := min(44, ln.w * 0.5)
			draw_rect(dl, Rect{ln.x + (ln.w - w) * 0.5, ln.y - 1.0, w, 3.0}, gcol, 1.5)
		} else {
			h := min(44, ln.h * 0.5)
			draw_rect(dl, Rect{ln.x - 1.0, ln.y + (ln.h - h) * 0.5, 3.0, h}, gcol, 1.5)
		}
	}
}

// Header (and, unfocused, the at-rest ⌘T view) of a draft pane. The focused draft's body is the home
// launchpad + composer, drawn by the normal home path at split_draft_home_layout geometry.
split_draw_draft_pane :: proc(dl: ^Draw_List, app: ^App_State, sp: ^Split_Tab, pi: int, sheet, sb_toggle_r: Rect, hdr_h, hdr_cy_off: f32, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked: bool) {
	vis := &app.split_vis
	pr := vis.pane_rects[pi]
	is_foc := pi == sp.focused && app.active_agent < 0
	_ = skin_draw_titlebar_band(dl, Rect{pr.x, pr.y, pr.w, hdr_h}, th, is_foc)
	g := sp.draft_group[pi]
	grp_lbl := (g >= 0 && g < app.group_count) ? group_label(&app.groups[g], app.locale) : tr(app.locale, .No_Project)
	title := tr(app.locale, .Split_New_Session)
	bc_x := split_pane_header_x(pr, sheet, sb_toggle_r)
	bc_right := split_title_right(vis, sp, pr, sheet, vis.corner_r)
	if theme_skin(th).centered_titles {
		room := bc_right - bc_x - TOOLBAR_MARK_W
		if pr.y <= sheet.y + 0.5 do room -= SPLIT_TITLE_GAP
		if bc_static_natural_w(grp_lbl, title, app.size_tier) > room do grp_lbl = "" // the name before its project
		bc_x += max(0, (bc_right - bc_x - TOOLBAR_MARK_W - bc_static_natural_w(grp_lbl, title, app.size_tier)) * 0.5)
	}
	draw_plus_icon(dl, bc_x + 7.0, pr.y + hdr_h * 0.5, skin_is_blades(th) ? skin_titlebar_fg(th, th.text) : (is_foc ? th.text : th.text_muted), 4.5)
	bc_x += 20.0
	if pr.y <= sheet.y + 0.5 do bc_right -= SPLIT_TITLE_GAP
	_ = bc_draw_static(dl, bc_x, pr.y, hdr_h, max(0, bc_right - bc_x), grp_lbl, title, th, app.size_tier, !is_foc, &vis.draft_name[pi], blocked ? -1e6 : mx, my)

	if !is_foc do split_draw_draft_body(dl, app, pr, g, td_key_pane(sp.draft_serial[pi]), pi, hdr_h, th)
}

split_resize_cursor :: proc(vis: ^Split_Visual_State, sidebar_resize: bool, hov_div: int) -> Cursor_Kind {
	if sidebar_resize do return .EW_Resize
	di := vis.resizing_div >= 0 ? vis.resizing_div : hov_div
	if di >= 0 && di < MAX_SPLIT_PANES && vis.seam_col[di] do return .NS_Resize
	return .EW_Resize
}

// After a launchpad item ran from draft pane `serial`: the new session takes the pane; the Chat
// chip keeps the pane in its ⌘T state (start_new_chat_home left the split).
split_draft_after_launch :: proc(app: ^App_State, serial: u32, chat_home: bool) {
	if chat_home {
		if si, pi := split_find_draft(app, serial); si >= 0 do split_focus_draft(app, si, pi)
	} else if app.active_agent >= 0 {
		_ = split_draft_fill(app, serial, app.active_agent, keep_words = true)
	}
}
