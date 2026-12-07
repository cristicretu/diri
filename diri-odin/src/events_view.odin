package diri

import "core:fmt"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// FLUID FUNCTIONALISM UI FOR REACTIVE EVENT ENGINE
//
// 1. Thread Header: subtle amber `Untrusted · <source>` pill + `Reset trust`
// 2. Composer Approval Card: inline pending outbound action preview above
//    composer with `Approve & Send`, `Edit` (inline live draft field), `Dismiss`
// 3. Settings > Events Tab:
//    - Loopback webhook URL badge + Copy URL + tunnel tip
//    - Clean 3-segment switcher: Sources | Routes | Event Log
//    - 1-click preset source creation, route toggles, synthetic test triggers,
//      and per-row event Replay
// ═════════════════════════════════════════════════════════════════════════════

EVENTS_MAX_UI_ROWS :: 64

Events_Source_Row_Hit :: struct {
	idx:      int,
	toggle_r: Rect,
	delete_r: Rect,
}

Events_Route_Row_Hit :: struct {
	idx:      int,
	toggle_r: Rect,
	delete_r: Rect,
}

Events_Log_Row_Hit :: struct {
	idx:      int,
	replay_r: Rect,
}

Thread_Taint_Hit :: struct {
	pill_r:  Rect,
	reset_r: Rect,
}

Composer_Approval_Hit :: struct {
	card_r:       Rect,
	approve_r:    Rect,
	edit_r:       Rect,
	dismiss_r:    Rect,
	input_r:      Rect,
	approval_idx: int, // index in Daemon_Client.state.pending_approvals
}

Events_View_State :: struct {
	sub_tab:         int, // 0=Sources, 1=Routes, 2=Log
	scroll:          Scroll_Area,
	list_vp_r:       Rect,
	copy_url_r:      Rect,
	copied_timer:    f32,
	sub_tab_rects:   [3]Rect,
	preset_rects:    [9]Rect,
	add_route_r:     Rect,
	test_btn_rects:  [5]Rect,
	src_rows:        [EVENTS_MAX_UI_ROWS]Events_Source_Row_Hit,
	src_row_count:   int,
	rt_rows:         [EVENTS_MAX_UI_ROWS]Events_Route_Row_Hit,
	rt_row_count:    int,
	log_rows:        [EVENTS_MAX_UI_ROWS]Events_Log_Row_Hit,
	log_row_count:   int,
	// Thread-level UI state (taint pill + inline approval editor)
	taint_hit:       Thread_Taint_Hit,
	approval_hit:    Composer_Approval_Hit,
	editing_appr_id: [64]u8,
	editing_appr_n:  int,
	edit_field:      Text_Field,
}

events_view_init :: proc(ev: ^Events_View_State) {
	ev^ = Events_View_State{
		sub_tab = 0,
	}
	ev.approval_hit.approval_idx = -1
}

events_view_editing_id :: proc(ev: ^Events_View_State) -> string {
	if ev.editing_appr_n <= 0 do return ""
	return string(ev.editing_appr_id[:ev.editing_appr_n])
}

events_view_begin_edit_approval :: proc(ev: ^Events_View_State, pa: ^Pending_Approval) {
	n := min(len(pa.id), len(ev.editing_appr_id))
	if n > 0 do copy(ev.editing_appr_id[:n], pa.id[:n])
	ev.editing_appr_n = n
	field_clear(&ev.edit_field)
	field_append_text(&ev.edit_field, pa.draft_text, true)
}

events_view_cancel_edit_approval :: proc(ev: ^Events_View_State) {
	ev.editing_appr_n = 0
	field_clear(&ev.edit_field)
}

// ── 1. Chat Thread Header: Subtle Untrusted Provenance Pill + Reset Trust ────

// Draws `[● Untrusted · <source> | Reset]` anchored left of `right_x` inside the chat header.
// Returns total horizontal width consumed (including right gap) so breadcrumb stays cleanly clipped!
draw_thread_taint_pill :: proc(
	dl: ^Draw_List,
	right_x, hdr_y, hdr_h: f32,
	taint_source: string,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	out_hit: ^Thread_Taint_Hit,
) -> f32 {
	if out_hit != nil do out_hit^ = {}
	src := len(taint_source) > 0 ? taint_source : "external"
	lbl := fmt.tprintf("Untrusted · %s", src)
	reset_lbl :: "Reset trust"

	lbl_w := measure_text(lbl, 11.0, .Regular)
	rst_w := measure_text(reset_lbl, 10.5, .Regular)
	pill_h: f32 = 24.0
	pill_y := hdr_y + (hdr_h - pill_h) * 0.5
	rst_box_w := rst_w + 14.0
	pill_w := 18.0 + lbl_w + 8.0 + rst_box_w + 6.0
	pill_x := right_x - pill_w

	pill_r := Rect{pill_x, pill_y, pill_w, pill_h}
	rst_r := Rect{pill_r.x + pill_r.w - rst_box_w - 3.0, pill_r.y + 3.0, rst_box_w, pill_h - 6.0}
	if out_hit != nil {
		out_hit.pill_r = pill_r
		out_hit.reset_r = rst_r
	}

	amber := th.dark ? rgba_hex(0xF59E0B) : rgba_hex(0xB45309)
	bg := th.dark ? Color{0.96, 0.62, 0.04, 0.12} : Color{0.96, 0.62, 0.04, 0.10}
	bdr := th.dark ? Color{0.96, 0.62, 0.04, 0.30} : Color{0.71, 0.33, 0.04, 0.24}
	draw_rect(dl, pill_r, bg, pill_h * 0.5, bdr, 1.0)

	// Amber status dot
	draw_rect(dl, Rect{pill_r.x + 8.0, pill_r.y + (pill_h - 6.0) * 0.5, 6.0, 6.0}, amber, 3.0)
	draw_text_centered_y(dl, lbl, pill_r.x + 18.0, pill_r, 11.0, amber, .Regular)

	rhov := !blocked && rect_contains(rst_r, mx, my)
	if rhov {
		draw_rect(dl, rst_r, th.dark ? Color{0.96, 0.62, 0.04, 0.22} : Color{0.71, 0.33, 0.04, 0.14}, rst_r.h * 0.5)
	} else {
		draw_rect(dl, rst_r, th.dark ? Color{1, 1, 1, 0.06} : Color{0, 0, 0, 0.05}, rst_r.h * 0.5)
	}
	draw_text_center(dl, reset_lbl, rst_r, 10.5, rhov ? th.text : th.text_secondary, .Regular)

	return pill_w + 8.0
}

// ── 2. Inline Pending Approval Card Docked Above Composer ────────────────────

events_find_active_approval_for_thread :: proc(approvals: []Pending_Approval, thread_id: string) -> (first_idx: int, total_pending: int) {
	first_idx = -1
	total_pending = 0
	if len(thread_id) == 0 do return -1, 0
	for &pa, i in approvals {
		if pa.thread_id != thread_id do continue
		if pa.status == .Pending || pa.status == .Failed {
			if first_idx < 0 do first_idx = i
			total_pending += 1
		}
	}
	return first_idx, total_pending
}

composer_approval_card_height :: proc(approvals: []Pending_Approval, thread_id: string, is_editing: bool) -> f32 {
	idx, cnt := events_find_active_approval_for_thread(approvals, thread_id)
	if idx < 0 || cnt <= 0 do return 0.0
	return is_editing ? 114.0 : 88.0
}

draw_composer_approval_card :: proc(
	dl: ^Draw_List,
	comp_r: Rect,
	queue_tray_h: f32,
	approvals: []Pending_Approval,
	thread_id: string,
	ev_ui: ^Events_View_State,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	out_ime_rect: ^[4]f32,
) {
	ev_ui.approval_hit = {approval_idx = -1}
	idx, cnt := events_find_active_approval_for_thread(approvals, thread_id)
	if idx < 0 || cnt <= 0 do return

	pa := &approvals[idx]
	is_editing := (events_view_editing_id(ev_ui) == pa.id)
	card_h := composer_approval_card_height(approvals, thread_id, is_editing)
	gap_above := (queue_tray_h > 0) ? (queue_tray_h + 12.0) : 6.0
	card_r := Rect{comp_r.x + 6.0, comp_r.y - card_h - gap_above, max(160.0, comp_r.w - 12.0), card_h}

	ev_ui.approval_hit.card_r = card_r
	ev_ui.approval_hit.approval_idx = idx

	amber := th.dark ? rgba_hex(0xF59E0B) : rgba_hex(0xB45309)
	err_col := rgba_hex(0xEF4444)
	accent := (pa.status == .Failed) ? err_col : amber
	s_base := th.surfaces[2]
	bg := Color{s_base[0], s_base[1], s_base[2], 0.99}
	bdr := (pa.status == .Failed) ? Color{0.94, 0.27, 0.27, 0.36} : Color{0.96, 0.62, 0.04, 0.34}
	draw_rect(dl, card_r, bg, 12.0, bdr, 1.0)

	// Top header row: dot + target_label + status chip on left; action buttons on right
	hdr_y := card_r.y + 8.0
	hdr_h: f32 = 24.0
	draw_rect(dl, Rect{card_r.x + 12.0, hdr_y + 9.0, 6.0, 6.0}, accent, 3.0)

	// Right-side compact buttons: [Approve & Send] [Edit/Cancel] [Dismiss]
	dis_lbl :: "Dismiss"
	ed_lbl := is_editing ? "Cancel" : "Edit"
	app_lbl := (pa.status == .Failed) ? "Retry Send" : "Approve & Send"

	dis_w := measure_text(dis_lbl, 11.0, .Regular) + 16.0
	ed_w := measure_text(ed_lbl, 11.0, .Regular) + 16.0
	app_w := measure_text(app_lbl, 11.0, .Medium) + 20.0

	dis_r := Rect{card_r.x + card_r.w - 10.0 - dis_w, hdr_y, dis_w, hdr_h}
	ed_r := Rect{dis_r.x - 6.0 - ed_w, hdr_y, ed_w, hdr_h}
	app_r := Rect{ed_r.x - 6.0 - app_w, hdr_y, app_w, hdr_h}
	ev_ui.approval_hit.dismiss_r = dis_r
	ev_ui.approval_hit.edit_r = ed_r
	ev_ui.approval_hit.approve_r = app_r

	title_s := len(pa.target_label) > 0 ? pa.target_label : fmt.tprintf("External %s", pa.action_kind)
	if cnt > 1 {
		title_s = fmt.tprintf("%s  (+%d pending)", title_s, cnt - 1)
	}
	title_max := max(40.0, app_r.x - (card_r.x + 24.0) - 8.0)
	draw_text_ellipsized(dl, title_s, card_r.x + 24.0, Rect{card_r.x + 24.0, hdr_y, title_max, hdr_h}, title_max, 12.0, th.text, .Medium)

	// Render buttons
	app_hov := !blocked && rect_contains(app_r, mx, my)
	ed_hov := !blocked && rect_contains(ed_r, mx, my)
	dis_hov := !blocked && rect_contains(dis_r, mx, my)

	draw_ff_button(dl, app_r, app_lbl, .Primary, th, .Compact, app_hov, false, false)
	draw_ff_button(dl, ed_r, ed_lbl, .Outline, th, .Compact, ed_hov, false, false)
	draw_ff_button(dl, dis_r, dis_lbl, .Ghost, th, .Compact, dis_hov, false, false)

	// Body: either live inline Text_Field (when editing) OR crisp wrapped draft preview
	body_r := Rect{card_r.x + 12.0, hdr_y + hdr_h + 8.0, max(60.0, card_r.w - 24.0), card_r.h - (hdr_h + 24.0)}
	if is_editing {
		ev_ui.approval_hit.input_r = body_r
		draw_rect(dl, body_r, th.surfaces[0], 9.0, th.focus_ring, 1.5)
		cur_txt := field_str(&ev_ui.edit_field)
		pad_r := Rect{body_r.x + 10.0, body_r.y + 6.0, max(20.0, body_r.w - 20.0), max(16.0, body_r.h - 12.0)}
		if len(cur_txt) == 0 {
			draw_text_ellipsized(dl, "Edit draft reply before sending…", pad_r.x, pad_r, pad_r.w, 12.0, th.text_muted, .Regular)
		} else {
			draw_text_wrapped(dl, cur_txt, pad_r.x, pad_r.y, pad_r.w, 12.0, 17.0, th.text, .Regular)
		}
		// Simple caret at end of text
		if out_ime_rect != nil {
			out_ime_rect^ = {pad_r.x, pad_r.y, 2.0, 16.0}
		}
	} else {
		if pa.status == .Failed && len(pa.error_msg) > 0 {
			draw_text_ellipsized(dl, pa.error_msg, body_r.x, Rect{body_r.x, body_r.y, body_r.w, 16.0}, body_r.w, 11.0, err_col, .Regular)
			draw_text_ellipsized(dl, pa.draft_text, body_r.x, Rect{body_r.x, body_r.y + 18.0, body_r.w, 18.0}, body_r.w, 12.0, th.text_secondary, .Regular)
		} else {
			_ = draw_text_wrapped(dl, pa.draft_text, body_r.x, body_r.y, body_r.w, 12.0, 17.0, th.text_secondary, .Regular)
		}
	}
}

events_approval_handle_click :: proc(
	ev_ui: ^Events_View_State,
	daemon: ^Daemon_Client,
	mx, my: f32,
) -> bool {
	hit := &ev_ui.approval_hit
	if hit.approval_idx < 0 || hit.card_r.w <= 0 || !rect_contains(hit.card_r, mx, my) {
		return false
	}
	if hit.approval_idx >= len(daemon.state.pending_approvals) do return false
	pa := &daemon.state.pending_approvals[hit.approval_idx]
	is_editing := (events_view_editing_id(ev_ui) == pa.id)

	if rect_contains(hit.approve_r, mx, my) {
		if is_editing {
			draft := field_str(&ev_ui.edit_field)
			_ = daemon_client_events_approve_action(daemon, pa.id, draft, true)
			events_view_cancel_edit_approval(ev_ui)
		} else {
			_ = daemon_client_events_approve_action(daemon, pa.id)
		}
		return true
	}
	if rect_contains(hit.edit_r, mx, my) {
		if is_editing {
			events_view_cancel_edit_approval(ev_ui)
		} else {
			events_view_begin_edit_approval(ev_ui, pa)
		}
		return true
	}
	if rect_contains(hit.dismiss_r, mx, my) {
		if is_editing do events_view_cancel_edit_approval(ev_ui)
		_ = daemon_client_events_dismiss_action(daemon, pa.id)
		return true
	}
	return true
}

// ── 3. Settings > Events Page (Clean Fluid Functionalism!) ───────────────────

@(private = "file")
draw_events_chip :: proc(dl: ^Draw_List, x, y: f32, label: string, fg, bg, bdr: Color) -> f32 {
	w := measure_text(label, 10.5, .Regular) + 14.0
	r := Rect{x, y, w, 20.0}
	draw_rect(dl, r, bg, 10.0, bdr, bdr[3] > 0 ? 1.0 : 0.0)
	draw_text_center(dl, label, r, 10.5, fg, .Regular)
	return w
}

@(private = "file")
events_outcome_colors :: proc(outcome: string, th: ^Theme) -> (label: string, fg: Color, bg: Color) {
	switch outcome {
	case "dispatched":
		c := th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)
		return "Dispatched", c, Color{c[0], c[1], c[2], 0.13}
	case "debounced":
		c := th.dark ? rgba_hex(0xFBBF24) : rgba_hex(0xD97706)
		return "Debounced", c, Color{c[0], c[1], c[2], 0.13}
	case "throttled":
		c := th.dark ? rgba_hex(0xFBBF24) : rgba_hex(0xD97706)
		return "Throttled", c, Color{c[0], c[1], c[2], 0.13}
	case "filtered_when":
		return "Filtered", th.text_muted, th.hover_fill
	case "bad_signature":
		c := rgba_hex(0xEF4444)
		return "Bad Sig", c, Color{c[0], c[1], c[2], 0.14}
	case "rate_limited":
		c := rgba_hex(0xEF4444)
		return "Rate Limit", c, Color{c[0], c[1], c[2], 0.14}
	case "failed":
		c := rgba_hex(0xEF4444)
		return "Failed", c, Color{c[0], c[1], c[2], 0.14}
	case:
		return "No Route", th.text_muted, th.hover_fill
	}
}

@(private = "file")
events_status_colors :: proc(status: string, th: ^Theme) -> (label: string, fg: Color, bg: Color) {
	switch status {
	case "live":
		c := th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)
		return "Live", c, Color{c[0], c[1], c[2], 0.14}
	case "connecting":
		c := th.dark ? rgba_hex(0xFBBF24) : rgba_hex(0xD97706)
		return "Connecting", c, Color{c[0], c[1], c[2], 0.14}
	case "error":
		c := rgba_hex(0xEF4444)
		return "Error", c, Color{c[0], c[1], c[2], 0.14}
	case:
		return "Idle", th.text_muted, th.hover_fill
	}
}

draw_events_settings_page :: proc(
	dl: ^Draw_List,
	pane: Rect,
	snap: ^Events_Client_Snapshot,
	ev_ui: ^Events_View_State,
	th: ^Theme,
	mx, my: f32,
	interactive: bool,
	dt: f32,
) -> (anim: bool, cursor_pointer: bool) {
	if ev_ui.copied_timer > 0 {
		ev_ui.copied_timer = max(0, ev_ui.copied_timer - dt)
		anim = true
	}

	ev_ui.src_row_count = 0
	ev_ui.rt_row_count = 0
	ev_ui.log_row_count = 0
	ev_ui.add_route_r = {}
	for i in 0 ..< len(ev_ui.preset_rects) do ev_ui.preset_rects[i] = {}
	for i in 0 ..< len(ev_ui.test_btn_rects) do ev_ui.test_btn_rects[i] = {}

	px := pane.x + 28.0
	pw := max(260.0, pane.w - 56.0)
	y := pane.y + 74.0

	// ── 1. Loopback Webhook Receiver Badge + Copy URL + Tunnel Tip ──────────
	card_r := Rect{px, y, pw, 62.0}
	draw_rect(dl, card_r, th.surfaces[2], 12.0, th.border, 1.0)

	port := snap.webhook_port > 0 ? snap.webhook_port : EVENTS_DEFAULT_WEBHOOK_PORT
	hook_url := len(snap.webhook_url) > 0 ? fmt.tprintf("%s<name>", snap.webhook_url) : fmt.tprintf("http://127.0.0.1:%d/hook/<name>", port)

	// Status dot + URL
	dot_col := snap.webhook_running ? (th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)) : th.text_muted
	draw_rect(dl, Rect{card_r.x + 14.0, card_r.y + 16.0, 7.0, 7.0}, dot_col, 3.5)

	copy_lbl := (ev_ui.copied_timer > 0) ? "Copied ✓" : "Copy URL"
	copy_w := measure_text(copy_lbl, 11.5, .Regular) + 20.0
	copy_r := Rect{card_r.x + card_r.w - 12.0 - copy_w, card_r.y + 8.0, copy_w, 26.0}
	ev_ui.copy_url_r = copy_r
	c_hov := interactive && rect_contains(copy_r, mx, my)
	if c_hov do cursor_pointer = true
	draw_ff_button(dl, copy_r, copy_lbl, .Outline, th, .Compact, c_hov, false, false)

	url_max := max(60.0, copy_r.x - (card_r.x + 28.0) - 10.0)
	draw_text_ellipsized(dl, hook_url, card_r.x + 28.0, Rect{card_r.x + 28.0, card_r.y + 9.0, url_max, 22.0}, url_max, 12.0, th.text, .Mono)

	tip := "Loopback-only (127.0.0.1) · Tunnel externally via tailscale funnel or cloudflared -> /hook/"
	draw_text_ellipsized(dl, tip, card_r.x + 14.0, Rect{card_r.x + 14.0, card_r.y + 36.0, card_r.w - 28.0, 18.0}, card_r.w - 28.0, 11.0, th.text_muted, .Regular)
	y += 74.0

	// ── 2. Segmented Sub-Tab Switcher: [Sources (N) | Routes (N) | Event Log (N)] ─
	tab_labels := [3]string{
		fmt.tprintf("Sources (%d)", len(snap.sources)),
		fmt.tprintf("Routes (%d)", len(snap.routes)),
		fmt.tprintf("Event Log (%d)", len(snap.log)),
	}
	seg_x := px
	seg_h: f32 = 28.0
	for i in 0 ..< 3 {
		tw := measure_text(tab_labels[i], 12.0, .Regular) + 24.0
		tr := Rect{seg_x, y, tw, seg_h}
		ev_ui.sub_tab_rects[i] = tr
		sel := (ev_ui.sub_tab == i)
		hov := interactive && rect_contains(tr, mx, my)
		if hov do cursor_pointer = true
		if sel {
			draw_rect(dl, tr, th.active_fill, seg_h * 0.5, th.border_strong, 1.0)
		} else if hov {
			draw_rect(dl, tr, th.hover_fill, seg_h * 0.5)
		}
		draw_text_center(dl, tab_labels[i], tr, 12.0, sel ? th.text : (hov ? th.text_secondary : th.text_muted), .Regular)
		seg_x += tw + 6.0
	}

	// Quick action on right side of tab strip for Routes tab
	if ev_ui.sub_tab == 1 {
		ar_lbl :: "+ Add Route"
		ar_w := measure_text(ar_lbl, 11.5, .Medium) + 20.0
		ar_r := Rect{px + pw - ar_w, y + 1.0, ar_w, 26.0}
		ev_ui.add_route_r = ar_r
		ahov := interactive && rect_contains(ar_r, mx, my)
		if ahov do cursor_pointer = true
		draw_ff_button(dl, ar_r, ar_lbl, .Primary, th, .Compact, ahov, false, false)
	}
	y += 38.0

	// ── 3. Contextual Action Bar (Add Source Presets OR 1-Click Test Event) ──
	if ev_ui.sub_tab == 0 {
		preset_names := [9]string{"+ Slack", "+ GitHub", "+ Linear", "+ Sentry", "+ Vercel", "+ Webhook", "+ Folder", "+ Git", "+ Cmd"}
		bx := px
		by := y
		for i in 0 ..< 9 {
			bw := measure_text(preset_names[i], 11.0, .Regular) + 14.0
			if bx + bw > px + pw && bx > px {
				bx = px
				by += 28.0
			}
			br := Rect{bx, by, bw, 24.0}
			ev_ui.preset_rects[i] = br
			bhov := interactive && rect_contains(br, mx, my)
			if bhov do cursor_pointer = true
			draw_rect(dl, br, bhov ? th.active_fill : th.surfaces[2], 12.0, th.border, 1.0)
			draw_text_center(dl, preset_names[i], br, 11.0, bhov ? th.text : th.text_secondary, .Regular)
			bx += bw + 6.0
		}
		y = by + 34.0
	} else if ev_ui.sub_tab == 2 {
		draw_text_centered_y(dl, "Test event:", px, Rect{px, y, 72.0, 24.0}, 11.5, th.text_muted, .Regular)
		test_provs := [5]string{"Slack", "GitHub", "Linear", "Sentry", "Vercel"}
		bx := px + 74.0
		for i in 0 ..< 5 {
			bw := measure_text(test_provs[i], 11.0, .Regular) + 18.0
			br := Rect{bx, y, bw, 24.0}
			ev_ui.test_btn_rects[i] = br
			bhov := interactive && rect_contains(br, mx, my)
			if bhov do cursor_pointer = true
			draw_rect(dl, br, bhov ? th.active_fill : th.surfaces[2], 12.0, th.border, 1.0)
			draw_text_center(dl, test_provs[i], br, 11.0, bhov ? th.text : th.text_secondary, .Regular)
			bx += bw + 6.0
		}
		y += 34.0
	}

	// ── 4. Scrollable List Viewport ──────────────────────────────────────────
	vp_h := max(80.0, (pane.y + pane.h - 20.0) - y)
	vp := Rect{px, y, pw, vp_h}
	ev_ui.list_vp_r = vp

	old_clip := clip_push(dl, vp)
	cy := vp.y - ev_ui.scroll.offset
	content_h: f32 = 0

	switch ev_ui.sub_tab {
	case 0: // Sources
		if len(snap.sources) == 0 {
			draw_text_center(dl, "No event sources configured yet. Click a preset above to add one.", Rect{vp.x, vp.y + 24.0, vp.w, 28.0}, 12.5, th.text_muted, .Regular)
			content_h = 80.0
		} else {
			for &s, i in snap.sources {
				row_h: f32 = 52.0
				rr := Rect{vp.x, cy, vp.w, row_h}
				draw_rect(dl, rr, th.surfaces[2], 10.0, th.border, 1.0)

				// Right controls: [On/Off] [×]
				del_r := Rect{rr.x + rr.w - 30.0, rr.y + 13.0, 24.0, 24.0}
				tog_lbl := s.enabled ? "Enabled" : "Paused"
				tog_w := measure_text(tog_lbl, 11.0, .Regular) + 16.0
				tog_r := Rect{del_r.x - 6.0 - tog_w, rr.y + 14.0, tog_w, 22.0}

				in_vp := (rr.y + rr.h >= vp.y && rr.y <= vp.y + vp.h)
				if in_vp && ev_ui.src_row_count < EVENTS_MAX_UI_ROWS {
					ev_ui.src_rows[ev_ui.src_row_count] = Events_Source_Row_Hit{idx = i, toggle_r = tog_r, delete_r = del_r}
					ev_ui.src_row_count += 1
				}

				thov := interactive && in_vp && rect_contains(tog_r, mx, my)
				dhov := interactive && in_vp && rect_contains(del_r, mx, my)
				if thov || dhov do cursor_pointer = true

				// Left: name + kind chip + live status chip
				tx := rr.x + 12.0
				nw := measure_text(s.name, 13.0, .Medium)
				draw_text_centered_y(dl, s.name, tx, Rect{tx, rr.y + 6.0, min(nw + 4.0, 180.0), 20.0}, 13.0, th.text, .Medium)
				cx := tx + min(nw + 10.0, 188.0)
				cx += draw_events_chip(dl, cx, rr.y + 6.0, event_source_kind_label(s.kind), th.text_secondary, th.hover_fill, th.border) + 6.0
				st_lbl, st_fg, st_bg := events_status_colors(s.status, th)
				_ = draw_events_chip(dl, cx, rr.y + 6.0, st_lbl, st_fg, st_bg, {})

				// Subtitle: endpoint path, Slack socket mode, or local watch path
				sub := ""
				if s.kind == .Slack {
					sub = len(s.last_error) > 0 ? fmt.tprintf("Socket Mode error: %s", s.last_error) : "Slack Socket Mode (outbound wss:// · zero tunnel)"
				} else if event_source_is_webhook_kind(s.kind) {
					sub = fmt.tprintf("POST /hook/%s · %s", s.name, s.open ? "open" : (len(s.secret) > 0 ? "HMAC/Bearer signed" : "secret required"))
				} else if s.kind == .Folder {
					sub = fmt.tprintf("Watch dir: %s (%s)", len(s.path) > 0 ? s.path : "~", len(s.glob) > 0 ? s.glob : "*")
				} else if s.kind == .Git {
					sub = fmt.tprintf("Git HEAD: %s", len(s.path) > 0 ? s.path : ".")
				} else if s.kind == .Command {
					sub = fmt.tprintf("Every %ds · %d argv", max(5, s.interval_secs), len(s.command_argv))
				}
				sub_max := max(40.0, tog_r.x - tx - 10.0)
				draw_text_ellipsized(dl, sub, tx, Rect{tx, rr.y + 28.0, sub_max, 18.0}, sub_max, 11.0, len(s.last_error) > 0 ? rgba_hex(0xEF4444) : th.text_muted, .Regular)

				draw_rect(dl, tog_r, thov ? th.active_fill : th.hover_fill, 11.0, th.border, 1.0)
				draw_text_center(dl, tog_lbl, tog_r, 11.0, s.enabled ? th.text : th.text_muted, .Regular)
				if dhov do draw_rect(dl, del_r, th.hover_fill, 6.0)
				draw_ui_icon(dl, .X_Close, del_r.x + 12.0, del_r.y + 12.0, 11.5, dhov ? th.text : th.text_muted)

				cy += row_h + 8.0
				content_h += row_h + 8.0
			}
		}

	case 1: // Routes
		if len(snap.routes) == 0 {
			draw_text_center(dl, "No routes yet. Click '+ Add Route' or add a source preset to start routing events.", Rect{vp.x, vp.y + 24.0, vp.w, 28.0}, 12.5, th.text_muted, .Regular)
			content_h = 80.0
		} else {
			for &r, i in snap.routes {
				row_h: f32 = 60.0
				rr := Rect{vp.x, cy, vp.w, row_h}
				draw_rect(dl, rr, th.surfaces[2], 10.0, th.border, 1.0)

				del_r := Rect{rr.x + rr.w - 30.0, rr.y + 17.0, 24.0, 24.0}
				tog_lbl := r.enabled ? "On" : "Off"
				tog_w: f32 = 42.0
				tog_r := Rect{del_r.x - 6.0 - tog_w, rr.y + 18.0, tog_w, 22.0}

				in_vp := (rr.y + rr.h >= vp.y && rr.y <= vp.y + vp.h)
				if in_vp && ev_ui.rt_row_count < EVENTS_MAX_UI_ROWS {
					ev_ui.rt_rows[ev_ui.rt_row_count] = Events_Route_Row_Hit{idx = i, toggle_r = tog_r, delete_r = del_r}
					ev_ui.rt_row_count += 1
				}

				thov := interactive && in_vp && rect_contains(tog_r, mx, my)
				dhov := interactive && in_vp && rect_contains(del_r, mx, my)
				if thov || dhov do cursor_pointer = true

				tx := rr.x + 12.0
				title_max := max(40.0, tog_r.x - tx - 14.0)
				hdr_s := fmt.tprintf("%s   (%s -> %s)", r.name, r.source_name, r.event_glob)
				draw_text_ellipsized(dl, hdr_s, tx, Rect{tx, rr.y + 7.0, title_max, 20.0}, title_max, 12.5, th.text, .Medium)

				// Badges row: routing mode + approval policy + timing + when summary
				bx := tx
				by := rr.y + 32.0
				rm_lbl := (r.routing_mode == .Thread_Keyed) ? "Thread-Keyed" : "Shared"
				bx += draw_events_chip(dl, bx, by, rm_lbl, th.text_secondary, th.hover_fill, th.border) + 5.0
				ap_lbl := (r.approval_policy == .Review_Before_Send) ? "Review" : "Auto"
				ap_col := (r.approval_policy == .Review_Before_Send) ? (th.dark ? rgba_hex(0xF59E0B) : rgba_hex(0xB45309)) : (th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669))
				bx += draw_events_chip(dl, bx, by, ap_lbl, ap_col, Color{ap_col[0], ap_col[1], ap_col[2], 0.12}, {}) + 5.0

				if r.debounce_ms > 0 {
					bx += draw_events_chip(dl, bx, by, fmt.tprintf("deb %dms", r.debounce_ms), th.text_muted, th.hover_fill, {}) + 5.0
				}
				if r.throttle_ms > 0 {
					bx += draw_events_chip(dl, bx, by, fmt.tprintf("thr %dms", r.throttle_ms), th.text_muted, th.hover_fill, {}) + 5.0
				}
				if len(r.when_conds) > 0 {
					wc0 := r.when_conds[0]
					ws := fmt.tprintf("when %s %s %s", wc0.path, event_when_op_str(wc0.op), wc0.value)
					if len(r.when_conds) > 1 do ws = fmt.tprintf("%s +%d", ws, len(r.when_conds) - 1)
					rem_w := max(0, tog_r.x - bx - 8.0)
					if rem_w > 40.0 {
						draw_text_ellipsized(dl, ws, bx + 2.0, Rect{bx + 2.0, by, rem_w, 20.0}, rem_w, 10.5, th.text_muted, .Mono)
					}
				}

				on_col := th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)
				draw_rect(dl, tog_r, r.enabled ? Color{on_col[0], on_col[1], on_col[2], 0.16} : th.hover_fill, 11.0, thov ? th.border_strong : th.border, 1.0)
				draw_text_center(dl, tog_lbl, tog_r, 11.0, r.enabled ? on_col : th.text_muted, .Regular)
				if dhov do draw_rect(dl, del_r, th.hover_fill, 6.0)
				draw_ui_icon(dl, .X_Close, del_r.x + 12.0, del_r.y + 12.0, 11.5, dhov ? th.text : th.text_muted)

				cy += row_h + 8.0
				content_h += row_h + 8.0
			}
		}

	case 2: // Event Log
		if len(snap.log) == 0 {
			draw_text_center(dl, "No events recorded yet. Click a Test Event button above to run a live synthetic event.", Rect{vp.x, vp.y + 24.0, vp.w, 28.0}, 12.5, th.text_muted, .Regular)
			content_h = 80.0
		} else {
			for &e, i in snap.log {
				row_h: f32 = 48.0
				rr := Rect{vp.x, cy, vp.w, row_h}
				draw_rect(dl, rr, th.surfaces[2], 10.0, th.border, 1.0)

				rp_lbl :: "Replay"
				rp_w := measure_text(rp_lbl, 11.0, .Regular) + 18.0
				rp_r := Rect{rr.x + rr.w - 10.0 - rp_w, rr.y + 13.0, rp_w, 22.0}

				in_vp := (rr.y + rr.h >= vp.y && rr.y <= vp.y + vp.h)
				if in_vp && ev_ui.log_row_count < EVENTS_MAX_UI_ROWS {
					ev_ui.log_rows[ev_ui.log_row_count] = Events_Log_Row_Hit{idx = i, replay_r = rp_r}
					ev_ui.log_row_count += 1
				}
				rhov := interactive && in_vp && rect_contains(rp_r, mx, my)
				if rhov do cursor_pointer = true

				tx := rr.x + 12.0
				out_lbl, out_fg, out_bg := events_outcome_colors(e.outcome, th)
				cw := draw_events_chip(dl, tx, rr.y + 6.0, out_lbl, out_fg, out_bg, {})

				top_s := fmt.tprintf("%s · %s", e.source, e.event_type)
				if len(e.route_name) > 0 {
					top_s = fmt.tprintf("%s -> %s", top_s, e.route_name)
				}
				top_max := max(40.0, rp_r.x - (tx + cw + 8.0) - 8.0)
				draw_text_ellipsized(dl, top_s, tx + cw + 8.0, Rect{tx + cw + 8.0, rr.y + 6.0, top_max, 20.0}, top_max, 12.0, th.text, .Regular)

				sub_s := len(e.summary) > 0 ? e.summary : e.trust
				sub_max := max(40.0, rp_r.x - tx - 10.0)
				draw_text_ellipsized(dl, sub_s, tx, Rect{tx, rr.y + 27.0, sub_max, 16.0}, sub_max, 11.0, th.text_muted, .Regular)

				draw_rect(dl, rp_r, rhov ? th.active_fill : th.hover_fill, 11.0, th.border, 1.0)
				draw_text_center(dl, rp_lbl, rp_r, 11.0, rhov ? th.text : th.text_secondary, .Regular)

				cy += row_h + 6.0
				content_h += row_h + 6.0
			}
		}
	}

	dl.clip = old_clip
	ev_ui.scroll.content_h = content_h
	max_s := max(0, content_h - vp.h)
	ev_ui.scroll.offset = clamp(ev_ui.scroll.offset, 0, max_s)
	anim |= draw_overlay_scrollbar(dl, vp, &ev_ui.scroll, mx, my, th, dt)
	return anim, cursor_pointer
}

events_view_handle_scroll :: proc(ev_ui: ^Events_View_State, mx, my, dy: f32) -> bool {
	if ev_ui.list_vp_r.w > 0 && rect_contains(ev_ui.list_vp_r, mx, my) {
		scroll_area_wheel(&ev_ui.scroll, dy, ev_ui.list_vp_r.h)
		return true
	}
	return false
}

@(private = "file")
events_make_preset_source_and_route :: proc(preset_idx: int, daemon: ^Daemon_Client) {
	src: Event_Source
	rt: Event_Route
	defer {
		event_source_destroy(&src)
		event_route_destroy(&rt)
	}

	switch preset_idx {
	case 0: // Slack Socket Mode
		src = Event_Source{
			name      = strings.clone("slack"),
			kind      = .Slack,
			enabled   = true,
			app_token = strings.clone("${SLACK_APP_TOKEN}"),
			bot_token = strings.clone("${SLACK_BOT_TOKEN}"),
		}
		rt = Event_Route{
			name            = strings.clone("Slack Mentions"),
			enabled         = true,
			source_name     = strings.clone("slack"),
			event_glob      = strings.clone("app_mention"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 1: // GitHub
		src = Event_Source{
			name      = strings.clone("github"),
			kind      = .GitHub,
			enabled   = true,
			secret    = strings.clone("${GITHUB_WEBHOOK_SECRET}"),
			api_token = strings.clone("${GITHUB_TOKEN}"),
		}
		rt = Event_Route{
			name            = strings.clone("GitHub PRs & Comments"),
			enabled         = true,
			source_name     = strings.clone("github"),
			event_glob      = strings.clone("pull_request.*"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 2: // Linear
		src = Event_Source{
			name      = strings.clone("linear"),
			kind      = .Linear,
			enabled   = true,
			secret    = strings.clone("${LINEAR_WEBHOOK_SECRET}"),
			api_token = strings.clone("${LINEAR_API_KEY}"),
		}
		rt = Event_Route{
			name            = strings.clone("Linear Issues"),
			enabled         = true,
			source_name     = strings.clone("linear"),
			event_glob      = strings.clone("issue.*"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 3: // Sentry
		src = Event_Source{
			name    = strings.clone("sentry"),
			kind    = .Sentry,
			enabled = true,
			secret  = strings.clone("${SENTRY_CLIENT_SECRET}"),
		}
		rt = Event_Route{
			name            = strings.clone("Sentry Errors"),
			enabled         = true,
			source_name     = strings.clone("sentry"),
			event_glob      = strings.clone("issue.*"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 4: // Vercel
		src = Event_Source{
			name    = strings.clone("vercel"),
			kind    = .Vercel,
			enabled = true,
			secret  = strings.clone("${VERCEL_WEBHOOK_SECRET}"),
		}
		rt = Event_Route{
			name            = strings.clone("Vercel Deploy Errors"),
			enabled         = true,
			source_name     = strings.clone("vercel"),
			event_glob      = strings.clone("deployment.error"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 5: // Generic Webhook
		src = Event_Source{
			name    = strings.clone("webhook"),
			kind    = .Webhook,
			enabled = true,
			secret  = strings.clone("${DIRI_WEBHOOK_SECRET}"),
		}
		rt = Event_Route{
			name            = strings.clone("Generic Webhook"),
			enabled         = true,
			source_name     = strings.clone("webhook"),
			event_glob      = strings.clone("*"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 6: // Folder
		src = Event_Source{
			name          = strings.clone("inbox"),
			kind          = .Folder,
			enabled       = true,
			path          = strings.clone("/tmp/diri-inbox"),
			glob          = strings.clone("*.md"),
			interval_secs = 5,
		}
		rt = Event_Route{
			name            = strings.clone("Inbox Folder Watcher"),
			enabled         = true,
			source_name     = strings.clone("inbox"),
			event_glob      = strings.clone("folder.file_changed"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 7: // Git
		cwd_p := len(daemon.state.groups) > 0 ? daemon.state.groups[0].path : "."
		src = Event_Source{
			name          = strings.clone("repo"),
			kind          = .Git,
			enabled       = true,
			path          = strings.clone(cwd_p),
			interval_secs = 5,
		}
		rt = Event_Route{
			name            = strings.clone("Git Commit & Branch Watcher"),
			enabled         = true,
			source_name     = strings.clone("repo"),
			event_glob      = strings.clone("git.*"),
			routing_mode    = .Shared_Thread,
			approval_policy = .Review_Before_Send,
		}
	case: // Command
		src = Event_Source{
			name          = strings.clone("healthcheck"),
			kind          = .Command,
			enabled       = true,
			interval_secs = 30,
		}
		append(&src.command_argv, strings.clone("/usr/bin/true"))
		rt = Event_Route{
			name            = strings.clone("Healthcheck Command"),
			enabled         = true,
			source_name     = strings.clone("healthcheck"),
			event_glob      = strings.clone("command.failed"),
			routing_mode    = .Shared_Thread,
			approval_policy = .Review_Before_Send,
		}
	}

	_ = daemon_client_events_upsert_source(daemon, &src)
	// Also create starter route if no route exists yet for this source
	has_rt := false
	for &er in daemon.events.routes {
		if er.source_name == src.name {
			has_rt = true
			break
		}
	}
	if !has_rt {
		_ = daemon_client_events_upsert_route(daemon, &rt)
	}
}

events_view_handle_click :: proc(
	ev_ui: ^Events_View_State,
	daemon: ^Daemon_Client,
	mx, my: f32,
) -> bool {
	snap := &daemon.events

	// 1. Copy webhook URL button
	if ev_ui.copy_url_r.w > 0 && rect_contains(ev_ui.copy_url_r, mx, my) {
		port := snap.webhook_port > 0 ? snap.webhook_port : EVENTS_DEFAULT_WEBHOOK_PORT
		url := len(snap.webhook_url) > 0 ? snap.webhook_url : fmt.tprintf("http://127.0.0.1:%d/hook/", port)
		bytes := transmute([]u8)url
		diri_os_clipboard_set(raw_data(bytes), i32(len(bytes)))
		ev_ui.copied_timer = 1.6
		return true
	}

	// 2. Sub-tab buttons
	for i in 0 ..< 3 {
		if ev_ui.sub_tab_rects[i].w > 0 && rect_contains(ev_ui.sub_tab_rects[i], mx, my) {
			ev_ui.sub_tab = i
			ev_ui.scroll.offset = 0
			return true
		}
	}

	// 3. Preset source buttons (Sources tab)
	if ev_ui.sub_tab == 0 {
		for i in 0 ..< 9 {
			if ev_ui.preset_rects[i].w > 0 && rect_contains(ev_ui.preset_rects[i], mx, my) {
				events_make_preset_source_and_route(i, daemon)
				return true
			}
		}
		for ri in 0 ..< ev_ui.src_row_count {
			hr := ev_ui.src_rows[ri]
			if hr.idx < 0 || hr.idx >= len(snap.sources) do continue
			if rect_contains(hr.delete_r, mx, my) {
				_ = daemon_client_events_delete_source(daemon, snap.sources[hr.idx].id)
				return true
			}
			if rect_contains(hr.toggle_r, mx, my) {
				cloned := event_source_clone(&snap.sources[hr.idx])
				defer event_source_destroy(&cloned)
				cloned.enabled = !cloned.enabled
				_ = daemon_client_events_upsert_source(daemon, &cloned)
				return true
			}
		}
	}

	// 4. Routes tab controls
	if ev_ui.sub_tab == 1 {
		if ev_ui.add_route_r.w > 0 && rect_contains(ev_ui.add_route_r, mx, my) {
			src_n := len(snap.sources) > 0 ? snap.sources[0].name : "*"
			rt := Event_Route{
				name            = fmt.aprintf("Route %d (%s)", len(snap.routes) + 1, src_n),
				enabled         = true,
				source_name     = strings.clone(src_n),
				event_glob      = strings.clone("*"),
				routing_mode    = .Thread_Keyed,
				approval_policy = .Review_Before_Send,
			}
			defer event_route_destroy(&rt)
			_ = daemon_client_events_upsert_route(daemon, &rt)
			return true
		}
		for ri in 0 ..< ev_ui.rt_row_count {
			hr := ev_ui.rt_rows[ri]
			if hr.idx < 0 || hr.idx >= len(snap.routes) do continue
			if rect_contains(hr.delete_r, mx, my) {
				_ = daemon_client_events_delete_route(daemon, snap.routes[hr.idx].id)
				return true
			}
			if rect_contains(hr.toggle_r, mx, my) {
				_ = daemon_client_events_toggle_route(daemon, snap.routes[hr.idx].id, !snap.routes[hr.idx].enabled)
				return true
			}
		}
	}

	// 5. Event Log tab controls (1-click Test Event + Replay per row)
	if ev_ui.sub_tab == 2 {
		test_provs := [5]string{"slack", "github", "linear", "sentry", "vercel"}
		for i in 0 ..< 5 {
			if ev_ui.test_btn_rects[i].w > 0 && rect_contains(ev_ui.test_btn_rects[i], mx, my) {
				_ = daemon_client_events_emit_test(daemon, test_provs[i])
				return true
			}
		}
		for ri in 0 ..< ev_ui.log_row_count {
			hr := ev_ui.log_rows[ri]
			if hr.idx < 0 || hr.idx >= len(snap.log) do continue
			if rect_contains(hr.replay_r, mx, my) {
				_ = daemon_client_events_replay(daemon, snap.log[hr.idx].id)
				return true
			}
		}
	}

	return false
}
