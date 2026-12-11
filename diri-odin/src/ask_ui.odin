package diri

// Card for a question the agent is waiting on (ask_user.odin), docked above the composer like
// T3 Code's ComposerPendingUserInputPanel: header + n/m count + dismiss, the question, the options
// (radio for one answer, checkbox for several) with 1-9 shortcuts. A single-select click picks and
// moves on after 200 ms; multi-select uses Next / Submit. Text typed in the composer while the card
// is up is the free-text answer to the current question. Esc dismisses. Answered questions stay in
// the thread as compact rows under the reply that asked them (ask_answered_rows).
//
// Digits and Space reach the app only as Text events: every platform layer (platform_macos.m
// keyDown:, plat_linux.c key_press, plat_win32.c key_down) sends printable keys without a modifier
// as text, never as Key_Down. So the shortcuts are read from the text, before it would land in the
// composer (ask_ui_handle_text), and only while the composer is empty; the badges show only then.

import "core:fmt"
import "core:strings"
import "core:testing"

ASK_UI_ADVANCE_DELAY :: f32(0.2) // T3: auto-advance after a single-select pick

Ask_UI :: struct {
	key_buf:    [160]u8, // thread id + request id the state belongs to
	key_len:    int,
	q_index:    int,
	selected:   [ASK_MAX_QUESTIONS]u32, // option bitmask per question
	custom:     [ASK_MAX_QUESTIONS]string, // free-text answer per question (heap)
	highlight:  int, // keyboard row, -1 = none
	advance_at: f32, // elapsed_sec deadline of a pending auto-advance; 0 = none
	sent:       bool,
	// Last frame's hit rects.
	card_r:     Rect,
	opt_r:      [ASK_MAX_OPTIONS]Rect,
	opt_n:      int,
	dismiss_r:  Rect,
	back_r:     Rect,
	next_r:     Rect,
}

g_ask_ui: Ask_UI

@(private = "file")
ask_ui_reset :: proc(u: ^Ask_UI) {
	for &c in u.custom {
		delete(c)
		c = ""
	}
	u.q_index = 0
	u.selected = {}
	u.highlight = -1
	u.advance_at = 0
	u.sent = false
}

// Binds the UI state to the thread's current request; a new request starts fresh.
ask_ui_bind :: proc(u: ^Ask_UI, thread_id: string, p: ^Pending_Ask) {
	kb: [160]u8
	k := fmt.bprintf(kb[:], "%s|%s", thread_id, p.id)
	if k == string(u.key_buf[:u.key_len]) do return
	ask_ui_reset(u)
	n := copy(u.key_buf[:], k)
	u.key_len = n
}

// The active chat's open question, if the card should show.
ask_ui_pending :: proc(app: ^App_State) -> (^Store_Thread, ^Pending_Ask) {
	live := app_active_store_thread(app)
	if live == nil || !pending_ask_active(&live.pending_ask) do return nil, nil
	ask_ui_bind(&g_ask_ui, live.id, &live.pending_ask)
	if g_ask_ui.sent do return nil, nil
	return live, &live.pending_ask
}

ask_ui_answer_for :: proc(u: ^Ask_UI, q: ^Agent_Question, qi: int, allocator := context.temp_allocator) -> string {
	if qi < len(u.custom) && len(strings.trim_space(u.custom[qi])) > 0 do return strings.trim_space(u.custom[qi])
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	mask := qi < len(u.selected) ? u.selected[qi] : 0
	for &o, oi in q.options {
		if oi >= 32 || mask & (1 << u32(oi)) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, o.label)
	}
	return strings.to_string(sb)
}

daemon_client_ask_answer :: proc(c: ^Daemon_Client, thread_id, id: string, answers: []string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"ask_answer","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"answers":[`)
	for a, i in answers {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, a)
	}
	strings.write_string(&sb, `]}`)
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_ask_dismiss :: proc(c: ^Daemon_Client, thread_id, id: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"ask_dismiss","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

@(private = "file")
ask_ui_submit :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) {
	u := &g_ask_ui
	answers := make([]string, len(p.questions), context.temp_allocator)
	for &q, qi in p.questions do answers[qi] = ask_ui_answer_for(u, &q, qi)
	u.advance_at = 0
	// Hidden only once the answer is on its way: offline, the card stays to be answered again.
	if app.client.connected && daemon_client_ask_answer(&app.client, live.id, p.id, answers) do u.sent = true
}

// Next question, or submit after the last one. Needs an answer for the current question.
ask_ui_advance :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) -> bool {
	u := &g_ask_ui
	u.advance_at = 0
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	if len(ask_ui_answer_for(u, &p.questions[qi], qi)) == 0 do return false
	if qi < len(p.questions) - 1 {
		u.q_index = qi + 1
		u.highlight = -1
		return true
	}
	ask_ui_submit(app, live, p)
	return true
}

ask_ui_pick :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, oi: int) {
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	if oi < 0 || oi >= len(q.options) || oi >= 32 do return
	delete(u.custom[qi])
	u.custom[qi] = ""
	u.highlight = oi
	if q.multi_select {
		u.selected[qi] ~= 1 << u32(oi)
		return
	}
	u.selected[qi] = 1 << u32(oi)
	u.advance_at = app.elapsed_sec + ASK_UI_ADVANCE_DELAY
}

ask_ui_dismiss :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) {
	if app.client.connected && daemon_client_ask_dismiss(&app.client, live.id, p.id) do g_ask_ui.sent = true
}

// Runs a due auto-advance. Returns true while one is pending (keep frames coming).
ask_ui_tick :: proc(app: ^App_State) -> bool {
	u := &g_ask_ui
	if u.advance_at <= 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil {
		u.advance_at = 0
		return false
	}
	if app.elapsed_sec >= u.advance_at do _ = ask_ui_advance(app, live, p)
	return u.advance_at > 0
}

// Composer submit while a question is open: the text answers the current question.
ask_ui_intercept_submit :: proc(app: ^App_State, text: string) -> bool {
	if approval_ui_intercept_submit(app, text) do return true // approvals_ui.odin
	live, p := ask_ui_pending(app)
	if p == nil do return false
	tr_txt := strings.trim_space(text)
	if len(tr_txt) == 0 do return true
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	delete(u.custom[qi])
	u.custom[qi] = strings.clone(tr_txt)
	u.selected[qi] = 0
	field_clear(&app.composer_field)
	_ = ask_ui_advance(app, live, p)
	return true
}

ask_ui_placeholder :: proc(app: ^App_State) -> (string, bool) {
	if aph, ok := approval_ui_placeholder(app); ok do return aph, true // approvals_ui.odin
	_, p := ask_ui_pending(app)
	if p == nil do return "", false
	return tr(app.locale, .Ask_Own_Answer), true
}

// Keys for the card while the composer is empty: Up/Down move, Enter confirms, Esc dismisses.
// With text in the composer only Esc belongs to the card. Digits and Space: ask_ui_handle_text.
ask_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if approval_ui_handle_key(app, ev) do return true // approvals_ui.odin: the card nearest the composer answers first
	if app.beh.overlay_count > 0 || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil do return false
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	empty := app.composer_field.len == 0
	#partial switch ev.key {
	case .Escape:
		ask_ui_dismiss(app, live, p)
		return true
	case .Up, .Down:
		if !empty || len(q.options) == 0 do return false
		n := min(len(q.options), ASK_MAX_OPTIONS)
		if u.highlight < 0 {
			u.highlight = ev.key == .Down ? 0 : n - 1
		} else {
			u.highlight = (u.highlight + (ev.key == .Down ? 1 : n - 1)) % n
		}
		return true
	case .Enter:
		if !empty || (ev.mods & MOD_SHIFT) != 0 do return false
		if q.multi_select {
			if len(ask_ui_answer_for(u, q, qi)) == 0 && u.highlight >= 0 {
				ask_ui_pick(app, live, p, u.highlight)
			} else {
				_ = ask_ui_advance(app, live, p)
			}
		} else if u.highlight >= 0 {
			ask_ui_pick(app, live, p, u.highlight)
			_ = ask_ui_advance(app, live, p)
		} else {
			_ = ask_ui_advance(app, live, p)
		}
		return true
	}
	return false
}

// Typed text while the card is up and the composer is empty: a digit shown on an option picks it
// (single choice answers, multiple choice toggles), Space picks the highlighted row. Anything else,
// and every key once the composer has text, stays text. Called where text would reach the composer.
ask_ui_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind != .Text || ev.text_len != 1 || app.beh.overlay_count > 0 || app.composer_field.len > 0 do return false
	if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil do return false
	return ask_ui_key_char(app, live, p, ev.text[0])
}

ask_ui_key_char :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask, c: u8) -> bool {
	u := &g_ask_ui
	q := &p.questions[clamp(u.q_index, 0, len(p.questions) - 1)]
	switch c {
	case '1' ..= '9':
		oi := int(c - '1')
		if oi >= len(q.options) || oi >= ASK_MAX_OPTIONS do return false // no badge, so it is text
		ask_ui_pick(app, live, p, oi)
		return true
	case ' ':
		if u.highlight < 0 || u.highlight >= len(q.options) do return false
		ask_ui_pick(app, live, p, u.highlight)
		return true
	}
	return false
}

// The digit badges: only while a digit would pick (composer empty, nothing open over the chat).
ask_ui_shortcuts_live :: proc(app: ^App_State) -> bool {
	return app.composer_field.len == 0 && app.beh.overlay_count == 0
}

ask_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_ask_ui
	if u.card_r.w <= 0 || !rect_contains(u.card_r, mx, my) do return false
	live, p := ask_ui_pending(app)
	if p == nil do return true
	if rect_contains(u.dismiss_r, mx, my) {
		ask_ui_dismiss(app, live, p)
		return true
	}
	if u.back_r.w > 0 && rect_contains(u.back_r, mx, my) {
		u.q_index = max(0, u.q_index - 1)
		u.highlight = -1
		u.advance_at = 0
		return true
	}
	if u.next_r.w > 0 && rect_contains(u.next_r, mx, my) {
		_ = ask_ui_advance(app, live, p)
		return true
	}
	for i in 0 ..< u.opt_n {
		if rect_contains(u.opt_r[i], mx, my) {
			ask_ui_pick(app, live, p, i)
			return true
		}
	}
	return true
}

// ── Layout + drawing ─────────────────────────────────────────────────────────

ASK_CARD_PAD    :: f32(14.0)
ASK_Q_PT        :: f32(13.5)
ASK_Q_LINE_H    :: f32(19.0)
ASK_OPT_H       :: f32(30.0)
ASK_OPT_DESC_H  :: f32(44.0)
ASK_FOOTER_H    :: f32(40.0)

@(private = "file")
ask_ui_has_footer :: proc(u: ^Ask_UI, q: ^Agent_Question) -> bool {
	return q.multi_select || u.q_index > 0
}

ask_card_height :: proc(p: ^Pending_Ask, w: f32) -> f32 {
	u := &g_ask_ui
	if p == nil || len(p.questions) == 0 do return 0
	q := &p.questions[clamp(u.q_index, 0, len(p.questions) - 1)]
	_, qh := measure_text_wrapped(q.question, max(40, w - ASK_CARD_PAD * 2), ASK_Q_PT, ASK_Q_LINE_H)
	h := 12.0 + 18.0 + 4.0 + qh + 8.0
	for &o in q.options do h += len(o.description) > 0 ? ASK_OPT_DESC_H : ASK_OPT_H
	h += ask_ui_has_footer(u, q) ? ASK_FOOTER_H : 0
	return h + 8.0
}

// Space the docked card takes above the composer (0 when no question is open).
ask_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	ap := approval_dock_pad(app, comp_w) // approvals_ui.odin: tool approvals dock under the question
	_, p := ask_ui_pending(app)
	if p == nil do return ap
	return ap + ask_card_height(p, max(160.0, comp_w - 12.0)) + 6.0
}

@(private = "file")
ask_draw_choice_mark :: proc(dl: ^Draw_List, cx, cy: f32, multi, on: bool, th: ^Theme) {
	d: f32 = 15.0
	r := Rect{cx - d * 0.5, cy - d * 0.5, d, d}
	if multi {
		if on {
			draw_rect(dl, r, th.text, 4.0)
			draw_ui_icon(dl, .Check, cx, cy, 11.0, th.surfaces[0])
		} else {
			draw_rect(dl, r, Color{0, 0, 0, 0}, 4.0, th.text_muted, 1.25)
		}
		return
	}
	if on {
		draw_rect(dl, r, th.text, d * 0.5)
		draw_rect(dl, Rect{cx - 3, cy - 3, 6, 6}, th.surfaces[0], 3)
	} else {
		draw_rect(dl, r, Color{0, 0, 0, 0}, d * 0.5, th.text_muted, 1.25)
	}
}

// Draws the card above the composer stack. `below_h` is what already sits between the card and
// the composer (queue tray, approval card). Returns true while an auto-advance is pending.
draw_ask_card :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_in: f32, th: ^Theme, mx, my: f32, blocked: bool) -> bool {
	below_h := below_in + draw_approval_card(dl, app, comp_r, below_in, th, mx, my, blocked) // approvals_ui.odin
	u := &g_ask_ui
	u.card_r = {}
	u.opt_n = 0
	u.dismiss_r, u.back_r, u.next_r = {}, {}, {}
	animating := ask_ui_tick(app)
	_, p := ask_ui_pending(app)
	if p == nil do return animating

	w := max(160.0, comp_r.w - 12.0)
	h := ask_card_height(p, w)
	r := Rect{comp_r.x + 6.0, comp_r.y - below_h - 6.0 - h, w, h}
	u.card_r = r
	s := th.surfaces[2]
	draw_rect(dl, r, Color{s[0], s[1], s[2], 0.99}, 12.0, th.border, 1.0)
	old := clip_push(dl, r)
	defer dl.clip = old

	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	x := r.x + ASK_CARD_PAD
	inner_w := r.w - ASK_CARD_PAD * 2

	// Header row: header · n/m · dismiss
	hy := r.y + 12.0
	u.dismiss_r = Rect{r.x + r.w - 8.0 - 24.0, hy - 3.0, 24.0, 24.0}
	d_hov := !blocked && rect_contains(u.dismiss_r, mx, my)
	if d_hov do draw_rect(dl, u.dismiss_r, th.hover_fill, 7.0)
	draw_ui_icon(dl, .X_Close, u.dismiss_r.x + 12.0, u.dismiss_r.y + 12.0, 12.0, d_hov ? th.text : th.text_muted)
	tip(u.dismiss_r, tr(app.locale, .Ask_Dismiss), "Esc", 0, blocked)
	right := u.dismiss_r.x - 6.0
	if len(p.questions) > 1 {
		cnt := fmt.tprintf("%d/%d", qi + 1, len(p.questions))
		cw := measure_text(cnt, 11.5, .Regular)
		draw_text_ellipsized(dl, cnt, right - cw, Rect{right - cw, hy, cw + 2, 18.0}, cw + 2, 11.5, th.text_muted, .Regular)
		right -= cw + 10.0
	}
	header := len(q.header) > 0 ? q.header : tr(app.locale, .Ask_Question)
	draw_text_ellipsized(dl, header, x, Rect{x, hy, right - x, 18.0}, right - x, 11.5, th.text_muted, .Medium)

	// Question
	qy := hy + 18.0 + 4.0
	qh := draw_text_wrapped(dl, q.question, x, qy, inner_w, ASK_Q_PT, ASK_Q_LINE_H, th.text, .Regular)

	// Options
	oy := qy + qh + 8.0
	mask := u.selected[qi]
	keys_live := !blocked && ask_ui_shortcuts_live(app)
	has_custom := len(strings.trim_space(u.custom[qi])) > 0
	for &o, oi in q.options {
		if oi >= ASK_MAX_OPTIONS do break
		rh := len(o.description) > 0 ? ASK_OPT_DESC_H : ASK_OPT_H
		row := Rect{r.x + 6.0, oy, r.w - 12.0, rh - 2.0}
		u.opt_r[oi] = row
		u.opt_n = oi + 1
		on := !has_custom && oi < 32 && (mask & (1 << u32(oi))) != 0
		hov := !blocked && rect_contains(row, mx, my)
		if hov || u.highlight == oi do draw_rect(dl, row, th.hover_fill, 8.0)
		line1 := Rect{row.x, row.y + (len(o.description) > 0 ? 5.0 : 0.0), row.w, len(o.description) > 0 ? 20.0 : row.h}
		ask_draw_choice_mark(dl, x + 8.0, line1.y + line1.h * 0.5, q.multi_select, on, th)
		lx := x + 26.0
		badge := keys_live && oi < 9
		kw: f32 = badge ? 22.0 : 0.0
		draw_text_ellipsized(dl, o.label, lx, line1, row.x + row.w - kw - 8.0 - lx, 13.0, on || hov ? th.text : th.text_secondary, .Regular)
		if len(o.description) > 0 {
			dr := Rect{row.x, line1.y + 18.0, row.w, 18.0}
			draw_text_ellipsized(dl, o.description, lx, dr, row.x + row.w - kw - 8.0 - lx, 11.5, th.text_muted, .Regular)
		}
		if badge {
			kr := Rect{row.x + row.w - 8.0 - 18.0, line1.y + line1.h * 0.5 - 9.0, 18.0, 18.0}
			draw_rect(dl, kr, Color{0, 0, 0, 0}, 5.0, th.border, 1.0)
			draw_text_center(dl, fmt.tprintf("%d", oi + 1), kr, 10.5, th.text_muted, .Regular)
		}
		oy += rh
	}

	// Footer: Back / Next or Submit
	if ask_ui_has_footer(u, q) {
		fy := oy + 6.0
		bh: f32 = 28.0
		bx := r.x + r.w - ASK_CARD_PAD
		if q.multi_select {
			lbl := qi < len(p.questions) - 1 ? tr(app.locale, .Q_Next) : tr(app.locale, .Q_Submit)
			bw := max(72.0, measure_text(lbl, 12.0, .Regular) + 28.0)
			u.next_r = Rect{bx - bw, fy, bw, bh}
			ready := len(ask_ui_answer_for(u, q, qi)) > 0
			draw_ff_button(dl, u.next_r, lbl, ready ? .Primary : .Outline, th, .Compact, ready && !blocked && rect_contains(u.next_r, mx, my), false, false)
			bx = u.next_r.x - 6.0
		}
		if qi > 0 {
			lbl := tr(app.locale, .Ask_Back)
			bw := max(64.0, measure_text(lbl, 12.0, .Regular) + 24.0)
			u.back_r = Rect{bx - bw, fy, bw, bh}
			draw_ff_button(dl, u.back_r, lbl, .Ghost, th, .Compact, !blocked && rect_contains(u.back_r, mx, my), false, false)
		}
	}
	return animating || u.advance_at > 0
}

// ── History: answered questions under the reply that asked them ──────────────

ASK_ROW_H :: f32(20.0)

// Height of the answered rows (and draws them when dl != nil).
ask_answered_rows :: proc(dl: ^Draw_List, m: ^Store_Message, x, y, w: f32, th: ^Theme, locale: Locale) -> f32 {
	if len(m.asked) == 0 do return 0
	if dl == nil do return f32(len(m.asked)) * ASK_ROW_H + 8.0
	cy := y
	for &a in m.asked {
		row := Rect{x, cy, w, ASK_ROW_H}
		draw_ui_icon(dl, a.denied ? .X_Close : .Check, x + 6.0, cy + ASK_ROW_H * 0.5, 11.0, th.text_muted)
		label := len(a.header) > 0 ? a.header : a.question
		lw := min(measure_text(label, 12.0, .Regular), w * 0.45)
		draw_text_ellipsized(dl, label, x + 18.0, row, lw, 12.0, th.text_muted, .Regular)
		ax := x + 18.0 + lw + 8.0
		ans := len(a.answer) > 0 ? a.answer : tr(locale, .Ask_No_Answer)
		draw_text_ellipsized(dl, ans, ax, row, max(0, x + w - ax), 12.0, th.text_secondary, .Regular)
		cy += ASK_ROW_H
	}
	return cy - y + 8.0
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
ask_test_pending :: proc(multi: bool, n_questions: int) -> Store_Thread {
	th := Store_Thread{id = strings.clone("t-ui"), running = true}
	th.pending_ask = Pending_Ask{id = strings.clone("r-1"), provider = strings.clone("claude"), msg_idx = 1}
	for i in 0 ..< n_questions {
		q := Agent_Question{header = strings.clone(fmt.tprintf("H%d", i)), question = strings.clone(fmt.tprintf("Q%d?", i)), multi_select = multi}
		for l in ([]string{"Red", "Blue", "Green"}) do append(&q.options, Agent_Question_Option{label = strings.clone(l), description = strings.clone("")})
		append(&th.pending_ask.questions, q)
	}
	return th
}

@(test)
test_ask_ui_select_flows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := ask_test_pending(false, 2)
	defer store_thread_destroy(&th)
	app := new(App_State)
	defer free(app)
	peer := ac_connect(&app.client) // answer_cards_tests.odin: an answer is sent before the card hides
	defer ac_disconnect(&app.client, peer)
	u := &g_ask_ui
	ask_ui_bind(u, th.id, &th.pending_ask)
	ask_ui_reset(u)
	p := &th.pending_ask

	// No answer yet: advancing is refused.
	testing.expect(t, !ask_ui_advance(app, &th, p))
	ask_ui_pick(app, &th, p, 1)
	testing.expect(t, u.advance_at > 0, "single select schedules the 200 ms advance")
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Blue")
	testing.expect(t, ask_ui_advance(app, &th, p))
	testing.expect_value(t, u.q_index, 1)

	// Free text replaces the picked options for that question.
	ask_ui_pick(app, &th, p, 0)
	delete(u.custom[1])
	u.custom[1] = strings.clone("  Purple ")
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[1], 1), "Purple")
	testing.expect(t, ask_ui_advance(app, &th, p))
	testing.expect(t, u.sent, "last question submits")

	// Same request: still sent; a new request resets.
	ask_ui_bind(u, th.id, p)
	testing.expect(t, u.sent)
	delete(p.id)
	p.id = strings.clone("r-2")
	ask_ui_bind(u, th.id, p)
	testing.expect(t, !u.sent && u.q_index == 0 && u.selected[0] == 0)
	ask_ui_reset(u)
	ask_ui_multi_select_and_layout(t, app)
}

@(private = "file")
ask_ui_multi_select_and_layout :: proc(t: ^testing.T, app: ^App_State) {
	th := ask_test_pending(true, 1)
	defer store_thread_destroy(&th)
	u := &g_ask_ui
	ask_ui_bind(u, th.id, &th.pending_ask)
	ask_ui_reset(u)
	p := &th.pending_ask
	ask_ui_pick(app, &th, p, 0)
	ask_ui_pick(app, &th, p, 2)
	testing.expect_value(t, u.advance_at, f32(0))
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Red, Green")
	ask_ui_pick(app, &th, p, 0)
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Green")

	// Multi-select shows the footer; three plain options are 3 rows.
	h_multi := ask_card_height(p, 600)
	p.questions[0].multi_select = false
	h_single := ask_card_height(p, 600)
	testing.expect_value(t, h_multi - h_single, ASK_FOOTER_H)
	testing.expect(t, h_single >= 3 * ASK_OPT_H + 40)

	m: Store_Message
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), f32(0))
	append(&m.asked, Message_Ask_Answer{header = strings.clone("Color"), question = strings.clone("Q?"), answer = strings.clone("Green")})
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), ASK_ROW_H + 8.0)
	store_message_destroy(&m)
	ask_ui_reset(u)
}
