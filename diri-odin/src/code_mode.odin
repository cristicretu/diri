package diri

import "core:encoding/json"
import "core:strings"

// ── Code Mode (Claude) ──────────────────────────────────────────────────────
// Claude writes JavaScript that calls its tools, so one step can run several calls and filter
// their output before Claude reads it (code.claude.com/docs/en/code-mode). Each chat has its own
// setting (Store_Thread.code_mode), picked in the model picker.
//
// Claude fixes it when the session starts: a session started without it never gets it, and one
// resumed without the flag leaves it for good (a {"type":"repl-mode","left":true} record). So the
// setting is chosen before the chat's first Claude turn, locked after, and sent on every turn.
//
// Verified on Claude Code 2.1.346:
//   - `claude -p` reads it only from --settings; the shell variable alone does nothing there.
//   - No consent is needed: the terminal's "turn on Code Mode" screen is for interactive sessions.
//   - REPL never appears in the init tool list and the stream names the calls inside the code
//     (Bash, Read). The session file's first record, {"type":"repl-mode","replMode":true}, is the
//     proof that it is on.

CODE_MODE_SETTINGS :: `{"env":{"CLAUDE_CODE_EXPERIMENTAL_CODE_MODE":"1"}}`

// The home composer's pick for the next new chat.
g_code_mode_draft: bool

// Once Claude has a session for the chat (or a turn is starting one), the setting can't change.
code_mode_locked :: proc(th: ^Store_Thread) -> bool {
	return th != nil && (len(th.claude_sid) > 0 || len(th.fork_from_sid) > 0 || th.running)
}

// Claude argv: the --settings that turn it on.
code_mode_args :: proc(on: bool) -> []string {
	@(static, rodata) args := [2]string{"--settings", CODE_MODE_SETTINGS}
	return on ? args[:] : nil
}

// ── State ───────────────────────────────────────────────────────────────────

code_mode_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.code_mode = json_obj_bool(tobj, "code_mode", false)
}

code_mode_write_thread_json :: proc(sb: ^strings.Builder, th: ^Store_Thread) {
	if th.code_mode do strings.write_string(sb, `,"code_mode":true`)
}

// New thread from a send: the setting the composer showed.
code_mode_daemon_new_thread :: proc(th: ^Store_Thread, obj: json.Object) {
	th.code_mode = json_obj_bool(obj, "code_mode", false)
}

// {"op":"set_code_mode","thread_id","on"}: ignored once the chat's Claude session exists.
code_mode_daemon_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	on := json_obj_bool(obj, "on", false)
	if code_mode_locked(th) || th.code_mode == on do return
	th.code_mode = on
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

daemon_client_set_code_mode :: proc(c: ^Daemon_Client, thread_id: string, on: bool) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_code_mode","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, on ? `,"on":true}` : `,"on":false}`)
	return daemon_client_write_line(c, strings.to_string(sb))
}

// daemon_client_send_prompt: a new chat carries the composer's pick, like perm_ui_write_send. An
// instant send's provisional thread is already in the store, so it carries the pick made at Enter.
code_mode_write_send :: proc(sb: ^strings.Builder, c: ^Daemon_Client, thread_id: string) {
	on := g_code_mode_draft
	if p := send_instant_find(c, thread_id); p != nil {
		on = p.code_mode
	} else if len(thread_id) > 0 && store_find_thread(&c.state, thread_id) >= 0 {
		return
	}
	if on do strings.write_string(sb, `,"code_mode":true`)
}

// ── Model picker ────────────────────────────────────────────────────────────

// What the picker shows for the open chat, or for the next new one.
code_mode_current :: proc(app: ^App_State) -> (on, locked: bool) {
	live := app_active_store_thread(app)
	if live == nil do return g_code_mode_draft, false
	if p := send_instant_find(&app.client, live.id); p != nil do return p.code_mode, false
	return live.code_mode, code_mode_locked(live)
}

code_mode_toggle :: proc(app: ^App_State) {
	on, locked := code_mode_current(app)
	if locked do return
	live := app_active_store_thread(app)
	if live == nil {
		g_code_mode_draft = !on
		return
	}
	if p := send_instant_find(&app.client, live.id); p != nil {
		p.code_mode = !on // not created yet: goes with its first prompt
		return
	}
	if daemon_client_connected(&app.client) do _ = daemon_client_set_code_mode(&app.client, live.id, !on)
	live.code_mode = !on // optimistic; the state broadcast confirms
}
