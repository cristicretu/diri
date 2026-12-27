package diri

import "core:fmt"
import "core:math"

// ── Settings › Help: full-scale Diri showcases for Topics 8 through 15 ───────

// ── 8. Changes, worktrees and pull requests ──────────────────────────────────

help_stage_changes :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	visible := help_rect_intersects(Rect{x, y, w, 240.0}, vp)

	// Top bar: real gliding segmented scope switcher + PR status on the right
	scopes := [3]string{"Last turn", "Uncommitted", "Branch"}
	h.diff_tabs_r = Rect{x, y, min(w - 190.0, 316.0), 34.0}
	anim |= help_draw_segmented(dl, h.diff_tabs_r, scopes[:], h.diff_scope, &h.diff_tab_sp, h.reduce, visible, dt, th)

	pr_lbl := "PR #42, checks passing"
	pr_w := measure_text(pr_lbl, 12.0, .Regular) + 26.0
	_ = help_status_tag(dl, x + w - pr_w, y + 5.0, pr_lbl, th.status_active, th)

	// Single clean diff surface (no outer box!)
	diff_h := h.diff_comment ? f32(204.0) : f32(150.0)
	diff_r := Rect{x, y + 46.0, w, diff_h}
	help_surface(dl, diff_r, th, 14.0)

	// File header + Stage toggle
	hdr_r := Rect{diff_r.x + 16.0, diff_r.y + 10.0, diff_r.w - 32.0, 30.0}
	draw_ui_icon(dl, .File_06, hdr_r.x + 8.0, hdr_r.y + 15.0, 13.0, th.text_muted)
	file_names := [3]string{"src/retry.go (last turn)", "src/retry.go (2 hunks)", "src/retry.go (vs main)"}
	st_lbl := h.diff_staged ? "Staged" : "Stage hunk"
	st_w := help_btn_w(st_lbl)
	draw_text_ellipsized(dl, file_names[clamp(h.diff_scope, 0, 2)], hdr_r.x + 24.0, hdr_r, max(60.0, hdr_r.w - st_w - 34.0), 13.0, th.text, .Medium)

	h.diff_stage_r = Rect{hdr_r.x + hdr_r.w - st_w, hdr_r.y + 1.0, st_w, 28.0}
	draw_ff_button(dl, h.diff_stage_r, st_lbl, h.diff_staged ? .Primary : .Outline, th, .Compact, live && rect_contains(h.diff_stage_r, mx, my), false, false)
	draw_rect(dl, Rect{diff_r.x + 14.0, diff_r.y + 46.0, diff_r.w - 28.0, 1.0}, th.border)

	// Generous 26pt monospace diff lines
	del_bg := th.dark ? Color{0.48, 0.14, 0.14, 0.28} : Color{0.88, 0.22, 0.22, 0.11}
	add_bg := th.dark ? Color{0.14, 0.44, 0.22, 0.28} : Color{0.16, 0.64, 0.28, 0.12}
	ly := diff_r.y + 54.0
	draw_rect(dl, Rect{diff_r.x + 14.0, ly, diff_r.w - 28.0, 26.0}, del_bg, 6.0)
	draw_text_ellipsized(dl, "41  -  delay := base * (1 << attempt)", diff_r.x + 44.0, Rect{diff_r.x + 44.0, ly, diff_r.w - 64.0, 26.0}, diff_r.w - 64.0, 12.5, th.text_secondary, .Mono)

	ly += 30.0
	draw_rect(dl, Rect{diff_r.x + 14.0, ly, diff_r.w - 28.0, 26.0}, add_bg, 6.0)
	h.diff_plus_r = Rect{diff_r.x + 20.0, ly + 3.0, 20.0, 20.0}
	phov := live && rect_contains(h.diff_plus_r, mx, my)
	draw_rect(dl, h.diff_plus_r, (h.diff_comment || phov) ? th.primary_bg : th.active_fill, 5.0)
	draw_plus_icon(dl, h.diff_plus_r.x + 10.0, h.diff_plus_r.y + 10.0, (h.diff_comment || phov) ? th.primary_fg : th.text, 4.0)
	draw_text_ellipsized(dl, "41  +  delay := min(base*(1<<attempt), 60*time.Second)", diff_r.x + 44.0, Rect{diff_r.x + 44.0, ly, diff_r.w - 64.0, 26.0}, diff_r.w - 64.0, 12.5, th.text, .Mono)

	// Inline comment section (separated cleanly by spacing, not a boxed card inside a card!)
	ly += 36.0
	if h.diff_comment {
		draw_rect(dl, Rect{diff_r.x + 16.0, ly, 2.5, 68.0}, theme_tok(th, .Link), 1.25)
		draw_text_ellipsized(dl, "Cap retry backoff at 30 seconds instead of 60.", diff_r.x + 28.0, Rect{diff_r.x + 28.0, ly + 2.0, diff_r.w - 44.0, 22.0}, diff_r.w - 44.0, 13.0, th.text, .Regular)
		albl := h.diff_in_prompt ? "Added to prompt (retry.go:41)" : "Add 1 comment to prompt"
		aw := help_btn_w(albl)
		h.diff_add_r = Rect{diff_r.x + 28.0, ly + 34.0, aw, 30.0}
		draw_ff_button(dl, h.diff_add_r, albl, h.diff_in_prompt ? .Secondary : .Primary, th, .Compact, live && rect_contains(h.diff_add_r, mx, my), false, false)
	} else {
		draw_text_ellipsized(dl, "Click + on line 41 to add an inline review comment for the agent.", diff_r.x + 20.0, Rect{diff_r.x + 20.0, ly + 4.0, diff_r.w - 40.0, 20.0}, diff_r.w - 40.0, 12.5, th.text_muted, .Regular)
	}

	return diff_r.y + diff_r.h, anim
}

// ── 9. Notes ─────────────────────────────────────────────────────────────────

help_stage_notes :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	_ = vp
	doc_h: f32 = 212.0
	doc_r := Rect{x, y, w, doc_h}
	help_surface(dl, doc_r, th, 14.0)

	// Note title + slash menu toggle
	draw_text_ellipsized(dl, "Release checklist", doc_r.x + 20.0, Rect{doc_r.x + 20.0, doc_r.y + 16.0, 260.0, 24.0}, 260.0, 16.0, th.text, .Medium)
	sl_lbl := h.note_slash_open ? "Hide / menu" : "Show / menu"
	sl_w := help_btn_w(sl_lbl)
	h.note_slash_r = Rect{doc_r.x + doc_r.w - sl_w - 16.0, doc_r.y + 14.0, sl_w, 28.0}
	draw_ff_button(dl, h.note_slash_r, sl_lbl, .Outline, th, .Compact, live && rect_contains(h.note_slash_r, mx, my), false, false)

	items := [3]string{
		"Verify worktree cleanup on merged pull requests",
		"Run Linux and Windows cross-checks",
		"Publish release notes in What's New",
	}
	content_w := h.note_slash_open ? (doc_r.w - 236.0) : (doc_r.w - 40.0)
	iy := doc_r.y + 54.0
	for text, i in items {
		done := h.note_checks[i]
		row_r := Rect{doc_r.x + 14.0, iy, content_w, 32.0}
		h.note_check_r[i] = row_r
		hov := live && rect_contains(row_r, mx, my)
		if hov do draw_rect(dl, row_r, th.hover_fill, 8.0)
		cb := Rect{row_r.x + 8.0, row_r.y + 7.0, 18.0, 18.0}
		if done {
			draw_rect(dl, cb, th.primary_bg, 5.0)
			draw_check_icon(dl, cb.x + 9.0, cb.y + 9.0, th.primary_fg)
		} else {
			draw_rect(dl, cb, Color{}, 5.0, th.border_strong, 1.0)
		}
		draw_text_ellipsized(dl, text, cb.x + 28.0, row_r, max(40.0, content_w - 44.0), 13.5, done ? th.text_muted : th.text, .Regular)
		iy += 34.0
	}

	// Quiet shared-with-agents footer inside note
	done_n := 0
	for c in h.note_checks do if c do done_n += 1
	fy := doc_r.y + doc_r.h - 36.0
	draw_agent_logo(dl, .Claude, doc_r.x + 28.0, fy + 10.0, 12.5, agent_logo_tint(.Claude, th))
	draw_text_ellipsized(dl, fmt.tprintf("Shared with agents (%d of 3 checked)", done_n), doc_r.x + 42.0, Rect{doc_r.x + 42.0, fy, content_w - 30.0, 20.0}, content_w - 30.0, 12.5, th.text_muted, .Regular)

	// Clean floating slash menu on the right
	if h.note_slash_open {
		menu_r := Rect{doc_r.x + doc_r.w - 204.0, doc_r.y + 52.0, 188.0, 140.0}
		if !th.dark do draw_shadow(dl, menu_r, 12.0, 14.0, 4.0, Color{0, 0, 0, 0.08})
		draw_rect(dl, menu_r, surface_color(th, th.dark ? 3 : 5), 12.0, th.border_strong, 1.0)
		cmds := [4]struct {
			k: string,
			n: string,
		}{
			{"#", "Heading"},
			{"[]", "To-do list"},
			{"```", "Code block"},
			{"$$", "Table or equation"},
		}
		for c, ci in cmds {
			cr := Rect{menu_r.x + 6.0, menu_r.y + 6.0 + f32(ci) * 32.0, menu_r.w - 12.0, 28.0}
			if ci == 1 do draw_rect(dl, cr, th.active_fill, 7.0)
			draw_text_centered_y(dl, c.k, cr.x + 10.0, cr, 12.0, th.text_muted, .Mono)
			draw_text_ellipsized(dl, c.n, cr.x + 42.0, cr, cr.w - 48.0, 12.5, ci == 1 ? th.text : th.text_secondary, .Regular)
		}
	}

	return doc_r.y + doc_r.h, anim
}

// ── 10. Browser and page markup (full-width browser window) ──────────────────

help_stage_browser :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	_ = vp
	br_h: f32 = 224.0
	br_r := Rect{x, y, w, br_h}
	help_surface(dl, br_r, th, 14.0)

	// Spacious 32pt browser toolbar: URL bar + markup tools
	url_r := Rect{br_r.x + 14.0, br_r.y + 12.0, br_r.w - 180.0, 30.0}
	draw_rect(dl, url_r, th.hover_fill, 15.0, th.border, 1.0)
	draw_ui_icon(dl, .Globe_02, url_r.x + 16.0, url_r.y + 15.0, 13.0, th.text_muted)
	draw_text_ellipsized(dl, "localhost:3000/checkout", url_r.x + 32.0, url_r, url_r.w - 44.0, 12.5, th.text_secondary, .Regular)

	tools := [4]UI_Icon{.Pick_Element, .Shape_Box, .Shape_Arrow, .Trash}
	tx := br_r.x + br_r.w - 154.0
	for ic, i in tools {
		tr_r := Rect{tx + f32(i) * 35.0, br_r.y + 12.0, 30.0, 30.0}
		h.markup_btn_r[i] = tr_r
		sel := h.markup_tool == i && i < 3
		hov := live && rect_contains(tr_r, mx, my)
		if sel {
			draw_rect(dl, tr_r, th.active_fill, 15.0, th.border_strong, 1.0)
		} else if hov {
			draw_rect(dl, tr_r, th.hover_fill, 15.0)
		}
		draw_ui_icon(dl, ic, tr_r.x + 15.0, tr_r.y + 15.0, 13.5, sel ? th.text : th.text_secondary)
	}
	draw_rect(dl, Rect{br_r.x + 14.0, br_r.y + 52.0, br_r.w - 28.0, 1.0}, th.border)

	// Clean preview page area (open, zero extra card border!)
	px := br_r.x + 22.0
	py := br_r.y + 68.0
	draw_text_ellipsized(dl, "Order summary", px, Rect{px, py, 240.0, 22.0}, 240.0, 14.5, th.text, .Medium)
	draw_text_ellipsized(dl, "Linen tote, $48.00", px, Rect{px, py + 24.0, 240.0, 20.0}, 240.0, 13.0, th.text_secondary, .Regular)
	pay_r := Rect{px, py + 54.0, 118.0, 32.0}
	draw_rect(dl, pay_r, th.primary_bg, 8.0)
	draw_text_center(dl, "Pay $48.00", pay_r, 13.0, th.primary_fg, .Medium)

	// Interactive markup overlay
	accent := theme_tok(th, .Link)
	switch h.markup_tool {
	case 0: // Pick element
		draw_rect(dl, rect_inset(pay_r, -3.0), help_alpha(accent, 0.14), 10.0, accent, 1.5)
		tag_r := Rect{pay_r.x + pay_r.w + 12.0, pay_r.y + 4.0, 98.0, 24.0}
		draw_rect(dl, tag_r, accent, 6.0)
		draw_text_center(dl, "button.pay", tag_r, 11.5, th.primary_fg, .Mono)
	case 1: // Box region
		box := Rect{px - 8.0, py + 20.0, 270.0, 74.0}
		draw_rect(dl, box, help_alpha(th.status_waiting, 0.10), 8.0, th.status_waiting, 1.5)
	case 2: // Arrow pointing to button
		a0 := [2]f32{pay_r.x + pay_r.w + 76.0, pay_r.y - 8.0}
		a1 := [2]f32{pay_r.x + pay_r.w + 8.0, pay_r.y + 15.0}
		draw_line_piece(dl, a0, a1, 2.0, 2.0, 0, 100, 100, accent)
		draw_line_piece(dl, a1, {a1[0] + 10.0, a1[1] - 6.0}, 2.0, 2.0, 0, 100, 100, accent)
		draw_line_piece(dl, a1, {a1[0] + 7.0, a1[1] + 8.0}, 2.0, 2.0, 0, 100, 100, accent)
	}

	// Right-aligned Add to chat action
	albl := h.markup_sent ? "Attached to chat (PNG, DOM)" : "Add to chat"
	aw := help_btn_w(albl)
	h.markup_add_r = Rect{br_r.x + br_r.w - aw - 18.0, br_r.y + br_r.h - 46.0, aw, 32.0}
	draw_ff_button(dl, h.markup_add_r, albl, h.markup_sent ? .Secondary : .Primary, th, .Compact, live && rect_contains(h.markup_add_r, mx, my), false, false)

	return br_r.y + br_r.h, anim
}

// ── 11. Computer use (authentic cua-rim macOS window with warm ember trail) ──

help_stage_computer_use :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme) -> (end_y: f32, anim: bool) {
	win_h: f32 = 216.0
	win_r := Rect{x, y, w, win_h}
	visible := help_rect_intersects(win_r, vp)
	if visible && !h.reduce do anim = true

	// Spacious macOS window with warm ember perimeter glow (matching cua-rim/native-after.png!)
	ember := RIB_EMBER[1]
	draw_rect(dl, rect_inset(win_r, -2.0), help_alpha(ember, th.dark ? 0.09 : 0.08), 16.0)
	help_surface(dl, win_r, th, 14.0)
	draw_rect(dl, win_r, Color{}, 14.0, help_alpha(ember, th.dark ? 0.52 : 0.45), 1.25)

	// Window titlebar with macOS traffic lights
	draw_rect(dl, Rect{win_r.x + 18.0, win_r.y + 15.0, 10.0, 10.0}, rgba_hex(0xEF4444), 5.0)
	draw_rect(dl, Rect{win_r.x + 34.0, win_r.y + 15.0, 10.0, 10.0}, rgba_hex(0xF59E0B), 5.0)
	draw_rect(dl, Rect{win_r.x + 50.0, win_r.y + 15.0, 10.0, 10.0}, rgba_hex(0x22C55E), 5.0)
	draw_text_right(dl, "Background app, your mouse stays free", Rect{win_r.x, win_r.y + 8.0, win_r.w, 24.0}, 16.0, 12.0, th.text_muted, .Regular)
	draw_rect(dl, Rect{win_r.x + 14.0, win_r.y + 38.0, win_r.w - 28.0, 1.0}, th.border)

	// Clean skeletal app lines + target button (matching cua-rim/native-after.png)
	bx := win_r.x + 28.0
	draw_rect(dl, Rect{bx, win_r.y + 56.0, (win_r.w - 56.0) * 0.62, 8.0}, help_alpha(th.text_muted, 0.28), 4.0)
	draw_rect(dl, Rect{bx, win_r.y + 74.0, (win_r.w - 56.0) * 0.46, 8.0}, help_alpha(th.text_muted, 0.20), 4.0)
	draw_rect(dl, Rect{bx, win_r.y + 92.0, (win_r.w - 56.0) * 0.54, 8.0}, help_alpha(th.text_muted, 0.20), 4.0)

	btn_r := Rect{bx, win_r.y + 142.0, 132.0, 36.0}
	draw_rect(dl, btn_r, th.hover_fill, 10.0, th.border_strong, 1.0)
	draw_text_center(dl, "Confirm deploy", btn_r, 13.0, th.text, .Regular)

	// Curved warm ember cursor trail gliding from upper right to the button
	cycle := h.reduce ? f32(0.72) : f32(math.mod(h.elapsed / 3.6, 1.0))
	u := help_ease_in_out(clamp(cycle / 0.58, 0, 1))
	p0 := [2]f32{win_r.x + win_r.w * 0.56, win_r.y + 96.0}
	p1 := [2]f32{win_r.x + win_r.w * 0.34, win_r.y + 108.0}
	p2 := [2]f32{btn_r.x + btn_r.w * 0.54, btn_r.y + btn_r.h * 0.52}
	TR_N :: 28
	pts: [TR_N + 1][2]f32
	for i in 0 ..= TR_N {
		t := f32(i) / TR_N
		mt := 1.0 - t
		pts[i] = {
			mt * mt * p0[0] + 2 * mt * t * p1[0] + t * t * p2[0],
			mt * mt * p0[1] + 2 * mt * t * p1[1] + t * t * p2[1],
		}
	}
	rib_stroke(dl, pts[:], 0, u * TR_N, 1.6, help_alpha(ember, 0.72), 1e6, 1e6)

	// Current pointer tip + expanding ember click ring on arrival
	mt := 1.0 - u
	px := mt * mt * p0[0] + 2 * mt * u * p1[0] + u * u * p2[0]
	py := mt * mt * p0[1] + 2 * mt * u * p1[1] + u * u * p2[1]
	if cycle > 0.54 {
		sp := clamp((cycle - 0.54) / 0.32, 0, 1)
		rad := 7.0 + 14.0 * help_ease_out(sp)
		draw_rect(dl, Rect{p2[0] - rad, p2[1] - rad, rad * 2, rad * 2}, Color{}, rad, help_alpha(ember, (1.0 - sp) * 0.85), 1.5)
	}
	halo := th.dark ? Color{0.05, 0.05, 0.06, 0.85} : Color{1, 1, 1, 0.94}
	ink := th.dark ? Color{0.97, 0.97, 0.98, 1} : Color{0.10, 0.10, 0.12, 1}
	draw_ui_icon(dl, .Mouse_Pointer, px + 6.5, py + 7.5, 17.5, halo)
	draw_ui_icon(dl, .Mouse_Pointer, px + 6.0, py + 7.0, 16.0, ink)

	return win_r.y + win_r.h, anim
}

// ── 12. Schedules and events ─────────────────────────────────────────────────

help_stage_schedules_events :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	visible := help_rect_intersects(Rect{x, y, w, 198.0}, vp)

	tab_opts := [4]string{"Schedule", "GitHub", "Slack", "Folder"}
	h.event_tabs_r = Rect{x, y, min(w, 380.0), 34.0}
	anim |= help_draw_segmented(dl, h.event_tabs_r, tab_opts[:], h.event_src, &h.event_tab_sp, h.reduce, visible, dt, th)

	srcs := [4]struct {
		trigger: string,
		route:   string,
		untrust: bool,
	}{
		{"Every weekday at 09:00 (wakes Mac)", "Runs CI triage in one reused session and alerts only on failure.", false},
		{"Pull request #184 opened on api", "Routes to Codex in api and keeps every review event in one thread.", true},
		{"Message in #eng-alerts via Socket Mode", "Routes to Claude in ops with no tunnel required.", true},
		{"New invoice PDF dropped in ~/Inbox", "Triggers a local run and can be replayed anytime from the event log.", false},
	}
	cur := srcs[clamp(h.event_src, 0, 3)]

	card_r := Rect{x, y + 46.0, w, 146.0}
	help_surface(dl, card_r, th, 14.0)

	tag_lbl := cur.untrust ? "Untrusted" : "Local"
	tag_col := cur.untrust ? th.status_waiting : th.status_active
	tag_w := measure_text(tag_lbl, 12.0, .Regular) + 26.0
	_ = help_status_tag(dl, card_r.x + card_r.w - tag_w - 16.0, card_r.y + 14.0, tag_lbl, tag_col, th)

	draw_text_ellipsized(dl, cur.trigger, card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 15.0, card_r.w - tag_w - 44.0, 22.0}, card_r.w - tag_w - 44.0, 13.5, th.text, .Medium)
	draw_text_ellipsized(dl, cur.route, card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 42.0, card_r.w - 36.0, 20.0}, card_r.w - 36.0, 12.5, th.text_muted, .Regular)
	draw_rect(dl, Rect{card_r.x + 16.0, card_r.y + 76.0, card_r.w - 32.0, 1.0}, th.border)

	by := card_r.y + 92.0
	if cur.untrust {
		if h.event_reply == 0 {
			w0 := help_btn_w("Approve and send")
			w1 := help_btn_w("Dismiss")
			draw_text_ellipsized(dl, "Draft reply waiting for your approval", card_r.x + 18.0, Rect{card_r.x + 18.0, by, max(60.0, card_r.w - w0 - w1 - 48.0), 32.0}, max(60.0, card_r.w - w0 - w1 - 48.0), 13.0, th.text_secondary, .Regular)
			h.event_reply_r[0] = Rect{card_r.x + card_r.w - w0 - w1 - 24.0, by, w0, 32.0}
			h.event_reply_r[1] = Rect{card_r.x + card_r.w - w1 - 16.0, by, w1, 32.0}
			draw_ff_button(dl, h.event_reply_r[0], "Approve and send", .Primary, th, .Compact, live && rect_contains(h.event_reply_r[0], mx, my), false, false)
			draw_ff_button(dl, h.event_reply_r[1], "Dismiss", .Ghost, th, .Compact, live && rect_contains(h.event_reply_r[1], mx, my), false, false)
		} else {
			done_msg := h.event_reply == 1 ? "Reply approved and posted back to thread." : "Draft dismissed without sending."
			rw := help_btn_w("Reset")
			draw_text_ellipsized(dl, done_msg, card_r.x + 18.0, Rect{card_r.x + 18.0, by, max(60.0, card_r.w - rw - 42.0), 32.0}, max(60.0, card_r.w - rw - 42.0), 13.0, th.text, .Regular)
			h.event_reply_r[2] = Rect{card_r.x + card_r.w - rw - 16.0, by, rw, 32.0}
			draw_ff_button(dl, h.event_reply_r[2], "Reset", .Outline, th, .Compact, live && rect_contains(h.event_reply_r[2], mx, my), false, false)
		}
	} else {
		draw_ui_icon(dl, .Clock, card_r.x + 25.0, by + 16.0, 13.5, th.text_muted)
		local_note := h.event_src == 0 ? "Next run: tomorrow at 09:00 (catches up missed runs within 12 hours)" : "Watches local folder changes directly, no tunnel needed"
		draw_text_ellipsized(dl, local_note, card_r.x + 42.0, Rect{card_r.x + 42.0, by, card_r.w - 58.0, 32.0}, card_r.w - 58.0, 13.0, th.text_secondary, .Regular)
	}

	return card_r.y + card_r.h, anim
}

// ── 13. MCP servers (open clean flow + native Settings switch row) ───────────

help_stage_mcp :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	_ = vp
	card_r := Rect{x, y, w, 178.0}
	help_surface(dl, card_r, th, 14.0)

	// Row 1: Connected servers -> shared across all agents
	draw_text_ellipsized(dl, "Connect once (/mcp), available to Claude, Codex, Gemini, and every local agent", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 14.0, card_r.w - 36.0, 20.0}, card_r.w - 36.0, 12.5, th.text_muted, .Regular)

	servers := [4]struct {
		name: string,
		logo: Logo_Kind,
	}{
		{"GitHub", .GitHub},
		{"Linear", .Linear},
		{"Slack", .Slack},
		{"Notion", .Notion},
	}
	sx := card_r.x + 18.0
	sy := card_r.y + 44.0
	for s in servers {
		sw := measure_text(s.name, 12.5, .Regular) + 48.0
		if sx + sw > card_r.x + card_r.w - 18.0 do break
		sr := Rect{sx, sy, sw, 32.0}
		draw_rect(dl, sr, th.hover_fill, 16.0, th.border, 1.0)
		draw_agent_logo(dl, s.logo, sr.x + 16.0, sr.y + 16.0, 13.0, agent_logo_tint(s.logo, th))
		draw_text_centered_y(dl, s.name, sr.x + 30.0, sr, 12.5, th.text, .Regular)
		draw_status_circle(dl, sr.x + sr.w - 12.0, sr.y + 16.0, true, th.status_active)
		sx += sw + 10.0
	}

	// Hairline + native Settings switch row for Compact mode
	draw_rect(dl, Rect{card_r.x + 16.0, card_r.y + 92.0, card_r.w - 32.0, 1.0}, th.border)
	sw_y := card_r.y + 108.0
	draw_text_ellipsized(dl, "Compact mode", card_r.x + 18.0, Rect{card_r.x + 18.0, sw_y, 200.0, 20.0}, 200.0, 13.5, th.text, .Medium)
	ctx_lbl := h.mcp_compact ? "2 proxy tools in context (find_tools, call_tool)" : "48 tools listed in every chat context"
	if h.mcp_compact {
		draw_status_circle(dl, card_r.x + 23.0, sw_y + 34.0, true, th.status_active)
		draw_text_ellipsized(dl, ctx_lbl, card_r.x + 36.0, Rect{card_r.x + 36.0, sw_y + 24.0, card_r.w - 104.0, 20.0}, card_r.w - 104.0, 12.5, th.text, .Regular)
	} else {
		draw_text_ellipsized(dl, ctx_lbl, card_r.x + 18.0, Rect{card_r.x + 18.0, sw_y + 24.0, card_r.w - 86.0, 20.0}, card_r.w - 86.0, 12.5, th.text_muted, .Regular)
	}
	h.mcp_switch_r = Rect{card_r.x + card_r.w - 52.0, sw_y + 14.0, 34.0, 20.0}
	draw_settings_switch(dl, h.mcp_switch_r, h.mcp_compact, live && rect_contains(h.mcp_switch_r, mx, my), th)

	return card_r.y + card_r.h, anim
}

// ── 14. Remote machines, Cloud and sandboxes ─────────────────────────────────

help_stage_remote_sandboxes :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, dt: f32) -> (end_y: f32, anim: bool) {
	visible := help_rect_intersects(Rect{x, y, w, 194.0}, vp)

	env_opts := [4]string{"This Mac", "Remote host", "Cloud", "Sandbox"}
	h.env_tabs_r = Rect{x, y, min(w, 420.0), 34.0}
	anim |= help_draw_segmented(dl, h.env_tabs_r, env_opts[:], h.env_pick, &h.env_tab_sp, h.reduce, visible, dt, th)

	card_r := Rect{x, y + 46.0, w, 138.0}
	help_surface(dl, card_r, th, 14.0)

	switch h.env_pick {
	case 0:
		draw_text_ellipsized(dl, "Local checkout or isolated git worktree", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 18.0, card_r.w - 36.0, 22.0}, card_r.w - 36.0, 13.5, th.text, .Medium)
		draw_text_wrapped(dl, "Full local access: Changes diff pane, built-in browser, Computer use, 36+ Diri MCP tools, and automatic worktree cleanup once your pull request merges.", card_r.x + 18.0, card_r.y + 46.0, card_r.w - 36.0, 12.5, 18.5, th.text_muted, .Regular)
	case 1:
		draw_text_ellipsized(dl, "dev-linux (SSH over Tailscale)", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 16.0, card_r.w - 130.0, 22.0}, card_r.w - 130.0, 13.5, th.text, .Medium)
		_ = help_status_tag(dl, card_r.x + card_r.w - 94.0, card_r.y + 14.0, "Online", th.status_active, th)
		bar_w := (card_r.w - 56.0) * 0.5
		draw_text_ellipsized(dl, "CPU 24%", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 48.0, bar_w, 18.0}, bar_w, 12.5, th.text_muted, .Regular)
		draw_rect(dl, Rect{card_r.x + 18.0, card_r.y + 70.0, bar_w, 6.0}, th.hover_fill, 3.0)
		draw_rect(dl, Rect{card_r.x + 18.0, card_r.y + 70.0, bar_w * 0.24, 6.0}, theme_tok(th, .Link), 3.0)
		mx_bar := card_r.x + 38.0 + bar_w
		draw_text_ellipsized(dl, "Memory 11 of 32 GB", mx_bar, Rect{mx_bar, card_r.y + 48.0, bar_w, 18.0}, bar_w, 12.5, th.text_muted, .Regular)
		draw_rect(dl, Rect{mx_bar, card_r.y + 70.0, bar_w, 6.0}, th.hover_fill, 3.0)
		draw_rect(dl, Rect{mx_bar, card_r.y + 70.0, bar_w * 0.34, 6.0}, th.status_active, 3.0)
		draw_text_ellipsized(dl, "Sessions survive Mac sleep, share your logins, and support Wake on LAN.", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 98.0, card_r.w - 36.0, 20.0}, card_r.w - 36.0, 12.5, th.text_muted, .Regular)
	case 2:
		draw_agent_logo(dl, .Claude, card_r.x + 26.0, card_r.y + 28.0, 14.0, agent_logo_tint(.Claude, th))
		draw_text_ellipsized(dl, "Claude in the Cloud", card_r.x + 42.0, Rect{card_r.x + 42.0, card_r.y + 17.0, card_r.w - 60.0, 22.0}, card_r.w - 60.0, 13.5, th.text, .Medium)
		draw_text_wrapped(dl, "Starts a Claude session on Anthropic's servers for any git repo. Pull the finished branch and conversation back locally anytime with Continue a cloud session here.", card_r.x + 18.0, card_r.y + 46.0, card_r.w - 36.0, 12.5, 18.5, th.text_muted, .Regular)
	case 3:
		draw_text_ellipsized(dl, "Ubuntu microVM (Apple Container, 4 CPU, 8 GB)", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 16.0, card_r.w - 36.0, 22.0}, card_r.w - 36.0, 13.5, th.text, .Medium)
		draw_text_ellipsized(dl, "Backed by an isolated git worktree on Apple Silicon, removed when archived.", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 42.0, card_r.w - 36.0, 20.0}, card_r.w - 36.0, 12.5, th.text_muted, .Regular)
		draw_rect(dl, Rect{card_r.x + 16.0, card_r.y + 74.0, card_r.w - 32.0, 1.0}, th.border)
		net_lbl := h.sandbox_offline ? "Offline sandbox (no outbound network)" : "Network access enabled"
		draw_text_ellipsized(dl, net_lbl, card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 90.0, card_r.w - 86.0, 24.0}, card_r.w - 86.0, 13.0, th.text, .Regular)
		h.sandbox_net_r = Rect{card_r.x + card_r.w - 52.0, card_r.y + 92.0, 34.0, 20.0}
		draw_settings_switch(dl, h.sandbox_net_r, h.sandbox_offline, live && rect_contains(h.sandbox_net_r, mx, my), th)
	}

	return card_r.y + card_r.h, anim
}

// ── 15. Privacy, accounts and iPhone (full-width single-layer layout) ────────

help_stage_privacy_accounts :: proc(dl: ^Draw_List, h: ^Help_State, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (end_y: f32, anim: bool) {
	_ = vp

	// Full-width Privacy & Secret chip interactive card (single surface, zero box cramming!)
	card_r := Rect{x, y, w, 174.0}
	help_surface(dl, card_r, th, 14.0)

	draw_text_ellipsized(dl, "Privacy mode", card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 16.0, 180.0, 22.0}, 180.0, 13.5, th.text, .Medium)
	h.privacy_switch_r = Rect{card_r.x + card_r.w - 52.0, card_r.y + 17.0, 34.0, 20.0}
	draw_settings_switch(dl, h.privacy_switch_r, h.privacy_on, live && rect_contains(h.privacy_switch_r, mx, my), th)

	// Full-width toolbar preview
	tb_r := Rect{card_r.x + 16.0, card_r.y + 50.0, card_r.w - 32.0, 34.0}
	draw_rect(dl, tb_r, th.hover_fill, 9.0)
	tb_title := h.privacy_on ? "Diri" : "payments, main"
	draw_text_ellipsized(dl, tb_title, tb_r.x + 14.0, tb_r, tb_r.w - 110.0, 13.0, th.text, .Regular)
	if h.privacy_on {
		h.privacy_pill_r = Rect{tb_r.x + tb_r.w - 86.0, tb_r.y + 5.0, 78.0, 24.0}
		draw_rect(dl, h.privacy_pill_r, th.active_fill, 12.0, th.border_strong, 1.0)
		draw_ui_icon(dl, .Eye_Off, h.privacy_pill_r.x + 14.0, h.privacy_pill_r.y + 12.0, 12.0, th.text)
		draw_text_centered_y(dl, "Privacy", h.privacy_pill_r.x + 26.0, h.privacy_pill_r, 11.5, th.text, .Regular)
	}

	// Masked/unmasked account line + clickable secret chip side by side with plenty of room
	email_str := h.privacy_on ? "Account: s•••@••••.dev" : "Account: sam@acme.dev"
	draw_text_ellipsized(dl, email_str, card_r.x + 18.0, Rect{card_r.x + 18.0, card_r.y + 96.0, card_r.w - 36.0, 20.0}, card_r.w - 36.0, 12.5, th.text_secondary, .Regular)

	chip_r := Rect{card_r.x + 16.0, card_r.y + 124.0, card_r.w - 32.0, 34.0}
	h.secret_chip_r = chip_r
	chov := live && rect_contains(chip_r, mx, my)
	draw_rect(dl, chip_r, chov ? th.active_fill : th.hover_fill, 9.0, th.border, 1.0)
	draw_ui_icon(dl, .Lock, chip_r.x + 16.0, chip_r.y + 17.0, 13.0, th.status_active)
	sec_val := (!h.privacy_on && h.secret_revealed) ? "sk-ant-api03-8kQ9...9f2a" : "ANTHROPIC_KEY (saved to local 0600 file)"
	draw_text_ellipsized(dl, sec_val, chip_r.x + 32.0, chip_r, chip_r.w - 64.0, 12.5, th.text, .Mono)
	draw_ui_icon(dl, (!h.privacy_on && h.secret_revealed) ? .Eye : .Eye_Off, chip_r.x + chip_r.w - 18.0, chip_r.y + 17.0, 13.0, th.text_muted)

	// Two calm native Diri rows underneath (matching worktree-cleanup-settings.png!)
	cy := card_r.y + card_r.h + 18.0
	draw_text_ellipsized(dl, "Multi-account failover", x, Rect{x, cy, 240.0, 22.0}, 240.0, 13.5, th.text, .Regular)
	draw_text_right(dl, "5h quota 42%, auto-switches at limit", Rect{x, cy, w, 22.0}, 0, 12.5, th.text_muted, .Regular)
	cy += 34.0
	draw_rect(dl, Rect{x, cy, w, 1.0}, th.border)
	cy += 12.0
	draw_text_ellipsized(dl, "iPhone companion", x, Rect{x, cy, 240.0, 22.0}, 240.0, 13.5, th.text, .Regular)
	draw_text_right(dl, "Private over Tailscale, approve, steer, and edit notes", Rect{x, cy, w, 22.0}, 0, 12.5, th.text_muted, .Regular)

	return cy + 24.0, anim
}
