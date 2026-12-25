package diri

// ACP permission requests (Gemini via `agy acp`, and every other ACP agent) on the same approval
// card as Claude's (approvals.odin, approvals_ui.odin). Installed as the approval_hook.odin hooks
// when the daemon starts.
//
// A request is decided the way a Claude one is (approval_auto_decision): a saved "Always" rule for
// the project allows it, Plan denies it, Full access allows it, Auto-edit allows edits; anything
// else becomes a card. ACP agents offer only allow_once / reject_once in practice, so "Always"
// saves the rule here and answers allow_once.

import "core:encoding/json"
import "core:strings"

approvals_acp_install :: proc() {
	g_approval_hooks = {ask = approvals_acp_ask, withdraw = approvals_acp_withdraw}
}

@(private = "file")
approvals_acp_input :: proc(raw: string) -> json.Object {
	if len(raw) == 0 do return nil
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	return o
}

approvals_acp_ask :: proc(d: ^Daemon, req: ^Approval_Hook_Request) -> bool {
	tidx := store_find_thread(&d.state, req.thread_id)
	ji := daemon_find_job(d, req.thread_id)
	if tidx < 0 || ji < 0 {
		req.decided, req.choice = true, .Reject_Once
		return false
	}
	th := &d.state.threads[tidx]
	tool := len(req.rule_tool) > 0 ? req.rule_tool : req.tool_kind
	input := approvals_acp_input(req.rule_input)
	project := approval_project_for(&d.state, th)
	mode := perm_mode_effective(d.jobs[ji].provider, perm_mode_for_thread(&d.state, th)) // Auto without a classifier = Full access
	// A refusal from the agent's own reviewer (Codex auto-review) is never re-answered by a saved
	// rule: allowing it asks for a retry the reviewer sees again, and a rule would loop with it.
	switch req.always_ask ? Approval_Auto.Ask : approval_auto_decision(&d.state, project, mode, tool, input) {
	case .Allow:
		req.decided, req.choice = true, .Allow_Once
		return false
	case .Deny:
		req.decided, req.choice = true, .Reject_Once
		return false
	case .Ask:
	}
	if len(th.tool_approvals) >= APPROVAL_MAX_QUEUE {
		req.decided, req.choice = true, .Reject_Once
		return false
	}
	rule_label := ""
	if r, ok := approval_rule_for(tool, input); ok && len(project) > 0 && !req.no_always do rule_label = approval_rule_button(r)
	preview, preview_path := approval_build_preview(tool, input)
	if len(preview) == 0 && tool == "Bash" do preview = req.detail
	append(&th.tool_approvals, Tool_Approval{
		id           = strings.clone(req.request_id),
		tool         = strings.clone(tool),
		title        = strings.clone(req.title),
		detail       = strings.clone(req.detail),
		reason       = strings.clone(req.reason),
		rule_label   = strings.clone(rule_label),
		preview      = strings.clone(preview),
		preview_path = strings.clone(preview_path),
		input        = strings.clone(req.rule_input),
		msg_idx      = d.jobs[ji].msg_idx,
		created_at   = diri_now_unix(),
		seq          = approval_next_seq(),
		acp          = true,
	})
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

// The card is gone without an answer (turn stopped, agent exited).
approvals_acp_withdraw :: proc(d: ^Daemon, thread_id, request_id: string) {
	tidx := store_find_thread(&d.state, thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	for &a, i in th.tool_approvals {
		if a.acp && a.id == request_id {
			approvals_settle(d, th, i, .Gone)
			daemon_save_state(d)
			daemon_broadcast_state(d)
			return
		}
	}
}

// approvals_settle's answer for an ACP request.
approvals_acp_answer :: proc(d: ^Daemon, thread_id, request_id: string, dec: Approval_Decision, denied: bool, note := "") {
	choice := Approval_Hook_Choice.Allow_Once
	if denied do choice = .Reject_Once
	_ = approval_hook_answer(d, thread_id, request_id, choice, "", note)
}
