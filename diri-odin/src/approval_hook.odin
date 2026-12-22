package diri

// The seam between agent drivers that ask "may I run this tool?" and the approval UI.
//
// Drivers (today: ACP, acp_driver.odin) describe the request as a Approval_Hook_Request and hand it
// to `g_approval_hooks.ask`. The approval side (odin/approvals) installs the two hooks below at
// daemon start, shows the request, and later calls `approval_hook_answer` with the person's choice.
// It never needs to know the agent's wire format.
//
// The daemon installs approvals_acp.odin's hooks at start. With no hooks (tests), the driver allows
// once on its own.
//
// Lifetime: every string in the request is only valid during the `ask` call; clone what you keep.
// A request ends either with one `approval_hook_answer` or, when the turn stops first, with one
// `withdraw` call. Both run on the daemon thread.

import "core:encoding/json"

Approval_Hook_Choice :: enum u8 {
	Allow_Once,
	Allow_Always,
	Reject_Once,
	Reject_Always,
}

Approval_Hook_Option :: struct {
	id:     string, // the driver's option id; echo it back to pick this exact option
	label:  string, // the agent's own wording, e.g. "Allow for this session"
	choice: Approval_Hook_Choice,
}

Approval_Hook_Request :: struct {
	thread_id:  string,
	request_id: string, // unique within the thread
	provider:   Agent_Provider,
	agent:      string, // display name of the agent asking, e.g. "Cursor"
	tool_kind:  string, // read | edit | delete | move | search | execute | think | fetch | other
	title:      string, // the agent's description of the call, e.g. "Run npm test"
	detail:     string, // command line or file path, when the agent sent one
	options:    []Approval_Hook_Option,
	// The call in approval-rule terms (approvals.odin): "Bash" + {"command"}, "Edit" + {"file_path"},
	// "mcp__<server>__<tool>" + its arguments, else the agent's own kind.
	rule_tool:  string,
	rule_input: string, // JSON object
	// Set by `ask` when it decides at once (returns false): the driver answers with this choice.
	decided:    bool,
	choice:     Approval_Hook_Choice,
	reason:     string, // the agent's own words for why it asks ("" = none)
	no_always:  bool,   // the card offers Allow once / Deny only
	always_ask: bool,   // the agent's own reviewer already refused it: no saved rule or mode answers for the person
}

Approval_Hooks :: struct {
	// Return true to take the request (answer it later); false lets the driver decide now.
	ask:      proc(d: ^Daemon, req: ^Approval_Hook_Request) -> bool,
	// The request is gone without an answer (turn stopped, agent exited, daemon upgrade): drop its card.
	withdraw: proc(d: ^Daemon, thread_id, request_id: string),
}

g_approval_hooks: Approval_Hooks

// The person's answer. `option_id` picks an exact option and wins over `choice` when it matches.
// Returns false when the request is no longer open.
// `note` is the person's words with a denial; drivers that can pass it on do (codex_server.odin).
approval_hook_answer :: proc(d: ^Daemon, thread_id, request_id: string, choice: Approval_Hook_Choice, option_id := "", note := "") -> bool {
	if acp_permission_answer(d, thread_id, request_id, choice, option_id) do return true // acp_driver.odin
	return codex_server_permission_answer(d, thread_id, request_id, choice, note) // codex_server.odin
}

approval_hook_choice_parse :: proc(s: string) -> (Approval_Hook_Choice, bool) {
	switch s {
	case "allow_once":    return .Allow_Once, true
	case "allow_always":  return .Allow_Always, true
	case "reject_once":   return .Reject_Once, true
	case "reject_always": return .Reject_Always, true
	}
	return .Reject_Once, false
}

approval_hook_choice_wire :: proc(c: Approval_Hook_Choice) -> string {
	switch c {
	case .Allow_Once:    return "allow_once"
	case .Allow_Always:  return "allow_always"
	case .Reject_Once:   return "reject_once"
	case .Reject_Always: return "reject_always"
	}
	return "reject_once"
}

// Client op {"op":"approval_hook_answer","thread_id","request_id","choice":"allow_once",
// "option_id"?}: lets any app or test answer without linking against the approval UI.
daemon_handle_approval_hook_op :: proc(d: ^Daemon, obj: json.Object) {
	c, ok := approval_hook_choice_parse(json_obj_str(obj, "choice", ""))
	if !ok && len(json_obj_str(obj, "option_id", "")) == 0 do return
	_ = approval_hook_answer(d, json_obj_str(obj, "thread_id", ""), json_obj_str(obj, "request_id", ""), c, json_obj_str(obj, "option_id", ""))
}

