package diri

// Gemini chats run `agy acp` through the ACP driver (acp_driver.odin), so Gemini can stop and
// ask before a tool runs, the way Claude does. `agy -p` could not: in print mode agy soft-denies
// every tool that needs a confirmation ("Print mode: soft-denying tool confirmation McpTool"),
// so computer use and Diri's tools failed silently.
//
// What a turn sends (verified against agy 1.5.26–1.6.4):
//   agy acp [--add-dir <dir>]... [--dangerously-skip-permissions]   (Full access only)
//   initialize -> session/fork <fork_from_sid> | session/resume <gemini_sid> (when advertised)
//              | session/load <gemini_sid> | session/new
//     {cwd, additionalDirectories, mcpServers: diri, computer use,
//      _meta: {antigravity: {eagerMcpServers: ["diri", "diri-computer-use"]}}}  (agy >= 1.5.26)
//   -> session/set_model <model + effort variant, e.g. gemini-4-neon-high>
//   -> session/set_mode  default | accept-edits | plan
//   -> session/prompt
//
// `initialize` keeps `fs.readTextFile: false` so agy keeps its native multimodal `read_file` tool
// (images, PDFs, code, respecting `additionalDirectories` + `--add-dir`) and avoids agy's
// uncompleted subagent `client_view_file` bug. If `fs/read_text_file` is ever requested anyway on
// a Gemini session, the driver serves it scoped strictly to `cwd` + `additionalDirectories`
// (symlink-resolved, UTF-8, 8 MiB limit).
//
// `session/request_permission` with `toolCallId` starting with `interaction_` routes directly to
// Diri's AskUserQuestion card (ask_user.odin) and is never auto-approved in Full access.
// `Run update_steps` tool calls are converted into Diri's live Plan checklist (agent_events.odin).
// Silent upstream failures (QUOTA_EXHAUSTED, VALIDATION_REQUIRED, INVALID_MEDIA / media budget /
// thinking signature poisoning, stream idle timeout / transport EOF) are detected from both warning
// chunks and agy's read-only SQLite session log (gemini_acp_protocol.odin).
// session/load takes the conversation ids `agy -p` wrote, so existing Gemini threads keep their
// history. session/request_permission offers allow_once / reject_once and goes to the approval
// card (approvals_acp.odin):
//   Ask, Auto  mode default        agy asks before edits, commands and MCP tools: every one is a card
//   Auto-edit  mode accept-edits   agy approves workspace edits itself; commands and MCP tools ask
//   Full       --dangerously-skip-permissions: nothing asks
//   Plan       mode plan           anything that asks is denied
// Diri's MCP servers go in session/new|load "mcpServers", never in agy's user config: agy answers
// session/new|load only once those servers have listed their tools (or after its own ~5 s
// per-server limit), so the reply is the readiness signal and the prompt follows it at once.
// Servers from the user config (~/.gemini/config/mcp_config.json) load in the background after
// the reply instead: a prompt sent straight away missed them in 3 of 3 runs when one took 1.5 s
// to list, while session servers were there in every run, new and load alike (agy 1.5.26, fake
// Gemini API, scratch HOME). An entry an older Diri wrote to the user config with the same name
// still takes the calls; the session entry still gates the prompt.
//
// Remote Gemini chats (th.host) still run `agy -p`: the ACP driver is local only. There a tool
// step is named, and a denial reads as one (agy_stream_tool_step).

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

// agy's ACP session mode for a Diri permission mode ("" = leave agy's default).
gemini_acp_mode :: proc(m: Perm_Mode) -> string {
	switch perm_mode_effective(.Gemini, m) {
	case .Unset, .Auto_Edit: return "accept-edits"
	case .Ask, .Auto:        return "default"
	case .Plan:              return "plan"
	case .Full:              return "" // Full access: --dangerously-skip-permissions on the argv
	}
	return "default"
}

// `agy acp` argv (nil-terminated, temp-allocated). Attachment folders are added to the workspace
// so agy can read the files, as `--add-dir` did for `agy -p`.
gemini_acp_argv :: proc(attachments: []string, perm: Perm_Mode, extra_args: []string = nil, allocator := context.temp_allocator) -> [dynamic]cstring {
	argv := make([dynamic]cstring, 0, 8 + len(extra_args), allocator)
	append(&argv, cstring("agy"), cstring("acp"))
	seen := make([dynamic]string, 0, 4, context.temp_allocator)
	has_office := false
	outer: for p in attachments {
		if attachment_is_office(p) do has_office = true
		norm := strings.trim_right(p, "/\\")
		sl := max(strings.last_index_byte(norm, '/'), strings.last_index_byte(norm, '\\'))
		if sl <= 0 do continue
		dir := norm[:sl]
		for s in seen do if s == dir do continue outer
		append(&seen, dir)
		append(&argv, cstring("--add-dir"), strings.clone_to_cstring(dir, allocator))
	}
	if has_office {
		cdir := office_text_cache_dir(context.temp_allocator)
		if len(cdir) > 0 {
			dup := false
			for s in seen do if s == cdir { dup = true; break }
			if !dup do append(&argv, cstring("--add-dir"), strings.clone_to_cstring(cdir, allocator))
		}
	}
	for ea in extra_args {
		if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
	}
	if perm_mode_effective(.Gemini, perm) == .Full do append(&argv, cstring("--dangerously-skip-permissions"))
	append(&argv, nil)
	return argv
}

// Right after acp_job_begin on a Gemini job: what to set before the prompt.
gemini_acp_job_setup :: proc(job: ^Daemon_Job, spec: Model_Spec, perm: Perm_Mode) {
	r := job.acp
	if r == nil do return
	r.provider = .Gemini
	delete(r.set_model)
	delete(r.set_mode)
	r.set_model = model_is_cli_default(spec.id) ? "" : strings.clone(model_effort_variant_id(spec, spec.effort))
	r.set_mode = strings.clone(gemini_acp_mode(perm))
}

// One `agy -p` tool step_update: named after the tool, upgraded in place from ACTIVE to its end
// state, "Denied: …" when agy's permission check refused it.
agy_stream_tool_step :: proc(ev: ^Stream_Event, sobj: json.Object, allocator := context.temp_allocator) {
	info, _ := sobj["tool_info"].(json.Object)
	params, _ := info["parameters"].(json.Object)
	name := json_obj_str(sobj, "tool_name", json_obj_str(info, "name", ""))
	label := agy_tool_label(name, params, context.temp_allocator)
	if json_obj_str(sobj, "state", "") == "ERROR" {
		emsg := ""
		if eo, ok := info["error"].(json.Object); ok do emsg = json_obj_str(eo, "message", "")
		label = agy_error_is_denial(emsg) ? fmt.tprintf("Denied: %s", label) : fmt.tprintf("Failed: %s", label)
	}
	ev.new_block = true
	ev.has_tool_use = true
	ev.tool_uses[0] = Stream_Tool_Use{
		id    = fmt.aprintf("agy-step-%d", json_obj_int(sobj, "step_index", 0), allocator = allocator),
		label = strings.clone(label, allocator),
	}
	ev.tool_use_count = 1
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_gemini_acp_argv_and_modes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	argv := gemini_acp_argv({"/tmp/a/x.png", "/tmp/a/y.png", "/tmp/b/z.txt"}, .Auto_Edit)
	got := make([dynamic]string, 0, 8, context.temp_allocator)
	for a in argv do if a != nil do append(&got, string(a))
	testing.expect_value(t, strings.join(got[:], " ", context.temp_allocator), "agy acp --add-dir /tmp/a --add-dir /tmp/b")
	full := gemini_acp_argv(nil, .Full)
	testing.expect_value(t, string(full[len(full) - 2]), "--dangerously-skip-permissions")
	unset := gemini_acp_argv(nil, .Unset)
	testing.expect_value(t, string(unset[len(unset) - 2]), "--dangerously-skip-permissions")
	testing.expect_value(t, gemini_acp_mode(.Unset), "") // default is Full access
	testing.expect_value(t, gemini_acp_mode(.Auto), "default") // Auto falls back safely to Ask first
	testing.expect_value(t, gemini_acp_mode(.Auto_Edit), "accept-edits")
	av := gemini_acp_argv(nil, .Auto)
	for a in av do testing.expect(t, a == nil || string(a) != "--dangerously-skip-permissions", "Auto must not skip permissions")
	testing.expect_value(t, gemini_acp_mode(.Ask), "default")
	testing.expect_value(t, gemini_acp_mode(.Plan), "plan")
	testing.expect_value(t, gemini_acp_mode(.Full), "")
	// Ask is a real mode for Gemini now: it stops to ask instead of running read-only.
	testing.expect(t, perm_mode_supported(.Gemini, .Ask))
	testing.expect_value(t, perm_mode_fallback_note(.Gemini), "")
}

// The `agy -p` stream (remote chats): the step that used to read "tool" is named, and a soft
// denial shows as denied with a plain line instead of an empty, successful-looking turn.
@(test)
test_agy_print_mode_denial_is_visible :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	active := `{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"call_mcp_tool","tool_info":{"name":"call_mcp_tool","parameters":{"Arguments":{"app":"Safari"},"ServerName":"diri-computer-use","ToolName":"open_app"}}}}`
	ev, ok := parse_provider_stream_line(.Gemini, active)
	testing.expect(t, ok)
	testing.expect(t, ev.has_tool_use)
	testing.expect_value(t, ev.tool_uses[0].label, "Computer use · open app")
	denied := `{"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,"state":"ERROR","step_type":"tool","tool_name":"call_mcp_tool","tool_info":{"name":"call_mcp_tool","parameters":{"ServerName":"diri-computer-use","ToolName":"open_app"},"error":{"type":"TOOL_ERROR","message":"permission check failed for mcp \"diri-computer-use/open_app\": user denied permission for mcp(diri-computer-use/open_app)"}}}}`
	ev2, _ := parse_provider_stream_line(.Gemini, denied)
	testing.expect_value(t, ev2.tool_uses[0].label, "Denied: Computer use · open app")
	testing.expect_value(t, ev2.tool_uses[0].id, ev.tool_uses[0].id) // same step, relabelled in place
	result := `{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"","denied_actions":[{"action":"mcp","display_name":"McpTool"}]}}`
	ev3, _ := parse_provider_stream_line(.Gemini, result)
	testing.expect_value(t, ev3.error_text, "Gemini wasn't allowed to use this tool.")
}

// Match agy's two model error formats, never an arbitrary 404 in tool output.
gemini_model_missing :: proc(msg: string) -> bool {
	detail := strings.trim_prefix(msg, "generating and executing: ")
	return detail == "NOT_FOUND (code 404): Requested entity was not found." ||
	       strings.has_prefix(detail, "Error 404, Message: Requested entity was not found., Status: NOT_FOUND")
}
