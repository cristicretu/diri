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
	preset_rects:    [len(Event_Source_Kind)]Rect,
	add_route_r:     Rect,
	test_btn_rects:  [5]Rect,
	src_rows:        [EVENTS_MAX_UI_ROWS]Events_Source_Row_Hit,
	src_row_count:   int,
	rt_rows:         [EVENTS_MAX_UI_ROWS]Events_Route_Row_Hit,
	rt_row_count:    int,
	log_rows:        [EVENTS_MAX_UI_ROWS]Events_Log_Row_Hit,
	log_row_count:   int,
	// Thread-level UI state (taint pill + inline approval editor)
	taint_hit:         Thread_Taint_Hit,
	approval_hit:      Composer_Approval_Hit,
	approval_anim:     FF_Ask_Anim,
	approval_bound_id: [64]u8,
	approval_bound_n:  int,
	editing_appr_id:   [64]u8,
	editing_appr_n:    int,
	edit_field:        Text_Field,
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
	// app_init starts with zeroed storage. Leave the four 64 KiB text buffers untouched until use.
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
		if pa.sending do continue // back with the reason if it doesn't arrive
		if pa.status == .Pending || pa.status == .Failed {
			if first_idx < 0 do first_idx = i
			total_pending += 1
		}
	}
	return first_idx, total_pending
}

@(private = "file")
events_approval_bind :: proc(ev_ui: ^Events_View_State, pa: ^Pending_Approval) {
	if pa == nil do return
	if ev_ui.approval_bound_n == len(pa.id) && string(ev_ui.approval_bound_id[:ev_ui.approval_bound_n]) == pa.id do return
	ff_ask_anim_reset(&ev_ui.approval_anim)
	ev_ui.approval_bound_n = copy(ev_ui.approval_bound_id[:], pa.id)
}

events_approval_build_spec :: proc(pa: ^Pending_Approval, cnt: int, compact: bool, opts_buf: ^[3]FF_Ask_Option) -> FF_Ask_Spec {
	opts_buf[0] = FF_Ask_Option{title = (pa.status == .Failed) ? "Try again" : "Approve and send"}
	opts_buf[1] = FF_Ask_Option{title = "Edit reply"}
	opts_buf[2] = FF_Ask_Option{title = "Dismiss"}
	hdr := len(pa.target_label) > 0 ? pa.target_label : fmt.tprintf("External %s", OUTBOUND_ACTION_WIRE[pa.action_kind])
	counter := cnt > 1 ? fmt.tprintf("1 of %d", cnt) : ""
	return FF_Ask_Spec{
		header     = hdr,
		counter    = counter,
		title      = (pa.status == .Failed) ? "Reply didn't send" : "Send this reply?",
		error_line = (pa.status == .Failed) ? pa.error_msg : "",
		detail     = pa.draft_text,
		detail_max = 4,
		options    = opts_buf[:3],
		compact    = compact,
	}
}

composer_approval_card_height :: proc(approvals: []Pending_Approval, thread_id: string, is_editing: bool, comp_w: f32 = 520.0, compact: bool = false) -> f32 {
	idx, cnt := events_find_active_approval_for_thread(approvals, thread_id)
	if idx < 0 || cnt <= 0 do return 0.0
	if is_editing do return compact ? 156.0 : 168.0
	opts: [3]FF_Ask_Option
	spec := events_approval_build_spec(&approvals[idx], cnt, compact, &opts)
	return ff_ask_card_height(&spec, max(160.0, comp_w))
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
	dt: f32 = 0.016,
	compact: bool = false,
	hide_keys: bool = false, // another card owns the keys, or the composer has text (ask_keys_owner)
) -> (anim: bool) {
	ev_ui.approval_hit = {approval_idx = -1}
	idx, cnt := events_find_active_approval_for_thread(approvals, thread_id)
	if idx < 0 || cnt <= 0 do return false

	pa := &approvals[idx]
	events_approval_bind(ev_ui, pa)
	is_editing := (events_view_editing_id(ev_ui) == pa.id)
	w := max(160.0, comp_r.w)
	card_h := composer_approval_card_height(approvals, thread_id, is_editing, comp_r.w, compact)
	gap_above := (queue_tray_h > 0) ? (queue_tray_h + 14.0) : 8.0
	card_r := Rect{comp_r.x, comp_r.y - card_h - gap_above, w, card_h}

	if !is_editing {
		opts: [3]FF_Ask_Option
		spec := events_approval_build_spec(pa, cnt, compact, &opts)
		spec.hide_keys = hide_keys
		ff_hit, card_anim := draw_ff_ask_card(dl, card_r, &spec, &ev_ui.approval_anim, th, mx, my, blocked, dt, 90)
		ev_ui.approval_hit.card_r = ff_hit.card_r
		ev_ui.approval_hit.approval_idx = idx
		ev_ui.approval_hit.approve_r = ff_hit.opt_r[0]
		ev_ui.approval_hit.edit_r = ff_hit.opt_r[1]
		ev_ui.approval_hit.dismiss_r = ff_hit.opt_r[2]
		return card_anim
	}

	// Inline editing mode: same qa9aa 24pt pill card surface with rounded editor + pill footer.
	ev_ui.approval_hit.card_r = card_r
	ev_ui.approval_hit.approval_idx = idx
	ff_ask_draw_surface(dl, card_r, th)
	old := clip_push(dl, card_r)
	defer dl.clip = old

	pad: f32 = compact ? 16.0 : 20.0
	x := card_r.x + pad
	iw := max(40.0, card_r.w - pad * 2.0)
	y := card_r.y + (compact ? 12.0 : 14.0)

	hdr := len(pa.target_label) > 0 ? pa.target_label : fmt.tprintf("External %s", OUTBOUND_ACTION_WIRE[pa.action_kind])
	right := card_r.x + card_r.w - pad
	if cnt > 1 {
		cs := fmt.tprintf("1 of %d", cnt)
		cw := measure_text(cs, 12.0, .Regular)
		draw_text_ellipsized(dl, cs, right - cw, Rect{right - cw, y, cw + 2.0, 18.0}, cw + 2.0, 12.0, th.text_muted, .Regular)
		right -= cw + 10.0
	}
	draw_text_ellipsized(dl, hdr, x, Rect{x, y, max(0, right - x), 18.0}, max(0, right - x), 12.0, th.text_muted, .Regular)
	y += 22.0

	draw_text_ellipsized(dl, "Edit reply", x, Rect{x, y, iw, 22.0}, iw, compact ? 14.5 : 15.5, th.text, .Medium)
	y += 26.0

	bh: f32 = 30.0
	fy := card_r.y + card_r.h - (compact ? 10.0 : 12.0) - bh
	body_r := Rect{x, y, iw, max(36.0, fy - y - 10.0)}
	ev_ui.approval_hit.input_r = body_r
	draw_rect(dl, body_r, th.surfaces[0], 14.0, th.border_strong, 1.0)
	cur_txt := field_str(&ev_ui.edit_field)
	pad_r := Rect{body_r.x + 12.0, body_r.y + 8.0, max(20.0, body_r.w - 24.0), max(16.0, body_r.h - 16.0)}
	pold := clip_push(dl, pad_r)
	if len(cur_txt) == 0 {
		draw_text_ellipsized(dl, "Edit reply…", pad_r.x, Rect{pad_r.x, pad_r.y, pad_r.w, 18.0}, pad_r.w, 13.0, th.text_muted, .Regular)
	} else {
		_ = draw_text_wrapped(dl, cur_txt, pad_r.x, pad_r.y, pad_r.w, 13.0, 18.0, th.text, .Regular)
	}
	dl.clip = pold
	if out_ime_rect != nil {
		out_ime_rect^ = {pad_r.x, pad_r.y, 2.0, 16.0}
	}

	// Footer pill buttons: Dismiss on left, Cancel + Approve and send on right.
	dis_lbl :: "Dismiss"
	ed_lbl :: "Cancel"
	app_lbl := (pa.status == .Failed) ? "Try again" : "Approve and send"

	dis_w := max(64.0, measure_text(dis_lbl, 12.5, .Regular) + 24.0)
	ed_w := max(64.0, measure_text(ed_lbl, 12.5, .Regular) + 24.0)
	app_w := max(88.0, measure_text(app_lbl, 12.5, .Regular) + 28.0)

	dis_r := Rect{x, fy, dis_w, bh}
	app_r := Rect{card_r.x + card_r.w - pad - app_w, fy, app_w, bh}
	ed_r := Rect{app_r.x - 6.0 - ed_w, fy, ed_w, bh}
	ev_ui.approval_hit.dismiss_r = dis_r
	ev_ui.approval_hit.edit_r = ed_r
	ev_ui.approval_hit.approve_r = app_r

	draw_ff_button(dl, dis_r, dis_lbl, .Ghost, th, .Compact, !blocked && rect_contains(dis_r, mx, my), false, false)
	draw_ff_button(dl, ed_r, ed_lbl, .Ghost, th, .Compact, !blocked && rect_contains(ed_r, mx, my), false, false)
	draw_ff_button(dl, app_r, app_lbl, .Primary, th, .Compact, !blocked && rect_contains(app_r, mx, my), false, false)
	return false
}

@(private = "file")
events_approval_pick :: proc(ev_ui: ^Events_View_State, daemon: ^Daemon_Client, pa: ^Pending_Approval, idx: int) -> bool {
	if pa == nil do return false
	switch idx {
	case 0:
		_ = daemon_client_events_approve_action(daemon, pa.id)
		ff_ask_anim_reset(&ev_ui.approval_anim)
		return true
	case 1:
		events_view_begin_edit_approval(ev_ui, pa)
		ff_ask_anim_reset(&ev_ui.approval_anim)
		return true
	case 2:
		_ = daemon_client_events_dismiss_action(daemon, pa.id)
		ff_ask_anim_reset(&ev_ui.approval_anim)
		return true
	}
	return false
}

events_approval_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if app.beh.overlay_count > 0 do return false
	live := app_active_store_thread(app)
	if live == nil do return false
	ev_ui := &app.events_view
	idx, cnt := events_find_active_approval_for_thread(app.client.state.pending_approvals[:], live.id)
	if idx < 0 || cnt <= 0 do return false
	pa := &app.client.state.pending_approvals[idx]
	events_approval_bind(ev_ui, pa)
	if events_view_editing_id(ev_ui) == pa.id {
		if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 {
			draft := field_str(&ev_ui.edit_field)
			_ = daemon_client_events_approve_action(&app.client, pa.id, draft, true)
			events_view_cancel_edit_approval(ev_ui)
			return true
		}
		return false
	}
	if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	empty := app.composer_field.len == 0
	#partial switch ev.key {
	case .Escape:
		return events_approval_pick(ev_ui, &app.client, pa, 2)
	case .Up, .Down:
		if !empty do return false
		ff_ask_move_highlight(&ev_ui.approval_anim, 3, ev.key == .Down)
		return true
	case .Enter:
		if !empty || (ev.mods & MOD_SHIFT) != 0 do return false
		pick_i := (ev_ui.approval_anim.highlight >= 0 && ev_ui.approval_anim.highlight < 3) ? ev_ui.approval_anim.highlight : 0
		return events_approval_pick(ev_ui, &app.client, pa, pick_i)
	}
	return false
}

// The outbound card has a waiting request for the active chat and is not being edited: its digits
// work (ask_keys_owner, ask_ui.odin).
events_approval_keys_live :: proc(app: ^App_State) -> bool {
	if app.events_view.editing_appr_n > 0 do return false
	live := app_active_store_thread(app)
	if live == nil do return false
	idx, cnt := events_find_active_approval_for_thread(app.client.state.pending_approvals[:], live.id)
	return idx >= 0 && cnt > 0
}

events_approval_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	ev_ui := &app.events_view
	if app.beh.overlay_count > 0 || app.composer_field.len > 0 || ev_ui.editing_appr_n > 0 do return false
	live := app_active_store_thread(app)
	if live == nil do return false
	idx, cnt := events_find_active_approval_for_thread(app.client.state.pending_approvals[:], live.id)
	if idx < 0 || cnt <= 0 do return false
	oi, ok := ff_ask_digit_from_text(ev)
	if !ok || oi >= 3 do return false
	return events_approval_pick(ev_ui, &app.client, &app.client.state.pending_approvals[idx], oi)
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

events_view_handle_scroll :: proc(ev_ui: ^Events_View_State, mx, my, dy: f32, phase: i32 = 0) -> bool {
	if m := &ev_ui.menu; m.open && rect_contains(m.r, mx, my) {
		m.scroll = clamp(m.scroll - dy, 0, max(0, m.full_h - m.r.h))
		return true
	}
	if ev_ui.list_vp_r.w > 0 && rect_contains(ev_ui.list_vp_r, mx, my) {
		scroll_area_wheel(&ev_ui.scroll, dy, ev_ui.list_vp_r.h, phase)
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
	case 8: // Command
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
	case 9: // WhatsApp
		src = Event_Source{
			name    = strings.clone("whatsapp"),
			kind    = .WhatsApp,
			enabled = true,
		}
		rt = Event_Route{
			name            = strings.clone("WhatsApp messages"),
			enabled         = true,
			source_name     = strings.clone("whatsapp"),
			event_glob      = strings.clone("message.dm"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 10: // iMessage
		src = Event_Source{
			name    = strings.clone("imessage"),
			kind    = .iMessage,
			enabled = true,
		}
		rt = Event_Route{
			name            = strings.clone("iMessage messages"),
			enabled         = true,
			source_name     = strings.clone("imessage"),
			event_glob      = strings.clone("message.dm"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case 11: // Telegram
		src = Event_Source{
			name    = strings.clone("telegram"),
			kind    = .Telegram,
			enabled = true,
		}
		rt = Event_Route{
			name            = strings.clone("Telegram messages"),
			enabled         = true,
			source_name     = strings.clone("telegram"),
			event_glob      = strings.clone("message.dm"),
			routing_mode    = .Thread_Keyed,
			approval_policy = .Review_Before_Send,
		}
	case: // Obsidian (12)
		src = Event_Source{
			name    = strings.clone("obsidian"),
			kind    = .Obsidian,
			enabled = true,
		}
		rt = Event_Route{
			name            = strings.clone("Obsidian notes"),
			enabled         = true,
			source_name     = strings.clone("obsidian"),
			event_glob      = strings.clone("note.*"),
			routing_mode    = .Thread_Keyed,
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
