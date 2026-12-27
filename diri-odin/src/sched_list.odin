package diri

import "core:fmt"
import "core:slice"
import "core:strings"

// The Scheduled page's list (sched_page.odin shows it): one grouped surface for the schedules that
// are on, next run first, and one for the paused ones. A row opens that schedule's own page; its
// switch turns it on and off.
//
// Keyboard: up/down move, Space flips the switch, Return opens the schedule.

SCHED_ROW_H     :: f32(60)
SCHED_SECTION_H :: f32(30)
SCHED_GAP       :: f32(26)

Sched_List_State :: struct {
	sel:             int,  // the row the arrow keys are on, counted down the page
	keys:            bool, // and whether they moved last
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
		sched_d1_ask(s.id) // diri1_sched_ask.odin
	}
	diri_os_request_render()
}

// ── Drawing ─────────────────────────────────────────────────────────────────

sched_list_draw :: proc(dl: ^Draw_List, app: ^App_State, x, y0, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live: bool, now: i64, dt: f32) -> (h: f32, anim: bool) {
	u, l := &g_sched_ui, &g_sched_list
	loc := app.locale
	if !u.loaded do return
	if len(u.list) == 0 {
		n := len(SCHED_TEMPLATES)
		l.sel = clamp(l.sel, 0, n - 1)
		top := y0 + SCHED_SECTION_H
		h = SCHED_SECTION_H + f32(n) * SCHED_ROW_H
		draw_text_ellipsized(dl, sched_tr(loc, .Templates), x + 2, Rect{x, y0, w, 20}, w, 12.5, th.text_secondary, .Regular)
		ff_card(dl, Rect{x, top, w, f32(n) * SCHED_ROW_H}, th)

		hot := -1
		if l.keys do hot = l.sel
		else if live && rect_contains(vp, mx, my) {
			for k in 0 ..< n do if rect_contains(Rect{x, top + f32(k) * SCHED_ROW_H, w, SCHED_ROW_H - 1}, mx, my) do hot = k
		}
		fh := sched_hover_frame(Rect{x, hot >= 0 ? SCHED_SECTION_H + f32(hot) * SCHED_ROW_H : 0, w, SCHED_ROW_H}, hot >= 0, y0, dt, &anim)
		draw_fluid_hover(dl, &fh, th.hover_fill, FF_CARD_RADIUS - 4)

		wide := w >= 500
		for tpl, k in SCHED_TEMPLATES {
			r := Rect{x, top + f32(k) * SCHED_ROW_H, w, SCHED_ROW_H}
			if r.y > vp.y + vp.h || r.y + r.h < vp.y do continue
			sched_hit(.Template, r, k)
			if k > 0 do ff_card_divider(dl, r, r.y, &fh, th)

			chev_x := r.x + r.w - FF_CARD_PAD - 4
			draw_ui_icon(dl, .Chevron_Right, chev_x, r.y + r.h * 0.5, 12, k == hot ? th.text : th.text_muted)

			tx := r.x + FF_CARD_PAD
			rx := chev_x - 16
			right := sched_rule_words(tpl.rule, now, SCHED_LOCAL_ZONE, loc)
			sub := len(tpl.gate_script) > 0 ? fmt.tprintf("%s · %s", tpl.summary, sched_tr(loc, .Gate_Script)) : tpl.summary
			sub_w := rx - tx - 6
			if wide && len(right) > 0 {
				rw := min(measure_text(right, 12.5, .Regular), (rx - tx) * 0.45)
				draw_text_ellipsized(dl, right, rx - rw, r, rw + 1, 12.5, th.text_secondary, .Regular)
				sub_w -= rw + 10
				rx -= rw + 10
			}
			tw := max(0, rx - tx - 6)
			draw_text_ellipsized(dl, tpl.name, tx, Rect{tx, r.y + 11, tw, 20}, tw, 13.5, th.text, .Medium)
			sub_w = max(0, wide ? min(sub_w, tw) : sub_w)
			draw_text_ellipsized(dl, sub, tx, Rect{tx, r.y + 31, sub_w, 18}, sub_w, 12.5, th.text_muted, .Regular)
		}
		return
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

		sw := Rect{r.x + r.w - FF_CARD_PAD - skin_switch_w(), r.y + (r.h - 20) * 0.5, skin_switch_w(), 20}
		sw_hov := live && rect_contains(vp, mx, my) && rect_contains(sw, mx, my)
		draw_settings_switch(dl, sw, !s.paused, sw_hov, th)
		tip_hov(sw_hov, sw, sched_tr(loc, s.paused ? .Turn_On : .Turn_Off), "", 120 + si)
		sched_hit(.Switch, rect_inset(sw, -7), si)

		last, failed := sched_last_run_words(s, now, loc)
		gate_skip := len(s.runs) > 0 && s.runs[0].state == .Skipped && s.runs[0].gate_skipped
		right := ""
		switch {
		case len(s.runs) > 0 && s.runs[0].state == .Running: right = last
		case !s.paused && gate_skip: right = last
		case !s.paused: right = sched_cap(sched_when_words(s.next_due, now, SCHED_LOCAL_ZONE, loc))
		case len(s.note) > 0: right = sched_note_words(s, loc)
		case: right = last
		}
		sub := sched_rule_words(s.rule, now, SCHED_LOCAL_ZONE, loc)
		if !s.paused && gate_skip {
			if next_s := sched_when_words(s.next_due, now, SCHED_LOCAL_ZONE, loc); len(next_s) > 0 {
				sub = fmt.tprintf("%s · %s", sub, sched_trf(loc, .Next_Is, next_s))
			}
		} else if len(s.gate_script) > 0 {
			sub = fmt.tprintf("%s · %s", sub, sched_tr(loc, .Gate_Script))
		}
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
	if n == 0 {
		tn := len(SCHED_TEMPLATES)
		#partial switch key {
		case .Down: l.sel = l.keys ? min(tn - 1, l.sel + 1) : 0
		case .Up:   l.sel = l.keys ? max(0, l.sel - 1) : tn - 1
		case .Home: l.sel = 0
		case .End:  l.sel = tn - 1
		case .Enter:
			if l.keys do sched_ed_begin_template(app, l.sel)
			return true
		case: return false
		}
		l.keys = true
		return true
	}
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
