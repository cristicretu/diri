package diri

// diri_send_message into a chat: what became of the message, and who may steer.
//
// The tool asks with {"op":"send","tool":true,...} and gets one line back:
//   {"ev":"mcp_result","ok":true,"delivery":"sent"|"steered"|"queued"[,"restarted":true]}
//   {"ev":"mcp_result","ok":false,"error":"..."}     nothing was sent and nothing is queued
// "steered" = handed to the agent during its turn; when it reads it is up to the agent
// (live_turns.odin). "restarted" = the agent had no way in, so its process was replaced.
//
// "mode":"steer" from the tool works on any other session and never waits in the queue: an
// instruction to stop that arrives after the turn misleads, and sent again it would arrive twice.
// The agent and the chat are told which session it came from: it is not the person speaking.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

AGENT_DELIVERY_UNKNOWN :: "unknown" // a daemon from before this answered nothing

AGENT_STEER_LATE :: "Not sent: the agent is between two turns. Try again."

AGENT_STEER_UNREAD :: "Your steer wasn't read: the turn ended before it arrived."

agent_send_busy :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	ji := daemon_find_job(d, th.id)
	return ji >= 0 && live_main_busy(&d.jobs[ji])
}

// `by` is a chat or a terminal Diri has.
agent_send_known :: proc(d: ^Daemon, by: string) -> bool {
	if len(by) == 0 do return false
	if store_find_thread(&d.state, by) >= 0 do return true
	_, ok := fam_row(by)
	return ok
}

// The effort of a message that names none: what the agent's process runs at, else the chat's own. The
// CLI's default would be another effort, and a process that can't go back to it is restarted (live_same_agent).
agent_send_effort :: proc(d: ^Daemon, tid: string, spec: Model_Spec) -> Effort_Level {
	ji := daemon_find_job(d, tid)
	if ji < 0 || d.jobs[ji].provider != spec.provider {
		ti := store_find_thread(&d.state, tid)
		return ti < 0 || spec.effort != .Default ? spec.effort : chat_effort(&d.state.threads[ti], spec) // chat_effort.odin
	}
	e := d.jobs[ji].live.effort
	if model_resolve_for_launch(spec).id == d.jobs[ji].model_id do return e // it runs at it, whatever the catalog knows
	return effort_clamp(spec, e)
}

// Why the tool's message can't go as asked, "" when it can. Changes nothing.
agent_send_refusal :: proc(d: ^Daemon, tid, by: string, spec: Model_Spec, cwd, extra: string, has_extra, steer: bool) -> string {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return fmt.tprintf("No such session: %s", tid) // closed since the tool looked
	if !steer do return ""
	th := &d.state.threads[ti]
	if !agent_send_known(d, by) && !daemon_child_of(d, tid, by) do return "Not sent: Diri can't tell which session this is from. Send without steer."
	if !agent_send_busy(d, th) {
		// A child's message waits for its parent like a reply (daemon_handle_send), and a steer never waits.
		if daemon_child_of(d, by, tid) && group_relay_waits(d, ti) do return "Not sent: the session isn't taking messages now. Send without steer to queue it."
	} else {
		// Codex asks and goes on working; the others stop until the person answers.
		if pending_ask_active(&th.pending_ask) && th.pending_ask.provider != "codex" do return "Not sent: the session is waiting for the user to answer a question."
		if len(th.tool_approvals) > 0 do return "Not sent: the session is waiting for the user to allow or deny a tool."
	}
	// The message's arguments count for the choice (daemon_pop_and_launch_queued does the same).
	chat_args := th.extra_args
	if has_extra do th.extra_args = extra
	choice := live_choose(d, th, spec, cwd, true)
	th.extra_args = chat_args
	if choice == .Queue do return "Not sent: the session can't take a message now without ending its subagents. Send without steer to queue it."
	return ""
}

agent_send_refused :: proc(client_fd: i32, why: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":`)
	json_write_str(&sb, why)
	strings.write_byte(&sb, '}')
	_ = daemon_send_line(client_fd, strings.to_string(sb))
}

// `busy`: its agent was in a turn when the message came.
agent_send_result :: proc(client_fd: i32, choice: Send_Choice, busy: bool) {
	delivery := "sent"
	if choice == .Queue do delivery = "queued"
	else if busy do delivery = "steered"
	_ = daemon_send_line(client_fd, fmt.tprintf(`{{"ev":"mcp_result","ok":true,"delivery":"%s"%s}}`, delivery, busy && choice == .Restart ? `,"restarted":true` : ""))
}

// The tool's side. `line` "" = no answer.
agent_send_read_result :: proc(line: string) -> (delivery: string, restarted: bool, refused: string) {
	if len(line) == 0 do return AGENT_DELIVERY_UNKNOWN, false, ""
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	o, is_obj := v.(json.Object)
	if err != .None || !is_obj do return AGENT_DELIVERY_UNKNOWN, false, ""
	if !json_obj_bool(o, "ok", false) do return "", false, json_obj_str(o, "error", "Not sent.")
	return json_obj_str(o, "delivery", AGENT_DELIVERY_UNKNOWN), json_obj_bool(o, "restarted", false), ""
}
