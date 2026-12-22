package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// ── Group chat: tagged agents reply in the timeline by when they started ─────
// Before: a tagged agent's reply was appended to the parent thread only when its turn ended,
// and while it worked its "•••" bubble was drawn after the whole thread. So whatever else
// happened meanwhile (the main agent's turn, a follow-up) always landed above it, and the
// tagged agent was "always at the bottom".
//
// Now, when an agent is tagged, the daemon posts the person's message and, right after it, an
// empty reply block per tagged agent (mention.pending). The block's index is its place in the
// timeline, fixed at start. While the agent works, the GUI draws that block from the agent's
// own (child) thread: "•••" until text arrives, then the streaming text. When the turn ends the
// daemon writes the final text into the block in place. Rules:
//   - blocks are ordered by start; later blocks (other agents, follow-ups) append below;
//   - two agents streaming at once each fill their own block; nothing interleaves or moves;
//   - the main agent's own reply is the last message that is not a tagged block;
//   - a tagged agent that fails gets "Couldn't reply" in its block; stopped keeps its partial
//     text or "(Stopped)";
//   - Stop in a conversation stops every agent typing in it (main and tagged);
//   - on daemon start, blocks left pending by a crash settle from the child thread.

// reply_to_sender of what a session sent its parent's agent: a report (diri_report_to_parent) or a
// message (diri_send_message). Both are agent_only.
GROUP_FROM_REPORT :: "Delegated task"
GROUP_FROM_MESSAGE :: "Message"

// Posted for the parent's agent, not drawn: everything a session it opened sends up, unless the
// session was tagged. Reports from before agent_only existed are recognised by their sender label.
group_agent_only :: #force_inline proc(m: ^Store_Message) -> bool {
	if m.from_user || !m.mention.is_cross_agent do return false
	return m.mention.agent_only || m.mention.reply_to_sender == GROUP_FROM_REPORT
}

// A reply posted into a parent thread on behalf of a tagged (child) agent.
group_is_block :: #force_inline proc(m: ^Store_Message) -> bool {
	return !m.from_user && m.mention.is_cross_agent && len(m.mention.child_thread_id) > 0
}

// Index of the main agent's latest reply (the one its running job streams into), or -1.
group_live_msg_idx :: proc(msgs: []Store_Message) -> int {
	for i := len(msgs) - 1; i >= 0; i -= 1 {
		m := &msgs[i]
		if m.from_user do continue
		if group_is_block(m) do continue
		return i
	}
	return -1
}

// Earliest pending block of `child_id` in `pth`, or -1.
group_find_pending :: proc(pth: ^Store_Thread, child_id: string) -> int {
	for &m, i in pth.messages {
		if m.mention.pending && m.mention.child_thread_id == child_id do return i
	}
	return -1
}

group_post_block :: proc(pth: ^Store_Thread, child_id, model_id, sender_lbl, preview: string, now: i64) {
	append(&pth.messages, Store_Message{
		from_user  = false,
		model_id   = strings.clone(model_id),
		text       = strings.clone(""),
		started_at = now,
		mention    = Message_Mention_Info{
			sender_model_id  = strings.clone(model_id),
			reply_to_sender  = strings.clone(sender_lbl),
			reply_to_preview = strings.clone(preview),
			child_thread_id  = strings.clone(child_id),
			parent_thread_id = strings.clone(pth.id),
			is_cross_agent   = true,
			pending          = true,
		},
	})
}

// Writes a finished turn into the block in place.
group_settle_block :: proc(m: ^Store_Message, text: string, worked_secs: int, err: string) {
	t := strings.trim_space(text)
	delete(m.text)
	m.text = strings.clone(t)
	if worked_secs > 0 do m.worked_secs = worked_secs
	m.mention.pending = false
	if len(t) == 0 && len(err) > 0 {
		m.mention.failed = true
		delete(m.mention.error_text)
		m.mention.error_text = strings.clone(err)
	} else if len(t) == 0 {
		delete(m.text)
		m.text = strings.clone("(Stopped)")
	}
}

// Latest assistant text of a child thread ("" when none).
group_child_text :: proc(ch: ^Store_Thread) -> (text: string, worked: int) {
	for i := len(ch.messages) - 1; i >= 0; i -= 1 {
		m := &ch.messages[i]
		if m.from_user do return "", 0
		return m.text, m.worked_secs
	}
	return "", 0
}

// Settles the pending block a child turn was feeding. Returns false when the parent has none
// (legacy flow: the caller appends the reply as before).
group_settle_child_turn :: proc(s: ^Store_State, child_id: string, text: string, worked_secs: int, err: string) -> bool {
	ci := store_find_thread(s, child_id)
	if ci < 0 do return false
	pi := store_find_thread(s, s.threads[ci].parent_id)
	if pi < 0 do return false
	bi := group_find_pending(&s.threads[pi], child_id)
	if bi < 0 do return false
	m := &s.threads[pi].messages[bi]
	group_settle_block(m, text, worked_secs, err)
	// An agent tagged it: that agent gets the reply, or the failure. The person's own tags only show.
	// Words from the person went into work its parent gave it: what came of that is still the parent's.
	asked := m.mention.reply_to_sender != "You" || (m.mention.direct && s.threads[ci].turn_by == s.threads[ci].parent_id)
	reported := fam_turn_reported(&s.threads[ci], s.threads[ci].parent_id)
	m.mention.relay = asked && !reported && (len(strings.trim_space(text)) > 0 || len(err) > 0)
	s.threads[pi].updated_at = diri_now_unix()
	return true
}

// Blocks left pending when the daemon last stopped (no job survives a restart). A child paused for a
// usage limit still answers: the daemon resumes it at the reset.
group_repair_pending :: proc(s: ^Store_State) -> (repaired: int) {
	for &pth in s.threads {
		for &m in pth.messages {
			if !m.mention.pending do continue
			txt, worked := "", 0
			if ci := store_find_thread(s, m.mention.child_thread_id); ci >= 0 {
				if s.threads[ci].limit.resume_at > 0 do continue
				txt, worked = group_child_text(&s.threads[ci])
			}
			group_settle_block(&m, txt, worked, "")
			repaired += 1
		}
	}
	return
}

// Child thread ids with a pending block in `pth` (Stop stops them with the main agent).
group_pending_children :: proc(pth: ^Store_Thread, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 4, allocator)
	for &m in pth.messages {
		if !m.mention.pending do continue
		dup := false
		for c in out do if c == m.mention.child_thread_id { dup = true; break }
		if !dup do append(&out, m.mention.child_thread_id)
	}
	return out
}

// ── Replies back to the agent that asked ─────────────────────────────────────
// A chat or terminal an agent opens (diri_open_session), messages or tags is that agent's background
// task, the way Claude Code's background agents are. Its reply is posted in the agent's chat with
// `mention.relay` set, and the agent gets it as input, without anyone waiting:
//   - the agent is idle: a turn starts at once, answering the posted reply (nothing is added in the
//     person's name);
//   - the agent is in a turn: when that turn ends; replies that arrived meanwhile go in one turn;
//   - the person's queued message goes first and carries them in front of it (group_relay_prompt);
//   - the person pressed Stop: they wait for the person's next message (Store_Thread.relay_held);
//   - paused for a usage limit: they go with the turn that resumes it;
//   - the agent waited for that reply and got it (diri_wait_for_session): not again (relay_taken).
// Replies to the person's own @tags only show. Failures are relayed too: an agent must learn that
// what it started won't answer.
// Terminal parents get theirs typed in instead (fam_turn_finished, term_family.odin).

// Parent and child talk freely, and only they do: each turn's reply goes to whoever the turn answers.
//   - the person's message: stays in the chat;
//   - a message from its parent or a child (diri_send_message, diri_open_session's prompt, an agent's
//     tag): back to that session;
//   - replies it was owed (the turns above): to whoever gave it the work it is on (task_by), so a
//     child's answer to a question goes back up, and the parent's turn on that answer goes to the
//     parent's own task giver, never back down: no ping-pong.

GROUP_RELAY_MAX :: 8 * 1024 // per reply; the rest is in the session

// `by` is `th`'s parent or one of its children, a chat or a terminal.
group_relative :: proc(d: ^Daemon, th: ^Store_Thread, by: string) -> bool {
	if len(by) == 0 || by == th.id do return false
	if by == th.parent_id do return true
	if ci := store_find_thread(&d.state, by); ci >= 0 do return d.state.threads[ci].parent_id == th.id
	if r, ok := fam_row(by); ok do return r.parent == th.id
	return false
}

// A message `by` starts a turn of `th` with: the work it is on now comes from them, unless a child
// is only asking something.
group_task_from :: proc(th: ^Store_Thread, by: string) {
	if len(by) > 0 && by != th.parent_id do return
	if len(by) > 0 && len(th.result) > 0 { // new work: the last result isn't its answer (session_result.odin)
		delete(th.result)
		th.result = ""
	}
	if th.task_by == by do return
	delete(th.task_by)
	th.task_by = strings.clone(by)
}

// `from`'s reply, posted in `to` (a chat or a terminal) for its agent. `agent_only`: not drawn in
// `to`'s chat (a child writing to its parent; see group_agent_only).
group_relay_post :: proc(d: ^Daemon, to, from, from_model, text: string, kind: Fam_Message_Kind, agent_only := false) {
	if fam_post(d, to, from, text, kind) do return // a terminal: typed in when its agent is idle
	ti := store_find_thread(&d.state, to)
	if ti < 0 do return
	append(&d.state.threads[ti].messages, Store_Message{
		from_user = false,
		model_id  = strings.clone(from_model),
		text      = strings.clone(text),
		mention   = Message_Mention_Info{
			sender_model_id  = strings.clone(from_model),
			reply_to_sender  = strings.clone(kind == .Message ? GROUP_FROM_MESSAGE : ""),
			child_thread_id  = strings.clone(from),
			parent_thread_id = strings.clone(to),
			is_cross_agent   = true,
			relay            = true,
			agent_only       = agent_only,
		},
	})
	d.state.threads[ti].updated_at = diri_now_unix()
	d.state.threads[ti].relay_check = true
}

// Index of the latest reply this thread's agent hasn't had, -1 when none.
group_relay_due :: proc(th: ^Store_Thread) -> int {
	for i := len(th.messages) - 1; i >= 0; i -= 1 {
		m := &th.messages[i]
		if m.mention.relay && !m.mention.pending do return i
	}
	return -1
}

// The replies this thread's agent hasn't had, framed with who sent them. "" when none.
group_relay_text :: proc(s: ^Store_State, tidx: int, allocator := context.temp_allocator) -> string {
	th := &s.threads[tidx]
	sb: strings.Builder
	n := 0
	for &m in th.messages {
		if !m.mention.relay || m.mention.pending do continue
		txt := strings.trim_space(m.text)
		if m.mention.failed do txt = fmt.tprintf("It could not reply: %s", len(m.mention.error_text) > 0 ? m.mention.error_text : "it stopped")
		if len(txt) == 0 do continue
		if n == 0 do strings.builder_init(&sb, allocator)
		else do strings.write_string(&sb, "\n\n")
		n += 1
		cid := m.mention.child_thread_id
		title := ""
		if ci := store_find_thread(s, cid); ci >= 0 do title = s.threads[ci].title
		cut := len(txt) > GROUP_RELAY_MAX
		if cut {
			end := GROUP_RELAY_MAX
			for end > 0 && (txt[end] & 0xC0) == 0x80 do end -= 1
			txt = txt[:end]
		}
		kind := Fam_Message_Kind.Finished
		if cid == th.parent_id do kind = .Reply
		else if m.mention.reply_to_sender == GROUP_FROM_REPORT || m.mention.reply_to_sender == GROUP_FROM_MESSAGE do kind = .Message // sent mid-task, not its last word
		strings.write_string(&sb, fam_frame_message(kind, title, cid, txt))
		if cut do strings.write_string(&sb, "\n(Cut short here: diri_read_session has the rest.)")
	}
	return n > 0 ? strings.to_string(sb) : ""
}

// `base` with the replies this thread's agent hasn't had in front, for a message that starts a turn
// anyway. `base` itself when there are none. group_relay_taken once the agent has it.
group_relay_prompt :: proc(s: ^Store_State, tidx: int, base: string, allocator := context.temp_allocator) -> string {
	r := group_relay_text(s, tidx, allocator)
	if len(r) == 0 do return base
	return strings.concatenate({"[Replies from sessions you started, posted in this chat since your last turn:]\n\n", r, "\n\n[Message:]\n", base}, allocator)
}

// The agent has them. `child_id` != "": only that session's.
group_relay_taken :: proc(s: ^Store_State, thread_id: string, child_id := "") {
	ti := store_find_thread(s, thread_id)
	if ti < 0 do return
	for &m in s.threads[ti].messages {
		if len(child_id) > 0 && m.mention.child_thread_id != child_id do continue
		m.mention.relay = false
	}
}

// A reply for `thread_id`'s agent was posted, or one of its turns ended: daemon_relay_pump looks.
group_relay_check :: proc(s: ^Store_State, thread_id: string) {
	if ti := store_find_thread(s, thread_id); ti >= 0 do s.threads[ti].relay_check = true
}

// Daemon loop, after finished turns and queue drains: starts the turns that answer posted replies.
daemon_relay_pump :: proc(d: ^Daemon) {
	for i := 0; i < len(d.state.threads); i += 1 {
		if !d.state.threads[i].relay_check do continue
		d.state.threads[i].relay_check = false
		id := strings.clone(d.state.threads[i].id, context.temp_allocator)
		daemon_relay_turn(d, i)
		i = store_find_thread(&d.state, id) // a turn may move threads
		if i < 0 do i = -1
	}
}

// Who a relay turn runs as: the chat's model, at the effort its process runs at, if one is up (a
// level picked since is for the person's next message); else the chat's own.
@(private = "file")
group_relay_spec :: proc(d: ^Daemon, th: ^Store_Thread) -> Model_Spec {
	spec := chat_spec(th) // chat_effort.odin
	if ji := daemon_find_job(d, th.id); ji >= 0 do spec.effort = d.jobs[ji].live.effort
	return spec
}

// Something comes before the replies `tidx`'s agent hasn't had, so they don't start a turn now.
group_relay_waits :: proc(d: ^Daemon, tidx: int) -> bool {
	th := &d.state.threads[tidx]
	if th.relay_held || th.closed_bg || th.running || th.limit.resume_at > 0 || th.auto.at > 0 do return true
	for &q in th.queued do if len(q.by) == 0 do return true // the person's message goes first and takes them
	return live_choose(d, th, group_relay_spec(d, th), th.cwd, false) == .Queue // a turn of its own is still on
}

// Starts a turn answering the replies `tidx`'s agent hasn't had, when nothing comes first.
daemon_relay_turn :: proc(d: ^Daemon, tidx: int) -> bool {
	th := &d.state.threads[tidx]
	at := group_relay_due(th)
	if at < 0 || group_relay_waits(d, tidx) do return false
	spec := group_relay_spec(d, th)
	cwd := strings.clone(th.cwd, context.temp_allocator)
	text := group_relay_text(&d.state, tidx)
	if len(text) == 0 {
		group_relay_taken(&d.state, th.id)
		return false
	}
	_ = daemon_submit(d, tidx, spec, text, cwd, nil, by = strings.clone(th.task_by, context.temp_allocator), prompt_at = at)
	return true
}

// Leading "@Handle " tokens of a prompt, for a short title and quote preview.
@(private = "file")
group_strip_leading_mentions :: proc(p: string) -> string {
	s := strings.trim_space(p)
	for strings.has_prefix(s, "@") {
		sp := strings.index_any(s, " \n\t")
		if sp < 0 do break
		s = strings.trim_space(s[sp + 1:])
	}
	return s
}

// ── Daemon op ────────────────────────────────────────────────────────────────

// "tag_agent": the person (or an agent) tags one or more agents. `model_id`/`agent` names the
// first; `agents` (optional) lists every tagged model in mention order.
daemon_tag_agent_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	parent_id := json_obj_str(obj, "parent_session_id", "")
	prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
	atts := daemon_extract_attachments(obj, context.temp_allocator)
	if len(prompt) == 0 && len(atts) == 0 do return
	if len(prompt) == 0 do prompt = "Review the attached files."
	sender_mid := json_obj_str(obj, "sender_model_id", "user")
	from_user := sender_mid == "user" || len(sender_mid) == 0
	req_cwd := json_obj_str(obj, "cwd", "")
	gidx := json_obj_int(obj, "group_idx", 0)
	split := json_obj_str(obj, "split", "none")

	req_effort_s := strings.to_lower(strings.trim_space(json_obj_str(obj, "effort", "")), context.temp_allocator)
	req_effort, has_req_effort := effort_parse(req_effort_s)
	req_extra, has_req_extra, _ := agent_extra_args_from_json(obj, "extra_args", context.temp_allocator)

	// Targets, deduplicated, in mention order.
	specs := make([dynamic]Model_Spec, 0, 4, context.temp_allocator)
	add_target :: proc(specs: ^[dynamic]Model_Spec, q: string, has_eff: bool, eff: Effort_Level) {
		if len(q) == 0 do return
		spec, ok := mention_resolve_model(q)
		if !ok do spec = model_spec_by_id(q)
		if has_eff {
			spec.effort = effort_clamp(spec, eff)
		}
		for s in specs do if s.id == spec.id do return
		append(specs, spec)
	}
	first := json_obj_str(obj, "model_id", "")
	if len(first) == 0 do first = json_obj_str(obj, "agent", "")
	if len(first) == 0 do first = json_obj_str(obj, "target_model_id", "") // diri_tag_agent (mcp_diri.odin)
	add_target(&specs, first, has_req_effort, req_effort)
	if av, ok := obj["agents"]; ok {
		if arr, is_arr := av.(json.Array); is_arr {
			for v in arr do if sv, is_s := v.(json.String); is_s do add_target(&specs, string(sv), has_req_effort, req_effort)
		}
	}
	if len(specs) == 0 do return

	// Parent thread (created when tagging from the start page).
	pidx := len(parent_id) > 0 ? store_find_thread(&d.state, parent_id) : -1
	if pidx < 0 {
		d.next_seq += 1
		inject_at(&d.state.threads, 0, Store_Thread{
			id         = fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq),
			group_idx  = gidx,
			title      = clean_provisional_title(prompt, context.allocator),
			cwd        = strings.clone(req_cwd),
			model_id   = strings.clone(len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : DEFAULT_MODEL_ID),
			updated_at = diri_now_unix(),
		})
		pidx = 0
	}
	parent_id_owned := strings.clone(d.state.threads[pidx].id, context.temp_allocator)
	gidx = d.state.threads[pidx].group_idx
	if len(req_cwd) == 0 do req_cwd = strings.clone(d.state.threads[pidx].cwd, context.temp_allocator)
	parent_model := strings.clone(d.state.threads[pidx].model_id, context.temp_allocator)

	// Tagging the agent already on this thread runs it in place (warm session, prompt cache).
	main_too := false
	if from_user && split == "none" {
		for s in specs do if s.id == parent_model { main_too = true; break }
	}
	posted_prompt := false
	if main_too {
		posted_prompt = .Queue != daemon_submit(d, pidx, chat_spec(&d.state.threads[pidx]), prompt, req_cwd, atts, send_wants_steer())
		pidx = store_find_thread(&d.state, parent_id_owned)
	}
	result_sid := parent_id_owned

	sender_lbl := "You"
	if !from_user do sender_lbl = mention_canonical_handle(model_spec_by_id(sender_mid), context.temp_allocator)
	preview := group_strip_leading_mentions(prompt)
	if len(preview) > 72 do preview = preview[:72]
	preview_owned := strings.clone(preview, context.temp_allocator)

	Launch :: struct {
		child_id:   string,
		spec:       Model_Spec,
		is_new:     bool,
		cli_prompt: string,
	}
	launches := make([dynamic]Launch, 0, len(specs), context.temp_allocator)
	for target in specs {
		spec := target
		if main_too && spec.id == parent_model do continue
		// Reuse this parent's child for the model, else spawn an indented child.
		cidx := -1
		for &et, ei in d.state.threads {
			if et.parent_id == parent_id_owned && et.model_id == spec.id { cidx = ei; break }
		}
		is_new := cidx < 0
		if !is_new && !has_req_effort && spec.effort == .Default do spec.effort = chat_effort(&d.state.threads[cidx], spec) // chat_effort.odin
		if is_new {
			d.next_seq += 1
			handle := mention_canonical_handle(spec, context.temp_allocator)
			ins := clamp(pidx + 1, 0, len(d.state.threads))
			inject_at(&d.state.threads, ins, Store_Thread{
				id         = fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq),
				parent_id  = strings.clone(parent_id_owned),
				kind       = .Chat,
				group_idx  = gidx,
				title      = fmt.aprintf("%s · %s", handle, clean_provisional_title(preview_owned, context.temp_allocator)),
				cwd        = strings.clone(req_cwd),
				model_id   = strings.clone(spec.id),
				extra_args = has_req_extra ? strings.clone(req_extra) : "",
				updated_at = diri_now_unix(),
			})
			cidx = ins
			pidx = store_find_thread(&d.state, parent_id_owned)
		} else if has_req_extra && d.state.threads[cidx].extra_args != req_extra {
			delete(d.state.threads[cidx].extra_args)
			d.state.threads[cidx].extra_args = strings.clone(req_extra)
		}
		child_id := strings.clone(d.state.threads[cidx].id, context.temp_allocator)
		if !main_too && len(launches) == 0 do result_sid = child_id

		// Parent context for the child, before this turn's messages land in the parent.
		cli_prompt, _ := build_mention_context_prompt(&d.state.threads[pidx], child_id, d.state.threads[cidx].parent_synced_msg_count, prompt, context.temp_allocator)

		// A second tag while the child is still replying replaces that reply: settle its block.
		// One that has to wait leaves it: blocks are filled in order.
		waits := live_choose(d, &d.state.threads[cidx], spec, req_cwd, true) == .Queue
		if bi := group_find_pending(&d.state.threads[pidx], child_id); bi >= 0 && !waits {
			txt, worked := group_child_text(&d.state.threads[cidx])
			group_settle_block(&d.state.threads[pidx].messages[bi], len(txt) > 0 ? txt : STEERED_TEXT, worked, "")
		}

		pth := &d.state.threads[pidx]
		if !posted_prompt {
			posted_prompt = true
			pmsg := Store_Message{
				from_user = from_user,
				model_id  = strings.clone(from_user ? spec.id : sender_mid),
				text      = strings.clone(prompt),
				mention   = Message_Mention_Info{
					sender_model_id  = strings.clone(sender_mid),
					target_model_id  = strings.clone(spec.id),
					reply_to_sender  = strings.clone(sender_lbl),
					child_thread_id  = strings.clone(child_id),
					parent_thread_id = strings.clone(parent_id_owned),
					is_cross_agent   = true,
				},
			}
			for att in atts do append(&pmsg.attachments, strings.clone(att))
			pmsg.att_refs = att_refs_for(pmsg.text, len(pmsg.attachments)) // inline_images.odin
			append(&pth.messages, pmsg)
		}
		group_post_block(pth, child_id, spec.id, sender_lbl, preview_owned, diri_now_unix())
		pth.updated_at = diri_now_unix()
		append(&launches, Launch{child_id, spec, is_new, cli_prompt})
	}

	// Launch after every block is posted, so each broadcast already shows them all in order.
	plen := len(d.state.threads[pidx].messages)
	for l in launches {
		ci := store_find_thread(&d.state, l.child_id)
		if ci < 0 do continue
		if .Queue != daemon_submit(d, ci, l.spec, prompt, req_cwd, atts, true, l.is_new, by = from_user ? "" : parent_id_owned, cli_prompt = l.cli_prompt) {
			if ci = store_find_thread(&d.state, l.child_id); ci >= 0 do d.state.threads[ci].parent_synced_msg_count = plen
		}
		if split != "none" && len(split) > 0 do daemon_broadcast_split_pane(d, split, l.child_id, parent_id_owned)
	}
	if len(launches) == 0 {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	rb: strings.Builder
	strings.builder_init(&rb, context.temp_allocator)
	strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"session_id\":")
	json_write_str(&rb, result_sid)
	strings.write_byte(&rb, '}')
	daemon_send_line(client_fd, strings.to_string(rb))
}

// Stop in a conversation: the main agent and every tagged agent still replying in it.
group_stop_children :: proc(d: ^Daemon, parent_id: string) {
	pi := store_find_thread(&d.state, parent_id)
	if pi < 0 do return
	for cid in group_pending_children(&d.state.threads[pi]) {
		if ji := daemon_find_job(d, cid); ji >= 0 {
			d.jobs[ji].stopped_by_user = true
			if !d.jobs[ji].exited || len(d.jobs[ji].remote_host) > 0 do diri_proc_kill_group(d.jobs[ji].pid) // a reaped pid may be reused
		} else if ci := store_find_thread(&d.state, cid); ci >= 0 {
			limit_daemon_let_go(d, ci) // usage_limit.odin: paused, it would start again by itself
		}
	}
}

group_mention_ids :: proc(specs: []Model_Spec) -> []string {
	ids := make([]string, len(specs), context.temp_allocator)
	for s, i in specs do ids[i] = s.id
	return ids
}
