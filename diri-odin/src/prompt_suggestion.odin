package diri

import "core:encoding/json"
import "core:fmt"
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

// The chat has one, and nothing in the chat itself is in its way. `provider`: its composer's.
prompt_suggestion_stands :: proc(th: ^Store_Thread, provider: Agent_Provider) -> bool {
	if th == nil || len(th.suggestion) == 0 || th.running || len(th.queued) > 0 || len(th.last_error) > 0 do return false
	p, answered := th.last_provider.?
	return !answered || p == provider
}

prompt_suggestion_visible :: proc(app: ^App_State, th: ^Store_Thread) -> bool {
	if !prompt_suggestion_stands(th, model_current(app).provider) do return false
	if app.composer_field.len != 0 || app.composer_field.marked_len != 0 || len(app.composer_attachments) != 0 do return false
	if g_cq.n > 0 || app.mention_popup.open || g_msg_act.edit_mi >= 0 || app.beh.overlay_count != 0 do return false
	_, answering := ask_ui_placeholder(app)
	return !answering
}

// Tab, or Right in the empty composer as in a terminal's autosuggest, puts it in the composer to
// edit; nothing is sent. Esc dismisses it. Right only while the composer has focus: elsewhere the
// arrow belongs to whatever is focused. The composer is empty, so its end is the caret either way.
prompt_suggestion_key :: proc(app: ^App_State, th: ^Store_Thread, ev: Event) -> bool {
	if ev.mods != 0 || !prompt_suggestion_visible(app, th) do return false
	accept := ev.key == .Tab || ev.key == .Right && app.beh.focused_id == ID_COMPOSER_INPUT
	if !accept && ev.key != .Escape do return false
	if accept {
		app.beh.focused_id = ID_COMPOSER_INPUT
		_ = field_append_text(&app.composer_field, th.suggestion)
	}
	delete(th.suggestion)
	th.suggestion = ""
	return true
}

// The switch for this agent was turned off: no suggestion of its stays on screen. A thread whose
// last reply has no known agent loses its suggestion too.
prompt_suggestion_clear_for :: proc(st: ^Store_State, provider: Agent_Provider) {
	for &th in st.threads {
		if len(th.suggestion) == 0 do continue
		if p, known := th.last_provider.?; known && p != provider do continue
		delete(th.suggestion)
		th.suggestion = ""
	}
}

// In a composer that is drawn already, whose words are in `r`.
prompt_suggestion_draw_over :: proc(dl: ^Draw_List, r: Rect, text: string, th: ^Theme) {
	tok := glass_overlay_begin(dl, 0)
	prompt_suggestion_draw(dl, r, text, th)
	glass_overlay_end(dl, tok)
}

prompt_suggestion_draw :: proc(dl: ^Draw_List, r: Rect, text: string, th: ^Theme) {
	line := Rect{r.x, r.y, r.w, COMPOSER_LINE_H}
	hint_w := measure_text("Tab", 12, .Medium)
	x := r.x // where typed text starts, so taking it moves nothing
	w := draw_text_ellipsized(dl, text, x, line, r.w - hint_w - 11, COMPOSER_FONT_PT, th.text_muted)
	draw_text_centered_y(dl, "Tab", x + w + 10, line, 12, th.text_secondary, .Medium)
}

// Only request predictions for interactive local chats. Recheck on delivery because a
// queued follow-up or a pending question takes priority over a prediction.
// Claude's come from a small request of their own (suggest_claude.odin). Codex's is one more request that
// reads the whole conversation, nearly all of it from the cache.
prompt_suggestion_enabled :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider = .Acp) -> bool {
	if !prompt_suggestion_provider_on(&d.state.prefs, provider) do return false
	return len(d.clients) > 0 && len(th.host) == 0 && len(th.parent_id) == 0 && !th.closed_bg &&
	       len(th.event_route_id) == 0 && len(th.turn_by) == 0 && len(th.queued) == 0 &&
	       len(th.pending_ask.id) == 0 && len(th.tool_approvals) == 0
}

// The switch in Settings › General › Agents. Both are on unless turned off. ACP agents
// have no switch: agy 1.6 never answered the request, which costs nothing.
prompt_suggestion_provider_on :: proc(p: ^Store_Prefs, provider: Agent_Provider) -> bool {
	#partial switch provider {
	case .Claude: return p.prompt_suggestions
	case .Codex:  return !p.codex_suggestions_off
	}
	return true
}

prompt_suggestion_emit :: proc(d: ^Daemon, job: ^Daemon_Job, raw: string) {
	if job.stopped_by_user || job.limit.hit || live_unread(job) > 0 do return
	i := store_find_thread(&d.state, job.thread_id)
	if i < 0 || !prompt_suggestion_fits(d, &d.state.threads[i], job.provider, job.msg_idx) do return
	prompt_suggestion_send(d, job.thread_id, job.msg_idx, raw)
}

// Whether a prediction made after the reply at `msg_idx` still has a place in the composer.
prompt_suggestion_fits :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider, msg_idx: int) -> bool {
	if !prompt_suggestion_enabled(d, th, provider) || th.running || len(th.last_error) > 0 do return false
	return msg_idx >= 0 && msg_idx == len(th.messages) - 1 && !th.messages[msg_idx].from_user
}

prompt_suggestion_send :: proc(d: ^Daemon, thread_id: string, msg_idx: int, raw: string) {
	s := prompt_suggestion_text(raw)
	if len(s) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"prompt_suggestion","thread_id":`)
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, `,"msg_idx":%d,"text":`, msg_idx)
	json_write_str(&sb, s)
	strings.write_byte(&sb, '}')
	for &c in d.clients do if daemon_client_hears(&c) do _ = daemon_send_line(c.fd, strings.to_string(sb))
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
