package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// ── Who has answered, and who waits for whom ─────────────────────────────────
//
// A chat's agents each have a conversation of their own, so each one only knows what it is told about
// the others. With every message it gets what was said here since (group_excerpt), and who has not
// answered yet (group_open_text): without the second, "wait for the review, then fix it" sends an
// agent looking for a review that isn't there.
//
// What it does about that is its own choice, since only it can read the message. To wait, it calls
// diri_wait_for_session with mode "notify" and ends its turn. Store_Thread.waits_on keeps who it waits
// for, and once all of them have answered daemon_wait_pump hands it the replies the way it gets those of
// sessions it opened itself (the relay turns of group_chat.odin). No process is held meanwhile, the
// person can go on talking to it, and a restart loses nothing.
//
//   - several: one turn, when the last of them is done;
//   - one that failed, was closed or stopped by itself counts as done, and the agent is told so;
//   - one that is itself waiting isn't done: its last words were only that it waits;
//   - nor is one that sent a progress update, until it reports that it is done;
//   - one that answered while the agent was still asking to wait comes along with the others;
//   - two that would wait for each other: the second is refused, and told to finish its part;
//   - the person's next message brings what has come by then, and those are no longer waited for;
//   - Stop, and taking back or rewriting a message, ends the waiting;
//   - what a tagged agent says once its wait is over goes into the chat it was tagged in, as a new
//     reply (group_reopen_block).

GROUP_STOPPED_TEXT :: "(Stopped)"
GROUP_REPLY_MAX :: GROUP_RELAY_MAX // per reply: an agent asked to act on one needs all of it
GROUP_PROMPT_MAX :: 2000
GROUP_MAIN_MAX :: 20 * 1024 // all of it
GROUP_CHILD_MAX :: 12 * 1024
GROUP_OLD_MAX :: 850 // replies before the last one, for a tagged agent

// Also got this message, and has no block in the chat yet (daemon_tag_agent_op).
Group_Peer :: struct {
	id, label: string,
}

// ── What was said ────────────────────────────────────────────────────────────

Group_Line :: struct {
	who, text: string,
	id:        string, // where the whole of it is
	cut:       bool,
}

group_line :: proc(parent: ^Store_Thread, m: ^Store_Message, max_bytes: int) -> Group_Line {
	who := "User"
	if !m.from_user do who = model_spec_by_id(len(m.model_id) > 0 ? m.model_id : parent.model_id).label
	id := group_is_block(m) ? m.mention.child_thread_id : parent.id
	txt := strings.trim_space(m.text)
	if m.mention.failed do return {who = who, text = fmt.tprintf("(could not reply: %s)", len(m.mention.error_text) > 0 ? m.mention.error_text : "it stopped"), id = id}
	if txt == GROUP_STOPPED_TEXT do return {who = who, text = "(was stopped before it answered)", id = id}
	clipped := clip_utf8(txt, max_bytes)
	return {who = who, text = clipped, id = id, cut = len(clipped) < len(txt)}
}

// The newest that fit in `total`, in the order they were said. "" when there are none.
group_excerpt :: proc(lines: []Group_Line, total: int, chat_id: string, tools: bool, allocator := context.temp_allocator) -> string {
	if len(lines) == 0 do return ""
	from, used := len(lines), 0
	for from > 0 {
		need := len(lines[from - 1].text) + 48
		if used + need > total && from < len(lines) do break
		used += need
		from -= 1
	}
	sb := strings.builder_make(allocator)
	if from > 0 {
		fmt.sbprintf(&sb, "(%d earlier %s left out", from, from == 1 ? "message" : "messages")
		if tools && len(chat_id) > 0 do fmt.sbprintf(&sb, ": diri_read_session %s has them", chat_id)
		strings.write_string(&sb, ")\n")
	}
	for l, i in lines[from:] {
		if i > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, l.who)
		strings.write_string(&sb, ": ")
		strings.write_string(&sb, l.text)
		if !l.cut do continue
		strings.write_string(&sb, "…")
		if tools && len(l.id) > 0 do fmt.sbprintf(&sb, " (cut short here: diri_read_session %s has the rest)", l.id)
	}
	return strings.to_string(sb)
}

// ── Who has not answered ─────────────────────────────────────────────────────

Group_Open :: struct {
	id, label: string,
	asked:     string, // what it was asked, one line
	since:     i64,
	peer:      bool, // it got this very message too
}

// What `o` is doing, for the agent that reads about it. `s` nil: only that it hasn't answered.
@(private = "file")
group_open_state :: proc(s: ^Store_State, o: Group_Open, now: i64) -> string {
	if o.peer do return "got this same message and is working on its part"
	what := "is still working"
	if s != nil {
		if ti := store_find_thread(s, o.id); ti >= 0 {
			th := &s.threads[ti]
			switch {
			case pending_ask_active(&th.pending_ask) || len(th.tool_approvals) > 0:
				what = "needs the user's answer before it can go on"
			case th.limit.resume_at > 0:
				buf: [32]u8
				what = fmt.tprintf("is paused by a usage limit until %s", limit_format_time(buf[:], th.limit.resume_at, now))
			case len(th.waits_on) > 0:
				what = "is waiting for another agent's reply"
			}
		}
	}
	on := len(o.asked) > 0 ? fmt.tprintf(" (asked: \"%s\")", o.asked) : ""
	ago := ""
	if o.since > 0 && now > o.since {
		secs := now - o.since
		if secs < 60 do ago = fmt.tprintf(", %d s so far", secs)
		else if secs < 3600 do ago = fmt.tprintf(", %d min so far", secs / 60)
		else do ago = fmt.tprintf(", %d h %d min so far", secs / 3600, secs % 3600 / 60)
	}
	return fmt.tprintf("%s%s%s", what, on, ago)
}

// For the agent of `th`: who in the chat has no answer yet, and how to wait for one. "" when nobody.
// `tools`: it has Diri's tools; an agent on another machine doesn't, and gets the replies anyway.
group_open_text :: proc(s: ^Store_State, th: ^Store_Thread, open: []Group_Open, tools: bool, allocator := context.temp_allocator) -> string {
	if len(open) == 0 do return ""
	now := diri_now_unix()
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "[No reply yet from:]\n")
	new_ones, waited := 0, 0
	for o in open {
		mine := th != nil && group_waits_has(th, o.id)
		if mine do waited += 1
		else do new_ones += 1
		fmt.sbprintf(&sb, "%s (Diri session %s) %s.%s\n", o.label, o.id, group_open_state(s, o, now), mine ? " You are waiting for it: its reply starts a turn of yours." : "")
	}
	if !tools {
		strings.write_string(&sb, "Each reply comes to you as a new message when it is ready; act on it then only if the user asked you to. If the message below needs one, say in one line that you are waiting and end your turn. Otherwise answer as usual.")
		return strings.to_string(sb)
	}
	if new_ones > 0 {
		strings.write_string(&sb, "If the message below needs one of these replies, or your part comes after theirs: call diri_wait_for_session with the session_id and mode \"notify\", say in one line that you are waiting, and end your turn. The reply starts your next turn. Don't look for it elsewhere and don't do their part yourself. Otherwise answer as usual.")
	}
	if waited > 0 {
		if new_ones > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, "If the message below means a reply is no longer needed, call diri_wait_for_session with mode \"cancel\".")
	}
	return strings.to_string(sb)
}

group_open_block :: proc(m: ^Store_Message) -> Group_Open {
	return {
		id    = m.mention.child_thread_id,
		label = model_spec_by_id(m.model_id).label,
		asked = mention_compact_preview(m.mention.reply_to_preview, 72),
		since = m.started_at,
	}
}

group_open_add :: proc(open: ^[dynamic]Group_Open, o: Group_Open) {
	for &e in open do if e.id == o.id { // asked twice: the later one is what it works on
		e = o
		return
	}
	append(open, o)
}

// Whom `th`'s agent waits for, wherever that was asked: their last words may be settled already.
group_open_waits :: proc(s: ^Store_State, th: ^Store_Thread, open: ^[dynamic]Group_Open) {
	if s == nil || th == nil do return
	for id in group_waits_ids(th) do if ti := store_find_thread(s, id); ti >= 0 {
		group_open_add(open, {id = s.threads[ti].id, label = model_spec_by_id(s.threads[ti].model_id).label})
	}
}

// Puts what was said and who is still to answer in front of `base`.
group_prompt_join :: proc(said_head, said, open, base_head, base: string, allocator := context.temp_allocator) -> string {
	if len(said) == 0 && len(open) == 0 do return base
	sb := strings.builder_make(allocator)
	if len(said) > 0 {
		strings.write_string(&sb, said_head)
		strings.write_string(&sb, said)
		strings.write_string(&sb, "\n\n")
	}
	if len(open) > 0 {
		strings.write_string(&sb, open)
		strings.write_string(&sb, "\n\n")
	}
	strings.write_string(&sb, base_head)
	strings.write_string(&sb, base)
	return strings.to_string(sb)
}

// ── Waiting ──────────────────────────────────────────────────────────────────

// Store_Thread.waits_on is their ids with commas between.
group_waits_has :: proc(th: ^Store_Thread, id: string) -> bool {
	if len(th.waits_on) == 0 || len(id) == 0 do return false
	rest := th.waits_on
	for w in strings.split_by_byte_iterator(&rest, ',') do if w == id do return true
	return false
}

group_waits_ids :: proc(th: ^Store_Thread, allocator := context.temp_allocator) -> []string {
	if len(th.waits_on) == 0 do return nil
	return strings.split(strings.clone(th.waits_on, allocator), ",", allocator)
}

group_waits_add :: proc(th: ^Store_Thread, id: string) {
	if len(id) == 0 || group_waits_has(th, id) do return
	old := th.waits_on
	th.waits_on = len(old) > 0 ? strings.concatenate({old, ",", id}) : strings.clone(id)
	delete(old)
}

group_waits_remove :: proc(th: ^Store_Thread, id: string) -> bool {
	if !group_waits_has(th, id) do return false
	left := make([dynamic]string, 0, 4, context.temp_allocator)
	for w in group_waits_ids(th) do if w != id do append(&left, w)
	delete(th.waits_on)
	th.waits_on = strings.join(left[:], ",")
	return true
}

group_waits_clear :: proc(th: ^Store_Thread) {
	delete(th.waits_on)
	th.waits_on = ""
}

// What `id` said last may not be its answer: it is in a turn, paused in one, or waits itself.
group_midway :: proc(s: ^Store_State, id: string) -> bool {
	ti := store_find_thread(s, id)
	if ti < 0 do return false
	th := &s.threads[ti]
	return th.running || th.limit.resume_at > 0 || len(th.waits_on) > 0
}

// `id` has yet to give its answer: a turn is on or about to start, or it waits itself.
group_still_to_answer :: proc(d: ^Daemon, id: string) -> bool {
	ti := store_find_thread(&d.state, id)
	if ti < 0 do return false
	th := &d.state.threads[ti]
	if th.running || (th.background && !th.only_commands) || th.limit.resume_at > 0 || th.auto.at > 0 || len(th.waits_on) > 0 do return true
	if th.relay_held || th.closed_bg do return false
	if len(th.queued) > 0 && !daemon_queue_held(d, th) do return true
	return group_relay_due(th) >= 0
}

// Following who waits for whom from `from` arrives at `to`.
group_waits_reach :: proc(s: ^Store_State, from, to: string, depth := 0) -> bool {
	if from == to do return true
	if depth > 16 do return false
	ti := store_find_thread(s, from)
	if ti < 0 do return false
	rest := s.threads[ti].waits_on
	for w in strings.split_by_byte_iterator(&rest, ',') do if group_waits_reach(s, w, to, depth + 1) do return true
	return false
}

Group_Wait_Answer :: enum u8 {
	Waiting,
	Done, // nothing to wait for: it has answered, or is gone
	Circle,
}

// The agent of `waiter` wants the reply of `id`.
group_wait_on :: proc(d: ^Daemon, waiter, id: string) -> Group_Wait_Answer {
	wi := store_find_thread(&d.state, waiter)
	if wi < 0 || waiter == id do return .Circle
	th := &d.state.threads[wi]
	if group_waits_reach(&d.state, id, waiter) do return .Circle
	if id == th.parent_id && th.turn_by == id do return .Circle // it is that agent's question being answered
	if !group_still_to_answer(d, id) do return .Done
	group_waits_add(th, id)
	return .Waiting
}

// `id` is done, and the agent of `th` hasn't had its answer.
@(private = "file")
group_wait_unheard :: proc(th: ^Store_Thread, id: string) -> bool {
	#reverse for &m in th.messages do if !m.from_user && m.mention.child_thread_id == id && !group_mid_task(&m) do return !m.mention.taken
	return true
}

// `id`'s reply, marked or posted for the agent of `waiter` (group_relay_due finds it).
@(private = "file")
group_wait_deliver :: proc(d: ^Daemon, waiter, id: string) {
	wi := store_find_thread(&d.state, waiter)
	if wi < 0 do return
	ti := store_find_thread(&d.state, id)
	text: string
	if ti >= 0 {
		// Its own words: in a chat, the last message can be another agent's.
		if li := group_live_msg_idx(d.state.threads[ti].messages[:]); li >= 0 do text = strings.trim_space(d.state.threads[ti].messages[li].text)
	}
	msgs := d.state.threads[wi].messages[:]
	#reverse for &m in msgs {
		if m.from_user || m.mention.child_thread_id != id || m.mention.pending || group_mid_task(&m) do continue
		if m.mention.relay do return // it comes anyway
		if m.mention.taken do break
		if ti < 0 || m.mention.failed || (len(text) > 0 && strings.trim_space(m.text) == text) || (len(text) == 0 && m.text == GROUP_STOPPED_TEXT) {
			m.mention.relay = true
			return
		}
		break
	}
	if ti < 0 {
		group_relay_post(d, waiter, id, "", "(This session was closed before it answered.)", .Finished, agent_only = true)
		return
	}
	th := &d.state.threads[ti]
	if len(text) == 0 && len(th.last_error) > 0 do text = fmt.tprintf("It could not reply: %s", clip_utf8(th.last_error, RELAY_ERROR_MAX))
	if len(text) == 0 do text = GROUP_STOPPED_TEXT
	group_relay_post(d, waiter, id, strings.clone(th.model_id, context.temp_allocator), strings.clone(text, context.temp_allocator), .Finished, agent_only = true)
}

// Hands `tidx`'s agent the replies it waits for. `all`: only once every one of them has come.
// Returns whether anything changed.
group_waits_settle :: proc(d: ^Daemon, tidx: int, all: bool) -> bool {
	th := &d.state.threads[tidx]
	if len(th.waits_on) == 0 do return false
	ids := group_waits_ids(th)
	if all do for id in ids do if group_still_to_answer(d, id) do return false
	waiter := strings.clone(th.id, context.temp_allocator)
	done := 0
	for id in ids {
		if !all && group_still_to_answer(d, id) do continue
		group_wait_deliver(d, waiter, id)
		_ = group_waits_remove(&d.state.threads[store_find_thread(&d.state, waiter)], id)
		done += 1
	}
	if done == 0 do return false
	group_relay_check(&d.state, waiter)
	return true
}

// Daemon loop, before daemon_relay_pump, which starts the turns.
daemon_wait_pump :: proc(d: ^Daemon) {
	changed := false
	for i in 0 ..< len(d.state.threads) {
		th := &d.state.threads[i]
		if len(th.waits_on) == 0 || th.running do continue
		if group_waits_settle(d, i, true) do changed = true
	}
	if changed {
		daemon_save_soon(d)
		daemon_state_soon(d)
	}
}

// A tagged agent goes on by itself (replies it was owed came): what it says now belongs in the chat it
// was tagged in, below what came before it.
group_reopen_block :: proc(d: ^Daemon, tidx: int) -> bool {
	th := &d.state.threads[tidx]
	if !th.tagged_turn || len(th.task_by) > 0 do return false
	pi := store_find_thread(&d.state, th.parent_id)
	if pi < 0 || group_find_pending(&d.state.threads[pi], th.id) >= 0 do return false
	pth := &d.state.threads[pi]
	#reverse for &m in pth.messages {
		if !group_is_block(&m) || group_agent_only(&m) || m.mention.child_thread_id != th.id do continue
		sender := strings.clone(m.mention.reply_to_sender, context.temp_allocator)
		preview := strings.clone(m.mention.reply_to_preview, context.temp_allocator)
		group_post_block(pth, th.id, th.model_id, sender, preview, diri_now_unix())
		pth.updated_at = diri_now_unix()
		return true
	}
	return false
}

// The turn didn't start after all: the block is still the chat's last message.
group_unopen_block :: proc(d: ^Daemon, child_id: string) {
	ci := store_find_thread(&d.state, child_id)
	if ci < 0 do return
	d.state.threads[ci].relay_check = true
	pi := store_find_thread(&d.state, d.state.threads[ci].parent_id)
	if pi < 0 do return
	pth := &d.state.threads[pi]
	n := len(pth.messages)
	if n == 0 || !pth.messages[n - 1].mention.pending || pth.messages[n - 1].mention.child_thread_id != child_id do return
	m := pop(&pth.messages)
	store_message_destroy(&m)
}

// An agent on another machine can't ask to be told later: it waits for whoever it was told about.
// `idxs`: their replies to come, in the chat `chat`.
group_waits_toolless :: proc(s: ^Store_State, waiter, chat: string, idxs: []int) {
	wi, ci := store_find_thread(s, waiter), store_find_thread(s, chat)
	if wi < 0 || ci < 0 || len(s.threads[wi].host) == 0 do return
	for i in idxs {
		if i < 0 || i >= len(s.threads[ci].messages) do continue
		m := &s.threads[ci].messages[i]
		id := group_is_block(m) ? m.mention.child_thread_id : chat
		if id == waiter || group_waits_reach(s, id, waiter) do continue
		group_waits_add(&s.threads[wi], id)
	}
}

// A message of the person's, or of an agent's, goes to `th`'s agent: whose work it is on, and what it
// knows of its chat.
group_turn_from :: proc(d: ^Daemon, th: ^Store_Thread, by: string, tag: bool, synced: int, pending: []int) {
	group_task_from(th, by)
	if tag do th.tagged_turn = true
	else if len(by) == 0 || by == th.parent_id { // not a question from one of its own; resumed after a limit it still answers the tag
		pi := store_find_thread(&d.state, th.parent_id)
		th.tagged_turn &&= pi >= 0 && group_find_pending(&d.state.threads[pi], th.id) >= 0
	}
	if synced < 0 do return
	group_apply_main_sync(th, synced, pending)
	group_waits_toolless(&d.state, th.id, th.id, pending)
}

// Stop in `chat`: nobody in it goes on by itself when a reply comes.
group_waits_stop :: proc(s: ^Store_State, chat: string) {
	for &th in s.threads do if th.id == chat || (th.parent_id == chat && th.tagged_turn) do group_waits_clear(&th)
}

// {"op":"wait_on","thread_id":…,"session_ids":[…],"cancel":false}: diri_wait_for_session's "notify" and
// "cancel". Answers which of them it waits for now, which have answered, and which wait for it.
daemon_wait_on_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	waiter := strings.clone(json_obj_str(obj, "thread_id", ""), context.temp_allocator)
	wi := store_find_thread(&d.state, waiter)
	if wi < 0 {
		daemon_send_line(client_fd, `{"ev":"mcp_result","ok":false,"error":"Only a Diri chat can be told later. Leave mode out to wait here."}`)
		return
	}
	cancel := json_obj_bool(obj, "cancel", false)
	arr, _ := obj["session_ids"].(json.Array)
	lists: [Group_Wait_Answer]strings.Builder
	for &b in lists do b = strings.builder_make(context.temp_allocator)
	put :: proc(b: ^strings.Builder, id: string) {
		if strings.builder_len(b^) > 0 do strings.write_byte(b, ',')
		json_write_str(b, id)
	}
	if cancel && len(arr) == 0 do group_waits_clear(&d.state.threads[wi])
	done := make([dynamic]string, 0, 4, context.temp_allocator)
	for v in arr {
		id, is_s := v.(json.String)
		if !is_s do continue
		if cancel {
			_ = group_waits_remove(&d.state.threads[wi], string(id))
			continue
		}
		ans := group_wait_on(d, waiter, string(id))
		if ans == .Done do append(&done, string(id))
		else do put(&lists[ans], string(id))
	}
	// Answered since it was told who hasn't: with others still to come, that reply comes with theirs.
	for id in done {
		later := strings.builder_len(lists[.Waiting]) > 0 && group_wait_unheard(&d.state.threads[wi], id)
		if later do group_waits_add(&d.state.threads[wi], id)
		put(&lists[later ? .Waiting : .Done], id)
	}
	daemon_save_state(d)
	daemon_broadcast_state(d)
	daemon_send_line(client_fd, fmt.tprintf(`{{"ev":"mcp_result","ok":true,"waiting":[%s],"finished":[%s],"waits_for_you":[%s]}}`,
		strings.to_string(lists[.Waiting]), strings.to_string(lists[.Done]), strings.to_string(lists[.Circle])))
}

// diri_wait_for_session with mode "notify" or "cancel". handled = false: wait here after all (everyone
// named has answered, or this daemon is older than the mode).
mcp_wait_notify :: proc(srv: ^Mcp_Server, ids: []string, cancel: bool, allocator := context.allocator) -> (text: string, is_error, handled: bool) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"wait_on","thread_id":`)
	json_write_str(&sb, srv.caller_session_id)
	strings.write_string(&sb, `,"session_ids":[`)
	for id, i in ids {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, id)
	}
	fmt.sbprintf(&sb, `],"cancel":%v}}`, cancel)
	connected, res, snap, _, err := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(sb), 1500, context.temp_allocator, total_ms = 3000)
	defer mcp_state_snapshot_destroy(&snap)
	if !connected do return strings.clone(err, allocator), true, true
	v, perr := json.parse(transmute([]u8)res, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	if perr != .None || o == nil do return cancel ? strings.clone(`{"ok":true}`, allocator) : "", false, cancel
	if !json_obj_bool(o, "ok", false) do return strings.clone(json_obj_str(o, "error", "Not possible here"), allocator), true, true
	if cancel do return strings.clone(`{"ok":true,"note":"No longer waiting."}`, allocator), false, true
	waiting, _ := o["waiting"].(json.Array)
	circle, _ := o["waits_for_you"].(json.Array)
	if len(circle) > 0 && len(waiting) == 0 {
		return strings.clone("That session is waiting for you, so waiting for it would never end. Do your part with what you have and end your turn; it goes on with your reply.", allocator), true, true
	}
	if len(waiting) == 0 do return "", false, false
	out := strings.builder_make(allocator)
	strings.write_string(&out, `{"settled":false,"waiting_for":`)
	wb, _ := json.marshal(waiting, allocator = context.temp_allocator)
	strings.write_string(&out, string(wb))
	strings.write_string(&out, `,"note":"End your turn now, saying in one line that you are waiting. `)
	strings.write_string(&out, len(waiting) > 1 ? `The replies start your next turn once all of them are in."}` : `The reply starts your next turn."}`)
	return strings.to_string(out), false, true
}
