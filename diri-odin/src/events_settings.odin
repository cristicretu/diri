package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// Settings > Events.
//
// One list, no tabs. The page starts as its title and an "Add source" button (a menu of the
// nine kinds). Each source is one row: what it is and what it starts. Clicking a row shows its
// detail (webhook link + tunnel hint live only there); pause, test, add route and delete sit
// in the row's ⋯ menu. Routes get a section only when the user made one beyond a source's
// starter route, and recent events only once there are any.

EVENTS_LOG_SHOWN :: 20

Events_Menu_Action :: enum u8 {
	None,
	Add_Preset, // arg = Event_Source_Kind index
	Toggle_Source,
	Send_Test,
	Add_Route,
	Delete_Source,
	Toggle_Route,
	Delete_Route,
}

Events_Menu_Item :: struct {
	action: Events_Menu_Action,
	arg:    int,
	r:      Rect,
}

Events_Menu :: struct {
	open:   bool,
	anchor: Rect,
	r:      Rect,
	items:  [9]Events_Menu_Item,
	count:  int,
	target: int, // source / route index the menu acts on (unused for Add source)
	is_add: bool,
}

Events_Row_Hit :: struct {
	idx:    int,
	row_r:  Rect,
	more_r: Rect,
	aux_r:  Rect, // log rows: Replay
}

events_view_close_menu :: proc(ev: ^Events_View_State) -> bool {
	if !ev.menu.open do return false
	ev.menu = {}
	return true
}

events_source_icon :: proc(k: Event_Source_Kind) -> UI_Icon {
	switch k {
	case .Slack:   return .Message_Chat_Circle
	case .GitHub:  return .Code_Brackets
	case .Linear:  return .Hexagon
	case .Sentry:  return .Alert_Circle
	case .Vercel:  return .Server
	case .Webhook: return .Globe_02
	case .Folder:  return .Folder
	case .Git:     return .Git_Branch_02
	case .Command: return .Terminal_Square
	}
	return .Globe_02
}

// Providers the engine can synthesise a test event for.
events_kind_has_test :: proc(k: Event_Source_Kind) -> bool {
	#partial switch k {
	case .Slack, .GitHub, .Linear, .Sentry, .Vercel:
		return true
	}
	return false
}

// A route is the source's starter route (implicit) when its source exists and has no other
// route; those are folded into the source row instead of listed.
events_route_is_implicit :: proc(snap: ^Events_Client_Snapshot, ri: int) -> bool {
	r := &snap.routes[ri]
	found := false
	for &s in snap.sources {
		if s.name == r.source_name {
			found = true
			break
		}
	}
	if !found do return false
	n := 0
	for &o in snap.routes do if o.source_name == r.source_name do n += 1
	return n == 1
}

events_source_route :: proc(snap: ^Events_Client_Snapshot, s: ^Event_Source) -> ^Event_Route {
	for &r in snap.routes do if r.enabled && r.source_name == s.name do return &r
	for &r in snap.routes do if r.enabled && r.source_name == "*" do return &r
	return nil
}

@(private = "file")
path_base :: proc(p: string) -> string {
	q := strings.trim_right(p, "/")
	if i := strings.last_index_byte(q, '/'); i >= 0 && i + 1 < len(q) do return q[i + 1:]
	return q
}

// "Starts Claude Opus 4.5 in anara": the agent and project a route spawns in.
events_route_starts :: proc(r: ^Event_Route, loc: Locale) -> string {
	if r == nil do return tr(loc, .Ev_No_Route)
	model_id := r.model_id
	if len(model_id) == 0 && g_app.client.has_state do model_id = g_app.client.state.prefs.default_model
	agent := model_spec_by_id(model_id).label
	project := ""
	if len(r.cwd) > 0 {
		project = path_base(r.cwd)
	} else if r.group_idx >= 0 && r.group_idx < len(g_app.client.state.groups) {
		project = g_app.client.state.groups[r.group_idx].name
	}
	if len(project) == 0 do return fmt.tprintf(tr(loc, .Ev_Starts), agent)
	return fmt.tprintf(tr(loc, .Ev_Starts_In), agent, project)
}

events_outcome_label :: proc(outcome: string, loc: Locale) -> (label: string, failed: bool) {
	switch outcome {
	case "dispatched":    return tr(loc, .Ev_Out_Sent), false
	case "debounced":     return tr(loc, .Ev_Out_Merged), false
	case "throttled":     return tr(loc, .Ev_Out_Slowed), false
	case "filtered_when": return tr(loc, .Ev_Out_Skipped), false
	case "bad_signature": return tr(loc, .Ev_Out_Bad_Sig), true
	case "rate_limited":  return tr(loc, .Ev_Out_Rate), true
	case "failed":        return tr(loc, .Ev_Out_Failed), true
	}
	return tr(loc, .Ev_Out_No_Route), false
}

events_source_url :: proc(snap: ^Events_Client_Snapshot, name: string) -> string {
	if len(snap.webhook_url) > 0 do return fmt.tprintf("%s%s", snap.webhook_url, name)
	port := snap.webhook_port > 0 ? snap.webhook_port : EVENTS_DEFAULT_WEBHOOK_PORT
	return fmt.tprintf("http://127.0.0.1:%d/hook/%s", port, name)
}

@(private = "file")
events_source_detail_line :: proc(s: ^Event_Source, loc: Locale) -> string {
	#partial switch s.kind {
	case .Slack:
		return tr(loc, .Ev_Slack_Direct)
	case .Folder:
		return fmt.tprintf(tr(loc, .Ev_Watching), fmt.tprintf("%s (%s)", len(s.path) > 0 ? s.path : "~", len(s.glob) > 0 ? s.glob : "*"))
	case .Git:
		return fmt.tprintf(tr(loc, .Ev_Watching), len(s.path) > 0 ? s.path : ".")
	case .Command:
		return fmt.tprintf(tr(loc, .Ev_Runs_Every), max(5, s.interval_secs))
	}
	return ""
}

@(private = "file")
events_detail_height :: proc(snap: ^Events_Client_Snapshot, s: ^Event_Source) -> f32 {
	lines := 0
	if event_source_is_webhook_kind(s.kind) do lines += 2
	else do lines += 1
	for &r in snap.routes do if r.source_name == s.name do lines += 1
	return f32(lines) * 22.0 + 10.0
}

@(private = "file")
section_label :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
	draw_text_ellipsized(dl, s, x, Rect{x, y, w, 20}, w, 12.0, th.text_muted, .Regular)
}

@(private = "file")
draw_more_button :: proc(dl: ^Draw_List, r: Rect, hov, open: bool, th: ^Theme) {
	if hov || open do draw_rect(dl, r, open ? th.active_fill : th.hover_fill, 6.0)
	draw_ui_icon(dl, .Dots_Horizontal, r.x + r.w * 0.5, r.y + r.h * 0.5, 13.0, hov || open ? th.text : th.text_muted)
}

@(private = "file")
menu_open_at :: proc(ev: ^Events_View_State, anchor: Rect, pane: Rect, right_align: bool) {
	w: f32 = 196.0
	h := f32(ev.menu.count) * 30.0 + 12.0
	x := right_align ? anchor.x + anchor.w - w : anchor.x
	y := anchor.y + anchor.h + 4.0
	if y + h > pane.y + pane.h - 8.0 do y = anchor.y - h - 4.0
	ev.menu.r = Rect{x, y, w, h}
	ev.menu.anchor = anchor
	for i in 0 ..< ev.menu.count {
		ev.menu.items[i].r = Rect{x + 6, y + 6 + f32(i) * 30, w - 12, 28}
	}
	ev.menu.open = true
}

events_menu_item_label :: proc(it: Events_Menu_Item, snap: ^Events_Client_Snapshot, target: int, loc: Locale) -> string {
	switch it.action {
	case .None:
	case .Add_Preset:     return event_source_kind_label(Event_Source_Kind(it.arg))
	case .Toggle_Source:
		on := target >= 0 && target < len(snap.sources) && snap.sources[target].enabled
		return tr(loc, on ? .Ev_Pause : .Ev_Resume)
	case .Send_Test:      return tr(loc, .Ev_Send_Test)
	case .Add_Route:      return tr(loc, .Ev_Add_Route)
	case .Delete_Source, .Delete_Route: return tr(loc, .Ev_Delete)
	case .Toggle_Route:
		on := target >= 0 && target < len(snap.routes) && snap.routes[target].enabled
		return tr(loc, on ? .Ev_Turn_Off : .Ev_Turn_On)
	}
	return ""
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
	loc := g_app.locale
	if ev_ui.copied_timer > 0 {
		ev_ui.copied_timer = max(0, ev_ui.copied_timer - dt)
		anim = true
	}
	ev_ui.src_hit_count = 0
	ev_ui.rt_hit_count = 0
	ev_ui.log_row_count = 0
	ev_ui.copy_url_r = {}
	if ev_ui.expanded > len(snap.sources) do ev_ui.expanded = 0

	px := pane.x + 28.0
	pw := max(260.0, pane.w - 56.0)
	menu_open := ev_ui.menu.open
	row_live := interactive && !menu_open

	// Add source: the page's one action.
	add_lbl := tr(loc, .Ev_Add_Source)
	add_r := Rect{px, pane.y + 62.0, measure_text(add_lbl, 12.5, .Regular) + 28.0, 30.0}
	ev_ui.add_src_r = add_r
	add_hov := row_live && rect_contains(add_r, mx, my)
	if add_hov do cursor_pointer = true
	draw_ff_button(dl, add_r, add_lbl, .Outline, th, .Compact, add_hov, menu_open && ev_ui.menu.is_add, false)

	vp := Rect{pane.x + 16.0, add_r.y + add_r.h + 18.0, pane.w - 32.0, 0}
	vp.h = max(60.0, (pane.y + pane.h - 16.0) - vp.y)
	ev_ui.list_vp_r = vp
	old_clip := clip_push(dl, vp)
	y := vp.y - ev_ui.scroll.offset
	in_vp :: proc(vp, r: Rect) -> bool { return r.y + r.h >= vp.y && r.y <= vp.y + vp.h }
	hover_in := proc(live: bool, vp, r: Rect, mx, my: f32) -> bool { return live && rect_contains(vp, mx, my) && rect_contains(r, mx, my) }

	// ── Sources ──
	for &s, i in snap.sources {
		expanded := ev_ui.expanded == i + 1
		row_h: f32 = 54.0
		full_h := row_h + (expanded ? events_detail_height(snap, &s) : 0)
		rr := Rect{px - 10.0, y, pw + 20.0, row_h}
		more_r := Rect{rr.x + rr.w - 36.0, rr.y + 15.0, 26.0, 24.0}
		menu_here := menu_open && !ev_ui.menu.is_add && ev_ui.menu.target == i && ev_ui.menu.anchor == more_r
		if in_vp(vp, Rect{rr.x, rr.y, rr.w, full_h}) && ev_ui.src_hit_count < EVENTS_MAX_UI_ROWS {
			ev_ui.src_hits[ev_ui.src_hit_count] = Events_Row_Hit{idx = i, row_r = rr, more_r = more_r}
			ev_ui.src_hit_count += 1
		}
		hov := hover_in(row_live, vp, rr, mx, my)
		if hov do cursor_pointer = true
		if hov || expanded do draw_rect(dl, Rect{rr.x, rr.y, rr.w, full_h}, th.hover_fill, 10.0)

		ink := s.enabled ? th.text : th.text_muted
		draw_ui_icon(dl, events_source_icon(s.kind), px + 8.0, rr.y + 18.0, 14.0, s.enabled ? th.text_secondary : th.text_muted)
		tx := px + 28.0
		right_w: f32 = 120.0
		draw_text_ellipsized(dl, s.name, tx, Rect{tx, rr.y + 8.0, pw - 28 - right_w, 20.0}, pw - 28 - right_w, 13.0, ink, .Medium)
		sub := events_route_starts(events_source_route(snap, &s), loc)
		sub_col := th.text_muted
		if len(s.last_error) > 0 {
			sub = s.last_error
			sub_col = rgba_hex(0xEF4444)
		}
		draw_text_ellipsized(dl, sub, tx, Rect{tx, rr.y + 29.0, pw - 28 - right_w, 18.0}, pw - 28 - right_w, 11.5, sub_col, .Regular)

		// State only when it isn't the normal "running" one.
		state := ""
		if !s.enabled do state = tr(loc, .Ev_Paused)
		else if s.status == "connecting" do state = tr(loc, .Ev_Connecting)
		// The ⋯ button takes the state's place on hover, like Replay in the event list.
		if hov || menu_here {
			mh := hover_in(row_live, vp, more_r, mx, my)
			draw_more_button(dl, more_r, mh, menu_here, th)
			tip_hov(mh, more_r, tr(loc, .Ev_More))
		} else if len(state) > 0 {
			draw_text_right(dl, state, Rect{rr.x, rr.y, rr.w - 10.0, row_h}, 0, 12.0, th.text_muted, .Regular)
		}

		if expanded {
			dy := rr.y + row_h + 2.0
			if event_source_is_webhook_kind(s.kind) {
				url := events_source_url(snap, s.name)
				cp_lbl := tr(loc, ev_ui.copied_timer > 0 && ev_ui.copy_src == i ? .Ev_Copied : .Ev_Copy_Link)
				cp_w := measure_text(cp_lbl, 12.0, .Regular) + 20.0
				uw := min(measure_text(url, 12.0, .Mono) + 2.0, pw - 28.0 - cp_w - 12.0)
				draw_text_ellipsized(dl, url, tx, Rect{tx, dy, uw, 22.0}, uw, 12.0, th.text, .Mono)
				cp_r := Rect{tx + uw + 8.0, dy - 1.0, cp_w, 24.0}
				ev_ui.copy_url_r = cp_r
				ev_ui.copy_src = i
				ch := hover_in(row_live, vp, cp_r, mx, my)
				draw_ff_button(dl, cp_r, cp_lbl, .Ghost, th, .Compact, ch, false, false)
				dy += 22.0
				draw_text_ellipsized(dl, tr(loc, .Ev_Tunnel_Hint), tx, Rect{tx, dy, pw - 40.0, 22.0}, pw - 40.0, 11.5, th.text_muted, .Regular)
				dy += 22.0
			} else {
				draw_text_ellipsized(dl, events_source_detail_line(&s, loc), tx, Rect{tx, dy, pw - 40.0, 22.0}, pw - 40.0, 11.5, th.text_muted, .Regular)
				dy += 22.0
			}
			for &r in snap.routes {
				if r.source_name != s.name do continue
				line := fmt.tprintf(tr(loc, r.approval_policy == .Review_Before_Send ? .Ev_On_Review : .Ev_On_Auto), r.event_glob)
				draw_text_ellipsized(dl, line, tx, Rect{tx, dy, pw - 40.0, 22.0}, pw - 40.0, 11.5, r.enabled ? th.text_muted : th.text_muted * {1, 1, 1, 0.6}, .Regular)
				dy += 22.0
			}
		}
		y += full_h + 2.0
	}

	// ── Routes: only the ones the user added beyond each source's starter route ──
	any_custom := false
	for _, ri in snap.routes do if !events_route_is_implicit(snap, ri) {any_custom = true; break}
	if any_custom {
		y += 18.0
		section_label(dl, tr(loc, .Ev_Routes), px, y, pw, th)
		y += 26.0
		for &r, ri in snap.routes {
			if events_route_is_implicit(snap, ri) do continue
			rr := Rect{px - 10.0, y, pw + 20.0, 36.0}
			more_r := Rect{rr.x + rr.w - 36.0, rr.y + 6.0, 26.0, 24.0}
			menu_here := menu_open && !ev_ui.menu.is_add && ev_ui.menu.target == ri && ev_ui.menu.anchor == more_r
			if in_vp(vp, rr) && ev_ui.rt_hit_count < EVENTS_MAX_UI_ROWS {
				ev_ui.rt_hits[ev_ui.rt_hit_count] = Events_Row_Hit{idx = ri, row_r = rr, more_r = more_r}
				ev_ui.rt_hit_count += 1
			}
			hov := hover_in(row_live, vp, rr, mx, my)
			if hov do draw_rect(dl, rr, th.hover_fill, 10.0)
			nw := min(measure_text(r.name, 13.0, .Regular) + 4.0, pw * 0.5)
			draw_text_ellipsized(dl, r.name, px, Rect{px, rr.y, nw, rr.h}, nw, 13.0, r.enabled ? th.text : th.text_muted, .Regular)
			meta := fmt.tprintf("%s · %s", r.source_name, r.event_glob)
			mw := max(40.0, more_r.x - (px + nw + 10.0) - 60.0)
			draw_text_ellipsized(dl, meta, px + nw + 10.0, Rect{px + nw + 10.0, rr.y, mw, rr.h}, mw, 12.0, th.text_muted, .Regular)
			if hov || menu_here {
				mh := hover_in(row_live, vp, more_r, mx, my)
				if mh do cursor_pointer = true
				draw_more_button(dl, more_r, mh, menu_here, th)
			} else if !r.enabled {
				draw_text_right(dl, tr(loc, .Val_Off), Rect{rr.x, rr.y, rr.w - 10.0, rr.h}, 0, 12.0, th.text_muted, .Regular)
			}
			y += 38.0
		}
	}

	// ── Recent events: only once there are any ──
	if len(snap.log) > 0 {
		y += 18.0
		section_label(dl, tr(loc, .Ev_Recent), px, y, pw, th)
		y += 26.0
		for &e, i in snap.log {
			if i >= EVENTS_LOG_SHOWN do break
			rr := Rect{px - 10.0, y, pw + 20.0, 32.0}
			rp_lbl := tr(loc, .Ev_Replay)
			rp_w := measure_text(rp_lbl, 12.0, .Regular) + 20.0
			rp_r := Rect{rr.x + rr.w - 8.0 - rp_w, rr.y + 4.0, rp_w, 24.0}
			if in_vp(vp, rr) && ev_ui.log_row_count < EVENTS_MAX_UI_ROWS {
				ev_ui.log_rows[ev_ui.log_row_count] = Events_Log_Row_Hit{idx = i, replay_r = rp_r}
				ev_ui.log_row_count += 1
			}
			hov := hover_in(row_live, vp, rr, mx, my)
			if hov do draw_rect(dl, rr, th.hover_fill, 8.0)
			head := fmt.tprintf("%s · %s", e.source, e.event_type)
			hw := min(measure_text(head, 12.5, .Regular) + 4.0, pw * 0.55)
			draw_text_ellipsized(dl, head, px, Rect{px, rr.y, hw, rr.h}, hw, 12.5, th.text, .Regular)
			out_lbl, failed := events_outcome_label(e.outcome, loc)
			sw := max(0.0, rp_r.x - (px + hw + 10.0) - 8.0)
			if len(e.summary) > 0 && sw > 30 do draw_text_ellipsized(dl, e.summary, px + hw + 10.0, Rect{px + hw + 10.0, rr.y, sw, rr.h}, sw, 12.0, th.text_muted, .Regular)
			if hov {
				rh := hover_in(row_live, vp, rp_r, mx, my)
				if rh do cursor_pointer = true
				draw_ff_button(dl, rp_r, rp_lbl, .Ghost, th, .Compact, rh, false, false)
			} else {
				draw_text_right(dl, out_lbl, Rect{rr.x, rr.y, rr.w - 10.0, rr.h}, 0, 12.0, failed ? rgba_hex(0xEF4444) : th.text_muted, .Regular)
			}
			y += 32.0
		}
	}

	content_h := (y + ev_ui.scroll.offset) - vp.y + 8.0
	dl.clip = old_clip
	ev_ui.scroll.content_h = content_h
	ev_ui.scroll.offset = clamp(ev_ui.scroll.offset, 0, max(0, content_h - vp.h))
	anim |= draw_overlay_scrollbar(dl, vp, &ev_ui.scroll, mx, my, th, dt)

	// ── Menu (Add source, or a row's ⋯) ──
	if ev_ui.menu.open {
		m := &ev_ui.menu
		draw_surface(dl, m.r, 4, 12.0, th, 2)
		for i in 0 ..< m.count {
			it := m.items[i]
			ih := interactive && rect_contains(it.r, mx, my)
			if ih {
				cursor_pointer = true
				draw_rect(dl, it.r, th.hover_fill, 8.0)
			}
			lbl := events_menu_item_label(it, snap, m.target, loc)
			danger := it.action == .Delete_Source || it.action == .Delete_Route
			col := danger ? rgba_hex(0xEF4444) : (ih ? th.text : th.text_secondary)
			lx := it.r.x + 10.0
			if it.action == .Add_Preset {
				draw_ui_icon(dl, events_source_icon(Event_Source_Kind(it.arg)), it.r.x + 18.0, it.r.y + it.r.h * 0.5, 13.0, ih ? th.text : th.text_muted)
				lx = it.r.x + 34.0
			}
			draw_text_ellipsized(dl, lbl, lx, it.r, it.r.w - (lx - it.r.x) - 8.0, 13.0, col, .Regular)
		}
	}
	return anim, cursor_pointer
}

@(private = "file")
events_open_source_menu :: proc(ev: ^Events_View_State, snap: ^Events_Client_Snapshot, si: int, anchor: Rect, pane: Rect) {
	ev.menu = {}
	ev.menu.target = si
	s := &snap.sources[si]
	add :: proc(m: ^Events_Menu, a: Events_Menu_Action) {
		m.items[m.count] = Events_Menu_Item{action = a}
		m.count += 1
	}
	add(&ev.menu, .Toggle_Source)
	if events_kind_has_test(s.kind) do add(&ev.menu, .Send_Test)
	add(&ev.menu, .Add_Route)
	add(&ev.menu, .Delete_Source)
	menu_open_at(ev, anchor, pane, true)
}

events_view_handle_click :: proc(
	ev_ui: ^Events_View_State,
	daemon: ^Daemon_Client,
	mx, my: f32,
) -> bool {
	snap := &daemon.events
	pane := Rect{ev_ui.list_vp_r.x - 16.0, ev_ui.add_src_r.y - 62.0, ev_ui.list_vp_r.w + 32.0, ev_ui.list_vp_r.y + ev_ui.list_vp_r.h + 16.0 - (ev_ui.add_src_r.y - 62.0)}

	// An open menu takes the click: run the item, or just close.
	if ev_ui.menu.open {
		m := ev_ui.menu
		ev_ui.menu = {}
		for i in 0 ..< m.count {
			it := m.items[i]
			if !rect_contains(it.r, mx, my) do continue
			events_run_menu_action(it, m.target, daemon)
			return true
		}
		// Clicking the trigger again only closes it.
		if rect_contains(m.anchor, mx, my) do return true
		return true
	}

	if ev_ui.add_src_r.w > 0 && rect_contains(ev_ui.add_src_r, mx, my) {
		ev_ui.menu = {}
		ev_ui.menu.is_add = true
		ev_ui.menu.target = -1
		for k in Event_Source_Kind {
			ev_ui.menu.items[ev_ui.menu.count] = Events_Menu_Item{action = .Add_Preset, arg = int(k)}
			ev_ui.menu.count += 1
		}
		menu_open_at(ev_ui, ev_ui.add_src_r, pane, false)
		return true
	}
	if !rect_contains(ev_ui.list_vp_r, mx, my) do return false

	if ev_ui.copy_url_r.w > 0 && rect_contains(ev_ui.copy_url_r, mx, my) {
		if ev_ui.copy_src >= 0 && ev_ui.copy_src < len(snap.sources) {
			url := events_source_url(snap, snap.sources[ev_ui.copy_src].name)
			bytes := transmute([]u8)url
			diri_os_clipboard_set(raw_data(bytes), i32(len(bytes)))
			ev_ui.copied_timer = 1.6
		}
		return true
	}
	for hi in 0 ..< ev_ui.src_hit_count {
		h := ev_ui.src_hits[hi]
		if h.idx < 0 || h.idx >= len(snap.sources) do continue
		if rect_contains(h.more_r, mx, my) {
			events_open_source_menu(ev_ui, snap, h.idx, h.more_r, pane)
			return true
		}
		if rect_contains(h.row_r, mx, my) {
			ev_ui.expanded = ev_ui.expanded == h.idx + 1 ? 0 : h.idx + 1
			return true
		}
	}
	for hi in 0 ..< ev_ui.rt_hit_count {
		h := ev_ui.rt_hits[hi]
		if h.idx < 0 || h.idx >= len(snap.routes) do continue
		if rect_contains(h.more_r, mx, my) || rect_contains(h.row_r, mx, my) {
			ev_ui.menu = {}
			ev_ui.menu.target = h.idx
			ev_ui.menu.items[0] = Events_Menu_Item{action = .Toggle_Route}
			ev_ui.menu.items[1] = Events_Menu_Item{action = .Delete_Route}
			ev_ui.menu.count = 2
			menu_open_at(ev_ui, h.more_r, pane, true)
			return true
		}
	}
	for ri in 0 ..< ev_ui.log_row_count {
		h := ev_ui.log_rows[ri]
		if h.idx < 0 || h.idx >= len(snap.log) do continue
		if rect_contains(h.replay_r, mx, my) {
			_ = daemon_client_events_replay(daemon, snap.log[h.idx].id)
			return true
		}
	}
	return true
}

events_run_menu_action :: proc(it: Events_Menu_Item, target: int, daemon: ^Daemon_Client) {
	snap := &daemon.events
	switch it.action {
	case .None:
	case .Add_Preset:
		events_make_preset_source_and_route(it.arg, daemon)
	case .Toggle_Source:
		if target < 0 || target >= len(snap.sources) do return
		cloned := event_source_clone(&snap.sources[target])
		defer event_source_destroy(&cloned)
		cloned.enabled = !cloned.enabled
		_ = daemon_client_events_upsert_source(daemon, &cloned)
	case .Send_Test:
		if target < 0 || target >= len(snap.sources) do return
		_ = daemon_client_events_emit_test(daemon, event_source_kind_str(snap.sources[target].kind))
	case .Add_Route:
		if target < 0 || target >= len(snap.sources) do return
		src_n := snap.sources[target].name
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
	case .Delete_Source:
		if target < 0 || target >= len(snap.sources) do return
		if g_app.events_view.expanded == target + 1 do g_app.events_view.expanded = 0
		_ = daemon_client_events_delete_source(daemon, snap.sources[target].id)
	case .Toggle_Route:
		if target < 0 || target >= len(snap.routes) do return
		_ = daemon_client_events_toggle_route(daemon, snap.routes[target].id, !snap.routes[target].enabled)
	case .Delete_Route:
		if target < 0 || target >= len(snap.routes) do return
		_ = daemon_client_events_delete_route(daemon, snap.routes[target].id)
	}
}

@(test)
test_events_route_implicit :: proc(t: ^testing.T) {
	snap: Events_Client_Snapshot
	defer {
		delete(snap.sources)
		delete(snap.routes)
	}
	append(&snap.sources, Event_Source{name = "github", kind = .GitHub})
	append(&snap.sources, Event_Source{name = "slack", kind = .Slack})
	append(&snap.routes, Event_Route{name = "starter", source_name = "github", enabled = true})
	append(&snap.routes, Event_Route{name = "a", source_name = "slack", enabled = true})
	append(&snap.routes, Event_Route{name = "b", source_name = "slack", enabled = true})
	append(&snap.routes, Event_Route{name = "any", source_name = "*", enabled = true})
	testing.expect(t, events_route_is_implicit(&snap, 0))
	testing.expect(t, !events_route_is_implicit(&snap, 1))
	testing.expect(t, !events_route_is_implicit(&snap, 2))
	testing.expect(t, !events_route_is_implicit(&snap, 3))
	testing.expect(t, events_source_route(&snap, &snap.sources[0]) == &snap.routes[0])
}

@(test)
test_events_outcome_label :: proc(t: ^testing.T) {
	l, failed := events_outcome_label("bad_signature", .EN)
	testing.expect_value(t, l, "Signature failed")
	testing.expect(t, failed)
	l, failed = events_outcome_label("dispatched", .EN)
	testing.expect_value(t, l, "Sent")
	testing.expect(t, !failed)
	testing.expect_value(t, events_source_icon(.Folder), UI_Icon.Folder)
}
