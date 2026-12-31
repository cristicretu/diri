package diri

// Side chat: ask about a Claude session without adding to it (side_chat_daemon.odin asks).
//
// "Ask in side chat" in a reply's right-click menu opens a pane beside the session with that reply
// quoted; "/btw <question>" in the message box asks at once, and "/btw" alone opens the pane. It
// works while Claude is working. In a wide window the pane takes its own room beside the chat; in a
// split or a narrow window it lies over the chat's right side (a layer, layers.odin).
//
// Questions and answers live in the app until it quits, one side chat per session (the phone's own are
// in phone_side.odin). They are never
// part of the session: not in its messages, its files, or what Claude reads next turn.
//
// It answers with the session's model and level until another is picked under its box, in the same
// picker the composer has (model_line.odin). From then on its choice is its own: the session keeps
// what it had, and so does every other side chat.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

ID_SIDE_CHAT :: Widget_Id(196)

SIDE_PANE_MIN_SHEET :: f32(760) // a sheet this wide has room for both
SIDE_QUOTE_SEND_MAX :: 6000 // bytes of the quoted reply that go with the question
SIDE_HISTORY_MAX    :: 20
@(private = "file")
SIDE_WAIT_S :: f64(200) // a little past the daemon's own limit
@(private = "file")
SIDE_PAD :: f32(16)
@(private = "file")
SIDE_HDR_H :: f32(44)
@(private = "file")
SIDE_PT :: f32(13.5)
@(private = "file")
SIDE_LINE :: f32(20)
@(private = "file")
SIDE_FIELD_LINES :: 6
@(private = "file")
SIDE_BOTTOM :: f32(18) // under the model's row: level with the composer's beside it

Side_Item :: struct {
	id:       string,
	quote:    string, // what it is about; "" = the session
	question: string,
	answer:   string,
	error:    string,
	asked_at: f64,
	by:       Agent_Provider, // who was asked
}

Side_Thread :: struct {
	tid:    string,
	open:   bool,
	items:  [dynamic]Side_Item,
	quote:  string, // of the question being written
	draft:  string, // while another session is shown
	scroll: Scroll_Area,
	reveal: bool, // bring the last question to the top
	picked: bool, // `own` counts; until then it goes by its session
	own:    Store_Thread, // only model_id, efforts and speed
}

Side_Chat :: struct {
	threads:   [dynamic]^Side_Thread,
	seq:       int,
	field:     Text_Field,
	field_for: string, // the session whose draft the field holds
	serial:    i64,
	drag:      bool,
	copied:    string, // id of the item just copied
	copied_t:  f32,
	// As last laid out and drawn
	pane_r:    Rect,
	docked:    bool,
	list_r:    Rect,
	box_r:     Rect,
	text_r:    Rect,
	text_clip: Rect,
	close_r:   Rect,
	send_r:    Rect,
	model_r:   Rect,
	unquote_r: Rect,
	again_r:   Rect,
	copies:    [dynamic]Side_Copy_Hit,
	wi:        Words_Interact,
	ime:       [4]f32,
}

Side_Copy_Hit :: struct {
	r:    Rect,
	item: int,
}

g_side: Side_Chat

// ── What it holds ────────────────────────────────────────────────────────────

side_thread :: proc(tid: string, make_it := false) -> ^Side_Thread {
	for s in g_side.threads do if s.tid == tid do return s
	if !make_it || len(tid) == 0 do return nil
	s := new(Side_Thread)
	s.tid = strings.clone(tid)
	append(&g_side.threads, s)
	return s
}

side_item_free :: proc(it: ^Side_Item) {
	delete(it.id); delete(it.quote); delete(it.question); delete(it.answer); delete(it.error)
}

side_thread_free :: proc(s: ^Side_Thread) {
	for &it in s.items do side_item_free(&it)
	delete(s.items); delete(s.tid); delete(s.quote); delete(s.draft)
	delete(s.own.model_id); delete(s.own.efforts); delete(s.own.speed)
	free(s)
}

side_chat_reset :: proc() {
	for s in g_side.threads do side_thread_free(s)
	delete(g_side.threads)
	delete(g_side.field.ext)
	delete(g_side.field_for)
	delete(g_side.copied)
	delete(g_side.copies)
	g_side = {}
}

side_item_waits :: proc(it: ^Side_Item) -> bool {
	return len(it.answer) == 0 && len(it.error) == 0
}

side_waits :: proc(s: ^Side_Thread) -> bool {
	return s != nil && len(s.items) > 0 && side_item_waits(&s.items[len(s.items) - 1])
}

// ── What it runs with ────────────────────────────────────────────────────────

// Whose model, levels and speed the shown side chat uses: its own once one was picked, else its session's.
side_settings :: proc() -> ^Store_Thread {
	return side_settings_of(side_thread(g_side.field_for))
}

@(private = "file")
side_settings_of :: proc(s: ^Side_Thread) -> ^Store_Thread {
	if s == nil do return nil
	if s.picked do return &s.own
	ti := store_find_thread(&g_app.client.state, s.tid)
	return ti >= 0 ? &g_app.client.state.threads[ti] : nil
}

side_model_id :: proc() -> string {
	return side_model_of(side_settings())
}

side_model_of :: proc(th: ^Store_Thread) -> string {
	id := th != nil && len(th.model_id) > 0 ? th.model_id : model_default_id()
	return side_can_ask(model_spec_by_id(id).provider) ? id : model_cli_default_id(.Claude)
}

// Agents that answer one question and stop. The others (OpenCode, Pi, …) only run whole sessions.
side_can_ask :: proc(p: Agent_Provider) -> bool {
	return p != .Acp
}

@(private = "file")
side_own :: proc() -> ^Store_Thread {
	s := side_thread(g_side.field_for)
	return s != nil ? side_own_of(s, side_settings_of(s)) : nil
}

// Its own settings from now on, which start as its session's.
side_own_of :: proc(s: ^Side_Thread, th: ^Store_Thread) -> ^Store_Thread {
	if !s.picked {
		if th != nil do s.own = {model_id = strings.clone(side_model_of(th)), efforts = strings.clone(th.efforts), speed = strings.clone(th.speed)}
		s.picked = true
	}
	return &s.own
}

side_model_pick :: proc(id: string) {
	if len(id) == 0 || id == side_model_id() do return
	id := strings.clone(id) // it may be the very string that goes
	if own := side_own(); own != nil {
		delete(own.model_id)
		own.model_id = id
	} else do delete(id)
}

side_effort_pick :: proc(spec: Model_Spec, e: Effort_Level) {
	if own := side_own(); own != nil do chat_effort_put(&own.efforts, spec.id, e)
}

side_speed_cycle :: proc(spec: Model_Spec) {
	if own := side_own(); own != nil && len(spec.tiers) > 0 do chat_speed_set(&own.speed, speed_next(spec, own))
}

// The picker is this pane's and the pane has gone.
@(private = "file")
side_picker_drop :: proc(app: ^App_State) {
	if !g_mln.side || g_mln.note do return
	if top, has := behavior_top_overlay(&app.beh); has && top.id == ID_MODE_MENU do behavior_dismiss_top(&app.beh)
	g_mln.side, g_mln.shown, g_mln.open, g_mln.fly = false, false, {}, {}
}

// The question as Claude reads it.
side_question_text :: proc(quote, question: string, allocator := context.temp_allocator) -> string {
	if len(quote) == 0 do return strings.clone(question, allocator)
	cut, was_cut := side_clip(quote, SIDE_QUOTE_SEND_MAX)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "About this part of the conversation:\n\n")
	rest := cut
	for line in strings.split_lines_iterator(&rest) {
		strings.write_string(&sb, "> ")
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
	}
	if was_cut do strings.write_string(&sb, "> […]\n")
	strings.write_byte(&sb, '\n')
	strings.write_string(&sb, question)
	return strings.to_string(sb)
}

// The op that asks item `i`, with the settings of `th`.
side_ask_op :: proc(s: ^Side_Thread, i: int, th: ^Store_Thread, allocator := context.temp_allocator) -> string {
	it := &s.items[i]
	model := side_model_of(th)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"side_ask","thread_id":`)
	json_write_str(&sb, s.tid)
	strings.write_string(&sb, `,"ask_id":`)
	json_write_str(&sb, it.id)
	strings.write_string(&sb, `,"question":`)
	json_write_str(&sb, side_question_text(it.quote, it.question))
	strings.write_string(&sb, `,"model_id":`)
	json_write_str(&sb, model)
	strings.write_string(&sb, `,"effort":`)
	json_write_str(&sb, effort_wire(chat_effort(th, model_spec_by_id(model))))
	strings.write_string(&sb, `,"speed":`)
	json_write_str(&sb, speed_wire_for_model(model, th))
	strings.write_string(&sb, `,"history":[`)
	n := 0
	for &h in s.items[max(0, i - SIDE_HISTORY_MAX):i] {
		if len(h.answer) == 0 do continue
		if n > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"question":`)
		json_write_str(&sb, side_question_text(h.quote, h.question))
		strings.write_string(&sb, `,"response":`)
		json_write_str(&sb, h.answer)
		strings.write_byte(&sb, '}')
		n += 1
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

@(private = "file")
side_put :: proc(app: ^App_State, s: ^Side_Thread, i: int) {
	it := &s.items[i]
	g_side.seq += 1
	delete(it.id)
	it.id = fmt.aprintf("s%d-%d", diri_now_unix(), g_side.seq)
	delete(it.error)
	it.error = ""
	it.asked_at = app.elapsed_sec
	s.reveal = true
	it.by = model_spec_by_id(side_model_of(side_settings_of(s))).provider
	if !daemon_client_write_line(&app.client, side_ask_op(s, i, side_settings_of(s))) do it.error = strings.clone(side_failed(it.by))
}

side_ask :: proc(app: ^App_State, s: ^Side_Thread, question: string) -> bool {
	q := strings.trim_space(question)
	if len(q) == 0 || side_waits(s) do return false
	append(&s.items, Side_Item{question = strings.clone(q), quote = s.quote})
	s.quote = ""
	side_put(app, s, len(s.items) - 1)
	return true
}

// {"ev":"side_answer",…}. Every open window hears it; only the one that asked knows the id.
side_chat_take :: proc(obj: json.Object) -> bool {
	s := side_thread(json_obj_str(obj, "thread_id", ""))
	if s == nil do return false
	id := json_obj_str(obj, "ask_id", "")
	for &it in s.items {
		if it.id != id || !side_item_waits(&it) do continue
		it.answer = strings.clone(json_obj_str(obj, "text", ""))
		if len(it.answer) == 0 do it.error = strings.clone(json_obj_str(obj, "error", side_failed(it.by)))
		return true
	}
	return false
}

// ── Opening ──────────────────────────────────────────────────────────────────

side_chat_open :: proc(app: ^App_State, tid: string, quote := "") -> ^Side_Thread {
	s := side_thread(tid, true)
	if s == nil do return nil
	if len(quote) > 0 {
		delete(s.quote)
		s.quote = strings.clone(strings.trim_space(quote))
	}
	s.open = true
	if cua_computer_is_open_for(tid) do cua_computer_close() // one pane beside a chat
	side_field_sync(tid)
	app.beh.focused_id = ID_SIDE_CHAT
	return s
}

side_chat_close :: proc(app: ^App_State, tid: string) {
	s := side_thread(tid)
	if s == nil || !s.open do return
	s.open = false
	if app.beh.focused_id == ID_SIDE_CHAT do app.beh.focused_id = ID_COMPOSER_INPUT
}

// "/btw <question>" sent from the message box, in a session that can be asked.
side_intercept_submit :: proc(app: ^App_State, prompt_in: string) -> bool {
	question, ok := side_btw_question(prompt_in)
	if !ok do return false
	st := app_active_store_thread(app)
	if app.active_agent < 0 || !side_chat_available(st) do return false
	s := side_chat_open(app, st.id)
	if s == nil do return false
	if len(question) > 0 && !side_ask(app, s, question) { // still waiting for the last answer: it is next
		side_field_set(question)
	}
	field_clear(&app.composer_field)
	mention_popup_close(&app.mention_popup)
	return true
}

side_btw_question :: proc(text: string) -> (question: string, ok: bool) {
	t := strings.trim_space(text)
	if !strings.has_prefix(t, "/btw") do return "", false
	if len(t) > 4 && t[4] > ' ' do return "", false
	return strings.trim_space(t[4:]), true
}

// The field holds one session's draft; the others wait in their Side_Thread.
@(private = "file")
side_field_sync :: proc(tid: string) {
	g := &g_side
	if g.field_for == tid do return
	if s := side_thread(g.field_for); s != nil {
		delete(s.draft)
		s.draft = strings.clone(field_str(&g.field))
	}
	delete(g.field_for)
	g.field_for = strings.clone(tid)
	s := side_thread(tid)
	side_field_set(s != nil ? s.draft : "")
}

@(private = "file")
side_field_set :: proc(text: string) {
	f := &g_side.field
	f.grow = true
	field_clear(f)
	g_side.serial += 1
	g_side.drag = false
	if len(text) > 0 do _ = field_append_text(f, text, true)
}

// ── Layout ───────────────────────────────────────────────────────────────────

// Where the pane goes this frame, and what is left of the sheet for the chat. `lane` is the chat
// (the sheet, or its pane in a split) below the header.
side_chat_layout :: proc(app: ^App_State, chat_sheet, lane: Rect, in_split: bool, tid: string) -> Rect {
	g := &g_side
	g.pane_r = {}
	s := side_thread(tid)
	if s == nil || !s.open || canvas_is_open() || sched_page_active(app) {
		side_picker_drop(app)
		if app.beh.focused_id == ID_SIDE_CHAT do app.beh.focused_id = ID_COMPOSER_INPUT
		return chat_sheet
	}
	if g.field_for != tid do side_picker_drop(app)
	side_field_sync(tid)
	g.docked = !in_split && chat_sheet.w >= SIDE_PANE_MIN_SHEET
	if g.docked {
		w := clamp(chat_sheet.w * 0.36, 320, 420)
		g.pane_r = Rect{chat_sheet.x + chat_sheet.w - w, lane.y, w, lane.h}
		return Rect{chat_sheet.x, chat_sheet.y, chat_sheet.w - w, chat_sheet.h}
	}
	w := min(f32(360), lane.w - 16)
	g.pane_r = Rect{lane.x + lane.w - w - 8, lane.y + 8, w, max(0, lane.h - 16)}
	return chat_sheet
}

// The session's own room below the header: the sheet, or the focused pane of its split.
side_chat_lane :: proc(app: ^App_State, sheet: Rect, hdr_h: f32, active_si: int) -> Rect {
	r := sheet
	if active_si >= 0 do r = app.split_vis.pane_rects[app.splits[active_si].focused]
	return Rect{r.x, r.y + hdr_h + 1, r.w, max(0, r.h - hdr_h - 1)}
}

side_chat_showing :: proc() -> bool {
	return g_side.pane_r.w > 0
}

// ── Drawing ──────────────────────────────────────────────────────────────────

// A quote on at most two lines, its markup left out. Returns its height.
@(private = "file")
side_quote_draw :: proc(dl: ^Draw_List, quote: string, x, y, w: f32, th: ^Theme) -> f32 {
	cut, _ := side_clip(quote, 600)
	sb := strings.builder_make(context.temp_allocator)
	space := false
	for r in cut {
		switch r {
		case ' ', '\n', '\r', '\t': space = strings.builder_len(sb) > 0
		case '*', '`', '#', '|', '>':
		case:
			if space do strings.write_byte(&sb, ' ')
			space = false
			strings.write_rune(&sb, r)
		}
	}
	text := strings.to_string(sb)
	PT, LH :: f32(12.5), f32(18)
	lines := make([dynamic]Composer_Wrapped_Line, 0, 16, context.temp_allocator)
	composer_wrap_lines(text, w - 11, PT, &lines)
	n := clamp(len(lines), 1, 2)
	if dl == nil do return f32(n) * LH
	draw_rect(dl, Rect{x, y + 2, 2, f32(n) * LH - 4}, th.border_strong, 1)
	for i in 0 ..< min(n, len(lines)) {
		ln := lines[i]
		end := i == n - 1 ? len(text) : ln.end
		draw_text_ellipsized(dl, text[ln.start:end], x + 11, Rect{x + 11, y + f32(i) * LH, w - 11, LH}, w - 11, PT, th.text_muted, .Regular)
	}
	return f32(n) * LH
}

@(private = "file")
side_icon_btn :: proc(dl: ^Draw_List, r: Rect, icon: UI_Icon, size: f32, tip_text: string, key: int, th: ^Theme, mx, my: f32, shortcut := "") {
	hov := rect_contains(r, mx, my)
	if hov do draw_rect(dl, r, th.hover_fill, 7)
	draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, size, hov ? th.text : th.text_muted)
	tip(r, tip_text, shortcut, key)
}

side_chat_draw :: proc(dl: ^Draw_List, app: ^App_State, tid: string, th: ^Theme, mx, my, dt: f32, out_ime: ^[4]f32) -> (anim: bool) {
	g := &g_side
	s := side_thread(tid)
	if s == nil || !side_chat_showing() do return false
	r := g.pane_r
	loc := app.locale
	if g.docked {
		draw_rect(dl, Rect{r.x, r.y, 1, r.h - 1}, th.border, 0) // on the sheet itself
	} else {
		solid := surface_color(th, 3) // the chat's words must not show through
		solid[3] = 1
		draw_rect(dl, r, solid, 12)
		draw_surface(dl, r, 3, 12, th, 2)
	}
	old := clip_push(dl, r)
	defer dl.clip = old
	x, w := r.x + SIDE_PAD, r.w - SIDE_PAD * 2
	b_th := th // in the box
	p_th := g.docked ? blades_panel_theme(th) : th^ // skin_blades.odin
	th := &p_th

	hdr := Rect{r.x, r.y, r.w, SIDE_HDR_H}
	draw_text_centered_y(dl, tr(loc, .Side_Chat), x, hdr, 13, th.text, .Medium)
	g.close_r = Rect{r.x + r.w - 10 - 26, r.y + 9, 26, 26}
	side_icon_btn(dl, g.close_r, .X_Close, 13, tr(loc, .Find_Close), 9201, th, mx, my, "Esc")

	// The box: the quote, then the question, as tall as they need. Under it, the model, as in the composer.
	f := &g.field
	tw := w - 24 - 34
	field_h := ff_area_height(field_str(f), tw)
	shown_h := min(field_h, FF_AREA_LINE * SIDE_FIELD_LINES)
	quote_h := len(s.quote) > 0 ? side_quote_draw(nil, s.quote, 0, 0, w - 24 - 26, b_th) + 10 : 0
	box_h := 11 + quote_h + shown_h + 11
	g.box_r = Rect{x - 4, r.y + r.h - (g.docked ? SIDE_BOTTOM : SIDE_BOTTOM - 8) - COMPOSER_META_TOTAL - box_h, w + 8, box_h}
	focused := app.beh.focused_id == ID_SIDE_CHAT && app.beh.overlay_count == 0
	ff_field_box(dl, g.box_r, focused, rect_contains(g.box_r, mx, my), b_th, 12)
	g.unquote_r = {}
	if quote_h > 0 {
		_ = side_quote_draw(dl, s.quote, g.box_r.x + 14, g.box_r.y + 11, w - 24 - 26, b_th)
		g.unquote_r = Rect{g.box_r.x + g.box_r.w - 32, g.box_r.y + 7, 24, 24}
		side_icon_btn(dl, g.unquote_r, .X_Close, 10.5, tr(loc, .Side_Remove_Quote), 9202, b_th, mx, my)
	}
	g.text_clip = Rect{g.box_r.x + 14, g.box_r.y + 11 + quote_h, tw, shown_h}
	f.scroll_y = clamp(f.scroll_y, 0, field_h - shown_h)
	g.text_r = Rect{g.text_clip.x, g.text_clip.y - f.scroll_y, tw, field_h}
	fold := clip_push(dl, Rect{g.text_clip.x - 2, g.text_clip.y - 1, tw + 4, shown_h + 2})
	caret := ff_area_draw(dl, g.text_r, f, tr(loc, .Side_Placeholder), focused, b_th, &g.ime)
	dl.clip = fold
	if f.shown_caret != field_cursor(f) || f.shown_len != f.len { // the caret moved: keep it in view
		f.shown_caret, f.shown_len = field_cursor(f), f.len
		at := caret.y - g.text_r.y
		want := clamp(f.scroll_y, at + FF_AREA_LINE - shown_h, max(0, at - 2))
		if want != f.scroll_y {
			f.scroll_y = want
			anim = true
		}
	}
	if focused && out_ime != nil do out_ime^ = g.ime

	can := len(strings.trim_space(field_str(f))) > 0 && !side_waits(s)
	g.send_r = Rect{g.box_r.x + g.box_r.w - 8 - 26, g.box_r.y + g.box_r.h - 8 - 26, 26, 26}
	if !skin_draw_go(dl, g.send_r, .Up, can && rect_contains(g.send_r, mx, my), b_th) {
		sc := b_th.text
		if !can do sc[3] *= 0.14
		draw_rect(dl, g.send_r, sc, 13)
		ic := surface_color(th, 1)
		if !can do ic = b_th.text_muted
		draw_ui_icon(dl, .Arrow_Up, g.send_r.x + 13, g.send_r.y + 13, 13, ic)
	}

	chip := model_chip(model_spec_by_id(side_model_id()), true, true)
	chip_x := g.box_r.x + 14 - (COMPOSER_CHIP_LOGO_X - MLN_LOGO * 0.5) // its logo under the text's left edge
	chip_w := COMPOSER_CHIP_LABEL_X + model_chip_fit_w(chip, g.box_r.x + g.box_r.w - chip_x - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W) + COMPOSER_CHIP_CHEV_W
	g.model_r = Rect{chip_x, g.box_r.y + g.box_r.h + COMPOSER_META_GAP, chip_w, COMPOSER_META_H}
	choosing := g_mln.side && behavior_is_open(&app.beh, ID_MODE_MENU)
	foot_th := g.docked ? skin_footer_theme(b_th, g.model_r) : b_th^
	draw_model_chip(dl, g.model_r, chip, choosing || rect_contains(g.model_r, mx, my), &foot_th) // model_line.odin
	if !choosing do tip(g.model_r, tr(loc, .Tip_Model), "", 9203)

	g.list_r = Rect{r.x + 1, r.y + SIDE_HDR_H, r.w - 2, max(0, g.box_r.y - 10 - r.y - SIDE_HDR_H)}
	anim |= side_list_draw(dl, app, s, x, w, th, mx, my, dt)
	return
}

@(private = "file")
side_list_draw :: proc(dl: ^Draw_List, app: ^App_State, s: ^Side_Thread, x, w: f32, th: ^Theme, mx, my, dt: f32) -> (anim: bool) {
	g := &g_side
	vp := g.list_r
	loc := app.locale
	in_list := rect_contains(vp, mx, my)
	lx, ly := in_list ? mx : LAYER_AWAY, in_list ? my : LAYER_AWAY
	old := clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, scroll_shown(&s.scroll), s.scroll.content_h)
	words_interact_reset(&g.wi, scroll_shown(&s.scroll), vp)
	clear(&g.copies)
	g.again_r = {}
	if g.copied_t > 0 {
		g.copied_t = max(0, g.copied_t - dt)
		anim = true
	}
	sm := size_metrics(.Compact)
	top := vp.y - scroll_shown(&s.scroll)
	y := top + 4
	last_y := y
	for &it, i in s.items {
		if i > 0 do y += 10
		last_y = y
		block_y := y
		// The question, as a sent message looks.
		bw_max := w * 0.88
		tw := min(measure_text(it.question, SIDE_PT, .Regular), bw_max - 26)
		if len(it.quote) > 0 do tw = bw_max - 26
		_, qh := measure_text_wrapped(it.question, tw + 1, SIDE_PT, SIDE_LINE, .Regular)
		quote_h := len(it.quote) > 0 ? side_quote_draw(nil, it.quote, 0, 0, tw, th) + 7 : 0
		br := Rect{x + w - tw - 26, y, tw + 26, qh + quote_h + 16}
		draw_surface(dl, br, 2, 14, th, 0)
		b_th := blades_box_theme(th)
		if quote_h > 0 do _ = side_quote_draw(dl, it.quote, br.x + 13, br.y + 9, tw, &b_th)
		draw_text_wrapped(dl, it.question, br.x + 13, br.y + 8 + quote_h, tw + 1, SIDE_PT, SIDE_LINE, b_th.text, .Regular)
		y += br.h + 14
		switch {
		case len(it.answer) > 0:
			y += words_layout_or_draw_metal(dl, it.answer, false, x, y, w, sm, th, false, tr(loc, .Copy_Code), tr(loc, .Copied_Code), lx, ly, false, &g.wi, nil)
			row := Rect{x - 6, y - 5, 26, 26}
			copied := g.copied_t > 0 && g.copied == it.id
			if copied || (in_list && ly >= block_y && ly < row.y + row.h) {
				side_icon_btn(dl, row, copied ? .Check : .Copy_01, 13, tr(loc, .Side_Copy), 9210 + i, th, lx, ly)
				append(&g.copies, Side_Copy_Hit{row, i})
			}
			y += 20
		case len(it.error) > 0:
			_, eh := measure_text_wrapped(it.error, w, SIDE_PT, SIDE_LINE, .Regular)
			draw_text_wrapped(dl, it.error, x, y, w, SIDE_PT, SIDE_LINE, sub_error_color(th), .Regular)
			y += eh + 6
			if i == len(s.items) - 1 {
				lbl := tr(loc, .Side_Ask_Again)
				g.again_r = Rect{x - 8, y, measure_text(lbl, 13, .Medium) + 16, 26}
				if rect_contains(g.again_r, lx, ly) do draw_rect(dl, g.again_r, th.hover_fill, 7)
				draw_text_centered_y(dl, lbl, x, g.again_r, 13, th.text, .Medium)
				y += 30
			}
		case:
			draw_text_centered_y(dl, tr(loc, .Activity_Thinking), x, Rect{x, y, w, SIDE_LINE}, SIDE_PT, th.text_muted, .Regular)
			y += SIDE_LINE + 8
			// The daemon answers within its limit, unless it went away meanwhile.
			frame_wake_after(1)
			if app.elapsed_sec - it.asked_at > SIDE_WAIT_S || !daemon_client_connected(&app.client) {
				it.error = strings.clone(side_failed(it.by))
				anim = true
			}
		}
	}
	s.scroll.content_h = y - top + 8
	dl.clip, dl.fade = old, old_fade
	if s.reveal {
		s.reveal = false
		s.scroll.offset = last_y - top - 4
		scroll_area_still(&s.scroll)
		anim = true
	}
	scroll_area_clamp(&s.scroll, vp.h)
	anim |= scroll_area_step(&s.scroll, vp.h, dt)
	anim |= draw_overlay_scrollbar(dl, vp, &s.scroll, mx, my, th, dt)
	return
}

side_chat_cursor :: proc(x, y: f32) -> (c: Cursor_Kind, ok: bool) {
	g := &g_side
	if !side_chat_showing() || !rect_contains(g.pane_r, x, y) do return
	if rect_contains(g.text_clip, x, y) do return .IBeam, true
	for lk in g.wi.links[:g.wi.link_count] do if rect_contains(lk.r, x, y) do return .Pointer, true
	if rect_contains(g.model_r, x, y) do return .Pointer, true
	return .Arrow, true
}

// ── Input ────────────────────────────────────────────────────────────────────

side_chat_event :: proc(app: ^App_State, ev: Event) -> bool {
	g := &g_side
	if !side_chat_showing() do return false
	s := side_thread(g.field_for)
	if s == nil do return false
	f := &g.field
	focused := app.beh.focused_id == ID_SIDE_CHAT
	h := field_history_for(f, g.serial)
	inside := layer_at(app, ev.x, ev.y) == .Side_Chat
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		if !focused do return false
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(f, ev)
		return true
	case .Key_Down:
		return focused && side_key(app, s, f, h, ev)
	case .Scroll:
		if !inside do return false
		if rect_contains(g.text_clip, ev.x, ev.y) && g.text_r.h > g.text_clip.h + 1 do f.scroll_y = clamp(f.scroll_y - ev.dy, 0, g.text_r.h - g.text_clip.h)
		else do scroll_area_wheel(&s.scroll, ev.dy, g.list_r.h, ev.phase)
		return true
	case .Right_Mouse_Down, .Middle_Click, .Magnify:
		return inside
	case .Mouse_Down:
		if !inside {
			if focused do app.beh.focused_id = ID_COMPOSER_INPUT
			return false
		}
		if rename_active() do rename_end(app, true)
		app.mouse_x, app.mouse_y, app.mouse_down = ev.x, ev.y, true
		side_press(app, s, f, ev)
		return true
	case .Mouse_Move:
		if s.scroll.dragging do _ = scroll_area_pointer_move(&s.scroll, g.list_r, ev.y)
		if g.drag {
			anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
			pointer_select(f, anchor, ff_area_index(f, g.text_r, ev.x, ev.y))
			if f.sel_anchor < 0 do f.sel_anchor = anchor
		}
	case .Mouse_Up:
		scroll_area_pointer_up(&s.scroll)
		if g.drag && f.sel_anchor == f.cursor do f.sel_anchor = -1
		g.drag = false
	}
	return false // the app follows the pointer too
}

@(private = "file")
side_send :: proc(app: ^App_State, s: ^Side_Thread) {
	if !side_ask(app, s, field_str(&g_side.field)) do return
	side_field_set("")
}

@(private = "file")
side_key :: proc(app: ^App_State, s: ^Side_Thread, f: ^Text_Field, h: ^Field_History, ev: Event) -> bool {
	if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Escape) do return true // still composing
	#partial switch ev.key {
	case .Escape:
		side_chat_close(app, s.tid)
		return true
	case .Enter:
		if (ev.mods & (MOD_SHIFT | MOD_ALT)) == 0 {
			side_send(app, s)
			return true
		}
		field_history_sync(h, app.elapsed_sec)
		_ = field_append_text(f, "\n", true)
		return true
	case .Tab:
		return true
	}
	field_history_sync(h, app.elapsed_sec)
	if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
		_, _ = edit_field_apply(f, cmd, true, h, app.elapsed_sec)
		return true
	}
	if (ev.mods & MOD_CMD) != 0 {
		#partial switch ev.key {
		case .Left, .Right, .Up, .Down, .Backspace, .Delete, .Home, .End:
		case: return false // another shortcut runs; the pane stays
		}
	}
	_ = field_handle_event(f, ev)
	return true
}

@(private = "file")
side_press :: proc(app: ^App_State, s: ^Side_Thread, f: ^Text_Field, ev: Event) {
	g := &g_side
	switch {
	case rect_contains(g.close_r, ev.x, ev.y):
		side_chat_close(app, s.tid)
		return
	case rect_contains(g.unquote_r, ev.x, ev.y):
		delete(s.quote)
		s.quote = ""
	case rect_contains(g.send_r, ev.x, ev.y):
		side_send(app, s)
	case rect_contains(g.model_r, ev.x, ev.y):
		app.beh.focused_id = ID_SIDE_CHAT // and again once a model is taken
		model_line_open(ev.x, ev.y, true, side = true)
		if behavior_open_overlay(&app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, bounds = model_line_bounds(g.model_r, g.pane_r), trigger_bounds = g.model_r, roving_count = 1}) do trigger_overlay_entrance(app)
		return
	case rect_contains(g.list_r, ev.x, ev.y):
		if scroll_area_pointer_down(&s.scroll, g.list_r, ev.x, ev.y) do return
		if rect_contains(g.again_r, ev.x, ev.y) && !side_waits(s) do side_put(app, s, len(s.items) - 1)
		for c in g.copies do if rect_contains(c.r, ev.x, ev.y) {
			it := &s.items[c.item]
			clip_set_markdown(it.answer) // words_copy.odin
			delete(g.copied)
			g.copied = strings.clone(it.id)
			g.copied_t = 1.4
			return
		}
		for cp in g.wi.copies[:g.wi.copy_count] do if rect_contains(cp.r, ev.x, ev.y) && len(cp.text) > 0 {
			diri_os_clipboard_set(raw_data(cp.text), i32(len(cp.text)))
			words_mark_copied(cp.key, cp.y_doc)
			return
		}
		for lk in g.wi.links[:g.wi.link_count] do if rect_contains(lk.r, ev.x, ev.y) {
			if !file_link_is_local(lk.url) {
				page_link_open(app, lk.url, ev.mods, ev.mods & MOD_CMD != 0)
				return
			}
			cwd, _ := prt_thread_location(app)
			if !file_link_open(app, lk.url, cwd, .Open_Url, act = ev.mods & MOD_CMD != 0 ? .Default_App : .Open) && !strings.has_prefix(lk.url, FILE_LINK_SCHEME) do diri_os_open_url(strings.clone_to_cstring(lk.url, context.temp_allocator))
			return
		}
	}
	app.beh.focused_id = ID_SIDE_CHAT
	if !rect_contains(g.box_r, ev.x, ev.y) || f.marked_len > 0 || rect_contains(g.send_r, ev.x, ev.y) || rect_contains(g.unquote_r, ev.x, ev.y) do return
	at := ff_area_index(f, g.text_r, ev.x, ev.y)
	if n := int(ev.key); n >= 2 {
		lo, hi := text_unit_range(field_str(f), at, n)
		pointer_select(f, lo, hi)
		return
	}
	anchor := at
	if (ev.mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
	pointer_select(f, anchor, at)
	if anchor == at do f.sel_anchor = at
	g.drag = true
}
