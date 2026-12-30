package diri

import "core:fmt"
import "core:strings"

// Settings › Events › Routes: one row per route, in words, with a switch. A click opens the row in
// place (one at a time), like the Scheduled page:
//
//   Slack mentions                                   Started an agent today 14:05  (on)
//   When someone @mentions the app in Slack → Claude Opus 4.5 in anara
//     When      Someone @mentions the app in Slack
//     Project   anara
//     Agent     Claude Opus 4.5
//     Sessions  One session per Slack thread; replies in a thread join it
//     Replies   Wait for your OK before posting
//     Prompt    The task, four lines at most
//     Today 14:05   Started an agent · "can you check the deploy?"     Open
//     Edit   Delete
//
// Edit puts "Change the event route …" in a new chat's composer, so the agent changes it with
// diri_update_route, the way Edit on a schedule hands it back to the composer.

EVR_ROW_H     :: f32(58)
EVR_RUNS      :: 5
EVR_KEY_W     :: f32(84)
EVR_PROMPT_LN :: 4

Evr_Btn :: enum u8 {
	Edit,
	Delete,
	Delete_Yes,
	Delete_No,
}

Evr_Row_Hit :: struct {
	ri:    int,
	row_r: Rect,
	sw_r:  Rect,
}

Evr_Run_Hit :: struct {
	r:   Rect,
	tid: [64]u8,
	n:   int,
}

Evr_UI :: struct {
	exp_id:      [64]u8,
	exp_n:       int,
	confirm_del: bool,
	rows:        [EVENTS_MAX_UI_ROWS]Evr_Row_Hit,
	row_n:       int,
	runs:        [EVR_RUNS]Evr_Run_Hit,
	run_n:       int,
	btn_r:       [Evr_Btn]Rect,
}

g_evr: Evr_UI

evr_expanded_id :: proc() -> string {return string(g_evr.exp_id[:g_evr.exp_n])}

evr_toggle_expand :: proc(id: string) {
	if evr_expanded_id() == id {
		g_evr.exp_n = 0
	} else {
		g_evr.exp_n = copy(g_evr.exp_id[:], id)
	}
	g_evr.confirm_del = false
}

// Whether the route's source can take replies back (a Slack message, a GitHub or Linear comment).
@(private = "file")
evr_can_reply :: proc(sources: []Event_Source, r: ^Event_Route) -> bool {
	_, kind, has := events_route_source(sources, r.source_name)
	if !has do return false
	#partial switch kind {
	case .Slack, .WhatsApp, .iMessage, .Telegram, .GitHub, .Linear, .Webhook: return true
	}
	return false
}

// The right side of a collapsed row: what happened last, or why it can't run.
events_route_last_words :: proc(snap: ^Events_Client_Snapshot, r: ^Event_Route, now: i64) -> (words: string, tone: Events_Status_Tone) {
	if r.source_name != "*" {
		src, kind, has := events_route_source(snap.sources[:], r.source_name)
		if src == nil {
			if has do return fmt.tprintf("%s isn't connected", event_source_kind_label(kind)), .Warn
			return "Source not found", .Warn
		}
		if r.enabled {
			if w, code, tone := events_source_status(snap.routes[:], src, g_app.locale); code == "needs_setup" || code == "error" {
				_ = w
				return fmt.tprintf("%s needs attention", src.name), tone
			}
		}
	}
	for &e in snap.log { // newest first
		if !events_log_is_route(&e, r) do continue
		_, ow := events_outcome_words(e.outcome)
		if e.outcome == "dispatched" do ow = "Started an agent"
		return fmt.tprintf("%s %s", ow, strings.to_lower(events_time_words(e.timestamp_ms / 1000, now), context.temp_allocator)), .Quiet
	}
	return "", .Quiet
}

@(private = "file")
evr_tone_color :: proc(tone: Events_Status_Tone, th: ^Theme) -> Color {
	switch tone {
	case .Warn:  return th.status_waiting
	case .Error: return sbg_failed_color(th)
	case .Quiet:
	}
	return th.text_muted
}

// Draws every route from y; returns the y below the list.
events_routes_draw :: proc(dl: ^Draw_List, snap: ^Events_Client_Snapshot, x, y_in, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool) -> (y: f32, cursor_pointer: bool) {
	u := &g_evr
	u.row_n = 0
	u.run_n = 0
	for b in Evr_Btn do u.btn_r[b] = {}
	y = y_in
	in_vp := live && rect_contains(vp, mx, my)
	now := diri_now_unix()
	groups := g_app.client.state.groups[:]
	def_model := g_app.client.state.prefs.default_model
	exp := evr_expanded_id()
	for &r, ri in snap.routes {
		open := exp == r.id
		row := Rect{x - 10, y, w + 20, EVR_ROW_H}
		sw := Rect{x + w - skin_switch_w(), y + (EVR_ROW_H - 20) * 0.5, skin_switch_w(), 20}
		if u.row_n < len(u.rows) {
			u.rows[u.row_n] = Evr_Row_Hit{ri = ri, row_r = row, sw_r = sw}
			u.row_n += 1
		}
		sw_hov := in_vp && rect_contains(sw, mx, my)
		hov := in_vp && rect_contains(row, mx, my) && !sw_hov
		if hov || sw_hov do cursor_pointer = true
		if open do draw_rect(dl, row, th.active_fill, 10)
		else if hov do draw_rect(dl, row, th.hover_fill, 10)
		tw := w - 34 - 16
		ink := r.enabled ? th.text : th.text_muted
		draw_text_ellipsized(dl, r.name, x, Rect{x, y + 8, tw, 20}, tw * 0.55, 13.5, ink, .Medium)
		sentence := events_route_sentence(&r, snap.sources[:], groups, def_model)
		draw_text_ellipsized(dl, sentence, x, Rect{x, y + 29, tw, 18}, tw, 12, th.text_muted, .Regular)
		if last, tone := events_route_last_words(snap, &r, now); len(last) > 0 {
			name_w := min(measure_text(r.name, 13.5, .Medium), tw * 0.55)
			lw := max(0, tw - name_w - 16)
			lt := last
			if measure_text(lt, 12, .Regular) > lw do lt = ""
			if len(lt) > 0 do draw_text_right(dl, lt, Rect{x, y + 8, tw, 20}, 0, 12, evr_tone_color(tone, th), .Regular)
		}
		draw_settings_switch(dl, sw, r.enabled, sw_hov, th)
		tip_hov(sw_hov, sw, r.enabled ? "Turn off" : "Turn on", "", 300 + ri)
		y += EVR_ROW_H
		if open {
			cp: bool
			y, cp = evr_draw_open(dl, snap, &r, x, y, w, vp, th, mx, my, in_vp, now)
			cursor_pointer |= cp
		}
		y += 4
	}
	return
}

@(private = "file")
evr_kv :: proc(dl: ^Draw_List, k, v: string, x, y, w: f32, th: ^Theme, col: Color) {
	draw_text_ellipsized(dl, k, x, Rect{x, y, EVR_KEY_W, 22}, EVR_KEY_W - 8, 12.5, th.text_muted, .Regular)
	draw_text_ellipsized(dl, v, x + EVR_KEY_W, Rect{x + EVR_KEY_W, y, w - EVR_KEY_W, 22}, w - EVR_KEY_W, 12.5, col, .Regular)
}

@(private = "file")
evr_draw_open :: proc(dl: ^Draw_List, snap: ^Events_Client_Snapshot, r: ^Event_Route, x, y_in, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, now: i64) -> (y: f32, cursor_pointer: bool) {
	u := &g_evr
	y = y_in + 8
	groups := g_app.client.state.groups[:]
	val := th.text_secondary

	// A route whose source isn't there says so first, with the way out.
	if r.source_name != "*" {
		src, kind, has := events_route_source(snap.sources[:], r.source_name)
		msg := ""
		if src == nil {
			msg = has ? fmt.tprintf("%s isn't connected, so nothing reaches this route. Connect it with Add source.", event_source_kind_label(kind)) : fmt.tprintf("No source named “%s”. Connect one with Add source.", r.source_name)
		} else if words, code, _ := events_source_status(snap.routes[:], src, g_app.locale); code == "needs_setup" || code == "error" {
			msg = fmt.tprintf("%s: %s", src.name, words)
		}
		if len(msg) > 0 {
			y += draw_text_wrapped(dl, msg, x, y + 2, w, 12.5, 18, th.status_waiting, .Regular) + 8
		}
	}

	evr_kv(dl, "When", events_cap_first(events_trigger_words(snap.sources[:], r.source_name, r.event_glob)), x, y, w, th, val)
	y += 22
	if f := events_filter_words(r.when_conds[:]); len(f) > 0 {
		evr_kv(dl, "", events_cap_first(f), x, y, w, th, val)
		y += 22
	}
	proj := events_project_words(groups, r.group_idx, r.cwd)
	evr_kv(dl, "Project", len(proj) > 0 ? proj : "None", x, y, w, th, val)
	y += 22
	evr_kv(dl, "Agent", events_agent_words(r.model_id, g_app.client.state.prefs.default_model), x, y, w, th, val)
	y += 22
	evr_kv(dl, "Sessions", events_sessions_words(r, snap.sources[:]), x, y, w, th, val)
	y += 22
	if evr_can_reply(snap.sources[:], r) {
		evr_kv(dl, "Replies", events_replies_words(r), x, y, w, th, val)
		y += 22
	}
	if g := events_chat_guards_words(r); len(g) > 0 {
		evr_kv(dl, "Guards", g, x, y, w, th, val)
		y += 22
	}

	// The prompt, a few lines.
	draw_text_ellipsized(dl, "Prompt", x, Rect{x, y, EVR_KEY_W, 22}, EVR_KEY_W - 8, 12.5, th.text_muted, .Regular)
	if len(strings.trim_space(r.prompt_tpl)) == 0 {
		draw_text_ellipsized(dl, "The event as it arrived", x + EVR_KEY_W, Rect{x + EVR_KEY_W, y, w - EVR_KEY_W, 22}, w - EVR_KEY_W, 12.5, val, .Regular)
		y += 22
	} else {
		lines: [64]Wrapped_Line
		pw := w - EVR_KEY_W
		n := wrap_text_lines(r.prompt_tpl, pw, 12.5, .Regular, lines[:])
		shown := min(n, EVR_PROMPT_LN)
		for i in 0 ..< shown {
			ln := lines[i]
			txt := r.prompt_tpl[ln.start:ln.end]
			if i == shown - 1 && n > shown do txt = fmt.tprintf("%s…", strings.trim_right_space(txt))
			draw_text_centered_y(dl, txt, x + EVR_KEY_W, Rect{x + EVR_KEY_W, y + f32(i) * 18, pw, 22}, 12.5, val, .Regular)
		}
		y += f32(max(shown, 1)) * 18 + 4
	}
	y += 8

	// Last events this route took. A started agent opens its session.
	draw_text_ellipsized(dl, "Last events", x, Rect{x, y, EVR_KEY_W, 28}, EVR_KEY_W - 8, 12.5, th.text_muted, .Regular)
	rx := x + EVR_KEY_W
	shown := 0
	for &e in snap.log {
		if shown >= EVR_RUNS do break
		if !events_log_is_route(&e, r) do continue
		shown += 1
		rr := Rect{rx - 8, y, x + w - rx + 16, 28}
		opens := len(e.thread_id) > 0
		hov := opens && live && rect_contains(rr, mx, my)
		if hov {
			draw_rect(dl, rr, th.hover_fill, 8)
			cursor_pointer = true
		}
		if opens && u.run_n < len(u.runs) {
			h := &u.runs[u.run_n]
			h.r = rr
			h.n = copy(h.tid[:], e.thread_id)
			u.run_n += 1
		}
		draw_text_centered_y(dl, events_time_words(e.timestamp_ms / 1000, now), rx, rr, 12.5, val, .Regular)
		tx := rx + 116
		_, ow := events_outcome_words(e.outcome)
		failed := e.outcome == "bad_signature" || e.outcome == "rate_limited" || e.outcome == "failed"
		line := len(e.summary) > 0 ? fmt.tprintf("%s · %s", ow, strings.trim_space(e.summary)) : ow
		right: f32 = opens ? measure_text("Open", 12.5, .Regular) + 16 : 0
		draw_text_ellipsized(dl, line, tx, rr, max(0, x + w - tx - right), 12.5, failed ? sbg_failed_color(th) : th.text_muted, .Regular)
		if opens do draw_text_right(dl, "Open", rr, 8, 12.5, hov ? th.text : th.text_secondary, .Regular)
		y += 28
	}
	if shown == 0 {
		draw_text_ellipsized(dl, "None yet", rx, Rect{rx, y, w - EVR_KEY_W, 28}, w - EVR_KEY_W, 12.5, val, .Regular)
		y += 28
	}
	y += 10

	// Actions.
	bx := x - 10
	if u.confirm_del {
		q := "Delete this route?"
		draw_text_centered_y(dl, q, x, Rect{x, y, w, 30}, 12.5, val, .Regular)
		bx = x + measure_text(q, 12.5, .Regular) + 8
		for b in ([2]Evr_Btn{.Delete_Yes, .Delete_No}) {
			lbl := b == .Delete_Yes ? "Delete" : "Cancel"
			bw := measure_text(lbl, 12.5, .Regular) + 24
			br := Rect{bx, y, bw, 30}
			u.btn_r[b] = br
			hov := live && rect_contains(br, mx, my)
			if hov do cursor_pointer = true
			if b == .Delete_Yes {
				if hov do draw_rect(dl, br, th.hover_fill, br.h * 0.5)
				draw_text_centered_y(dl, lbl, br.x + 12, br, 12.5, sbg_failed_color(th), .Regular)
			} else {
				draw_ff_button(dl, br, lbl, .Ghost, th, .Compact, hov, false, false)
			}
			bx += bw + 4
		}
	} else {
		for b in ([2]Evr_Btn{.Edit, .Delete}) {
			lbl := b == .Edit ? "Edit" : "Delete"
			bw := measure_text(lbl, 12.5, .Regular) + 24
			br := Rect{bx, y, bw, 30}
			u.btn_r[b] = br
			hov := live && rect_contains(br, mx, my)
			if hov do cursor_pointer = true
			draw_ff_button(dl, br, lbl, .Ghost, th, .Compact, hov, false, false)
			if b == .Edit do tip_hov(hov, br, "Change it in a new chat", "", 399)
			bx += bw + 2
		}
	}
	y += 30 + 12
	draw_rect(dl, Rect{x, y - 1, w, 1}, th.border, 0)
	y += 4
	return
}

// The line Edit puts in the composer.
events_route_edit_text :: proc(r: ^Event_Route) -> string {
	return fmt.tprintf("Change the event route “%s”: ", r.name)
}

@(private = "file")
evr_close_settings :: proc() {
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
}

// Opens a session a route started: the open tab, or reopened from history.
events_open_route_run :: proc(app: ^App_State, tid: string) {
	if len(tid) == 0 do return
	evr_close_settings()
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == tid {
			select_agent(app, i)
			return
		}
	}
	journal_gui_reopen(app, tid)
}

// Clicks in the Routes list. True = handled.
events_routes_click :: proc(daemon: ^Daemon_Client, mx, my: f32) -> bool {
	u := &g_evr
	snap := &daemon.events
	exp := evr_expanded_id()
	ei := -1
	for &r, i in snap.routes do if r.id == exp {ei = i; break}
	if ei >= 0 {
		r := &snap.routes[ei]
		switch {
		case rect_contains(u.btn_r[.Edit], mx, my):
			text := strings.clone(events_route_edit_text(r), context.temp_allocator)
			group := r.group_idx >= 0 && r.group_idx < g_app.group_count ? r.group_idx : -2
			evr_close_settings()
			start_new_chat_home(&g_app, group)
			sched_composer_set(&g_app, text)
			return true
		case rect_contains(u.btn_r[.Delete], mx, my):
			u.confirm_del = true
			return true
		case rect_contains(u.btn_r[.Delete_No], mx, my):
			u.confirm_del = false
			return true
		case rect_contains(u.btn_r[.Delete_Yes], mx, my):
			_ = daemon_client_events_delete_route(daemon, r.id)
			u.exp_n = 0
			u.confirm_del = false
			return true
		}
		for i in 0 ..< u.run_n {
			h := &u.runs[i]
			if rect_contains(h.r, mx, my) {
				events_open_route_run(&g_app, strings.clone(string(h.tid[:h.n]), context.temp_allocator))
				return true
			}
		}
	}
	for i in 0 ..< u.row_n {
		h := u.rows[i]
		if h.ri < 0 || h.ri >= len(snap.routes) do continue
		r := &snap.routes[h.ri]
		if rect_contains(h.sw_r, mx, my) {
			_ = daemon_client_events_toggle_route(daemon, r.id, !r.enabled)
			return true
		}
		if rect_contains(h.row_r, mx, my) {
			evr_toggle_expand(r.id)
			return true
		}
	}
	return false
}
