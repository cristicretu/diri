package diri

import "core:encoding/json"
import "core:strings"

// ── A chat's own effort ─────────────────────────────────────────────────────
// Every chat keeps the level it runs each of its models at, so picking Max in one changes that chat
// and no other. The daemon stores it on the thread. effort.json (effort.odin) is what a chat starts
// with: the level the home composer last had for the model, else the agent's in Settings.
//
// Store_Thread.efforts has one "model id\tlevel\n" per model the chat has run or been switched to.

// The level the chat was given for `id`.
chat_effort_own :: proc(efforts, id: string) -> (e: Effort_Level, ok: bool) {
	rest := efforts
	for line in strings.split_lines_iterator(&rest) {
		at := strings.last_index_byte(line, '\t')
		if at < 0 || line[:at] != id do continue
		e, ok = effort_parse(line[at + 1:])
		return e, ok || line[at + 1:] == "default"
	}
	return
}

chat_effort_put :: proc(efforts: ^string, id: string, e: Effort_Level) {
	if len(id) == 0 || strings.contains_any(id, "\t\r\n") do return
	sb := strings.builder_make()
	rest := efforts^
	for line in strings.split_lines_iterator(&rest) {
		if at := strings.last_index_byte(line, '\t'); at < 0 || line[:at] == id do continue
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, id)
	strings.write_byte(&sb, '\t')
	strings.write_string(&sb, effort_key(e))
	strings.write_byte(&sb, '\n')
	delete(efforts^)
	efforts^ = strings.to_string(sb)
}

// The level a message in `th` runs at with `spec`; no chat = a new one.
chat_effort :: proc(th: ^Store_Thread, spec: Model_Spec) -> Effort_Level {
	if th != nil {
		if e, own := chat_effort_own(th.efforts, spec.id); own do return effort_clamp(spec, e)
	}
	return effort_for_spec(spec)
}

// ── Daemon ──────────────────────────────────────────────────────────────────

// The chat's model at the chat's level: for a turn nobody named a level for.
chat_spec :: proc(th: ^Store_Thread) -> Model_Spec {
	spec := model_spec_by_id(len(th.model_id) > 0 ? th.model_id : model_default_id())
	spec.effort = chat_effort(th, spec)
	return spec
}

// Gives the chat a level for `spec`, and a Codex chat a speed, if it has none, so what is picked elsewhere later doesn't reach it.
chat_effort_pin :: proc(th: ^Store_Thread, spec: Model_Spec) -> bool {
	sped := chat_speed_pin(th, spec) // codex_modes.odin
	if _, own := chat_effort_own(th.efforts, spec.id); own do return sped
	e := spec.effort
	if e == .Default {
		effort_reload() // the app may have written it since
		e = effort_remembered(spec)
	}
	chat_effort_put(&th.efforts, spec.id, e)
	return true
}

// Chats from before they had levels keep the one they show now.
chat_efforts_daemon_boot :: proc(d: ^Daemon) -> (changed: bool) {
	for &th in d.state.threads {
		spec := model_spec_by_id(len(th.model_id) > 0 ? th.model_id : model_default_id())
		if chat_effort_pin(&th, spec) do changed = true
	}
	return
}

// New thread from a send: what the composer showed. "" and no level at all are filled in by the pin.
chat_effort_daemon_new_thread :: proc(th: ^Store_Thread, obj: json.Object) {
	w := json_obj_str(obj, "effort", "")
	if e, ok := effort_parse(w); ok || w == "default" do chat_effort_put(&th.efforts, th.model_id, e)
}

// {"op":"set_thread_effort","thread_id","model_id","level"}: from the next message.
chat_effort_daemon_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	ti := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	if ti < 0 do return
	th := &d.state.threads[ti]
	id := model_spec_by_id(json_obj_str(obj, "model_id", th.model_id)).id
	w := json_obj_str(obj, "level", "")
	e, ok := effort_parse(w)
	if !ok && w != "default" do return
	if was, own := chat_effort_own(th.efforts, id); own && was == e do return
	chat_effort_put(&th.efforts, id, e)
	daemon_save_soon(d)
	daemon_state_soon(d)
}

// ── App ─────────────────────────────────────────────────────────────────────

daemon_client_set_thread_effort :: proc(c: ^Daemon_Client, thread_id, model_id: string, e: Effort_Level) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_thread_effort","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"model_id":`)
	json_write_str(&sb, model_id)
	strings.write_string(&sb, `,"level":`)
	json_write_str(&sb, effort_key(e))
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// What the composer in use runs `spec` at.
effort_current :: proc(app: ^App_State, spec: Model_Spec) -> Effort_Level {
	return chat_effort(app_active_store_thread(app), spec)
}

// The picker and the shortcuts: the open chat's level, or on the home page the next new chat's.
effort_pick :: proc(app: ^App_State, spec: Model_Spec, e: Effort_Level) {
	live := app_active_store_thread(app)
	if live == nil {
		effort_choose(spec, e)
		return
	}
	if was, own := chat_effort_own(live.efforts, spec.id); own && was == e do return
	p := send_instant_find(&app.client, live.id)
	if p != nil { // goes with its first prompt, and stays when the thread is laid over the roster again
		chat_effort_put(&p.efforts, spec.id, e)
		if model_spec_by_id(p.model_id).id == spec.id do p.effort = effort_clamp(spec, e)
	}
	if (p == nil || p.phase == .Sent || p.phase == .Resolved) && daemon_client_connected(&app.client) {
		_ = daemon_client_set_thread_effort(&app.client, p != nil && len(p.real_id) > 0 ? p.real_id : live.id, spec.id, e)
	}
	chat_effort_put(&live.efforts, spec.id, e) // optimistic; the state broadcast confirms
}
