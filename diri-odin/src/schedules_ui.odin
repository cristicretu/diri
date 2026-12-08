package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

// Scheduled tasks in the app. One design, no form:
//
// Create  Type the time into the composer: "every weekday at 9, check CI and fix flakes". A chip
//         above the composer shows what Enter will do ("Every weekday at 9:00 · next tomorrow 9:00");
//         the words stay editable in the composer, ✕ sends it as a normal message. In an open chat,
//         "repeat this every morning" (or just "every morning") repeats that chat's task. ⌘K
//         "Schedule a task" starts the same composer with "every weekday at 9:00, ". Agents use
//         the diri_schedule_agent MCP tool.
// Live    A "Scheduled" section at the top of the sidebar, only when there are schedules: one row
//         per schedule with its next time; under it, runs that are working or finished unread,
//         each with its one-line result (the review list). Opening a run marks it read.
// Page    Clicking a schedule shows its page over the session: when, next, agent and project,
//         the task, Run now / Pause / Edit / Delete, Wake the Mac, and every run. Each run is a
//         normal session you can open. Edit puts the schedule back into the composer.
//
// Runs belong to their schedule, so the project folders don't fill with a session per morning
// (sbg_rebuild hides threads tagged "sched:<id>"). Finished runs don't ring; failed ones use the
// Failed alert and its sound (alerts.odin).

SCHED_SIDEBAR_MAX  :: 5
SCHED_SIDE_RUNS    :: 2 // unread runs under a schedule row
SCHED_PAGE_W       :: f32(680)

Sched_C_Run :: struct {
	rid, tid, err, result: string,
	due, at, end:          i64,
	state:                 Sched_Run_State,
	why:                   Sched_Why,
	missed:                int,
	seen:                  bool,
}

Sched_C :: struct {
	id, name, prompt, model_id, cwd, host, label: string,
	group_idx:                                    int,
	rule:                                         Sched_Rule,
	paused, wake_mac:                             bool,
	next_due:                                     i64,
	runs:                                         []Sched_C_Run, // newest first
	note:                                         string, // shown instead of "Paused"
}

Sched_Page :: enum u8 {
	None,
	List,
	Detail,
}

Sched_Side_Hit :: struct {
	r:   Rect,
	si:  int,
	run: int, // -1 = the schedule row
}

// Per sidebar geometry (the pinned sidebar and the peek card each lay out their own).
Sched_Side_Geom :: struct {
	hdr_r:  Rect,
	side:   [24]Sched_Side_Hit,
	side_n: int,
}

Sched_Run_Hit :: struct {
	r:   Rect,
	run: int,
}

Sched_Btn :: enum u8 {
	Run_Now,
	Pause,
	Edit,
	Delete,
	Wake,
}

Sched_UI :: struct {
	arena:        virtual.Arena,
	arena_ok:     bool,
	list:         []Sched_C,
	wake_ok:      bool,
	wake_helper:  bool,
	loaded:       bool,
	version:      u64,

	// Page over the sheet
	page:         Sched_Page,
	page_id:      [64]u8,
	page_id_len:  int,
	page_agent:   int,
	scroll:       f32,
	content_h:    f32,
	sheet_r:      Rect,
	toggle_r:     Rect,
	btn_r:        [Sched_Btn]Rect,
	run_hits:     [48]Sched_Run_Hit,
	run_hit_n:    int,
	list_hits:    [32]Sched_Run_Hit, // List page: run = schedule index
	list_hit_n:   int,
	confirm_del:  bool,

	// Composer
	det_hash:     u64,
	det:          Sched_Detect,
	det_text:     [4096]u8,
	det_len:      int,
	dismissed:    u64,
	chip_r:       Rect,
	chip_x_r:     Rect,
	editing:      [64]u8,
	editing_len:  int,
	sample_r:     Rect, // empty List page: the sample time that starts one
	edit_fixed:   bool,       // editing a schedule whose time the words can't say: it stays as is
	edit_rule:    Sched_Rule,
	det_fixed:    bool,       // the chip shows edit_rule, read-only
}

g_sched_ui: Sched_UI

@(private = "file")
put_buf :: proc(buf: []u8, n: ^int, s: string) {
	k := min(len(s), len(buf))
	copy(buf[:k], s[:k])
	n^ = k
}

sched_ui_page_id :: proc() -> string {return string(g_sched_ui.page_id[:g_sched_ui.page_id_len])}

sched_ui_find :: proc(id: string) -> int {
	for &s, i in g_sched_ui.list do if s.id == id do return i
	return -1
}

// ── Client state ────────────────────────────────────────────────────────────

// `ev:"sched_state"` from the daemon. Returns true when the app should redraw.
sched_client_apply :: proc(obj: json.Object) -> bool {
	u := &g_sched_ui
	if !u.arena_ok {
		if virtual.arena_init_growing(&u.arena) != nil do return false
		u.arena_ok = true
	}
	free_all(virtual.arena_allocator(&u.arena))
	al := virtual.arena_allocator(&u.arena)
	u.wake_ok = json_obj_bool(obj, "wake_ok", false)
	u.wake_helper = json_obj_bool(obj, "wake_helper", false)
	u.list = {}
	arr, ok := obj["schedules"].(json.Array)
	if !ok do return true
	out := make([]Sched_C, len(arr), al)
	n := 0
	for it in arr {
		o, is_o := it.(json.Object)
		if !is_o do continue
		s := &out[n]
		n += 1
		s.id = strings.clone(json_obj_str(o, "id", ""), al)
		s.name = strings.clone(json_obj_str(o, "name", ""), al)
		s.prompt = strings.clone(json_obj_str(o, "prompt", ""), al)
		s.model_id = strings.clone(json_obj_str(o, "model_id", ""), al)
		s.cwd = strings.clone(json_obj_str(o, "cwd", ""), al)
		s.host = strings.clone(json_obj_str(o, "host", ""), al)
		s.label = strings.clone(json_obj_str(o, "label", ""), al)
		s.group_idx = json_obj_int(o, "group_idx", -1)
		s.paused = json_obj_bool(o, "paused", false)
		s.wake_mac = json_obj_bool(o, "wake_mac", false)
		s.next_due = json_obj_i64(o, "next_due", 0)
		s.note = strings.clone(json_obj_str(o, "note", ""), al)
		if rv, has := o["rule"]; has {
			if ro, is_ro := rv.(json.Object); is_ro do s.rule = sched_rule_from_obj(ro)
		}
		if ra, has := o["runs"].(json.Array); has {
			runs := make([]Sched_C_Run, len(ra), al)
			k := 0
			for rit in ra {
				ro, is_ro := rit.(json.Object)
				if !is_ro do continue
				runs[k] = Sched_C_Run{
					rid    = strings.clone(json_obj_str(ro, "rid", ""), al),
					tid    = strings.clone(json_obj_str(ro, "tid", ""), al),
					err    = strings.clone(json_obj_str(ro, "err", ""), al),
					result = strings.clone(json_obj_str(ro, "result", ""), al),
					due    = json_obj_i64(ro, "due", 0),
					at     = json_obj_i64(ro, "at", 0),
					end    = json_obj_i64(ro, "end", 0),
					state  = sched_run_state_from(json_obj_str(ro, "st", "done")),
					why    = sched_why_from(json_obj_str(ro, "why", "")),
					missed = json_obj_int(ro, "missed", 0),
					seen   = json_obj_bool(ro, "seen", false),
				}
				k += 1
			}
			s.runs = runs[:k]
		}
	}
	u.list = out[:n]
	if !u.loaded do d1_sched_auto_import() // diri1_move_ui.odin
	u.loaded = true
	u.version += 1
	g_app.sbg.dirty = true // run threads move out of the project folders
	return true
}

sched_client_send :: proc(app: ^App_State, line: string) {
	_ = daemon_client_write_line(&app.client, line)
}

sched_send_simple :: proc(app: ^App_State, op, id: string, extra := "") {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s","id":`, op)
	json_write_str(&sb, id)
	strings.write_string(&sb, extra)
	strings.write_byte(&sb, '}')
	sched_client_send(app, strings.to_string(sb))
}

// ── Which threads are runs ──────────────────────────────────────────────────

sched_thread_is_run :: proc(th: ^Store_Thread) -> bool {
	return th != nil && strings.has_prefix(th.event_route_id, SCHED_ROUTE_PREFIX)
}

sched_agent_is_run :: proc(app: ^App_State, i: int) -> bool {
	return sched_thread_is_run(app_store_thread_for_agent(app, i))
}

// The schedule and run index a thread id belongs to.
sched_find_run_by_tid :: proc(tid: string) -> (si: int, ri: int) {
	if len(tid) == 0 do return -1, -1
	for &s, i in g_sched_ui.list {
		for &r, j in s.runs do if r.tid == tid do return i, j
	}
	return -1, -1
}

// Open a run's session (reopening it from history if it was closed) and mark it read.
sched_open_run :: proc(app: ^App_State, si, ri: int) {
	if si < 0 || si >= len(g_sched_ui.list) do return
	s := &g_sched_ui.list[si]
	if ri < 0 || ri >= len(s.runs) do return
	r := &s.runs[ri]
	if len(r.tid) == 0 do return
	if !r.seen && r.state != .Running {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `,"rid":`)
		json_write_str(&sb, r.rid)
		sched_send_simple(app, "sched_seen", s.id, strings.to_string(sb))
	}
	sched_page_close()
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == r.tid {
			select_agent(app, i)
			return
		}
	}
	journal_gui_reopen(app, r.tid)
}

// ── Words for runs ──────────────────────────────────────────────────────────

sched_run_when :: proc(buf: []u8, r: ^Sched_C_Run, now: i64) -> string {
	t := r.due > 0 ? r.due : r.at
	l := sched_local(SCHED_LOCAL_ZONE, t)
	ln := sched_local(SCHED_LOCAL_ZONE, now)
	tb: [16]u8
	hm := sched_hhmm(tb[:], l.hour * 60 + l.minute)
	switch ln.day - l.day {
	case 0: return fmt.bprintf(buf, "Today %s", hm)
	case 1: return fmt.bprintf(buf, "Yesterday %s", hm)
	}
	if ln.day - l.day < 7 do return fmt.bprintf(buf, "%s %s", SCHED_DAY_NAMES[l.wday], hm)
	return fmt.bprintf(buf, "%s %d %s", SCHED_MONTH_SHORT[l.month - 1], l.mday, hm)
}

// "Today 9:00" inside a sentence: "today 9:00". Weekdays and months keep their capital.
sched_mid_sentence :: proc(s: string) -> string {
	if strings.has_prefix(s, "Today") || strings.has_prefix(s, "Yesterday") {
		return fmt.tprintf("%c%s", s[0] + 32, s[1:])
	}
	return strings.clone(s, context.temp_allocator)
}

// Sidebar child rows: "9:00" today, else the weekday.
sched_run_when_short :: proc(buf: []u8, r: ^Sched_C_Run, now: i64) -> string {
	t := r.due > 0 ? r.due : r.at
	l := sched_local(SCHED_LOCAL_ZONE, t)
	ln := sched_local(SCHED_LOCAL_ZONE, now)
	if l.day == ln.day do return sched_hhmm(buf, l.hour * 60 + l.minute)
	if ln.day - l.day < 7 do return fmt.bprintf(buf, "%s", SCHED_DAY_SHORT[l.wday])
	return fmt.bprintf(buf, "%s %d", SCHED_MONTH_SHORT[l.month - 1], l.mday)
}

// What happened, in a few words: "Working", "Finished in 4 min", "Failed: ...", "Skipped, the 9:00
// run was still working", "Ran late, the Mac was asleep", "Missed, Diri wasn't running".
sched_run_summary :: proc(r: ^Sched_C_Run, now: i64) -> string {
	late := ""
	#partial switch r.why {
	case .Asleep: late = "the Mac was asleep"
	case .Closed: late = "Diri wasn't running"
	case .Late:   late = "Diri was busy"
	}
	switch r.state {
	case .Running:
		if len(late) > 0 do return fmt.tprintf("Working, started late because %s", late)
		return r.why == .Manual ? "Working, started by hand" : "Working"
	case .Failed:
		return len(r.err) > 0 ? r.err : "Failed"
	case .Skipped:
		return "Skipped, the previous run was still working"
	case .Missed:
		if r.missed > 0 do return fmt.tprintf("Missed %d runs, %s", r.missed + 1, len(late) > 0 ? late : "Diri wasn't running")
		return fmt.tprintf("Missed, %s", len(late) > 0 ? late : "Diri wasn't running")
	case .Done:
		if len(r.result) > 0 do return r.result
		mins := max(1, int((r.end - r.at + 30) / 60))
		if len(late) > 0 do return fmt.tprintf("Ran late because %s", late)
		return fmt.tprintf("Finished in %d min", mins)
	}
	return ""
}

@(private = "file")
run_dot_color :: proc(r: ^Sched_C_Run, th: ^Theme) -> Color {
	#partial switch r.state {
	case .Failed: return sbg_failed_color(th)
	case .Done:   return r.seen ? th.text_muted : th.status_active
	}
	return th.text_muted
}

// Short next time for the sidebar's right slot: "9:00", "Mon", "in 12 min", "Paused".
sched_next_short :: proc(buf: []u8, s: ^Sched_C, now: i64) -> string {
	if s.paused do return "Paused"
	if s.next_due <= 0 do return ""
	l := sched_local(SCHED_LOCAL_ZONE, s.next_due)
	ln := sched_local(SCHED_LOCAL_ZONE, now)
	if l.day == ln.day do return sched_hhmm(buf, l.hour * 60 + l.minute)
	if l.day - ln.day < 7 do return fmt.bprintf(buf, "%s", SCHED_DAY_SHORT[l.wday])
	return fmt.bprintf(buf, "%s %d", SCHED_MONTH_SHORT[l.month - 1], l.mday)
}

// "Claude Opus 4.5 · diri · on forge"
sched_meta_line :: proc(app: ^App_State, s: ^Sched_C) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, model_spec_by_id(s.model_id).label)
	proj := ""
	if s.group_idx >= 0 && s.group_idx < app.group_count do proj = group_label(&app.groups[s.group_idx], app.locale)
	if len(proj) == 0 && len(s.cwd) > 0 {
		q := strings.trim_right(s.cwd, "/")
		if k := strings.last_index_byte(q, '/'); k >= 0 do proj = q[k + 1:]
	}
	if len(proj) > 0 do fmt.sbprintf(&sb, " in %s", proj)
	if len(s.host) > 0 do fmt.sbprintf(&sb, " on %s", s.host)
	return strings.to_string(sb)
}

// ── Sidebar ─────────────────────────────────────────────────────────────────

// Lays out the Scheduled section where sbg_layout calls it (after pinned rows). Returns the new y.
sched_sidebar_layout :: proc(app: ^App_State, u_geom: ^Sched_Side_Geom, inner_x, inner_w, y_in, row_h, row_step: f32) -> f32 {
	u := u_geom
	u.hdr_r = {}
	u.side_n = 0
	list := g_sched_ui.list
	if len(list) == 0 do return y_in
	y := y_in + 6
	u.hdr_r = Rect{inner_x, y, inner_w, SBG_FOLDER_H}
	y += SBG_FOLDER_H + 2
	shown := 0
	for &s, si in list {
		if shown >= SCHED_SIDEBAR_MAX do break
		// A once-schedule that ran and was read has nothing left to show here.
		if s.rule.kind == .Once && s.next_due <= 0 && !sched_has_unread(&s) do continue
		shown += 1
		if u.side_n < len(u.side) {
			u.side[u.side_n] = Sched_Side_Hit{r = Rect{inner_x, y, inner_w, row_h}, si = si, run = -1}
			u.side_n += 1
		}
		y += row_step
		k := 0
		for &r, ri in s.runs {
			if k >= SCHED_SIDE_RUNS do break
			if !(r.state == .Running || (!r.seen && (r.state == .Done || r.state == .Failed))) do continue
			if u.side_n < len(u.side) {
				u.side[u.side_n] = Sched_Side_Hit{r = Rect{inner_x, y, inner_w, row_h}, si = si, run = ri}
				u.side_n += 1
			}
			y += row_step
			k += 1
		}
	}
	return y + 6
}

sched_has_unread :: proc(s: ^Sched_C) -> bool {
	for &r in s.runs do if r.state == .Running || (!r.seen && (r.state == .Done || r.state == .Failed)) do return true
	return false
}

sched_sidebar_draw :: proc(dl: ^Draw_List, app: ^App_State, geom: ^Sched_Side_Geom, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked: bool, vp_top, vp_bot: f32) -> (anim: bool) {
	u := &g_sched_ui
	gm := geom
	if gm.hdr_r.w <= 0 do return
	visible :: proc(r: Rect, a, b: f32) -> bool {return r.y + r.h >= a && r.y <= b}
	now := diri_now_unix()
	if hr := gm.hdr_r; visible(hr, vp_top, vp_bot) {
		hov := !blocked && rect_contains(hr, mx, my)
		if hov || u.page == .List do draw_rect(dl, hr, u.page == .List ? th.active_fill : th.hover_fill, 8.0)
		mid := hr.y + hr.h * 0.5
		draw_ui_icon(dl, .Clock, hr.x + 16, mid, 13.0, th.text_muted)
		name_col := th.text
		name_col[3] *= 0.92
		draw_text_ellipsized(dl, "Scheduled", hr.x + 32, hr, max(0, hr.w - 44), sm.body_pt - 0.5, name_col, .Medium)
		tip_hov(hov, hr, "All schedules", "", 70)
	}
	active_tid := app.active_agent >= 0 && app.active_agent < app.agent_count ? agent_id(&app.agents[app.active_agent]) : ""
	for k in 0 ..< gm.side_n {
		h := gm.side[k]
		r := h.r
		if h.si >= len(u.list) do continue
		if !visible(r, vp_top, vp_bot) do continue
		s := &u.list[h.si]
		hov := !blocked && rect_contains(r, mx, my)
		mid := r.y + r.h * 0.5
		rad := r.h * 0.5
		buf: [48]u8
		if h.run < 0 {
			sel := u.page == .Detail && sched_ui_page_id() == s.id
			if sel do draw_rect(dl, r, th.active_fill, rad)
			else if hov do draw_rect(dl, r, th.hover_fill, rad)
			// Left slot: the last finished run's failure is the one state worth a mark.
			if len(s.runs) > 0 && s.runs[0].state == .Failed {
				d: f32 = 6.5
				draw_rect(dl, Rect{r.x + 16 - d * 0.5, mid - d * 0.5, d, d}, sbg_failed_color(th), d * 0.5)
			}
			col := s.paused ? th.text_muted : (sel ? th.text : th.text_secondary)
			right := sched_next_short(buf[:], s, now)
			rw := measure_text(right, sm.cap_pt - 0.5, .Regular)
			draw_text_ellipsized(dl, s.name, r.x + 32, r, max(0, r.w - 32 - rw - 22), sm.body_pt - 0.5, col, .Regular)
			if len(right) > 0 do draw_text_right(dl, right, r, 12, sm.cap_pt - 0.5, th.text_muted, .Regular)
			if hov {
				nb: [48]u8
				tip_hov(true, r, fmt.tprintf("%s · next %s", s.label, sched_when_label(nb[:], s.next_due, now, SCHED_LOCAL_ZONE)), "", 71 + k)
			}
		} else {
			run := &s.runs[h.run]
			sel := len(run.tid) > 0 && run.tid == active_tid
			if sel do draw_rect(dl, r, th.active_fill, rad)
			else if hov do draw_rect(dl, r, th.hover_fill, rad)
			// Tree elbow under the schedule, like a child thread.
			ex := r.x + 32 + 5
			lc := th.border
			lc[3] = clamp(lc[3] * 1.3, 0.14, 0.55)
			draw_rect(dl, Rect{ex, r.y - 1, 1, r.h * 0.5 + 1}, lc, 0.5)
			draw_rect(dl, Rect{ex, mid, 7, 1}, lc, 0.5)
			tx := ex + 12
			if run.state == .Running {
				anim |= draw_status_indicator(dl, .Working, tx + 4, mid, th, app.elapsed_sec, sel, 0.8)
			} else {
				d: f32 = 6
				draw_rect(dl, Rect{tx + 4 - d * 0.5, mid - d * 0.5, d, d}, run_dot_color(run, th), d * 0.5)
			}
			when_s := sched_run_when_short(buf[:], run, now)
			ww := measure_text(when_s, sm.cap_pt - 0.5, .Regular)
			text := run.state == .Running ? "Working" : sched_run_summary(run, now)
			draw_text_ellipsized(dl, text, tx + 14, r, max(0, r.x + r.w - (tx + 14) - ww - 20), sm.cap_pt, run.state == .Failed ? sbg_failed_color(th) : th.text_secondary, .Regular)
			draw_text_right(dl, when_s, r, 12, sm.cap_pt - 0.5, th.text_muted, .Regular)
		}
	}
	return
}

sched_sidebar_click :: proc(app: ^App_State, gm: ^Sched_Side_Geom, x, y: f32) -> bool {
	u := &g_sched_ui
	if gm.hdr_r.w > 0 && rect_contains(gm.hdr_r, x, y) {
		sched_page_open(app, .List, "")
		return true
	}
	for k in 0 ..< gm.side_n {
		h := gm.side[k]
		if !rect_contains(h.r, x, y) || h.si >= len(u.list) do continue
		if h.run < 0 {
			sched_page_open(app, .Detail, u.list[h.si].id)
		} else {
			sched_open_run(app, h.si, h.run)
		}
		return true
	}
	return false
}

// ── Page ────────────────────────────────────────────────────────────────────

sched_page_open :: proc(app: ^App_State, page: Sched_Page, id: string) {
	u := &g_sched_ui
	u.page = page
	put_buf(u.page_id[:], &u.page_id_len, id)
	u.page_agent = app.active_agent
	u.scroll = 0
	u.confirm_del = false
	diri_os_request_render()
}

sched_page_close :: proc() {
	g_sched_ui.page = .None
	g_sched_ui.page_id_len = 0
	g_sched_ui.confirm_del = false
}

sched_page_active :: proc(app: ^App_State) -> bool {
	u := &g_sched_ui
	if u.page == .None do return false
	// Picking a session anywhere else (sidebar, ⌘K, notification) closes the page.
	if app.active_agent != u.page_agent {
		sched_page_close()
		return false
	}
	if u.page == .Detail && u.loaded && sched_ui_find(sched_ui_page_id()) < 0 {
		u.page = .List
	}
	return true
}

// Draws the open page over the session in `sheet` (called after the sheet's own content).
sched_page_draw :: proc(dl: ^Draw_List, app: ^App_State, sheet: Rect, top: f32, toggle_r: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked: bool) -> (anim: bool) {
	u := &g_sched_ui
	if !sched_page_active(app) do return
	u.sheet_r = sheet
	u.toggle_r = toggle_r
	body := Rect{sheet.x, top, sheet.w, sheet.y + sheet.h - top}
	// Covers the whole sheet, header included, so nothing of the session underneath shows.
	base := th.surfaces[0]
	base[3] = 1
	old := clip_push(dl, sheet)
	draw_rect(dl, sheet, base, 14)
	draw_rect(dl, sheet, surface_color(th, 1), 14)
	t_hov := !blocked && rect_contains(toggle_r, mx, my)
	if t_hov do draw_rect(dl, toggle_r, th.hover_fill, 14.0)
	draw_sidebar_icon(dl, toggle_r.x + 14, toggle_r.y + 14, t_hov ? th.text : th.text_muted, app.sidebar_side == .Right)
	dl.clip = body
	defer dl.clip = old
	for b in Sched_Btn do u.btn_r[b] = {}
	u.run_hit_n = 0
	u.list_hit_n = 0
	cw := min(SCHED_PAGE_W, body.w - 64)
	x := body.x + (body.w - cw) * 0.5
	y := body.y + 28 - u.scroll
	now := diri_now_unix()
	live := !blocked
	if u.page == .List {
		anim |= sched_draw_list(dl, app, x, y, cw, body, th, sm, mx, my, live, now)
	} else {
		si := sched_ui_find(sched_ui_page_id())
		if si >= 0 do anim |= sched_draw_detail(dl, app, &u.list[si], x, y, cw, body, th, sm, mx, my, live, now)
	}
	return
}

@(private = "file")
sched_draw_list :: proc(dl: ^Draw_List, app: ^App_State, x, y_in, w: f32, body: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, live: bool, now: i64) -> bool {
	u := &g_sched_ui
	y := y_in
	draw_text(dl, "Scheduled", x, y + 22, 20, th.text, .Semibold)
	y += 48
	u.sample_r = {}
	if len(u.list) == 0 {
		// The only thing to say: how one starts. The sample goes into the composer.
		draw_text(dl, "Start a message with when it should run:", x, y + 14, 13.5, th.text_secondary, .Regular)
		y += 30
		sample := "every weekday at 9:00"
		r := Rect{x - 10, y, measure_text(sample, 13.5, .Regular) + 52, 32}
		u.sample_r = r
		hov := live && rect_contains(r, mx, my) && rect_contains(body, mx, my)
		draw_rect(dl, r, hov ? th.active_fill : th.hover_fill, 16)
		draw_ui_icon(dl, .Clock, r.x + 19, r.y + 16, 12.5, th.text_secondary)
		draw_text_centered_y(dl, sample, r.x + 32, r, 13.5, th.text, .Regular)
		u.content_h = y + 32 - y_in + 40
		return false
	}
	row_h: f32 = 58
	for &s, si in u.list {
		r := Rect{x - 12, y, w + 24, row_h}
		hov := live && rect_contains(r, mx, my) && rect_contains(body, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, 10)
		if u.list_hit_n < len(u.list_hits) {
			u.list_hits[u.list_hit_n] = Sched_Run_Hit{r = r, run = si}
			u.list_hit_n += 1
		}
		draw_text_ellipsized(dl, s.name, x, Rect{x, y + 8, w - 160, 20}, w - 160, 13.5, s.paused ? th.text_muted : th.text, .Medium)
		nb: [48]u8
		sub := s.paused ? fmt.tprintf("%s · %s", s.label, sched_paused_words(&s)) : fmt.tprintf("%s · Next %s", s.label, sched_when_label(nb[:], s.next_due, now, SCHED_LOCAL_ZONE))
		if s.rule.kind == .Once && s.next_due <= 0 && !s.paused do sub = s.label
		draw_text_ellipsized(dl, sub, x, Rect{x, y + 29, w - 160, 18}, w - 160, 12, th.text_muted, .Regular)
		if len(s.runs) > 0 {
			r0 := &s.runs[0]
			rb: [48]u8
			last := fmt.tprintf("Ran %s", sched_mid_sentence(sched_run_when(rb[:], r0, now)))
			col := r0.state == .Failed ? sbg_failed_color(th) : th.text_muted
			if r0.state == .Failed do last = fmt.tprintf("Failed %s", sched_mid_sentence(sched_run_when(rb[:], r0, now)))
			if r0.state == .Skipped || r0.state == .Missed do last = fmt.tprintf("%s %s", r0.state == .Skipped ? "Skipped" : "Missed", sched_mid_sentence(sched_run_when(rb[:], r0, now)))
			if r0.state == .Running do last = "Working"
			draw_text_right(dl, last, Rect{r.x, y + 8, r.w, 20}, 14, 12, col, .Regular)
		}
		y += row_h + 4
	}
	u.content_h = y - y_in + 40
	return false
}

@(private = "file")
sched_draw_detail :: proc(dl: ^Draw_List, app: ^App_State, s: ^Sched_C, x, y_in, w: f32, body: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, live: bool, now: i64) -> (anim: bool) {
	u := &g_sched_ui
	y := y_in
	in_body := rect_contains(body, mx, my)

	// Actions, right-aligned on the title row: Run now, Pause/Resume, Edit, Delete.
	labels := [Sched_Btn]string{
		.Run_Now = "Run now",
		.Pause   = s.paused ? "Resume" : "Pause",
		.Edit    = "Edit",
		.Delete  = u.confirm_del ? "Delete schedule" : "Delete",
		.Wake    = "",
	}
	bx := x + w
	order := [4]Sched_Btn{.Delete, .Edit, .Pause, .Run_Now}
	for b in order {
		bw := measure_text(labels[b], 12.5, .Regular) + 24
		r := Rect{bx - bw, y, bw, 30}
		bx -= bw + 6
		u.btn_r[b] = r
		hov := live && in_body && rect_contains(r, mx, my)
		variant: Button_Variant = b == .Run_Now ? .Outline : .Ghost
		draw_ff_button(dl, r, labels[b], variant, th, .Compact, hov, false, false)
		if b == .Delete && u.confirm_del {
			// The second click deletes: say it in the danger colour.
			draw_rect(dl, Rect{r.x + 12, r.y + r.h - 7, r.w - 24, 1}, sbg_failed_color(th), 0.5)
		}
	}
	title_w := max(80, bx - x - 8)
	draw_text_ellipsized(dl, s.name, x, Rect{x, y, title_w, 30}, title_w, 20, th.text, .Semibold)
	y += 40

	nb: [48]u8
	when_line := s.label
	if s.paused {
		when_line = fmt.tprintf("%s · %s", s.label, sched_paused_words(s))
	} else if s.next_due > 0 {
		when_line = fmt.tprintf("%s · Next %s", s.label, sched_when_label(nb[:], s.next_due, now, SCHED_LOCAL_ZONE))
	}
	draw_text_ellipsized(dl, when_line, x, Rect{x, y, w, 20}, w, 13.5, th.text_secondary, .Regular)
	y += 22
	draw_text_ellipsized(dl, sched_meta_line(app, s), x, Rect{x, y, w, 18}, w, 12.5, th.text_muted, .Regular)
	y += 30

	// Wake the Mac: a checkbox, and an honest line when this Mac can't be woken.
	wr := Rect{x, y, w, 22}
	u.btn_r[.Wake] = Rect{x - 4, y - 2, measure_text("Wake the Mac for each run", 12.5, .Regular) + 34, 26}
	draw_ff_checkbox(dl, Rect{x, y + 3, 16, 16}, s.wake_mac, th)
	draw_text_centered_y(dl, "Wake the Mac for each run", x + 24, wr, 12.5, th.text_secondary, .Regular)
	if s.wake_mac && !(u.wake_helper && u.wake_ok) {
		lw := measure_text("Wake the Mac for each run", 12.5, .Regular) + 40
		msg := u.wake_helper ? "Couldn't set a wake time. Runs wait until the Mac wakes." : "Diri can't wake this Mac yet. Runs wait until it wakes."
		draw_text_ellipsized(dl, msg, x + lw, wr, max(0, w - lw), 12, th.status_waiting, .Regular)
	}
	y += 40

	// The task, as the agent receives it.
	draw_rect(dl, Rect{x, y, w, 1}, th.border, 0)
	y += 18
	ph := draw_text_wrapped(dl, s.prompt, x, y, w, 13.5, 20, th.text, .Regular)
	y += max(ph, 20) + 22
	draw_rect(dl, Rect{x, y, w, 1}, th.border, 0)
	y += 22

	// Runs, newest first. Each opens its session.
	draw_text(dl, "Runs", x, y + 13, 13, th.text, .Medium)
	y += 30
	if len(s.runs) == 0 {
		draw_text(dl, "No runs yet", x, y + 14, 12.5, th.text_muted, .Regular)
		y += 30
	}
	row_h: f32 = 34
	for &r, ri in s.runs {
		rr := Rect{x - 10, y, w + 20, row_h}
		opens := len(r.tid) > 0
		hov := opens && live && in_body && rect_contains(rr, mx, my)
		if hov do draw_rect(dl, rr, th.hover_fill, 8)
		if u.run_hit_n < len(u.run_hits) && opens {
			u.run_hits[u.run_hit_n] = Sched_Run_Hit{r = rr, run = ri}
			u.run_hit_n += 1
		}
		mid := y + row_h * 0.5
		if r.state == .Running {
			anim |= draw_status_indicator(dl, .Working, x + 4, mid, th, app.elapsed_sec, true, 0.8)
		} else {
			d: f32 = 6
			col := run_dot_color(&r, th)
			if r.state == .Skipped || r.state == .Missed {
				draw_rect(dl, Rect{x + 1, mid - 0.5, 6, 1}, th.text_muted, 0.5)
			} else {
				draw_rect(dl, Rect{x + 4 - d * 0.5, mid - d * 0.5, d, d}, col, d * 0.5)
			}
		}
		wb: [48]u8
		when_s := sched_run_when(wb[:], &r, now)
		draw_text_centered_y(dl, when_s, x + 18, rr, 12.5, th.text_secondary, .Regular)
		tx := x + 18 + 120
		sum := sched_run_summary(&r, now)
		scol := th.text_muted
		if r.state == .Failed do scol = sbg_failed_color(th)
		else if r.state == .Done && len(r.result) > 0 do scol = r.seen ? th.text_secondary : th.text
		draw_text_ellipsized(dl, sum, tx, rr, max(0, x + w - tx - 20), 12.5, scol, .Regular)
		if hov do draw_ui_icon(dl, .Arrow_Right, x + w, mid, 12, th.text_muted)
		y += row_h
	}
	u.content_h = y - y_in + 40
	return
}

// Events for the page and the composer chip. Returns true when consumed.
sched_event :: proc(app: ^App_State, ev: Event) -> bool {
	u := &g_sched_ui
	if ev.kind == .Mouse_Down && app.beh.overlay_count == 0 {
		// Composer chip ✕: send as a normal message instead.
		if u.chip_x_r.w > 0 && rect_contains(u.chip_x_r, ev.x, ev.y) {
			u.dismissed = u.det_hash
			u.editing_len = 0
			return true
		}
		if u.chip_r.w > 0 && rect_contains(u.chip_r, ev.x, ev.y) do return true
	}
	if !sched_page_active(app) || app.beh.overlay_count > 0 do return false
	sr := u.sheet_r
	#partial switch ev.kind {
	case .Key_Down:
		if ev.key == .Escape {
			sched_page_close()
			return true
		}
		return ev.mods & MOD_CMD == 0 // typing has nowhere to go while the page is up
	case .Text:
		return true
	case .Scroll:
		if !rect_contains(sr, ev.x, ev.y) do return false
		maxo := max(0, u.content_h - (sr.h - 60))
		u.scroll = clamp(u.scroll - ev.dy, 0, maxo)
		return true
	case .Mouse_Down:
		if !rect_contains(sr, ev.x, ev.y) || rect_contains(u.toggle_r, ev.x, ev.y) do return false
		if u.page == .List {
			if u.sample_r.w > 0 && rect_contains(u.sample_r, ev.x, ev.y) {
				sched_cmd_execute(app, Cmd_Entry{kind = .Schedule, agent_idx = -1, search_idx = 0})
				return true
			}
			for k in 0 ..< u.list_hit_n {
				if rect_contains(u.list_hits[k].r, ev.x, ev.y) {
					si := u.list_hits[k].run
					if si >= 0 && si < len(u.list) do sched_page_open(app, .Detail, u.list[si].id)
					return true
				}
			}
			return true
		}
		si := sched_ui_find(sched_ui_page_id())
		if si < 0 do return true
		s := &u.list[si]
		for b in Sched_Btn {
			if u.btn_r[b].w <= 0 || !rect_contains(u.btn_r[b], ev.x, ev.y) do continue
			if b != .Delete do u.confirm_del = false
			switch b {
			case .Run_Now:
				sched_send_simple(app, "sched_run_now", s.id)
			case .Pause:
				sched_send_simple(app, "sched_set", s.id, s.paused ? `,"paused":false` : `,"paused":true`)
			case .Wake:
				sched_send_simple(app, "sched_set", s.id, s.wake_mac ? `,"wake_mac":false` : `,"wake_mac":true`)
			case .Edit:
				sched_edit_in_composer(app, s)
			case .Delete:
				if u.confirm_del {
					sched_send_simple(app, "sched_delete", s.id)
					sched_page_open(app, .List, "")
				} else {
					u.confirm_del = true
				}
			}
			return true
		}
		u.confirm_del = false
		for k in 0 ..< u.run_hit_n {
			if rect_contains(u.run_hits[k].r, ev.x, ev.y) {
				sched_open_run(app, si, u.run_hits[k].run)
				return true
			}
		}
		return true
	case .Mouse_Up, .Mouse_Move:
		return false
	}
	return false
}

// ── Composer ────────────────────────────────────────────────────────────────

sched_composer_text :: proc(app: ^App_State) -> string {
	f := &app.composer_field
	return string(f.buf[:f.len])
}

// Re-parse only when the text (or whether a chat is open) changed.
sched_composer_detect :: proc(app: ^App_State) -> ^Sched_Detect {
	u := &g_sched_ui
	text := sched_composer_text(app)
	in_chat := app.active_agent >= 0 && app_active_store_thread(app) != nil
	h := hash.fnv64a(transmute([]u8)text) ~ (in_chat ? 0x9e3779b97f4a7c15 : 0)
	if h != u.det_hash {
		u.det_hash = h
		u.det = sched_detect(text, diri_now_unix(), SCHED_LOCAL_ZONE, in_chat)
		u.det_fixed = false
		if !u.det.ok && u.editing_len > 0 && u.edit_fixed && len(strings.trim_space(text)) > 0 {
			// The schedule's own time, read-only; typing a new time in front replaces it.
			u.det = Sched_Detect{ok = true, rule = u.edit_rule, task = text}
			u.det_fixed = true
		}
		// The task points into the text: keep a copy that survives this frame.
		put_buf(u.det_text[:], &u.det_len, u.det.task)
		u.det.task = ""
	}
	if !u.det.ok || u.dismissed == h do return nil
	return &u.det
}

sched_det_task :: proc() -> string {return string(g_sched_ui.det_text[:g_sched_ui.det_len])}

// The chip in the composer's bottom row, between the model picker and the send controls: what
// Return will do with these words. Right-aligned, so it stays clear of the context meter.
sched_draw_composer_chip :: proc(dl: ^Draw_List, app: ^App_State, mode_r, send_r: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	u := &g_sched_ui
	u.chip_r = {}
	u.chip_x_r = {}
	if u.page != .None do return
	det := sched_composer_detect(app)
	if det == nil || mode_r.w <= 0 || send_r.w <= 0 do return
	now := diri_now_unix()
	nb: [48]u8
	label := sched_rule_label(det.rule, SCHED_LOCAL_ZONE)
	next := sched_when_label(nb[:], sched_next_after(det.rule, now, SCHED_LOCAL_ZONE), now, SCHED_LOCAL_ZONE)
	text := len(next) > 0 && det.rule.kind != .Once ? fmt.tprintf("%s · next %s", label, next) : label
	if det.repeat_this do text = fmt.tprintf("Repeat this chat · %s", text)
	pt: f32 = 12.5
	h: f32 = 26
	right := send_r.x - 52 // clear of the mic
	left := mode_r.x + mode_r.w + 12
	if 58 + measure_text(text, pt, .Regular) > right - left && !det.repeat_this do text = label
	w := min(right - left, 30 + measure_text(text, pt, .Regular) + 30)
	if w < 120 do return
	r := Rect{right - w, mode_r.y + (mode_r.h - h) * 0.5, w, h}
	u.chip_r = r
	draw_rect(dl, r, th.hover_fill, h * 0.5)
	mid := r.y + h * 0.5
	draw_ui_icon(dl, .Clock, r.x + 15, mid, 12.5, th.text_secondary)
	draw_text_ellipsized(dl, text, r.x + 28, r, max(0, r.w - 28 - 28), pt, th.text, .Regular)
	xr := Rect{r.x + r.w - 24, r.y + 3, 20, 20}
	u.chip_x_r = xr
	xh := !blocked && rect_contains(xr, mx, my)
	if xh do draw_rect(dl, xr, th.active_fill, 10)
	draw_ui_icon(dl, .X_Close, xr.x + 10, xr.y + 10, 10.5, xh ? th.text : th.text_muted)
	ch := !blocked && rect_contains(r, mx, my)
	tip_hov(ch && !xh, r, u.editing_len > 0 ? "Return saves the schedule" : "Return schedules this", "", 90)
	tip_hov(xh, xr, "Send now instead", "", 91)
}

// submit_prompt calls this first: Enter with a schedule chip makes (or saves) the schedule.
sched_intercept_submit :: proc(app: ^App_State, prompt_in: string) -> bool {
	u := &g_sched_ui
	if !app.client.connected do return false
	det := sched_composer_detect(app)
	if det == nil || sched_composer_text(app) != prompt_in do return false
	th := app_active_store_thread(app)
	task := sched_det_task()
	name := ""
	model := model_current(app).id
	gidx := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count do gidx = app.agents[app.active_agent].group
	cwd := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 do cwd = string(app.groups[gidx].path_buf[:app.groups[gidx].path_len])
	host := ""
	remote_cwd := ""
	origin := ""
	if det.repeat_this {
		if th == nil do return false
		for &m in th.messages {
			if m.from_user && len(strings.trim_space(m.text)) > 0 {
				task = m.text
				break
			}
		}
		name = th.title
		model = th.model_id
		gidx = th.group_idx
		if len(th.cwd) > 0 do cwd = th.cwd
		host, remote_cwd, origin = th.host, th.remote_cwd, th.origin
	} else if th == nil {
		rt := remote_chat_target_new(app)
		host, remote_cwd, origin = rt.host, rt.remote_cwd, rt.origin
	} else {
		if len(th.cwd) > 0 do cwd = th.cwd
		host, remote_cwd, origin = th.host, th.remote_cwd, th.origin
	}
	if len(strings.trim_space(task)) == 0 do return false

	editing := string(u.editing[:u.editing_len])
	id := editing
	sb := strings.builder_make(context.temp_allocator)
	sched_upsert_head(&sb, det.rule, len(editing) > 0 && u.det_fixed, task)
	if len(editing) > 0 {
		strings.write_string(&sb, `,"id":`)
		json_write_str(&sb, editing)
	} else {
		id = fmt.tprintf("s%d-c%d", diri_now_unix(), rand.uint32() % 1_000_000)
		strings.write_string(&sb, `,"new_id":`)
		json_write_str(&sb, id)
		if len(name) > 0 {
			strings.write_string(&sb, `,"name":`)
			json_write_str(&sb, name)
		}
		strings.write_string(&sb, `,"model_id":`)
		json_write_str(&sb, model)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, cwd)
		fmt.sbprintf(&sb, `,"group_idx":%d`, gidx)
		if len(host) > 0 {
			strings.write_string(&sb, `,"host":`)
			json_write_str(&sb, host)
			strings.write_string(&sb, `,"remote_cwd":`)
			json_write_str(&sb, remote_cwd)
			strings.write_string(&sb, `,"origin":`)
			json_write_str(&sb, origin)
		}
	}
	strings.write_string(&sb, "}}")
	sched_client_send(app, strings.to_string(sb))
	u.editing_len = 0
	field_clear(&app.composer_field)
	sched_page_open(app, .Detail, id)
	return true
}

// `{"op":"sched_upsert","schedule":{"prompt":…,"rule":…` — without the rule when an edit keeps the
// schedule's time (the daemon then leaves it exactly as it was).
sched_upsert_head :: proc(sb: ^strings.Builder, rule: Sched_Rule, keep_rule: bool, task: string) {
	strings.write_string(sb, `{"op":"sched_upsert","schedule":{"prompt":`)
	json_write_str(sb, task)
	if !keep_rule {
		strings.write_string(sb, `,"rule":`)
		sched_write_rule(sb, rule)
	}
}

// Edit = the schedule back in the composer as words, on the home screen of its project. A time
// the words can't say (an hour window, exact minutes) isn't turned into words: the chip shows it
// read-only and saving keeps it.
sched_edit_in_composer :: proc(app: ^App_State, s: ^Sched_C) {
	u := &g_sched_ui
	id := strings.clone(s.id, context.temp_allocator)
	now := diri_now_unix()
	u.edit_fixed = !sched_rule_phrasable(s.rule, now, SCHED_LOCAL_ZONE)
	u.edit_rule = s.rule
	u.det_hash = 0
	text := u.edit_fixed ? s.prompt : fmt.tprintf("%s, %s", sched_rule_phrase(s.rule, now, SCHED_LOCAL_ZONE), s.prompt)
	sched_page_close()
	start_new_chat_home(app, s.group_idx >= 0 && s.group_idx < app.group_count ? s.group_idx : -2)
	sched_composer_set(app, text)
	put_buf(u.editing[:], &u.editing_len, id)
}

sched_composer_set :: proc(app: ^App_State, text: string) {
	f := &app.composer_field
	n := min(len(text), len(f.buf))
	for n > 0 && n < len(text) && (text[n] & 0xC0) == 0x80 do n -= 1
	copy(f.buf[:n], text[:n])
	f.len = n
	f.cursor = n
	f.sel_anchor = -1
	app.beh.focused_id = ID_COMPOSER_INPUT
	g_sched_ui.dismissed = 0
}

// ── ⌘K ──────────────────────────────────────────────────────────────────────

sched_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	if lbl := "Schedule a task"; n < len(out) && contains_ci(lbl, query) {
		out[n] = Cmd_Entry{kind = .Schedule, agent_idx = -1, label = lbl, search_idx = 0}
		n += 1
	}
	if lbl := "Scheduled tasks"; n < len(out) && contains_ci(lbl, query) {
		out[n] = Cmd_Entry{kind = .Schedule, agent_idx = -1, label = lbl, search_idx = 1}
		n += 1
	}
	return n
}

sched_cmd_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	if entry.search_idx == 1 {
		sched_page_open(app, .List, "")
		return
	}
	sched_page_close()
	g_sched_ui.editing_len = 0
	start_new_chat_home(app)
	sched_composer_set(app, "every weekday at 9:00, ")
}

// What a paused schedule's line says: its note when it has one ("Paused: still running in …").
sched_paused_words :: proc(s: ^Sched_C) -> string {
	return len(s.note) > 0 ? s.note : "Paused"
}

_ :: mem
