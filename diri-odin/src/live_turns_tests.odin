package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:testing"

// Rules in live_turns.odin. Frames are the shapes recorded from Claude Code 2.1.341; whole
// conversations run in scripts/claude_live_turns_e2e.py.

@(private = "file")
Live_Test :: struct {
	d:  Daemon,
	in_r: posix.FD, // what Diri writes to the agent
}

// A Claude chat whose first message has just been launched.
@(private = "file")
live_test_begin :: proc(l: ^Live_Test) -> (th: ^Store_Thread, job: ^Daemon_Job) {
	fds: [2]posix.FD
	posix.pipe(&fds)
	l.in_r = fds[0]
	posix.fcntl(l.in_r, .SETFL, posix.O_NONBLOCK)
	l.d.listen_fd = -1
	store_state_init(&l.d.state)
	append(&l.d.state.threads, Store_Thread{id = strings.clone("t-live"), title = strings.clone("Live"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, running = true})
	th = &l.d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("one"), jid = strings.clone("m-one")})
	append(&th.messages, Store_Message{text = strings.clone(""), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-one.a")})
	append(&l.d.jobs, Daemon_Job{thread_id = strings.clone("t-live"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = 0, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
	job = &l.d.jobs[0]
	live_begin(job, "m-one", model_spec_by_id("claude-opus-5-5"))
	return
}

@(private = "file")
live_test_end :: proc(l: ^Live_Test) {
	if len(l.d.jobs) > 0 {
		if fd := l.d.jobs[0].stdin_fd; fd > 0 do posix.close(posix.FD(fd))
		l.d.jobs[0].stdin_fd = -1
	}
	posix.close(l.in_r)
	for &j in l.d.jobs do daemon_job_destroy(&j)
	delete(l.d.jobs)
	store_state_destroy(&l.d.state)
}

// What was written to the agent since the last call.
@(private = "file")
live_test_written :: proc(l: ^Live_Test) -> string {
	buf := make([]u8, 64 << 10, context.temp_allocator)
	n := posix.read(l.in_r, raw_data(buf), len(buf))
	return string(buf[:max(n, 0)])
}

@(private = "file")
feed :: proc(l: ^Live_Test, lines: ..string) {
	for s in lines do daemon_process_job_line(&l.d, &l.d.jobs[0], s)
}

@(private = "file")
replay :: proc(key: string) -> string {
	return fmt.tprintf(`{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"x"}}]}},"parent_tool_use_id":null,"uuid":"%s","isReplay":true}}`, key)
}

@(private = "file")
says :: proc(text: string) -> string {
	return fmt.tprintf(`{{"type":"stream_event","event":{{"type":"content_block_delta","index":0,"delta":{{"type":"text_delta","text":"%s"}}}},"parent_tool_use_id":null}}`, text)
}

@(private = "file")
AGENT_STARTED :: [?]string{
	`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_a","name":"Agent","input":{"description":"Read the docs","subagent_type":"general-purpose","prompt":"p","run_in_background":true}}]},"parent_tool_use_id":null}`,
	`{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent"}]}`,
	`{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_a","type":"tool_result","content":[{"type":"text","text":"Async agent launched successfully."}]}]},"parent_tool_use_id":null}`,
}
@(private = "file")
AGENT_ENDED :: [?]string{
	`{"type":"system","subtype":"task_notification","task_id":"a1","tool_use_id":"toolu_a","status":"completed","summary":"docs read","usage":{"duration_ms":9000}}`,
	`{"type":"system","subtype":"background_tasks_changed","tasks":[]}`,
}
@(private = "file")
TURN_OVER :: `{"type":"result","subtype":"success","is_error":false,"result":"","session_id":"s-1"}`

@(test)
test_live_claude_idle_with_subagents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")
	th := &d.state.threads[0]
	testing.expect_value(t, live_choose(d, th, spec, "", false), Send_Choice.Queue)

	feed(&l, replay("m-one"))
	started, ended := AGENT_STARTED, AGENT_ENDED
	feed(&l, ..started[:])
	feed(&l, says("Two are on it."), TURN_OVER)
	testing.expect(t, !th.running && d.jobs[0].stdin_fd > 0, "the main turn is over, its process is not")
	live_sync_thread(d, th)
	testing.expect(t, th.background && th.live_ok && thread_working(th))
	testing.expect(t, !thread_enter_waits(th, spec, false), "Enter sends")

	// Plain sends, twice: both go to the same process at once.
	testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil), Send_Choice.Live)
	th = &d.state.threads[0]
	k2 := claude_msg_uuid(th.messages[2].jid)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, `"text":"two"`) && strings.contains(w, k2), w)
	testing.expect(t, !strings.contains(w, "background_tasks") && !strings.contains(w, `"now"`), w)
	testing.expect_value(t, live_choose(d, th, spec, "", false), Send_Choice.Queue) // now it is busy
	testing.expect_value(t, daemon_submit(d, 0, spec, "three", "", nil), Send_Choice.Queue)
	testing.expect_value(t, len(th.messages), 4)

	// The subagent ends before "two" is read and Claude speaks first: above it, as its own message.
	feed(&l, ..ended[:])
	feed(&l, says("The docs are read."), TURN_OVER)
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 5)
	testing.expect_value(t, th.messages[2].text, "The docs are read.")
	testing.expect_value(t, th.messages[3].text, "two")
	testing.expect_value(t, d.jobs[0].live.msgs[2].idx, 4)
	feed(&l, replay(k2), says("Answer two."), TURN_OVER)
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[4].text, "Answer two.")
	testing.expect_value(t, th.messages[1].text, "Two are on it.")
	n := 0
	for s in th.messages[1].steps do if subagent_record_kind(s) == 'R' do n += 1
	testing.expect_value(t, n, 1) // its result sits where it was started
	testing.expect(t, d.jobs[0].stdin_fd <= 0, "nothing left to wait for: it may exit")
}

@(test)
test_live_claude_steer_spares_subagents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")
	started := AGENT_STARTED
	feed(&l, replay("m-one"))
	feed(&l, ..started[:])
	feed(&l, says("Half a "))

	// Text: cut in now. The reply keeps what it had.
	testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil, true), Send_Choice.Live)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, `"priority":"now"`), w)
	k2 := strings.clone(d.state.threads[0].messages[2].jid, context.temp_allocator)
	feed(&l, says("sentence"), `{"type":"result","subtype":"success","is_error":false,"result":"","terminal_reason":"aborted_streaming"}`, replay(k2), says("Two."))
	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[1].text, "Half a sentence")
	testing.expect_value(t, th.messages[3].text, "Two.")
	testing.expect(t, th.running)

	// A command: only that one moves to the background, once it can.
	feed(&l, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_b","name":"Bash","input":{"command":"sleep 60"}}]},"parent_tool_use_id":null}`)
	testing.expect_value(t, daemon_submit(d, 0, spec, "three", "", nil, true), Send_Choice.Live)
	w = live_test_written(&l)
	testing.expect(t, strings.contains(w, `{"subtype":"background_tasks","tool_use_id":"toolu_b"}`) && !strings.contains(w, `"now"`), w)
	feed(&l, `{"type":"system","subtype":"task_started","task_id":"x","tool_use_id":"toolu_sub","owned_by_subagent":true,"is_backgrounded":false}`)
	testing.expect_value(t, live_test_written(&l), "")
	feed(&l, `{"type":"system","subtype":"task_started","task_id":"b","tool_use_id":"toolu_b","is_backgrounded":false}`)
	testing.expect(t, strings.contains(live_test_written(&l), `"tool_use_id":"toolu_b"`))

	// Another effort or model is told to the same process; another provider has to wait for the subagent.
	other := model_spec_by_id("claude-sonnet-4-5")
	testing.expect_value(t, live_choose(d, &d.state.threads[0], other, "", true), Send_Choice.Live)
	testing.expect_value(t, live_choose(d, &d.state.threads[0], model_spec_by_id("gpt-6.2-sol"), "", true), Send_Choice.Queue)
	// An older build's job has no way in. With a subagent running it waits, else it is replaced as before.
	d.jobs[0].live.ready = false
	testing.expect_value(t, live_choose(d, &d.state.threads[0], spec, "", true), Send_Choice.Queue)
	d.jobs[0].live.bg = 0
	ended := AGENT_ENDED
	feed(&l, ended[0])
	testing.expect_value(t, live_choose(d, &d.state.threads[0], spec, "", true), Send_Choice.Restart)
}

// What Claude 2.1.352 sends for a command and a monitor left running, beside a subagent.
@(test)
test_live_claude_names_its_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	feed(&l, replay("m-one"), `{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent","description":"Read the docs","start_time":1797711680000},{"task_id":"b2pp6afq0","run_id":"r","task_type":"local_bash","description":"Build the Mac app","start_time":1797711689983},{"task_id":"b1hvserkn","task_type":"local_bash","description":" Release\nchecks ","start_time":1797711691405},{"task_id":"b3","task_type":"local_bash"}]}`)
	feed(&l, says("Started."), TURN_OVER)
	th := &d.state.threads[0]
	live_sync_thread(d, th)
	testing.expect(t, !th.running && th.background)
	testing.expect(t, !th.only_commands, "a subagent is still at work")
	left := th.commands
	want := [?]Live_Command{{"Build the Mac app", 1797711689}, {"Release checks", 1797711691}, {"", 0}}
	for w in want {
		c, ok := live_command_next(&left)
		testing.expect(t, ok)
		testing.expect_value(t, c, w)
	}
	_, more := live_command_next(&left)
	testing.expect(t, !more)

	// An update of the app keeps them.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"x":1`)
	live_handoff_write(&sb, &d.jobs[0])
	strings.write_byte(&sb, '}')
	v, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
	testing.expect(t, err == nil, strings.to_string(sb))
	back: Daemon_Job
	live_handoff_read(v.(json.Object), &back)
	defer live_destroy(&back.live)
	testing.expect_value(t, back.live.commands, d.jobs[0].live.commands)

	// Never saved, and gone when they end.
	disk := strings.builder_make(context.temp_allocator)
	store_state_write_json(&disk, &d.state, false)
	testing.expect(t, !strings.contains(strings.to_string(disk), "Build the Mac app"))

	// Its subagent done, all that is left are commands: the agent's turn is over, and the apps are told.
	feed(&l, `{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b2pp6afq0","task_type":"local_bash","description":"pnpm dev","start_time":1797711689983}]}`)
	live_sync_thread(d, &d.state.threads[0])
	testing.expect(t, d.state.threads[0].background && d.state.threads[0].only_commands)
	apps := strings.builder_make(context.temp_allocator)
	store_state_write_json(&apps, &d.state, true)
	testing.expect(t, strings.contains(strings.to_string(apps), `"only_commands":true`))
	disk2 := strings.builder_make(context.temp_allocator)
	store_state_write_json(&disk2, &d.state, false)
	testing.expect(t, !strings.contains(strings.to_string(disk2), "only_commands"), "never saved")

	feed(&l, `{"type":"system","subtype":"background_tasks_changed","tasks":[]}`)
	live_sync_thread(d, &d.state.threads[0])
	testing.expect_value(t, d.state.threads[0].commands, "")
	testing.expect(t, !d.state.threads[0].only_commands)
}

// Resumed after a Stop, Claude first reports on the subagents that were stopped.
@(test)
test_live_claude_resume_after_stop :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	feed(&l, `{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":"","origin":{"kind":"task-notification"}}`)
	th := &l.d.state.threads[0]
	testing.expect(t, th.running && l.d.jobs[0].stdin_fd > 0, "its message has not been read yet")
	feed(&l, replay("m-one"), says("Hello."), TURN_OVER)
	testing.expect_value(t, th.messages[1].text, "Hello.")
	testing.expect(t, l.d.jobs[0].stdin_fd <= 0)
}

// What fills the context is asked as the reply ends, before stdin closes, and read from the answer.
@(test)
test_live_claude_context_breakdown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	th, job := live_test_begin(&l)
	defer live_test_end(&l)
	job.live.auto_compact = 200_000
	feed(&l, `{"type":"system","subtype":"init","session_id":"s1"}`, replay("m-one"),
		`{"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":2,"cache_creation_input_tokens":4138,"cache_read_input_tokens":27816,"output_tokens":8}},"parent_tool_use_id":null}`)
	testing.expect_value(t, th.ctx_used_tokens, i64(31964))
	_ = live_test_written(&l)

	// Opened while it works.
	v, _ := json.parse_string(`{"op":"context_ask","thread_id":"t-live"}`, allocator = context.temp_allocator)
	ctx_daemon_handle_ask(&l.d, v.(json.Object))
	testing.expect(t, strings.contains(live_test_written(&l), `"subtype":"get_context_usage","detail":"summary"`))

	feed(&l, `{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"s1","modelUsage":{"claude-opus-5-5":{"contextWindow":1000000}}}`)
	testing.expect(t, strings.contains(live_test_written(&l), `"subtype":"get_context_usage"`), "asked as the reply ends")
	testing.expect(t, job.stdin_fd <= 0, "and its stdin is closed as before")
	testing.expect_value(t, th.ctx_window_tokens, i64(1_000_000)) // all that is known until the answer

	feed(&l, fmt.tprintf(`{{"type":"control_response","response":{{"subtype":"success","request_id":"diri-context-9","response":%s}}}}`, CTX_TEST_ANSWER))
	testing.expect_value(t, th.ctx_used_tokens, i64(31956))
	testing.expect_value(t, th.ctx_window_tokens, i64(200_000))
	b, ok := ctx_breakdown_read(th.ctx_parts)
	testing.expect(t, ok)
	testing.expect_value(t, b.asked, i64(200_000))
	testing.expect(t, !strings.contains(th.messages[1].text, "categories"), "it is not reply text")

	// The next result's whole-model window doesn't undo it.
	daemon_usage_on_line(&l.d, th, .Claude, `{"type":"result","modelUsage":{"claude-opus-5-5":{"contextWindow":1000000}}}`)
	testing.expect_value(t, th.ctx_window_tokens, i64(200_000))

	// Another model: its numbers are not known yet.
	daemon_usage_on_line(&l.d, th, .Claude, `{"type":"assistant","message":{"model":"claude-haiku-5-5","usage":{"input_tokens":50}},"parent_tool_use_id":null}`)
	testing.expect_value(t, th.ctx_parts, "")
	testing.expect_value(t, th.ctx_window_tokens, i64(0))

	// A Claude Code without the request says so; the meter goes on as before.
	feed(&l, `{"type":"control_response","response":{"subtype":"error","request_id":"diri-context-10","error":"Unsupported control request subtype: get_context_usage"}}`)
	testing.expect_value(t, th.ctx_parts, "")
	testing.expect_value(t, th.ctx_used_tokens, i64(50))
	testing.expect_value(t, th.last_error, "")
}

@(test)
test_live_handoff_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, job := live_test_begin(&l)
	defer live_test_end(&l)
	started := AGENT_STARTED
	feed(&l, replay("m-one"))
	feed(&l, ..started[:])
	feed(&l, TURN_OVER)
	_ = daemon_submit(&l.d, 0, model_spec_by_id("claude-opus-5-5"), "two \"quoted\"", "", nil)
	job = &l.d.jobs[0]
	job.live.msgs[1].no_resend = true
	job.live.msgs[1].by = strings.clone("t-other")
	job.live.modes = {.Fast} // claude_modes.odin
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"x":1`)
	live_handoff_write(&sb, job)
	strings.write_byte(&sb, '}')
	v, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
	testing.expect(t, err == nil, strings.to_string(sb))
	back: Daemon_Job
	live_handoff_read(v.(json.Object), &back)
	defer live_destroy(&back.live)
	testing.expect_value(t, len(back.live.msgs), 2)
	testing.expect(t, back.live.msgs[0].taken && !back.live.msgs[1].taken && back.live.msgs[1].no_resend)
	testing.expect_value(t, back.live.msgs[1].key, job.live.msgs[1].key)
	testing.expect_value(t, back.live.msgs[1].by, "t-other")
	testing.expect_value(t, back.live.msgs[1].idx, 3)
	testing.expect_value(t, back.live.modes, Claude_Modes{.Fast})
	testing.expect(t, back.live.ready && back.live.fresh && !back.live.idle && back.live.bg == 1 && back.live.way == .Claude_Stdin)
	// A job written by an older build: it ends with its turn, and is never mistaken for an idle one.
	old: Daemon_Job
	live_handoff_read((json.Object)(nil), &old)
	testing.expect(t, live_main_busy(&old) && old.live.way == .None)
}

// The same chat with another agent, its first message sent and being answered.
@(private = "file")
live_test_begin_as :: proc(l: ^Live_Test, model: string) -> ^Daemon_Job {
	_, job := live_test_begin(l)
	spec := model_spec_by_id(model)
	delete(l.d.state.threads[0].model_id)
	delete(job.model_id)
	l.d.state.threads[0].model_id = strings.clone(model)
	job.provider = spec.provider
	job.model_id = strings.clone(model)
	job.live.way = steer_way(spec.provider, model, false)
	job.live.ready = true
	job.live.msgs[0].taken = true
	return job
}

@(test)
test_live_codex_subagents_and_late_steer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	job := live_test_begin_as(&l, "gpt-6.2-sol")
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("gpt-6.2-sol")
	job.codex = new(Codex_Run)
	job.codex.phase, job.codex.thread_id, job.codex.next_id, job.codex.thought_step, job.codex.turn_open = .Turn, strings.clone("main"), 10, -1, true

	started :: proc(thread, turn: string) -> string {
		return fmt.tprintf(`{{"method":"turn/started","params":{{"threadId":"%s","turn":{{"id":"%s"}}}}}}`, thread, turn)
	}
	ended :: proc(thread, turn: string) -> string {
		return fmt.tprintf(`{{"method":"turn/completed","params":{{"threadId":"%s","turn":{{"id":"%s","status":"completed"}}}}}}`, thread, turn)
	}
	text :: proc(s: string) -> string {
		return fmt.tprintf(`{{"method":"item/agentMessage/delta","params":{{"threadId":"main","itemId":"i-%s","delta":"%s"}}}}`, s, s)
	}
	READ :: `{"method":"item/started","params":{"threadId":"main","item":{"type":"userMessage","id":"u"}}}`

	feed(&l, started("main", "t1"), READ, started("kid", "k1"), text("One."), ended("main", "t1"))
	testing.expect(t, !d.state.threads[0].running && d.jobs[0].stdin_fd > 0, "its subagent runs on")
	_ = live_test_written(&l)

	// Idle: a new turn in the same process.
	testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil), Send_Choice.Live)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, `"turn/start"`) && strings.contains(w, `"text":"two"`), w)
	testing.expect_value(t, daemon_submit(d, 0, spec, "later", "", nil), Send_Choice.Queue)
	feed(&l, started("main", "t2"), READ, text("Two."))

	// Busy: steered into the turn. This one comes too late, so it starts the next turn instead.
	testing.expect_value(t, daemon_submit(d, 0, spec, "three", "", nil, true), Send_Choice.Live)
	w = live_test_written(&l)
	testing.expect(t, strings.contains(w, `"turn/steer"`) && strings.contains(w, `"expectedTurnId":"t2"`), w)
	id := d.jobs[0].codex.steer_ids[0]
	feed(&l, ended("main", "t2"), fmt.tprintf(`{{"id":%d,"error":{{"code":-32600,"message":"no active turn to steer"}}}}`, id))
	testing.expect(t, d.jobs[0].stdin_fd > 0, "a message is still unread")
	d.jobs[0].pid = 1 << 30 // no such process: the tick only looks at jobs that have one
	codex_server_job_tick(d, &d.jobs[0])
	d.jobs[0].pid = 0
	w = live_test_written(&l)
	testing.expect(t, strings.contains(w, `"turn/start"`) && strings.contains(w, `"text":"three"`), w)
	feed(&l, started("main", "t3"), READ, text("Three."), ended("kid", "k1"), ended("main", "t3"))
	th := &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 6)
	testing.expect_value(t, th.messages[1].text, "One.")
	testing.expect_value(t, th.messages[3].text, "Two.")
	testing.expect_value(t, th.messages[5].text, "Three.")
	testing.expect(t, d.jobs[0].stdin_fd <= 0, "nothing left: it exits")
}

@(test)
test_live_acp_second_prompt :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	says_as :: proc(msg, s: string) -> string {
		return fmt.tprintf(`{{"method":"session/update","params":{{"sessionId":"s","update":{{"sessionUpdate":"agent_message_chunk","messageId":"%s","content":{{"type":"text","text":"%s"}}}}}}}}`, msg, s)
	}
	tool :: proc(id, title, kind, status: string) -> string {
		return fmt.tprintf(`{{"method":"session/update","params":{{"sessionId":"s","update":{{"sessionUpdate":"tool_call","toolCallId":"%s","title":"%s","kind":"%s","status":"%s"}}}}}}`, id, title, kind, status)
	}
	begin :: proc(l: ^Live_Test, model: string) -> ^Daemon_Job {
		job := live_test_begin_as(l, model)
		job.acp = new(Acp_Run)
		r := job.acp
		r.phase, r.session_id, r.next_id, r.thought_step, r.provider = Acp_Prompt{id = 9}, strings.clone("s"), 10, -1, job.provider
		return job
	}

	{ // Antigravity keeps the turn's request open while its subagent runs: silence means idle.
		l: Live_Test
		job := begin(&l, "gemini-3.1-pro-high")
		defer live_test_end(&l)
		d := &l.d
		spec := model_spec_by_id("gemini-3.1-pro-high")
		feed(&l, tool("a", "invoke_subagent", "other", "completed"), says_as("1", "On it."))
		testing.expect(t, d.state.threads[0].running)
		job = &d.jobs[0]
		testing.expect(t, acp_may_have_subagents(job))
		job.pid = 1 << 30
		acp_job_tick(d, job)
		testing.expect(t, d.state.threads[0].running, "a short pause is not the end")
		turn := &job.acp.phase.(Acp_Prompt)
		turn.quiet_ms -= LIVE_QUIET_MS + 1
		acp_job_tick(d, job)
		job.pid = 0
		testing.expect(t, !d.state.threads[0].running && job.stdin_fd > 0)
		testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil), Send_Choice.Live)
		w := live_test_written(&l)
		testing.expect(t, strings.contains(w, `"session/prompt"`) && strings.contains(w, `"text":"two"`), w)
		feed(&l, says_as("2", "Two."))
		th := &d.state.threads[0]
		testing.expect_value(t, th.messages[1].text, "On it.")
		testing.expect_value(t, th.messages[3].text, "Two.")
	}
	// agy 1.6 as recorded: a command in the background stays in_progress and holds the request open.
	command :: proc(update, status, output: string) -> string {
		return fmt.tprintf(`{{"method":"session/update","params":{{"sessionId":"s","update":{{"sessionUpdate":"%s","toolCallId":"bg","title":"tail -n 15","kind":"execute","status":"%s","rawInput":{{"CommandLine":"tail -n 15"}},"rawOutput":"%s"}}}}}}`, update, status, output)
	}
	USAGE :: `{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":20517,"size":1048576}}}`
	quiet_tick :: proc(d: ^Daemon) { // LIVE_QUIET_MS of silence
		job := &d.jobs[0]
		if p, on := &job.acp.phase.(Acp_Prompt); on && p.quiet_ms > 0 do p.quiet_ms -= LIVE_QUIET_MS + 1
		job.pid = 1 << 30
		acp_job_tick(d, job)
		job.pid = 0
	}
	{ // A command that never ends does not hold the reply, or what waits for it.
		l: Live_Test
		_ = begin(&l, "gemini-3.1-pro-high")
		defer live_test_end(&l)
		d := &l.d
		spec := model_spec_by_id("gemini-3.1-pro-high")
		append(&d.state.threads[0].queued, Queued_Message{prompt = strings.clone("waiting")})
		feed(&l, says_as("1", "Looking."), USAGE, command("tool_call", "in_progress", ""))
		quiet_tick(d)
		testing.expect(t, d.state.threads[0].running, "a command in the foreground is the turn")
		feed(&l, says_as("2", "The table."))
		quiet_tick(d)
		testing.expect(t, d.state.threads[0].running, "the response is not complete: a tool call may follow")
		feed(&l, USAGE, command("tool_call_update", "in_progress", "a line"))
		quiet_tick(d)
		th := &d.state.threads[0]
		testing.expect(t, !th.running && d.jobs[0].stdin_fd > 0, "reply over, command runs on")
		testing.expect(t, d.jobs[0].live.drain, "what waited goes out")
		queued_message_destroy(&th.queued[0])
		clear(&th.queued)

		testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil), Send_Choice.Live)
		w := live_test_written(&l)
		testing.expect(t, strings.contains(w, `"session/prompt"`) && strings.contains(w, `"text":"two"`), w)
		feed(&l, says_as("3", "Two."), USAGE)
		quiet_tick(d)
		th = &d.state.threads[0]
		testing.expect(t, !th.running, "the next reply ends too")

		// It ends at last: its row is settled where it is, and both replies stay as they were.
		feed(&l, command("tool_call_update", "completed", "done"))
		th = &d.state.threads[0]
		testing.expect(t, !th.running)
		testing.expect_value(t, len(th.messages), 4)
		testing.expect_value(t, th.messages[1].text, "The table.")
		testing.expect_value(t, th.messages[3].text, "Two.")
		testing.expect_value(t, len(th.messages[3].steps), 0)
		running := 0
		for m in th.messages[1].step_meta do if m.status == .Running do running += 1
		testing.expect_value(t, running, 0)

		// What the agent says about it is a message of its own.
		feed(&l, says_as("4", "It finished."))
		th = &d.state.threads[0]
		testing.expect_value(t, len(th.messages), 5)
		testing.expect_value(t, th.messages[3].text, "Two.")
		testing.expect_value(t, th.messages[4].text, "It finished.")
	}
	{ // OpenCode reads the second prompt at its next step; the running step stays in the first reply.
		l: Live_Test
		_ = begin(&l, "acp:opencode")
		defer live_test_end(&l)
		d := &l.d
		spec := model_spec_by_id("acp:opencode")
		feed(&l, says_as("1", "One"))
		testing.expect_value(t, daemon_submit(d, 0, spec, "two", "", nil, true), Send_Choice.Live)
		feed(&l, says_as("1", " more"))
		testing.expect_value(t, d.state.threads[0].messages[1].text, "One more")
		feed(&l, says_as("2", "Two."))
		testing.expect_value(t, d.state.threads[0].messages[3].text, "Two.")
	}
	{ // An agent nobody has checked: it waits while a tool that may be a subagent runs.
		l: Live_Test
		_ = begin(&l, "acp:goose")
		defer live_test_end(&l)
		d := &l.d
		spec := model_spec_by_id("acp:goose")
		feed(&l, tool("a", "delegate", "other", "in_progress"))
		testing.expect_value(t, live_choose(d, &d.state.threads[0], spec, "", true), Send_Choice.Queue)
	}
}

// The composer says what Enter does.
@(test)
test_live_composer_truth :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	opus := model_spec_by_id("claude-opus-5-5")
	th := Store_Thread{model_id = "claude-opus-5-5", steer_ok = true, live_from = -1}
	testing.expect_value(t, thread_composer(app, &th, opus), Composer_Send{})
	th.background, th.live_ok = true, true // only subagents left
	c := thread_composer(app, &th, opus)
	testing.expect(t, !c.busy && c.stop, "an empty draft can stop them")
	app.composer_field.len = 3
	c = thread_composer(app, &th, opus)
	testing.expect(t, !c.busy && !c.stop, "a draft is sent")
	th.live_ok = false // no way into this process
	testing.expect(t, thread_composer(app, &th, opus).busy)
	th.background, th.running, th.live_ok = false, true, true
	c = thread_composer(app, &th, opus)
	testing.expect(t, c.busy && c.stop && !c.no_steer)
	th.live_ok, th.steer_ok = false, false // a steer would end a subagent, so it waits
	c = thread_composer(app, &th, opus)
	testing.expect(t, c.no_steer)
}

// PNGs: odin test ... -define:LIVE_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_live_composer_png
LIVE_PNG_OUT :: #config(LIVE_PNG_OUT, "")

@(test)
test_live_composer_png :: proc(t: ^testing.T) {
	when LIVE_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	W, H :: f32(720), f32(870)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(LIVE_PNG_OUT)
	app := &g_app
	spec := model_spec_by_id("claude-opus-5-5")
	Shot :: struct {label, draft: string, th: Store_Thread}
	shots := [?]Shot{
		{"Idle", "", {}},
		{"Only subagents running", "", {background = true, live_ok = true}},
		{"Only subagents running, with a draft", "and check the tests too", {background = true, live_ok = true}},
		{"Main agent working, with a draft", "and check the tests too", {running = true, live_ok = true}},
	}
	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		y: f32 = 14
		for &s in shots {
			s.th.model_id, s.th.live_from = "claude-opus-5-5", -1
			s.th.steer_ok = s.th.live_ok || !s.th.running
			field_clear(&app.composer_field)
			_ = field_append_text(&app.composer_field, s.draft, true)
			app.client.has_state = true
			draw_text(&dl, s.label, 20, y, 11.5, th.text_muted, .Regular)
			y += 18
			r := Rect{20, y, W - 40, 72}
			c := thread_composer(app, &s.th, spec)
			ph := c.busy ? tr(.EN, .Followup_Placeholder) : tr(.EN, .Reply_Placeholder)
			ime: [4]f32
			_, _, _, _ = draw_ff_input_message(&dl, r, &app.composer_field, ph, "Claude Opus 5.5", spec.logo_id, c.stop, false, false, 1, &th, .Default, -1, -1, true, &ime, nil, nil, &app.voice, &app.composer_voice_hit)
			y += 72 + 16
		}
		field_clear(&app.composer_field)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/composer-%s.png", LIVE_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}
}

// The reply Claude writes by itself after its stdin was closed (background work done, nothing
// asked). Its words arrive more than LIVE_CLOSE_GRACE_MS after the close: they stay one reply, and
// the grace only ends a turn that has gone quiet.
@(private = "file")
SPLIT_REPLY :: [?]string{
	"Things we already have that match or beat the", "irs: answering appro", "vals and questions, dict",
	"ation, a terminal with a", " key bar, and fast sc", "rolling.", " That app need", "ed a Rust text",
	" layout to get there", "; we got", " there in", " Swift.\\n\\nI'd build", " ", "2 and 4 now,",
	" because they", " need n", "othing new out", "side the app", ".",
}

@(private = "file")
live_test_speaks_after_close :: proc(l: ^Live_Test) {
	d := &l.d
	feed(l, replay("m-one"))
	started, ended := AGENT_STARTED, AGENT_ENDED
	feed(l, ..started[:])
	feed(l, says("Two are on it."), TURN_OVER)
	feed(l, ..ended[:])
	job := &d.jobs[0]
	live_tick(d, job)
	job.live.idle_ms -= LIVE_IDLE_CLOSE_MS + 1 // it said nothing about the finished work in time
	live_tick(d, job)
	for s in SPLIT_REPLY {
		feed(l, says(s))
		live_tick(d, &d.jobs[0])
		if d.jobs[0].live.closed_ms > 0 do d.jobs[0].live.closed_ms -= LIVE_CLOSE_GRACE_MS + 1 // the next words come later than the grace
	}
}

SPLIT_REPLY_TEXT :: "Things we already have that match or beat theirs: answering approvals and questions, dictation, a terminal with a key bar, and fast scrolling. That app needed a Rust text layout to get there; we got there in Swift.\n\nI'd build 2 and 4 now, because they need nothing new outside the app."

@(test)
test_live_claude_speaks_after_stdin_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	live_test_speaks_after_close(&l)
	th := &d.state.threads[0]
	testing.expect(t, d.jobs[0].stdin_fd <= 0, "its stdin was closed before it spoke")
	testing.expect_value(t, len(th.messages), 3)
	testing.expect_value(t, th.messages[2].text, SPLIT_REPLY_TEXT)
	testing.expect(t, th.running, "still speaking")

	// The turn is over and the process lingers: the grace still ends it.
	feed(&l, TURN_OVER)
	th = &d.state.threads[0]
	live_tick(d, &d.jobs[0])
	testing.expect(t, th.running, "within the grace")
	d.jobs[0].live.closed_ms -= LIVE_CLOSE_GRACE_MS + 1
	live_tick(d, &d.jobs[0])
	testing.expect(t, !th.running, "settled after the grace")
	testing.expect_value(t, len(th.messages), 3)
}

// After stdin closed, a wakeup turn that runs long foreground tools (> LIVE_CLOSE_GRACE_MS of
// silence) stays one message until `result` arrives, instead of fracturing into empty stubs.
@(test)
test_live_claude_long_tool_after_stdin_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	feed(&l, replay("m-one"))
	started, ended := AGENT_STARTED, AGENT_ENDED
	feed(&l, ..started[:])
	feed(&l, says("Watching the build."), TURN_OVER)
	feed(&l, ..ended[:])
	live_tick(d, &d.jobs[0])
	d.jobs[0].live.idle_ms -= LIVE_IDLE_CLOSE_MS + 1
	live_tick(d, &d.jobs[0])
	testing.expect(t, d.jobs[0].stdin_fd <= 0, "stdin closed while idle")

	// Wakeup turn runs two foreground tools with long silence between stdout lines.
	feed(&l, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"bash build.sh"}}]},"parent_tool_use_id":null}`)
	live_tick(d, &d.jobs[0])
	testing.expect(t, !d.jobs[0].live.turn_ended && d.jobs[0].live.closed_ms == 0, "grace must not arm mid-turn")
	d.jobs[0].live.closed_ms = live_now_ms() - LIVE_CLOSE_GRACE_MS - 10_000
	live_tick(d, &d.jobs[0])
	th := &d.state.threads[0]
	testing.expect(t, th.running && !d.jobs[0].live.idle, "long tool did not settle mid-turn")
	testing.expect_value(t, len(th.messages), 3)

	feed(&l,
		`{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":[{"type":"text","text":"ok"}]}]},"parent_tool_use_id":null}`,
		`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_2","name":"Bash","input":{"command":"node check.js"}}]},"parent_tool_use_id":null}`,
	)
	live_tick(d, &d.jobs[0])
	testing.expect_value(t, len(d.state.threads[0].messages), 3)

	feed(&l,
		`{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_2","type":"tool_result","content":[{"type":"text","text":"ok"}]}]},"parent_tool_use_id":null}`,
		says("Fixed and pushed."),
	)
	testing.expect_value(t, len(d.state.threads[0].messages), 3)
	testing.expect_value(t, d.state.threads[0].messages[2].text, "Fixed and pushed.")

	// Launching another background task during this after-close turn settles right on TURN_OVER.
	feed(&l, `{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b2","task_type":"local_bash"}]}`, TURN_OVER)
	th = &d.state.threads[0]
	testing.expect(t, !th.running && d.jobs[0].live.idle, "settled immediately when background work continues")
	testing.expect_value(t, len(th.messages), 3)
	testing.expect_value(t, th.messages[2].text, "Fixed and pushed.")

	// If a turn ends with l.bg == 0 (grace armed) and another wakeup speaks before the grace
	// expires, the previous reply settles cleanly before opening the new one.
	feed(&l, `{"type":"system","subtype":"background_tasks_changed","tasks":[]}`, says("First."), TURN_OVER)
	testing.expect(t, d.jobs[0].live.turn_ended && d.state.threads[0].running)
	feed(&l, says("Second."))
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 5)
	testing.expect_value(t, th.messages[3].text, "First.")
	testing.expect_value(t, th.messages[4].text, "Second.")
	testing.expect(t, !d.jobs[0].live.turn_ended && th.running)
}

// odin test ... -define:LIVE_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_live_claude_split_reply_png
@(test)
test_live_claude_split_reply_png :: proc(t: ^testing.T) {
	when LIVE_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	live_test_speaks_after_close(&l)
	W, H :: f32(620), f32(900)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(LIVE_PNG_OUT)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
	th := theme_build(.Neutral, true, false)
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
	sm := size_metrics(.Default)
	y: f32 = 20
	for m, i in l.d.state.threads[0].messages {
		if m.from_user || len(m.text) == 0 do continue
		live := i == len(l.d.state.threads[0].messages) - 1
		y += words_layout_or_draw_metal(&dl, m.text, live, 24, y, W - 48, sm, &th, false, "", "", -1, -1, true) + 8 + 22 // the gap between two replies
	}
	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/split-reply.png", LIVE_PNG_OUT)
	testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
}

// Visual check: a multi-message same-author run shows one logo at the top and one hover action row
// at the bottom (even when hovering an earlier reply in the run).
// odin test ... -define:LIVE_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_reply_run_actions_png
@(test)
test_reply_run_actions_png :: proc(t: ^testing.T) {
	when LIVE_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	W, H :: f32(700), f32(520)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(LIVE_PNG_OUT)

	now := diri_now_unix()
	th_data := Store_Thread{id = "t-run-shot", model_id = "claude-opus-5-5"}
	defer {
		for &m in th_data.messages do delete(m.steps)
		delete(th_data.messages)
	}
	s1 := make([dynamic]string); append(&s1, "Read App.swift", "Run swift test", "Run git push")
	s2 := make([dynamic]string); append(&s2, "Run gh pr checks", "Read review.md", "Run git commit")
	s3 := make([dynamic]string); append(&s3, "Run gh pr checks", "Run swift test", "Run git push")
	append(&th_data.messages,
		Store_Message{from_user = true, model_id = "claude-opus-5-5", text = "Fix the review findings and wait for CI."},
		Store_Message{model_id = "claude-opus-5-5", text = "Pushed. The notes agent is still running.", steps = s1, started_at = now - 600, worked_secs = 23},
		Store_Message{model_id = "claude-opus-5-5", text = "I'll report back once the reviewer has scored the new commit.", steps = s2, started_at = now - 300, worked_secs = 1057},
		Store_Message{model_id = "claude-opus-5-5", text = "I've fixed the second round's 3 findings, pushed them as `22e4f3f`, and asked for another re-review.", steps = s3, started_at = now - 60, worked_secs = 98},
	)

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
	th := theme_build(.Neutral, false, false)
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
	sm := size_metrics(.Default)
	col_x, col_w, inset := f32(54), W - 88, f32(0)
	rx, rw := col_x + inset, col_w - inset
	vp := Rect{0, 0, W, H}
	// Hover over the middle assistant message (mi == 2) — actions should appear ONLY once at the bottom of the run (mi == 3).
	mx, my := rx + 80, f32(215)
	g_msg_act.hov_mi = 3
	g_msg_act.alpha = 1
	msg_actions_begin()
	cy: f32 = 24
	run_y_start: f32 = 0
	in_run := false
	for &m, mi in th_data.messages {
		msg_y_start := cy
		if m.from_user {
			in_run = false
			_, bh, lh, used_w := chat_user_block_h(&m, col_w, sm.body_pt)
			bw, dx := user_bubble_fit(used_w, 14, USER_BUBBLE_R, user_bubble_max_w(col_w))
			br := Rect{col_x + col_w - bw, cy, bw, bh}
			draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
			_, _ = user_text_layout(&dl, m.text, br.x + dx, br.y + 9, max(60, user_bubble_max_w(col_w) - 28), sm.body_pt, lh, th.text, &th)
			cy += bh + USER_TURN_GAP
			continue
		}
		r_head := reply_head_kind(th_data.messages[:], mi, th_data.model_id)
		r_ends := reply_run_ends(th_data.messages[:], mi, th_data.id, th_data.model_id, -1)
		if !in_run || r_head != .Continue {
			run_y_start = msg_y_start
			in_run = true
		}
		mspec := model_spec_by_id(m.model_id)
		cy = draw_reply_head(&dl, r_head, cy, col_x, col_w, mspec.label, .EN, &th)
		if r_head != .Continue do draw_reply_logo(&dl, mspec, msg_timestamp(th_data.messages[:], mi), rx, cy, &th, true)
		cy += reply_content_pad(&m, len(m.steps) > 0)
		if len(m.steps) > 0 {
			wa := Work_Log_Args{worked_secs = m.worked_secs, still = true}
			sh, _, _ := measure_work_log(m.steps[:], nil, rw, wa, .Default, nil)
			_ = draw_work_log(&dl, Rect{rx, cy, rw, sh}, m.steps[:], nil, wa, nil, 0, 0, &th, .Default, -1, -1, true)
			cy += sh + 10.0
		}
		if len(m.text) > 0 {
			cy += words_layout_or_draw_metal(&dl, m.text, false, rx, cy, rw, sm, &th, false, "", "", -1, -1, true) + 8.0
		}
		cy += reply_meta_h(!r_ends)
		if r_ends {
			msg_actions_assistant_row(&dl, &g_app, &th_data, mi, Rect{rx, run_y_start, rw, cy - run_y_start}, cy - REPLY_META_H, rx, rw, vp, &th, mx, my, false)
		}
	}
	// Exactly one action bar (Copy + the time = 2 hits), all belonging to mi == 3.
	testing.expect_value(t, g_msg_act.hit_count, 2)
	for i in 0 ..< g_msg_act.hit_count do testing.expect_value(t, g_msg_act.hits[i].mi, 3)
	bg := th.surfaces[0]
	bg[3] = 1
	path := fmt.tprintf("%s/reply-run-actions.png", LIVE_PNG_OUT)
	testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
}

@(test)
test_steered_away_reply_is_hidden :: proc(t: ^testing.T) {
	m := Store_Message{text = STEERED_TEXT}
	testing.expect(t, reply_steered_away(&m, false, "t-steer", 1), "a steered reply with nothing in it is not drawn")
	testing.expect(t, !reply_steered_away(&m, true, "t-steer", 1), "a live reply is always drawn")
	m.from_user = true
	testing.expect(t, !reply_steered_away(&m, false, "t-steer", 1), "a person's message is always drawn")
	m.from_user = false
	append(&m.steps, "Read main.odin")
	defer delete(m.steps)
	testing.expect(t, !reply_steered_away(&m, false, "t-steer", 1), "work done before the steer stays visible")
	w := Store_Message{text = "Half an answer"}
	testing.expect(t, !reply_steered_away(&w, false, "t-steer", 1), "words written before the steer stay visible")

	// A tagged agent's block, replaced by a second tag before it said anything.
	b := Store_Message{text = STEERED_TEXT, mention = {is_cross_agent = true, child_thread_id = "t-child"}}
	testing.expect(t, reply_steered_away(&b, false, "t-steer", 1), "a replaced block with nothing in it is not drawn")
	b.mention.pending = true
	testing.expect(t, !reply_steered_away(&b, false, "t-steer", 1), "a block still typing is drawn")

	// The hidden reply doesn't head the next one: after it, the same agent starts fresh.
	msgs := [?]Store_Message{
		{from_user = true, text = "do X"},
		{text = STEERED_TEXT, model_id = "claude-opus-5-5"},
		{text = "done", model_id = "codex"},
	}
	testing.expect_value(t, reply_head_kind(msgs[:], 2, "claude-opus-5-5"), Reply_Head.First)
}

// A child whose agent ends its turn while its subagents run on: the parent's chat gets the reply
// when the turn ends, not when the process does, and once only.
@(test)
test_live_child_reply_reaches_parent_at_turn_end :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone("t-parent"), title = strings.clone("Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	d.state.threads[0].parent_id = strings.clone("t-parent")
	d.state.threads[0].turn_by = strings.clone("t-parent") // the parent's agent opened it

	feed(&l, replay("m-one"))
	started, ended := AGENT_STARTED, AGENT_ENDED
	feed(&l, ..started[:])
	feed(&l, says("Found it."), TURN_OVER)
	th := &d.state.threads[store_find_thread(&d.state, "t-live")]
	testing.expect(t, !th.running && d.jobs[0].stdin_fd > 0, "the main turn is over, its process is not")
	p := &d.state.threads[store_find_thread(&d.state, "t-parent")]
	testing.expect_value(t, len(p.messages), 1)
	if len(p.messages) == 1 {
		testing.expect_value(t, p.messages[0].text, "Found it.")
		testing.expect(t, p.messages[0].mention.relay, "the parent's agent gets it with its next turn")
		testing.expect(t, group_agent_only(&p.messages[0]), "it wasn't tagged: not drawn in the person's chat")
		testing.expect(t, reply_steered_away(&p.messages[0], false, "t-parent", 0), "the chat skips it")
		testing.expect_value(t, p.messages[0].mention.child_thread_id, "t-live")
	}

	// The process ends later: nothing more is posted.
	feed(&l, ..ended[:])
	d.jobs[0].live.idle = true
	_ = live_finish(d, &d.jobs[0])
	p = &d.state.threads[store_find_thread(&d.state, "t-parent")]
	testing.expect_value(t, len(p.messages), 1)
}

// A reply posted in this chat by a session its agent started.
@(private = "file")
post_relay :: proc(d: ^Daemon, text: string) {
	th := &d.state.threads[store_find_thread(&d.state, "t-live")]
	append(&th.messages, Store_Message{text = strings.clone(text), model_id = strings.clone("gpt-6.2-astra"), mention = Message_Mention_Info{
		is_cross_agent = true, relay = true, child_thread_id = strings.clone("t-kid"), parent_thread_id = strings.clone("t-live"),
	}})
	th.relay_check = true
}

// The agent is mid-turn when a reply arrives: nothing interrupts it. Its turn ends (subagents run
// on, so the process stays): the reply goes in as the next message, with no message in the
// person's name, and the agent's answer follows the reply in the chat.
@(test)
test_relay_waits_for_the_turn_then_goes_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone("t-kid"), title = strings.clone("Check the tests"), parent_id = strings.clone("t-live"), group_idx = -1})
	feed(&l, replay("m-one"))
	started := AGENT_STARTED
	feed(&l, ..started[:])

	post_relay(d, "All 12 pass.")
	daemon_relay_pump(d)
	testing.expect_value(t, live_test_written(&l), "")

	feed(&l, says("Started the check."), TURN_OVER)
	daemon_relay_pump(d)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "All 12 pass.") && strings.contains(w, `\"Check the tests\" (Diri session t-kid) finished`), w)
	th := &d.state.threads[store_find_thread(&d.state, "t-live")]
	testing.expect_value(t, len(th.messages), 4) // one, the first answer, the reply, the answer to come
	for &m in th.messages[1:] do testing.expect(t, !m.from_user, "nothing in the person's name")
	testing.expect(t, !th.messages[2].mention.relay, "the agent has it")
	testing.expect(t, th.running, "its turn is on")
	testing.expectf(t, strings.has_suffix(th.messages[3].jid, ".a") && th.messages[2].jid == th.messages[3].jid[:len(th.messages[3].jid) - 2], "the turn answers the reply: %s %s", th.messages[2].jid, th.messages[3].jid)
	k := claude_msg_uuid(th.messages[2].jid)
	testing.expect(t, strings.contains(w, k), "the agent's echo finds the turn")

	// Once only.
	th.relay_check = true
	daemon_relay_pump(d)
	testing.expect_value(t, live_test_written(&l), "")
}

// Stop holds replies until the person writes; that message carries them in front of it.
@(test)
test_relay_held_after_stop :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")
	feed(&l, replay("m-one"))
	started := AGENT_STARTED
	feed(&l, ..started[:])
	feed(&l, says("On it."), TURN_OVER)
	d.state.threads[0].relay_held = true // what Stop leaves (daemon_stop_thread)
	_ = live_test_written(&l) // what fills the context is asked as a reply ends (context_usage.odin)

	post_relay(d, "Done: 3 files.")
	daemon_relay_pump(d)
	testing.expect_value(t, live_test_written(&l), "")
	testing.expect(t, d.state.threads[0].messages[len(d.state.threads[0].messages) - 1].mention.relay, "still owed")

	testing.expect_value(t, daemon_submit(d, 0, spec, "what did it find?", "", nil), Send_Choice.Live)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "Done: 3 files.") && strings.contains(w, "what did it find?"), w)
	th := &d.state.threads[0]
	testing.expect(t, !th.relay_held, "the person spoke")
	testing.expect_value(t, th.messages[len(th.messages) - 2].text, "what did it find?") // the chat shows only what they typed
	testing.expect_value(t, group_relay_due(th), -1)
}

// The person's queued message goes before a reply turn.
@(test)
test_relay_after_the_persons_queue :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	feed(&l, replay("m-one"), says("Hi."), TURN_OVER)
	th := &d.state.threads[0]
	append(&th.queued, Queued_Message{id = strings.clone("q1"), prompt = strings.clone("next"), model_id = strings.clone("claude-opus-5-5")})
	post_relay(d, "Ready.")
	testing.expect(t, !daemon_relay_turn(d, 0), "the queue first")
	testing.expect(t, d.state.threads[0].messages[len(d.state.threads[0].messages) - 1].mention.relay, "still owed")
}

// A session the agent opened writes to it (diri_send_message) mid-turn: it waits for the turn like
// a reply. It is not a queued follow-up with Steer, not a message in the person's name, and not
// drawn in the chat.
@(test)
test_child_message_to_parent_is_a_relay_not_a_queued_prompt :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone("t-kid"), title = strings.clone("PRD-1 fix"), parent_id = strings.clone("t-live"), model_id = strings.clone("gemini-4-neon-high"), group_idx = -1})
	feed(&l, replay("m-one"))
	started := AGENT_STARTED
	feed(&l, ..started[:]) // subagents keep the process up past the turn

	daemon_handle_client_line(d, -1, `{"op":"send","thread_id":"t-live","prompt":"Blocked: need the ticket text.","mode":"queue","sender_session_id":"t-kid"}`)
	th := &d.state.threads[store_find_thread(&d.state, "t-live")]
	testing.expect_value(t, len(th.queued), 0)
	testing.expect_value(t, len(th.messages), 3)
	m := &th.messages[len(th.messages) - 1]
	testing.expect(t, !m.from_user, "not in the person's name")
	testing.expect(t, m.mention.relay && group_agent_only(m), "for the agent only")
	testing.expect_value(t, m.mention.child_thread_id, "t-kid")
	daemon_relay_pump(d)
	testing.expect_value(t, live_test_written(&l), "") // mid-turn: nothing interrupts it

	feed(&l, says("Started."), TURN_OVER)
	daemon_relay_pump(d)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "Blocked: need the ticket text.") && strings.contains(w, `Message from \"PRD-1 fix\" (Diri session t-kid)`), w)
}

// The person's answer to a question goes in as theirs, even when the turn that asked was a child's.
@(test)
test_ask_answer_is_not_routed_as_a_child_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone("t-kid"), parent_id = strings.clone("t-live"), group_idx = -1})
	feed(&l, replay("m-one"))
	daemon_handle_client_line(d, -1, `{"op":"send","thread_id":"t-live","prompt":"B","mode":"queue","sender_session_id":"t-kid","ask_answer":true}`)
	th := &d.state.threads[store_find_thread(&d.state, "t-live")]
	for &m in th.messages do testing.expect(t, !group_agent_only(&m), "the answer is the person's")
}

// Reports from before agent_only existed are recognised by their label; tagged blocks still draw.
@(test)
test_agent_only_covers_old_reports_not_tag_blocks :: proc(t: ^testing.T) {
	old_report := Store_Message{text = "(blocked) need X", mention = Message_Mention_Info{is_cross_agent = true, relay = true, reply_to_sender = GROUP_FROM_REPORT, child_thread_id = "t-kid"}}
	testing.expect(t, group_agent_only(&old_report), "an old report is not drawn")
	block := Store_Message{text = "Looks fine.", mention = Message_Mention_Info{is_cross_agent = true, reply_to_sender = "You", child_thread_id = "t-neon"}}
	testing.expect(t, !group_agent_only(&block), "a tagged agent's reply is drawn")
	testing.expect(t, !reply_steered_away(&block, false, "t-p", 1), "and the chat keeps it")
	mine := Store_Message{from_user = true, text = "hi"}
	testing.expect(t, !group_agent_only(&mine))
}

// diri_open_sessions: a shared brief plus one task each.
@(test)
test_open_sessions_prompt_keeps_the_shared_brief :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, mcp_open_sessions_prompt("TICKET: PRD-1\n\n{shared}", "Do the work."), "TICKET: PRD-1\n\nDo the work.")
	testing.expect_value(t, mcp_open_sessions_prompt("TICKET: PRD-1", "Do the work."), "TICKET: PRD-1\n\nDo the work.")
	testing.expect_value(t, mcp_open_sessions_prompt("", "Do the work."), "Do the work.")
	testing.expect_value(t, mcp_open_sessions_prompt("Only mine", ""), "Only mine")
	testing.expect_value(t, mcp_open_sessions_prompt("A {shared} B {shared}", "x"), "A x B x")
}

@(test)
test_live_codex_send_during_sample :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	job := live_test_begin_as(&l, "gpt-6.2-sol")
	defer live_test_end(&l)
	append(&l.d.clients, Daemon_Client_Conn{fd = -1})
	defer delete(l.d.clients)
	job.codex = new(Codex_Run)
	r := job.codex
	r.phase, r.thread_id, r.next_id, r.thought_step, r.turn_open = .Turn, strings.clone("main"), 10, -1, true
	feed(&l,
		`{"method":"item/agentMessage/delta","params":{"threadId":"main","itemId":"i","delta":"Done."}}`,
		`{"method":"turn/completed","params":{"threadId":"main","turn":{"id":"t1","status":"completed"}}}`,
	)
	testing.expect(t, job.live.idle && r.sample_id == 11)
	testing.expect(t, strings.contains(live_test_written(&l), "thread/sample"))
	testing.expect_value(t, daemon_submit(&l.d, 0, model_spec_by_id("gpt-6.2-sol"), "two", "", nil), Send_Choice.Live)
	feed(&l, `{"id":11,"result":{"text":"stale"}}`)
	testing.expect(t, r.sample_id == 0 && r.turn_open && job.stdin_fd > 0 && !job.live.idle)
}

// A Claude started while you typed (daemon_prewarm.odin) has already said something, and only then is
// the message read. The line that says so must not be joined to what was said before.
@(test)
test_warm_claude_keeps_its_first_line :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	th, job := live_test_begin(&l)
	defer live_test_end(&l)
	hear :: proc(l: ^Live_Test, job: ^Daemon_Job, s: string) {
		from := len(job.out_buf)
		append(&job.out_buf, s)
		daemon_read_job_lines(&l.d, job, from)
	}
	append(&job.out_buf, `{"type":"control_response","response":{"subtype":"success","request_id":"diri-init","response":{}}}` + "\n" + `{"type":`)
	daemon_read_job_lines(&l.d, job, 0) // taken over, as daemon_launch_thread_turn does
	testing.expect_value(t, string(job.out_buf[:]), `{"type":`)
	clear(&job.out_buf)
	hear(&l, job, replay("m-one")[:20])
	testing.expect(t, !job.live.ready)
	hear(&l, job, strings.concatenate({replay("m-one")[20:], "\n"}, context.temp_allocator))
	testing.expect(t, job.live.ready && len(job.out_buf) == 0, "it has read the message")
	hear(&l, job, strings.concatenate({says("Done."), "\n", TURN_OVER, "\n"}, context.temp_allocator))
	testing.expect(t, job.live.turn_ended, "the turn ends")
	testing.expect_value(t, th.messages[1].text, "Done.")
}

// A sample that takes 6.3 s (seen on codex-cli 0.177) is still shown; one past the wait is not.
@(test)
test_live_codex_slow_sample_still_shown :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	job := live_test_begin_as(&l, "gpt-6.2-sol")
	defer live_test_end(&l)
	c: Daemon_Client
	peer := ac_connect(&c)
	if !testing.expect(t, peer >= 0) do return
	defer daemon_client_destroy(&c)
	defer ac_disconnect(&c, peer)
	append(&l.d.clients, Daemon_Client_Conn{fd = peer})
	defer delete(l.d.clients)
	job.codex = new(Codex_Run)
	r := job.codex
	r.phase, r.thread_id, r.next_id, r.thought_step, r.turn_open = .Turn, strings.clone("main"), 10, -1, true
	feed(&l,
		`{"method":"item/agentMessage/delta","params":{"threadId":"main","itemId":"i","delta":"Done."}}`,
		`{"method":"turn/completed","params":{"threadId":"main","turn":{"id":"t1","status":"completed"}}}`,
	)
	if !testing.expect(t, r.sample_id == 11) do return
	live_sync_thread(&l.d, &l.d.state.threads[0])
	testing.expect(t, job.stdin_fd > 0 && !l.d.state.threads[0].background, "done, not working, meanwhile")
	r.sample_until -= 6300 // as if 6.3 s went by
	feed(&l, `{"id":11,"result":{"text":"Ship it"}}`)
	_ = daemon_client_poll(&c)
	if testing.expect_value(t, len(c.state.threads), 1) do testing.expect_value(t, c.state.threads[0].suggestion, "Ship it")

	// Past the wait: the daemon stops waiting and lets the app-server go.
	delete(c.state.threads[0].suggestion)
	c.state.threads[0].suggestion = ""
	r.phase, r.sample_id, r.sample_until = .Turn, 12, 0
	job.pid = 999_999 // the tick looks at running jobs only; nothing is killed before its grace
	codex_server_job_tick(&l.d, job)
	job.pid = 0
	testing.expect(t, r.sample_id == 0 && r.phase == .Closing)
	feed(&l, `{"id":12,"result":{"text":"Too late"}}`)
	_ = daemon_client_poll(&c)
	testing.expect_value(t, c.state.threads[0].suggestion, "")
}

// Settings › General › Agents › Codex › Suggest next message, off: no thread/sample after a turn.
@(test)
test_live_codex_suggestion_switch_off :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	job := live_test_begin_as(&l, "gpt-6.2-sol")
	defer live_test_end(&l)
	append(&l.d.clients, Daemon_Client_Conn{fd = -1})
	defer delete(l.d.clients)
	l.d.state.prefs.codex_suggestions_off = true
	job.codex = new(Codex_Run)
	r := job.codex
	r.phase, r.thread_id, r.next_id, r.thought_step, r.turn_open = .Turn, strings.clone("main"), 10, -1, true
	feed(&l,
		`{"method":"item/agentMessage/delta","params":{"threadId":"main","itemId":"i","delta":"Done."}}`,
		`{"method":"turn/completed","params":{"threadId":"main","turn":{"id":"t1","status":"completed"}}}`,
	)
	testing.expect(t, !strings.contains(live_test_written(&l), "thread/sample"))
	testing.expect(t, r.sample_id == 0 && r.phase == .Closing && job.stdin_fd < 0, "closed at once, nothing to wait for")
	// The other agents' switches don't touch ACP agents: none was seen to send one, so nothing to stop.
	th := &l.d.state.threads[0]
	th.running = false
	testing.expect(t, !prompt_suggestion_enabled(&l.d, th, .Codex))
	testing.expect(t, prompt_suggestion_enabled(&l.d, th, .Gemini) && prompt_suggestion_enabled(&l.d, th))
}

@(private = "file")
queue_prompts :: proc(th: ^Store_Thread) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for &q in th.queued do append(&out, strings.concatenate({q.steer ? "!" : "", q.prompt}, context.temp_allocator))
	return strings.join(out[:], " ", context.temp_allocator)
}

// followup_queue.odin: Steer on a message that can't go yet puts it first, and it goes into the turn
// as soon as the agent reads messages there. Nothing is dropped and the rest keep their order.
@(test)
test_queue_steer_waits_its_chance :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")
	started := AGENT_STARTED
	feed(&l, ..started[:]) // a subagent runs, and Claude hasn't shown it reads messages mid-turn
	for p in ([?]string{"a", "b", "c", "d"}) do testing.expect_value(t, daemon_submit(d, 0, spec, p, "", nil), Send_Choice.Queue)
	th := &d.state.threads[0]

	steer :: proc(d: ^Daemon, id: string) {
		daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"steer_queued","thread_id":"t-live","queue_id":"%s"}}`, id))
	}
	steer(d, strings.clone(th.queued[3].id, context.temp_allocator))
	testing.expect_value(t, queue_prompts(th), "!d a b c")
	steer(d, strings.clone(th.queued[2].id, context.temp_allocator))
	testing.expect_value(t, queue_prompts(th), "!d !b a c") // in the order asked
	steer(d, strings.clone(th.queued[0].id, context.temp_allocator))
	testing.expect_value(t, queue_prompts(th), "!d !b a c") // asked twice
	// A new message sent with Steer waits with them, not behind everything.
	testing.expect_value(t, daemon_submit(d, 0, spec, "e", "", nil, true), Send_Choice.Queue)
	testing.expect_value(t, queue_prompts(th), "!d !b !e a c")
	live_sync_thread(d, th)
	testing.expect(t, !th.queue_held, "the agent works")

	d.queue_pump_ms = 0
	daemon_queue_pump(d)
	testing.expect_value(t, live_test_written(&l), "") // still no way in
	feed(&l, replay("m-one"))
	d.queue_pump_ms = 0
	daemon_queue_pump(d)
	th = &d.state.threads[0]
	testing.expect_value(t, queue_prompts(th), "!b !e a c")
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, `"text":"d"`), w)
	testing.expect_value(t, len(d.jobs), 1)

	// Stop: nothing goes by itself, and nobody is Next any more.
	daemon_queue_on_stop(th)
	testing.expect_value(t, queue_prompts(th), "b e a c")
	d.jobs[0].stopped_by_user = true
	th.running = false
	d.queue_pump_ms = 0
	daemon_queue_pump(d)
	testing.expect_value(t, len(th.queued), 4)
	live_sync_thread(d, th)
	testing.expect(t, th.queue_held, "paused")
}

// An edited message goes back to its place; to the front when the one behind it is gone.
@(test)
test_queue_edit_keeps_the_place :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_, _ = live_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")
	for p in ([?]string{"a", "b", "c"}) do _ = daemon_submit(d, 0, spec, p, "", nil)
	th := &d.state.threads[0]

	queue_edit_begin("t-live", th.queued[:], 1)
	daemon_remove_queued_at(d, 0, 1)
	testing.expect_value(t, queue_edit_take("t-other"), "")
	before := queue_edit_take("t-live")
	testing.expect_value(t, before, th.queued[1].id)
	testing.expect_value(t, queue_edit_take("t-live"), "") // once
	daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"send","thread_id":"t-live","model_id":"claude-opus-5-5","prompt":"b2","mode":"queue","queue_before":"%s"}}`, before))
	testing.expect_value(t, queue_prompts(th), "a b2 c")

	_ = daemon_submit(d, 0, spec, "z", "", nil, before = "q-gone")
	testing.expect_value(t, queue_prompts(th), "z a b2 c")
}

// ── The person and an agent their chat sent (family_daemon.odin) ─────────────

// "t-live" becomes the child of "t-par", working on what that chat's agent gave it.
@(private = "file")
family_begin :: proc(l: ^Live_Test) -> (parent: ^Store_Thread) {
	_, _ = live_test_begin(l)
	append(&l.d.state.threads, Store_Thread{id = strings.clone("t-par"), title = strings.clone("Redesign"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	ch := &l.d.state.threads[0]
	ch.parent_id, ch.task_by, ch.turn_by = strings.clone("t-par"), strings.clone("t-par"), strings.clone("t-par")
	return &l.d.state.threads[1]
}

@(private = "file")
family_op :: proc(l: ^Live_Test, op, body: string) {
	v, err := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"%s",%s}}`, op, body), allocator = context.temp_allocator)
	if err == .None do daemon_fam_op(&l.d, op, v.(json.Object))
}

// Words for a working child reach it, show in both chats, and its result is still its parent's.
@(test)
test_family_send_keeps_the_parents_task :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_ = family_begin(&l)
	defer live_test_end(&l)
	feed(&l, replay("m-one"), says("Looking."))
	_ = live_test_written(&l)
	family_op(&l, "family_send", `"parent_session_id":"t-par","child_session_id":"t-live","prompt":"Use metric"`)

	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "Use metric"), w)
	p, ch := &l.d.state.threads[1], &l.d.state.threads[0]
	if !testing.expect_value(t, len(p.messages), 2) do return
	testing.expect_value(t, p.messages[0].text, "Use metric")
	testing.expect(t, p.messages[0].from_user && p.messages[0].mention.direct && p.messages[0].mention.child_thread_id == "t-live")
	testing.expect(t, p.messages[1].mention.pending && p.messages[1].mention.direct, "its answer comes back under it")
	testing.expect_value(t, ch.task_by, "t-par")
	mine := false
	for &m in ch.messages do if m.from_user && m.text == "Use metric" do mine = !fam_is_from_parent(&m)
	testing.expect(t, mine, "in its own chat it is from the person")

	// What came of it is still the parent's.
	ch.running = false
	ch.turn_by = len(ch.turn_by) == 0 ? strings.clone("t-par") : ch.turn_by
	_ = group_settle_child_turn(&l.d.state, "t-live", "Done, in grams.", 4, "")
	testing.expect(t, !p.messages[1].mention.pending && p.messages[1].mention.relay, "the parent's agent is owed it")
}

// Its quotes and files have one numbering in both chats, also with no file at all.
@(test)
test_family_send_numbers_quotes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_ = family_begin(&l)
	defer live_test_end(&l)
	feed(&l, replay("m-one"), says("Looking.")) // live turn ready: steers go over the test pipe, never spawning claude
	_ = live_test_written(&l)
	family_op(&l, "family_send", `"parent_session_id":"t-par","child_session_id":"t-live","prompt":"Read\n\n> [1]\n> Use 8 px.\n\nand [File 2]","attachments":["/tmp/a.md"]`)
	family_op(&l, "family_send", `"parent_session_id":"t-par","child_session_id":"t-live","prompt":"No,\n\n> [1]\n> Use 6 px."`)
	testing.expect_value(t, len(l.d.jobs), 1)
	testing.expect_value(t, l.d.jobs[0].pid, i32(0))
	for th in l.d.state.threads[:2] {
		n := 0
		for &m in th.messages do if m.from_user && strings.contains(m.text, "> [1]\n") {
			testing.expect_value(t, m.att_refs, ATT_REFS_V3)
			testing.expect_value(t, user_msg_quote_mask(&m), u32(1 << 1))
			if len(m.attachments) > 0 do testing.expect_value(t, user_msg_ref_mask(&m), u128(1))
			n += 1
		}
		for &q in th.queued do if strings.contains(q.prompt, "> [1]\n") do n += 1
		testing.expect_value(t, n, 2)
	}
}

// Only the chat that opened it may write to it this way, and only words.
@(test)
test_family_send_refuses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_ = family_begin(&l)
	defer live_test_end(&l)
	_ = live_test_written(&l)
	for body in ([]string{
		`"parent_session_id":"t-other","child_session_id":"t-live","prompt":"hi"`,
		`"parent_session_id":"t-par","child_session_id":"t-live","prompt":"  "`,
		`"parent_session_id":"t-par","child_session_id":"t-gone","prompt":"hi"`,
		`"parent_session_id":"t-live","child_session_id":"t-par","prompt":"hi"`, // not a child
	}) {
		family_op(&l, "family_send", body)
		testing.expect_value(t, live_test_written(&l), "")
		testing.expect_value(t, len(l.d.state.threads[1].messages), 0)
	}
	family_op(&l, "family_continue", `"child_session_id":"t-live"`)
	testing.expect_value(t, live_test_written(&l), "") // it is working: nothing to go on with
}

// Stopped is remembered until its next turn, and through a restart.
@(test)
test_family_stopped_until_the_next_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.threads, Store_Thread{id = strings.clone("t-1"), title = strings.clone("One"), parent_id = strings.clone("t-0"), stopped = true, group_idx = -1})
	append(&s.threads[0].messages, Store_Message{from_user = true, text = strings.clone("Brief"), mention = fam_from_mention(&s.threads[0], "t-0")})
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s)
	val, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	back: Store_State
	store_state_init(&back)
	defer store_state_destroy(&back)
	store_state_parse_obj(val.(json.Object), &back)
	testing.expect(t, back.threads[0].stopped)
	testing.expect(t, fam_is_from_parent(&back.threads[0].messages[0]), "the brief still says who it is from")
	fam_turn_started(&back.threads[0], "")
	testing.expect(t, !back.threads[0].stopped)
}

// Warm multi-turn child (live_turns): turn 1 calls report_to_parent(done) (auto-relay suppressed);
// parent sends follow-up turn 2 without report_to_parent -> turn 2 auto-relays normally on settle.
@(test)
test_live_warm_multi_turn_report_resets_on_next_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	_ = family_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	spec := model_spec_by_id("claude-opus-5-5")

	// Turn 1: keep process alive with a background task so live_settle runs, call report_to_parent(done), then settle.
	feed(&l, replay("m-one"))
	started := AGENT_STARTED
	feed(&l, ..started[:])
	daemon_handle_client_line(d, -1, `{"op":"report_to_parent","parent_session_id":"t-par","child_session_id":"t-live","status":"done","summary":"Turn 1 complete."}`)
	feed(&l, says("Turn 1 closing note."), TURN_OVER)

	pi := store_find_thread(&d.state, "t-par")
	testing.expect_value(t, len(d.state.threads[pi].messages), 1)
	if len(d.state.threads[pi].messages) == 1 {
		testing.expect_value(t, d.state.threads[pi].messages[0].text, "Turn 1 complete.")
		testing.expect(t, d.state.threads[pi].messages[0].mention.relay, "turn 1 report queued for parent")
	}

	// Parent takes turn 1's report and sends follow-up turn 2 into the same warm process.
	group_relay_taken(&d.state, "t-par")
	_ = live_test_written(&l)
	testing.expect_value(t, daemon_submit(d, 0, spec, "Follow up question", "", nil, by = "t-par"), Send_Choice.Live)
	k2 := strings.clone(d.state.threads[0].messages[2].jid, context.temp_allocator)

	// Turn 2: does NOT call report_to_parent -> auto-relays normally on live_settle.
	feed(&l, replay(k2), says("Turn 2 answer."), TURN_OVER)
	pi = store_find_thread(&d.state, "t-par")
	testing.expect_value(t, len(d.state.threads[pi].messages), 2)
	if len(d.state.threads[pi].messages) == 2 {
		testing.expect_value(t, d.state.threads[pi].messages[1].text, "Turn 2 answer.")
		testing.expect(t, d.state.threads[pi].messages[1].mention.relay, "turn 2 auto-relayed on settle")
	}
}

// ── Waiting for a tagged agent (group_wait.odin) ─────────────────────────────

// The chat "t-live", idle, with @Astra typing in it.
@(private = "file")
wait_test_tagged :: proc(l: ^Live_Test, id := "t-kid") {
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone(id), title = strings.clone("Astra · review it"), parent_id = strings.clone("t-live"), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1, running = true, tagged_turn = true})
	k := &d.state.threads[len(d.state.threads) - 1]
	append(&k.messages, Store_Message{from_user = true, text = strings.clone("@Astra review it")}, Store_Message{text = strings.clone(""), started_at = diri_now_unix()})
	p := &d.state.threads[store_find_thread(&d.state, "t-live")]
	group_post_block(p, id, "gpt-6.2-astra", "You", "review it", diri_now_unix())
}

@(private = "file")
wait_test_answers :: proc(l: ^Live_Test, text: string, id := "t-kid", err := "") {
	d := &l.d
	k := &d.state.threads[store_find_thread(&d.state, id)]
	m := &k.messages[len(k.messages) - 1]
	delete(m.text)
	m.text = strings.clone(text)
	k.running = false
	_ = group_settle_child_turn(&d.state, id, text, 3, err)
}

@(private = "file")
wait_test_pump :: proc(d: ^Daemon) {
	daemon_wait_pump(d)
	daemon_relay_pump(d)
}

@(private = "file")
wait_test_begin :: proc(l: ^Live_Test) {
	_, _ = live_test_begin(l)
	started := AGENT_STARTED
	feed(l, replay("m-one"))
	feed(l, ..started[:]) // a subagent keeps its process up, so what it is sent can be read here
	feed(l, says("Hi."), TURN_OVER)
	_ = live_test_written(l)
}

// "@Astra review it", then "wait for the response and fix it" while it works: the agent is told there
// is no response yet, asks to be told, ends its turn, and the review starts its next one.
@(test)
test_wait_for_a_tagged_agent_then_go_on :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	wait_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	wait_test_tagged(&l)
	spec := model_spec_by_id("claude-opus-5-5")
	testing.expect_value(t, daemon_submit(d, 0, spec, "then wait for the response and fix it", "", nil), Send_Choice.Live)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "No reply yet from") && strings.contains(w, "Diri session t-kid") && strings.contains(w, "then wait for the response and fix it"), w)
	testing.expect_value(t, d.state.threads[0].messages[len(d.state.threads[0].messages) - 2].text, "then wait for the response and fix it") // the chat shows only that

	daemon_handle_client_line(d, -1, `{"op":"wait_on","thread_id":"t-live","session_ids":["t-kid"]}`)
	testing.expect_value(t, d.state.threads[0].waits_on, "t-kid")
	jid := strings.clone(d.state.threads[0].messages[len(d.state.threads[0].messages) - 2].jid, context.temp_allocator)
	feed(&l, replay(jid), says("Waiting for Astra."), TURN_OVER)
	_ = live_test_written(&l)
	wait_test_pump(d)
	testing.expect_value(t, live_test_written(&l), "") // it isn't done

	wait_test_answers(&l, "Two bugs in the parser.")
	wait_test_pump(d)
	w = live_test_written(&l)
	testing.expect(t, strings.contains(w, "Two bugs in the parser.") && strings.contains(w, "finished"), w)
	th := &d.state.threads[0]
	testing.expect(t, th.running && th.waits_on == "", "its turn is on, and it waits for nobody")
	wait_test_pump(d)
	testing.expect_value(t, live_test_written(&l), "") // once
}

// Nobody asked to be told: the review only shows.
@(test)
test_wait_is_only_when_asked_for :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	wait_test_begin(&l)
	defer live_test_end(&l)
	wait_test_tagged(&l)
	wait_test_answers(&l, "Two bugs.")
	wait_test_pump(&l.d)
	testing.expect_value(t, live_test_written(&l), "")
}

// Two: one turn when both are in. One that failed counts, and is named as such. The person's message
// meanwhile brings the one that has come.
@(test)
test_wait_for_two :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for talk in ([]bool{false, true}) {
		l: Live_Test
		wait_test_begin(&l)
		defer live_test_end(&l)
		d := &l.d
		wait_test_tagged(&l)
		wait_test_tagged(&l, "t-two")
		daemon_handle_client_line(d, -1, `{"op":"wait_on","thread_id":"t-live","session_ids":["t-kid","t-two"]}`)
		wait_test_answers(&l, "First is in.")
		wait_test_pump(d)
		testing.expect_value(t, live_test_written(&l), "")
		if talk {
			_ = daemon_submit(d, 0, model_spec_by_id("claude-opus-5-5"), "anything yet?", "", nil)
			w := live_test_written(&l)
			testing.expect(t, strings.contains(w, "First is in.") && strings.contains(w, "You are waiting for it"), w)
			testing.expect_value(t, d.state.threads[0].waits_on, "t-two")
			continue
		}
		wait_test_answers(&l, "", "t-two", "No credits left")
		wait_test_pump(d)
		w := live_test_written(&l)
		testing.expect(t, strings.contains(w, "First is in.") && strings.contains(w, "It could not reply: No credits left"), w)
	}
}

// What ends a wait without a reply: a limit doesn't, Stop does and wakes nobody, a closed chat is told.
@(test)
test_wait_ends :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	wait_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	wait_test_tagged(&l)
	ASK :: `{"op":"wait_on","thread_id":"t-live","session_ids":["t-kid"]}`
	daemon_handle_client_line(d, -1, ASK)
	k := &d.state.threads[1]
	k.running = false
	k.limit.resume_at = diri_now_unix() + 3600
	wait_test_pump(d)
	testing.expect(t, live_test_written(&l) == "" && d.state.threads[0].waits_on == "t-kid", "paused is not done")
	k.limit.resume_at = 0
	k.running = true

	daemon_handle_client_line(d, -1, `{"op":"wait_on","thread_id":"t-live","session_ids":["t-kid"],"cancel":true}`)
	testing.expect_value(t, d.state.threads[0].waits_on, "")
	daemon_handle_client_line(d, -1, ASK)
	group_waits_stop(&d.state, "t-live") // daemon_stop_thread
	wait_test_answers(&l, "Too late.")
	wait_test_pump(d)
	testing.expect_value(t, live_test_written(&l), "")

	d.state.threads[1].running = true
	daemon_handle_client_line(d, -1, ASK)
	store_thread_destroy(&d.state.threads[1])
	ordered_remove(&d.state.threads, 1)
	d.state.threads[0].messages[len(d.state.threads[0].messages) - 1].mention.taken = true // what it said before is known
	wait_test_pump(d)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "closed before it answered"), w)
}

// Two agents never wait for each other, nor one for the agent whose question it is answering.
@(test)
test_wait_never_goes_round :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	wait_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	wait_test_tagged(&l)
	wait_test_tagged(&l, "t-two")
	testing.expect_value(t, group_wait_on(d, "t-two", "t-kid"), Group_Wait_Answer.Waiting)
	testing.expect_value(t, group_wait_on(d, "t-live", "t-two"), Group_Wait_Answer.Waiting)
	testing.expect_value(t, group_wait_on(d, "t-kid", "t-live"), Group_Wait_Answer.Circle)
	testing.expect_value(t, group_wait_on(d, "t-kid", "t-kid"), Group_Wait_Answer.Circle)
	d.state.threads[0].running = true
	k := &d.state.threads[store_find_thread(&d.state, "t-kid")]
	group_waits_clear(&d.state.threads[0])
	k.turn_by = strings.clone("t-live")
	testing.expect_value(t, group_wait_on(d, "t-kid", "t-live"), Group_Wait_Answer.Circle)

	// "t-two" ended its turn saying it waits: whoever waits for it goes on waiting.
	testing.expect_value(t, group_wait_on(d, "t-live", "t-two"), Group_Wait_Answer.Waiting)
	d.state.threads[0].running = false
	wait_test_answers(&l, "Waiting for the review.", "t-two")
	wait_test_pump(d)
	testing.expect(t, live_test_written(&l) == "" && d.state.threads[0].waits_on == "t-two", "its last words were only that it waits")
}

// A tagged agent that waited goes on: what it says then is a new reply in the chat it was tagged in.
@(test)
test_wait_of_a_tagged_agent_answers_in_the_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	l: Live_Test
	wait_test_begin(&l)
	defer live_test_end(&l)
	d := &l.d
	append(&d.state.threads, Store_Thread{id = strings.clone("t-top"), title = strings.clone("Top"), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1})
	me := &d.state.threads[0]
	me.parent_id = strings.clone("t-top")
	me.tagged_turn = true
	top := &d.state.threads[1]
	group_post_block(top, "t-live", me.model_id, "You", "then fix it", diri_now_unix())
	_ = group_settle_child_turn(&d.state, "t-live", "Waiting for Astra.", 2, "")
	append(&d.state.threads, Store_Thread{id = strings.clone("t-kid"), title = strings.clone("Astra"), parent_id = strings.clone("t-top"), model_id = strings.clone("gpt-6.2-astra"), group_idx = -1, running = true})
	append(&d.state.threads[2].messages, Store_Message{from_user = true, text = strings.clone("review")}, Store_Message{text = strings.clone("")})
	testing.expect_value(t, group_wait_on(d, "t-live", "t-kid"), Group_Wait_Answer.Waiting)
	wait_test_answers(&l, "Two bugs.")
	wait_test_pump(d)
	w := live_test_written(&l)
	testing.expect(t, strings.contains(w, "Two bugs."), w)
	top = &d.state.threads[store_find_thread(&d.state, "t-top")]
	testing.expect_value(t, len(top.messages), 2)
	if len(top.messages) == 2 {
		testing.expect(t, top.messages[0].text == "Waiting for Astra." && top.messages[1].mention.pending, "the reply to come is below it")
		testing.expect_value(t, top.messages[1].mention.reply_to_sender, "You")
	}
}

// A tagged agent sends word halfway: the agent waiting for it hears that, and goes on waiting for the
// answer. A report that it is done is the answer.
@(test)
test_wait_outlives_a_progress_update :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for done in ([]bool{false, true}) {
		l: Live_Test
		wait_test_begin(&l)
		defer live_test_end(&l)
		d := &l.d
		wait_test_tagged(&l)
		testing.expect_value(t, group_wait_on(d, "t-live", "t-kid"), Group_Wait_Answer.Waiting)
		daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"report_to_parent","parent_session_id":"t-live","child_session_id":"t-kid","status":"%s","summary":"Halfway through"}}`, done ? "done" : "update"))
		wait_test_pump(d)
		w := live_test_written(&l)
		testing.expect(t, strings.contains(w, "Halfway through"), w)
		th := &d.state.threads[0]
		testing.expect_value(t, th.waits_on, done ? "" : "t-kid")

		wait_test_answers(&l, "Two bugs in the parser.")
		wait_test_pump(d)
		testing.expect_value(t, live_test_written(&l), "") // its own turn is still on
		feed(&l, replay(turn_prompt_key(th, len(th.messages) - 1)), says("Still waiting."), TURN_OVER)
		_ = live_test_written(&l)
		wait_test_pump(d)
		w = live_test_written(&l)
		testing.expect(t, strings.contains(w, "Two bugs in the parser.") != done, w)
		testing.expect_value(t, th.waits_on, "")
	}
}
