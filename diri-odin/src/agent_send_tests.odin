package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../sysport/posix"

// diri_send_message from the tool call to the agent's stdin: the real tool and the real daemon code
// over a scratch socket, with a pipe where the agent would be. No agent runs, except the stand-in
// script of the restart test.

@(private = "file")
Rig :: struct {
	d:     Daemon,
	in_r:  posix.FD, // what Diri writes to the child's agent
	lfd:   i32,
	sock:  string,
	old:   bool, // atomic: answers like a daemon from before the tool was told what happened
	noisy: bool, // atomic: answers with other lines, never a result
	done:  bool, // atomic
	mu:    sync.Mutex, // held by rig_serve while handling a client connection
	serve: ^thread.Thread,
}

@(private = "file")
rig_serve :: proc(r: ^Rig) {
	for !sync.atomic_load(&r.done) {
		fd := diri_uds_accept(r.lfd)
		if fd < 0 {
			time.sleep(2 * time.Millisecond)
			continue
		}
		sync.mutex_lock(&r.mu)
		append(&r.d.clients, Daemon_Client_Conn{fd = fd})
		_ = daemon_send_line(fd, daemon_build_state_event(&r.d))
		rx: [dynamic]u8
		for {
			line, ok := mcp_uds_read_line(fd, &rx, 5_000)
			if !ok do break
			if sync.atomic_load(&r.noisy) {
				for !sync.atomic_load(&r.done) && daemon_send_line(fd, `{"ev":"noise"}`) do time.sleep(200 * time.Millisecond)
				break
			}
			if sync.atomic_load(&r.old) do line, _ = strings.replace(line, `"tool":true,`, "", 1, context.temp_allocator)
			daemon_handle_client_line(&r.d, fd, line)
		}
		delete(rx)
		clear(&r.d.clients)
		diri_fd_close(fd)
		free_all(context.temp_allocator)
		sync.mutex_unlock(&r.mu)
	}
}

// t-parent opened t-child (Claude, answering its first message) and t-sibling; t-child opened t-grand.
@(private = "file")
rig_begin :: proc(r: ^Rig, name: string) {
	fds: [2]posix.FD
	posix.pipe(&fds)
	r.in_r = fds[0]
	posix.fcntl(r.in_r, .SETFL, posix.O_NONBLOCK)
	d := &r.d
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state.prefs.followup_mode = .Queue
	for row in ([][2]string{{"t-child", "t-parent"}, {"t-parent", ""}, {"t-sibling", "t-parent"}, {"t-grand", "t-child"}}) {
		append(&d.state.threads, Store_Thread{id = strings.clone(row[0]), title = strings.clone(row[0]), parent_id = strings.clone(row[1]), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, named = true})
	}
	th := &d.state.threads[0]
	th.running = true
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("one"), jid = strings.clone("m-one")})
	append(&th.messages, Store_Message{text = strings.clone(""), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-one.a")})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-child"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
	live_begin(&d.jobs[0], "m-one", model_spec_by_id("claude-opus-5-5"))
	_ = live_taken(d, &d.jobs[0], "m-one")

	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	r.sock = fmt.aprintf("%s/diri-as-%s-%d.sock", strings.trim_right(base, "/"), name, diri_getpid())
	os.remove(r.sock)
	r.lfd = diri_uds_listen(strings.clone_to_cstring(r.sock, context.temp_allocator))
	r.serve = thread.create_and_start_with_poly_data(r, rig_serve, init_context = runtime.default_context())
}

@(private = "file")
rig_end :: proc(r: ^Rig) {
	sync.atomic_store(&r.done, true)
	thread.join(r.serve)
	thread.destroy(r.serve)
	diri_fd_close(r.lfd)
	os.remove(r.sock)
	delete(r.sock)
	for &j in r.d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	posix.close(r.in_r)
	delete(r.d.jobs)
	delete(r.d.reap_pids); delete(r.d.reap_hard)
	delete(r.d.clients)
	store_state_destroy(&r.d.state)
}

// What the agent was sent since the last call.
@(private = "file")
rig_written :: proc(r: ^Rig) -> string {
	buf := make([]u8, 64 << 10, context.temp_allocator)
	n := posix.read(r.in_r, raw_data(buf), len(buf))
	return string(buf[:max(n, 0)])
}

// One diri_send_message. The bridge is idle between calls, so a test may look at the daemon then.
@(private = "file")
rig_send :: proc(r: ^Rig, from, to, text: string, steer: bool) -> string {
	srv := Mcp_Server{sock_path = r.sock, caller_session_id = from}
	line := fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"diri_send_message","arguments":{{"session_id":"%s","prompt":"%s"%s}}}}}}`, to, text, steer ? `,"steer":true` : "")
	reply, _ := mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
	sync.mutex_lock(&r.mu)
	sync.mutex_unlock(&r.mu)
	return reply
}

@(private = "file")
said :: proc(reply, delivery: string) -> bool {
	return strings.contains(reply, fmt.tprintf(`\"delivery\":\"%s\"`, delivery)) && strings.contains(reply, `"isError":false`)
}

@(private = "file")
refused :: proc(reply, why: string) -> bool {
	return strings.contains(reply, why) && strings.contains(reply, `"isError":true`)
}

@(test)
test_agent_send_says_what_happened :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "what")
	defer rig_end(r)
	th := &r.d.state.threads[0]

	// Mid-turn, plain: it waits, and the tool says so.
	rep := rig_send(r, "t-parent", "t-child", "later", false)
	testing.expect(t, said(rep, "queued"), rep)
	testing.expect_value(t, rig_written(r), "")
	testing.expect_value(t, len(th.queued), 1)

	// Mid-turn, steered: to the agent now, ahead of what waits.
	rep = rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, said(rep, "steered") && !strings.contains(rep, "restarted"), rep)
	w := rig_written(r)
	testing.expect(t, strings.contains(w, "STOP") && strings.contains(w, `"priority":"now"`), w)
	testing.expect(t, strings.contains(w, "t-parent"), "it says who it is from")
	testing.expect_value(t, len(th.queued), 1)

	// Its turn is over and background work keeps the process: nothing to interrupt.
	job := &r.d.jobs[0]
	live_take_all(&r.d, job)
	job.live.idle, job.live.bg, th.running = true, 1, false
	rep = rig_send(r, "t-parent", "t-child", "go on", true)
	testing.expect(t, said(rep, "sent"), rep)
	w = rig_written(r)
	testing.expect(t, strings.contains(w, "go on") && !strings.contains(w, `"now"`), w)
}

// Any other session may steer. The agent and the chat are told who it was, and the turn stays with
// whoever started it, so its answer still goes there.
@(test)
test_agent_steer_from_any_session :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	for started_by in ([]string{"", "t-parent"}) {
		r := new(Rig)
		defer free(r)
		rig_begin(r, "any")
		defer rig_end(r)
		th := &r.d.state.threads[0]
		append(&r.d.state.threads, Store_Thread{id = strings.clone("t-other"), title = strings.clone("Other"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, named = true})
		th = &r.d.state.threads[0]
		delete(th.turn_by)
		th.turn_by = strings.clone(started_by)

		// Unrelated, a sibling, and a child whose parent is busy.
		for from, i in ([]string{"t-other", "t-sibling", "t-grand"}) {
			rep := rig_send(r, from, "t-child", "STOP", true)
			testing.expectf(t, said(rep, "steered"), "from %s: %s", from, rep)
			w := rig_written(r)
			testing.expectf(t, strings.contains(w, "STOP") && strings.contains(w, `"priority":"now"`), "from %s: %s", from, w)
			testing.expectf(t, strings.contains(w, "Message from") && strings.contains(w, from), "the agent is told it is from %s: %s", from, w)
			if !testing.expect_value(t, len(th.messages), 4 + 2 * i) do return
			m := &th.messages[2 + 2 * i]
			testing.expect_value(t, m.text, "STOP")
			testing.expectf(t, fam_is_from_parent(m) && m.mention.parent_thread_id == from, "the chat shows it is from %s", from)
			testing.expect_value(t, th.turn_by, started_by)
		}
		testing.expect_value(t, len(th.queued), 0)

		// Without steer it waits, as before.
		rep := rig_send(r, "t-other", "t-child", "fyi", false)
		testing.expect(t, said(rep, "queued"), rep)
		testing.expect_value(t, rig_written(r), "")
	}
}

@(test)
test_agent_steer_refuses_itself_and_unknown_senders :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "who")
	defer rig_end(r)
	testing.expect(t, refused(rig_send(r, "t-child", "t-child", "STOP", true), "cannot target the calling session"))
	for from in ([]string{"t-nobody", ""}) {
		rep := rig_send(r, from, "t-child", "STOP", true)
		testing.expectf(t, refused(rep, "can't tell which session"), "from %q: %s", from, rep)
	}
	testing.expect_value(t, rig_written(r), "")
	testing.expect(t, len(r.d.state.threads[0].messages) == 2 && len(r.d.state.threads[0].queued) == 0, "nothing arrived")
}

// A child's steer to a parent that isn't in a turn goes like its other messages, but never waits.
@(test)
test_agent_steer_to_an_idle_parent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "up")
	defer rig_end(r)
	th := &r.d.state.threads[1]
	th.relay_held = true // the person pressed Stop
	rep := rig_send(r, "t-child", "t-parent", "look", true)
	testing.expect(t, refused(rep, "isn't taking messages now"), rep)
	testing.expect_value(t, len(th.messages), 0)
	th.relay_held = false
	rep = rig_send(r, "t-child", "t-parent", "look", true)
	testing.expect(t, said(rep, "sent"), rep)
	testing.expect_value(t, len(th.messages), 1)
}

@(test)
test_agent_steer_that_cannot_go_is_not_queued :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "cannot")
	defer rig_end(r)
	th := &r.d.state.threads[0]
	job := &r.d.jobs[0]

	// No way in, and a subagent a restart would end.
	job.live.way, job.live.bg = .None, 1
	rep := rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, refused(rep, "without ending its subagents"), rep)
	job.live.way, job.live.bg = .Claude_Stdin, 0

	th.pending_ask = Pending_Ask{id = strings.clone("r-1"), provider = strings.clone("claude"), msg_idx = 1, questions = make([dynamic]Agent_Question)}
	append(&th.pending_ask.questions, Agent_Question{question = strings.clone("Which?")})
	rep = rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, refused(rep, "waiting for the user to answer a question"), rep)
	pending_ask_destroy(&th.pending_ask)

	append(&th.tool_approvals, Tool_Approval{id = strings.clone("a-1"), tool = strings.clone("Bash"), msg_idx = 1, created_at = diri_now_unix()})
	rep = rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, refused(rep, "waiting for the user to allow or deny a tool"), rep)

	testing.expect_value(t, rig_written(r), "")
	testing.expect(t, len(th.queued) == 0 && len(th.messages) == 2, "nothing was kept")

	// Closed after the tool looked: no new chat appears in its place.
	sync.mutex_lock(&r.mu)
	n := len(r.d.state.threads)
	daemon_handle_client_line(&r.d, -1, `{"op":"send","tool":true,"thread_id":"t-gone","prompt":"hi","sender_session_id":"t-parent"}`)
	testing.expect_value(t, len(r.d.state.threads), n)
	sync.mutex_unlock(&r.mu)
}

@(test)
test_agent_steer_restarts_an_agent_with_no_way_in :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows { // a shell script stands in for the agent
		sync.mutex_lock(&g_dterm_test_mu) // the agent bin override is app-wide
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		context.allocator = runtime.default_allocator()
		dir, derr := os.make_directory_temp("", "diri-agent-send-*", context.allocator)
		if derr != nil do return
		defer {os.remove_all(dir); delete(dir)}
		script := fmt.tprintf("%s/claude", dir)
		_ = os.write_entire_file(script, transmute([]u8)string("#!/bin/sh\nexec cat >/dev/null\n"))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
		g_ask_agent_bin_override[.Claude] = strings.clone(script)
		defer {delete(g_ask_agent_bin_override[.Claude]); g_ask_agent_bin_override[.Claude] = ""}

		r := new(Rig)
		defer free(r)
		rig_begin(r, "restart")
		defer rig_end(r)
		delete(r.d.state.threads[0].cwd)
		r.d.state.threads[0].cwd = strings.clone(dir)
		r.d.jobs[0].live.way = .None
		rep := rig_send(r, "t-parent", "t-child", "STOP", true)
		testing.expect(t, said(rep, "steered") && strings.contains(rep, `\"restarted\":true`), rep)
		th := &r.d.state.threads[0]
		testing.expect(t, len(th.messages) == 4 && th.messages[2].text == "STOP", "the new process answers it")
		testing.expect(t, len(r.d.jobs) == 1 && r.d.jobs[0].pid > 0, "one process")
	}
}

// Codex's answer to its own async question does not hold its turn up.
@(test)
test_agent_steer_codex_question_does_not_block :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "codexq")
	defer rig_end(r)
	th := &r.d.state.threads[0]
	th.pending_ask = Pending_Ask{id = strings.clone("r-1"), provider = strings.clone("codex"), msg_idx = 1, questions = make([dynamic]Agent_Question)}
	append(&th.pending_ask.questions, Agent_Question{question = strings.clone("Which?")})
	testing.expect_value(t, agent_send_refusal(&r.d, "t-child", "t-parent", model_spec_by_id("claude-opus-5-5"), "", "", false, true), "")
}

@(test)
test_agent_send_to_an_older_daemon_says_unknown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	r.old = true
	rig_begin(r, "old")
	defer rig_end(r)
	rep := rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, said(rep, "unknown") && strings.contains(rep, "diri_read_session"), rep)
}

@(test)
test_agent_steer_refuses_a_terminal_tab :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [24]u8
	id := dterm_new_id(buf[:])
	srv := Mcp_Server{sock_path = "/nonexistent.sock", caller_session_id = "t-parent"}
	line := fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"diri_send_message","arguments":{{"session_id":"%s","prompt":"STOP","steer":true}}}}}}`, id)
	rep, _ := mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
	testing.expect(t, refused(rep, "diri_send_keys"), rep)
}

// Legacy followup_mode = .Steer in state does not let an agent cut in: without `steer` it waits
// (and sends explicit "mode":"queue" for older daemons).
@(test)
test_agent_send_ignores_the_composer_setting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "setting")
	defer rig_end(r)
	r.d.state.prefs.followup_mode = .Steer
	for from in ([]string{"t-parent", "t-sibling"}) {
		rep := rig_send(r, from, "t-child", "later", false)
		testing.expectf(t, said(rep, "queued"), "from %s: %s", from, rep)
	}
	testing.expect_value(t, rig_written(r), "")
	testing.expect_value(t, len(r.d.state.threads[0].queued), 2)
	testing.expect(t, !send_wants_steer() && send_wants_steer(.Steer), "Enter waits; explicit steer steers")
}

// A child at an effort of its own is steered in its turn, not restarted or refused over the effort.
@(test)
test_agent_steer_keeps_the_childs_effort :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "effort")
	defer rig_end(r)
	job := &r.d.jobs[0]
	job.live.effort, job.live.bg = .High, 1 // and a subagent a restart would end

	rep := rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, said(rep, "steered") && !strings.contains(rep, "restarted"), rep)
	testing.expect(t, strings.contains(rig_written(r), "STOP"), "it went in")
	testing.expect_value(t, r.d.jobs[0].live.effort, Effort_Level.High)

	// A message that waits keeps it too.
	rep = rig_send(r, "t-parent", "t-child", "later", false)
	testing.expect(t, said(rep, "queued"), rep)
	th := &r.d.state.threads[0]
	if testing.expect_value(t, len(th.queued), 1) do testing.expect_value(t, th.queued[0].effort, Effort_Level.High)

	// Asking for the default is still asking: that takes a new process.
	srv := Mcp_Server{sock_path = r.sock, caller_session_id = "t-parent"}
	line := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"diri_send_message","arguments":{"session_id":"t-child","prompt":"STOP","steer":true,"effort":"default"}}}`
	rep, _ = mcp_handle_jsonrpc_line(&srv, line, context.temp_allocator)
	testing.expect(t, refused(rep, "without ending its subagents"), rep)
}

// A child writing to its parent hears "sent" only when the parent's agent gets it now.
@(test)
test_agent_send_to_a_parent_that_waits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "held")
	defer rig_end(r)
	th := &r.d.state.threads[1]

	rep := rig_send(r, "t-child", "t-parent", "done", false)
	testing.expect(t, said(rep, "sent"), rep)
	th.relay_held = true // the person pressed Stop
	rep = rig_send(r, "t-child", "t-parent", "done", false)
	testing.expect(t, said(rep, "queued"), rep)
	th.relay_held = false
	th.limit.resume_at = diri_now_unix() + 600
	rep = rig_send(r, "t-child", "t-parent", "done", false)
	testing.expect(t, said(rep, "queued"), rep)
	th.limit.resume_at = 0
	append(&th.queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("mine")}) // the person's own
	rep = rig_send(r, "t-child", "t-parent", "done", false)
	testing.expect(t, said(rep, "queued"), rep)
}

// A busy daemon that never answers doesn't hold the tool: 3 seconds in all, not for each line.
@(test)
test_agent_send_gives_up_on_a_daemon_that_talks_on :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	r.noisy = true
	rig_begin(r, "noisy")
	defer rig_end(r)
	began := time.tick_now()
	rep := rig_send(r, "t-parent", "t-child", "STOP", true)
	took := time.tick_since(began)
	testing.expect(t, said(rep, "unknown"), rep)
	testing.expectf(t, took < 8 * time.Second, "took %v", took) // 64 lines, 200 ms apart, are 12.8 s
}

// A late tool steer to a Codex child never starts a new turn via turn/start: whether Codex
// finishes the turn without echoing the steer OR rejects turn/steer with a JSON-RPC error, the
// steer is dropped and the parent is told. A person's own steer still resends as before.
@(test)
test_agent_steer_late_codex_never_starts_new_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	setup_codex :: proc(r: ^Rig, name: string) {
		rig_begin(r, name)
		d := &r.d
		delete(d.state.threads[0].model_id)
		d.state.threads[0].model_id = strings.clone("codex")
		job := &d.jobs[0]
		job.provider = .Codex
		delete(job.model_id)
		job.model_id = strings.clone("codex")
		job.live.way = .Codex_Turn
		job.live.ready = true
		job.live.msgs[0].taken = true
		job.codex = new(Codex_Run)
		job.codex.phase = .Turn
		job.codex.thread_id = strings.clone("main")
		job.codex.turn_id = strings.clone("t1")
		job.codex.turn_open = true
		job.codex.next_id = 10
		job.codex.thought_step = -1
	}
	ended :: proc(turn: string) -> string {
		return fmt.tprintf(`{{"method":"turn/completed","params":{{"threadId":"main","turn":{{"id":"%s","status":"completed"}}}}}}`, turn)
	}
	has_unread_note :: proc(pth: ^Store_Thread) -> int {
		n := 0
		for &m in pth.messages do if m.mention.relay && m.mention.agent_only && m.text == AGENT_STEER_UNREAD do n += 1
		return n
	}

	// 1. Accepted-and-never-read: turn/completed arrives without echoing userMessage.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-unread")
		defer rig_end(r)
		rep := rig_send(r, "t-parent", "t-child", "STOP, do not push", true)
		testing.expect(t, said(rep, "steered"), rep)
		w := rig_written(r)
		testing.expect(t, strings.contains(w, `"turn/steer"`) && strings.contains(w, "STOP, do not push"), w)

		job := &r.d.jobs[0]
		daemon_process_job_line(&r.d, job, `{"method":"item/agentMessage/delta","params":{"threadId":"main","itemId":"i1","delta":"Pushed."}}`)
		daemon_process_job_line(&r.d, job, ended("t1"))
		if job.codex.resend_at_ms > 0 do job.codex.resend_at_ms = 1
		job.pid = 1 << 30
		codex_server_job_tick(&r.d, job)
		job.pid = 0

		w = rig_written(r)
		testing.expectf(t, !strings.contains(w, `"turn/start"`), "tool steer must not resend: %s", w)
		testing.expect(t, job.stdin_fd <= 0, "process closes cleanly")
		testing.expect_value(t, len(r.d.state.threads[0].messages), 2)
		testing.expect_value(t, r.d.state.threads[0].messages[1].text, "Pushed.")
		testing.expect_value(t, has_unread_note(&r.d.state.threads[1]), 1)
	}

	// 2. Rejected with JSON-RPC error before turn/completed, while a subagent keeps the server open.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-reject")
		defer rig_end(r)
		job := &r.d.jobs[0]
		live_set_add(&job.live.children, "kid")
		rep := rig_send(r, "t-parent", "t-child", "STOP now", true)
		testing.expect(t, said(rep, "steered"), rep)
		_ = rig_written(r)
		id := job.codex.steer_ids[0]
		daemon_process_job_line(&r.d, job, fmt.tprintf(`{{"id":%d,"error":{{"code":-32600,"message":"no active turn to steer"}}}}`, id))
		daemon_process_job_line(&r.d, job, ended("t1"))
		if job.codex.resend_at_ms > 0 do job.codex.resend_at_ms = 1
		job.pid = 1 << 30
		codex_server_job_tick(&r.d, job)
		job.pid = 0

		w := rig_written(r)
		testing.expectf(t, !strings.contains(w, `"turn/start"`), "rejected tool steer must not resend: %s", w)
		testing.expect(t, job.live.idle && job.stdin_fd > 0, "settled cleanly while subagent runs")
		testing.expect_value(t, len(r.d.state.threads[0].messages), 2)
		testing.expect_value(t, has_unread_note(&r.d.state.threads[1]), 1)
	}

	// 3. Mixed: an unread tool steer is dropped while a person's unread steer still resends via turn/start.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-mixed")
		defer rig_end(r)
		rep := rig_send(r, "t-parent", "t-child", "STOP tool", true)
		testing.expect(t, said(rep, "steered"), rep)
		_ = rig_written(r)
		testing.expect_value(t, daemon_submit(&r.d, 0, model_spec_by_id("codex"), "human follow-up", "", nil, true), Send_Choice.Live)
		_ = rig_written(r)

		job := &r.d.jobs[0]
		id1, id2 := job.codex.steer_ids[0], job.codex.steer_ids[1]
		daemon_process_job_line(&r.d, job, ended("t1"))
		daemon_process_job_line(&r.d, job, fmt.tprintf(`{{"id":%d,"error":{{"code":-32600,"message":"no active turn to steer"}}}}`, id1))
		daemon_process_job_line(&r.d, job, fmt.tprintf(`{{"id":%d,"error":{{"code":-32600,"message":"no active turn to steer"}}}}`, id2))
		job.pid = 1 << 30
		codex_server_job_tick(&r.d, job)
		job.pid = 0

		w := rig_written(r)
		testing.expect(t, strings.contains(w, `"turn/start"`) && strings.contains(w, "human follow-up"), w)
		testing.expect(t, !strings.contains(w, "STOP tool"), w)
		testing.expect_value(t, len(r.d.state.threads[0].messages), 4)
		testing.expect_value(t, r.d.state.threads[0].messages[2].text, "human follow-up")
		testing.expect_value(t, has_unread_note(&r.d.state.threads[1]), 1)
	}

	// 4. Read mid-turn: Codex echoes userMessage before turn/completed -> steer stays, no unread note.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-read")
		defer rig_end(r)
		rep := rig_send(r, "t-parent", "t-child", "STOP now", true)
		testing.expect(t, said(rep, "steered"), rep)
		_ = rig_written(r)
		job := &r.d.jobs[0]
		daemon_process_job_line(&r.d, job, `{"method":"item/started","params":{"threadId":"main","item":{"type":"userMessage","id":"u1"}}}`)
		daemon_process_job_line(&r.d, job, `{"method":"item/agentMessage/delta","params":{"threadId":"main","itemId":"i2","delta":"Stopped."}}`)
		daemon_process_job_line(&r.d, job, ended("t1"))
		testing.expect_value(t, len(r.d.state.threads[0].messages), 4)
		testing.expect_value(t, r.d.state.threads[0].messages[3].text, "Stopped.")
		testing.expect_value(t, has_unread_note(&r.d.state.threads[1]), 0)
	}

	// 5. Post-handoff resend timer: cx_resend_unread drops an unread no_resend steer and closes without turn/start.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-handoff")
		defer rig_end(r)
		rep := rig_send(r, "t-parent", "t-child", "STOP handoff", true)
		testing.expect(t, said(rep, "steered"), rep)
		_ = rig_written(r)
		job := &r.d.jobs[0]
		job.codex.turn_open = false
		job.codex.resend_at_ms = 1
		job.pid = 1 << 30
		codex_server_job_tick(&r.d, job)
		job.pid = 0
		w := rig_written(r)
		testing.expectf(t, !strings.contains(w, `"turn/start"`), "post-handoff tool steer must not resend: %s", w)
		testing.expect(t, job.stdin_fd <= 0, "closed cleanly after dropping unread tool steer")
		testing.expect_value(t, len(r.d.state.threads[0].messages), 2)
		testing.expect_value(t, has_unread_note(&r.d.state.threads[1]), 1)
	}

	// 6. Not read, from sessions that aren't its parent: each of them hears it once, the parent doesn't.
	{
		r := new(Rig)
		defer free(r)
		setup_codex(r, "cx-others")
		defer rig_end(r)
		for from in ([]string{"t-sibling", "t-grand", "t-sibling"}) {
			rep := rig_send(r, from, "t-child", "STOP", true)
			testing.expect(t, said(rep, "steered"), rep)
		}
		_ = rig_written(r)
		job := &r.d.jobs[0]
		daemon_process_job_line(&r.d, job, ended("t1"))
		if job.codex.resend_at_ms > 0 do job.codex.resend_at_ms = 1
		job.pid = 1 << 30
		codex_server_job_tick(&r.d, job)
		job.pid = 0
		testing.expect_value(t, len(r.d.state.threads[0].messages), 2)
		for want, i in ([]int{0, 1, 1}) do testing.expectf(t, has_unread_note(&r.d.state.threads[i + 1]) == want, "%s: %d", r.d.state.threads[i + 1].id, has_unread_note(&r.d.state.threads[i + 1]))
	}
}

// Pi settling after agent_end: a tool steer is refused as late instead of opening a fresh turn;
// a person's steer still goes into the running process.
@(test)
test_agent_steer_late_pi_settling_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Rig)
	defer free(r)
	rig_begin(r, "pi-settle")
	defer rig_end(r)
	d := &r.d
	delete(d.state.threads[0].model_id)
	d.state.threads[0].model_id = strings.clone("acp:pi")
	job := &d.jobs[0]
	job.provider = .Acp
	delete(job.model_id)
	job.model_id = strings.clone("acp:pi")
	job.live.way = .Pi_Rpc
	job.live.ready = true
	job.live.msgs[0].taken = true
	job.pi = new(Pi_Run)
	job.pi.phase = .Settling
	job.pi.agent_running = false
	job.pi.thought_step = -1

	rep := rig_send(r, "t-parent", "t-child", "STOP", true)
	testing.expect(t, refused(rep, AGENT_STEER_LATE), rep)
	testing.expect_value(t, rig_written(r), "")
	testing.expect_value(t, len(d.state.threads[0].queued), 0)
	testing.expect_value(t, len(d.state.threads[0].messages), 2)

	// A person's steer still reuses the settling Pi process.
	testing.expect_value(t, daemon_submit(d, 0, model_spec_by_id("acp:pi"), "human next", "", nil, true), Send_Choice.Live)
	w := rig_written(r)
	testing.expect(t, strings.contains(w, `"type":"prompt"`) && strings.contains(w, "human next"), w)
}
