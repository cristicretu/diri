package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

FAKE_ACP_AGENT :: #load("testdata/fake_acp_agent.py", string)

// A scratch dir holding `opencode`: a wrapper that runs the fake ACP agent with its own log.
@(private = "file")
acp_test_setup :: proc(name: string) -> (dir, log: string) {
	dir = fmt.tprintf("%s/diri-acp-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	log = fmt.tprintf("%s/log.jsonl", dir)
	script := fmt.tprintf("%s/fake_acp_agent.py", dir)
	_ = os.write_entire_file(script, FAKE_ACP_AGENT)
	wrapper := fmt.tprintf("%s/opencode", dir)
	_ = os.write_entire_file(wrapper, fmt.tprintf("#!/bin/sh\nACP_FAKE_LOG='%s' exec /usr/bin/python3 '%s' \"$@\"\n", log, script))
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
acp_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
acp_test_daemon :: proc(d: ^Daemon, model: string) {
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-acp"), title = strings.clone("ACP"), model_id = strings.clone(model), cwd = strings.clone("/tmp")})
}

@(private = "file")
acp_test_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
}

// Spawns one turn the way daemon_launch_thread_turn does (same argv, same begin), without the
// title job, checkpoint and state file.
@(private = "file")
acp_test_turn :: proc(t: ^testing.T, d: ^Daemon, prompt: string) {
	th := &d.state.threads[0]
	spec := model_spec_by_id(th.model_id)
	fresh := acp_launch_prepare(th, spec, prompt, nil)
	effective := build_effective_prompt(th, .Acp, prompt, context.temp_allocator)
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone(prompt)})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	th.running = true
	argv := build_provider_argv(spec, thread_provider_sid(th, .Acp), effective, context.temp_allocator, nil, nil, true)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = len(th.messages) - 1, provider = .Acp, model_id = strings.clone(th.model_id), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	acp_job_begin(d, &d.jobs[len(d.jobs) - 1], effective, fresh, "/tmp")
}

// The daemon loop (daemon_poll_jobs without the journal) until `until` holds or all jobs finish.
@(private = "file")
acp_test_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 60_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		if until != nil && until(d) do return true
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if d.jobs[ji].acp != nil do acp_job_tick(d, &d.jobs[ji])
			if !d.jobs[ji].exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
					d.jobs[ji].exited = true
					d.jobs[ji].exit_code = ec
					daemon_drain_job_pipes(d, &d.jobs[ji])
				}
			}
			if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
				delete(g_acp_test_last_exit, runtime.heap_allocator())
				g_acp_test_last_exit = fmt.aprintf("exit %d, stderr %q", d.jobs[ji].exit_code, string(d.jobs[ji].err_buf[:]), allocator = runtime.heap_allocator())
				_ = daemon_finish_job(d, &d.jobs[ji])
				daemon_job_destroy(&d.jobs[ji])
				ordered_remove(&d.jobs, ji)
			} else {
				ji += 1
			}
		}
		if until == nil && len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file") g_acp_test_asked: [dynamic]string
@(thread_local, private = "file") g_acp_test_last_exit: string // the last finished job, for failure output
@(private = "file") g_acp_test_withdrawn: int

@(private = "file")
acp_test_hook_ask :: proc(d: ^Daemon, req: ^Approval_Hook_Request) -> bool {
	append(&g_acp_test_asked, fmt.aprintf("%s|%s|%s|%s|%d", req.request_id, req.tool_kind, req.title, req.detail, len(req.options)))
	return true
}

@(private = "file")
acp_test_hook_withdraw :: proc(d: ^Daemon, thread_id, request_id: string) {
	g_acp_test_withdrawn += 1
}

@(private = "file")
acp_test_has_perm :: proc(d: ^Daemon) -> bool {
	return len(d.jobs) > 0 && d.jobs[0].acp != nil && len(d.jobs[0].acp.perms) > 0
}

@(private = "file")
acp_test_streaming :: proc(d: ^Daemon) -> bool {
	th := &d.state.threads[0]
	return len(th.messages) > 0 && strings.contains(th.messages[len(th.messages) - 1].text, "Working")
}

// Full lifecycle against the fake agent: handshake, streaming, every update kind, a permission
// answered through the approval seam, malformed lines, then a resumed turn via session/load.
@(test)
test_acp_full_turn_permission_and_resume :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("full")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	g_approval_hooks = {ask = acp_test_hook_ask, withdraw = acp_test_hook_withdraw}
	defer g_approval_hooks = {}
	defer {
		for s in g_acp_test_asked do delete(s)
		delete(g_acp_test_asked)
		g_acp_test_asked = nil
	}

	d: Daemon
	acp_test_daemon(&d, "acp:opencode")
	defer acp_test_cleanup(&d)

	acp_test_turn(t, &d, "full")
	if !testing.expect(t, acp_test_pump(&d, acp_test_has_perm), "permission reaches the approval seam") {
		th := &d.state.threads[0]
		fmt.eprintfln("acp full: no permission; jobs=%d asked=%d last_error=%q %s log=%q", len(d.jobs), len(g_acp_test_asked), th.last_error, g_acp_test_last_exit, acp_test_read(log))
	}
	testing.expect_value(t, len(g_acp_test_asked), 1)
	if len(g_acp_test_asked) == 1 do testing.expect_value(t, g_acp_test_asked[0], "acp-1|execute|Run npm test|npm test|3")
	testing.expect(t, len(d.jobs) == 1 && !d.jobs[0].exited, "turn waits for the answer")
	daemon_handle_client_line(&d, -1, `{"op":"approval_hook_answer","thread_id":"t-acp","request_id":"acp-1","choice":"allow_always"}`)
	testing.expect(t, !approval_hook_answer(&d, "t-acp", "acp-1", .Allow_Once), "answered once only")
	testing.expect(t, acp_test_pump(&d, nil), "turn finishes")

	th := &d.state.threads[0]
	msg := &th.messages[1]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, !th.running)
	testing.expect_value(t, th.last_provider, Agent_Provider.Acp)
	testing.expect_value(t, th.acp_sid, "sess-1")
	testing.expect_value(t, th.acp_agent, "acp:opencode")
	testing.expect_value(t, msg.text, "Done.")
	testing.expect_value(t, th.ctx_used_tokens, 1200)
	testing.expect_value(t, th.ctx_window_tokens, 200000)
	want := []string{"Planning the change to main.rs", "Looking at the code.", "Read src/main.rs", "Run npm test", "Wrote docs/new.txt", "Failed: Run false", "Updated plan"}
	testing.expect_value(t, len(msg.steps), len(want))
	for w, i in want do if i < len(msg.steps) do testing.expect_value(t, msg.steps[i], w)
	ev := agent_events_for_thread("t-acp")
	testing.expect(t, ev != nil && len(ev.todos) == 3, "plan becomes todos")
	if ev != nil && len(ev.todos) == 3 {
		testing.expect_value(t, ev.todos[1].text, "Fix the bug")
		testing.expect_value(t, ev.todos[1].status, Agent_Todo_Status.In_Progress)
	}

	wire := acp_test_read(log)
	testing.expect(t, strings.contains(wire, `"method":"initialize"`) && strings.contains(wire, `"protocolVersion":1`), "initialize")
	testing.expect(t, strings.contains(wire, `"terminal":false`), "terminal declined")
	testing.expect(t, strings.contains(wire, `"id":"x1","error":{"code":-32601`), "declined fs request gets method-not-found")
	testing.expect(t, strings.contains(wire, `"method":"session/new"`), "new session")
	testing.expect(t, strings.contains(wire, `"id":77,"result":{"outcome":{"outcome":"selected","optionId":"allow-always"}}`), "the person's choice reaches the agent")
	testing.expect_value(t, g_acp_test_withdrawn, 0)

	// Second turn resumes the saved session; the history the agent replays is not shown again.
	acp_test_turn(t, &d, "second")
	testing.expect(t, acp_test_pump(&d, nil), "resumed turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[3].text, "second")
	testing.expect_value(t, th.last_error, "")
	wire = acp_test_read(log)
	testing.expect(t, strings.contains(wire, `"method":"session/load","params":{"sessionId":"sess-1"`), "session/load with the saved id")
	for &m in th.messages do testing.expect(t, !strings.contains(m.text, "OLD REPLAY"), "replay not shown")
}

// A saved session the agent no longer has: load fails, a new session gets the recent turns.
@(test)
test_acp_load_failure_falls_back_with_context :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("load")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	acp_test_daemon(&d, "acp:opencode")
	defer acp_test_cleanup(&d)
	th := &d.state.threads[0]
	th.acp_sid = strings.clone("gone")
	th.acp_agent = strings.clone("acp:opencode")
	th.last_provider = .Acp
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("what is 2+2")})
	append(&th.messages, Store_Message{model_id = strings.clone("acp:opencode"), text = strings.clone("4")})

	acp_test_turn(t, &d, "and 3+3")
	testing.expect(t, acp_test_pump(&d, nil), "turn finishes")
	th = &d.state.threads[0]
	reply := th.messages[3].text
	testing.expect(t, strings.contains(reply, "what is 2+2") && strings.contains(reply, "and 3+3"), reply)
	testing.expect_value(t, th.acp_sid, "sess-1")
	testing.expect_value(t, th.last_error, "")
	wire := acp_test_read(log)
	testing.expect(t, strings.index(wire, `"session/load"`) < strings.index(wire, `"session/new"`), "load, then new")
}

// Stop mid-turn: session/cancel, the agent ends with "cancelled", the reply keeps what streamed.
// Without an approval UI a permission is allowed once.
@(test)
test_acp_cancel_and_default_permission :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("cancel")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	acp_test_daemon(&d, "acp:opencode")
	defer acp_test_cleanup(&d)

	acp_test_turn(t, &d, "cancel")
	if !testing.expect(t, acp_test_pump(&d, acp_test_streaming), "streams before the stop") {
		th := &d.state.threads[0]
		fmt.eprintfln("acp cancel: never streamed; jobs=%d last_error=%q %s log=%q", len(d.jobs), th.last_error, g_acp_test_last_exit, acp_test_read(log))
	}
	daemon_stop_thread(&d, "t-acp")
	testing.expect(t, len(d.jobs) == 1 && !d.jobs[0].acp.killed, "cancel, not kill")
	testing.expect(t, acp_test_pump(&d, nil), "turn ends after cancel")
	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[1].text, "Working")
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, !th.running)
	testing.expect(t, strings.contains(acp_test_read(log), `"method":"session/cancel","params":{"sessionId":"sess-1"}`), "session/cancel sent")

	acp_test_turn(t, &d, "autoperm")
	testing.expect(t, acp_test_pump(&d, nil), "turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[3].text, "Edited.")
	testing.expect(t, strings.contains(acp_test_read(log), `"id":"perm-a","result":{"outcome":{"outcome":"selected","optionId":"yes"}}`), "allowed once by default")
}

// An agent that is not installed says so, with the install command.
@(test)
test_acp_missing_agent_reports_install :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	acp_test_lock_dirs("/nonexistent-diri-acp")
	defer acp_test_unlock_dirs()
	d: Daemon
	acp_test_daemon(&d, "acp:devin")
	defer acp_test_cleanup(&d)
	acp_test_turn(t, &d, "hi")
	testing.expect(t, acp_test_pump(&d, nil), "turn ends")
	th := &d.state.threads[0]
	testing.expect(t, strings.has_prefix(th.last_error, "Devin is not installed. Install it with: curl"), th.last_error)
	testing.expect(t, !th.running)
}

// Every update kind maps without a process; malformed lines are ignored.
@(test)
test_acp_update_mapping_and_malformed_lines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Same thread id ("t-acp") and approval hooks as the other ACP tests: one at a time, or a
	// parallel turn's plan replaces this thread's todos between clear and append.
	acp_test_lock_dirs("/nonexistent-diri-acp")
	defer acp_test_unlock_dirs()
	d: Daemon
	acp_test_daemon(&d, "acp:cursor")
	defer acp_test_cleanup(&d)
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-acp"), msg_idx = 1, provider = .Acp, model_id = strings.clone("acp:cursor"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "go", "", "/tmp")
	job.acp.phase = Acp_Prompt{id = 3, quiet_ms = 7}
	job.acp.session_id = strings.clone("s")

	U :: proc(d: ^Daemon, job: ^Daemon_Job, upd: string) {
		daemon_process_job_line(d, job, fmt.tprintf(`{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"s","update":%s}}}}`, upd))
	}
	for bad in ([?]string{"", "x", "{", "{}", "[]", `{"id":`, `{"method":"session/update","params":7}`, `{"method":"session/update","params":{"update":[]}}`,
	             `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call"}}}`,
	             `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":"x"}}}`,
	             `{"jsonrpc":"2.0","id":{"a":1},"method":"session/request_permission","params":{}}`,
	             `{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"options":7,"toolCall":[]}}`,
	             `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"one"}}`, "\x00\xff garbage"}) {
		daemon_process_job_line(&d, job, bad)
	}
	msg := &d.state.threads[0].messages[1]
	testing.expect_value(t, msg.text, "")
	testing.expect_value(t, len(msg.steps), 0)

	U(&d, job, `{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Weighing options"}}`)
	U(&d, job, `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello "}}`)
	U(&d, job, `{"sessionUpdate":"agent_message_chunk","content":{"type":"image","data":"x","mimeType":"image/png"}}`)
	U(&d, job, `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}`)
	msg = &d.state.threads[0].messages[1]
	testing.expect_value(t, msg.text, "Hello world")
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"a","kind":"search","title":"grep TODO","status":"pending"}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"b","kind":"fetch","title":"Fetch","rawInput":{"url":"https://example.com/x"}}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"c","kind":"edit","title":"Edit","locations":[{"path":"/r/a/b.go","line":3}]}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"c","content":[{"type":"diff","path":"/r/a/b.go","oldText":"x","newText":"y"}]}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"d","kind":"delete","locations":[{"path":"/r/old.txt"}]}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"e","kind":"move","title":"Move","locations":[{"path":"/r/x/y.txt"}]}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"f","kind":"think","title":"Consider the API"}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"g","kind":"switch_mode","title":"Switch to code mode"}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"h","title":"mcp: list issues"}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"z","kind":"execute","rawInput":{"command":"ls -la"},"status":"in_progress"}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"a","status":"failed"}`)
	U(&d, job, `{"sessionUpdate":"plan","entries":[{"content":"One","priority":"low","status":"pending"}]}`)
	U(&d, job, `{"sessionUpdate":"usage_update","used":50,"size":1000,"cost":{"amount":0.1,"currency":"USD"}}`)
	U(&d, job, `{"sessionUpdate":"available_commands_update","availableCommands":[]}`)
	U(&d, job, `{"sessionUpdate":"current_mode_update","currentModeId":"x"}`)
	U(&d, job, `{"sessionUpdate":"config_option_update","configOptions":[]}`)
	U(&d, job, `{"sessionUpdate":"session_info_update","title":"T"}`)
	U(&d, job, `{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"echo"}}`)
	U(&d, job, `{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Final."}}`)

	msg = &d.state.threads[0].messages[1]
	want := []string{"Weighing options", "Hello world", "Failed: Search grep TODO", "Fetch example.com", "Edited a/b.go", "Deleted r/old.txt", "Moved x/y.txt", "Consider the API", "Switch to code mode", "mcp: list issues", "Run ls -la", "Updated plan"}
	testing.expect_value(t, len(msg.steps), len(want))
	for w, i in want do if i < len(msg.steps) do testing.expect_value(t, msg.steps[i], w)
	testing.expect_value(t, msg.text, "Final.")
	testing.expect_value(t, d.state.threads[0].ctx_used_tokens, 50)
	ev := agent_events_for_thread("t-acp")
	testing.expect(t, ev != nil && len(ev.todos) >= 1, "plan stored")

	// The run survives a daemon upgrade handoff.
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"x":1`)
	acp_handoff_write(&sb, job)
	strings.write_byte(&sb, '}')
	hv, herr := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, herr == .None, strings.to_string(sb))
	j2: Daemon_Job
	acp_handoff_read(hv.(json.Object), &j2)
	testing.expect(t, j2.acp != nil, "adopted")
	if j2.acp != nil {
		testing.expect_value(t, j2.acp.phase, Acp_Phase(Acp_Prompt{id = 3, quiet_ms = job.acp.phase.(Acp_Prompt).quiet_ms}))
		testing.expect_value(t, j2.acp.session_id, "s")
		testing.expect_value(t, j2.acp.agent, "acp:cursor")
		testing.expect_value(t, len(j2.acp.tools), len(job.acp.tools))
	}
	acp_run_free(&j2)
}

// state.json keeps the agent's session; switching agents drops it.
@(test)
test_acp_thread_session_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.threads, Store_Thread{id = strings.clone("t1"), model_id = strings.clone("acp:goose"), acp_agent = strings.clone("acp:goose"), acp_sid = strings.clone("g-1")})
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	store_state_write_json(&sb, &s, true)
	s2: Store_State
	store_state_init(&s2)
	defer store_state_destroy(&s2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s2))
	testing.expect_value(t, s2.threads[0].acp_sid, "g-1")
	testing.expect_value(t, s2.threads[0].acp_agent, "acp:goose")
	testing.expect_value(t, acp_launch_prepare(&s2.threads[0], model_spec_by_id("acp:opencode"), "hi", nil), "")
	testing.expect_value(t, s2.threads[0].acp_sid, "")
}

// A model inside an agent: asked for by name, kept with the session, refused out loud.
@(test)
test_acp_agent_model :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("model")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	_ = os.write_entire_file(fmt.tprintf("%s/opencode", dir), fmt.tprintf("#!/bin/sh\nACP_FAKE_MODELS='zen/first zen/second broken/one' ACP_FAKE_LOG='%s' exec /usr/bin/python3 '%s/fake_acp_agent.py'\n", log, dir))

	d: Daemon
	acp_test_daemon(&d, "acp:opencode/zen/second")
	defer acp_test_cleanup(&d)
	acp_test_turn(t, &d, "hello")
	testing.expect(t, acp_test_pump(&d, nil), "turn finishes")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.messages[1].text, "hello")
	testing.expect_value(t, th.acp_agent, "acp:opencode") // the session is the agent's, whatever the model
	wire := acp_test_read(log)
	testing.expect(t, strings.contains(wire, `"method":"session/set_config_option","params":{"sessionId":"sess-1","value":"zen/second","configId":"mdl"}`), wire)
	testing.expect(t, len(acp_models("opencode")) == 3 && acp_models("opencode")[1].id == "zen/second" && acp_models("opencode")[1].name == "Zen/Second", "its list is kept")

	// Another model of the same agent goes on in the same session.
	set :: proc(th: ^Store_Thread, id: string) {
		delete(th.model_id)
		th.model_id = strings.clone(id)
	}
	_ = os.remove(log)
	set(th, "acp:opencode/zen/first")
	acp_test_turn(t, &d, "again")
	testing.expect(t, acp_test_pump(&d, nil))
	th = &d.state.threads[0]
	wire = acp_test_read(log)
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, strings.contains(wire, `"session/load"`) && !strings.contains(wire, `"session/new"`), "same session")
	testing.expect(t, !strings.contains(wire, "mid-thread handoff"))

	// One it lists and then refuses: the turn says so, and nothing is sent to another model.
	_ = os.remove(log)
	set(th, "acp:opencode/broken/one")
	acp_test_turn(t, &d, "third")
	testing.expect(t, acp_test_pump(&d, nil))
	th = &d.state.threads[0]
	testing.expect(t, strings.has_prefix(th.last_error, "OpenCode can't use broken/one"), th.last_error)
	testing.expect(t, !strings.contains(acp_test_read(log), `"session/prompt"`))
}

// The agent's available_commands_update (sent before the prompt) is the folder's "/" list, and a
// "/review main" prompt reaches the agent as typed.
@(test)
test_acp_available_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("cmds")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	d: Daemon
	acp_test_daemon(&d, "acp:opencode")
	defer acp_test_cleanup(&d)
	delete(d.state.threads[0].cwd)
	d.state.threads[0].cwd = strings.clone(dir)
	acp_test_turn(t, &d, "/review main")
	testing.expect(t, acp_test_pump(&d, nil), "turn finishes")
	testing.expect_value(t, d.state.threads[0].messages[1].text, "/review main")
	testing.expect(t, strings.contains(acp_test_read(log), `"prompt":[{"type":"text","text":"/review main"}]`), "sent as typed")
	sync.guard(&g_cmd_daemon.mu)
	e := cmd_cache_find(&g_cmd_daemon, "acp:opencode", dir)
	testing.expect(t, e != nil && e.from_agent && len(e.items) == 2, "list kept")
	if e != nil && len(e.items) == 2 do testing.expect_value(t, e.items[1].hint, "<target>")
}

@(test)
test_acp_prompt_suggestions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := acp_test_setup("suggestions")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	d: Daemon
	acp_test_daemon(&d, "acp:opencode")
	defer acp_test_cleanup(&d)
	c: Daemon_Client
	peer := ac_connect(&c)
	if !testing.expect(t, peer >= 0) do return
	defer daemon_client_destroy(&c)
	defer ac_disconnect(&c, peer)
	append(&d.clients, Daemon_Client_Conn{fd = peer})
	defer delete(d.clients)

	for scenario in ([]string{"suggest", "withdraw"}) {
		acp_test_turn(t, &d, scenario)
		if !testing.expect(t, acp_test_pump(&d, nil, 10000)) do return
		testing.expect(t, strings.contains(acp_test_read(log), "promptSuggestions"))
		_ = daemon_client_poll(&c)
		if !testing.expect_value(t, len(c.state.threads), 1) do return
		th := &c.state.threads[0]
		testing.expect_value(t, th.suggestion, scenario == "suggest" ? "Run the tests" : "")
		testing.expect_value(t, th.messages[len(th.messages)-1].text, "Ready.")
	}
}

@(test)
test_acp_agent_by_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wd, _ := os.get_working_directory(context.temp_allocator)
	dir := fmt.tprintf("%s/build/acp-by-path-%d", path_clean(wd), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	bin := fmt.tprintf("%s/my-agent%s", dir, ".cmd" when ODIN_OS == .Windows else "")
	_ = os.write_entire_file(bin, transmute([]u8)string("x\n"))
	when ODIN_OS != .Windows do _ = os.chmod(bin, {.Read_User, .Write_User, .Execute_User})
	m := Acp_Agent_Manifest{bins = {bin}}
	testing.expect_value(t, acp_find_agent_bin(&m, nil), bin)
	when ODIN_OS == .Windows {
		back, _ := strings.replace_all(bin, "/", `\`, context.temp_allocator)
		m.bins = {back}
		testing.expect_value(t, acp_find_agent_bin(&m, nil), back)
	}
	m.bins = {"relative/my-agent"}
	testing.expect_value(t, acp_find_agent_bin(&m, nil), "")
}
