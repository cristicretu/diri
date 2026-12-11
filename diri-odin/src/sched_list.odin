package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

// The Scheduled page's list (sched_page.odin shows it): one grouped surface for the schedules that
// are on, next run first, and one for the paused ones. A row opens that schedule's own page; its
// switch turns it on and off.
//
// Keyboard: up/down move, Space flips the switch, Return opens the schedule.
//
// A schedule imported from Diri 1.0 that 1.0 still runs is paused here ("Waiting for Diri 1.0 to
// close"); the daemon turns it on once 1.0 has closed (diri1_takeover.odin). Turning it on sooner
// first says so, and offers to pause it in 1.0 (one schedule, through 1.0's socket:
// d1_pause_one) or to run it in both.

SCHED_ROW_H     :: f32(60)
SCHED_SECTION_H :: f32(30)
SCHED_GAP       :: f32(26)

Sched_D1_Stage :: enum u8 {
	Closed,
	Ask,
	Working,
}

Sched_List_State :: struct {
	sel:             int,  // the row the arrow keys are on, counted down the page
	keys:            bool, // and whether they moved last
	// "Still on in Diri 1.0" prompt
	d1_stage:        Sched_D1_Stage,
	d1_id:           [64]u8,
	d1_id_len:       int,
	d1_err:          [256]u8,
	d1_err_len:      int,
	d1_sheet_r:      Rect,
	d1_pause_r:      Rect,
	d1_both_r:       Rect,
	d1_cancel_r:     Rect,
	d1_work_err:     string, // set off the main thread, read in the done callback
	d1_arena:        virtual.Arena,
	d1_arena_ok:     bool,
	// Tests: the last line sent to the daemon, how many there were, and whether one is listening
	test_sent:       [32768]u8,
	test_sent_len:   int,
	test_sent_count: int,
	test_accept:     bool,
}

g_sched_list: Sched_List_State

// Indices into g_sched_ui.list in the order the page shows them; the first `active` are on.
sched_list_order :: proc() -> (order: []int, active: int) {
	list := g_sched_ui.list
	order = make([]int, len(list), context.temp_allocator)
	for &s, i in list do if !s.paused {order[active] = i; active += 1}
	n := active
	for &s, i in list do if s.paused {order[n] = i; n += 1}
	slice.stable_sort_by(order[:active], proc(a, b: int) -> bool {
		x, y := g_sched_ui.list[a].next_due, g_sched_ui.list[b].next_due
		if x <= 0 do return false // nothing left to run goes last
		return y <= 0 || x < y
	})
	return
}

// Top of row `k`, from the top of the list.
@(private = "file")
row_y :: proc(k, active: int) -> f32 {
	y := SCHED_SECTION_H
	if k < active || active == 0 do return y + f32(k) * SCHED_ROW_H
	return y + f32(k) * SCHED_ROW_H + SCHED_GAP + SCHED_SECTION_H
}

// What flipping a row's switch does: a line for the daemon, or (turning on a schedule Diri 1.0
// still runs) the question first.
Sched_Toggle :: enum u8 {
	Send,
	Ask_D1,
}

sched_toggle_plan :: proc(s: ^Sched_C, allocator := context.temp_allocator) -> (Sched_Toggle, string) {
	if s.paused && d1_note_waiting(s.note) do return .Ask_D1, ""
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
		if !sched_client_send(app, line) do break
		s.paused = !s.paused // at once; the next sched_state confirms
		s.next_due = s.paused ? 0 : sched_next_after(s.rule, diri_now_unix(), SCHED_LOCAL_ZONE)
	case .Ask_D1:
		l := &g_sched_list
		l.d1_stage = .Ask
		l.d1_id_len = set_buf(l.d1_id[:], s.id)
		l.d1_err_len = 0
	}
	diri_os_request_render()
}

// ── Diri 1.0: pause just this one ───────────────────────────────────────────

// Pauses the Diri 1.0 schedule that Odin's `odin_id` was imported from, through 1.0's socket.
// "" on success.
d1_pause_one :: proc(sock, odin_id: string) -> string {
	list, err := d1_rpc_list(sock, context.temp_allocator)
	if len(err) > 0 do return err
	for &s in list {
		if d1_odin_id(s.id) != odin_id do continue
		if s.enabled {
			if e := d1_rpc_set_enabled(sock, &s, false); len(e) > 0 do return e
		}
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
	e := d1_pause_one(d1m_sock(), string(l.d1_id[:l.d1_id_len]))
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
		_ = sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
		if si := sched_ui_find(id); si >= 0 do g_sched_ui.list[si].paused = false
		l.d1_stage = .Closed
	} else {
		l.d1_stage = .Ask
		l.d1_err_len = set_buf(l.d1_err[:], fmt.tprintf(D1_ASK[app.locale][.Error], err))
	}
	diri_os_request_render()
}

sched_d1_choose :: proc(app: ^App_State, pause_in_d1: bool) {
	l := &g_sched_list
	if l.d1_stage != .Ask do return
	id := string(l.d1_id[:l.d1_id_len])
	if !pause_in_d1 {
		// Both: Odin's copy turns on, 1.0 keeps its own.
		_ = sched_client_send(app, d1_set_line(id, false, "", context.temp_allocator))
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

sched_list_draw :: proc(dl: ^Draw_List, app: ^App_State, x, y0, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, now: i64, dt: f32) -> (h: f32, anim: bool) {
	u, l := &g_sched_ui, &g_sched_list
	loc := app.locale
	if !u.loaded do return
	if len(u.list) == 0 {
		draw_text_ellipsized(dl, sched_tr(loc, .Empty), x, Rect{x, y0, w, 24}, w, 13.5, th.text_secondary, .Regular)
		return 24, false
	}
	order, active := sched_list_order()
	n := len(order)
	l.sel = clamp(l.sel, 0, n - 1)
	h = row_y(n - 1, active) + SCHED_ROW_H

	// Where the highlight is: the keyboard's row, or the one under the pointer.
	hot := -1
	if l.keys do hot = l.sel
	else if live && rect_contains(vp, mx, my) {
		for k in 0 ..< n do if rect_contains(Rect{x, y0 + row_y(k, active), w, SCHED_ROW_H - 1}, mx, my) do hot = k
	}
	fh := sched_hover_frame(Rect{x, hot >= 0 ? row_y(hot, active) : 0, w, SCHED_ROW_H}, hot >= 0, y0, dt, &anim)

	cards := [2][2]int{{0, active}, {active, n}}
	for c, ci in cards {
		if c[0] == c[1] do continue
		top := y0 + row_y(c[0], active)
		draw_text_ellipsized(dl, sched_tr(loc, ci == 0 ? .Active : .Paused), x + 2, Rect{x, top - SCHED_SECTION_H, w, 20}, w, 12.5, th.text_secondary, .Regular)
		ff_card(dl, Rect{x, top, w, f32(c[1] - c[0]) * SCHED_ROW_H}, th)
	}
	draw_fluid_hover(dl, &fh, th.hover_fill, FF_CARD_RADIUS - 4)

	wide := w >= 500
	for k in 0 ..< n {
		r := Rect{x, y0 + row_y(k, active), w, SCHED_ROW_H}
		if r.y > vp.y + vp.h || r.y + r.h < vp.y do continue
		si := order[k]
		s := &u.list[si]
		sched_hit(.Row, r, si)
		if k != 0 && k != active do ff_card_divider(dl, r, r.y, &fh, th)

		sw := Rect{r.x + r.w - FF_CARD_PAD - 34, r.y + (r.h - 20) * 0.5, 34, 20}
		sw_hov := live && rect_contains(vp, mx, my) && rect_contains(sw, mx, my)
		draw_settings_switch(dl, sw, !s.paused, sw_hov, th)
		tip_hov(sw_hov, sw, sched_tr(loc, s.paused ? .Turn_On : .Turn_Off), "", 120 + si)
		sched_hit(.Switch, rect_inset(sw, -7), si)

		last, failed := sched_last_run_words(s, now, loc)
		right := ""
		switch {
		case len(s.runs) > 0 && s.runs[0].state == .Running: right = last
		case !s.paused: right = sched_cap(sched_when_words(s.next_due, now, SCHED_LOCAL_ZONE, loc))
		case len(s.note) > 0: right = sched_note_words(s, loc)
		case: right = last
		}
		sub := sched_rule_words(s.rule, now, SCHED_LOCAL_ZONE, loc)
		tx := r.x + FF_CARD_PAD
		rx := sw.x - 16
		sub_w := rx - tx - 6 // the whole second line, unless the time shares it
		if len(right) > 0 {
			rw := min(measure_text(right, 12.5, .Regular), (rx - tx) * 0.5)
			rr := wide ? r : Rect{r.x, r.y + 31, r.w, 18} // a narrow pane keeps the first line for the name
			draw_text_ellipsized(dl, right, rx - rw, rr, rw + 1, 12.5, th.text_secondary, .Regular)
			sub_w -= rw + 10
			if wide do rx -= rw + 10
		}
		if failed {
			ir := Rect{rx - 14, wide ? r.y + (r.h - 14) * 0.5 : r.y + 14, 14, 14}
			draw_ui_icon(dl, .Alert_Circle, ir.x + 7, ir.y + 7, 14, sbg_failed_color(th))
			err := s.runs[0].err
			tip(rect_inset(ir, -5), len(err) > 0 && len(err) < 120 ? err : sched_tr(loc, .Last_Failed), "", 400 + si, !live)
			rx = ir.x - 8
		}
		tw := max(0, rx - tx - 6)
		draw_text_ellipsized(dl, s.name, tx, Rect{tx, r.y + 11, tw, 20}, tw, 13.5, s.paused ? th.text_secondary : th.text, .Medium)
		sub_w = max(0, wide ? min(sub_w, tw) : sub_w)
		draw_text_ellipsized(dl, sub, tx, Rect{tx, r.y + 31, sub_w, 18}, sub_w, 12.5, th.text_muted, .Regular)
	}
	return
}

// ── Keyboard ────────────────────────────────────────────────────────────────

sched_list_key :: proc(app: ^App_State, key: Key_Code) -> bool {
	l, u := &g_sched_list, &g_sched_ui
	order, active := sched_list_order()
	n := len(order)
	if n == 0 do return false
	#partial switch key {
	case .Down: l.sel = l.keys ? min(n - 1, l.sel + 1) : 0
	case .Up:   l.sel = l.keys ? max(0, l.sel - 1) : n - 1
	case .Home: l.sel = 0
	case .End:  l.sel = n - 1
	case .Space:
		if !l.keys do return true
		id := strings.clone(u.list[order[l.sel]].id, context.temp_allocator)
		sched_list_toggle(app, order[l.sel])
		order, active = sched_list_order()
		for si, k in order do if u.list[si].id == id do l.sel = k // it moved to the other section
	case .Enter:
		if l.keys do sched_page_open(app, .Detail, u.list[order[l.sel]].id)
		return true
	case: return false
	}
	l.keys = true
	y := row_y(l.sel, active)
	u.sa.offset = clamp(u.sa.offset, y + SCHED_ROW_H + 24 - u.view_r.h, max(0, y - SCHED_SECTION_H))
	return true
}

// ── The Diri 1.0 question ───────────────────────────────────────────────────

D1_Ask_Str :: enum u8 {
	Title, // %s
	Body,
	Working,
	Pause,
	Both,
	Error, // %s
}

D1_ASK := [Locale][D1_Ask_Str]string {
	.EN = {
		.Title = "“%s” is still on in Diri 1.0",
		.Body = "Turning it on here too runs each task twice. Pause it in Diri 1.0 to run it only here.",
		.Working = "Pausing it in Diri 1.0…", .Pause = "Pause in Diri 1.0", .Both = "Turn on in both",
		.Error = "Diri 1.0 didn't pause it: %s.",
	},
	.ES = {
		.Title = "“%s” sigue activa en Diri 1.0",
		.Body = "Si también la activas aquí, cada tarea se ejecuta dos veces. Ponla en pausa en Diri 1.0 para ejecutarla solo aquí.",
		.Working = "Poniéndola en pausa en Diri 1.0…", .Pause = "Pausar en Diri 1.0", .Both = "Activar en ambas",
		.Error = "Diri 1.0 no la puso en pausa: %s.",
	},
	.ZH = {
		.Title = "“%s”在 Diri 1.0 中仍处于启用状态",
		.Body = "在这里也启用会让每个任务运行两次。在 Diri 1.0 中暂停它，即可只在这里运行。",
		.Working = "正在 Diri 1.0 中暂停…", .Pause = "在 Diri 1.0 中暂停", .Both = "两边都启用",
		.Error = "Diri 1.0 未能暂停：%s。",
	},
}

// The "still on in Diri 1.0" prompt, centred over the page.
sched_d1_prompt_draw :: proc(dl: ^Draw_List, sheet: Rect, loc: Locale, th: ^Theme, mx, my: f32) {
	l := &g_sched_list
	w := &D1_ASK[loc]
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
	body := w[.Body]
	if l.d1_stage == .Working do body = w[.Working]
	err := string(l.d1_err[:l.d1_err_len])
	lines: [16]Wrapped_Line
	bh := f32(max(1, wrap_text_lines(body, cw, 13.5, .Regular, lines[:]))) * 19
	eh: f32 = 0
	if len(err) > 0 do eh = f32(max(1, wrap_text_lines(err, cw, 12.5, .Regular, lines[:]))) * 18 + 8
	h := pad + 24 + 10 + bh + eh + 22 + 32 + pad
	sr := Rect{sheet.x + (sheet.w - sw) * 0.5, sheet.y + max(40, (sheet.h - h) * 0.4), sw, h}
	l.d1_sheet_r = sr
	draw_rect(dl, sheet, th.backdrop, chrome_mac() ? 14 : 0)
	draw_surface(dl, sr, 5, 16.0, th, 3)
	old := clip_push(dl, sr)
	defer dl.clip = old
	x := sr.x + pad
	y := sr.y + pad
	draw_text_ellipsized(dl, fmt.tprintf(w[.Title], s.name), x, Rect{x, y, cw, 24}, cw, 15, th.text, .Medium)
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
		lbl := w[.Pause]
		bw := measure_text(lbl, 13, .Medium) + 32
		r := Rect{bx - bw, by, bw, 32}
		l.d1_pause_r = r
		draw_ff_button(dl, r, lbl, .Primary, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := w[.Both]
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 32}
		l.d1_both_r = r
		draw_ff_button(dl, r, lbl, .Outline, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= bw + 8
	}
	{
		lbl := sched_tr(loc, .Cancel)
		bw := measure_text(lbl, 13, .Regular) + 28
		r := Rect{bx - bw, by, bw, 32}
		l.d1_cancel_r = r
		draw_ff_button(dl, r, lbl, .Ghost, th, .Compact, rect_contains(r, mx, my), false, false)
	}
}

sched_d1_event :: proc(app: ^App_State, ev: Event) -> bool {
	l := &g_sched_list
	if l.d1_stage == .Closed do return false
	#partial switch ev.kind {
	case .Key_Down:
		if ev.mods & MOD_CMD != 0 do return false
		if ev.key == .Escape && l.d1_stage == .Ask do l.d1_stage = .Closed
		if ev.key == .Enter && l.d1_stage == .Ask do sched_d1_choose(app, true)
		return true
	case .Mouse_Down:
		if !rect_contains(g_sched_ui.sheet_r, ev.x, ev.y) do return false
		switch {
		case rect_contains(l.d1_pause_r, ev.x, ev.y):  sched_d1_choose(app, true)
		case rect_contains(l.d1_both_r, ev.x, ev.y):   sched_d1_choose(app, false)
		case rect_contains(l.d1_cancel_r, ev.x, ev.y): l.d1_stage = .Closed
		case !rect_contains(l.d1_sheet_r, ev.x, ev.y): if l.d1_stage == .Ask do l.d1_stage = .Closed
		}
		return true
	case .Text, .IME_Marked, .Scroll:
		return true
	}
	return false
}
