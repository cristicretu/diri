package diri

// Follow-ups waiting behind a running agent: the queue in the daemon. queue_chat.odin draws it.
//
//   Waiting   sent while the agent is in a turn. Goes when every message before it has gone.
//   Next      Steer was asked for and there is no way into the turn right now. Ahead of every
//             Waiting message, in the order asked; goes into the turn as soon as it can be read
//             there (daemon_queue_pump), else first when the turn ends. Never restarts the turn.
//   Held      the person stopped the agent, or Diri closed mid-turn: nothing goes by itself. The
//             first one shows Send now. Sending anything starts it again; the rest follow after that turn.
//
//   Waiting --Steer--> sent into the turn | Next          (daemon_queue_steer)
//   any     --Edit---> the same message with other words  (daemon_edit_queued; in a split queue_edit_*)
//   Next    --Stop---> Waiting, and the queue is Held     (daemon_queue_on_stop)
//
// Whether a message can go at all is send_choose's call (live_turns.odin).

import "core:fmt"
import "core:strings"
import "core:time"

// ── Daemon ───────────────────────────────────────────────────────────────────

// Where a message goes: after the other Next ones when steered, else in front of `before` (its old
// neighbour, "" = none). A neighbour already sent means this one's turn has come too.
queue_slot :: proc(th: ^Store_Thread, steer: bool, before: string) -> int {
	next := 0
	for next < len(th.queued) && th.queued[next].steer do next += 1
	if steer do return next
	if len(before) == 0 do return len(th.queued)
	for &q, i in th.queued do if q.id == before do return i
	return next
}

daemon_enqueue_message :: proc(
	d: ^Daemon,
	tidx: int,
	spec: Model_Spec,
	prompt: string,
	req_cwd: string,
	attachments: []string,
	by: string = "",
	steer: bool = false,
	before: string = "",
	is_tag_prompt: bool = false,
	defer_sync: bool = false,
	event_reply: ^Event_Turn_Reply = nil,
) -> string {
	if tidx < 0 || tidx >= len(d.state.threads) do return ""
	th := &d.state.threads[tidx]
	d.next_seq += 1
	qm := Queued_Message{
		id            = fmt.aprintf("q-%d-%d", diri_now_unix(), d.next_seq),
		prompt        = strings.clone(prompt),
		model_id      = strings.clone(spec.id),
		cwd           = strings.clone(req_cwd),
		queued_at     = diri_now_unix(),
		effort        = spec.effort,
		extra_args    = strings.clone(th.extra_args),
		by            = strings.clone(by),
		steer         = steer,
		is_tag_prompt = is_tag_prompt,
		event_reply   = event_turn_reply_clone(event_reply),
	}
	for att in attachments {
		if len(att) > 0 do append(&qm.attachments, strings.clone(att))
	}
	at := queue_slot(th, steer, before)
	inject_at(&th.queued, at, qm)
	journal_daemon_queued(d, th, &th.queued[at]) // thread_journal.odin
	th.updated_at = diri_now_unix()
	if !defer_sync {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	return qm.id
}

daemon_remove_queued_at :: proc(d: ^Daemon, tidx: int, qidx: int, defer_sync := false) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) do return false
	th := &d.state.threads[tidx]
	if qidx < 0 || qidx >= len(th.queued) do return false
	journal_daemon_unqueued(d, th.id, &th.queued[qidx]) // thread_journal.odin
	queued_message_destroy(&th.queued[qidx])
	ordered_remove(&th.queued, qidx)
	th.updated_at = diri_now_unix()
	if !defer_sync {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	return true
}

// Moves queued[qidx] one slot up (delta = -1) or down (delta = +1), keeping the steered-first
// partition invariant intact so items send in the new order.
queue_reorder_slice :: proc(queued: []Queued_Message, qidx, delta: int) -> bool {
	if delta != -1 && delta != 1 do return false
	if qidx < 0 || qidx >= len(queued) do return false
	target := qidx + delta
	if target < 0 || target >= len(queued) do return false
	s_from := queued[qidx].steer
	s_to := queued[target].steer
	queued[qidx], queued[target] = queued[target], queued[qidx]
	// Preserve slot steer priority so queue_slot's steered-first prefix invariant holds.
	queued[qidx].steer = s_from
	queued[target].steer = s_to
	return true
}

daemon_reorder_queued :: proc(d: ^Daemon, tidx: int, queue_id: string, delta: int) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) || len(queue_id) == 0 do return false
	th := &d.state.threads[tidx]
	qidx := -1
	for &q, i in th.queued {
		if q.id == queue_id {
			qidx = i
			break
		}
	}
	if !queue_reorder_slice(th.queued[:], qidx, delta) do return false
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

// Other words for a waiting message. It keeps its place.
queued_message_set :: proc(q: ^Queued_Message, prompt: string, attachments: []string) {
	text := strings.clone(prompt)
	atts := make([dynamic]string, 0, len(attachments))
	for a in attachments do if len(a) > 0 do append(&atts, strings.clone(a))
	delete(q.prompt)
	for a in q.attachments do delete(a)
	delete(q.attachments)
	q.prompt, q.attachments = text, atts
}

daemon_edit_queued :: proc(d: ^Daemon, tidx: int, queue_id, prompt: string, attachments: []string) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) || (len(prompt) == 0 && len(attachments) == 0) do return false
	th := &d.state.threads[tidx]
	for &q in th.queued do if q.id == queue_id {
		journal_daemon_unqueued(d, th.id, &q) // thread_journal.odin
		queued_message_set(&q, prompt, attachments)
		journal_daemon_queued(d, th, &q)
		th.updated_at = diri_now_unix()
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true
	}
	return false
}

// Sends one queued message. False = it keeps waiting: the agent is in a turn, or ending that turn
// would end its subagents (send_choose, live_turns.odin). `live_only`: not if it means a new process.
daemon_pop_and_launch_queued :: proc(d: ^Daemon, tidx: int, qidx: int, is_steer: bool, live_only := false) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) do return false
	th := &d.state.threads[tidx]
	if qidx < 0 || qidx >= len(th.queued) do return false

	spec := model_spec_by_id(len(th.queued[qidx].model_id) > 0 ? th.queued[qidx].model_id : (len(th.model_id) > 0 ? th.model_id : model_default_id()))
	spec.effort = effort_clamp(spec, th.queued[qidx].effort)
	// The message's arguments count for the choice, and stay the chat's only if it goes.
	chat_args := th.extra_args
	if len(th.queued[qidx].extra_args) > 0 do th.extra_args = th.queued[qidx].extra_args
	cwd_tmp := strings.clone(len(th.queued[qidx].cwd) > 0 ? th.queued[qidx].cwd : th.cwd, context.temp_allocator)
	choice := live_choose(d, th, spec, cwd_tmp, is_steer)
	th.extra_args = chat_args
	if choice == .Queue || (live_only && choice != .Live) do return false

	if len(th.queued[qidx].extra_args) > 0 && th.extra_args != th.queued[qidx].extra_args {
		delete(th.extra_args)
		th.extra_args = strings.clone(th.queued[qidx].extra_args)
	}
	before := qidx + 1 < len(th.queued) ? strings.clone(th.queued[qidx + 1].id, context.temp_allocator) : ""
	q := th.queued[qidx]
	ordered_remove(&th.queued, qidx)
	defer queued_message_destroy(&q)

	prompt_tmp := strings.clone(q.prompt, context.temp_allocator)
	atts_tmp := make([]string, len(q.attachments), context.temp_allocator)
	for a, i in q.attachments {
		atts_tmp[i] = strings.clone(a, context.temp_allocator)
	}
	delete(d.journal.pending_jid)
	d.journal.pending_jid = strings.clone(q.jid) // same journal id as when it was queued
	cli_prompt := ""
	next_synced := -1
	next_pending: [dynamic]int
	defer delete(next_pending)
	if q.is_tag_prompt && len(th.parent_id) > 0 {
		if pi := store_find_thread(&d.state, th.parent_id); pi >= 0 {
			cli_prompt, next_synced = build_mention_context_prompt(
				&d.state.threads[pi], th.id, th.parent_synced_msg_count, prompt_tmp,
				context.temp_allocator, th.parent_pending_idxs[:], &next_pending,
				s = &d.state, asked_by_agent = len(q.by) > 0, tools = len(th.host) == 0,
			)
		}
	}
	can_undo := !q.is_tag_prompt && len(q.by) == 0 && !q.event_reply.armed && undo_send_open(d, th)
	sent_at := time.tick_now()
	// `before`: the process may close its input at this very moment, and the message keeps its place.
	q_reply: ^Event_Turn_Reply = q.event_reply.armed ? &q.event_reply : nil
	ch_choice := daemon_submit(d, tidx, spec, prompt_tmp, cwd_tmp, atts_tmp, is_steer, by = strings.clone(q.by, context.temp_allocator), cli_prompt = cli_prompt, before = before, is_tag_prompt = q.is_tag_prompt, event_reply = q_reply)
	// It waited only a moment: the person's ⌘Z may still be on its way (undo_send.odin).
	if can_undo && ch_choice != .Queue do undo_send_started(&d.state.threads[tidx], q.jid, false, sent_at)
	if next_synced >= 0 && ch_choice != .Queue {
		if ci := store_find_thread(&d.state, th.id); ci >= 0 {
			group_apply_child_sync(&d.state.threads[ci], next_synced, next_pending[:])
			if len(q.by) == 0 do group_waits_toolless(&d.state, d.state.threads[ci].id, d.state.threads[ci].parent_id, next_pending[:])
		}
	}
	return true
}

daemon_maybe_drain_next_queued :: proc(d: ^Daemon, thread_id: string) -> bool {
	tidx := store_find_thread(&d.state, thread_id)
	if tidx < 0 || len(d.state.threads[tidx].queued) == 0 do return false
	return daemon_pop_and_launch_queued(d, tidx, 0, false)
}

// Steer (or Send) on a queued message, "" = the first one not asked for yet. What can't go now is Next.
daemon_queue_steer :: proc(d: ^Daemon, tidx: int, queue_id: string) {
	th := &d.state.threads[tidx]
	qidx := -1
	for &q, i in th.queued {
		if len(queue_id) > 0 ? q.id == queue_id : !q.steer {
			qidx = i
			break
		}
	}
	if qidx < 0 || daemon_pop_and_launch_queued(d, tidx, qidx, true) do return
	th = &d.state.threads[tidx]
	if th.queued[qidx].steer do return
	q := th.queued[qidx]
	ordered_remove(&th.queued, qidx)
	q.steer = true
	inject_at(&th.queued, queue_slot(th, true, ""), q)
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

daemon_queue_on_stop :: proc(th: ^Store_Thread) {
	for &q in th.queued do q.steer = false
}

// Daemon loop: a Next message goes into the turn once the agent can read it there.
daemon_queue_pump :: proc(d: ^Daemon) {
	now := live_now_ms()
	if now - d.queue_pump_ms < 250 do return
	d.queue_pump_ms = now
	for ji := 0; ji < len(d.jobs); ji += 1 {
		job := &d.jobs[ji]
		if job.exited || job.stopped_by_user || !live_main_busy(job) do continue
		tidx := store_find_thread(&d.state, job.thread_id)
		if tidx < 0 do continue
		th := &d.state.threads[tidx]
		if len(th.queued) == 0 || !th.queued[0].steer || th.limit.resume_at != 0 do continue
		_ = daemon_pop_and_launch_queued(d, tidx, 0, true, live_only = true)
	}
}

// For the apps (live_sync_thread): messages wait and nothing is going to send them.
daemon_queue_held :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if len(th.queued) == 0 || th.running || th.elsewhere || th.limit.resume_at != 0 || (th.auto.at != 0 && !th.auto.network) do return false
	ji := daemon_find_job(d, th.id)
	return ji < 0 || d.jobs[ji].stopped_by_user
}

// ── Editing ──────────────────────────────────────────────────────────────────

// A queued message taken back into the composer: the next send from that chat takes its place.
@(private = "file", thread_local)
g_queue_edit: struct {
	tid:    string,
	before: string, // the message that was behind it
}

queue_edit_clear :: proc() {
	delete(g_queue_edit.tid)
	delete(g_queue_edit.before)
	g_queue_edit = {}
}

queue_edit_begin :: proc(tid: string, queued: []Queued_Message, qidx: int) {
	queue_edit_clear()
	if qidx + 1 >= len(queued) do return // the last one goes back to the end anyway
	g_queue_edit.tid = strings.clone(tid)
	g_queue_edit.before = strings.clone(queued[qidx + 1].id)
}

// At send. "" = not an edited message.
queue_edit_take :: proc(tid: string) -> string {
	if len(g_queue_edit.tid) == 0 || g_queue_edit.tid != tid do return ""
	before := strings.clone(g_queue_edit.before, context.temp_allocator)
	queue_edit_clear()
	return before
}
