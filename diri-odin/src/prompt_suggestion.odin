package diri

import "core:encoding/json"
import "core:strings"
import "core:unicode"

// Keep predictions out of the transcript, journal, and saved drafts until accepted.
prompt_suggestion_text :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 || len(s) > 240 || s[0] == '/' do return ""
	word := false
	for r in s {
		if r < 32 || r == 127 || r == '\u2028' || r == '\u2029' do return ""
		if unicode.is_letter(r) || unicode.is_digit(r) do word = true
	}
	return word ? s : ""
}

prompt_suggestion_receive :: proc(c: ^Daemon_Client, obj: json.Object) -> bool {
	i := store_find_thread(&c.state, json_obj_str(obj, "thread_id", ""))
	if i < 0 do return false
	th := &c.state.threads[i]
	n := len(th.messages)
	if th.running || n == 0 || json_obj_int(obj, "msg_idx", -1) != n - 1 || th.messages[n-1].from_user do return false
	s := prompt_suggestion_text(json_obj_str(obj, "text", ""))
	if len(s) == 0 do return false
	delete(th.suggestion)
	th.suggestion = strings.clone(s)
	c.dirty_version += 1
	return true
}

prompt_suggestion_visible :: proc(app: ^App_State, th: ^Store_Thread) -> bool {
	if th == nil || len(th.suggestion) == 0 || th.running || len(th.queued) > 0 || len(th.last_error) > 0 do return false
	if app.composer_field.len != 0 || app.composer_field.marked_len != 0 || len(app.composer_attachments) != 0 do return false
	if g_cq.n > 0 || app.mention_popup.open || g_msg_act.edit_mi >= 0 || app.beh.overlay_count != 0 do return false
	_, answering := ask_ui_placeholder(app)
	return !answering
}

prompt_suggestion_key :: proc(app: ^App_State, th: ^Store_Thread, ev: Event) -> bool {
	if ev.mods != 0 || (ev.key != .Tab && ev.key != .Escape) || !prompt_suggestion_visible(app, th) do return false
	if ev.key == .Tab {
		app.beh.focused_id = ID_COMPOSER_INPUT
		_ = field_append_text(&app.composer_field, th.suggestion)
	}
	delete(th.suggestion)
	th.suggestion = ""
	return true
}

prompt_suggestion_draw :: proc(dl: ^Draw_List, r: Rect, text: string, th: ^Theme) {
	line := Rect{r.x, r.y, r.w, COMPOSER_LINE_H}
	hint_w := measure_text("Tab", 12, .Medium)
	x := r.x + 5
	w := draw_text_ellipsized(dl, text, x, line, r.w - hint_w - 16, COMPOSER_FONT_PT, th.text_muted)
	draw_text_centered_y(dl, "Tab", x + w + 10, line, 12, th.text_secondary, .Medium)
}
