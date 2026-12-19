package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// Closing a chat whose agent works stops it and drops what was queued (thread_journal.odin), with a
// stand-in `claude` that notes every message it is given and answers once the file "go" exists.

@(private = "file")
CS_AGENT :: `import json, os, sys, time
D = sys.argv[1]
def out(**o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
out(type="system", subtype="init", session_id="sess-close")
for line in sys.stdin:
    try: m = json.loads(line)
    except ValueError: continue
    if m.get("type") == "control_request":
        out(type="control_response", response={"subtype": "success", "request_id": m.get("request_id"), "response": {}})
    if m.get("type") != "user": continue
    out(**{**m, "isReplay": True})
    out(type="stream_event", event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "answer"}}, parent_tool_use_id=None)
    open(D + "/turns.txt", "a").write("turn\n")
    while not os.path.exists(D + "/go"): time.sleep(0.02)
    out(type="result", subtype="success", is_error=False, result="", session_id="sess-close")
`

@(private = "file")
Cs_Rig :: struct {
	d:    Daemon,
	dir:  string,
	jdir: string,
}

// "t-kid", opened by "t-par", in its first turn with two more messages queued. False = no Python.
@(private = "file")
cs_open :: proc(t: ^testing.T, r: ^Cs_Rig, name: string, prelude := "") -> bool {
	python := workspace_find_bin("python" when ODIN_OS == .Windows else "python3")
	if len(python) == 0 do return false
	dir, derr := os.make_directory_temp("", fmt.tprintf("diri-%s-*", name), context.allocator)
	if derr != nil do return false
	r.dir = dir
	r.jdir = fmt.aprintf("%s/journal", r.dir)
	py := fmt.tprintf("%s/agent.py", r.dir)
	_ = os.write_entire_file(py, transmute([]u8)strings.concatenate({prelude, CS_AGENT}, context.temp_allocator))
	when ODIN_OS == .Windows {
		script := fmt.tprintf("%s/claude.cmd", r.dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("@\"%s\" \"%s\" \"%s\"\r\n", python, py, r.dir))
	} else {
		script := fmt.tprintf("%s/claude", r.dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\nexec \"%s\" \"%s\" \"%s\"\n", python, py, r.dir))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	g_ask_agent_bin_override[.Claude] = strings.clone(script)
	cs_boot(r)
	append(&r.d.state.groups, Store_Group{name = strings.clone("p"), path = strings.clone(r.dir)})
	for id in ([]string{"t-par", "t-kid"}) {
		kid := id == "t-kid"
		append(&r.d.state.threads, Store_Thread{
			id        = strings.clone(id),
			parent_id = strings.clone(kid ? "t-par" : ""),
			title     = strings.clone(kid ? "Branch work" : "Lead"),
			model_id  = strings.clone("claude-opus-5-5"),
			cwd       = strings.clone(r.dir),
			group_idx = kid ? 0 : -1,
			named     = true,
		})
	}
	r.d.state.threads[0].relay_held = true // the replies collect in its chat instead of starting its turns
	for p in ([]string{"one", "two", "three"}) {
		daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"send","thread_id":"t-kid","model_id":"claude-opus-5-5","mode":"queue","sender_session_id":"t-par","prompt":"%s","cwd":""}}`, p))
	}
	ok := cs_until(r, 15_000, proc(r: ^Cs_Rig) -> bool {return cs_turns(r) == 1})
	testing.expect(t, ok, "the first turn runs")
	testing.expect_value(t, len(cs_thread(r, "t-kid").queued), 2)
	return ok && len(r.d.jobs) == 1
}

@(private = "file")
cs_boot :: proc(r: ^Cs_Rig) {
	r.d = {}
	r.d.listen_fd = -1
	r.d.state_path = fmt.aprintf("%s/state.json", r.dir)
	store_state_init(&r.d.state)
	store_state_load(r.d.state_path, &r.d.state)
	journal_daemon_boot(&r.d, r.jdir)
}

// What kill -9 leaves.
@(private = "file")
cs_kill :: proc(r: ^Cs_Rig) {
	d := &r.d
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	for &u in d.closed_undo do store_thread_destroy(&u.thread)
	delete(d.closed_undo)
	for id in d.closed_redo do delete(id)
	delete(d.closed_redo)
	journal_daemon_close(d)
	store_state_destroy(&d.state)
	delete(d.state_path)
	turn_resume_daemon_destroy(&d.turn_resume)
}

@(private = "file")
cs_end :: proc(r: ^Cs_Rig) {
	if len(r.dir) == 0 do return
	cs_kill(r)
	os.remove_all(r.dir)
	delete(r.dir)
	delete(r.jdir)
	delete(g_ask_agent_bin_override[.Claude])
	g_ask_agent_bin_override[.Claude] = ""
}

@(private = "file")
cs_thread :: proc(r: ^Cs_Rig, id: string) -> ^Store_Thread {
	ti := store_find_thread(&r.d.state, id)
	return ti >= 0 ? &r.d.state.threads[ti] : nil
}

@(private = "file")
cs_turns :: proc(r: ^Cs_Rig) -> int {
	data, err := os.read_entire_file(fmt.tprintf("%s/turns.txt", r.dir), context.temp_allocator)
	return err == nil ? strings.count(string(data), "\n") : 0
}

// The agent may finish the turn it is in, and any after it.
@(private = "file")
cs_go :: proc(r: ^Cs_Rig) {_ = os.write_entire_file(fmt.tprintf("%s/go", r.dir), transmute([]u8)string("go"))}

@(private = "file")
cs_until :: proc(r: ^Cs_Rig, ms: f64, cond: proc(r: ^Cs_Rig) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < ms {
		daemon_poll_jobs(&r.d)
		if cond(r) do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
cs_idle :: proc(r: ^Cs_Rig) -> bool {return len(r.d.jobs) == 0}

// After a close: the turn was cut, nothing queued ran, no reply came, and the chat is closed.
@(private = "file")
cs_expect_stopped :: proc(t: ^testing.T, r: ^Cs_Rig, how: string) {
	cs_go(r)
	testing.expectf(t, cs_until(r, 20_000, cs_idle), "%s: the agent is gone", how)
	testing.expectf(t, cs_turns(r) == 1, "%s: %d turns ran, want 1", how, cs_turns(r))
	testing.expectf(t, len(cs_thread(r, "t-par").messages) == 0, "%s: %d replies reached the parent, want 0", how, len(cs_thread(r, "t-par").messages))
	testing.expectf(t, cs_thread(r, "t-kid") == nil, "%s: the chat is closed", how)
}

@(test)
test_close_stops_a_working_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for op in ([]string{`{"op":"delete_thread","thread_id":"t-kid"}`, `{"op":"close_group_threads","group_idx":0}`, `{"op":"delete_group","group_idx":0}`}) {
		r: Cs_Rig
		defer cs_end(&r)
		if !cs_open(t, &r, "closestop") do return
		daemon_handle_client_line(&r.d, -1, op)
		testing.expect_value(t, len(cs_thread(&r, "t-kid").queued), 0)
		testing.expect(t, !strings.contains(daemon_build_state_event(&r.d), `"id":"t-kid"`), "the apps no longer list it")
		cs_expect_stopped(t, &r, op)
	}
}

@(private = "file")
Cs_Call :: struct {
	sock, args: string,
	reply:      string,
}

// diri_close_session, called by "t-par" over the daemon's socket.
@(private = "file")
cs_tool_close :: proc(r: ^Cs_Rig, args: string) -> string {
	sock := fmt.tprintf("%s/d.sock", r.dir)
	r.d.listen_fd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	defer {
		for &c in r.d.clients {
			diri_fd_close(c.fd)
			delete(c.rx_buf)
		}
		delete(r.d.clients)
		r.d.clients = {}
		diri_fd_close(r.d.listen_fd)
		r.d.listen_fd = -1
	}
	call := Cs_Call{sock = sock, args = args}
	th := thread.create_and_start_with_data(&call, proc(p: rawptr) {
		c := (^Cs_Call)(p)
		srv := Mcp_Server{sock_path = c.sock, caller_session_id = "t-par"}
		c.reply, _ = mcp_handle_jsonrpc_line(&srv, fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"diri_close_session","arguments":%s}}}}`, c.args))
		free_all(context.temp_allocator)
	})
	start := time.tick_now()
	for !thread.is_done(th) && time.duration_milliseconds(time.tick_since(start)) < 15_000 {
		for cfd := diri_uds_accept(r.d.listen_fd); cfd >= 0; cfd = diri_uds_accept(r.d.listen_fd) {
			append(&r.d.clients, Daemon_Client_Conn{fd = cfd})
			daemon_send_line(cfd, daemon_build_state_event(&r.d))
		}
		for &c in r.d.clients {
			buf: [4096]u8
			if n := diri_fd_read_nonblock(c.fd, raw_data(buf[:]), i32(len(buf))); n > 0 do append(&c.rx_buf, ..buf[:n])
			for nl := strings.index_byte(string(c.rx_buf[:]), '\n'); nl >= 0; nl = strings.index_byte(string(c.rx_buf[:]), '\n') {
				line := strings.clone(string(c.rx_buf[:nl]), context.temp_allocator)
				remove_range(&c.rx_buf, 0, nl + 1)
				daemon_handle_client_line(&r.d, c.fd, line)
			}
		}
		daemon_poll_jobs(&r.d)
		time.sleep(2 * time.Millisecond)
	}
	thread.join(th)
	thread.destroy(th)
	defer delete(call.reply, runtime.heap_allocator()) // the thread's own context made it
	return strings.clone(call.reply)
}

@(test)
test_close_tool_stops_a_working_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for args in ([]string{`{"session_id":"t-kid"}`, `{"session_id":"t-kid","force":true}`, `{"session_id":"t-kid","force":false}`}) {
		r: Cs_Rig
		defer cs_end(&r)
		if !cs_open(t, &r, "closetool") do return
		reply := cs_tool_close(&r, args)
		defer delete(reply)
		testing.expect(t, strings.contains(reply, `\"stopped_turn\":true`) && strings.contains(reply, `\"dropped_messages\":2`), reply)
		cs_expect_stopped(t, &r, args)
	}
}

// Closing an idle chat with the tool says it stopped nothing.
@(test)
test_close_tool_on_an_idle_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r: Cs_Rig
	defer cs_end(&r)
	if !cs_open(t, &r, "closeidle") do return
	cs_go(&r)
	testing.expect(t, cs_until(&r, 20_000, cs_idle), "all three turns end")
	testing.expect_value(t, cs_turns(&r), 3)
	testing.expect_value(t, len(cs_thread(&r, "t-par").messages), 3)
	reply := cs_tool_close(&r, `{"session_id":"t-kid"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `\"stopped_turn\":false`) && strings.contains(reply, `\"dropped_messages\":0`), reply)
	testing.expect(t, cs_thread(&r, "t-kid") == nil, "closed at once")

	// Its replies, read by the parent only now, still say who they are from.
	testing.expect_value(t, cs_thread(&r, "t-par").messages[2].mention.child_title, "Branch work")
	text := group_relay_text(&r.d.state, 0)
	testing.expect(t, strings.count(text, `"Branch work" (Diri session t-kid) finished:`) == 3, text)
	// The title is stored, so it is there after a restart too.
	daemon_save_state(&r.d)
	cs_kill(&r)
	cs_boot(&r)
	text = group_relay_text(&r.d.state, store_find_thread(&r.d.state, "t-par"))
	testing.expect(t, strings.contains(text, "Branch work") && !strings.contains(text, "Untitled"), text)
}

// Settling is the way to let an agent finish out of the way: it runs on, with its queue, and stays listed.
@(test)
test_settled_chat_keeps_working :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r: Cs_Rig
	defer cs_end(&r)
	if !cs_open(t, &r, "settle") do return
	daemon_handle_client_line(&r.d, -1, `{"op":"set_thread_flags","thread_id":"t-kid","archived":true}`)
	testing.expect(t, !r.d.jobs[0].stopped_by_user, "not stopped")
	testing.expect_value(t, len(cs_thread(&r, "t-kid").queued), 2)
	cs_go(&r)
	testing.expect(t, cs_until(&r, 20_000, cs_idle), "its turns end")
	testing.expect_value(t, cs_turns(&r), 3)
	testing.expect_value(t, len(cs_thread(&r, "t-par").messages), 3)
	kid := cs_thread(&r, "t-kid")
	testing.expect(t, kid != nil && kid.archived && !kid.closed_bg)
	testing.expect(t, strings.contains(daemon_build_state_event(&r.d), `"id":"t-kid"`), "still listed")
}

// Nothing reaches a chat that is being stopped, and nothing brings it or its queue back after a restart.
@(test)
test_closed_working_chat_stays_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r: Cs_Rig
	defer cs_end(&r)
	if !cs_open(t, &r, "closerestart") do return
	daemon_handle_client_line(&r.d, -1, `{"op":"delete_thread","thread_id":"t-kid"}`)
	daemon_handle_client_line(&r.d, -1, `{"op":"send","thread_id":"t-kid","model_id":"claude-opus-5-5","mode":"steer","sender_session_id":"t-par","prompt":"four","cwd":""}`)
	testing.expect_value(t, len(cs_thread(&r, "t-kid").queued), 0)
	cs_kill(&r) // the daemon dies before the agent does
	cs_boot(&r)
	testing.expect(t, cs_thread(&r, "t-kid") == nil, "still closed")
	testing.expect_value(t, len(r.d.jobs), 0)
	cs_go(&r)
	_ = cs_until(&r, 500, proc(r: ^Cs_Rig) -> bool {return false})
	testing.expect_value(t, cs_turns(&r), 1)
	// Reopened on purpose, it is idle and has nothing waiting.
	daemon_handle_client_line(&r.d, -1, `{"op":"journal_reopen","thread_id":"t-kid"}`)
	kid := cs_thread(&r, "t-kid")
	testing.expect(t, kid != nil && !kid.running && !kid.closed_bg, "reopens idle")
	if kid != nil do testing.expect_value(t, len(kid.queued), 0)
	testing.expect_value(t, len(r.d.jobs), 0)
}

// A Diri that let closed chats run on hands one over with its queue: it is stopped.
@(test)
test_closed_chat_taken_over_is_stopped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r: Cs_Rig
	defer cs_end(&r)
	if !cs_open(t, &r, "closeadopt") do return
	cs_thread(&r, "t-kid").closed_bg = true
	journal_daemon_close(&r.d)
	journal_daemon_boot(&r.d, r.jdir)
	testing.expect(t, r.d.jobs[0].stopped_by_user, "stopped at start")
	cs_expect_stopped(t, &r, "taken over")
}

// An agent that ignores the stop does not run on unseen.
@(test)
test_closed_chat_agent_that_ignores_stop_is_killed :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows { // a stop there already ends the process
		defer free_all(context.temp_allocator)
		r: Cs_Rig
		defer cs_end(&r)
		if !cs_open(t, &r, "closestubborn", "import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)\n") do return
		daemon_handle_client_line(&r.d, -1, `{"op":"delete_thread","thread_id":"t-kid"}`)
		testing.expect(t, !cs_until(&r, 1000, cs_idle), "it ignores the stop")
		testing.expect(t, cs_until(&r, 20_000, cs_idle), "killed")
		testing.expect(t, cs_thread(&r, "t-kid") == nil, "closed")
	}
}
