package diri

// Waiting tools of the stdio MCP server. An agent may send other calls while one waits (Claude Code
// moves a long call to the background), so each wait runs on a thread of its own and the loop goes
// on reading. Every other tool answers in seconds and stays on the loop.

import "base:runtime"
import "core:encoding/json"
import "core:hash"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

MCP_WAITS_MAX :: 32

Mcp_Wait :: struct {
	srv:       Mcp_Server, // own copies of its strings
	line:      string,
	id:        string, // the request's id, as JSON
	cancelled: bool,   // atomic
	done:      bool,   // atomic
	th:        ^thread.Thread,
}

@(private = "file") g_waits: [dynamic]^Mcp_Wait // the loop's thread only
@(private = "file") g_out_mu: sync.Mutex
g_mcp_stdout_fd: i32 = 1 // mcp_diri_run_stdio sets it: on Windows stdout is a HANDLE, not 1

// One reply line on stdout, never interleaved with another.
mcp_write_reply :: proc(reply: string) -> bool {
	sync.mutex_lock(&g_out_mu)
	defer sync.mutex_unlock(&g_out_mu)
	return daemon_send_line(g_mcp_stdout_fd, reply)
}

mcp_wait_cancelled :: proc(srv: ^Mcp_Server) -> bool {
	return srv.cancelled != nil && sync.atomic_load(srv.cancelled)
}

mcp_tool_waits :: proc(tool: string, args: json.Object = nil) -> bool {
	if tool == "diri_tag_agent" do return json_obj_bool(args, "wait", false) // waits for the reply
	return tool == "diri_wait_for_session" || tool == "wait_for_agent" || mcpx_tool_waits(tool) // mcpx_ask.odin: waits for the person
}

@(private = "file")
id_json :: proc(v: json.Value) -> string {
	b, err := json.marshal(v, allocator = context.temp_allocator)
	return err == nil ? string(b) : ""
}

// Takes a wait request or a cancellation off the loop. False: an ordinary line.
mcp_wait_take :: proc(srv: ^Mcp_Server, line: string) -> bool {
	if !strings.contains(line, "wait_for_") && !strings.contains(line, "diri_tag_agent") && !strings.contains(line, "diri_mcp_") && !strings.contains(line, "notifications/cancelled") do return false
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return false
	o, _ := v.(json.Object)
	p, _ := o["params"].(json.Object)
	heap := runtime.heap_allocator()
	switch json_obj_str(o, "method", "") {
	case "notifications/cancelled":
		id := id_json(p["requestId"])
		for w in g_waits do if w.id == id do sync.atomic_store(&w.cancelled, true)
		return true
	case "tools/call":
		idv, has_id := o["id"]
		targs, _ := p["arguments"].(json.Object)
		if !has_id || !mcp_tool_waits(json_obj_str(p, "name", ""), targs) do return false
		for i := len(g_waits) - 1; i >= 0; i -= 1 do if sync.atomic_load(&g_waits[i].done) {
			wait_free(g_waits[i])
			unordered_remove(&g_waits, i)
		}
		if len(g_waits) >= MCP_WAITS_MAX do return false
		w := new(Mcp_Wait, heap)
		w.srv = Mcp_Server{sock_path = strings.clone(srv.sock_path, heap), caller_session_id = strings.clone(srv.caller_session_id, heap), cancelled = &w.cancelled}
		w.line = strings.clone(line, heap)
		w.id = strings.clone(id_json(idv), heap)
		w.th = thread.create_and_start_with_poly_data(w, wait_run, init_context = runtime.default_context())
		if w.th == nil {
			wait_free(w)
			return false
		}
		if g_waits.allocator.procedure == nil do g_waits.allocator = heap
		append(&g_waits, w)
		return true
	}
	return false
}

// Whoever started this server is still there (on Windows a parent's exit isn't visible this way).
mcp_asker_alive :: proc() -> bool {
	when ODIN_OS == .Windows {
		return true
	} else {
		return posix.getppid() != 1
	}
}

// Stdin is closed: replies still owed are written first, unless whoever asked is gone.
mcp_waits_drain :: proc() {
	for mcp_asker_alive() {
		open := false
		for w in g_waits do if !sync.atomic_load(&w.done) && !sync.atomic_load(&w.cancelled) do open = true
		if !open do return
		diri_sleep_ms(50)
	}
}

@(private = "file")
wait_run :: proc(w: ^Mcp_Wait) {
	if reply, has := mcp_handle_jsonrpc_line(&w.srv, w.line, context.temp_allocator); has && !sync.atomic_load(&w.cancelled) {
		_ = mcp_write_reply(reply)
	}
	free_all(context.temp_allocator)
	sync.atomic_store(&w.done, true)
}

@(private = "file")
wait_free :: proc(w: ^Mcp_Wait) {
	heap := runtime.heap_allocator()
	if w.th != nil {
		thread.join(w.th)
		thread.destroy(w.th)
	}
	delete(w.srv.sock_path, heap)
	delete(w.srv.caller_session_id, heap)
	delete(w.line, heap)
	delete(w.id, heap)
	free(w, heap)
}

// ── A wait gives way to a new message for the agent that waits ───────────────
// Claude Code moves a command or a subagent to the background when a message comes in during it,
// but not an MCP call (`background_tasks` answers `backgrounded: false`): the message is read
// only once the call returns. An orchestrator waiting on a child for minutes could not be talked
// to until then. So the wait itself ends as soon as something is sent to the agent that waits,
// with the child still working.

Wait_Inbox :: struct {
	known:  bool,
	last:   u64,            // the caller's newest message from the person (or another agent)
	queued: [dynamic]u64,   // messages waiting for its turn to end
}

Wait_News :: enum u8 {
	None,
	Sent,   // went into its running turn: it reads it as soon as the wait returns
	Queued, // waits for its turn to end
}

@(private = "file")
wait_msg_key :: proc(jid, text: string) -> u64 {
	return hash.fnv64a(transmute([]u8)(len(jid) > 0 ? jid : text)) | 1
}

// What changed in the caller's thread `th` since the first call, which only takes note.
wait_inbox_news :: proc(inbox: ^Wait_Inbox, th: ^Store_Thread) -> Wait_News {
	last: u64
	for i := len(th.messages) - 1; i >= 0; i -= 1 {
		m := &th.messages[i]
		if !m.from_user do continue
		last = wait_msg_key(m.jid, m.text)
		break
	}
	if !inbox.known {
		inbox.known = true
		inbox.last = last
		if inbox.queued.allocator.procedure == nil do inbox.queued.allocator = runtime.heap_allocator()
		for &q in th.queued do append(&inbox.queued, wait_msg_key(q.id, q.prompt))
		return .None
	}
	if last != inbox.last do return .Sent
	for &q in th.queued {
		k := wait_msg_key(q.id, q.prompt)
		seen := false
		for o in inbox.queued do if o == k { seen = true; break }
		if !seen do return .Queued
	}
	return .None
}

// What the agent is told when its wait ends early.
wait_inbox_note :: proc(news: Wait_News, many := false) -> string {
	if many {
		if news == .Queued do return "You have a new message. It is held until your turn ends, so end your turn now to read it. The remaining sessions are still working; the reply of each one you started comes to you as a new message."
		return "You have a new message. The remaining sessions are still working; answer the message. The reply of each one you started comes to you as a new message."
	}
	if news == .Queued {
		return "You have a new message. It is held until your turn ends, so end your turn now to read it. This session is still working; when it finishes, its reply comes to you as a new message."
	}
	return "You have a new message. This session is still working; answer the message. When it finishes, its reply comes to you as a new message."
}
