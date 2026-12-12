package diri

// Card for a question the agent is waiting on (ask_user.odin), docked above the composer using the
// Fluid Functionalism AskUserQuestions (`qa9aa`) card: quiet caption + count + dismiss, the
// question, pill option rows with gliding Fluid_Hover and right-side 1–9 shortcuts that morph into
// a circular submit arrow on hover/focus. A single-select click picks and moves on after 200 ms;
// multi-select uses Continue / Submit (⌘↵). Text typed in the composer while the card is up is the
// free-text answer to the current question. Esc dismisses. Answered questions stay in the thread as
// compact rows under the reply that asked them (ask_answered_rows).
//
// Digits and Space reach the app only as Text events: every platform layer (platform_macos.m
// keyDown:, plat_linux.c key_press, plat_win32.c key_down) sends printable keys without a modifier
// as text, never as Key_Down. So the 1-9 shortcuts of every card in the stack are read from the
// text, before it would land in the composer (ask_ui_handle_text), and only while the composer is
// empty. One card owns the keys (ask_keys_owner); only that card shows its numbers.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

ASK_UI_ADVANCE_DELAY :: f32(0.2) // auto-advance after a single-select pick

Ask_UI :: struct {
	key_buf:    [160]u8, // thread id + request id the state belongs to
	key_len:    int,
	q_index:    int,
	selected:   [ASK_MAX_QUESTIONS]u32, // option bitmask per question
	custom:     [ASK_MAX_QUESTIONS]string, // free-text answer per question (heap)
	anim:       FF_Ask_Anim, // Fluid_Hover + submit arrow springs + keyboard highlight
	advance_at: f32, // elapsed_sec deadline of a pending auto-advance; 0 = none
	sent:       bool,
	hit:        FF_Ask_Hit, // last frame's hit rects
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
	ff_ask_anim_reset(&u.anim)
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
	if app.client.connected && daemon_client_ask_answer(&app.client, live.id, p.id, answers) {
		u.sent = true
		ask_ui_release(u.hit.submit_r)
	}
}

// The card's light lets go (approval_breath.odin), from the option last chosen, else `fallback`.
@(private = "file")
ask_ui_release :: proc(fallback: Rect) {
	u := &g_ask_ui
	b := fallback
	if hl := u.anim.highlight; hl >= 0 && hl < u.hit.opt_n do b = u.hit.opt_r[hl]
	from := [2]f32{u.hit.card_r.x + u.hit.card_r.w * 0.5, u.hit.card_r.y + u.hit.card_r.h}
	if b.w > 0 do from = {b.x + b.w * 0.5, b.y + b.h * 0.5}
	breath_answer(u.hit.card_r, FF_ASK_CARD_RADIUS, from)
}

// Next question, or submit after the last one. Needs an answer for the current question.
ask_ui_advance :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) -> bool {
	u := &g_ask_ui
	u.advance_at = 0
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	if len(ask_ui_answer_for(u, &p.questions[qi], qi)) == 0 do return false
	if qi < len(p.questions) - 1 {
		u.q_index = qi + 1
		ff_ask_anim_reset(&u.anim)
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
	u.anim.highlight = oi
	if q.multi_select {
		u.selected[qi] ~= 1 << u32(oi)
		return
	}
	u.selected[qi] = 1 << u32(oi)
	u.advance_at = app.elapsed_sec + ASK_UI_ADVANCE_DELAY
}

ask_ui_dismiss :: proc(app: ^App_State, live: ^Store_Thread, p: ^Pending_Ask) {
	if !app.client.connected || !daemon_client_ask_dismiss(&app.client, live.id, p.id) do return
	g_ask_ui.anim.highlight = -1
	ask_ui_release(g_ask_ui.hit.dismiss_r)
	g_ask_ui.sent = true
	ff_ask_anim_reset(&g_ask_ui.anim)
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

// Keys for the card stack above the composer (tool approvals -> agent questions -> event
// approvals). While the composer is empty: 1-9 pick, Up/Down move the Fluid_Hover highlight,
// Left steps back, Enter confirms, Esc dismisses. ⌘↵ commits multi-select.
ask_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	// The "/" and "@" menu owns arrows, Tab, Enter and Esc while it is open (mention_popup_handle_key).
	if app.mention_popup.open do return perm_menu_handle_key(app, ev)
	if approval_ui_handle_key(app, ev) do return true // approvals_ui.odin: the card nearest the composer answers first
	if app.beh.overlay_count > 0 do return false
	live, p := ask_ui_pending(app)
	if p == nil do return events_approval_handle_key(app, ev) // events_view.odin
	u := &g_ask_ui
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	// ⌘↵ / Ctrl+↵ commits multi-select from anywhere in the chat.
	if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 && (ev.mods & MOD_ALT) == 0 && q.multi_select {
		if len(ask_ui_answer_for(u, q, qi)) > 0 {
			_ = ask_ui_advance(app, live, p)
			return true
		}
	}
	if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	empty := app.composer_field.len == 0
	#partial switch ev.key {
	case .Escape:
		ask_ui_dismiss(app, live, p)
		return true
	case .Up, .Down:
		if !empty || len(q.options) == 0 do return false
		ff_ask_move_highlight(&u.anim, min(len(q.options), FF_ASK_MAX_OPTS), ev.key == .Down)
		return true
	case .Left:
		if !empty || u.q_index <= 0 do return false
		u.q_index -= 1
		ff_ask_anim_reset(&u.anim)
		u.advance_at = 0
		return true
	case .Enter:
		if !empty || (ev.mods & MOD_SHIFT) != 0 do return false
		if q.multi_select {
			if len(ask_ui_answer_for(u, q, qi)) == 0 && u.anim.highlight >= 0 {
				ask_ui_pick(app, live, p, u.anim.highlight)
			} else {
				_ = ask_ui_advance(app, live, p)
			}
		} else if u.anim.highlight >= 0 {
			ask_ui_pick(app, live, p, u.anim.highlight)
			_ = ask_ui_advance(app, live, p)
		} else {
			_ = ask_ui_advance(app, live, p)
		}
		return true
	}
	return false
}

// Which card the keys belong to: the tool approval, else the question, else the outbound message
// approval (the same order ask_ui_handle_key tries them in). .None while the composer has text or
// something is open over the chat: digits are text then, and no card shows numbers.
Ask_Keys_Owner :: enum u8 {
	None,
	Approval,
	Question,
	Outbound,
}

ask_keys_owner :: proc(app: ^App_State) -> Ask_Keys_Owner {
	if app.composer_field.len > 0 || app.beh.overlay_count > 0 do return .None
	if _, a := approval_ui_pending(app); a != nil do return .Approval
	if _, p := ask_ui_pending(app); p != nil do return .Question
	if events_approval_keys_live(app) do return .Outbound // events_view.odin
	return .None
}

// Typed text where it would reach the composer: a digit shown on the card that owns the keys picks
// that option (a single-choice question answers, a multiple-choice one toggles); Space picks the
// question's highlighted row. Anything else, and every key once the composer has text, stays text.
ask_ui_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind != .Text || ev.text_len != 1 || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	switch ask_keys_owner(app) {
	case .None:
		return false
	case .Approval:
		return approval_ui_handle_text(app, ev) // approvals_ui.odin
	case .Outbound:
		return events_approval_handle_text(app, ev) // events_view.odin
	case .Question:
	}
	live, p := ask_ui_pending(app)
	if p == nil do return false
	u := &g_ask_ui
	q := &p.questions[clamp(u.q_index, 0, len(p.questions) - 1)]
	if ev.text[0] == ' ' {
		if u.anim.highlight < 0 || u.anim.highlight >= len(q.options) do return false
		ask_ui_pick(app, live, p, u.anim.highlight)
		return true
	}
	oi, ok := ff_ask_digit_from_text(ev)
	if !ok || oi >= len(q.options) do return false // no number shown, so it is text
	ask_ui_pick(app, live, p, oi)
	return true
}

ask_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_ask_ui
	if u.hit.card_r.w <= 0 || !rect_contains(u.hit.card_r, mx, my) do return false
	live, p := ask_ui_pending(app)
	if p == nil do return true
	if u.hit.dismiss_r.w > 0 && rect_contains(u.hit.dismiss_r, mx, my) {
		ask_ui_dismiss(app, live, p)
		return true
	}
	if u.hit.back_r.w > 0 && rect_contains(u.hit.back_r, mx, my) {
		u.q_index = max(0, u.q_index - 1)
		ff_ask_anim_reset(&u.anim)
		u.advance_at = 0
		return true
	}
	if u.hit.submit_r.w > 0 && rect_contains(u.hit.submit_r, mx, my) {
		_ = ask_ui_advance(app, live, p)
		return true
	}
	for i in 0 ..< u.hit.opt_n {
		if rect_contains(u.hit.opt_r[i], mx, my) {
			ask_ui_pick(app, live, p, i)
			return true
		}
	}
	return true
}

// ── Layout + drawing ─────────────────────────────────────────────────────────

@(private = "file")
ask_ui_build_spec :: proc(u: ^Ask_UI, p: ^Pending_Ask, loc: Locale, compact: bool, opts_buf: ^[FF_ASK_MAX_OPTS]FF_Ask_Option) -> FF_Ask_Spec {
	qi := clamp(u.q_index, 0, len(p.questions) - 1)
	q := &p.questions[qi]
	mask := u.selected[qi]
	has_custom := len(strings.trim_space(u.custom[qi])) > 0

	n := min(len(q.options), FF_ASK_MAX_OPTS)
	for oi in 0 ..< n {
		o := &q.options[oi]
		on := !has_custom && oi < 32 && (mask & (1 << u32(oi))) != 0
		opts_buf[oi] = FF_Ask_Option{
			title       = o.label,
			description = o.description,
			selected    = on,
		}
	}

	header := ""
	counter := ""
	if len(p.questions) > 1 {
		if len(q.header) > 0 {
			header = q.header
			counter = fmt.tprintf("%d of %d", qi + 1, len(p.questions))
		} else {
			header = fmt.tprintf("Question %d of %d", qi + 1, len(p.questions))
		}
	} else {
		header = len(q.header) > 0 ? q.header : tr(loc, .Ask_Question)
	}

	return FF_Ask_Spec{
		header       = header,
		counter      = counter,
		title        = q.question,
		options      = opts_buf[:n],
		multi        = q.multi_select,
		can_dismiss  = true,
		dismiss_tip  = tr(loc, .Ask_Dismiss),
		show_back    = qi > 0,
		back_label   = tr(loc, .Ask_Back),
		show_submit  = q.multi_select,
		submit_label = qi < len(p.questions) - 1 ? tr(loc, .Q_Next) : tr(loc, .Q_Submit),
		submit_ready = len(ask_ui_answer_for(u, q, qi)) > 0,
		submit_key   = "⌘↵",
		compact      = compact,
	}
}

ask_card_height :: proc(p: ^Pending_Ask, w: f32, loc: Locale = .EN, compact: bool = false) -> f32 {
	u := &g_ask_ui
	if p == nil || len(p.questions) == 0 do return 0
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := ask_ui_build_spec(u, p, loc, compact, &opts)
	return ff_ask_card_height(&spec, w)
}

// Space the docked card takes above the composer (0 when no question is open).
ask_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	ap := approval_dock_pad(app, comp_w) // approvals_ui.odin: tool approvals dock under the question
	_, p := ask_ui_pending(app)
	if p == nil do return ap
	return ap + ask_card_height(p, max(160.0, comp_w), app.locale, app.size_tier == .Compact) + 8.0
}

// Draws the card above the composer stack. `below_in` is what already sits between the card and
// the composer (queue tray, event approval card). Returns true while an auto-advance or spring
// animation needs another frame.
draw_ask_card :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, below_in: f32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32 = 0.016) -> bool {
	appr_h, appr_anim := draw_approval_card(dl, app, comp_r, below_in, th, mx, my, blocked, dt) // approvals_ui.odin
	below_h := below_in + appr_h
	u := &g_ask_ui
	u.hit = {}
	animating := appr_anim || ask_ui_tick(app)
	animating |= breath_draw_release(dl, th) // approval_breath.odin: an answered card's light letting go
	_, p := ask_ui_pending(app)
	if p == nil do return animating

	compact := app.size_tier == .Compact
	opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
	spec := ask_ui_build_spec(u, p, app.locale, compact, &opts)
	spec.hide_keys = ask_keys_owner(app) != .Question
	w := max(160.0, comp_r.w)
	h := ff_ask_card_height(&spec, w)
	r := Rect{comp_r.x, comp_r.y - below_h - 8.0 - h, w, h}
	card_anim := false
	u.hit, card_anim = draw_ff_ask_card(dl, r, &spec, &u.anim, th, mx, my, blocked, dt, 0)
	breath_card(dl, r, FF_ASK_CARD_RADIUS, ca_mark_key_for(string(u.key_buf[:u.key_len])), th) // approval_breath.odin
	return animating || card_anim || u.advance_at > 0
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
	sync.mutex_lock(&g_dterm_test_mu) // g_ask_ui / g_perm_ui are app-wide: test_answer_cards_keys_frames drives them too
	defer sync.mutex_unlock(&g_dterm_test_mu)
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
	testing.expect(t, h_multi - h_single >= 36.0 && h_multi - h_single <= 48.0)
	testing.expect(t, h_single >= 3 * 40.0 + 40.0)

	// macOS sends printable digits as .Text events (no .Key_Down): '2' picks option 1 when empty.
	app.client.has_state = true
	app.active_agent = 0
	append(&app.client.state.threads, th)
	defer delete(app.client.state.threads) // th's owned fields are destroyed by store_thread_destroy above
	ask_ui_reset(u)
	ev_digit := Event{kind = .Text, text_len = 1}
	ev_digit.text[0] = '2'
	testing.expect(t, ask_ui_handle_text(app, ev_digit))
	testing.expect_value(t, ask_ui_answer_for(u, &p.questions[0], 0), "Blue")
	// Once composer has text, digits pass through to the composer instead of picking.
	ask_ui_reset(u)
	field_append_text(&app.composer_field, "hi", false)
	testing.expect(t, !ask_ui_handle_text(app, ev_digit))
	field_clear(&app.composer_field)

	m: Store_Message
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), f32(0))
	append(&m.asked, Message_Ask_Answer{header = strings.clone("Color"), question = strings.clone("Q?"), answer = strings.clone("Green")})
	testing.expect_value(t, ask_answered_rows(nil, &m, 0, 0, 400, nil, .EN), ASK_ROW_H + 8.0)
	store_message_destroy(&m)
	ask_ui_reset(u)
}
