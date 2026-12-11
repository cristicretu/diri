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
//    - see events_settings.odin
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
	// Settings > Events (events_settings.odin)
	add_src_r:       Rect,
	expanded:        int, // 1 + index of the source showing its detail, 0 = none
	copy_src:        int, // source index whose link the Copy button copies
	menu:            Events_Menu,
	src_hits:        [EVENTS_MAX_UI_ROWS]Events_Row_Hit,
	src_hit_count:   int,
	rt_hits:         [EVENTS_MAX_UI_ROWS]Events_Row_Hit,
	rt_hit_count:    int,
	flow:            Events_Add_Flow, // events_add_flow.odin
}

events_view_init :: proc(ev: ^Events_View_State) {
	ev^ = Events_View_State{
		sub_tab = 0,
	}
	ev.approval_hit.approval_idx = -1
	ev.flow.focus = -1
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
	app_lbl := (pa.status == .Failed) ? "Try again" : "Approve and send"

	bpt := size_metrics(.Compact).body_pt - 0.5 // what draw_ff_button draws them at: measured smaller, "Approve and send" was cut off
	dis_w := measure_text(dis_lbl, bpt, .Regular) + 20.0
	ed_w := measure_text(ed_lbl, bpt, .Regular) + 20.0
	app_w := measure_text(app_lbl, bpt, .Regular) + 24.0

	dis_r := Rect{card_r.x + card_r.w - 10.0 - dis_w, hdr_y, dis_w, hdr_h}
	ed_r := Rect{dis_r.x - 6.0 - ed_w, hdr_y, ed_w, hdr_h}
	app_r := Rect{ed_r.x - 6.0 - app_w, hdr_y, app_w, hdr_h}
	ev_ui.approval_hit.dismiss_r = dis_r
	ev_ui.approval_hit.edit_r = ed_r
	ev_ui.approval_hit.approve_r = app_r

	title_s := len(pa.target_label) > 0 ? pa.target_label : fmt.tprintf("External %s", pa.action_kind)
	if cnt > 1 {
		title_s = fmt.tprintf("%s  (%d more)", title_s, cnt - 1)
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
			draw_text_ellipsized(dl, "Edit reply…", pad_r.x, pad_r, pad_r.w, 12.0, th.text_muted, .Regular)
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

events_view_handle_scroll :: proc(ev_ui: ^Events_View_State, mx, my, dy: f32) -> bool {
	if ev_ui.list_vp_r.w > 0 && rect_contains(ev_ui.list_vp_r, mx, my) {
		scroll_area_wheel(&ev_ui.scroll, dy, ev_ui.list_vp_r.h)
		return true
	}
	return false
}

events_make_preset_source_and_route :: proc(preset_idx: int, daemon: ^Daemon_Client) {
	src, rt := events_preset_build(preset_idx, daemon)
	defer {
		event_source_destroy(&src)
		event_route_destroy(&rt)
	}
	events_upsert_source_with_route(daemon, &src, &rt)
}

// Starter source + route for a kind (heap-owned; the caller destroys both).
events_preset_build :: proc(preset_idx: int, daemon: ^Daemon_Client) -> (src: Event_Source, rt: Event_Route) {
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
			name            = strings.clone("Slack mentions"),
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
			name            = strings.clone("GitHub pull requests and comments"),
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
			name            = strings.clone("Linear issues"),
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
			name            = strings.clone("Sentry errors"),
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
			name            = strings.clone("Vercel deploy errors"),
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
			name            = strings.clone("Webhook"),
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
			name            = strings.clone("Inbox folder"),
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
			name            = strings.clone("Git commits and branches"),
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
			name            = strings.clone("Health check command"),
			enabled         = true,
			source_name     = strings.clone("healthcheck"),
			event_glob      = strings.clone("command.failed"),
			routing_mode    = .Shared_Thread,
			approval_policy = .Review_Before_Send,
		}
	}

	return
}

events_upsert_source_with_route :: proc(daemon: ^Daemon_Client, src: ^Event_Source, rt: ^Event_Route) {
	_ = daemon_client_events_upsert_source(daemon, src)
	// Also create starter route if no route exists yet for this source
	has_rt := false
	for &er in daemon.events.routes {
		if er.source_name == src.name {
			has_rt = true
			break
		}
	}
	if !has_rt {
		_ = daemon_client_events_upsert_route(daemon, rt)
	}
}
