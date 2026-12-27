package diri

// Context compaction: the agent summarizes the conversation so far to free its context window,
// either because it is nearly full (auto) or because the person typed /compact.
//
// One step in the reply shows it, the same for every agent:
//   "Compacting the conversation"                   while it runs (status Running)
//   "Compacted the conversation · 182k → 9k tokens" when done, with the counts the agent gave
//   "Couldn't compact the conversation"             when it failed (status Failed)
// The running step is replaced in place when compaction ends, and the context meter drops to
// the size after compaction. A reply to "/compact" also says the result as its text, since a
// finished reply folds its steps away.
//
// What each agent sends (checked against Claude Code 2.1.353, codex-cli 0.172 and the Pi
// fixture):
//   Claude  {"type":"system","subtype":"status","status":"compacting"}             start
//           {"type":"system","subtype":"status","status":null,"compact_result":"success"|"failed"}
//           {"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual"|"auto",
//             "pre_tokens":N,"post_tokens":N}}                                     done
//           /compact is a stream-json user message, run by the CLI (agent_commands.odin). The
//           summary it writes back is a user frame with text only, so it never reaches the reply.
//   Codex   item/started + item/completed of an item {"type":"contextCompaction"} (codex_server.odin).
//           /compact is `thread/compact/start` {threadId}, which then runs as a turn.
//   Pi      compaction_start / compaction_end {result:{tokensBefore, estimatedTokensAfter}}
//           (pi_driver.odin). /compact is the RPC command {"type":"compact"}.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

COMPACTING_LABEL     :: "Compacting the conversation"
COMPACTED_LABEL      :: "Compacted the conversation"
COMPACT_FAILED_LABEL :: "Couldn't compact the conversation"

// The finished step's label. Token counts appear only when the agent gave both.
compaction_done_label :: proc(before, after: i64, allocator := context.temp_allocator) -> string {
	if before <= 0 || after <= 0 || after >= before do return COMPACTED_LABEL
	bb, ab: [16]u8
	return fmt.aprintf("%s · %s → %s tokens", COMPACTED_LABEL, limits_format_ctx_tokens(bb[:], before), limits_format_ctx_tokens(ab[:], after), allocator = allocator)
}

// The running compaction step of `msg`, -1 = none.
compaction_running_step :: proc(msg: ^Store_Message) -> int {
	for i := len(msg.steps) - 1; i >= 0; i -= 1 {
		if msg.steps[i] != COMPACTING_LABEL do continue
		if step_meta_at(msg.steps[:], msg.step_meta[:], i).status == .Running do return i
	}
	return -1
}

// Compaction started: one running step (twice in a row is still one).
compaction_begin :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int) {
	if msg_idx < 0 || msg_idx >= len(th.messages) do return
	msg := &th.messages[msg_idx]
	if compaction_running_step(msg) >= 0 do return
	meta := Step_Meta{kind = .Other, status = .Running}
	if msg_step_append(msg, COMPACTING_LABEL, meta) do daemon_broadcast_step(d, th.id, msg_idx, COMPACTING_LABEL, meta)
}

// Compaction ended: the running step becomes the result, or the result is added. `after` > 0
// also moves the context meter.
compaction_end :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int, before, after: i64, failed: bool) {
	if !failed && after > 0 {
		th.ctx_used_tokens = after
		if lp, ok_lp := th.last_provider.?; ok_lp {
			thread_record_provider_ctx(th, lp, after, th.ctx_window_tokens)
		}
		daemon_broadcast_context(d, th)
	}
	if msg_idx < 0 || msg_idx >= len(th.messages) do return
	msg := &th.messages[msg_idx]
	label := failed ? COMPACT_FAILED_LABEL : compaction_done_label(before, after)
	meta := Step_Meta{kind = .Other, status = failed ? .Failed : .Done}
	defer compaction_say(d, th, msg_idx, label)
	if si := compaction_running_step(msg); si >= 0 {
		delete(msg.steps[si])
		msg.steps[si] = strings.clone(label)
		msg_step_meta_set(msg, si, meta)
		daemon_broadcast_replace_step(d, th.id, msg_idx, si, label, meta)
		return
	}
	// Claude says "done" twice (status, then the boundary with the counts): upgrade the first.
	if n := len(msg.steps); n > 0 && strings.has_prefix(msg.steps[n - 1], COMPACTED_LABEL) {
		if msg.steps[n - 1] == label || label == COMPACTED_LABEL do return
		delete(msg.steps[n - 1])
		msg.steps[n - 1] = strings.clone(label)
		msg_step_meta_set(msg, n - 1, meta)
		daemon_broadcast_replace_step(d, th.id, msg_idx, n - 1, label, meta)
		return
	}
	if msg_step_append(msg, label, meta) do daemon_broadcast_step(d, th.id, msg_idx, label, meta)
}

// The person asked for it: the message before the reply is "/compact" (maybe with instructions).
compaction_was_asked :: proc(th: ^Store_Thread, msg_idx: int) -> bool {
	if msg_idx < 1 || msg_idx > len(th.messages) do return false
	p := &th.messages[msg_idx - 1]
	if !p.from_user do return false
	tr := strings.trim_space(p.text)
	if len(tr) < len("/compact") || !strings.equal_fold(tr[:len("/compact")], "/compact") do return false
	return len(tr) == len("/compact") || tr[len("/compact")] == ' ' || tr[len("/compact")] == '\n'
}

// A /compact reply has no words of its own, and a finished reply folds its steps away: the result
// is its text, so it reads "Compacted the conversation · 31k → 9.1k tokens" after the turn too.
compaction_say :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int, label: string) {
	if !compaction_was_asked(th, msg_idx) do return
	msg := &th.messages[msg_idx]
	if len(msg.text) == 0 {
		store_message_append_text(msg, label)
		daemon_broadcast_delta(d, th.id, msg_idx, label)
		return
	}
	// Claude says "done" twice; the second time it has the counts.
	if msg.text != label && (strings.has_prefix(msg.text, COMPACTED_LABEL) || msg.text == COMPACT_FAILED_LABEL) {
		delete(msg.text)
		msg.text = strings.clone(label)
		daemon_broadcast_replace_text(d, th.id, msg_idx, msg.text)
	}
}

Claude_Compaction :: enum u8 {
	None,
	Started,
	Ended,
	Failed,
}

// A Claude stream-json line about compaction. `before`/`after` from compact_metadata.
claude_compaction_parse :: proc(line: string) -> (what: Claude_Compaction, before, after: i64) {
	if !strings.contains(line, `"system"`) || !strings.contains(line, "compact") do return
	val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_o := val.(json.Object)
	if !is_o || json_obj_str(obj, "type", "") != "system" do return
	// A subagent's own compaction is not the main conversation's.
	if pv, has := obj["parent_tool_use_id"]; has {
		if _, is_null := pv.(json.Null); !is_null do return
	}
	switch json_obj_str(obj, "subtype", "") {
	case "status":
		if json_obj_str(obj, "status", "") == "compacting" do return .Started, 0, 0
		switch json_obj_str(obj, "compact_result", "") {
		case "success": return .Ended, 0, 0
		case "failed", "error": return .Failed, 0, 0
		}
	case "compact_boundary":
		if meta, ok := obj["compact_metadata"].(json.Object); ok {
			before = json_obj_i64(meta, "pre_tokens", 0)
			after = json_obj_i64(meta, "post_tokens", 0)
		}
		return .Ended, before, after
	}
	return
}

// Daemon side for Claude turns (daemon_process_job_line).
claude_compaction_line :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int, line: string) {
	what, before, after := claude_compaction_parse(line)
	switch what {
	case .None:
	case .Started: compaction_begin(d, th, msg_idx)
	case .Ended:   compaction_end(d, th, msg_idx, before, after, false)
	case .Failed:  compaction_end(d, th, msg_idx, 0, 0, true)
	}
}
