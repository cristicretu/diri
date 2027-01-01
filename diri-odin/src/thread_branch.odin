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
// A local Codex chat rewinds and forks natively over `codex app-server`:
//   - Rewind (edit / retry / revert in place) keeps `codex_sid` and records the kept turn ID
//     (`codex_revert_to_turn_id`) and dropped turn count (`codex_revert_turns`). On the next turn,
//     after `thread/resume`, `codex_server.odin` locates `beforeTurnId` via `thread/turns/list`
//     and calls `thread/revert` so tool outputs and KV prompt cache stay intact.
//   - Fork sets `codex_fork_from_sid` (+ `codex_fork_last_turn_id` when known). On the fork's
//     first turn, `codex_server.odin` calls `thread/fork` (with `lastTurnId` when recorded, or
//     trims trailing turns on the new fork), keeping the parent untouched.
// If any native revert or fork call fails, `codex_server.odin` falls back to a fresh session with
// the handoff transcript so a turn never gets stuck.
//
// Other agents, remote sessions, and cuts before the first Codex reply start a fresh CLI session
// that receives the kept history as a handoff transcript (build_effective_prompt). Before an
// in-place rewind the full thread is pushed onto the closed-thread undo stack, so ⌘⇧T brings the
// old branch back as its own thread.

import "core:crypto/hash"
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
		from_user     = m.from_user,
		model_id      = strings.clone(m.model_id),
		text          = strings.clone(m.text),
		started_at    = m.started_at,
		worked_secs   = m.worked_secs,
		codex_turn_id = strings.clone(m.codex_turn_id),
		mention       = Message_Mention_Info{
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
	} else if csid, last_tid, rev := codex_fork_native(src, k); len(csid) > 0 {
		t.codex_fork_from_sid = strings.clone(csid)
		t.codex_fork_last_turn_id = strings.clone(last_tid)
		t.codex_revert_turns = rev
		t.last_provider = .Codex
	}
	return t
}

@(private = "file")
msg_is_codex_reply :: proc(m: ^Store_Message, fallback_provider: Maybe(Agent_Provider)) -> bool {
	if m.from_user || m.mention.is_cross_agent do return false
	if len(m.codex_turn_id) > 0 do return true
	if len(m.model_id) > 0 do return model_spec_by_id(m.model_id).provider == .Codex
	if p, ok := fallback_provider.?; ok do return p == .Codex
	return false
}

@(private = "file")
codex_count_turns :: proc(msgs: []Store_Message, fallback_provider: Maybe(Agent_Provider)) -> int {
	n := 0
	for &m in msgs {
		if !msg_is_codex_reply(&m, fallback_provider) do continue
		if len(m.codex_turn_id) > 0 || len(strings.trim_space(m.text)) > 0 || len(m.steps) > 0 do n += 1
	}
	return n
}

codex_revert_clear :: proc(th: ^Store_Thread) {
	delete(th.codex_revert_to_turn_id)
	th.codex_revert_to_turn_id = ""
	th.codex_revert_turns = 0
}

codex_fork_forget :: proc(th: ^Store_Thread) {
	delete(th.codex_fork_from_sid)
	th.codex_fork_from_sid = ""
	delete(th.codex_fork_last_turn_id)
	th.codex_fork_last_turn_id = ""
}

// The Codex thread a copy of messages[:keep] can natively branch off via `thread/fork`.
// With a recorded `codex_turn_id`, `lastTurnId` pins the fork point anywhere in the thread.
// Without one (pre-upgrade threads), `revert_turns` trims trailing turns on the new fork.
codex_fork_native :: proc(src: ^Store_Thread, keep: int) -> (sid, last_turn_id: string, revert_turns: int) {
	if keep <= 0 || keep > len(src.messages) || len(src.host) > 0 || src.running do return "", "", 0
	last := &src.messages[keep - 1]
	if !msg_is_codex_reply(last, src.last_provider) do return "", "", 0
	src_sid := len(src.codex_sid) > 0 ? src.codex_sid : src.codex_fork_from_sid
	if len(src_sid) == 0 do return "", "", 0
	if len(last.codex_turn_id) > 0 do return src_sid, last.codex_turn_id, 0
	dropped := keep < len(src.messages) ? codex_count_turns(src.messages[keep:], src.last_provider) : 0
	if len(src.codex_sid) > 0 do return src_sid, "", src.codex_revert_turns + dropped
	if len(src.codex_fork_last_turn_id) > 0 {
		if keep == len(src.messages) do return src_sid, src.codex_fork_last_turn_id, src.codex_revert_turns
		return "", "", 0
	}
	return src_sid, "", src.codex_revert_turns + dropped
}

// Codex thread `sid` is about to take another turn: unpinned forks (no `lastTurnId`) would carry
// the new turn too, so they fall back to handoff. Pinned forks (`lastTurnId`) stay valid.
codex_fork_parent_moves_on :: proc(d: ^Daemon, sid: string) {
	if len(sid) == 0 do return
	for &t in d.state.threads {
		if t.codex_fork_from_sid == sid && len(t.codex_fork_last_turn_id) == 0 {
			codex_fork_forget(&t)
			if len(t.codex_sid) == 0 do codex_revert_clear(&t)
		}
	}
	for &u in d.closed_undo {
		if u.thread.codex_fork_from_sid == sid && len(u.thread.codex_fork_last_turn_id) == 0 {
			codex_fork_forget(&u.thread)
			if len(u.thread.codex_sid) == 0 do codex_revert_clear(&u.thread)
		}
	}
}

// Codex thread `sid` was rewound in place: any waiting fork whose target turn was dropped (or
// unpinned) can no longer fork off `sid` after `thread/revert` deletes those turns.
codex_fork_parent_rewound :: proc(d: ^Daemon, sid: string, kept: []Store_Message) {
	if len(sid) == 0 do return
	has_turn :: proc(msgs: []Store_Message, tid: string) -> bool {
		if len(tid) == 0 do return false
		for &m in msgs do if m.codex_turn_id == tid do return true
		return false
	}
	for &t in d.state.threads {
		if t.codex_fork_from_sid == sid && !has_turn(kept, t.codex_fork_last_turn_id) {
			codex_fork_forget(&t)
			if len(t.codex_sid) == 0 do codex_revert_clear(&t)
		}
	}
	for &u in d.closed_undo {
		if u.thread.codex_fork_from_sid == sid && !has_turn(kept, u.thread.codex_fork_last_turn_id) {
			codex_fork_forget(&u.thread)
			if len(u.thread.codex_sid) == 0 do codex_revert_clear(&u.thread)
		}
	}
}

// The Claude or Gemini conversation a copy of messages[:keep] can branch off: only one that ends
// where the copy does, with Claude or Gemini as the last to answer. "" = none.
fork_native_sid :: proc(src: ^Store_Thread, keep: int) -> string {
	sid, _ := fork_native_sid_with_provider(src, keep)
	return sid
}

fork_native_sid_with_provider :: proc(src: ^Store_Thread, keep: int) -> (string, Agent_Provider) {
	if keep == 0 || keep != len(src.messages) || len(src.host) > 0 do return "", .Claude // the copy runs here, not on the host
	if src.running || len(src.claude_drop_turn) > 0 do return "", .Claude // its native tail is not the branch point
	if src.messages[keep - 1].from_user do return "", .Claude
	p, ok := src.last_provider.?
	if !ok || (p != .Claude && p != .Gemini) do return "", .Claude
	sid, _ := thread_resume_sid(src, p)
	if sid == src.undone_sid do return "", .Claude // a message taken back is still in it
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
	// Still pinned: the CLI refused that resume, or died before it read the message. Retry with the
	// kept transcript. An error after that leaves the session alone (live_turns.odin clears the pin).
	if len(th.claude_drop_turn) > 0 do claude_resume_forget(th)
}

claude_resume_forget :: proc(th: ^Store_Thread) {
	claude_resume_clear(th)
	delete(th.claude_sid)
	th.claude_sid = ""
}

claude_resume_clear :: proc(th: ^Store_Thread) {
	delete(th.claude_resume_at)
	delete(th.claude_drop_turn)
	th.claude_resume_at, th.claude_drop_turn = "", ""
}

// The id Claude knows a message by. It takes any text as a message's uuid, but
// --resume-drops-turn refuses one that is not a UUID, and journal ids are not. The same journal id
// always gives the same UUID, so nothing else has to be stored.
claude_msg_uuid :: proc(jid: string, allocator := context.temp_allocator) -> string {
	if claude_is_uuid(jid) do return strings.clone(jid, allocator)
	b: [32]u8
	hash.hash_string_to_buffer(.SHA256, jid, b[:])
	b[6] = (b[6] & 0x0f) | 0x50
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.aprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15], allocator = allocator)
}

claude_is_uuid :: proc(s: string) -> bool {
	if len(s) != 36 do return false
	for c, i in transmute([]u8)s {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' do return false
		} else if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return false
		}
	}
	return true
}

// Whether Claude's session can go on without messages[keep:], the turn being taken back. Where
// to cut is decided when the next message starts (claude_undo_point): only then is it known what
// Claude saved. A turn waiting to launch hasn't touched the session.
claude_undo_prepare :: proc(t: ^Store_Thread, keep: int, pending: bool) -> bool {
	if keep <= 0 || keep + 2 != len(t.messages) || len(t.host) > 0 || len(t.claude_sid) == 0 do return false
	last := &t.messages[keep - 1]
	if last.from_user || last.mention.is_cross_agent do return false
	// Not known after a fresh start whose first reply was stopped: then the reply's model tells.
	p, known := t.last_provider.?
	if known ? p != .Claude : len(last.model_id) == 0 do return false
	if len(last.model_id) > 0 && model_spec_by_id(last.model_id).provider != .Claude do return false
	user := &t.messages[keep]
	if pending || (len(user.model_id) > 0 && model_spec_by_id(user.model_id).provider != .Claude) do return true
	if !journal_jid_ok(user.jid) do return false
	// One taken back before this may still be the end of the session, if Claude never saved this one.
	drop := len(t.claude_drop_turn) > 0 ? fmt.aprintf("%s %s", user.jid, t.claude_drop_turn) : strings.clone(user.jid)
	claude_resume_clear(t)
	t.claude_resume_at = strings.clone(journal_jid_ok(last.claude_uuid) ? last.claude_uuid : "")
	t.claude_drop_turn = drop
	return true
}

CLAUDE_UNDO_TAIL :: 32 << 20 // a prompt's line holds its pictures

// Where the next turn resumes after Undo Send, from what Claude saved. at = "" resumes at the end:
// the message taken back was never saved, or the session already went on without it. The last
// block seen on the stream is no answer by itself, because a stopped reply is often not saved.
// Never rewrites Claude's files.
claude_undo_point :: proc(t: ^Store_Thread) -> (at, drop: string, ok: bool) {
	turns := strings.fields(t.claude_drop_turn, context.temp_allocator)
	if len(turns) == 0 do return "", "", true
	path := bg_compact_find_transcript(t.claude_sid, t.cwd)
	if len(path) == 0 {
		if len(turns) > 1 || !journal_jid_ok(t.claude_resume_at) do return "", "", false
		return t.claude_resume_at, claude_msg_uuid(turns[0]), true
	}
	// From the end: the last prompt decides, and it is nearly always in the last bit of the file.
	for size in ([]i64{1 << 20, CLAUDE_UNDO_TAIL}) {
		tail := lim_read_tail(path, size)
		for len(tail) > 0 {
			nl := strings.last_index_byte(tail, '\n')
			line := tail[nl + 1:]
			tail = tail[:max(nl, 0)]
			if !strings.contains(line, `"type":"user"`) do continue
			val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			if err != .None do continue
			obj := val.(json.Object) or_continue
			if json_obj_str(obj, "type", "") != "user" || json_obj_bool(obj, "isSidechain", false) || json_obj_bool(obj, "isMeta", false) do continue
			if claude_is_tool_result(obj) do continue
			id := json_obj_str(obj, "uuid", "")
			for jid in turns do if id == claude_msg_uuid(jid) {
				at = json_obj_str(obj, "parentUuid", "")
				return at, id, journal_jid_ok(at) // not ok: nothing before it to go back to
			}
			return "", "", true
		}
	}
	return "", "", true
}

@(private = "file")
claude_is_tool_result :: proc(obj: json.Object) -> bool {
	msg, _ := obj["message"].(json.Object)
	content, _ := msg["content"].(json.Array)
	for v in content do if c, is_o := v.(json.Object); is_o && json_obj_str(c, "type", "") == "tool_result" do return true
	return false
}

// Drops messages[keep:] and, unless claude_undo_prepare succeeded, the Claude session. For a local Codex thread rewound
// onto an earlier Codex reply, keeps `codex_sid` (or pending `codex_fork_from_sid`) and records
// the pending native revert boundary so `codex_server.odin` calls `thread/revert` on next resume.
// `keep_session` is the one agent besides them whose session goes on (undo_keeps_session).
store_thread_rewind :: proc(t: ^Store_Thread, keep: int, keep_claude := false, keep_session: Maybe(Agent_Provider) = nil) {
	orig_len := len(t.messages)
	k := clamp(keep, 0, orig_len)
	keep_codex_sid := len(t.host) == 0 && len(t.codex_sid) > 0 && k > 0 && msg_is_codex_reply(&t.messages[k - 1], t.last_provider)
	keep_codex_fork := !keep_codex_sid && len(t.host) == 0 && len(t.codex_fork_from_sid) > 0 && k > 0 && msg_is_codex_reply(&t.messages[k - 1], t.last_provider)
	dropped_codex := k < orig_len ? codex_count_turns(t.messages[k:], t.last_provider) : 0
	kept_tid := k > 0 ? strings.clone(t.messages[k - 1].codex_turn_id, context.temp_allocator) : ""

	if !keep_claude do claude_resume_forget(t)
	if k < orig_len do tool_details_cut(t.id, k) // the next reply has the same number
	for i in k ..< orig_len do store_message_destroy(&t.messages[i])
	resize(&t.messages, k)
	fork_forget(t)
	if keep_session != .Gemini { delete(t.gemini_sid); t.gemini_sid = "" }
	if keep_session != .Grok { delete(t.grok_sid); t.grok_sid = "" }
	if keep_session != .Acp { delete(t.acp_sid); t.acp_sid = "" }
	switch {
	case keep_codex_sid:
		codex_fork_forget(t)
		t.last_provider = .Codex
		if k < orig_len {
			delete(t.codex_revert_to_turn_id)
			t.codex_revert_to_turn_id = len(kept_tid) > 0 ? strings.clone(kept_tid) : ""
			t.codex_revert_turns += dropped_codex
		}
	case keep_codex_fork:
		t.last_provider = .Codex
		if k < orig_len {
			if len(kept_tid) > 0 {
				delete(t.codex_fork_last_turn_id)
				t.codex_fork_last_turn_id = strings.clone(kept_tid)
				codex_revert_clear(t)
			} else if len(t.codex_fork_last_turn_id) > 0 {
				codex_fork_forget(t)
				codex_revert_clear(t)
				t.last_provider = nil
			} else {
				t.codex_revert_turns += dropped_codex
			}
		}
	case:
		delete(t.codex_sid); t.codex_sid = ""
		codex_revert_clear(t)
		codex_fork_forget(t)
		t.last_provider = nil
	}
	if keep_claude do t.last_provider = .Claude
	if p, ok := keep_session.?; ok do t.last_provider = p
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
		j := &d.jobs[ji]
		can_supersede := j.live.idle && !live_may_lose(src, j) && (j.live.warm || (j.codex != nil && j.codex.sample_id > 0 && !codex_server_holds_open(j)))
		if can_supersede {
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
		// `src.codex_sid` is about to be reverted in place: the pre-rewind undo snapshot must not
		// lazily fork off it later (those trailing turns will be gone).
		if len(src.codex_sid) > 0 && snap.codex_fork_from_sid == src.codex_sid {
			codex_fork_forget(&snap)
			codex_revert_clear(&snap)
			snap.last_provider = nil
		}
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
			ok := len(cwd) > 0 && checkpoint_restore(cwd, src.id, turn, src.cwd_fixed)
			store_thread_rewind(src, keep)
			if !ok do src.last_error = strings.clone(CHAT_ERROR_NOT_RESTORED)
		} else {
			store_thread_rewind(src, keep)
		}
		if len(src.codex_sid) > 0 do codex_fork_parent_rewound(d, src.codex_sid, src.messages[:])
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

@(private = "file")
branch_codex_test_thread :: proc() -> Store_Thread {
	t := Store_Thread{id = strings.clone("t-cx-1"), title = strings.clone("Codex chat"), cwd = strings.clone("/tmp/x"), model_id = strings.clone("codex")}
	t.codex_sid = strings.clone("thr-1")
	t.last_provider = .Codex
	turns := [3][3]string{
		{"first prompt", "first reply", "turn-1"},
		{"second prompt", "second reply", "turn-2"},
		{"third prompt", "third reply", "turn-3"},
	}
	for row, i in turns {
		append(&t.messages, Store_Message{from_user = true, text = strings.clone(row[0]), model_id = strings.clone("codex"), started_at = i64(1000 + i * 2)})
		append(&t.messages, Store_Message{from_user = false, text = strings.clone(row[1]), model_id = strings.clone("codex"), codex_turn_id = strings.clone(row[2]), started_at = i64(1001 + i * 2)})
	}
	return t
}

@(test)
test_branch_codex_rewind_preserves_session_and_tracks_revert :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := branch_codex_test_thread()
	defer store_thread_destroy(&th)

	// Rewind to before 3rd prompt (keep 4): keeps codex_sid and records kept turn-2 + 1 dropped turn.
	store_thread_rewind(&th, 4)
	testing.expect_value(t, len(th.messages), 4)
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.last_provider, Agent_Provider.Codex)
	testing.expect_value(t, th.codex_revert_to_turn_id, "turn-2")
	testing.expect_value(t, th.codex_revert_turns, 1)
	// Next turn sends only the edited prompt (no 24 KB handoff!).
	testing.expect_value(t, build_effective_prompt(&th, .Codex, "third edited", context.temp_allocator), "third edited")

	// Consecutive rewind before a turn runs: updates kept turn to turn-1 and accumulates count to 2.
	store_thread_rewind(&th, 2)
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "turn-1")
	testing.expect_value(t, th.codex_revert_turns, 2)

	// Rewind to keep=0 drops codex_sid cleanly (nothing kept to preserve).
	store_thread_rewind(&th, 0)
	testing.expect_value(t, th.codex_sid, "")
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.codex_revert_turns, 0)
	testing.expect_value(t, th.last_provider, nil)

	// Remote Codex thread drops codex_sid (remote runs codex exec, not app-server).
	remote := branch_codex_test_thread()
	defer store_thread_destroy(&remote)
	remote.host = strings.clone("devbox")
	store_thread_rewind(&remote, 4)
	testing.expect_value(t, remote.codex_sid, "")
	testing.expect_value(t, remote.codex_revert_to_turn_id, "")
	testing.expect_value(t, remote.codex_revert_turns, 0)

	// Mixed provider: rewinding onto a Claude reply drops codex_sid.
	mixed := branch_codex_test_thread()
	defer store_thread_destroy(&mixed)
	delete(mixed.messages[1].model_id); mixed.messages[1].model_id = strings.clone("claude-opus-5-5")
	delete(mixed.messages[1].codex_turn_id); mixed.messages[1].codex_turn_id = ""
	store_thread_rewind(&mixed, 2)
	testing.expect_value(t, mixed.codex_sid, "")
	testing.expect_value(t, mixed.codex_revert_to_turn_id, "")
}

@(test)
test_branch_codex_fork_native_and_invalidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := branch_codex_test_thread()
	defer store_thread_destroy(&src)

	// Mid-thread fork pins lastTurnId to turn-2 without copying codex_sid.
	mid := store_thread_branch_clone(&src, 4, "t-fork-mid", "Codex chat (fork)")
	defer store_thread_destroy(&mid)
	testing.expect_value(t, mid.codex_sid, "")
	testing.expect_value(t, mid.codex_fork_from_sid, "thr-1")
	testing.expect_value(t, mid.codex_fork_last_turn_id, "turn-2")
	testing.expect_value(t, mid.codex_revert_turns, 0)
	testing.expect_value(t, mid.last_provider, Agent_Provider.Codex)
	testing.expect_value(t, build_effective_prompt(&mid, .Codex, "branch question", context.temp_allocator), "branch question")
	// Rewinding a pending fork further updates its pinned lastTurnId.
	store_thread_rewind(&mid, 2)
	testing.expect_value(t, mid.codex_fork_from_sid, "thr-1")
	testing.expect_value(t, mid.codex_fork_last_turn_id, "turn-1")

	// Legacy thread without recorded turn IDs records rollback count for the fork.
	legacy := branch_codex_test_thread()
	defer store_thread_destroy(&legacy)
	for &m in legacy.messages {
		delete(m.codex_turn_id)
		m.codex_turn_id = ""
	}
	lf := store_thread_branch_clone(&legacy, 4, "t-fork-leg", "Legacy (fork)")
	defer store_thread_destroy(&lf)
	testing.expect_value(t, lf.codex_fork_from_sid, "thr-1")
	testing.expect_value(t, lf.codex_fork_last_turn_id, "")
	testing.expect_value(t, lf.codex_revert_turns, 1)

	// Parent moving on invalidates unpinned forks but keeps pinned forks intact.
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, store_thread_branch_clone(&src, 4, "t-p1", "pinned"))
	append(&d.state.threads, store_thread_branch_clone(&legacy, 6, "t-u1", "unpinned"))
	codex_fork_parent_moves_on(&d, "thr-1")
	testing.expect_value(t, d.state.threads[0].codex_fork_from_sid, "thr-1")
	testing.expect_value(t, d.state.threads[0].codex_fork_last_turn_id, "turn-2")
	testing.expect_value(t, d.state.threads[1].codex_fork_from_sid, "")

	// Parent rewinding past turn-2 invalidates the fork pinned to turn-2.
	codex_fork_parent_rewound(&d, "thr-1", src.messages[:2])
	testing.expect_value(t, d.state.threads[0].codex_fork_from_sid, "")
	testing.expect_value(t, d.state.threads[0].codex_fork_last_turn_id, "")
}
