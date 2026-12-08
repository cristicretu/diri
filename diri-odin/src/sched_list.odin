package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

// The Scheduled page's list (schedules_ui.odin opens the page): one row per schedule with a
// switch, and a click opens the row in place, accordion style, one at a time:
//
//   Title                                       Ran today 9:00  (on)
//   Every weekday at 9:00 · Next tomorrow 9:00
//     The task, three lines, "Show all" opens the rest (scrolls when long)
//     Project  diri on forge
//     Agent    Claude Code · Claude Opus 5.5
//     Next run Tomorrow 9:00
//     [ ] Wake the Mac for each run
//     Today 9:00     Finished in 4 min              Open
//     Yesterday 9:00 cwd "/x" is not a directory         (failed: its error, in the failed colour)
//     Run now   Edit   Delete
//
// Keyboard: ↑/↓ move between rows, Space flips the switch, Return opens or closes the row.
//
// A schedule imported from Diri 1.0 that 1.0 still runs is paused here ("Paused: still running in
// Diri 1.0"). Turning it on first says so, and offers to pause it in 1.0 (one schedule, through
// 1.0's socket: d1_pause_one) or to run it in both.

SCHED_LIST_ROW_H     :: f32(58)
SCHED_LIST_RUNS      :: 5
SCHED_PROMPT_LINES   :: 3   // the collapsed preview
SCHED_PROMPT_MAX_H   :: f32(240)
SCHED_PROMPT_LINE_H  :: f32(20)
SCHED_PROMPT_PT      :: f32(13)

Sched_List_Btn :: enum u8 {
	Run_Now,
	Edit,
	Delete,
	Delete_Yes,
	Delete_No,
	More,
	Wake,
}

Sched_D1_Stage :: enum u8 {
	Closed,
	Ask,
	Working,
}

Sched_List_State :: struct {
	// Which row is open, and which one the keyboard is on.
	exp_id:        [64]u8,
	exp_id_len:    int,
	sel:           int,
	prompt_open:   bool,
	prompt_scroll: f32,
	prompt_h:      f32, // the full prompt's height
	prompt_r:      Rect,
	confirm_del:   bool,
	// Last frame's geometry
	row_r:         [32]Rect, // the row header (click opens it)
	sw_r:          [32]Rect, // its switch
	row_n:         int,
	btn_r:         [Sched_List_Btn]Rect,
	run_hits:      [SCHED_LIST_RUNS]Sched_Run_Hit,
	run_hit_n:     int,
	// "Still on in Diri 1.0" prompt
	d1_stage:      Sched_D1_Stage,
	d1_id:         [64]u8,
	d1_id_len:     int,
	d1_err:        [256]u8,
	d1_err_len:    int,
	d1_sheet_r:    Rect,
	d1_pause_r:    Rect,
	d1_both_r:     Rect,
	d1_cancel_r:   Rect,
	d1_work_err:   string, // set off the main thread, read in the done callback
	d1_arena:      virtual.Arena,
	d1_arena_ok:   bool,
	// Tests: the last line sent to the daemon
	test_sent:     [1024]u8,
	test_sent_len: int,
}

g_sched_list: Sched_List_State

@(private = "file")
put :: proc(buf: []u8, n: ^int, s: string) {
	k := min(len(s), len(buf))
	copy(buf[:k], s[:k])
	n^ = k
}

sched_list_expanded_id :: proc() -> string {return string(g_sched_list.exp_id[:g_sched_list.exp_id_len])}

// Opens a row (closing the one that was open), or closes it when it is the open one.
sched_list_toggle_expand :: proc(id: string) {
	l := &g_sched_list
	if sched_list_expanded_id() == id {
		l.exp_id_len = 0
	} else {
		put(l.exp_id[:], &l.exp_id_len, id)
	}
	l.prompt_open = false
	l.prompt_scroll = 0
	l.confirm_del = false
	diri_os_request_render()
}

// What flipping a row's switch does: a line for the daemon, or (turning on a schedule Diri 1.0
// still runs) the question first.
Sched_Toggle :: enum u8 {
	Send,
	Ask_D1,
}

sched_toggle_plan :: proc(s: ^Sched_C, allocator := context.temp_allocator) -> (Sched_Toggle, string) {
	if s.paused && s.note == D1_NOTE_RUNNING do return .Ask_D1, ""
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"sched_set","id":`)
	json_write_str(&sb, s.id)
	strings.write_string(&sb, s.paused ? `,"paused":false}` : `,"paused":true}`)
	return .Send, strings.to_string(sb)
}

sched_list_toggle :: proc(app: ^App_State, si: int) {
	if si < 0 || si >= len(g_sched_ui.list) do return
	s := &g_sched_ui.list[si]
	kind, line := sched_toggle_plan(s)
	switch kind {
	case .Send:
		sched_client_send(app, line)
		s.paused = !s.paused // optimistic; the next sched_state confirms
	case .Ask_D1:
		l := &g_sched_list
		l.d1_stage = .Ask
		put(l.d1_id[:], &l.d1_id_len, s.id)
		l.d1_err_len = 0
	}
	diri_os_request_render()
}

// ── Diri 1.0: pause just this one ───────────────────────────────────────────

// Pauses the Diri 1.0 schedule that Odin's `odin_id` was imported from, through 1.0's socket,
// and records it with the moved ones so "Move back" in Settings can undo it. "" on success.
d1_pause_one :: proc(sock, odin_id, data_dir: string) -> string {
	list, err := d1_rpc_list(sock, context.temp_allocator)
	if len(err) > 0 do return err
	for &s in list {
		if d1_odin_id(s.id) != odin_id do continue
		if s.enabled {
			if e := d1_rpc_set_enabled(sock, &s, false); len(e) > 0 do return e
		}
		ids := make([dynamic]string, context.temp_allocator)
		for id in d1_move_load(data_dir) do append(&ids, id)
		have := false
		for id in ids do if id == s.id do have = true
		if !have do append(&ids, s.id)
		_ = d1_move_save(data_dir, ids[:])
		return ""
	}
	return "Diri 1.0 doesn't have it anymore"
}

@(private = "file")
d1_pause_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	l := &g_sched_list
	if !l.d1_arena_ok {
		_ = virtual.arena_init_growing(&l.d1_arena)
		l.d1_arena_ok = true
	}
	al := virtual.arena_allocator(&l.d1_arena)
	free_all(al)
	e := d1_pause_one(d1m_sock(), string(l.d1_id[:l.d1_id_len]), diri_data_dir(context.temp_allocator))
	l.d1_work_err = strings.clone(e, al)
}

@(private = "file")
d1_pause_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	sched_d1_pause_finish(&g_app, g_sched_list.d1_work_err)
}

// After 1.0 answered: on success Odin's copy turns on; otherwise the prompt says why and stays.
sched_d1_pause_finish :: proc(app: ^App_State, err: string) {
	l := &g_sched_list
	id := string(l.d1_id[:l.d1_id_len])
	if len(err) == 0 {
		sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
		if si := sched_ui_find(id); si >= 0 do g_sched_ui.list[si].paused = false
		l.d1_stage = .Closed
	} else {
		l.d1_stage = .Ask
		put(l.d1_err[:], &l.d1_err_len, fmt.tprintf("Diri 1.0 didn't pause it: %s.", err))
	}
	diri_os_request_render()
}

sched_d1_choose :: proc(app: ^App_State, pause_in_d1: bool) {
	l := &g_sched_list
	if l.d1_stage != .Ask do return
	id := string(l.d1_id[:l.d1_id_len])
	if !pause_in_d1 {
		// Both: Odin's copy turns on, 1.0 keeps its own.
		sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
		if si := sched_ui_find(id); si >= 0 do g_sched_ui.list[si].paused = false
		l.d1_stage = .Closed
		diri_os_request_render()
		return
	}
	l.d1_stage = .Working
	l.d1_err_len = 0
	when ODIN_TEST do return
	if g_d1m.fixture do return
	diri_os_dispatch_async_bg(d1_pause_work, d1_pause_done, nil)
	diri_os_request_render()
}

// ── Drawing ─────────────────────────────────────────────────────────────────

@(private = "file")
agent_words :: proc(model_id: string) -> string {
	spec := model_spec_by_id(model_id)
	name := ""
	switch spec.provider {
	case .Claude: name = "Claude Code"
	case .Codex:  name = "Codex"
	case .Gemini: name = "Gemini"
	case .Acp:
	}
	if len(name) == 0 || strings.has_prefix(spec.label, name) do return spec.label
	return fmt.tprintf("%s · %s", name, spec.label)
}

@(private = "file")
project_words :: proc(app: ^App_State, s: ^Sched_C) -> string {
	proj := ""
	if s.group_idx >= 0 && s.group_idx < app.group_count do proj = group_label(&app.groups[s.group_idx], app.locale)
	if len(proj) == 0 && len(s.cwd) > 0 {
		q := strings.trim_right(s.cwd, "/")
		if k := strings.last_index_byte(q, '/'); k >= 0 do proj = q[k + 1:]
	}
	if len(proj) == 0 do proj = "None"
	if len(s.host) > 0 do return fmt.tprintf("%s on %s", proj, s.host)
	return proj
}

@(private = "file")
cap_first :: proc(s: string) -> string {
	if len(s) == 0 || s[0] < 'a' || s[0] > 'z' do return s
	return fmt.tprintf("%c%s", s[0] - 32, s[1:])
}

@(private = "file")
last_run_words :: proc(s: ^Sched_C, now: i64) -> (string, bool) {
	if len(s.runs) == 0 do return "", false
	r0 := &s.runs[0]
	rb: [48]u8
	when_s := sched_mid_sentence(sched_run_when(rb[:], r0, now))
	switch r0.state {
	case .Running: return "Working", false
	case .Failed:  return fmt.tprintf("Failed %s", when_s), true
	case .Skipped: return fmt.tprintf("Skipped %s", when_s), false
	case .Missed:  return fmt.tprintf("Missed %s", when_s), false
	case .Done:
	}
	return fmt.tprintf("Ran %s", when_s), false
}

sched_list_draw :: proc(dl: ^Draw_List, app: ^App_State, x, y_in, w: f32, body: Rect, th: ^Theme, mx, my: f32, live_in: bool, now: i64) -> (y: f32, anim: bool) {
	l := &g_sched_list
	u := &g_sched_ui
	live := live_in && l.d1_stage == .Closed
	in_body := rect_contains(body, mx, my)
	y = y_in
	l.row_n = 0
	l.run_hit_n = 0
	for b in Sched_List_Btn do l.btn_r[b] = {}
	l.prompt_r = {}
	if l.sel >= len(u.list) do l.sel = len(u.list) - 1
	exp := sched_list_expanded_id()
	for &s, si in u.list {
		open := exp == s.id
		r := Rect{x - 12, y, w + 24, SCHED_LIST_ROW_H}
		sw := Rect{x + w - 34, y + (SCHED_LIST_ROW_H - 20) * 0.5, 34, 20}
		if l.row_n < len(l.row_r) {
			l.row_r[l.row_n] = r
			l.sw_r[l.row_n] = sw
			l.row_n += 1
		}
		sw_hov := live && in_body && rect_contains(sw, mx, my)
		hov := live && in_body && rect_contains(r, mx, my) && !sw_hov
		// One highlight: the keyboard row (stronger when it is the open one), or the hovered row.
		if l.sel == si do draw_rect(dl, r, open ? th.active_fill : th.hover_fill, 10)
		else if hov do draw_rect(dl, r, th.hover_fill, 10)
		tw := w - 34 - 16
		draw_text_ellipsized(dl, s.name, x, Rect{x, y + 8, tw, 20}, tw * 0.62, 13.5, s.paused ? th.text_muted : th.text, .Medium)
		nb: [48]u8
		sub := s.paused ? fmt.tprintf("%s · %s", s.label, sched_paused_words(&s)) : fmt.tprintf("%s · Next %s", s.label, sched_when_label(nb[:], s.next_due, now, SCHED_LOCAL_ZONE))
		if s.rule.kind == .Once && s.next_due <= 0 && !s.paused do sub = s.label
		draw_text_ellipsized(dl, sub, x, Rect{x, y + 29, tw, 18}, tw, 12, th.text_muted, .Regular)
		if last, failed := last_run_words(&s, now); len(last) > 0 {
			draw_text_right(dl, last, Rect{x, y + 8, tw, 20}, 0, 12, failed ? sbg_failed_color(th) : th.text_muted, .Regular)
		}
		draw_settings_switch(dl, sw, !s.paused, sw_hov, th)
		tip_hov(sw_hov, sw, s.paused ? "Turn on" : "Turn off", "", 120 + si)
		y += SCHED_LIST_ROW_H
		if open {
			a: bool
			y, a = sched_list_draw_open(dl, app, &s, x, y, w, body, th, mx, my, live, now)
			anim |= a
		}
		y += 4
	}
	return
}

@(private = "file")
sched_list_draw_open :: proc(dl: ^Draw_List, app: ^App_State, s: ^Sched_C, x, y_in, w: f32, body: Rect, th: ^Theme, mx, my: f32, live: bool, now: i64) -> (y: f32, anim: bool) {
	l := &g_sched_list
	in_body := rect_contains(body, mx, my)
	y = y_in + 10

	// The task. Three lines, then "Show all"; open, it scrolls past SCHED_PROMPT_MAX_H.
	lines: [256]Wrapped_Line
	n := wrap_text_lines(s.prompt, w, SCHED_PROMPT_PT, .Regular, lines[:])
	full_h := f32(max(n, 1)) * SCHED_PROMPT_LINE_H
	l.prompt_h = full_h
	box_h := full_h
	long := n > SCHED_PROMPT_LINES
	if long {
		pn := SCHED_PROMPT_LINES
		for pn > 1 && lines[pn - 1].start == lines[pn - 1].end do pn -= 1 // no blank last preview line
		box_h = l.prompt_open ? min(full_h, SCHED_PROMPT_MAX_H) : f32(pn) * SCHED_PROMPT_LINE_H
	}
	pr := Rect{x, y, w, box_h}
	l.prompt_r = pr
	if !l.prompt_open do l.prompt_scroll = 0
	l.prompt_scroll = clamp(l.prompt_scroll, 0, max(0, full_h - box_h))
	old := clip_push(dl, pr)
	for i in 0 ..< n {
		ly := y + f32(i) * SCHED_PROMPT_LINE_H - l.prompt_scroll
		if ly + SCHED_PROMPT_LINE_H < pr.y || ly > pr.y + pr.h do continue
		ln := lines[i]
		draw_text(dl, s.prompt[ln.start:ln.end], x, ly + SCHED_PROMPT_LINE_H * 0.5 + SCHED_PROMPT_PT * 0.35, SCHED_PROMPT_PT, th.text, .Regular)
	}
	if n == 0 do draw_text(dl, "No task", x, y + 14, SCHED_PROMPT_PT, th.text_muted, .Regular)
	dl.clip = old
	y += box_h
	if long {
		lbl := l.prompt_open ? "Show less" : "Show all"
		br := Rect{x - 6, y + 2, measure_text(lbl, 12.5, .Regular) + 12, 24}
		l.btn_r[.More] = br
		hov := live && in_body && rect_contains(br, mx, my)
		if hov do draw_rect(dl, br, th.hover_fill, 12)
		draw_text_centered_y(dl, lbl, br.x + 6, br, 12.5, hov ? th.text : th.text_secondary, .Regular)
		y += 28
	}
	y += 12

	// Where, who and when.
	key_w: f32 = 84
	kv :: proc(dl: ^Draw_List, k, v: string, x, y, w, key_w: f32, th: ^Theme) {
		draw_text_ellipsized(dl, k, x, Rect{x, y, key_w, 22}, key_w - 8, 12.5, th.text_muted, .Regular)
		draw_text_ellipsized(dl, v, x + key_w, Rect{x + key_w, y, w - key_w, 22}, w - key_w, 12.5, th.text_secondary, .Regular)
	}
	kv(dl, "Project", project_words(app, s), x, y, w, key_w, th)
	y += 22
	kv(dl, "Agent", agent_words(s.model_id), x, y, w, key_w, th)
	y += 22
	next := ""
	nb: [48]u8
	switch {
	case s.paused:       next = "Paused"
	case s.next_due > 0: next = cap_first(sched_when_label(nb[:], s.next_due, now, SCHED_LOCAL_ZONE))
	case:                next = "None"
	}
	kv(dl, "Next run", next, x, y, w, key_w, th)
	y += 26
	wake_lbl := "Wake the Mac for each run"
	wr := Rect{x - 4, y - 2, measure_text(wake_lbl, 12.5, .Regular) + 34, 26}
	l.btn_r[.Wake] = wr
	draw_ff_checkbox(dl, Rect{x, y + 3, 16, 16}, s.wake_mac, th)
	draw_text_centered_y(dl, wake_lbl, x + 24, Rect{x, y, w, 22}, 12.5, th.text_secondary, .Regular)
	if s.wake_mac && !(g_sched_ui.wake_helper && g_sched_ui.wake_ok) {
		lw := wr.w + 10
		msg := g_sched_ui.wake_helper ? "Couldn't set a wake time. Runs wait until the Mac wakes." : "Diri can't wake this Mac yet. Runs wait until it wakes."
		draw_text_ellipsized(dl, msg, x + lw, Rect{x, y, w, 22}, max(0, w - lw), 12, th.status_waiting, .Regular)
	}
	y += 34

	// The last runs. Odin's open their session; Diri 1.0's are history only.
	draw_text_ellipsized(dl, "Last runs", x, Rect{x, y, key_w, 28}, key_w - 8, 12.5, th.text_muted, .Regular)
	if len(s.runs) == 0 {
		draw_text_ellipsized(dl, "None yet", x + key_w, Rect{x + key_w, y, w - key_w, 28}, w - key_w, 12.5, th.text_secondary, .Regular)
		y += 28
	}
	rx := x + key_w
	for &r, ri in s.runs {
		if ri >= SCHED_LIST_RUNS do break
		row_h: f32 = 28
		rr := Rect{rx - 8, y, x + w - rx + 16, row_h}
		opens := len(r.tid) > 0
		open_w := measure_text("Open", 12.5, .Regular)
		hov := opens && live && in_body && rect_contains(rr, mx, my)
		if hov do draw_rect(dl, rr, th.hover_fill, 8)
		if opens && l.run_hit_n < len(l.run_hits) {
			l.run_hits[l.run_hit_n] = Sched_Run_Hit{r = rr, run = ri}
			l.run_hit_n += 1
		}
		mid := y + row_h * 0.5
		if r.state == .Running do anim |= draw_status_indicator(dl, .Working, rx - 14, mid, th, app.elapsed_sec, true, 0.8)
		wb: [48]u8
		draw_text_centered_y(dl, sched_run_when(wb[:], &r, now), rx, rr, 12.5, th.text_secondary, .Regular)
		tx := rx + 116
		sum := sched_run_summary(&r, now)
		scol := r.state == .Failed ? sbg_failed_color(th) : th.text_muted
		right := opens ? open_w + 16 : 0
		draw_text_ellipsized(dl, sum, tx, rr, max(0, x + w - tx - right), 12.5, scol, .Regular)
		if opens do draw_text_right(dl, "Open", rr, 8, 12.5, hov ? th.text : th.text_secondary, .Regular)
		y += row_h
	}
	y += 10

	// Actions, one quiet row.
	bx := x - 10
	if l.confirm_del {
		q := "Delete this schedule?"
		draw_text_centered_y(dl, q, x, Rect{x, y, w, 30}, 12.5, th.text_secondary, .Regular)
		bx = x + measure_text(q, 12.5, .Regular) + 8
		for b in ([2]Sched_List_Btn{.Delete_Yes, .Delete_No}) {
			lbl := b == .Delete_Yes ? "Delete" : "Cancel"
			bw := measure_text(lbl, 12.5, .Regular) + 24
			br := Rect{bx, y, bw, 30}
			l.btn_r[b] = br
			hov := live && in_body && rect_contains(br, mx, my)
			if b == .Delete_Yes {
				// The one destructive word, in the failed colour.
				if hov do draw_rect(dl, br, th.hover_fill, br.h * 0.5)
				draw_text_centered_y(dl, lbl, br.x + 12, br, 12.5, sbg_failed_color(th), .Regular)
			} else {
				draw_ff_button(dl, br, lbl, .Ghost, th, .Compact, hov, false, false)
			}
			bx += bw + 4
		}
	} else {
		for b in ([3]Sched_List_Btn{.Run_Now, .Edit, .Delete}) {
			lbl := b == .Run_Now ? "Run now" : (b == .Edit ? "Edit" : "Delete")
			bw := measure_text(lbl, 12.5, .Regular) + 24
			br := Rect{bx, y, bw, 30}
			l.btn_r[b] = br
			hov := live && in_body && rect_contains(br, mx, my)
			draw_ff_button(dl, br, lbl, .Ghost, th, .Compact, hov, false, false)
			bx += bw + 2
		}
	}
	y += 30 + 14
	draw_rect(dl, Rect{x, y - 1, w, 1}, th.border, 0)
	y += 4
	return
}

// The "still on in Diri 1.0" prompt, centred over the page.
sched_d1_prompt_draw :: proc(dl: ^Draw_List, sheet: Rect, th: ^Theme, mx, my: f32) {
	l := &g_sched_list
	l.d1_pause_r = {}
	l.d1_both_r = {}
	l.d1_cancel_r = {}
	if l.d1_stage == .Closed do return
	si := sched_ui_find(string(l.d1_id[:l.d1_id_len]))
	if si < 0 {
		l.d1_stage = .Closed
		return
	}
	s := &g_sched_ui.list[si]
	pad: f32 = 24
	sw := min(f32(440), sheet.w - 40)
	cw := sw - pad * 2
	body := "Turning it on here too runs each task twice. Pause it in Diri 1.0 to run it only here."
	if l.d1_stage == .Working do body = "Pausing it in Diri 1.0…"
	err := string(l.d1_err[:l.d1_err_len])
	lines: [16]Wrapped_Line
	bh := f32(max(1, wrap_text_lines(body, cw, 13.5, .Regular, lines[:]))) * 19
	eh: f32 = 0
	if len(err) > 0 do eh = f32(max(1, wrap_text_lines(err, cw, 12.5, .Regular, lines[:]))) * 18 + 8
	h := pad + 24 + 10 + bh + eh + 22 + 32 + pad
	sr := Rect{sheet.x + (sheet.w - sw) * 0.5, sheet.y + max(40, (sheet.h - h) * 0.4), sw, h}
	l.d1_sheet_r = sr
	draw_rect(dl, sheet, th.backdrop, 14)
	draw_surface(dl, sr, 5, 16.0, th, 3)
	old := clip_push(dl, sr)
	defer dl.clip = old
	x := sr.x + pad
	y := sr.y + pad
	draw_text_ellipsized(dl, fmt.tprintf("“%s” is still on in Diri 1.0", s.name), x, Rect{x, y, cw, 24}, cw, 15, th.text, .Medium)
	y += 34
	y += draw_text_wrapped(dl, body, x, y, cw, 13.5, 19, th.text_secondary, .Regular)
	if len(err) > 0 {
		y += 8
		y += draw_text_wrapped(dl, err, x, y, cw, 12.5, 18, sbg_failed_color(th), .Regular)
	}
	if l.d1_stage != .Ask do return
	by := sr.y + sr.h - pad - 32
	bx := sr.x + sr.w - pad
	{
		lbl := "Pause in Diri 1.0"
		bw := measure_text(lbl, 13, .Medium) + 32
		r := Rect{bx - bw, by, bw, 32}
		l.d1_pause_r = r
		draw_ff_button(dl, r, lbl, .Primary, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := "Turn on in both"
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 32}
		l.d1_both_r = r
		draw_ff_button(dl, r, lbl, .Outline, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := "Cancel"
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 32}
		l.d1_cancel_r = r
		draw_ff_button(dl, r, lbl, .Ghost, th, .Compact, rect_contains(r, mx, my), false, false)
	}
}

// ── Events ──────────────────────────────────────────────────────────────────

// Keeps the keyboard row on screen after an arrow key.
@(private = "file")
reveal_sel :: proc() {
	l := &g_sched_list
	u := &g_sched_ui
	if l.sel < 0 || l.sel >= l.row_n do return
	r := l.row_r[l.sel]
	top := u.sheet_r.y + 60
	bot := u.sheet_r.y + u.sheet_r.h - 20
	if r.y < top do u.scroll = max(0, u.scroll - (top - r.y))
	else if r.y + r.h > bot do u.scroll += r.y + r.h - bot
}

// The List page's events (schedules_ui.odin calls this while the List page is up). True = handled.
sched_list_event :: proc(app: ^App_State, ev: Event) -> bool {
	l := &g_sched_list
	u := &g_sched_ui
	if l.d1_stage != .Closed {
		#partial switch ev.kind {
		case .Key_Down:
			if ev.key == .Escape && l.d1_stage == .Ask do l.d1_stage = .Closed
			if ev.key == .Enter && l.d1_stage == .Ask do sched_d1_choose(app, true)
			return true
		case .Mouse_Down:
			switch {
			case rect_contains(l.d1_pause_r, ev.x, ev.y):  sched_d1_choose(app, true)
			case rect_contains(l.d1_both_r, ev.x, ev.y):   sched_d1_choose(app, false)
			case rect_contains(l.d1_cancel_r, ev.x, ev.y): l.d1_stage = .Closed
			case !rect_contains(l.d1_sheet_r, ev.x, ev.y): if l.d1_stage == .Ask do l.d1_stage = .Closed
			}
			diri_os_request_render()
			return true
		case .Text, .Scroll:
			return true
		}
		return false
	}
	n := len(u.list)
	#partial switch ev.kind {
	case .Key_Down:
		if ev.mods & MOD_CMD != 0 || n == 0 do return false
		#partial switch ev.key {
		case .Down:
			l.sel = l.sel < 0 ? 0 : min(n - 1, l.sel + 1)
			reveal_sel()
		case .Up:
			l.sel = l.sel < 0 ? 0 : max(0, l.sel - 1)
			reveal_sel()
		case .Space:
			if l.sel >= 0 && l.sel < n do sched_list_toggle(app, l.sel)
		case .Enter:
			if l.sel >= 0 && l.sel < n do sched_list_toggle_expand(u.list[l.sel].id)
		case:
			return false
		}
		diri_os_request_render()
		return true
	case .Scroll:
		if l.prompt_open && l.prompt_h > l.prompt_r.h && rect_contains(l.prompt_r, ev.x, ev.y) {
			l.prompt_scroll = clamp(l.prompt_scroll - ev.dy, 0, l.prompt_h - l.prompt_r.h)
			return true
		}
		return false
	case .Mouse_Down:
		ei := sched_ui_find(sched_list_expanded_id())
		if ei >= 0 {
			s := &u.list[ei]
			for b in Sched_List_Btn {
				if l.btn_r[b].w <= 0 || !rect_contains(l.btn_r[b], ev.x, ev.y) do continue
				if b != .Delete do l.confirm_del = false
				switch b {
				case .Run_Now:    sched_send_simple(app, "sched_run_now", s.id)
				case .Edit:       sched_edit_in_composer(app, s)
				case .Delete:     l.confirm_del = true
				case .Delete_No:
				case .Delete_Yes:
					sched_send_simple(app, "sched_delete", s.id)
					l.exp_id_len = 0
				case .More:
					l.prompt_open = !l.prompt_open
					l.prompt_scroll = 0
				case .Wake:       sched_send_simple(app, "sched_set", s.id, s.wake_mac ? `,"wake_mac":false` : `,"wake_mac":true`)
				}
				diri_os_request_render()
				return true
			}
			for k in 0 ..< l.run_hit_n {
				if rect_contains(l.run_hits[k].r, ev.x, ev.y) {
					sched_open_run(app, ei, l.run_hits[k].run)
					return true
				}
			}
		}
		for k in 0 ..< min(l.row_n, n) {
			if rect_contains(l.sw_r[k], ev.x, ev.y) {
				l.sel = k
				sched_list_toggle(app, k)
				return true
			}
			if rect_contains(l.row_r[k], ev.x, ev.y) {
				l.sel = k
				sched_list_toggle_expand(u.list[k].id)
				return true
			}
		}
		return false
	}
	return false
}
