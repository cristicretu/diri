package diri

// How the chat says something about itself, with what can be done about it. One row, on a surface the
// chat already has, and never one of its own:
//
//   in the chat          the page a working reply has (turn_pages.odin): text on the reply's own edge
//   over the composer    the card questions and tasks have (ff_ask_card.odin)
//
//   ╭───────────────────────────────────────────────────────────╮
//   │ Usage limit · resumes at 15:00        ( Switch to Work )  │
//   ╰───────────────────────────────────────────────────────────╯
//
// White button: the chat waits for it. Grey: it goes on by itself, or this is a lesser choice.
// Used by turn_resume.odin, usage_limit.odin, chat_error_card.odin, gemini_banner.odin and while a sent
// message is edited (message_actions.odin).

CHAT_NOTICE_H :: f32(44) // with the card's radius of 22, a full pill
CHAT_NOTICE_BTN_H :: f32(28)
CHAT_NOTICE_BTN_GAP :: f32(6)
CHAT_NOTICE_EDGE :: f32(8) // a button to the edge, on every side
CHAT_NOTICE_GAP :: f32(8)  // under a card, to what it stands on
CHAT_NOTICE_TEXT_GAP :: f32(14)

chat_notice_pt :: proc(tier: Size_Tier) -> f32 {return size_metrics(tier).body_pt - 1}

chat_notice_btn_w :: proc(label: string) -> f32 {
	return measure_text(label, size_metrics(.Compact).body_pt - 0.5, .Regular) + 24
}

// Where the buttons end, from the reply's edge, in a chat column `w` wide.
chat_notice_right :: proc(w: f32) -> f32 {return w + TP_OUT - CHAT_NOTICE_EDGE}

// The page. `x` and `w` are the reply's text column.
chat_notice_page :: proc(dl: ^Draw_List, x, y, w, h: f32, th: ^Theme) {
	draw_rect(dl, Rect{x - TP_OUT, y, w + 2 * TP_OUT, h}, surface_color(th, 2), TP_R, th.border, 1)
}

// The card over the composer. `bottom` is what it stands on.
chat_notice_card_r :: proc(comp_r: Rect, bottom: f32) -> Rect {
	return Rect{comp_r.x, bottom - CHAT_NOTICE_GAP - CHAT_NOTICE_H, comp_r.w, CHAT_NOTICE_H}
}

chat_notice_btn :: proc(dl: ^Draw_List, r: Rect, label: string, main: bool, th: ^Theme, hov: bool) {
	variant := main ? Button_Variant.Primary : .Secondary
	if chat_notice_btn_w(label) <= r.w + 0.5 {
		draw_ff_button(dl, r, label, variant, th, .Compact, hov, false, false)
		return
	}
	draw_ff_button(dl, r, "", variant, th, .Compact, hov, false, false)
	draw_text_ellipsized(dl, label, r.x + 12, r, r.w - 24, size_metrics(.Compact).body_pt - 0.5, main ? th.primary_fg : th.text, .Regular)
}

// A reply that ended before it wrote anything is only a logo in the gutter. It gets the line every other
// reply has beside it, and the notice stands under that, where the pages do.
chat_notice_headed :: proc(live: ^Store_Thread) -> bool {
	n := live != nil ? len(live.messages) : 0
	if n == 0 || live.running || turn_pages_on(live, n - 1) do return false
	m := &live.messages[n - 1]
	return turn_pages_folds(m) && len(m.text) == 0 && len(m.steps) == 0 && chat_error_shown(live)
}

// What the line adds: the empty reply's own height is only the row for its time.
chat_notice_head_h :: proc(live: ^Store_Thread) -> f32 {
	return chat_notice_headed(live) ? TP_TOP - reply_meta_h(false) : 0
}

// `y` is where the empty reply ended.
chat_notice_head_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, th: ^Theme) -> f32 {
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	h := chat_notice_head_h(live)
	if h == 0 do return 0
	r := Rect{x, y - reply_meta_h(false), w, TP_HEAD_H}
	draw_text_ellipsized(dl, turn_stopped_word(app.locale), x, r, w, wl_spec(app.size_tier).a_pt + 0.5, th.text_secondary, .Regular)
	return h
}
