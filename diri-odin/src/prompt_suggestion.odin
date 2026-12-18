package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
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
	if p, answered := th.last_provider.?; answered && p != model_current(app).provider do return false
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

// Trivial greetings/acks don't warrant an extra prompt-prediction model call or turn linger.
prompt_suggestion_trivial :: proc(th: ^Store_Thread) -> bool {
	if th == nil do return false
	last := ""
	for &m in th.messages {
		if m.from_user do last = m.text
	}
	p := strings.trim_right(strings.trim_space(last), "!.?,:; ")
	if len(p) == 0 || len(p) > 20 do return false
	low := strings.to_lower(p, context.temp_allocator)
	switch low {
	case "hi", "hello", "hey", "yo", "sup", "ping", "ok", "okay", "k", "thanks", "thank you", "thx", "ty", "bye", "good morning", "good evening":
		return true
	}
	return false
}

// Only request predictions for interactive local chats with substantive prompts. Recheck on
// delivery because a queued follow-up or a pending question takes priority over a prediction.
// Claude runs a full-context prediction turn (~14K tokens) and holds the CLI alive 5 s, so
// Claude predictions are opt-in via prefs.prompt_suggestions.
prompt_suggestion_enabled :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider = .Acp) -> bool {
	if provider == .Claude && !d.state.prefs.prompt_suggestions do return false
	if os.get_env("DIRI_NO_SUGGESTIONS", context.temp_allocator) == "1" do return false
	if prompt_suggestion_trivial(th) do return false
	return len(d.clients) > 0 && len(th.host) == 0 && len(th.parent_id) == 0 && !th.closed_bg &&
	       len(th.event_route_id) == 0 && len(th.turn_by) == 0 && len(th.queued) == 0 &&
	       len(th.pending_ask.id) == 0 && len(th.tool_approvals) == 0
}

prompt_suggestion_emit :: proc(d: ^Daemon, job: ^Daemon_Job, raw: string) {
	s := prompt_suggestion_text(raw)
	if len(s) == 0 || job.stopped_by_user || job.limit.hit || live_unread(job) > 0 do return
	i := store_find_thread(&d.state, job.thread_id)
	if i < 0 do return
	th := &d.state.threads[i]
	if !prompt_suggestion_enabled(d, th, job.provider) || th.running || len(th.last_error) > 0 do return
	if job.msg_idx < 0 || job.msg_idx != len(th.messages)-1 || th.messages[job.msg_idx].from_user do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"prompt_suggestion","thread_id":`)
	json_write_str(&sb, job.thread_id)
	fmt.sbprintf(&sb, `,"msg_idx":%d,"text":`, job.msg_idx)
	json_write_str(&sb, s)
	strings.write_byte(&sb, '}')
	for &c in d.clients do _ = daemon_send_line(c.fd, strings.to_string(sb))
}

// ACP can send a replacement list before session/prompt returns. An empty list
// withdraws the prediction. Never turn images or resource references into text.
acp_suggestion_text :: proc(update: json.Object) -> string {
	items, _ := update["suggestions"].(json.Array)
	for item in items {
		entry := item.(json.Object) or_continue
		blocks := entry["prompt"].(json.Array) or_continue
		sb := strings.builder_make(context.temp_allocator)
		valid := true
		for block in blocks {
			part, ok := block.(json.Object)
			if !ok || json_obj_str(part, "type", "") != "text" {
				valid = false
				break
			}
			strings.write_string(&sb, json_obj_str(part, "text", ""))
			if strings.builder_len(sb) > 240 {
				valid = false
				break
			}
		}
		if valid {
			if s := prompt_suggestion_text(strings.to_string(sb)); len(s) > 0 do return s
		}
	}
	return ""
}
