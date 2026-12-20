package diri

import "core:hash"

// Chat rows, links and buttons are hit-tested where they were last drawn: their places come out of
// laying the text out, which only drawing does. Two rules keep those rects honest.
//
// They go with what drew them. Every frame starts by forgetting the last one's (drawn_hits_forget), so
// a chat that is no longer drawn keeps no buttons under the terminal, note or page that took its place;
// and events forget them too when another session, another split or a new window size comes first.
//
// They move with the chat. A scroll in the same batch of events as a click has already moved the text
// the click is for, though nothing was drawn since: drawn_chat_y takes the pointer back to where that
// text was drawn.

Drawn_For :: struct {
	agent: u32, // hash of the session's id, 0: none
	split: int,
	w, h:  f32,
}

@(private = "file")
g_drawn_for: Drawn_For

@(private = "file")
drawn_for_now :: proc(app: ^App_State, split: int, w, h: f32) -> Drawn_For {
	d := Drawn_For{split = split, w = w, h = h}
	if app.active_agent >= 0 && app.active_agent < app.agent_count do d.agent = hash.fnv32a(transmute([]u8)agent_id(&app.agents[app.active_agent]))
	return d
}

drawn_hits_forget :: proc(app: ^App_State) {
	words_interact_reset(&app.words_wi, app.words_wi.scroll_off, {})
	user_fold_begin()
	app.steps_hit_count = 0
	app.reply_hit_count = 0
	app.composer_voice_hit = {}
	app.composer_followup_hit = {}
	app.browser_tb_geom = {}
	visual_hits_forget()
	g_work_log_hit_count = 0
	g_subagents.hit_count = 0
	fam_hits_forget() // family_line.odin
	tool_drawer_reset_hits()
	msg_actions_forget()
	ae_ui_reset_hits()
	chat_error_frame_begin()
	turn_resume_frame_begin()
	setup_card_frame_begin()
	words_tables_frame_begin()
	g_limit_switch_r = {}
	turn_pages_forget()
}

// Start of drawing.
drawn_hits_begin :: proc(app: ^App_State, split: int, w, h: f32) {
	words_keep_sync(app) // the selected text stays (words_keep.odin)
	drawn_hits_forget(app)
	g_drawn_for = drawn_for_now(app, split, w, h)
}

// Before events are routed: the last frame may have drawn something else.
drawn_hits_check :: proc(app: ^App_State, split: int, w, h: f32) {
	if drawn_for_now(app, split, w, h) != g_drawn_for do drawn_hits_forget(app)
}

// The pointer's y where the chat's hits were drawn. `at_draw` is where the chat was scrolled to when
// events began, stretch included (scroll_shown): a scroll among them moved the text by the difference.
drawn_chat_y :: proc(app: ^App_State, vp: Rect, at_draw, x, y: f32) -> f32 {
	if !rect_contains(vp, x, y) || layer_at(app, x, y) != .Sheet do return y
	return y + (scroll_shown(chat_active_scroll(app)) - at_draw)
}
