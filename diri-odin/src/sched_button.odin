package diri

import "core:strings"

// The sidebar's way into scheduled tasks: one clock button on the New row, left of the project
// filter, shown while there are schedules or their page is up. It opens the Scheduled page (sched_list.odin).
// It shows state only when it matters: the working mark in place of the clock while a run is
// working, and a red dot while a failed run is still unread. Runs themselves are ordinary chat
// rows in their project.

SCHED_BTN_GAP :: f32(2)

Sched_Btn_Look :: struct {
	shown, running, failed: bool,
}

// What the button shows for these schedules.
sched_button_look :: proc(list: []Sched_C) -> (l: Sched_Btn_Look) {
	l.shown = len(list) > 0
	for &s in list {
		for &r in s.runs {
			if r.state == .Running do l.running = true
			if r.state == .Failed && !r.seen do l.failed = true
		}
	}
	return
}

@(private = "file")
Sched_Btn_Cache :: struct {
	version:   u64,
	look:      Sched_Btn_Look,
	seen_ver:  u64,
	seen_tid:  [64]u8,
	seen_len:  int,
}

@(private = "file")
g_sched_btn: Sched_Btn_Cache

// Recomputed only when the daemon sends new schedule state.
sched_button_current :: proc() -> Sched_Btn_Look {
	c := &g_sched_btn
	if c.version != g_sched_ui.version || g_sched_ui.version == 0 {
		c.version = g_sched_ui.version
		c.look = sched_button_look(g_sched_ui.list)
	}
	return c.look
}

// The clock's rect: left of the filter button, same size, same row. Empty when hidden.
sched_button_rect :: proc(scope_r: Rect) -> Rect {
	return sched_button_rect_for(scope_r, sched_button_current().shown || sched_page_active(&g_app))
}

sched_button_rect_for :: proc(scope_r: Rect, shown: bool) -> Rect {
	if scope_r.w <= 0 || !shown do return {}
	return Rect{scope_r.x - skin_sidebar_btn_gap(SCHED_BTN_GAP) - scope_r.w, scope_r.y, scope_r.w, scope_r.h}
}

sched_button_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, th: ^Theme, mx, my: f32, hov_ok: bool) {
	if r.w <= 0 do return
	look := sched_button_current()
	open := sched_page_active(app)
	h := open || (hov_ok && rect_contains(r, mx, my))
	if !skin_draw_button(dl, r, 6.0, th, skin_sidebar_btn_kind(th, open), h, open, -1.0) {
		if open do draw_rect(dl, r, th.hover_fill, 8.0)
	}
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	if look.running {
		g_ca_mark_key = ca_mark_key_for("sched-button") // ca_marks.odin: one layer that keeps its phase
		defer g_ca_mark_key = 0
		draw_status_indicator(dl, .Working, cx, cy, th, app.elapsed_sec, h, 0.8)
	} else {
		ic := (open && theme_skin(th).button_style != .Flat) ? skin_primary_btn_fg(th) : (h ? th.text_secondary : th.text_muted)
		draw_ui_icon(dl, .Clock, cx, cy, 13.0, ic)
	}
	if look.failed {
		d: f32 = 5
		dx, dy := cx + 5, cy - 5
		// A ring of the sidebar's own colour keeps the dot off the clock's outline.
		ring := th.surfaces[0]
		ring[3] = 1
		draw_rect(dl, Rect{dx - d * 0.5 - 1, dy - d * 0.5 - 1, d + 2, d + 2}, ring, (d + 2) * 0.5)
		draw_rect(dl, Rect{dx - d * 0.5, dy - d * 0.5, d, d}, sbg_failed_color(th), d * 0.5)
	}
	tip(r, sched_tr(app.locale, .Title), "", 0, !hov_ok)
}

sched_button_click :: proc(app: ^App_State, r: Rect, x, y: f32) -> bool {
	if r.w <= 0 || !rect_contains(r, x, y) do return false
	sched_page_open(app, .List, "")
	diri_os_request_render()
	return true
}

// Opening a run's chat from anywhere (its project row, ⌘K, a notification) reads it, so the red
// dot clears the way an unread row does. Runs once per schedule update or chat switch.
sched_button_note_active :: proc(app: ^App_State) {
	c := &g_sched_btn
	tid := app.active_agent >= 0 && app.active_agent < app.agent_count ? agent_id(&app.agents[app.active_agent]) : ""
	if c.seen_ver == g_sched_ui.version && string(c.seen_tid[:c.seen_len]) == tid do return
	c.seen_ver = g_sched_ui.version
	c.seen_len = copy(c.seen_tid[:], tid)
	if len(tid) == 0 do return
	si, ri := sched_find_run_by_tid(tid)
	if si < 0 do return
	s := &g_sched_ui.list[si]
	// The conversation holds every run: any unread one counts, not only the newest.
	run: ^Sched_C_Run
	for &r in s.runs[ri:] do if r.tid == tid && !r.seen && r.state != .Running {run = &r; break}
	if run == nil do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `,"rid":`)
	json_write_str(&sb, run.rid)
	sched_send_simple(app, "sched_seen", s.id, strings.to_string(sb))
}
