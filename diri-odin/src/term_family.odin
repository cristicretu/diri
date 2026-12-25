package diri

// Sessions and their parents across chats and terminals: the daemon's ops and Diri's MCP tools.
// Chats live in the daemon's Store_State; terminals in the terminal thread (dterm_family.odin).

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"

// ── Daemon (main thread) ─────────────────────────────────────────────────────

// Sends the terminal list to the app when it changed. Once per daemon loop turn.
fam_daemon_tick :: proc(d: ^Daemon) {
	gen := fam_gen()
	if gen == d.fam_gen do return
	d.fam_gen = gen
	if ev := fam_published(); len(ev) > 0 do daemon_broadcast_line(d, ev)
}

fam_daemon_send :: proc(fd: i32) {
	if ev := fam_published(); len(ev) > 0 do daemon_send_line(fd, ev)
}

@(private = "file")
fam_result :: proc(fd: i32, session_id := "", err := "") {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":%v`, len(err) == 0)
	if len(session_id) > 0 {
		strings.write_string(&sb, `,"session_id":`)
		json_write_str(&sb, session_id)
	}
	if len(err) > 0 {
		strings.write_string(&sb, `,"error":`)
		json_write_str(&sb, err)
	}
	strings.write_byte(&sb, '}')
	daemon_send_line(fd, strings.to_string(sb))
}

fam_reply_ok :: proc(reply: string) -> (o: json.Object, err: string) {
	if len(reply) == 0 do return nil, "Terminals aren't available in this daemon"
	v, perr := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if perr != .None do return nil, "Terminals aren't available in this daemon"
	o, _ = v.(json.Object)
	if !json_obj_bool(o, "ok", false) do return o, json_obj_str(o, "error", "The terminal refused")
	return o, ""
}

// Title and id of a session as a message shows its sender.
fam_session_title :: proc(d: ^Daemon, id: string) -> string {
	if ti := store_find_thread(&d.state, id); ti >= 0 do return d.state.threads[ti].title
	if r, ok := fam_row(id); ok do return r.title
	return ""
}

@(thread_local)
g_fam_post_test_hook: proc(d: ^Daemon, to, from, text: string, kind: Fam_Message_Kind, status: string) -> bool

// Types a message into a terminal parent. False when `to` isn't a terminal.
fam_post :: proc(d: ^Daemon, to, from, text: string, kind: Fam_Message_Kind, status := "") -> bool {
	when ODIN_TEST {
		if g_fam_post_test_hook != nil do return g_fam_post_test_hook(d, to, from, text, kind, status)
	}
	if _, ok := fam_row(to); !ok do return false
	framed := fam_frame_message(kind, fam_session_title(d, from), from, text, status)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_send","id":`)
	json_write_str(&sb, to)
	strings.write_string(&sb, `,"from":`)
	json_write_str(&sb, from)
	strings.write_string(&sb, `,"text":`)
	json_write_str(&sb, framed)
	fmt.sbprintf(&sb, `,"auto":%v}`, kind == .Finished || kind == .Reply)
	_, err := fam_reply_ok(fam_call(strings.to_string(sb)))
	return len(err) == 0
}

// A chat opened under a terminal starts in the terminal's project and folder.
fam_inherit :: proc(d: ^Daemon, parent_id: string, gidx: ^int, cwd: ^string) {
	r, ok := fam_row(parent_id)
	if !ok do return
	if g := fam_group_for(&d.state, r.project, r.cwd); g >= 0 do gidx^ = g
	if len(cwd^) == 0 do cwd^ = len(r.cwd) > 0 ? r.cwd : r.project
}

fam_group_for :: proc(st: ^Store_State, project, cwd: string) -> int {
	p := strings.trim_right(project, "/")
	for g, i in st.groups do if len(g.path) > 0 && strings.trim_right(g.path, "/") == p do return i
	return project_for_dir(st, cwd, os.get_env("HOME", context.temp_allocator)) // session_project.odin
}

// The agent a session kind runs in a terminal. False for chats and tool tabs.
fam_terminal_kind :: proc(kind: string) -> (Tui_Agent_Kind, bool) {
	switch kind {
	case "terminal", "shell": return .Shell, true
	case "claude":            return .Claude, true
	case "codex":             return .Codex, true
	case "gemini":            return .Gemini, true
	case "agy":               return .Antigravity, true
	case "pi":                return .Pi, true
	case "opencode":          return .OpenCode, true
	case "cursor":            return .Cursor, true
	case "amp":               return .Amp, true
	}
	return .Shell, false
}

// open_session for a terminal kind: a real terminal, running now, nested under its parent. False
// when the kind is a chat.
fam_open_terminal_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) -> bool {
	agent, is_term := fam_terminal_kind(json_obj_str(obj, "kind", "chat"))
	if !is_term do return false
	parent := json_obj_str(obj, "parent_session_id", "")
	if len(parent) == 0 do parent = json_obj_str(obj, "parent_id", "")
	cwd := strings.trim_space(json_obj_str(obj, "cwd", ""))
	title := strings.trim_space(json_obj_str(obj, "title", ""))
	prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
	gidx := -1
	if pi := store_find_thread(&d.state, parent); pi >= 0 {
		gidx = d.state.threads[pi].group_idx
		if len(cwd) == 0 do cwd = d.state.threads[pi].cwd
	} else if _, under := fam_row(parent); under {
		fam_inherit(d, parent, &gidx, &cwd)
	}
	if gidx < 0 do gidx = session_op_project(d, obj, cwd)
	project := gidx >= 0 && gidx < len(d.state.groups) ? d.state.groups[gidx].path : ""
	if len(cwd) == 0 do cwd = project
	if len(prompt) > 0 && len(parent) > 0 do prompt = fam_frame_message(.First, fam_session_title(d, parent), parent, prompt)

	meta := strings.builder_make(context.temp_allocator)
	strings.write_string(&meta, `{"project":`)
	json_write_str(&meta, project)
	strings.write_string(&meta, `,"title":`)
	json_write_str(&meta, title)
	fmt.sbprintf(&meta, `,"named":%v,"ts":%d}`, len(title) > 0, diri_now_unix()) // the title it was given stays
	mid := strings.trim_space(json_obj_str(obj, "model_id", ""))
	eff := strings.trim_space(json_obj_str(obj, "effort", ""))
	extra, _, _ := agent_extra_args_from_json(obj, "extra_args", context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_open","agent":`)
	json_write_str(&sb, fmt.tprint(agent))
	for kv in ([][2]string{{"cwd", cwd}, {"parent", parent}, {"prompt", prompt}, {"meta", strings.to_string(meta)}, {"model_id", mid}, {"effort", eff}, {"extra_args", extra}}) {
		if len(kv[1]) == 0 && (kv[0] == "model_id" || kv[0] == "effort" || kv[0] == "extra_args") do continue
		fmt.sbprintf(&sb, `,"%s":`, kv[0])
		json_write_str(&sb, kv[1])
	}
	strings.write_byte(&sb, '}')
	o, err := fam_reply_ok(fam_call(strings.to_string(sb)))
	if len(err) > 0 {
		fam_result(client_fd, err = err)
		return true
	}
	id := json_obj_str(o, "id", "")
	fam_daemon_tick(d) // the app has the row before it is asked to show it
	if split := json_obj_str(obj, "split", "none"); split != "none" && len(split) > 0 do daemon_broadcast_split_pane(d, split, id, parent)
	fam_result(client_fd, id)
	return true
}

// The parent of a chat or terminal, and whether the session exists.
fam_parent_of :: proc(d: ^Daemon, id: string) -> (parent: string, exists: bool) {
	if ti := store_find_thread(&d.state, id); ti >= 0 do return d.state.threads[ti].parent_id, true
	if r, ok := fam_row(id); ok do return r.parent, true
	return "", false
}

// Why `id` can't go under `parent`, "" when it can. An empty parent (top level) always works.
fam_check_parent :: proc(d: ^Daemon, id, parent: string) -> string {
	if _, ok := fam_parent_of(d, id); !ok do return fmt.tprintf("No such session: %s", id)
	if len(parent) == 0 do return ""
	if id == parent do return "A session can't be its own parent"
	if _, ok := fam_parent_of(d, parent); !ok do return fmt.tprintf("No such parent session: %s", parent)
	at := parent
	for _ in 0 ..< 256 {
		up, ok := fam_parent_of(d, at)
		if !ok || len(up) == 0 do return ""
		if up == id do return "That session is already nested under this one"
		at = up
	}
	return "The parent's own nesting is broken"
}

fam_set_parent_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	id := strings.trim_space(json_obj_str(obj, "session_id", ""))
	parent := strings.trim_space(json_obj_str(obj, "parent_session_id", ""))
	if why := fam_check_parent(d, id, parent); len(why) > 0 {
		fam_result(client_fd, err = why)
		return
	}
	if ti := store_find_thread(&d.state, id); ti >= 0 {
		th := &d.state.threads[ti]
		if th.parent_id != parent {
			delete(th.parent_id)
			th.parent_id = strings.clone(parent)
			th.parent_synced_msg_count = 0
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		fam_result(client_fd, id)
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_set_parent","id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"parent":`)
	json_write_str(&sb, parent)
	strings.write_byte(&sb, '}')
	_, err := fam_reply_ok(fam_call(strings.to_string(sb)))
	fam_daemon_tick(d)
	fam_result(client_fd, id, err)
}

// tag_agent from a terminal: the tagged model answers in a chat under the terminal's row and its
// reply is typed into the terminal. False when the parent isn't a terminal.
fam_tag_agent_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) -> bool {
	parent := json_obj_str(obj, "parent_session_id", "")
	if _, ok := fam_row(parent); !ok do return false
	prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
	q := json_obj_str(obj, "target_model_id", "")
	if len(q) == 0 do q = json_obj_str(obj, "model_id", "")
	if len(q) == 0 do q = json_obj_str(obj, "agent", "")
	spec, known := mention_resolve_model(q)
	if !known do spec = model_spec_by_id(q)
	if len(prompt) == 0 || len(q) == 0 {
		fam_result(client_fd, err = "Missing agent or prompt")
		return true
	}
	cwd := strings.clone(json_obj_str(obj, "cwd", ""), context.temp_allocator)
	gidx := json_obj_int(obj, "group_idx", 0)
	fam_inherit(d, parent, &gidx, &cwd)
	ti := -1
	for &t, i in d.state.threads do if t.parent_id == parent && t.model_id == spec.id && !t.archived { ti = i; break }
	fresh := ti < 0
	if fresh {
		d.next_seq += 1
		inject_at(&d.state.threads, 0, Store_Thread{
			id         = fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq),
			parent_id  = strings.clone(parent),
			kind       = .Chat,
			group_idx  = gidx,
			title      = clean_provisional_title(prompt, context.allocator),
			cwd        = strings.clone(cwd),
			model_id   = strings.clone(spec.id),
			updated_at = diri_now_unix(),
		})
		ti = 0
	}
	if !fresh && spec.effort == .Default do spec.effort = chat_effort(&d.state.threads[ti], spec) // chat_effort.odin
	child := strings.clone(d.state.threads[ti].id, context.temp_allocator)
	_ = daemon_submit(d, ti, spec, prompt, cwd, nil, is_new = fresh, by = parent) // never cuts off what it is doing
	if split := json_obj_str(obj, "split", "none"); split != "none" && len(split) > 0 do daemon_broadcast_split_pane(d, split, child, parent)
	fam_result(client_fd, child)
	return true
}

// ── Who started a turn ───────────────────────────────────────────────────────
//
// A chat's finished reply is typed into its parent terminal only when that terminal started the turn
// (opening prompt, diri_send_message, diri_tag_agent, or one of those queued): each reply starts a
// turn there. What the person types into the chat stays in the chat. Store_Thread.turn_by and
// Queued_Message.by carry it, saved with the state.

// Who a turn about to start belongs to. A steer goes on with the running turn, so one the parent
// started stays the parent's even when the person steers it, and a session that isn't its parent never
// takes a turn over: its answer goes to whoever asked for it. The limit resume and the answer to a
// question keep the turn's starter the same way.
fam_turn_by :: proc(d: ^Daemon, th: ^Store_Thread, by: string, steer: bool) -> string {
	by := by
	busy := th.running || daemon_find_job(d, th.id) >= 0
	if steer && busy && len(th.parent_id) > 0 && th.turn_by == th.parent_id do by = th.turn_by
	else if steer && th.running && len(by) > 0 && by != th.parent_id do by = th.turn_by
	return strings.clone(by, context.temp_allocator)
}

// Whether a report_to_parent status ends the child's work (unlike mid-turn "update").
fam_report_status_is_terminal :: proc(status: string) -> bool {
	switch strings.trim_space(status) {
	case "", "done", "blocked", "failed":
		return true
	}
	return false
}

fam_turn_report_record :: proc(th: ^Store_Thread, target_id: string) {
	if th == nil || len(target_id) == 0 do return
	for s in th.turn_reported_targets do if s == target_id do return
	append(&th.turn_reported_targets, strings.clone(target_id))
}

fam_turn_reported :: proc(th: ^Store_Thread, target_id: string) -> bool {
	if th == nil || len(target_id) == 0 do return false
	for s in th.turn_reported_targets do if s == target_id do return true
	return false
}

fam_turn_report_clear :: proc(th: ^Store_Thread) {
	if th == nil do return
	for s in th.turn_reported_targets do delete(s)
	clear(&th.turn_reported_targets)
}

fam_turn_started :: proc(th: ^Store_Thread, by: string, keep_report := false) {
	th.stopped = false
	if !keep_report do fam_turn_report_clear(th)
	if th.turn_by == by do return
	old := th.turn_by
	th.turn_by = strings.clone(by)
	delete(old)
}

// daemon_finish_job, after a usage limit had its say: a paused turn's reply comes when it resumes.
fam_turn_finished :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job) {
	if th.notify_completion_sent && th.notify_caller_id == th.parent_id do return
	if fam_turn_reported(th, th.parent_id) do return
	if len(th.parent_id) == 0 || th.turn_by != th.parent_id do return
	if job.stopped_by_user || th.limit.resume_at > 0 do return
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	if len(strings.trim_space(th.messages[job.msg_idx].text)) == 0 && len(th.result_schema) == 0 do return
	if store_find_thread(&d.state, th.parent_id) >= 0 do return // a chat: daemon_finish_job adds the message
	_ = fam_post(d, th.parent_id, th.id, result_with_reply(th, th.messages[job.msg_idx].text), .Finished)
}

// report_to_parent when the parent is a terminal. False otherwise.
fam_report_op :: proc(d: ^Daemon, parent, child, summary: string, obj: json.Object) -> bool {
	when ODIN_TEST {
		if g_fam_post_test_hook == nil {
			if _, ok := fam_row(parent); !ok do return false
		}
	} else {
		if _, ok := fam_row(parent); !ok do return false
	}
	text := summary
	if det := strings.trim_space(json_obj_str(obj, "details", "")); len(det) > 0 do text = fmt.tprintf("%s\n\n%s", summary, det)
	status := strings.trim_space(json_obj_str(obj, "status", "done"))
	if fam_report_status_is_terminal(status) {
		if ci := store_find_thread(&d.state, child); ci >= 0 && len(d.state.threads[ci].result_schema) > 0 && len(d.state.threads[ci].result) > 0 {
			text = result_with_reply(&d.state.threads[ci], text)
		}
	}
	return fam_post(d, parent, child, text, .Report, status)
}

// The model whose logo a terminal's message carries in a chat.
fam_sender_model :: proc(id: string) -> string {
	r, ok := fam_row(id)
	if !ok do return model_default_id()
	if spec, known := mention_resolve_model(r.agent); known do return spec.id
	return model_default_id()
}

// ── MCP ──────────────────────────────────────────────────────────────────────

Fam_Mcp_Term :: struct {
	id, agent, status: string,
	queued:            int,
	busy:              bool,
}

FAM_MCP_TOOLS_JSON :: `{"name":"diri_set_parent","description":"Nest a session under another in the sidebar, or move it to the top level. Sessions you open are nested already.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string","description":"Default: the calling session."},"parent_session_id":{"type":"string","description":"Empty string: top level."}},"required":["parent_session_id"]}},{"name":"diri_send_keys","description":"Press keys in a terminal tab, e.g. to answer its prompt.","inputSchema":{"type":"object","properties":{"session_id":{"type":"string"},"keys":{"type":"array","items":{"type":"string"},"description":"enter, esc, up, down, ctrl-c... or text"}},"required":["session_id","keys"]}}`

// Adds the daemon's terminals to a state snapshot, so every tool that looks sessions up finds them.
// A daemon without the terminal service simply has none.
fam_mcp_merge_terms :: proc(sock_path: string, snap: ^Mcp_State_Snapshot) {
	reply := dterm_request(dterm_sock_path(sock_path, context.temp_allocator), `{"op":"term_list"}`, context.temp_allocator)
	if len(reply) == 0 do return
	v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator)
	if err != .None do return
	root, _ := v.(json.Object)
	arr, _ := root["terms"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if len(id) == 0 do continue
		project := json_obj_str(o, "project", "")
		cwd := json_obj_str(o, "cwd", "")
		agent := strings.to_lower(json_obj_str(o, "program", json_obj_str(o, "agent", "Shell")), context.temp_allocator)
		append(&snap.state.threads, Store_Thread{
			id         = strings.clone(id),
			title      = strings.clone(json_obj_str(o, "title", "")),
			cwd        = strings.clone(cwd),
			group_idx  = fam_group_for(&snap.state, project, cwd),
			running    = json_obj_bool(o, "busy", false),
			updated_at = json_obj_i64(o, "active_at", 0),
		})
		append(&snap.parent_ids, strings.clone(json_obj_str(o, "parent", "")))
		append(&snap.kinds, strings.clone("terminal"))
		append(&snap.terms, Fam_Mcp_Term{
			id     = strings.clone(id),
			agent  = strings.clone(agent),
			status = strings.clone(json_obj_str(o, "status", "")),
			queued = json_obj_int(o, "queued", 0),
			busy   = json_obj_bool(o, "busy", false),
		})
	}
}

fam_mcp_terms_destroy :: proc(snap: ^Mcp_State_Snapshot) {
	for t in snap.terms {
		delete(t.id)
		delete(t.agent)
		delete(t.status)
	}
	delete(snap.terms)
}

fam_mcp_term :: proc(snap: ^Mcp_State_Snapshot, id: string) -> (Fam_Mcp_Term, bool) {
	for t in snap.terms do if t.id == id do return t, true
	return {}, false
}

// One session in a list. False for chats.
fam_mcp_write_summary :: proc(sb: ^strings.Builder, snap: ^Mcp_State_Snapshot, idx: int) -> bool {
	th := &snap.state.threads[idx]
	t, ok := fam_mcp_term(snap, th.id)
	if !ok do return false
	for kv, i in ([][2]string{{"session_id", th.id}, {"kind", "terminal"}, {"agent", t.agent}, {"title", th.title}, {"cwd", th.cwd}, {"parent_session_id", snap.parent_ids[idx]}, {"status", t.status}}) {
		fmt.sbprintf(sb, `%s"%s":`, i == 0 ? "{" : ",", kv[0])
		json_write_str(sb, kv[1])
	}
	fmt.sbprintf(sb, `,"group_idx":%d,"running":%v,"queued_messages":%d,"pinned":false,"archived":false,"updated_at":%d}`, th.group_idx, t.busy, t.queued, th.updated_at)
	return true
}

// The parent's folder and project for a new session that names neither.
fam_mcp_inherit :: proc(snap: ^Mcp_State_Snapshot, args: json.Object, parent: string, gidx: ^int, cwd: ^string) {
	for k in ([]string{"cwd", "project", "group_idx"}) do if _, has := args[k]; has do return
	if ti := store_find_thread(&snap.state, parent); ti >= 0 {
		gidx^ = snap.state.threads[ti].group_idx
		cwd^ = strings.clone(snap.state.threads[ti].cwd, context.temp_allocator)
	}
}

@(private = "file")
fam_mcp_ask :: proc(srv: ^Mcp_Server, op, id: string, extra: string = "") -> (json.Object, string) {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s","id":`, op)
	json_write_str(&sb, id)
	strings.write_string(&sb, extra)
	strings.write_byte(&sb, '}')
	return fam_reply_ok(dterm_request(dterm_sock_path(srv.sock_path, context.temp_allocator), strings.to_string(sb), context.temp_allocator))
}

// Tools whose target is a terminal, and diri_set_parent. ok=false: not ours, carry on.
fam_mcp_dispatch :: proc(srv: ^Mcp_Server, tool: string, args: json.Object, allocator: mem.Allocator) -> (text: string, is_error: bool, ok: bool) {
	if tool == "diri_set_parent" {
		text, is_error = fam_mcp_set_parent(srv, args, allocator)
		return text, is_error, true
	}
	id := strings.trim_space(json_obj_str(args, "session_id", ""))
	fail :: proc(msg: string, allocator: mem.Allocator) -> (string, bool, bool) {
		return strings.clone(msg, allocator), true, true
	}
	if !term_id_is_terminal(id) { // terminal ids: dterm_new_id
		switch tool {
		case "diri_send_keys": return fail("diri_send_keys presses keys in terminal tabs (claude, codex, agy, shell...). A chat takes diri_send_message.", allocator)
		case "diri_send_message":
			if json_obj_bool(args, "unqueue", false) do return fail("unqueue takes back messages waiting for a terminal tab; a chat's queue is cleared in its own tab.", allocator)
		}
		return "", false, false
	}
	switch tool {
	case "diri_send_keys":
		if id == srv.caller_session_id do return fail("diri_send_keys cannot target the calling session", allocator)
		keys := make([dynamic]string, 0, 8, context.temp_allocator)
		#partial switch kv in args["keys"] {
		case json.Array:
			for k in kv do if ks, is_s := k.(json.String); is_s do append(&keys, string(ks))
		case json.String:
			append(&keys, string(kv))
		}
		if len(keys) == 0 do return fail("Missing required argument: keys (e.g. [\"enter\"] or [\"1\"])", allocator)
		if _, err := fam_keys_bytes(keys[:], false); len(err) > 0 do return fail(err, allocator)
		x := strings.builder_make(context.temp_allocator)
		strings.write_string(&x, `,"keys":[`)
		for k, i in keys {
			if i > 0 do strings.write_byte(&x, ',')
			json_write_str(&x, k)
		}
		strings.write_byte(&x, ']')
		o, err := fam_mcp_ask(srv, "term_keys", id, strings.to_string(x))
		if len(err) > 0 do return fail(err, allocator)
		return fmt.aprintf(`{{"ok":true,"session_id":"%s","pressed":%d,"note":"Read it with diri_read_session to see what changed."}}`, id, json_obj_int(o, "pressed", len(keys)), allocator = allocator), false, true

	case "diri_unqueue": // diri_send_message with "unqueue"
		x := strings.builder_make(context.temp_allocator)
		strings.write_string(&x, `,"from":`)
		json_write_str(&x, srv.caller_session_id)
		o, err := fam_mcp_ask(srv, "term_unqueue", id, strings.to_string(x))
		if len(err) > 0 do return fail(err, allocator)
		return fmt.aprintf(`{{"ok":true,"session_id":"%s","removed":%d,"typed_already":%d}}`, id, json_obj_int(o, "removed", 0), json_obj_int(o, "typed", 0), allocator = allocator), false, true

	case "diri_send_message", "send_prompt":
		if json_obj_bool(args, "unqueue", false) do return fam_mcp_dispatch(srv, "diri_unqueue", args, allocator)
		text := strings.trim_space(json_obj_str(args, "prompt", json_obj_str(args, "text", "")))
		if len(text) == 0 do return fail("Missing required argument: prompt", allocator)
		if id == srv.caller_session_id do return fail("diri_send_message cannot target the calling session", allocator)
		if json_obj_bool(args, "steer", false) do return fail("Not sent. A terminal tab can't be steered: send without steer, or press esc with diri_send_keys to stop its turn.", allocator)
		title := ""
		if len(srv.caller_session_id) > 0 {
			snap: Mcp_State_Snapshot
			defer mcp_state_snapshot_destroy(&snap)
			if got, _ := mcp_daemon_fetch_state(srv.sock_path, &snap, only = {srv.caller_session_id}); got {
				if ti := store_find_thread(&snap.state, srv.caller_session_id); ti >= 0 do title = strings.clone(snap.state.threads[ti].title, context.temp_allocator)
			}
		}
		x := strings.builder_make(context.temp_allocator)
		strings.write_string(&x, `,"from":`)
		json_write_str(&x, srv.caller_session_id)
		strings.write_string(&x, `,"text":`)
		json_write_str(&x, fam_frame_message(.Message, title, srv.caller_session_id, text))
		o, err := fam_mcp_ask(srv, "term_send", id, strings.to_string(x))
		if len(err) > 0 do return fail(err, allocator)
		out := strings.builder_make(allocator)
		strings.write_string(&out, `{"ok":true,"session_id":`)
		json_write_str(&out, id)
		strings.write_string(&out, `,"delivery":`)
		json_write_str(&out, json_obj_str(o, "delivery", "sent"))
		if why := json_obj_str(o, "waiting_for", ""); len(why) > 0 {
			strings.write_string(&out, `,"waiting_for":`)
			json_write_str(&out, why)
			if strings.contains(why, "prompt is open") {
				strings.write_string(&out, `,"note":"It is delivered by itself once the prompt closes. To answer the prompt, read it with diri_read_session and press keys with diri_send_keys. To take this message back, diri_send_message with unqueue."`)
			} else {
				strings.write_string(&out, `,"note":"It is delivered by itself once that changes. To take it back, diri_send_message with unqueue."`)
			}
		}
		strings.write_byte(&out, '}')
		return strings.to_string(out), false, true

	case "diri_close_session", "release_agent":
		if id == srv.caller_session_id do return fail("diri_close_session cannot terminate the calling session", allocator)
		if _, err := fam_mcp_ask(srv, "term_close", id); len(err) > 0 do return fail(err, allocator)
		return fmt.aprintf(`{{"ok":true,"closed_session_id":"%s"}}`, id, allocator = allocator), false, true

	case "diri_read_session", "read_output", "get_status":
		o, err := fam_mcp_ask(srv, "term_read", id, fmt.tprintf(`,"max_chars":%d`, json_obj_int(args, "max_chars", 16_000)))
		if len(err) > 0 do return fail(err, allocator)
		return fam_mcp_read_json(o, false, allocator), false, true

	case "diri_wait_for_session", "wait_for_agent":
		timeout_s := clamp(json_obj_f32(args, "timeout_s", 300), 0.1, 1800)
		waited: f32 = 0
		scratch: virtual.Arena
		defer virtual.arena_destroy(&scratch)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		for {
			virtual.arena_free_all(&scratch)
			if mcp_wait_cancelled(srv) do return fail("Cancelled", allocator)
			res, done, err := fam_mcp_wait_poll(srv, id, waited >= timeout_s, allocator)
			if len(err) > 0 do return fail(err, allocator)
			if done do return res, false, true
			diri_sleep_ms(250)
			waited += 0.25
		}
	}
	return "", false, false
}

// One look at a terminal someone waits for. `done`: it has finished, it needs a person, or (`last`) the
// time is up.
fam_mcp_wait_poll :: proc(srv: ^Mcp_Server, id: string, last: bool, allocator: mem.Allocator) -> (res: string, done: bool, err: string) {
	o, e := fam_mcp_ask(srv, "term_read", id, `,"max_chars":16000`)
	if len(e) > 0 do return "", false, e
	// A question needs a person: waiting longer wouldn't end it.
	stop := json_obj_str(o, "status", "") == "needs_input"
	if !json_obj_bool(o, "busy", false) || stop do return fam_mcp_read_json(o, true, allocator, settled = !stop), true, ""
	if last do return fam_mcp_read_json(o, true, allocator, settled = false, timed_out = true), true, ""
	return "", false, ""
}

@(private = "file")
fam_mcp_read_json :: proc(o: json.Object, waiting: bool, allocator: mem.Allocator, settled := true, timed_out := false) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"session_id":`)
	json_write_str(&sb, json_obj_str(o, "id", ""))
	if waiting do fmt.sbprintf(&sb, `,"settled":%v,"timed_out":%v`, settled, timed_out)
	strings.write_string(&sb, `,"kind":"terminal","agent":`)
	json_write_str(&sb, strings.to_lower(json_obj_str(o, "program", ""), context.temp_allocator))
	for kv in ([][2]string{{"title", "title"}, {"cwd", "cwd"}, {"parent_session_id", "parent"}, {"status", "status"}}) {
		fmt.sbprintf(&sb, `,"%s":`, kv[0])
		json_write_str(&sb, json_obj_str(o, kv[1], ""))
	}
	if why := json_obj_str(o, "waiting_for", ""); len(why) > 0 { // what the first queued message waits for
		strings.write_string(&sb, `,"waiting_for":`)
		json_write_str(&sb, why)
	}
	fmt.sbprintf(&sb, `,"running":%v,"queued_messages":%d,"screen":`, json_obj_bool(o, "busy", false), json_obj_int(o, "queued", 0))
	json_write_str(&sb, json_obj_str(o, "text", ""))
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
fam_mcp_set_parent :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	if _, has := args["parent_session_id"]; !has do return strings.clone("Missing required argument: parent_session_id (empty string = top level)", allocator), true
	id := strings.trim_space(json_obj_str(args, "session_id", srv.caller_session_id))
	if len(id) == 0 do return strings.clone("Missing required argument: session_id", allocator), true
	parent := strings.trim_space(json_obj_str(args, "parent_session_id", ""))
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_parent","session_id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"parent_session_id":`)
	json_write_str(&sb, parent)
	strings.write_byte(&sb, '}')
	connected, res, after, _, err_msg := mcp_daemon_send_op_and_capture(srv.sock_path, strings.to_string(sb), 3_500, context.temp_allocator)
	defer mcp_state_snapshot_destroy(&after)
	if !connected do return strings.clone(err_msg, allocator), true
	if len(res) == 0 do return strings.clone("This Diri daemon can't set a parent yet; it needs an update", allocator), true
	if _, err := fam_reply_ok(res); len(err) > 0 do return strings.clone(err, allocator), true
	out := strings.builder_make(allocator)
	strings.write_string(&out, `{"ok":true,"session_id":`)
	json_write_str(&out, id)
	strings.write_string(&out, `,"parent_session_id":`)
	json_write_str(&out, parent)
	strings.write_byte(&out, '}')
	return strings.to_string(out), false
}

// The caller has just read a child's reply: don't type it into the caller's prompt as well.
fam_mcp_seen :: proc(srv: ^Mcp_Server, args: json.Object) {
	fam_mcp_seen_id(srv, strings.trim_space(json_obj_str(args, "session_id", "")))
}

fam_mcp_seen_id :: proc(srv: ^Mcp_Server, child: string) {
	if !term_id_is_terminal(srv.caller_session_id) || len(child) == 0 do return
	x := strings.builder_make(context.temp_allocator)
	strings.write_string(&x, `,"from":`)
	json_write_str(&x, child)
	_, _ = fam_mcp_ask(srv, "term_drop", srv.caller_session_id, strings.to_string(x))
}

// {"ev":"mcp_result",...}: the new session's id, or why it wasn't opened.
fam_mcp_result :: proc(line: string) -> (id, err: string) {
	o, e := fam_reply_ok(line)
	return strings.clone(json_obj_str(o, "session_id", ""), context.temp_allocator), e
}

// Ops the daemon always answers with mcp_result: a state frame from some other change isn't it.
fam_mcp_has_result :: proc(op_json: string) -> bool {
	if strings.has_prefix(op_json, `{"op":"send","tool":true`) do return true // agent_send.odin
	for op in ([]string{"open_session", "tag_agent", "set_parent", "report_to_parent", "submit_result", "split_pane", "open_tool_tab", "open_browser_url", "events_reply"}) {
		if strings.has_prefix(op_json, fmt.tprintf(`{{"op":"%s"`, op)) do return true
	}
	return false
}
