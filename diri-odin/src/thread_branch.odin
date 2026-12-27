package diri

// Message actions that change history: edit / retry (rewind in place and resend), fork (new
// thread with the history up to a message) and revert (rewind + restore the work tree from the
// per-turn checkpoint, checkpoints.odin).
//
// A Claude chat forked at its end branches natively: `fork_from_sid` keeps the parent's conversation
// id, the fork's first turn runs `--resume <parent> --fork-session`, and once Claude answers under
// the new id that becomes the fork's `claude_sid`. The parent's id is never the fork's `claude_sid`,
// so nothing can write to the parent's conversation through the fork. If the parent takes another
// turn first, the branch would carry that turn too: the fork uses the handoff instead.
//
// Other agents, and a cut before the end, cannot resume at that message. A rewound or forked thread
// then has no native session: its next turn starts a fresh CLI session that receives the kept
// history as a handoff transcript (build_effective_prompt). Before an in-place
// rewind the full thread is pushed onto the closed-thread undo stack, so ⌘⇧T brings the old
// branch back as its own thread.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

Branch_Mode :: enum u8 {
	Fork,   // copy messages[:keep] into a new thread
	Rewind, // truncate this thread to messages[:keep]
}

store_message_clone :: proc(m: ^Store_Message) -> Store_Message {
	c := Store_Message{
		from_user   = m.from_user,
		model_id    = strings.clone(m.model_id),
		text        = strings.clone(m.text),
		started_at  = m.started_at,
		worked_secs = m.worked_secs,
		mention     = Message_Mention_Info{
			sender_model_id  = strings.clone(m.mention.sender_model_id),
			target_model_id  = strings.clone(m.mention.target_model_id),
			reply_to_sender  = strings.clone(m.mention.reply_to_sender),
			reply_to_preview = strings.clone(m.mention.reply_to_preview),
			child_thread_id  = strings.clone(m.mention.child_thread_id),
			parent_thread_id = strings.clone(m.mention.parent_thread_id),
			is_cross_agent   = m.mention.is_cross_agent,
		},
	}
	for s in m.steps do append(&c.steps, strings.clone(s))
	for x in m.step_meta do append(&c.step_meta, x)
	for a in m.attachments do append(&c.attachments, strings.clone(a))
	c.att_refs = m.att_refs
	return c
}

// New thread holding messages[:keep] of `src`, no native sessions, no queue, not running.
store_thread_branch_clone :: proc(src: ^Store_Thread, keep: int, new_id, title: string) -> Store_Thread {
	k := clamp(keep, 0, len(src.messages))
	t := Store_Thread{
		id         = strings.clone(new_id),
		parent_id  = strings.clone(src.parent_id),
		kind       = src.kind,
		group_idx  = src.group_idx,
		title      = strings.clone(title),
		cwd        = strings.clone(src.cwd),
		model_id   = strings.clone(src.model_id),
		efforts    = strings.clone(src.efforts),
		speed      = strings.clone(src.speed),
		pinned     = false,
		updated_at = diri_now_unix(),
		perm_mode  = src.perm_mode, // a picked mode carries over; Unset keeps following the default (approvals.odin)
		code_mode  = src.code_mode, // a branch keeps how Claude works (code_mode.odin)
		claude_style   = strings.clone(src.claude_style),
		claude_sandbox = src.claude_sandbox,
		claude_modes = src.claude_modes,
	}
	for i in 0 ..< k do append(&t.messages, store_message_clone(&src.messages[i]))
	if sid, prov := fork_native_sid_with_provider(src, k); len(sid) > 0 {
		t.fork_from_sid = strings.clone(sid)
		t.last_provider = prov
	}
	return t
}

// The Claude or Gemini conversation a copy of messages[:keep] can branch off: only one that ends
// where the copy does, with Claude or Gemini as the last to answer. "" = none.
fork_native_sid :: proc(src: ^Store_Thread, keep: int) -> string {
	sid, _ := fork_native_sid_with_provider(src, keep)
	return sid
}

fork_native_sid_with_provider :: proc(src: ^Store_Thread, keep: int) -> (string, Agent_Provider) {
	if keep == 0 || keep != len(src.messages) || len(src.host) > 0 do return "", .Claude // the copy runs here, not on the host
	if src.running do return "", .Claude // its last turn is not finished
	if src.messages[keep - 1].from_user do return "", .Claude
	p, ok := src.last_provider.?
	if !ok || (p != .Claude && p != .Gemini) do return "", .Claude
	sid, _ := thread_resume_sid(src, p)
	return sid, p
}

// A line of the running turn names a conversation. A branch takes it as its own once Claude answers
// under it: a branch that failed names one that was never written.
fork_takes_sid :: proc(th: ^Store_Thread, provider: Agent_Provider, ev: ^Stream_Event) -> bool {
	if provider != .Claude || len(th.fork_from_sid) == 0 do return true
	if ev.session_id == th.fork_from_sid || len(ev.error_text) > 0 do return false
	if !ev.new_block && !ev.is_done && len(ev.text_delta) == 0 && len(ev.fallback_full_text) == 0 && ev.tool_use_count == 0 do return false
	fork_forget(th)
	return true
}

fork_forget :: proc(th: ^Store_Thread) {
	delete(th.fork_from_sid)
	th.fork_from_sid = ""
}

// Conversation `sid` is about to get another turn: branches of it that have not run yet would get it
// too, so they start from their own messages.
fork_parent_moves_on :: proc(d: ^Daemon, sid: string) {
	if len(sid) == 0 do return
	for &t in d.state.threads do if t.fork_from_sid == sid do fork_forget(&t)
	for &u in d.closed_undo do if u.thread.fork_from_sid == sid do fork_forget(&u.thread)
}

// Claude no longer has the parent's conversation: Retry starts from the messages.
fork_parent_gone :: proc(th: ^Store_Thread, err: string) {
	if len(th.fork_from_sid) > 0 && strings.contains(err, "No conversation found") do fork_forget(th)
}

// Drops messages[keep:] and every native session id (the CLI session still holds the dropped turns).
store_thread_rewind :: proc(t: ^Store_Thread, keep: int) {
	k := clamp(keep, 0, len(t.messages))
	for i in k ..< len(t.messages) do store_message_destroy(&t.messages[i])
	resize(&t.messages, k)
	delete(t.claude_sid); t.claude_sid = ""
	fork_forget(t)
	delete(t.codex_sid); t.codex_sid = ""
	delete(t.gemini_sid); t.gemini_sid = ""
	delete(t.grok_sid); t.grok_sid = ""
	delete(t.acp_sid); t.acp_sid = ""
	t.last_provider = nil
	delete(t.last_error); t.last_error = ""
	t.auto = {}
	t.parent_synced_msg_count = min(t.parent_synced_msg_count, k)
	t.main_synced_msg_count = min(t.main_synced_msg_count, k)
	pw := 0
	for idx in t.parent_pending_idxs do if idx < k { t.parent_pending_idxs[pw] = idx; pw += 1 }
	resize(&t.parent_pending_idxs, pw)
	mw := 0
	for idx in t.main_pending_idxs do if idx < k { t.main_pending_idxs[mw] = idx; mw += 1 }
	resize(&t.main_pending_idxs, mw)
	t.updated_at = diri_now_unix()
}

// Clamps every child's parent sync watermark when its parent thread is rewound to `keep`.
@(private = "file")
branch_clamp_children_sync :: proc(s: ^Store_State, parent_id: string, keep: int) {
	for &ch in s.threads {
		if ch.parent_id != parent_id do continue
		ch.parent_synced_msg_count = min(ch.parent_synced_msg_count, keep)
		w := 0
		for idx in ch.parent_pending_idxs do if idx < keep { ch.parent_pending_idxs[w] = idx; w += 1 }
		resize(&ch.parent_pending_idxs, w)
	}
}

// Checkpoint turn whose end state matches a thread cut to messages[:keep]: turn N is the tree
// after the N-th user turn; turn 0 is the baseline before the first turn.
branch_checkpoint_turn :: proc(msgs: []Store_Message, keep: int) -> int {
	n := 0
	for i in 0 ..< clamp(keep, 0, len(msgs)) {
		if msgs[i].from_user do n += 1
	}
	return n
}

// Index of the user prompt that produced the assistant reply at `mi` (or `mi` itself for a user
// message); -1 if none.
branch_prompt_index :: proc(msgs: []Store_Message, mi: int) -> int {
	if mi < 0 || mi >= len(msgs) do return -1
	for i := mi; i >= 0; i -= 1 {
		if msgs[i].from_user do return i
	}
	return -1
}

branch_fork_title :: proc(title: string, allocator := context.temp_allocator) -> string {
	base := len(title) > 0 ? title : "Untitled"
	if strings.has_suffix(base, " (fork)") do return strings.clone(base, allocator)
	return fmt.aprintf("%s (fork)", base, allocator = allocator)
}

// op "branch_thread": {thread_id, mode: "fork"|"rewind", keep, new_thread_id?, prompt?, model_id?,
// attachments?, restore_files?}
daemon_handle_branch_thread :: proc(d: ^Daemon, obj: json.Object) {
	tid := json_obj_str(obj, "thread_id", "")
	tidx := store_find_thread(&d.state, tid)
	if tidx < 0 do return
	src := &d.state.threads[tidx]
	if src.running || t3_has_it(d, src) do return // never rewrite a live turn
	if ji := daemon_find_job(d, src.id); ji >= 0 {
		if d.jobs[ji].live.warm && d.jobs[ji].live.idle && !live_may_lose(src, &d.jobs[ji]) {
			_ = daemon_supersede_active_job(d, src.id)
		} else {
			return
		}
	}
	mode: Branch_Mode = json_obj_str(obj, "mode", "") == "fork" ? .Fork : .Rewind
	keep := clamp(json_obj_int(obj, "keep", len(src.messages)), 0, len(src.messages))
	prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
	restore := json_obj_bool(obj, "restore_files", false)

	target := tidx
	switch mode {
	case .Fork:
		want := json_obj_str(obj, "new_thread_id", "")
		new_id: string
		if len(want) > 0 && len(want) < 64 && store_find_thread(&d.state, want) < 0 {
			new_id = want
		} else {
			d.next_seq += 1
			new_id = fmt.tprintf("t-%d-%d", diri_now_unix(), d.next_seq)
		}
		nt := store_thread_branch_clone(src, keep, new_id, branch_fork_title(src.title))
		inject_at(&d.state.threads, tidx, nt)
		target = tidx
	case .Rewind:
		bg_compact_cancel(d, src.id) // bg_compaction.odin
		// Keep the pre-rewind branch recoverable with ⌘⇧T (as its own thread).
		d.next_seq += 1
		snap_id := fmt.tprintf("%s-b%d", src.id, d.next_seq)
		snap := store_thread_branch_clone(src, len(src.messages), snap_id, fmt.tprintf("%s (before edit)", len(src.title) > 0 ? src.title : "Untitled"))
		if len(d.closed_undo) >= 16 {
			store_thread_destroy(&d.closed_undo[0].thread)
			ordered_remove(&d.closed_undo, 0)
		}
		append(&d.closed_undo, Closed_Thread_Entry{orig_idx = tidx + 1, thread = snap})
		journal_daemon_cut(d, src, keep, true) // thread_journal.odin
		if restore {
			cwd := src.cwd
			if len(cwd) == 0 && src.group_idx >= 0 && src.group_idx < len(d.state.groups) do cwd = d.state.groups[src.group_idx].path
			turn := branch_checkpoint_turn(src.messages[:], keep)
			checkpoint_flush(3000)
			ok := len(cwd) > 0 && checkpoint_restore(cwd, src.id, turn)
			store_thread_rewind(src, keep)
			if !ok do src.last_error = strings.clone(CHAT_ERROR_NOT_RESTORED)
		} else {
			store_thread_rewind(src, keep)
		}
		branch_clamp_children_sync(&d.state, src.id, keep)
	}

	if len(prompt) > 0 {
		th := &d.state.threads[target]
		mentions := mention_extract_targets(user_bubble_body(prompt), context.temp_allocator)
		if len(mentions) > 0 && len(th.parent_id) == 0 {
			// Re-sending a @tagged prompt (Edit or Retry on a group chat turn) routes to tagged agents!
			tag_obj := make(json.Object, 8, context.temp_allocator)
			tag_obj["parent_session_id"] = json.String(strings.clone(th.id, context.temp_allocator))
			tag_obj["group_idx"] = json.Integer(th.group_idx)
			tag_obj["model_id"] = json.String(mentions[0].id)
			tag_obj["sender_model_id"] = json.String("user")
			tag_obj["prompt"] = json.String(prompt)
			tag_obj["cwd"] = json.String(strings.clone(th.cwd, context.temp_allocator))
			if len(mentions) > 1 {
				arr := make(json.Array, len(mentions), context.temp_allocator)
				for ms, i in mentions do arr[i] = json.String(ms.id)
				tag_obj["agents"] = arr
			}
			if av, ok := obj["attachments"]; ok do tag_obj["attachments"] = av
			daemon_tag_agent_op(d, -1, tag_obj)
			return
		}
		mid := json_obj_str(obj, "model_id", "")
		spec := model_spec_by_id(len(mid) > 0 ? mid : th.model_id)
		spec.effort = chat_effort(th, spec) // chat_effort.odin
		atts := daemon_extract_attachments(obj, context.temp_allocator)
		daemon_launch_thread_turn(d, target, spec, prompt, "", atts, false)
		return // launch saves + broadcasts
	}
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

daemon_client_branch_thread :: proc(
	c: ^Daemon_Client,
	thread_id: string,
	mode: Branch_Mode,
	keep: int,
	prompt := "",
	new_thread_id := "",
	model_id := "",
	attachments: []string = nil,
	restore_files := false,
) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"branch_thread\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, mode == .Fork ? ",\"mode\":\"fork\"" : ",\"mode\":\"rewind\"")
	fmt.sbprintf(&sb, ",\"keep\":%d", keep)
	if len(prompt) > 0 {
		strings.write_string(&sb, ",\"prompt\":")
		json_write_str(&sb, prompt)
	}
	if len(new_thread_id) > 0 {
		strings.write_string(&sb, ",\"new_thread_id\":")
		json_write_str(&sb, new_thread_id)
	}
	if len(model_id) > 0 {
		strings.write_string(&sb, ",\"model_id\":")
		json_write_str(&sb, model_id)
	}
	if len(attachments) > 0 {
		strings.write_string(&sb, ",\"attachments\":[")
		for a, i in attachments {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, a)
		}
		strings.write_byte(&sb, ']')
	}
	if restore_files do strings.write_string(&sb, ",\"restore_files\":true")
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
branch_test_thread :: proc() -> Store_Thread {
	t := Store_Thread{id = strings.clone("t-1"), title = strings.clone("Fix tearing"), cwd = strings.clone("/tmp/x"), model_id = strings.clone("claude-opus-5-5")}
	t.claude_sid = strings.clone("sess-abc")
	t.last_provider = .Claude
	texts := [6]string{"first prompt", "first reply", "second prompt", "second reply", "third prompt", "third reply"}
	for s, i in texts {
		m := Store_Message{from_user = i % 2 == 0, text = strings.clone(s), model_id = strings.clone("claude-opus-5-5"), started_at = i64(1000 + i)}
		if i == 2 do append(&m.attachments, strings.clone("/tmp/a.png"))
		if i == 3 do append(&m.steps, strings.clone("Read file"))
		append(&t.messages, m)
	}
	return t
}

@(test)
test_branch_prompt_and_checkpoint_turns :: proc(t: ^testing.T) {
	th := branch_test_thread()
	defer store_thread_destroy(&th)
	msgs := th.messages[:]
	testing.expect_value(t, branch_prompt_index(msgs, 3), 2) // reply -> its prompt
	testing.expect_value(t, branch_prompt_index(msgs, 2), 2) // prompt -> itself
	testing.expect_value(t, branch_prompt_index(msgs, 0), 0)
	testing.expect_value(t, branch_prompt_index(msgs, 9), -1)
	// Reverting to before the 2nd prompt (keep 2) restores the tree after turn 1.
	testing.expect_value(t, branch_checkpoint_turn(msgs, 2), 1)
	testing.expect_value(t, branch_checkpoint_turn(msgs, 0), 0) // baseline
	testing.expect_value(t, branch_checkpoint_turn(msgs, 4), 2)
	testing.expect_value(t, branch_fork_title("Fix tearing"), "Fix tearing (fork)")
	testing.expect_value(t, branch_fork_title("Fix tearing (fork)"), "Fix tearing (fork)")
}

@(test)
test_branch_fork_copies_history :: proc(t: ^testing.T) {
	src := branch_test_thread()
	defer store_thread_destroy(&src)
	f := store_thread_branch_clone(&src, 4, "t-2", "Fix tearing (fork)")
	defer store_thread_destroy(&f)
	testing.expect_value(t, len(f.messages), 4)
	testing.expect_value(t, f.messages[3].text, "second reply")
	testing.expect_value(t, f.messages[3].steps[0], "Read file")
	testing.expect_value(t, f.messages[2].attachments[0], "/tmp/a.png")
	testing.expect_value(t, f.claude_sid, "") // fresh CLI session; history goes as handoff
	testing.expect_value(t, f.cwd, "/tmp/x")
	testing.expect_value(t, len(src.messages), 6) // source untouched
	// Deep copy: editing the fork never aliases the source.
	testing.expect(t, raw_data(f.messages[0].text) != raw_data(src.messages[0].text), "deep copy")
	// The next turn on the fork replays the kept history instead of resuming a session.
	p := build_effective_prompt(&f, .Claude, "new question", context.temp_allocator)
	testing.expect(t, strings.contains(p, "second reply") && strings.has_suffix(p, "new question"), "handoff carries history")
}

@(test)
test_branch_rewind_truncates_and_drops_sessions :: proc(t: ^testing.T) {
	th := branch_test_thread()
	defer store_thread_destroy(&th)
	// Edit / retry the 2nd prompt: keep messages before it.
	store_thread_rewind(&th, 2)
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, th.messages[1].text, "first reply")
	testing.expect_value(t, th.claude_sid, "")
	testing.expect_value(t, th.last_provider, nil)
	store_thread_rewind(&th, 99) // clamps, no-op
	testing.expect_value(t, len(th.messages), 2)
	store_thread_rewind(&th, 0)
	testing.expect_value(t, len(th.messages), 0)
	p := build_effective_prompt(&th, .Claude, "again", context.temp_allocator)
	testing.expect_value(t, p, "again") // empty history: plain prompt, fresh session
	delete(p, context.temp_allocator)
}
