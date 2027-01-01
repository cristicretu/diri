package diri

// The empty composer's ⌘Z. The app keeps the box as typed, the daemon decides whether the
// turn can still be removed. The journal id follows the message through the optimistic echo,
// the queue and the agent's reply. Never guess from the words or a client-side message count.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

UNDO_SEND_WINDOW :: 5 * time.Second
UNDO_WORKTREE_KEEP :: 5 * time.Minute

Undo_Send :: struct {
	tid, jid: string,
	at:       time.Tick,
	draft:    Prompt_Stash_Entry,
	queued:   bool,
	exported: bool, // older queued prompt, without a local snapshot of the box
	first:    bool,
	answered: bool,
	accepted: bool,
	modes:    Claude_Modes, // a new chat's Ultracode and Fast picks (claude_modes.odin)
	worktree: Undo_Worktree, // a new chat's own, when it asked for one
}

// The worktree of a new chat that was taken back. The corrected message gets it instead of
// another one: an agent that edited nothing and ran nothing left it as it was made.
Undo_Worktree :: struct {
	tid, base, branch: string,
	path:              string, // "" = still being made
	at:                time.Tick,
}

undo_worktree_clear :: proc(w: ^Undo_Worktree) {
	delete(w.tid)
	delete(w.base)
	delete(w.branch)
	delete(w.path)
	w^ = {}
}

// A new chat asked for a worktree off `branch` of `base`.
undo_worktree_asked :: proc(c: ^Daemon_Client, tid, base, branch: string) {
	u := c.last_send
	if u == nil || u.tid != tid do return
	undo_worktree_clear(&u.worktree)
	u.worktree = {tid = strings.clone(tid), base = strings.clone(base), branch = strings.clone(branch)}
}

// It is made, but its chat may be gone.
undo_worktree_made :: proc(c: ^Daemon_Client, tid, path: string) {
	w := &c.undo_worktree
	if len(w.tid) == 0 || w.tid != tid || len(w.path) > 0 do return
	w.path = strings.clone(path)
}

// "" = none to use again. The caller owns the path.
undo_worktree_take :: proc(c: ^Daemon_Client, base, branch: string) -> string {
	w := &c.undo_worktree
	if len(w.path) == 0 || w.base != base || w.branch != branch do return ""
	path := strings.clone(w.path)
	fresh := time.tick_since(w.at) < UNDO_WORKTREE_KEEP && os.exists(fmt.tprintf("%s/.git", path))
	undo_worktree_clear(w)
	if fresh do return path
	delete(path)
	return ""
}

undo_send_clear :: proc(slot: ^^Undo_Send) {
	u := slot^
	if u == nil do return
	delete(u.tid)
	delete(u.jid)
	stash_entry_free(&u.draft)
	undo_worktree_clear(&u.worktree)
	free(u)
	slot^ = nil
}

undo_send_arm :: proc(c: ^Daemon_Client, tid, jid: string, draft: ^Prompt_Stash_Entry, queued: bool, first := false) {
	undo_send_clear(&c.last_send)
	c.last_send = new(Undo_Send)
	c.last_send^ = {tid = strings.clone(tid), jid = strings.clone(jid), at = time.tick_now(), draft = draft^, queued = queued, first = first}
	draft^ = {}
}

undo_send_new :: proc(app: ^App_State, tid: string, draft: ^Prompt_Stash_Entry) {
	if p := send_instant_find(&app.client, tid); p != nil && p.phase != .Failed {
		undo_send_arm(&app.client, tid, p.jid, draft, false, true)
		app.client.last_send.modes = p.claude_modes
	}
}

undo_send_recent :: proc(at: time.Tick) -> bool {
	if at == {} do return false
	dt := time.tick_since(at)
	return dt >= 0 && dt < UNDO_SEND_WINDOW
}

// The app can fall through to reopening a closed session right away for known tools.
// For local Codex only the daemon knows whether a command shown in the log actually
// started (codex_server_job_line), and only it knows of an MCP call or of background work.
undo_send_safe :: proc(m: ^Store_Message, remote := false) -> bool {
	if m.from_user || m.mention.is_cross_agent || m.undo_tool_started do return false
	if !remote && len(m.model_id) > 0 && model_spec_by_id(m.model_id).provider == .Codex do return true
	for label, i in m.steps {
		kind := i < len(m.step_meta) ? m.step_meta[i].kind : Step_Kind.Unknown
		// step_kind_guess treats short untyped status lines as command descriptions.
		if kind == .Unknown do kind = step_tool_kind_from_label(label)
		if kind == .Edit || kind == .Command do return false
	}
	return true
}

undo_send_pair :: proc(th: ^Store_Thread, jid: string) -> bool {
	n := len(th.messages)
	if n < 2 || len(jid) == 0 do return false
	user, reply := &th.messages[n-2], &th.messages[n-1]
	return user.from_user && !user.mention.is_cross_agent && !user.from_note &&
	       user.jid == jid && undo_send_safe(reply, len(th.host) > 0)
}

@(private = "file")
undo_send_in_queue :: proc(th: ^Store_Thread, jid: string) -> bool {
	for &q in th.queued do if q.jid == jid do return true
	return false
}

// edit_commands.odin has already offered the key to text undo.
undo_send_key :: proc(app: ^App_State) -> bool {
	if send_has_draft(app) || cgo_away(app) || g_msg_act.edit_mi >= 0 do return false
	c := &app.client
	if c.undo_pending != nil do return app_active_thread_id(app) == c.undo_pending.tid
	th := app_active_store_thread(app)
	if th == nil do return false
	u := c.last_send
	ours := u != nil && th.id == u.tid && undo_send_recent(u.at)
	if ours && len(u.worktree.tid) > 0 && len(u.worktree.path) == 0 && len(th.cwd) > 0 && th.cwd != u.worktree.base {
		u.worktree.path = strings.clone(th.cwd)
	}
	if ours && undo_send_before_dispatch(app, th, u) do return true

	// Waiting messages have no deadline. If the last send is still on its way into the
	// queue, use its id, not that of the previous message still shown at the end.
	if n := len(th.queued); n > 0 {
		q := &th.queued[n-1]
		if q.is_tag_prompt || len(q.by) > 0 do return false
		if !ours || q.jid != u.jid && (!u.queued || undo_send_in_queue(th, u.jid)) {
			if !daemon_client_connected(c) do return false
			if len(q.jid) == 0 do return edit_queued_message_in_composer(app, th.id, n-1)
			// A queued message can start while this key is on the wire. Restore it only if
			// the daemon actually removed it. A changed queue entry also has a different id.
			h := runtime.heap_allocator()
			draft := Prompt_Stash_Entry{text = strings.clone(prompt_strip_side(q.prompt), h)}
			draft.atts = make([dynamic]string, 0, len(q.attachments), h)
			for path in q.attachments do append(&draft.atts, strings.clone(path, h))
			undo_send_arm(c, th.id, q.jid, &draft, true)
			u = c.last_send
			u.exported = true
		}
	} else if !ours || (!u.queued && !undo_send_pair(th, u.jid)) {
		return false
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"undo_send","thread_id":`)
	json_write_str(&sb, u.tid)
	strings.write_string(&sb, `,"msg_id":`)
	json_write_str(&sb, u.jid)
	strings.write_byte(&sb, '}')
	if !daemon_client_write_line(c, strings.to_string(sb)) do return false
	c.undo_pending, c.last_send = u, nil
	return true
}

// The confirmation precedes the replacement state. Otherwise a first send and an echo
// taken back in the same daemon loop could lay themselves over the cut a second time.
undo_send_answer :: proc(c: ^Daemon_Client, obj: json.Object) -> bool {
	u := c.undo_pending
	if u == nil || json_obj_str(obj, "msg_id", "") != u.jid do return false
	u.answered = true
	u.accepted = json_obj_bool(obj, "ok", false)
	if u.accepted {
		send_instant_forget(c, u.tid)
		send_echo_forget(c, u.jid)
		tool_details_clear_thread(u.tid) // the daemon's file has what is left of them
	}
	return true
}

// Before a roster sync can move the selection. A draft typed or a chat chosen while the
// reply was in flight wins. In that case the returned draft is saved with the other stashes.
undo_send_tick :: proc(app: ^App_State) {
	c := &app.client
	if c.last_send != nil && !undo_send_recent(c.last_send.at) do undo_send_clear(&c.last_send)
	u := c.undo_pending
	if u == nil do return
	if !u.answered {
		if !daemon_client_connected(c) || time.tick_since(u.at) > 15*time.Second {
			// The daemon may have taken the message out before the answer got lost.
			prompt_stash_return(&u.draft)
			undo_send_clear(&c.undo_pending)
		}
		return
	}
	defer undo_send_clear(&c.undo_pending)
	here := app_active_thread_id(app) == u.tid && !cgo_away(app) && g_msg_act.edit_mi < 0
	// Too late for this message, and that was what the key was for: no closed session comes back
	// instead. The next ⌘Z does that.
	if !u.accepted do return
	if u.first && len(u.worktree.tid) > 0 {
		undo_worktree_clear(&c.undo_worktree)
		c.undo_worktree, u.worktree = u.worktree, {}
		c.undo_worktree.at = time.tick_now()
	}
	if !here || send_has_draft(app) || c.last_send != nil {
		prompt_stash_return(&u.draft)
		return
	}
	home_send_end()
	if u.first {
		group := app.active_agent >= 0 && app.active_agent < app.agent_count ? app.agents[app.active_agent].group : app.new_chat_group
		start_new_chat_home(app, group)
		if send_has_draft(app) do _ = prompt_stash_save(app)
		g_claude_modes_draft = u.modes
	}
	ask_ui_composer_taken(app)
	composer_empty(app)
	if u.queued do queue_edit_clear()
	if u.exported {
		composer_load_prompt(app, u.draft.text, u.draft.atts[:])
		composer_quotes_absorb(app)
	} else {
		stash_text_apply(app, &u.draft) // composer_load_prompt restores inline images and files
		stash_parts_apply(app, &u.draft)
	}
	f := &app.composer_field
	f.cursor, f.sel_anchor, f.cursor_active, f.stick_bottom = f.len, -1, true, true
	app.beh.focused_id = ID_COMPOSER_INPUT
}

// ── Daemon ───────────────────────────────────────────────────────────────────

// Whether a message sent now could be taken back: it starts a turn of its own, and ending that
// turn ends nothing from before it. A dev server or a subagent an earlier turn left running lives in
// the same process as a follow-up.
undo_send_open :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if th.running do return false
	ji := daemon_find_job(d, th.id)
	return ji < 0 || (!live_main_busy(&d.jobs[ji]) && !live_may_lose(th, &d.jobs[ji]))
}

// A plain start or a follow-up to an idle process, never a steer into an active turn.
undo_send_started :: proc(th: ^Store_Thread, jid: string, first: bool, at: time.Tick) {
	n := len(th.messages)
	if n < 2 || len(jid) == 0 || th.messages[n-2].jid != jid do return
	reply := &th.messages[n-1]
	reply.undo_since, reply.undo_first = at, first
}

daemon_handle_undo_send :: proc(d: ^Daemon, fd: i32, obj: json.Object) {
	jid := json_obj_str(obj, "msg_id", "")
	if !journal_jid_ok(jid) do return
	tid := json_obj_str(obj, "thread_id", "")
	ok := daemon_undo_send(d, tid, jid)
	_ = daemon_send_line(fd, fmt.tprintf(`{{"ev":"undo_send","msg_id":"%s","ok":%v}}`, jid, ok))
	if ok {
		daemon_save_state(d, now = true)
		daemon_broadcast_state(d)
	}
}

// One operation on the daemon loop, with no intermediate stopped state and no file restore.
// The process is detached before the cut: neither a late token nor its exit can finish the
// previous reply. No "before edit" entry goes on the closed-session undo stack.
daemon_undo_send :: proc(d: ^Daemon, tid, jid: string) -> bool {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return false
	th := &d.state.threads[ti]
	if n := len(th.queued); n > 0 {
		q := &th.queued[n-1]
		if q.jid != jid || q.is_tag_prompt || len(q.by) > 0 do return false
		return daemon_remove_queued_at(d, ti, n-1, defer_sync = true)
	}
	if !undo_send_pair(th, jid) || t3_has_it(d, th) do return false
	if ji := daemon_find_job(d, tid); ji >= 0 {
		// A tool start can already be waiting in the pipe when the key arrives.
		daemon_drain_job_pipes(d, &d.jobs[ji])
		ti = store_find_thread(&d.state, tid)
		if ti < 0 do return false
		th = &d.state.threads[ti]
		if !undo_send_pair(th, jid) || len(th.queued) > 0 do return false
	}
	keep := len(th.messages) - 2
	reply := &th.messages[keep+1]
	if !undo_send_recent(reply.undo_since) || reply.jid != fmt.tprintf("%s.a", jid) do return false
	first := keep == 0 && reply.undo_first
	if first do for &ch in d.state.threads do if ch.parent_id == tid do return false

	pending := claude_refresh_gate_has_pending_turn(d, tid)
	ji := daemon_find_job(d, tid)
	codex_unasked := ji >= 0 && d.jobs[ji].codex != nil && !codex_server_turn_asked(d.jobs[ji].codex)
	keep_session, told := undo_keeps_session(th, keep, pending, ji >= 0 ? &d.jobs[ji] : nil)
	// Codex holds its conversation until it has closed its MCP servers, seconds after a polite stop,
	// and the next message would find it taken. Nothing of this turn is worth saving.
	if ji >= 0 && d.jobs[ji].codex != nil && d.jobs[ji].pid > 0 && !d.jobs[ji].exited do diri_proc_kill_group_hard(d.jobs[ji].pid)
	// Stop before any journal flush or other disk work can give the agent time to act.
	_ = daemon_supersede_active_job(d, tid, mark_steered = false)
	reflex_sidecar_abort_for_thread(tid)
	bg_compact_cancel(d, tid)
	turn_resume_on_stop(d, tid)
	checkpoint_turn_end(tid)
	journal_daemon_turn_end(d, th, nil)
	th.running, th.stopped = false, false
	limit_on_launch(th)
	journal_daemon_cut(d, th, keep, true)
	if first {
		store_thread_destroy(th)
		ordered_remove(&d.state.threads, ti)
	} else {
		keep_claude := claude_undo_prepare(th, keep, pending)
		reverts := th.codex_revert_turns
		store_thread_rewind(th, keep, keep_claude, keep_session)
		if p, kept := keep_session.?; kept && told {
			delete(th.undone_sid)
			th.undone_sid = strings.clone(thread_provider_sid(th, p))
		}
		// Codex never got this message. Counted, it would take the kept turn before it along.
		if codex_unasked do th.codex_revert_turns = min(th.codex_revert_turns, reverts)
		if len(th.codex_sid) > 0 do codex_fork_parent_rewound(d, th.codex_sid, th.messages[:])
		branch_clamp_children_sync(&d.state, tid, keep)
	}
	return true
}

// Gemini, Grok and the other ACP agents can open a session again but not go back in it. Starting
// a new one from Diri's copy of the chat would lose what the agent had read and worked out, so the
// session goes on, and the next message says that this one was taken back (undone_note).
// told = the agent got the message. nil = the next message starts from the kept messages.
undo_keeps_session :: proc(th: ^Store_Thread, keep: int, pending: bool, job: ^Daemon_Job) -> (p: Maybe(Agent_Provider), told: bool) {
	if keep <= 0 || len(th.host) > 0 do return
	user, last := &th.messages[keep], &th.messages[keep-1]
	if last.from_user || last.mention.is_cross_agent || len(user.model_id) == 0 || len(last.model_id) == 0 do return
	spec := model_spec_by_id(user.model_id)
	if spec.provider == .Claude || spec.provider == .Codex do return
	if spec.provider == .Acp && pi_is_model(spec.id) do return // its own protocol (pi_driver.odin)
	if model_spec_by_id(last.model_id).provider != spec.provider do return
	if spec.provider == .Acp {
		now, _ := acp_model_split(user.model_id)
		before, _ := acp_model_split(last.model_id)
		if now != before do return
	}
	sid := thread_provider_sid(th, spec.provider)
	if len(sid) == 0 do return
	told = !pending && (job == nil || acp_was_asked(job))
	return spec.provider, told
}

UNDONE_NOTE :: "[I withdrew my last message, the one just before this. Act as if I never sent it: whatever it asked, told or changed does not count, and what I said earlier still does. Don't mention this.]\n\n"

// The saved session still holds a message that was taken back: what to say about it, or "".
// A command has to start its message, so the note waits for the next one that isn't.
undone_note :: proc(th: ^Store_Thread, sid, prompt: string) -> string {
	if len(sid) == 0 || th.undone_sid != sid do return ""
	word, _, _ := strings.partition(prompt, " ")
	if strings.has_prefix(word, "/") && strings.count(word, "/") == 1 do return "" // not a path
	return UNDONE_NOTE
}

// Once the agent has the note, the message is dealt with.
undone_said :: proc(d: ^Daemon, job: ^Daemon_Job) {
	if !acp_was_asked(job) || !strings.has_prefix(job.acp.prompt, UNDONE_NOTE) do return
	ti := store_find_thread(&d.state, job.thread_id)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if len(th.undone_sid) == 0 || th.undone_sid != job.acp.session_id do return
	delete(th.undone_sid)
	th.undone_sid = ""
}
