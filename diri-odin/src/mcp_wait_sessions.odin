package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:time"

// diri_wait_for_session. `session_id`: that session's reply, as soon as its turn ends. `session_ids`:
// returns as soon as any of them has finished, with every one that has by then and the ids still to
// wait for, so an agent with several children takes each reply as it comes:
//   {"finished":[{…}],"remaining":["…"],"timed_out":false}
// Nothing is remembered between calls: a finished session passed again is returned again.

WAIT_SESSIONS_MAX :: 64
WAIT_TERM_POLL_MS :: 250 // a terminal tells nobody when it is done (term_family.odin)

mcp_format_wait_result :: proc(th: ^Store_Thread, settled, timed_out: bool, allocator: mem.Allocator, note := "") -> string {
	latest := mcp_latest_assistant_response(th)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"session_id\":")
	json_write_str(&sb, th.id)
	strings.write_string(&sb, ",\"settled\":")
	strings.write_string(&sb, settled ? "true" : "false")
	strings.write_string(&sb, ",\"timed_out\":")
	strings.write_string(&sb, timed_out ? "true" : "false")
	strings.write_string(&sb, ",\"running\":")
	strings.write_string(&sb, thread_working(th) ? "true" : "false")
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, th.title)
	strings.write_string(&sb, ",\"model_id\":")
	json_write_str(&sb, th.model_id)
	strings.write_string(&sb, ",\"error\":")
	json_write_str(&sb, th.last_error)
	result_write_fields(&sb, th, settled) // session_result.odin
	fmt.sbprintf(&sb, ",\"message_count\":%d,\"response\":", mcp_message_count(th))
	json_write_str(&sb, latest)
	if len(note) > 0 {
		strings.write_string(&sb, ",\"new_message\":true,\"note\":")
		json_write_str(&sb, note)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// The sessions a call names, each once, in order. `many`: it used session_ids.
wait_session_ids :: proc(args: json.Object, caller: string) -> (ids: []string, many: bool, err: string) {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	add :: proc(out: ^[dynamic]string, id: string) {
		t := strings.trim_space(id)
		if len(t) == 0 do return
		for o in out do if o == t do return
		append(out, t)
	}
	if v, has := args["session_ids"]; has {
		if _, is_null := v.(json.Null); !is_null {
			arr, is_arr := v.(json.Array)
			if !is_arr do return nil, true, "session_ids must be a list of session IDs"
			many = true
			for e in arr do if s, is_s := e.(json.String); is_s do add(&out, string(s))
		}
	}
	add(&out, json_obj_str(args, "session_id", ""))
	if len(out) == 0 do return nil, many, many ? "session_ids is empty" : "Missing required argument: session_id (or session_ids)"
	if len(out) > WAIT_SESSIONS_MAX do return nil, many, fmt.tprintf("At most %d sessions per call", WAIT_SESSIONS_MAX)
	if many do for id in out do if id == caller do return nil, many, "diri_wait_for_session cannot wait for the calling session"
	return out[:], many, ""
}

// The agent that asked has `child`'s reply now: no turn brings it again (group_chat.odin).
@(private = "file")
wait_relay_taken :: proc(srv: ^Mcp_Server, fd: i32, snap: ^Mcp_State_Snapshot, ti: int) {
	if len(srv.caller_session_id) == 0 || ti >= len(snap.parent_ids) || snap.parent_ids[ti] != srv.caller_session_id do return
	tk := strings.builder_make(context.temp_allocator)
	strings.write_string(&tk, `{"op":"relay_taken","thread_id":`)
	json_write_str(&tk, srv.caller_session_id)
	strings.write_string(&tk, `,"child_session_id":`)
	json_write_str(&tk, snap.state.threads[ti].id)
	strings.write_byte(&tk, '}')
	_ = daemon_send_line(fd, strings.to_string(tk))
}

@(private = "file")
wait_gone_json :: proc(id, why: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"session_id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"settled":false,"running":false,"error":`)
	json_write_str(&sb, why)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
wait_many_json :: proc(ids: []string, finished: map[string]string, timed_out: bool, allocator: mem.Allocator, note := "") -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"finished":[`)
	n := 0
	for id in ids {
		res, ok := finished[id]
		if !ok do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, res)
	}
	strings.write_string(&sb, `],"remaining":[`)
	n = 0
	for id in ids {
		if id in finished do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		json_write_str(&sb, id)
	}
	fmt.sbprintf(&sb, `],"timed_out":%v`, timed_out)
	if len(note) > 0 {
		strings.write_string(&sb, `,"new_message":true,"note":`)
		json_write_str(&sb, note)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

mcp_tool_wait_for_session :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	ids, many, id_err := wait_session_ids(args, srv.caller_session_id)
	if len(id_err) > 0 do return strings.clone(id_err, allocator), true
	switch mode := json_obj_str(args, "mode", "wait"); mode {
	case "wait", "":
	case "notify", "cancel": // group_wait.odin
		chats := len(srv.caller_session_id) > 0 && !term_id_is_terminal(srv.caller_session_id)
		for id in ids do if term_id_is_terminal(id) do chats = false
		if chats {
			if text, is_err, handled := mcp_wait_notify(srv, ids, mode == "cancel", allocator); handled do return text, is_err
		}
	case:
		return strings.clone("mode is \"wait\", \"notify\" or \"cancel\"", allocator), true
	}
	has_term := false
	for id in ids do if term_id_is_terminal(id) do has_term = true // only with session_ids: fam_mcp_dispatch takes a single one

	timeout_s := clamp(json_obj_f32(args, "timeout_s", 300.0), 0.1, 1800.0)
	poll_ms := clamp(i32(json_obj_int(args, "poll_ms", 120)), 25, 1000)
	budget_ms := i64(timeout_s * 1000.0)

	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 {
		return fmt.aprintf("Cannot connect to Diri daemon socket at %s", srv.sock_path, allocator = allocator), true
	}
	defer diri_fd_close(fd)

	// These chats, and the caller's own for its messages (state_part.odin); from an older daemon, all.
	watched := make([dynamic]string, 0, len(ids) + 1, context.temp_allocator)
	for id in ids do if !term_id_is_terminal(id) do append(&watched, id)
	append(&watched, srv.caller_session_id)
	ask := state_part_line(watched[:], 0, true)
	_ = daemon_send_line(fd, ask)

	rx: [dynamic]u8
	defer delete(rx)

	snap: Mcp_State_Snapshot
	defer mcp_state_snapshot_destroy(&snap)
	has_snap := false

	inbox: Wait_Inbox // the caller's: a message for it ends the wait (an orchestrator stays reachable)
	defer delete(inbox.queued)
	// By the clock, not by quiet rounds: several sessions streaming at once leave none.
	start := time.tick_now()
	since :: proc(t: time.Tick) -> i64 {
		return i64(time.duration_milliseconds(time.tick_since(t)))
	}
	last_refresh_ms, last_term_ms: i64 = 0, -WAIT_TERM_POLL_MS
	scratch: virtual.Arena // each round's lines: a wait can last half an hour
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	for since(start) <= budget_ms && !mcp_wait_cancelled(srv) {
		virtual.arena_free_all(&scratch)
		finished := make(map[string]string, context.temp_allocator)

		if has_term && since(start) - last_term_ms >= WAIT_TERM_POLL_MS {
			last_term_ms = since(start)
			for id in ids {
				if !term_id_is_terminal(id) do continue
				res, done, err := fam_mcp_wait_poll(srv, id, false, context.temp_allocator)
				if len(err) > 0 do finished[id] = wait_gone_json(id, err)
				else if done {
					finished[id] = res
					fam_mcp_seen_id(srv, id)
				}
			}
			if len(finished) > 0 do return wait_many_json(ids, finished, false, allocator), false
		}

		line, got := mcp_uds_read_line(fd, &rx, poll_ms, context.temp_allocator)
		if !got {
			// Periodically refresh state every 1.5s as a safety net against missed events
			if now := since(start); now - last_refresh_ms >= 1500 {
				last_refresh_ms = now
				_ = daemon_send_line(fd, ask)
			}
			continue
		}
		val, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if perr != .None do continue
		root, _ := val.(json.Object)
		switch json_obj_str(root, "ev", "") {
		case "done":
			// Request fresh state snapshot so response text & final error are complete!
			tid := json_obj_str(root, "thread_id", "")
			for id in ids do if id == tid do _ = daemon_send_line(fd, ask)
		case "daemon_upgraded": // the next daemon doesn't know yet what this connection asked for
			_ = daemon_send_line(fd, ask)
		case "state":
			if !mcp_parse_state_frame(line, &snap) do continue
			has_snap = true
			for id in ids {
				if term_id_is_terminal(id) do continue
				ti := store_find_thread(&snap.state, id)
				if ti < 0 {
					if !many do return fmt.aprintf("Session %s no longer exists", id, allocator = allocator), true
					finished[id] = wait_gone_json(id, "This session no longer exists")
				} else if !thread_working(&snap.state.threads[ti]) && len(snap.state.threads[ti].waits_on) == 0 {
					wait_relay_taken(srv, fd, &snap, ti)
					if !many do return mcp_format_wait_result(&snap.state.threads[ti], true, false, allocator), false
					finished[id] = mcp_format_wait_result(&snap.state.threads[ti], true, false, context.temp_allocator)
					fam_mcp_seen_id(srv, id)
				}
			}
			if len(finished) > 0 do return wait_many_json(ids, finished, false, allocator), false
			ci := store_find_thread(&snap.state, srv.caller_session_id)
			if ci < 0 || (!many && ids[0] == srv.caller_session_id) do continue
			if news := wait_inbox_news(&inbox, &snap.state.threads[ci]); news != .None {
				if many do return wait_many_json(ids, nil, false, allocator, wait_inbox_note(news, true)), false
				return mcp_format_wait_result(&snap.state.threads[store_find_thread(&snap.state, ids[0])], false, false, allocator, wait_inbox_note(news)), false
			}
		}
	}

	if many do return wait_many_json(ids, nil, !mcp_wait_cancelled(srv), allocator), false
	if has_snap {
		if ti := store_find_thread(&snap.state, ids[0]); ti >= 0 {
			th := &snap.state.threads[ti]
			return mcp_format_wait_result(th, !thread_working(th), thread_working(th), allocator), false
		}
	}
	return fmt.aprintf("Timed out waiting for session %s after %.1fs", ids[0], timeout_s, allocator = allocator), true
}
