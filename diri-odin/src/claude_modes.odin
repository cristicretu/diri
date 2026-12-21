package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// ── Ultracode and Fast (Claude) ─────────────────────────────────────────────
// Two settings of a chat, picked beside its model. Ultracode: Claude plans big tasks as workflows
// and runs them with several agents, at any reasoning level. Fast: the same model, answering sooner,
// paid with usage credits.
//
// Unlike Code Mode, both can change at any point of a chat. They go with the next message: in
// --settings when it starts a process, else to the running one.
//
// Verified on Claude Code 2.1.353 and 2.1.354, against the live CLI:
//   - Settings keys `ultracode` and `fastMode`, in --settings or an `apply_flag_settings` control
//     request. --settings counts once, so Code Mode's are in the same JSON.
//   - Without `fastMode` there, `-p` reports fast_mode_disabled_reason "sdk_opt_in_required".
//   - `get_settings` answers with applied.ultracodeAvailable; asked for on a model without it (Opus
//     4.6), Claude ignores it. `initialize` has supportsFastMode per model.
//   - Fast can start "on" and be refused by the first request: the `result` line then has
//     fast_mode_state "off" and why ("extra_usage_disabled": no usage credits).

Claude_Mode :: enum u8 {Ultracode, Fast}
Claude_Modes :: bit_set[Claude_Mode; u8]

// What the CLI reports a model can do (model_catalog.odin).
Model_Support :: enum u8 {Ultracode, Fast, Auto, Thinking_Off}
Model_Supports :: bit_set[Model_Support; u8]

MODEL_SUPPORT_NAMES := [Model_Support]string{.Ultracode = "ultracode", .Fast = "fast", .Auto = "auto", .Thinking_Off = "thinking_off"}

// Why Claude turned Fast off in this chat.
Fast_Off :: enum u8 {None, Credits, Plan, Organization, Other}
@(private = "file")
FAST_OFF_NAMES := [Fast_Off]string{.None = "", .Credits = "credits", .Plan = "plan", .Organization = "organization", .Other = "other"}

// The home composer's pick for the next new chat. Unlike Code Mode's it is for that chat only: both cost more.
g_claude_modes_draft: Claude_Modes

claude_mode_label :: proc(m: Claude_Mode) -> string {
	return m == .Ultracode ? "Ultracode" : "Fast"
}

// The name in state.json and the daemon protocol.
claude_mode_key :: proc(m: Claude_Mode) -> string {
	return m == .Ultracode ? "ultracode" : "fast_mode"
}

// The modes `spec` can run with.
claude_modes_offered :: proc(spec: Model_Spec) -> (out: Claude_Modes) {
	if spec.provider != .Claude do return
	if .Ultracode in spec.supports do out += {.Ultracode}
	if .Fast in spec.supports do out += {.Fast}
	return
}

// `spec` as a turn of `th` runs it.
claude_modes_spec :: proc(spec: Model_Spec, th: ^Store_Thread) -> Model_Spec {
	s := spec
	s.modes = th.claude_modes & claude_modes_offered(spec)
	return s
}

// Claude argv: one --settings for these and Code Mode, or nothing.
claude_settings_args :: proc(code_mode: bool, modes: Claude_Modes, allocator := context.temp_allocator) -> []string {
	if modes == {} do return code_mode_args(code_mode)
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	if code_mode {
		strings.write_string(&sb, CODE_MODE_SETTINGS[1:len(CODE_MODE_SETTINGS) - 1])
		strings.write_byte(&sb, ',')
	}
	if .Ultracode in modes do strings.write_string(&sb, `"ultracode":true`)
	if modes == {.Ultracode, .Fast} do strings.write_byte(&sb, ',')
	if .Fast in modes do strings.write_string(&sb, `"fastMode":true`)
	strings.write_byte(&sb, '}')
	args := make([]string, 2, allocator)
	args[0], args[1] = "--settings", strings.to_string(sb)
	return args
}

// The control request that gives a running Claude these modes.
claude_modes_request :: proc(modes: Claude_Modes) -> string {
	return fmt.tprintf(`{{"subtype":"apply_flag_settings","settings":{{"ultracode":%v,"fastMode":%v}}}}`, .Ultracode in modes, .Fast in modes)
}

// ── State ───────────────────────────────────────────────────────────────────

claude_modes_parse_json :: proc(o: json.Object) -> (m: Claude_Modes) {
	for mode in Claude_Mode do if json_obj_bool(o, claude_mode_key(mode), false) do m += {mode}
	return
}

fast_off_parse :: proc(s: string) -> Fast_Off {
	for name, k in FAST_OFF_NAMES do if len(name) > 0 && name == s do return k
	return .None
}

claude_modes_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.claude_modes = claude_modes_parse_json(tobj)
	th.fast_off = fast_off_parse(json_obj_str(tobj, "fast_off", ""))
}

@(private = "file")
claude_modes_write_json :: proc(sb: ^strings.Builder, modes: Claude_Modes) {
	for m in Claude_Mode do if m in modes do fmt.sbprintf(sb, `,"%s":true`, claude_mode_key(m))
}

claude_modes_write_thread_json :: proc(sb: ^strings.Builder, th: ^Store_Thread) {
	claude_modes_write_json(sb, th.claude_modes)
	if th.fast_off != .None do fmt.sbprintf(sb, `,"fast_off":"%s"`, FAST_OFF_NAMES[th.fast_off])
}

// New thread from a send: what the composer showed.
claude_modes_daemon_new_thread :: proc(th: ^Store_Thread, obj: json.Object) {
	th.claude_modes = claude_modes_parse_json(obj)
}

@(private = "file")
claude_mode_set :: proc(th: ^Store_Thread, m: Claude_Mode, on: bool) {
	if on do th.claude_modes += {m}
	else do th.claude_modes -= {m}
	if m == .Fast do th.fast_off = .None // asked for again: Claude says whether it can now
}

// {"op":"set_claude_mode","thread_id","mode","on"}: from the next message.
claude_modes_daemon_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	on := json_obj_bool(obj, "on", false)
	name := json_obj_str(obj, "mode", "")
	for m in Claude_Mode {
		if claude_mode_key(m) != name || (m in th.claude_modes) == on do continue
		claude_mode_set(th, m, on)
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
}

daemon_client_set_claude_mode :: proc(c: ^Daemon_Client, thread_id: string, m: Claude_Mode, on: bool) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_claude_mode","thread_id":`)
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, `,"mode":"%s","on":%v}}`, claude_mode_key(m), on)
	return daemon_client_write_line(c, strings.to_string(sb))
}

// daemon_client_send_prompt: a new chat carries the composer's pick, as code_mode_write_send does.
claude_modes_write_send :: proc(sb: ^strings.Builder, c: ^Daemon_Client, thread_id: string) {
	modes := g_claude_modes_draft
	if p := send_instant_find(c, thread_id); p != nil {
		modes = p.claude_modes
	} else if len(thread_id) > 0 && store_find_thread(&c.state, thread_id) >= 0 {
		return
	}
	claude_modes_write_json(sb, modes)
}

// ── Claude said no to Fast ──────────────────────────────────────────────────

// `off` = it stays off until the person does something about it. No network, or an answer still on its
// way, isn't that: the next message asks again. Neither is "cooldown", which ends by itself.
fast_off_reason :: proc(state, reason: string) -> (why: Fast_Off, off: bool) {
	if state != "off" do return
	switch reason {
	case "", "pending", "network_error", "sdk_opt_in_required": return
	case "extra_usage_disabled":            return .Credits, true
	case "free":                            return .Plan, true
	case "preference", "model_not_allowed": return .Organization, true
	}
	return .Other, true
}

fast_off_text :: proc(why: Fast_Off) -> string {
	switch why {
	case .None:         return ""
	case .Credits:      return "Claude turned Fast off: usage credits are off for your account"
	case .Plan:         return "Claude turned Fast off: it needs a paid plan"
	case .Organization: return "Claude turned Fast off: your organization doesn’t allow it"
	case .Other:        return "Claude turned Fast off: it isn’t available here"
	}
	return ""
}

// A `result` line of a turn that ran with Fast. When Claude refused it, the chat stops asking for it
// and the picker says why.
claude_modes_result :: proc(d: ^Daemon, job: ^Daemon_Job, obj: json.Object) {
	if .Fast not_in job.live.modes do return
	why, off := fast_off_reason(json_obj_str(obj, "fast_mode_state", ""), json_obj_str(obj, "fast_mode_disabled_reason", ""))
	if !off do return
	job.live.modes -= {.Fast}
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if .Fast not_in th.claude_modes do return
	th.claude_modes -= {.Fast}
	th.fast_off = why
	daemon_save_soon(d)
	daemon_state_soon(d)
}

// ── Model picker ────────────────────────────────────────────────────────────

// What the picker shows for the open chat, or for the next new one.
claude_modes_current :: proc(app: ^App_State) -> (modes: Claude_Modes, off: Fast_Off) {
	live := app_active_store_thread(app)
	if live == nil do return g_claude_modes_draft, .None
	if p := send_instant_find(&app.client, live.id); p != nil do return p.claude_modes, .None
	return live.claude_modes, live.fast_off
}

claude_mode_toggle :: proc(app: ^App_State, m: Claude_Mode) {
	modes, _ := claude_modes_current(app)
	on := m not_in modes
	live := app_active_store_thread(app)
	if live == nil {
		g_claude_modes_draft ~= {m}
		return
	}
	if p := send_instant_find(&app.client, live.id); p != nil {
		p.claude_modes ~= {m} // not created yet: goes with its first prompt
		return
	}
	if daemon_client_connected(&app.client) do _ = daemon_client_set_claude_mode(&app.client, live.id, m, on)
	claude_mode_set(live, m, on) // optimistic; the state broadcast confirms
}

claude_mode_tip :: proc(m: Claude_Mode, off: Fast_Off) -> string {
	if m == .Ultracode do return "Claude splits big tasks between several agents, which uses your limits faster"
	return off != .None ? fast_off_text(off) : "Same model, faster answers, paid with usage credits"
}
