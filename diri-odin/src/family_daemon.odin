package diri

import "core:encoding/json"
import "core:strings"

// ── The person and an agent their chat sent (daemon) ─────────────────────────
//
// family_send: words for one agent, written in the chat of the agent that opened it. They are shown
// there, its answer comes back under them, and its own chat has both. What it was doing for its
// parent it still does: that result still goes to the parent's agent.
// family_continue: goes on with what it was doing when it was stopped.

FAM_CONTINUE_PROMPT :: "Continue where you stopped."

// On a message in an agent's own chat: it is from its parent's agent, or it is another session's
// `steer`, not from the person. `parent_thread_id` is the sender, whose name is beside the bubble.
fam_from_mention :: proc(th: ^Store_Thread, by: string, steer := false) -> Message_Mention_Info {
	if len(by) == 0 || (by != th.parent_id && !steer) do return {}
	return {direct = true, parent_thread_id = strings.clone(by)}
}

fam_is_from_parent :: proc(m: ^Store_Message) -> bool {
	return m.from_user && m.mention.direct && len(m.mention.child_thread_id) == 0
}

daemon_fam_op :: proc(d: ^Daemon, op: string, obj: json.Object) {
	child := strings.clone(json_obj_str(obj, "child_session_id", ""), context.temp_allocator)
	ci := store_find_thread(&d.state, child)
	if ci < 0 || len(d.state.threads[ci].parent_id) == 0 do return
	ch := &d.state.threads[ci]
	parent := strings.clone(ch.parent_id, context.temp_allocator)
	spec := chat_spec(ch) // chat_effort.odin
	cwd := strings.clone(ch.cwd, context.temp_allocator)
	if op == "family_continue" {
		if daemon_find_job(d, child) >= 0 && ch.running do return
		_ = daemon_submit(d, ci, spec, FAM_CONTINUE_PROMPT, cwd, nil, by = len(ch.task_by) > 0 ? parent : "")
		return
	}
	prompt := strings.clone(strings.trim_space(json_obj_str(obj, "prompt", "")), context.temp_allocator)
	if len(prompt) == 0 || json_obj_str(obj, "parent_session_id", "") != parent do return
	atts := daemon_extract_attachments(obj, context.temp_allocator)
	task := strings.clone(ch.task_by, context.temp_allocator)
	busy := ch.running && ch.turn_by == parent
	waits := live_choose(d, ch, spec, cwd, true) == .Queue
	if pi := store_find_thread(&d.state, parent); pi >= 0 {
		pth := &d.state.threads[pi]
		if bi := group_find_pending(pth, child); bi >= 0 && !waits {
			txt, worked := group_child_text(ch)
			group_settle_block(&pth.messages[bi], len(txt) > 0 ? txt : STEERED_TEXT, worked, "")
		}
		msg := Store_Message{
			from_user = true,
			model_id  = strings.clone(spec.id),
			text      = strings.clone(prompt),
			mention   = Message_Mention_Info{
				sender_model_id  = strings.clone("user"),
				reply_to_sender  = strings.clone("You"),
				child_thread_id  = strings.clone(child),
				parent_thread_id = strings.clone(parent),
				is_cross_agent   = true,
				direct           = true,
			},
		}
		for a in atts do append(&msg.attachments, strings.clone(a))
		msg.att_refs = att_refs_for(prompt, len(msg.attachments)) // inline_images.odin
		append(&pth.messages, msg)
		preview := prompt
		if len(preview) > 72 do preview = clip_utf8(preview, 72)
		group_post_block(pth, child, spec.id, "You", preview, diri_now_unix())
		pth.messages[len(pth.messages) - 1].mention.direct = true
		pth.updated_at = diri_now_unix()
	}
	_ = daemon_submit(d, ci, spec, prompt, cwd, atts, true)
	if ci = store_find_thread(&d.state, child); ci >= 0 && busy do group_task_from(&d.state.threads[ci], task) // still its parent's work
	daemon_save_state(d)
	daemon_broadcast_state(d)
}
