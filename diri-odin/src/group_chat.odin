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
@(private = "file")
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
	// An agent tagged it: that agent gets the reply with its next turn. The person's own tags don't.
	m.mention.relay = m.mention.reply_to_sender != "You" && len(strings.trim_space(text)) > 0
	s.threads[pi].updated_at = diri_now_unix()
	return true
}

// Blocks left pending when the daemon last stopped (no job survives a restart).
group_repair_pending :: proc(s: ^Store_State) -> (repaired: int) {
	for &pth in s.threads {
		for &m in pth.messages {
			if !m.mention.pending do continue
			txt, worked := "", 0
			if ci := store_find_thread(s, m.mention.child_thread_id); ci >= 0 {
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
// A chat's agent doesn't read its own timeline: a reply posted in it by a session the agent opened
// or tagged reaches the agent with its next turn, ahead of what starts that turn. So the agent has
// no reason to sit in diri_wait_for_session, and the person can keep talking to it meanwhile.

GROUP_RELAY_MAX :: 8 * 1024 // per reply; the rest is in the session

// `base` with the replies this thread's agent hasn't read put in front. `base` as it is when there
// are none. group_relay_taken marks them read once the agent has them.
group_relay_prompt :: proc(s: ^Store_State, tidx: int, base: string, allocator := context.temp_allocator) -> string {
	th := &s.threads[tidx]
	sb: strings.Builder
	n := 0
	for &m in th.messages {
		if !m.mention.relay || m.mention.pending do continue
		txt := strings.trim_space(m.text)
		if len(txt) == 0 do continue
		if n == 0 {
			strings.builder_init(&sb, allocator)
			strings.write_string(&sb, "[Replies from sessions you opened or tagged, posted in this chat since your last turn:]\n")
		}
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
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, fam_frame_message(.Finished, title, cid, txt))
		if cut do strings.write_string(&sb, "\n(Cut short here: diri_read_session has the rest.)")
		strings.write_byte(&sb, '\n')
	}
	if n == 0 do return base
	strings.write_string(&sb, "\n[Message:]\n")
	strings.write_string(&sb, base)
	return strings.to_string(sb)
}

group_relay_taken :: proc(s: ^Store_State, thread_id: string) {
	if ti := store_find_thread(s, thread_id); ti >= 0 do for &m in s.threads[ti].messages do m.mention.relay = false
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
		posted_prompt = .Queue != daemon_submit(d, pidx, model_spec_by_id(parent_model), prompt, req_cwd, atts, send_wants_steer(d, "auto"))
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
	for spec in specs {
		if main_too && spec.id == parent_model do continue
		// Reuse this parent's child for the model, else spawn an indented child.
		cidx := -1
		for &et, ei in d.state.threads {
			if et.parent_id == parent_id_owned && et.model_id == spec.id { cidx = ei; break }
		}
		is_new := cidx < 0
		if is_new {
			d.next_seq += 1
			handle := mention_canonical_handle(spec, context.temp_allocator)
			ins := clamp(pidx + 1, 0, len(d.state.threads))
			inject_at(&d.state.threads, ins, Store_Thread{
				id         = fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq),
				parent_id  = strings.clone(parent_id_owned),
				kind       = strings.clone("chat"),
				group_idx  = gidx,
				title      = fmt.aprintf("%s · %s", handle, clean_provisional_title(preview_owned, context.temp_allocator)),
				cwd        = strings.clone(req_cwd),
				model_id   = strings.clone(spec.id),
				updated_at = diri_now_unix(),
			})
			cidx = ins
			pidx = store_find_thread(&d.state, parent_id_owned)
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
			group_settle_block(&d.state.threads[pidx].messages[bi], len(txt) > 0 ? txt : "(Steered)", worked, "")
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
		if .Queue != daemon_submit(d, ci, l.spec, prompt, req_cwd, atts, true, l.is_new, cli_prompt = l.cli_prompt) {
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
		}
	}
}

group_mention_ids :: proc(specs: []Model_Spec) -> []string {
	ids := make([]string, len(specs), context.temp_allocator)
	for s, i in specs do ids[i] = s.id
	return ids
}
