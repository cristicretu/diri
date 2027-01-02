package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

FAKE_CODEX_APP_SERVER :: #load("testdata/fake_codex_app_server.py", string)

// A scratch dir holding `codex`: a wrapper that records its argv and runs the fake app-server.
@(private = "file")
cxt_setup :: proc(name: string) -> (dir, log: string) {
	dir = fmt.tprintf("%s/diri-cxs-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	log = fmt.tprintf("%s/log.jsonl", dir)
	script := fmt.tprintf("%s/fake_codex_app_server.py", dir)
	_ = os.write_entire_file(script, FAKE_CODEX_APP_SERVER)
	wrapper := fmt.tprintf("%s/codex", dir)
	_ = os.write_entire_file(wrapper, fmt.tprintf("#!/bin/sh\nprintf '%%s\\n' \"$@\" > '%s/argv.txt'\nCODEX_FAKE_LOG='%s' exec /usr/bin/python3 '%s'\n", dir, log, script))
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
cxt_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
cxt_daemon :: proc(d: ^Daemon, cwd: string, mode: Perm_Mode) {
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx"), title = strings.clone("Codex"), model_id = strings.clone("codex"), cwd = strings.clone(cwd), group_idx = -1, perm_mode = mode})
}

@(private = "file")
cxt_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	turn_resume_daemon_destroy(&d.turn_resume) // a message sent into a live server opens an entry
	store_state_destroy(&d.state)
}

// One turn the way daemon_launch_thread_turn starts it (same prompt prep, argv and begin), with
// the fake in place of `codex` and a computer-use server among the injected MCP flags.
@(private = "file")
cxt_turn :: proc(t: ^testing.T, d: ^Daemon, dir, prompt: string) {
	th := &d.state.threads[0]
	spec := model_spec_by_id(th.model_id)
	fresh := acp_launch_prepare(th, spec, prompt, nil)
	effective := build_effective_prompt(th, .Codex, prompt, context.temp_allocator)
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone(prompt)})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	th.running = true
	extra := []string{"-c", `mcp_servers.diri.command="/x/diri-odin"`, "-c", `mcp_servers.diri_computer_use.command="/x/cua"`}
	argv := codex_server_argv(extra, th.perm_mode)
	argv[0] = strings.clone_to_cstring(fmt.tprintf("%s/codex", dir), context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = len(th.messages) - 1, provider = .Codex, model_id = strings.clone(th.model_id), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	codex_server_job_begin(d, &d.jobs[len(d.jobs) - 1], spec, effective, fresh, th.cwd, nil, th.perm_mode)
}

// The daemon loop (daemon_poll_jobs without the journal) until `until` holds or all jobs finish.
@(private = "file")
cxt_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 60_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		if until != nil && until(d) do return true
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if d.jobs[ji].codex != nil do codex_server_job_tick(d, &d.jobs[ji])
			daemon_job_term_tick(&d.jobs[ji])
			if !d.jobs[ji].exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
					d.jobs[ji].exited = true
					d.jobs[ji].exit_code = ec
					daemon_drain_job_pipes(d, &d.jobs[ji])
				}
			}
			if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
				_ = daemon_finish_job(d, &d.jobs[ji])
				daemon_job_destroy(&d.jobs[ji])
				ordered_remove(&d.jobs, ji)
			} else {
				ji += 1
			}
		}
		codex_server_retry_pump(d) // the daemon loop's
		if until == nil && len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
cxt_has_card :: proc(d: ^Daemon) -> bool {
	return len(d.state.threads[0].tool_approvals) > 0
}

@(private = "file")
cxt_decide :: proc(d: ^Daemon, decision: string, note := "") {
	a := &d.state.threads[0].tool_approvals[0]
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"approval_decide","thread_id":"t-cx","id":`)
	json_write_str(&sb, a.id)
	fmt.sbprintf(&sb, `,"decision":"%s","note":`, decision)
	json_write_str(&sb, note)
	strings.write_byte(&sb, '}')
	daemon_handle_client_line(d, -1, strings.to_string(sb))
}

// Command, file change and computer-use MCP call each stop the turn on the approval card; the
// person's answers reach Codex; streamed text, steps, plan, context and malformed lines; then a
// second turn resumes the same thread.
@(test)
test_codex_server_full_turn_approvals_and_resume :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("full")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir) // g_approval_hooks is shared with the ACP tests
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)

	cxt_turn(t, &d, dir, "full")
	testing.expect(t, cxt_pump(&d, cxt_has_card), "command reaches the card")
	th := &d.state.threads[0]
	a := &th.tool_approvals[0]
	testing.expect_value(t, a.tool, "Bash")
	testing.expect_value(t, a.title, "Run a command")
	testing.expect_value(t, a.detail, "npm test")
	testing.expect_value(t, a.reason, "Runs the test suite")
	testing.expect_value(t, a.rule_label, "Always allow npm test …")
	testing.expect(t, a.acp, "answered through the approval seam")
	testing.expect(t, len(d.jobs) == 1 && !d.jobs[0].exited, "turn waits for the answer")
	cxt_decide(&d, "allow")

	// The file change is an edit: Auto-edit allows it without a card. Then computer use asks.
	testing.expect(t, cxt_pump(&d, cxt_has_card), "MCP call reaches the card")
	th = &d.state.threads[0]
	a = &th.tool_approvals[0]
	testing.expect_value(t, a.tool, "mcp__diri-computer-use__click")
	testing.expect_value(t, a.title, "Computer use · click")
	testing.expect(t, strings.contains(a.detail, "app: Safari"), "MCP arguments shown")
	testing.expect_value(t, a.rule_label, "Always allow click")
	cxt_decide(&d, "always")
	testing.expect(t, cxt_pump(&d, nil), "turn finishes")

	th = &d.state.threads[0]
	msg := &th.messages[1]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, !th.running)
	testing.expect_value(t, th.last_provider, Agent_Provider.Codex)
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, msg.text, "Done.")
	testing.expect_value(t, msg.worked_secs, 4)
	testing.expect_value(t, th.ctx_used_tokens, 5300)
	testing.expect_value(t, th.ctx_window_tokens, 258000)
	want := []string{"Checking the tests first", "Looking.", "Failed: Run npm test", "Edited src/main.rs", "Computer use · click", "Updated plan"}
	testing.expect_value(t, len(msg.steps), len(want))
	for w, i in want do if i < len(msg.steps) do testing.expect_value(t, msg.steps[i], w)
	testing.expect_value(t, len(msg.asked), 2) // the two answered cards, in history
	found_rule := false
	for &r in d.state.approval_rules do if r.tool == "mcp__diri-computer-use__click" && r.project == dir do found_rule = true
	testing.expect(t, found_rule, "Always saved a per-tool rule")
	ev := agent_events_for_thread("t-cx")
	testing.expect(t, ev != nil && len(ev.todos) == 3, "plan becomes todos")
	for &m in th.messages do testing.expect(t, !strings.contains(m.text, "NOT MINE"), "other threads' notifications ignored")

	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, `"method":"initialize"`) && strings.contains(wire, `"name":"diri"`), "initialize")
	testing.expect(t, strings.contains(wire, `"method":"initialized"`), "initialized notification")
	testing.expect(t, strings.contains(wire, `"method":"thread/start"`) && strings.contains(wire, `"approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":"workspace-write"`), "Auto-edit policy")
	testing.expect(t, strings.contains(wire, `ANSWER command {"decision": "accept"}`), "command allowed")
	testing.expect(t, strings.contains(wire, `ANSWER file {"decision": "accept"}`), "edit allowed by the mode")
	testing.expect(t, strings.contains(wire, `ANSWER mcp {"action": "accept", "content": {}}`), "MCP call allowed")
	testing.expect(t, strings.contains(wire, `ANSWER dynamic {"jsonrpc": "2.0", "id": 3, "error": {"code": -32601`), "unserved request gets method-not-found")
	argv := cxt_read(fmt.tprintf("%s/argv.txt", dir))
	testing.expect(t, strings.has_prefix(argv, "app-server\n"), "runs app-server")
	testing.expect(t, strings.contains(argv, `mcp_servers.diri_computer_use.default_tools_approval_mode="prompt"`), "computer use asks")
	testing.expect(t, strings.contains(argv, `mcp_servers.diri.default_tools_approval_mode="prompt"`), "Diri tools ask")

	// Second turn resumes the thread; one process per turn, none left behind.
	cxt_turn(t, &d, dir, "again")
	testing.expect(t, cxt_pump(&d, nil), "resumed turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[3].text, "Got: again")
	testing.expect_value(t, th.last_error, "")
	wire = cxt_read(log)
	testing.expect(t, strings.contains(wire, `"method":"thread/resume","params":{"threadId":"thr-1"`), "thread/resume with the saved id")
	testing.expect_value(t, len(d.jobs), 0)
}

// Ask mode: a destructive command gets no Always; denying it with a note declines the call and
// sends the note into the running turn.
@(test)
test_codex_server_deny_with_note :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("deny")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	d: Daemon
	cxt_daemon(&d, dir, .Ask)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "deny")
	testing.expect(t, cxt_pump(&d, cxt_has_card), "command reaches the card")
	a := &d.state.threads[0].tool_approvals[0]
	testing.expect_value(t, a.detail, "rm -rf build")
	testing.expect_value(t, a.rule_label, "") // destructive: Allow once / Deny only
	cxt_decide(&d, "deny", "use make clean instead")
	testing.expect(t, cxt_pump(&d, nil), "turn finishes")

	th := &d.state.threads[0]
	msg := &th.messages[1]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, msg.text, "OK, leaving build alone.")
	testing.expect(t, len(msg.steps) > 0 && msg.steps[0] == "Denied: Run rm -rf build", "denied step")
	testing.expect(t, len(msg.asked) == 1 && msg.asked[0].denied && msg.asked[0].answer == "Denied: use make clean instead", "denial in history")
	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, `"approvalPolicy":"untrusted","approvalsReviewer":"user","sandbox":"read-only"`), "Ask policy")
	testing.expect(t, strings.contains(wire, `ANSWER command {"decision": "decline"}`), "declined")
	testing.expect(t, strings.contains(wire, `"method":"turn/steer"`) && strings.contains(wire, `"expectedTurnId":"turn-1"`) && strings.contains(wire, "Their note: use make clean instead"), "note sent into the turn")
}

// Stop interrupts the turn; the server ends it and exits.
@(test)
test_codex_server_interrupt :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("int")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "interrupt")
	streaming :: proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return len(d.jobs) > 0 && d.jobs[0].codex != nil && len(d.jobs[0].codex.turn_id) > 0 && strings.contains(th.messages[len(th.messages) - 1].text, "Working")
	}
	testing.expect(t, cxt_pump(&d, streaming), "streams")
	daemon_stop_thread(&d, "t-cx")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, !th.running)
	testing.expect_value(t, th.messages[1].text, "Working")
	testing.expect(t, strings.contains(cxt_read(log), `"method":"turn/interrupt","params":{"threadId":"thr-1","turnId":"turn-1"}`), "turn/interrupt sent")
}

// An old `codex exec` session id resumes as is; a thread Codex no longer has starts over with the
// recent turns as context.
@(test)
test_codex_server_resume_exec_id_and_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("resume")
	defer os.remove_all(dir)

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	th := &d.state.threads[0]
	th.codex_sid = strings.clone("exec-0001")
	th.last_provider = .Codex
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("What is 2+2?")})
	append(&th.messages, Store_Message{model_id = strings.clone("codex"), text = strings.clone("4")})
	cxt_turn(t, &d, dir, "times three")
	testing.expect(t, cxt_pump(&d, nil), "resumed exec session finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "exec-0001")
	testing.expect_value(t, th.messages[3].text, "Got: times three")
	testing.expect(t, strings.contains(cxt_read(log), `"method":"thread/resume","params":{"threadId":"exec-0001"`), "exec id resumed")

	delete(th.codex_sid)
	th.codex_sid = strings.clone("gone-42")
	cxt_turn(t, &d, dir, "and now?")
	testing.expect(t, cxt_pump(&d, nil), "fallback turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.messages[5].text, "Got: and now?")
	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, "no rollout") || strings.contains(wire, `"threadId":"gone-42"`), "resume of the lost id tried")
	testing.expect(t, strings.contains(wire, "What is 2+2?"), "new thread gets the recent turns")
}

// A usage limit pauses the session instead of showing an error.
@(test)
test_codex_server_usage_limit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, _ := cxt_setup("limit")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "limit")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, th.limit.resume_at > 0, "session paused until the reset")
}

// Pending approvals cross a daemon upgrade with the job.
@(test)
test_codex_server_handoff_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	j: Daemon_Job
	r := new(Codex_Run)
	j.codex = r
	r.phase = .Turn
	r.mode = .Ask
	r.thread_id = strings.clone("thr-9")
	r.turn_id = strings.clone("turn-3")
	r.next_id = 7
	r.has_plan_mode, r.prepare_id, r.turn_wait = true, 6, true
	r.fork_from_sid = strings.clone("thr-parent")
	r.fork_last_turn_id = strings.clone("turn-1")
	r.revert_to_turn_id = strings.clone("turn-2")
	r.revert_before_turn_id = strings.clone("turn-3")
	r.revert_turns = 2
	r.revert_remaining = 1
	r.revert_req_id = 8
	append(&r.revert_cursors, strings.clone("off:2"), strings.clone("off:4"))
	r.thread_collab = strings.clone("plan")
	r.thread_model = strings.clone("gpt-5")
	r.approved_plan = strings.clone("1. Do it")
	r.plan_item = strings.clone("p1")
	append(&r.plan_text, ..transmute([]u8)string("### Fix\n1. Ch"))
	r.plan_shown = 8
	append(&r.items, Codex_Item{id = strings.clone("c1"), kind = strings.clone("commandExecution"), base = strings.clone("Run ls"), denied = true})
	append(&r.items, Codex_Item{id = strings.clone("c2"), kind = strings.clone("commandExecution"), base = strings.clone("Run rm -rf build"), blocked = true})
	append(&r.perms, Codex_Pending{rpc_id = strings.clone("4"), request_id = strings.clone("codex-2"), item_id = strings.clone("c1"), echo = strings.clone("{}"), kind = .Mcp})
	append(&r.perms, Codex_Pending{request_id = strings.clone("codex-3"), item_id = strings.clone("c2"), echo = strings.clone(`{"id":"rv1"}`), kind = .Guardian})
	append(&r.approve_ids, 6) // an approval on its way: the retry still goes after the handoff
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	strings.write_string(&sb, `"x":1`)
	codex_server_handoff_write(&sb, &j)
	strings.write_byte(&sb, '}')
	codex_server_run_free(&j)

	v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "valid JSON")
	j2: Daemon_Job
	codex_server_handoff_read(v.(json.Object), &j2)
	defer codex_server_run_free(&j2)
	r2 := j2.codex
	testing.expect(t, r2 != nil)
	if r2 == nil do return
	testing.expect_value(t, r2.phase, Codex_Phase.Turn)
	testing.expect_value(t, r2.mode, Perm_Mode.Ask)
	testing.expect_value(t, r2.thread_id, "thr-9")
	testing.expect_value(t, r2.turn_id, "turn-3")
	testing.expect_value(t, r2.next_id, 7)
	testing.expect(t, r2.has_plan_mode && r2.turn_wait)
	testing.expect_value(t, r2.fork_from_sid, "thr-parent")
	testing.expect_value(t, r2.fork_last_turn_id, "turn-1")
	testing.expect_value(t, r2.revert_to_turn_id, "turn-2")
	testing.expect_value(t, r2.revert_before_turn_id, "turn-3")
	testing.expect_value(t, r2.revert_turns, 2)
	testing.expect_value(t, r2.revert_remaining, 1)
	testing.expect_value(t, r2.revert_req_id, 8)
	testing.expect_value(t, len(r2.revert_cursors), 2)
	if len(r2.revert_cursors) == 2 {
		testing.expect_value(t, r2.revert_cursors[0], "off:2")
		testing.expect_value(t, r2.revert_cursors[1], "off:4")
	}
	testing.expect_value(t, r2.prepare_id, 6)
	testing.expect_value(t, r2.thread_collab, "plan")
	testing.expect_value(t, r2.thread_model, "gpt-5")
	testing.expect_value(t, r2.approved_plan, "1. Do it")
	testing.expect_value(t, r2.plan_item, "p1")
	testing.expect_value(t, string(r2.plan_text[:]), "### Fix\n1. Ch")
	testing.expect_value(t, r2.plan_shown, 8)
	testing.expect_value(t, len(r2.items), 2)
	testing.expect(t, r2.items[0].denied)
	testing.expect(t, r2.items[1].blocked && !r2.items[1].reviewing)
	testing.expect_value(t, len(r2.perms), 2)
	testing.expect_value(t, r2.perms[0].request_id, "codex-2")
	testing.expect_value(t, r2.perms[0].kind, Codex_Ask_Kind.Mcp)
	testing.expect_value(t, r2.perms[1].kind, Codex_Ask_Kind.Guardian)
	testing.expect_value(t, r2.perms[1].echo, `{"id":"rv1"}`)
	testing.expect(t, r2.retry, "a pending approval becomes the retry")
	testing.expect(t, codex_server_holds_open(&j2), "a blocked call's card keeps the server")
}

@(test)
test_codex_server_policy_and_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ap, sb := codex_server_policy(.Ask)
	testing.expect(t, ap == "untrusted" && sb == "read-only")
	ap, sb = codex_server_policy(.Unset) // the default is Full access
	testing.expect(t, ap == "never" && sb == "danger-full-access")
	testing.expect_value(t, codex_server_reviewer(.Unset), "user")
	ap, sb = codex_server_policy(.Auto) // Auto is "Approve for me": Codex's reviewer
	testing.expect(t, ap == "on-request" && sb == "workspace-write")
	testing.expect_value(t, codex_server_reviewer(.Auto), "guardian_subagent")
	testing.expect_value(t, codex_server_reviewer(.Auto_Edit), "user")
	testing.expect_value(t, codex_server_reviewer(.Full), "user")
	testing.expect_value(t, codex_server_reviewer(.Ask), "user")
	ap, sb = codex_server_policy(.Auto_Edit)
	testing.expect(t, ap == "on-request" && sb == "workspace-write")
	ap, sb = codex_server_policy(.Full)
	testing.expect(t, ap == "never" && sb == "danger-full-access")
	ap, sb = codex_server_policy(.Plan)
	testing.expect(t, ap == "on-request" && sb == "read-only")
	testing.expect_value(t, codex_server_unwrap_command(`/bin/zsh -lc 'git status'`), "git status")
	testing.expect_value(t, codex_server_unwrap_command(`bash -lc "make && make test"`), "make && make test")
	testing.expect_value(t, codex_server_unwrap_command(`/bin/zsh -lc 'echo '\''hi'\'''`), "echo 'hi'")
	testing.expect_value(t, codex_server_unwrap_command("ls -la"), "ls -la")
	rv := Codex_Item{base = "Run rm -rf build", reviewing = true}
	testing.expect_value(t, cx_item_step_for_test(&rv), "Review rm -rf build")
	rv.base = "Reach example.com"
	testing.expect_value(t, cx_item_step_for_test(&rv), "Review access to example.com")
	rv.reviewing, rv.blocked = false, true
	testing.expect_value(t, cx_item_step_for_test(&rv), "Denied: Reach example.com")
	testing.expect(t, perm_mode_supported(.Codex, .Ask), "Codex asks now")
	full := codex_server_argv({"-c", `mcp_servers.diri_computer_use.command="/c"`}, .Full)
	testing.expect_value(t, string(full[len(full) - 2]), `mcp_servers.diri_computer_use.default_tools_approval_mode="approve"`)
	none := codex_server_argv(nil, .Ask)
	testing.expect_value(t, len(none), 3) // codex app-server, nil: no MCP flags without the servers
}

// A message starting with "/tidy" goes out with Codex's skill item for it; skills/list is the
// folder's "/" list (agent_commands.odin).
@(test)
test_codex_server_skill_command :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("skill")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "/tidy src")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[1].text, "Got: /tidy src +skill:tidy")
	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, fmt.tprintf(`{{"type":"skill","name":"tidy","path":"%s/.codex/skills/tidy/SKILL.md"}}`, dir)), wire)
	cxt_turn(t, &d, dir, "/nope src")
	testing.expect(t, cxt_pump(&d, nil), "second turn ends")
	testing.expect_value(t, d.state.threads[0].messages[3].text, "Got: /nope src") // not a skill: plain text
	cxt_turn(t, &d, dir, "/pstack:poteto-mode check stack")
	testing.expect(t, cxt_pump(&d, nil), "plugin skill turn ends")
	testing.expect_value(t, d.state.threads[0].messages[5].text, "Got: /pstack:poteto-mode check stack +skill:pstack:poteto-mode")
	wire2 := cxt_read(log)
	testing.expect(t, strings.contains(wire2, fmt.tprintf(`{{"type":"skill","name":"pstack:poteto-mode","path":"%s/.codex/plugins/cache/pstack-claude/pstack/1.0.0/skills/poteto-mode/SKILL.md"}}`, dir)), wire2)
}

@(test)
test_codex_prompt_suggestion :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("suggestion")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	c: Daemon_Client
	peer := ac_connect(&c)
	if !testing.expect(t, peer >= 0) do return
	defer daemon_client_destroy(&c)
	defer ac_disconnect(&c, peer)
	append(&d.clients, Daemon_Client_Conn{fd = peer})
	defer delete(d.clients)
	cxt_turn(t, &d, dir, "check the build")
	live_begin(&d.jobs[0], "one", model_spec_by_id("codex"))
	if !testing.expect(t, cxt_pump(&d, nil, 10000)) do return
	testing.expect(t, strings.contains(cxt_read(log), "thread/sample"))
	_ = daemon_client_poll(&c)
	if !testing.expect_value(t, len(c.state.threads), 1) do return
	th := &c.state.threads[0]
	testing.expect(t, !th.running && len(th.last_error) == 0)
	testing.expect_value(t, th.suggestion, "Run the tests")
	testing.expect_value(t, len(th.messages), 2)
	testing.expect(t, !daemon_client_apply_line(&c, `{"ev":"prompt_suggestion","thread_id":"t-cx","msg_idx":0,"text":"stale"}`))
	testing.expect_value(t, th.suggestion, "Run the tests")
}

@(test)
test_prompt_suggestion_filter :: proc(t: ^testing.T) {
	for s in ([]string{"", "…", " - ", "one\ntwo", "/clear", "x\ty"}) do testing.expect_value(t, prompt_suggestion_text(s), "")
	testing.expect_value(t, prompt_suggestion_text("  続けて  "), "続けて")
}

// A parent steers a Codex child via diri_send_message, and the turn completes without echoing the
// steered message: no turn/start follows, no dangling steer stays in the child, and the parent is told.
@(test)
test_codex_server_late_tool_steer_no_resend :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // fake wrapper is /bin/sh
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("late-steer")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	d.state.threads[0].parent_id = strings.clone("t-parent")
	d.state.threads[0].turn_by = strings.clone("t-parent")
	append(&d.state.threads, Store_Thread{id = strings.clone("t-parent"), title = strings.clone("Parent"), model_id = strings.clone("codex"), cwd = strings.clone(dir), group_idx = -1})

	cxt_turn(t, &d, dir, "late_steer")
	live_begin(&d.jobs[0], "one", model_spec_by_id("codex"))
	streaming :: proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return len(d.jobs) > 0 && d.jobs[0].codex != nil && len(d.jobs[0].codex.turn_id) > 0 && strings.contains(th.messages[len(th.messages) - 1].text, "Pushing")
	}
	if !testing.expect(t, cxt_pump(&d, streaming, 10_000), "streams") do return

	// Parent sends a tool steer while the turn is running.
	daemon_handle_client_line(&d, -1, `{"op":"send","tool":true,"thread_id":"t-cx","mode":"steer","model_id":"codex","prompt":"STOP, do not push","sender_session_id":"t-parent"}`)
	testing.expect(t, cxt_pump(&d, nil, 10_000), "turn finishes without hanging")

	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, `"method":"turn/steer"`), wire)
	testing.expect_value(t, strings.count(wire, `"method":"turn/start"`), 1)
	th := &d.state.threads[0]
	testing.expect(t, !th.running)
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, th.messages[1].text, "Pushing done.")
	pth := &d.state.threads[1]
	noted := false
	for &m in pth.messages {
		if m.mention.relay && m.mention.agent_only && m.text == AGENT_STEER_UNREAD do noted = true
	}
	testing.expect(t, noted, "parent received unread-steer notice")
}

// /compact is Codex's thread/compact/start, not a prompt; the compaction shows as one step.
@(test)
test_codex_server_compact_command :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("compact")
	defer os.remove_all(dir)

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	th := &d.state.threads[0]
	th.codex_sid = strings.clone("exec-0001")
	th.last_provider = .Codex
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("What is 2+2?")})
	append(&th.messages, Store_Message{model_id = strings.clone("codex"), text = strings.clone("4")})
	cxt_turn(t, &d, dir, "/compact")
	testing.expect(t, cxt_pump(&d, nil), "compaction turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, `"method":"thread/compact/start","params":{"threadId":"exec-0001"}`), wire)
	testing.expect(t, !strings.contains(wire, `"method":"turn/start"`), "not sent as a prompt")
	msg := &th.messages[3]
	testing.expect_value(t, strings.join(msg.steps[:], "|", context.temp_allocator), COMPACTED_LABEL)
	if len(msg.steps) == 1 do testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], 0).status, Step_Status.Done)
	testing.expect_value(t, msg.text, COMPACTED_LABEL)
}

// ── Speed and Persistent (codex_modes.odin) ─────────────────────────────────

@(private = "file")
cxt_log_has :: proc(log, s: string) -> bool {return strings.contains(cxt_read(log), s)}

// The chosen tier goes with the new thread and each turn; once turned off, "default" puts the thread
// back to standard. Never chosen, nothing is sent and Codex's own config decides.
@(test)
test_codex_server_speed_on_the_wire :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	speed_select(.Codex, "")
	defer speed_select(.Codex, "")
	dir, log := cxt_setup("speed")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	th := &d.state.threads[0]
	delete(th.model_id)
	th.model_id = strings.clone("gpt-6.2-sol")

	cxt_turn(t, &d, dir, "plain")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	testing.expect(t, !cxt_log_has(log, `serviceTier`), "never chosen: nothing sent")

	speed_select(.Codex, "priority") // the home page's pick is not this chat's
	chat_speed_set(&d.state.threads[0].speed, "ultrafast")
	delete(d.state.threads[0].codex_sid)
	d.state.threads[0].codex_sid = "" // a new thread
	cxt_turn(t, &d, dir, "fast")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	text := cxt_read(log)
	testing.expect(t, strings.contains(text, `"method":"thread/start","params":{"cwd":`) && strings.contains(text, `"serviceTier":"ultrafast","approvalPolicy"`), "thread/start carries it")
	testing.expect(t, strings.contains(text, `"model":"gpt-6.2-sol","serviceTier":"ultrafast","approvalPolicy"`), "turn/start carries it")

	chat_speed_set(&d.state.threads[0].speed, SPEED_STANDARD)
	cxt_turn(t, &d, dir, "slow")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	text = cxt_read(log)
	testing.expect(t, strings.contains(text, `"method":"thread/resume","params":{"threadId":"thr-2","excludeTurns":true,`) && strings.contains(text, `"serviceTier":"default","approvalPolicy"`), "resume puts it back")
	testing.expect(t, strings.contains(text, `"text":"slow"}],"model":"gpt-6.2-sol","serviceTier":"default","approvalPolicy"`), "and the turn")
	testing.expect_value(t, strings.count(text, `"method":"turn/start"`), 3)
	testing.expect_value(t, d.state.threads[0].last_error, "")
}

// Persistent: the message becomes the goal right after turn/start; when the turn ends with the goal
// still active, the process stays for the turn Codex starts itself, whose reply goes on in the same
// message, and closes when the goal is complete.
@(test)
test_codex_server_persistent_goal :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("goal")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	d.state.threads[0].codex_persistent = true
	cxt_turn(t, &d, dir, "goal")
	testing.expect(t, cxt_pump(&d, nil, 20_000), "both turns end")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, !th.running)
	testing.expect_value(t, th.messages[1].text, "Step one.\n\nStep two.") // two replies, one message
	testing.expect_value(t, th.codex_goal, Codex_Goal.Complete)
	text := cxt_read(log)
	ts := strings.index(text, `"method":"turn/start"`)
	gs := strings.index(text, `"method":"thread/goal/set","params":{"threadId":"thr-1","objective":"goal","status":"active","origin":"user"}`)
	testing.expect(t, ts >= 0 && gs > ts, "the goal follows turn/start")
	testing.expect_value(t, strings.count(text, `"method":"turn/start"`), 1)
}

// Stop pauses the goal before it interrupts, so Codex doesn't take it up again by itself.
@(test)
test_codex_server_persistent_stop_pauses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("goalstop")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	d.state.threads[0].codex_persistent = true
	cxt_turn(t, &d, dir, "goal_stop")
	streaming :: proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return len(d.jobs) > 0 && d.jobs[0].codex != nil && d.jobs[0].codex.goal == .Active && strings.contains(th.messages[len(th.messages) - 1].text, "Working")
	}
	testing.expect(t, cxt_pump(&d, streaming), "streams")
	daemon_stop_thread(&d, "t-cx")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	text := cxt_read(log)
	ps := strings.index(text, `"method":"thread/goal/set","params":{"threadId":"thr-1","status":"paused","origin":"user"}`)
	is := strings.index(text, `"method":"turn/interrupt"`)
	testing.expect(t, ps >= 0 && is > ps, "paused, then interrupted")
	testing.expect_value(t, d.state.threads[0].codex_goal, Codex_Goal.Paused)
	testing.expect_value(t, d.state.threads[0].last_error, "")
}

// Persistent turned off: the chat's paused goal is cleared before the next turn, which then runs
// as any other. A goal Codex refuses (goals turned off) leaves the turn as it is.
@(test)
test_codex_server_persistent_off_and_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("goaloff")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	d.state.threads[0].codex_goal = .Paused
	cxt_turn(t, &d, dir, "after")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	text := cxt_read(log)
	cs := strings.index(text, `"method":"thread/goal/clear","params":{"threadId":"thr-1","origin":"user"}`)
	ts := strings.index(text, `"method":"turn/start"`)
	testing.expect(t, cs >= 0 && ts > cs, "cleared before the turn")
	testing.expect(t, !strings.contains(text, `thread/goal/set`), "no goal without Persistent")
	testing.expect_value(t, d.state.threads[0].codex_goal, Codex_Goal.None)

	d.state.threads[0].codex_persistent = true
	start := time.tick_now()
	cxt_turn(t, &d, dir, "goal_off")
	testing.expect(t, cxt_pump(&d, nil), "turn ends")
	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[len(th.messages) - 1].text, "Plain.")
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, time.duration_milliseconds(time.tick_since(start)) < f64(CODEX_SERVER_GOAL_WAIT_MS), "doesn't wait for a turn that won't come")
}

// The daemon upgrade hands a run over with its speed and goal.
@(test)
test_codex_server_handoff_modes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	j: Daemon_Job
	r := new(Codex_Run)
	j.codex = r
	r.phase = .Turn
	r.service_tier = strings.clone("priority")
	r.persistent = true
	r.goal = .Active
	r.goal_wait_ms = 1234
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"x":1`)
	codex_server_handoff_write(&sb, &j)
	strings.write_byte(&sb, '}')
	codex_server_run_free(&j)
	v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "valid JSON")
	j2: Daemon_Job
	codex_server_handoff_read(v.(json.Object), &j2)
	defer codex_server_run_free(&j2)
	if !testing.expect(t, j2.codex != nil) do return
	testing.expect_value(t, j2.codex.service_tier, "priority")
	testing.expect(t, j2.codex.persistent)
	testing.expect_value(t, j2.codex.goal, Codex_Goal.Active)
	testing.expect_value(t, j2.codex.goal_wait_ms, i64(1234))
}

// ── Plan mode ────────────────────────────────────────────────────────────────

CXT_PLAN_TID :: "t-cx-plan" // its own plan card: the store is shared with the other tests

@(private = "file")
cxt_plan_daemon :: proc(d: ^Daemon, dir: string) -> ^Store_Thread {
	cxt_daemon(d, dir, .Plan)
	th := &d.state.threads[0]
	delete(th.id)
	th.id = strings.clone(CXT_PLAN_TID)
	return th
}

// What the daemon sent: the JSON-RPC requests in the fake's log, in order.
@(private = "file")
cxt_requests :: proc(log, method: string) -> [dynamic]json.Object {
	out := make([dynamic]json.Object, context.temp_allocator)
	rest := cxt_read(log)
	for l in strings.split_lines_iterator(&rest) {
		v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
		if err != .None do continue
		o, ok := v.(json.Object)
		if ok && json_obj_str(o, "method", "") == method do append(&out, o)
	}
	return out
}

@(private = "file")
cxt_params :: proc(o: json.Object) -> json.Object {
	p, _ := o["params"].(json.Object)
	return p
}

// A Plan-mode chat: Codex's Plan collaboration mode on turn/start, the plan streamed into the plan
// card and kept as a step; approving it leaves Plan mode and implements it on a fresh thread that
// thread/prepareApprovedPlan primed, in the default collaboration mode.
@(test)
test_codex_server_plan_mode_and_approval :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("plan")
	defer os.remove_all(dir)
	defer agent_events_clear_thread(CXT_PLAN_TID)

	d: Daemon
	th := cxt_plan_daemon(&d, dir)
	defer cxt_cleanup(&d)

	cxt_turn(t, &d, dir, "plan")
	testing.expect(t, cxt_pump(&d, nil), "plan turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.last_error, "")

	testing.expect_value(t, len(cxt_requests(log, "collaborationMode/list")), 1)
	starts := cxt_requests(log, "thread/start")
	testing.expect_value(t, len(starts), 1)
	if len(starts) == 1 do testing.expect_value(t, json_obj_str(cxt_params(starts[0]), "sandbox", ""), "read-only")
	turns := cxt_requests(log, "turn/start")
	testing.expect_value(t, len(turns), 1)
	if len(turns) == 1 {
		cm, ok := cxt_params(turns[0])["collaborationMode"].(json.Object)
		testing.expect(t, ok, "turn/start carries collaborationMode")
		testing.expect_value(t, json_obj_str(cm, "mode", ""), "plan")
		st, _ := cm["settings"].(json.Object)
		testing.expect_value(t, json_obj_str(st, "model", ""), "gpt-test") // the thread's model: the chat uses Codex's default
		testing.expect_value(t, json_obj_str(st, "reasoning_effort", ""), "medium") // the Plan preset's
		_, null_instr := st["developer_instructions"].(json.Null)
		testing.expect(t, null_instr, "Codex's own Plan instructions")
	}

	// The plan card has the finished plan; the reply keeps it as a step that opens to it.
	ev := agent_events_for_thread(CXT_PLAN_TID)
	testing.expect(t, ev != nil, "plan card")
	if ev != nil {
		testing.expect_value(t, ev.plan, strings.trim_space(CXT_PLAN))
		testing.expect(t, !ev.plan_live, "the plan is final")
		testing.expect_value(t, ev.plan_tool_id, "p1")
	}
	reply := &th.messages[1]
	testing.expect_value(t, reply.text, "")
	found := false
	for s in reply.steps do if s == "Proposed a plan" do found = true
	testing.expect(t, found, "a Proposed a plan step")

	// Approve and implement: the send op takes the plan along (daemon_handle_send).
	plan := strings.clone(ev.plan, context.temp_allocator)
	codex_server_approve_plan(&d, th, model_spec_by_id(th.model_id), plan)
	testing.expect_value(t, th.perm_mode, Perm_Mode.Unset) // the chat's usual mode: Full access by default
	testing.expect_value(t, th.codex_plan, plan)
	testing.expect_value(t, perm_mode_effective(.Codex, perm_mode_for_thread(&d.state, th)), Perm_Mode.Full)

	cxt_turn(t, &d, dir, "Implement the plan.")
	testing.expect_value(t, d.state.threads[0].codex_plan, "") // the turn took it
	testing.expect(t, cxt_pump(&d, nil), "implementation turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-2") // a fresh thread
	testing.expect_value(t, th.messages[3].text, "Got: Implement the plan.")

	testing.expect_value(t, len(cxt_requests(log, "thread/resume")), 0)
	starts = cxt_requests(log, "thread/start")
	testing.expect_value(t, len(starts), 2)
	if len(starts) == 2 {
		testing.expect_value(t, json_obj_str(cxt_params(starts[1]), "sandbox", ""), "danger-full-access")
		testing.expect_value(t, json_obj_str(cxt_params(starts[1]), "approvalsReviewer", ""), codex_server_reviewer(.Full))
	}
	preps := cxt_requests(log, "thread/prepareApprovedPlan")
	testing.expect_value(t, len(preps), 1)
	if len(preps) == 1 {
		testing.expect_value(t, json_obj_str(cxt_params(preps[0]), "threadId", ""), "thr-2")
		testing.expect_value(t, json_obj_str(cxt_params(preps[0]), "markdown", ""), plan)
	}
	turns = cxt_requests(log, "turn/start")
	testing.expect_value(t, len(turns), 2)
	if len(turns) == 2 {
		p := cxt_params(turns[1])
		testing.expect_value(t, json_obj_str(p, "threadId", ""), "thr-2")
		in0, _ := p["input"].(json.Array)
		if len(in0) > 0 do testing.expect_value(t, json_obj_str(in0[0].(json.Object), "text", ""), "Implement the plan.")
		cm, ok := p["collaborationMode"].(json.Object)
		testing.expect(t, ok, "the implementation turn names its mode")
		testing.expect_value(t, json_obj_str(cm, "mode", ""), "default")
		st, _ := cm["settings"].(json.Object)
		_, null_effort := st["reasoning_effort"].(json.Null)
		testing.expect(t, null_effort, "the default mode keeps the chat's own effort")
	}
}

CXT_PLAN :: "### Fix `add()`\n\n1. Change `add(a, b)` to return `a + b`.\n2. Test positive, negative, and zero inputs.\n"

// A plan the server cannot prepare is sent in the prompt itself, on the fresh thread.
@(test)
test_codex_server_approved_plan_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("planfb")
	defer os.remove_all(dir)
	defer agent_events_clear_thread(CXT_PLAN_TID)

	d: Daemon
	th := cxt_plan_daemon(&d, dir)
	defer cxt_cleanup(&d)
	th.codex_sid = strings.clone("thr-1")
	codex_server_approve_plan(&d, th, model_spec_by_id(th.model_id), "1. REFUSE this\n2. Then this")
	cxt_turn(t, &d, dir, "Implement the plan.")
	testing.expect(t, cxt_pump(&d, nil), "fallback turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1") // the log's first thread: no resume of the old one
	testing.expect_value(t, len(cxt_requests(log, "thread/resume")), 0)
	turns := cxt_requests(log, "turn/start")
	testing.expect_value(t, len(turns), 1)
	if len(turns) == 1 {
		in0, _ := cxt_params(turns[0])["input"].(json.Array)
		if len(in0) > 0 do testing.expect_value(t, json_obj_str(in0[0].(json.Object), "text", ""), "Implement this plan:\n\n1. REFUSE this\n2. Then this")
	}
}

// A chat moved out of Plan by hand: its thread, still in plan mode, is set back to default once;
// a chat that never planned sends no collaborationMode at all.
@(test)
test_codex_server_plan_mode_left_by_hand :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("planhand")
	defer os.remove_all(dir)
	defer agent_events_clear_thread(CXT_PLAN_TID)

	d: Daemon
	th := cxt_plan_daemon(&d, dir)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "plan")
	testing.expect(t, cxt_pump(&d, nil), "plan turn finishes")
	th = &d.state.threads[0]
	th.perm_mode = .Auto_Edit
	cxt_turn(t, &d, dir, "go on")
	testing.expect(t, cxt_pump(&d, nil), "second turn finishes")
	cxt_turn(t, &d, dir, "and again")
	testing.expect(t, cxt_pump(&d, nil), "third turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[5].text, "Got: and again")
	testing.expect_value(t, len(cxt_requests(log, "thread/resume")), 2)
	turns := cxt_requests(log, "turn/start")
	testing.expect_value(t, len(turns), 3)
	if len(turns) == 3 {
		cm, ok := cxt_params(turns[1])["collaborationMode"].(json.Object)
		testing.expect(t, ok, "the thread is taken out of plan mode")
		testing.expect_value(t, json_obj_str(cm, "mode", ""), "default")
		_, has := cxt_params(turns[2])["collaborationMode"]
		testing.expect(t, !has, "a thread in default mode is left as it is")
	}
}

@(test)
test_codex_server_collab_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r: Codex_Run
	defer {
		delete(r.model); delete(r.effort); delete(r.plan_effort); delete(r.thread_model); delete(r.thread_collab); delete(r.approved_plan)
	}
	r.mode = .Plan
	r.thread_model = strings.clone("gpt-5")
	testing.expect_value(t, codex_server_collab_json(&r), "") // the server has no Plan mode (older Codex): read-only only

	res, _ := json.parse(transmute([]u8)string(`{"data":[{"name":"Plan","mode":"plan","model":null,"reasoning_effort":"medium"},{"name":"Default","mode":"default","model":null,"reasoning_effort":null}]}`), allocator = context.temp_allocator)
	codex_server_read_modes(&r, res.(json.Object))
	testing.expect(t, r.has_plan_mode)
	testing.expect_value(t, r.plan_effort, "medium")
	testing.expect_value(t, codex_server_collab_json(&r), `{"mode":"plan","settings":{"model":"gpt-5","reasoning_effort":"medium","developer_instructions":null}}`)
	r.model, r.effort = strings.clone("gpt-5-codex"), strings.clone("high") // the chat's own picks win
	testing.expect_value(t, codex_server_collab_json(&r), `{"mode":"plan","settings":{"model":"gpt-5-codex","reasoning_effort":"high","developer_instructions":null}}`)

	r.mode = .Auto_Edit
	testing.expect_value(t, codex_server_collab_json(&r), "")
	r.thread_collab = strings.clone("plan")
	testing.expect_value(t, codex_server_collab_json(&r), `{"mode":"default","settings":{"model":"gpt-5-codex","reasoning_effort":"high","developer_instructions":null}}`)
	delete(r.effort); r.effort = ""
	testing.expect_value(t, codex_server_collab_json(&r), `{"mode":"default","settings":{"model":"gpt-5-codex","reasoning_effort":null,"developer_instructions":null}}`)
	delete(r.thread_collab); r.thread_collab = strings.clone("default")
	testing.expect_value(t, codex_server_collab_json(&r), "")
	r.approved_plan = strings.clone("1. x")
	testing.expect_value(t, codex_server_collab_json(&r), `{"mode":"default","settings":{"model":"gpt-5-codex","reasoning_effort":null,"developer_instructions":null}}`)
	delete(r.model); r.model = ""
	delete(r.thread_model); r.thread_model = ""
	testing.expect_value(t, codex_server_collab_json(&r), "") // nothing names a model

	testing.expect_value(t, codex_server_plan_prompt("1. a", " Implement the plan. "), "Implement the plan.")
	testing.expect_value(t, codex_server_plan_prompt("  1. a\n", ""), "Implement this plan:\n\n1. a")

	testing.expect_value(t, codex_server_plan_cut("### Fix", 0), 0)
	testing.expect_value(t, codex_server_plan_cut("### Fix\n\n1. Ch", 0), 9)
	testing.expect_value(t, codex_server_plan_cut("### Fix\n\n1. Change it\n2", 9), 22)
	testing.expect_value(t, codex_server_plan_cut("### Fix\n", 9), 9)
}

@(test)
test_codex_server_approve_plan_modes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-a"), model_id = strings.clone("codex"), group_idx = -1, perm_mode = .Plan})
	th := &d.state.threads[0]
	codex := model_spec_by_id("codex")

	codex_server_approve_plan(&d, th, codex, "   ")
	testing.expect_value(t, th.perm_mode, Perm_Mode.Plan) // nothing approved
	codex_server_approve_plan(&d, th, model_spec_by_id(DEFAULT_MODEL_ID), "1. x")
	testing.expect_value(t, th.perm_mode, Perm_Mode.Plan) // not Codex: its own path
	testing.expect_value(t, th.codex_plan, "")

	d.state.perm_default = .Plan // the usual mode is Plan too: Auto-edit
	codex_server_approve_plan(&d, th, codex, " 1. x\n")
	testing.expect_value(t, th.perm_mode, Perm_Mode.Auto_Edit)
	testing.expect_value(t, th.codex_plan, "1. x")

	th.perm_mode = .Ask // not in Plan mode: left as it is
	codex_server_approve_plan(&d, th, codex, "1. y")
	testing.expect_value(t, th.perm_mode, Perm_Mode.Ask)
	testing.expect_value(t, th.codex_plan, "1. y")

	delete(th.codex_plan); th.codex_plan = ""
	th.host = strings.clone("box") // a chat on a host runs `codex exec`: just the message, out of Plan
	th.perm_mode = .Plan
	d.state.perm_default = .Unset
	codex_server_approve_plan(&d, th, codex, "1. z")
	testing.expect_value(t, th.perm_mode, Perm_Mode.Unset)
	testing.expect_value(t, th.codex_plan, "")

	p, a := plan_card_approval("codex", "1. z")
	testing.expect_value(t, p, "Implement the plan.")
	testing.expect_value(t, a, "1. z")
	p, a = plan_card_approval(DEFAULT_MODEL_ID, "1. z")
	testing.expect_value(t, p, "Approved. Proceed with the plan.")
	testing.expect_value(t, a, "")
}

// The plan card's Codex items: shown while written, kept only once final.
@(test)
test_codex_proposed_plan_events :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tid :: "t-cx-plan-ev"
	dir := fmt.tprintf("%s/diri-cxs-planev-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	sync.mutex_guard(&g_phone_test_mu) // the phone tests point g_agent_events_dir_override elsewhere
	old := g_agent_events_dir_override
	g_agent_events_dir_override = dir
	defer g_agent_events_dir_override = old
	defer agent_events_clear_thread(tid)

	testing.expect(t, agent_events_line_may_match(.Codex, `{"type":"item.updated","item":{"type":"proposed_plan"}}`))
	live := agent_events_parse_line(.Codex, `{"type":"item.updated","item":{"id":"p1","type":"proposed_plan","text":"### Fix\n\n1. Ch"}}`)
	testing.expect_value(t, len(live), 1)
	if len(live) == 1 {
		testing.expect_value(t, live[0].kind, Agent_Event_Kind.Plan)
		testing.expect(t, live[0].plan_live)
	}
	agent_events_apply(tid, live)
	ev := agent_events_for_thread(tid)
	testing.expect(t, ev != nil && ev.plan_live && ev.plan == "### Fix\n\n1. Ch")
	saved := cxt_read(fmt.tprintf("%s/%s.json", dir, tid))
	testing.expect(t, !strings.contains(saved, `"plan"`), saved) // not kept while written

	done := agent_events_parse_line(.Codex, `{"type":"item.completed","item":{"id":"p1","type":"proposed_plan","text":"### Fix\n\n1. Change it\n"}}`)
	testing.expect_value(t, len(done), 1)
	agent_events_apply(tid, done)
	ev = agent_events_for_thread(tid)
	testing.expect(t, ev != nil && !ev.plan_live && ev.plan == "### Fix\n\n1. Change it")
	saved = cxt_read(fmt.tprintf("%s/%s.json", dir, tid))
	testing.expect(t, strings.contains(saved, `"plan":"### Fix`), saved)
	testing.expect_value(t, len(agent_events_parse_line(.Codex, `{"type":"item.completed","item":{"id":"p1","type":"proposed_plan","text":"  "}}`)), 0)

	agent_events_clear_plan(tid)
	ev = agent_events_for_thread(tid)
	testing.expect(t, ev == nil || (len(ev.plan) == 0 && !ev.plan_live))
}

// Auto is "Approve for me": the thread runs on-request + workspace-write with Codex's reviewer. A
// call the reviewer blocks is refused ("Denied: …") and becomes a card; the turn ends and the server stays
// for it. Allow once sends Codex the review as its core event and, once Codex has it, the retry goes
// as the person's message: the same server runs the next turn, the command is approved and runs.
@(test)
test_codex_server_guardian_blocked_then_approved :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // fake wrapper is /bin/sh
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("guardian")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	d: Daemon
	cxt_daemon(&d, dir, .Auto)
	defer cxt_cleanup(&d)
	// A saved rule for the command must not answer a card the reviewer raised.
	append(&d.state.approval_rules, Approval_Rule{project = strings.clone(dir), tool = strings.clone("Bash"), pattern = strings.clone("rm -rf build"), exact = true})
	cxt_turn(t, &d, dir, "guardian")
	live_begin(&d.jobs[0], "one", model_spec_by_id("codex"))
	ended :: proc(d: ^Daemon) -> bool {return cxt_has_card(d) && !d.state.threads[0].running}
	if !testing.expect(t, cxt_pump(&d, ended, 10_000), "the card waits after the turn") do return

	th := &d.state.threads[0]
	a := &th.tool_approvals[0]
	testing.expect_value(t, a.title, "Run a command")
	testing.expect_value(t, a.detail, "rm -rf build")
	testing.expect_value(t, a.reason, "Blocked: Deletes the build folder, which the task did not ask for.")
	testing.expect_value(t, a.rule_label, "") // Allow once / Deny
	msg := &th.messages[1]
	testing.expect_value(t, msg.text, "Auto-review blocked rm -rf build.")
	blocked := -1
	for st, i in msg.steps do if st == "Denied: Run rm -rf build" do blocked = i
	testing.expect(t, blocked >= 0, fmt.tprintf("blocked step in %v", msg.steps))
	if blocked >= 0 do testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], blocked).status, Step_Status.Denied)
	has_warning := false
	for st in msg.steps do if st == "Auto-review blocked a command." do has_warning = true
	testing.expect(t, has_warning, "the reviewer's warning is a step")
	testing.expect(t, len(d.jobs) == 1 && d.jobs[0].stdin_fd > 0, "the server stays for the card")
	live_tick(&d, &d.jobs[0])
	testing.expect_value(t, d.jobs[0].live.idle_ms, i64(0)) // not closing for being idle
	wire := cxt_read(log)
	testing.expect(t, strings.contains(wire, `"approvalPolicy":"on-request","approvalsReviewer":"guardian_subagent","sandbox":"workspace-write"`), "thread/start: Approve for me")
	testing.expect(t, strings.contains(wire, `"method":"turn/start"`) && strings.contains(wire, `,"approvalPolicy":"on-request","approvalsReviewer":"guardian_subagent"}`), "turn/start: the same reviewer")
	testing.expect(t, !strings.contains(wire, "approveGuardianDeniedAction"), "nothing approved yet")

	cxt_decide(&d, "allow")
	testing.expect(t, cxt_pump(&d, nil, 20_000), "the retry runs and the server closes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, len(th.messages), 4)
	if len(th.messages) == 4 {
		testing.expect(t, th.messages[2].from_user && th.messages[2].text == CODEX_GUARDIAN_RETRY, "the retry is the person's message")
		testing.expect_value(t, th.messages[3].text, "Removed build.")
		testing.expect(t, len(th.messages[1].asked) == 1 && !th.messages[1].asked[0].denied, "allowed, in history")
	}
	wire = cxt_read(log)
	testing.expect_value(t, strings.count(wire, `"method":"thread/start"`), 1) // one server, one thread
	ai := strings.index(wire, `"method":"thread/approveGuardianDeniedAction"`)
	ri := strings.index(wire, CODEX_GUARDIAN_RETRY)
	testing.expect(t, ai >= 0 && ri > ai, "approval first, then the retry")
	if ai < 0 do return
	line := wire[strings.last_index_byte(wire[:ai], '\n') + 1:]
	line = line[:strings.index_byte(line, '\n')]
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if !testing.expect(t, err == .None, line) do return
	p, _ := v.(json.Object)["params"].(json.Object)
	ev, _ := p["event"].(json.Object)
	act, _ := ev["action"].(json.Object)
	testing.expect_value(t, json_obj_str(p, "threadId", ""), "thr-1")
	testing.expect_value(t, json_obj_str(ev, "id", ""), "rv1")
	testing.expect_value(t, json_obj_str(ev, "turn_id", ""), "turn-1")
	testing.expect_value(t, json_obj_str(ev, "target_item_id", ""), "c7")
	testing.expect_value(t, json_obj_str(ev, "status", ""), "denied")
	testing.expect_value(t, json_obj_str(ev, "risk_level", ""), "high")
	testing.expect_value(t, json_obj_str(ev, "decision_source", ""), "agent")
	testing.expect_value(t, json_obj_i64(ev, "completed_at_ms", 0), i64(2))
	testing.expect_value(t, json_obj_str(act, "type", ""), "command")
	testing.expect_value(t, json_obj_str(act, "source", ""), "unified_exec")
	testing.expect_value(t, json_obj_str(act, "command", ""), "/bin/zsh -lc 'rm -rf build'")
}

// Blocked while the turn still runs: Allow once approves it and steers the retry into that turn; a
// reviewed network call that was approved shows as its own finished step.
@(test)
test_codex_server_guardian_steer_and_network_step :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("guardian-steer")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	d: Daemon
	cxt_daemon(&d, dir, .Unset) // the default is Auto
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "guardian_steer")
	live_begin(&d.jobs[0], "one", model_spec_by_id("codex"))
	if !testing.expect(t, cxt_pump(&d, cxt_has_card, 10_000), "the card comes up mid-turn") do return
	th := &d.state.threads[0]
	testing.expect(t, th.running, "the turn still runs")
	msg := &th.messages[1]
	net := -1
	for st, i in msg.steps do if st == "Reach example.com" do net = i
	testing.expect(t, net >= 0, fmt.tprintf("network step in %v", msg.steps))
	if net >= 0 do testing.expect_value(t, step_meta_at(msg.steps[:], msg.step_meta[:], net).status, Step_Status.Done)

	cxt_decide(&d, "allow")
	testing.expect(t, cxt_pump(&d, nil, 20_000), "the turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	saw_retry, saw_done := false, false
	for &m in th.messages {
		if m.from_user && m.text == CODEX_GUARDIAN_RETRY do saw_retry = true
		if strings.contains(m.text, "Removed build.") do saw_done = true
	}
	testing.expect(t, saw_retry && saw_done, "steered retry and its result")
	wire := cxt_read(log)
	ai := strings.index(wire, `"method":"thread/approveGuardianDeniedAction"`)
	si := strings.index(wire, `"method":"turn/steer"`)
	testing.expect(t, ai >= 0 && si > ai, "approval first, then the steer")
	testing.expect_value(t, strings.count(wire, `"method":"turn/start"`), 1)
}

// Deny keeps the block: Codex is sent nothing, and the idle server then closes as usual.
@(test)
test_codex_server_guardian_denied_stays_blocked :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("guardian-deny")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	d: Daemon
	cxt_daemon(&d, dir, .Auto)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "guardian")
	live_begin(&d.jobs[0], "one", model_spec_by_id("codex"))
	ended :: proc(d: ^Daemon) -> bool {return cxt_has_card(d) && !d.state.threads[0].running}
	if !testing.expect(t, cxt_pump(&d, ended, 10_000), "the card waits") do return
	cxt_decide(&d, "deny")
	closes :: proc(d: ^Daemon) -> bool {
		for &j in d.jobs do live_tick(d, &j)
		return len(d.jobs) == 0
	}
	testing.expect(t, cxt_pump(&d, closes, 10_000), "the idle server closes")
	th := &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 2)
	testing.expect(t, len(th.messages[1].asked) == 1 && th.messages[1].asked[0].denied, "denied, in history")
	testing.expect_value(t, th.last_error, "")
	wire := cxt_read(log)
	testing.expect(t, !strings.contains(wire, "approveGuardianDeniedAction") && !strings.contains(wire, CODEX_GUARDIAN_RETRY), "nothing sent")
}

// Every v2 review action becomes the core event Codex takes back (shapes checked against
// codex-cli 0.172's app-server). CODEX_GUARDIAN_EVENTS=<file> writes them, one per line, to check
// against another Codex: send each as thread/approveGuardianDeniedAction's "event".
@(test)
test_codex_server_guardian_event_shapes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]string{
		`{"reviewId":"r1","turnId":"t1","targetItemId":"c1","startedAtMs":5,"completedAtMs":9,"decisionSource":"agent","review":{"status":"timedOut","riskLevel":null,"userAuthorization":"unknown","rationale":null},"action":{"type":"command","source":"unifiedExec","command":"echo HelloWorld","cwd":"/tmp/My Proj"}}`,
		`{"reviewId":"r2","turnId":"t1","startedAtMs":5,"review":{"status":"denied"},"action":{"type":"execve","source":"shell","program":"/bin/rm","argv":["rm","-rf","Build"],"cwd":"/tmp"}}`,
		`{"reviewId":"r3","turnId":"t1","targetItemId":"p1","startedAtMs":5,"review":{"status":"denied"},"action":{"type":"writeStdin","approvalId":"a1","processId":"77","stdin":"y\n","cwd":"/tmp/My Proj"}}`,
		`{"reviewId":"r4","turnId":"t1","startedAtMs":5,"review":{"status":"denied"},"action":{"type":"applyPatch","cwd":"/tmp","files":["/tmp/A.md","/tmp/b.md"]}}`,
		`{"reviewId":"r5","turnId":"t1","targetItemId":null,"startedAtMs":5,"review":{"status":"denied"},"action":{"type":"networkAccess","target":"socks://x","host":"x.com","protocol":"socks5Tcp","port":1080}}`,
		`{"reviewId":"r6","turnId":"t1","startedAtMs":5,"review":{"status":"denied"},"action":{"type":"mcpToolCall","server":"diri","toolName":"diri_send_keys","connectorId":null,"connectorName":null,"toolTitle":"Send keys"}}`,
		`{"reviewId":"r7","turnId":"t1","startedAtMs":5,"review":{"status":"denied"},"action":{"type":"requestPermissions","reason":"Needs the cache","permissions":{"network":{"enabled":true},"fileSystem":{"globScanMaxDepth":2,"entries":[{"access":"write","path":{"type":"special","value":{"kind":"project_roots","subpath":null}}}]}}}}`,
	}
	out := strings.builder_make(context.temp_allocator)
	got := make([dynamic]json.Object, 0, len(cases), context.temp_allocator)
	for c in cases {
		v, err := json.parse_string(c, allocator = context.temp_allocator) // numbers as floats, as the daemon reads them
		testing.expect(t, err == .None, c)
		s := codex_server_guardian_event(v.(json.Object))
		strings.write_string(&out, s)
		strings.write_byte(&out, '\n')
		ev, perr := json.parse_string(s, allocator = context.temp_allocator)
		testing.expect(t, perr == .None, s)
		append(&got, ev.(json.Object))
	}
	act :: proc(o: json.Object) -> json.Object {a, _ := o["action"].(json.Object); return a}
	testing.expect_value(t, json_obj_str(got[0], "status", ""), "timed_out")
	testing.expect_value(t, json_obj_str(got[0], "user_authorization", ""), "unknown")
	testing.expect_value(t, json_obj_i64(got[0], "started_at_ms", 0), i64(5))
	testing.expect_value(t, json_obj_str(act(got[0]), "source", ""), "unified_exec")
	testing.expect_value(t, json_obj_str(act(got[0]), "command", ""), "echo HelloWorld") // text untouched
	testing.expect_value(t, json_obj_str(act(got[0]), "cwd", ""), "/tmp/My Proj")
	_, has_target := got[1]["target_item_id"].(json.Null)
	testing.expect(t, has_target, "no target: null")
	testing.expect_value(t, json_obj_str(act(got[1]), "type", ""), "execve")
	testing.expect_value(t, json_obj_str(act(got[2]), "type", ""), "write_stdin")
	testing.expect_value(t, json_obj_str(act(got[2]), "process_id", ""), "77")
	testing.expect_value(t, json_obj_str(act(got[2]), "approval_id", ""), "a1")
	testing.expect_value(t, json_obj_str(act(got[2]), "cwd", ""), "file:///tmp/My%20Proj")
	testing.expect_value(t, json_obj_str(act(got[3]), "type", ""), "apply_patch")
	testing.expect_value(t, json_obj_str(act(got[4]), "type", ""), "network_access")
	testing.expect_value(t, json_obj_str(act(got[4]), "protocol", ""), "socks5_tcp")
	testing.expect(t, strings.contains(strings.to_string(out), `"port":1080`), "integers stay integers")
	testing.expect(t, !strings.contains(strings.to_string(out), ".0"), "Codex refuses 5.0 for an integer")
	testing.expect_value(t, json_obj_str(act(got[5]), "tool_name", ""), "diri_send_keys")
	testing.expect_value(t, json_obj_str(act(got[5]), "tool_title", ""), "Send keys")
	perms, _ := act(got[6])["permissions"].(json.Object)
	fs, _ := perms["file_system"].(json.Object)
	testing.expect_value(t, json_obj_i64(fs, "glob_scan_max_depth", 0), i64(2))
	entries, _ := fs["entries"].(json.Array)
	if testing.expect(t, len(entries) == 1) {
		path, _ := entries[0].(json.Object)["path"].(json.Object)
		val, _ := path["value"].(json.Object)
		testing.expect_value(t, json_obj_str(val, "kind", ""), "project_roots")
	}
	if dump, ok := os.lookup_env("CODEX_GUARDIAN_EVENTS", context.temp_allocator); ok && len(dump) > 0 {
		_ = os.write_entire_file(dump, transmute([]u8)strings.to_string(out))
	}
}

// Codex moving a turn to another model: the reply names the model that wrote it, a reroute of
// another turn is ignored, and the session still asks for the model the person picked.
@(test)
test_codex_server_model_rerouted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("reroute")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	th := &d.state.threads[0]
	delete(th.model_id)
	th.model_id = strings.clone("gpt-6.3-astra")

	cxt_turn(t, &d, dir, "reroute")
	testing.expect(t, cxt_pump(&d, nil), "rerouted turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, len(th.messages), 2)
	testing.expect_value(t, th.messages[1].text, "Rerouted.")
	testing.expect_value(t, th.messages[1].model_id, "gpt-6.2-sol")
	testing.expect_value(t, th.messages[0].model_id, "gpt-6.3-astra") // the prompt keeps what was asked for
	testing.expect_value(t, th.model_id, "gpt-6.3-astra")

	// The next turn asks for the picked model again, and its reply is that model's.
	cxt_turn(t, &d, dir, "again")
	testing.expect(t, cxt_pump(&d, nil), "second turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, len(th.messages), 4)
	testing.expect_value(t, th.messages[3].text, "Got: again")
	testing.expect_value(t, th.messages[3].model_id, "gpt-6.3-astra")
	testing.expect_value(t, th.messages[1].model_id, "gpt-6.2-sol") // the earlier reply stays rerouted
	wire := cxt_read(log)
	last_start := wire[max(0, strings.last_index(wire, `"method":"turn/start"`)):]
	testing.expect(t, strings.contains(last_start, `"model":"gpt-6.3-astra"`), last_start)
	testing.expect(t, !strings.contains(wire, `"model":"gpt-6.2-sol"`), wire)

	// The persisted state carries the model that wrote it.
	sb := strings.builder_make(context.temp_allocator)
	store_message_write_json(&sb, &th.messages[1])
	testing.expect(t, strings.contains(strings.to_string(sb), `"model_id":"gpt-6.2-sol"`), strings.to_string(sb))
}

// ── Native thread/revert and thread/fork ─────────────────────────────────────

// Runs a turn on a chosen thread index (not only threads[0]) against the fake app-server.
@(private = "file")
cxt_turn_at :: proc(t: ^testing.T, d: ^Daemon, tidx: int, dir, prompt: string) {
	th := &d.state.threads[tidx]
	spec := model_spec_by_id(th.model_id)
	fresh := acp_launch_prepare(th, spec, prompt, nil)
	effective := build_effective_prompt(th, .Codex, prompt, context.temp_allocator)
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone(prompt)})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	th.running = true
	argv := codex_server_argv(nil, th.perm_mode)
	argv[0] = strings.clone_to_cstring(fmt.tprintf("%s/codex", dir), context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = len(th.messages) - 1, provider = .Codex, model_id = strings.clone(th.model_id), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	codex_server_job_begin(d, &d.jobs[len(d.jobs) - 1], spec, effective, fresh, th.cwd, nil, th.perm_mode)
}

// Rewinding a Codex thread keeps codex_sid, locates beforeTurnId via thread/turns/list, calls
// thread/revert, and sends the edited prompt directly on the same native thread without handoff.
@(test)
test_codex_server_native_revert_and_turn_ids :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("revert")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)

	cxt_turn(t, &d, dir, "one")
	testing.expect(t, cxt_pump(&d, nil), "turn 1")
	cxt_turn(t, &d, dir, "two")
	testing.expect(t, cxt_pump(&d, nil), "turn 2")
	cxt_turn(t, &d, dir, "three")
	testing.expect(t, cxt_pump(&d, nil), "turn 3")

	th := &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.messages[1].codex_turn_id, "turn-1")
	testing.expect_value(t, th.messages[3].codex_turn_id, "turn-2")
	testing.expect_value(t, th.messages[5].codex_turn_id, "turn-3")

	// Edit/retry prompt 2 (keep 2: keep turn-1, drop turn-2 and turn-3).
	store_thread_rewind(th, 2)
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "turn-1")
	testing.expect_value(t, th.codex_revert_turns, 2)

	// Persist and reload through state.json before running the reverted turn.
	state_path := fmt.tprintf("%s/state.json", dir)
	testing.expect(t, store_state_save_atomic(state_path, &d.state), "save state")
	reloaded: Store_State
	defer store_state_destroy(&reloaded)
	testing.expect(t, store_state_load(state_path, &reloaded), "load state")
	testing.expect_value(t, reloaded.threads[0].codex_sid, "thr-1")
	testing.expect_value(t, reloaded.threads[0].codex_revert_to_turn_id, "turn-1")
	testing.expect_value(t, reloaded.threads[0].codex_revert_turns, 2)
	testing.expect_value(t, reloaded.threads[0].messages[1].codex_turn_id, "turn-1")

	// Next turn resumes thr-1, reverts before turn-2, and sends only the new prompt (no handoff).
	cxt_turn(t, &d, dir, "history? two-edited")
	testing.expect(t, cxt_pump(&d, nil), "reverted turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.codex_revert_turns, 0)
	testing.expect_value(t, th.messages[3].text, "History:[turn-1] Got: history? two-edited")
	testing.expect_value(t, th.messages[3].codex_turn_id, "turn-4")

	lists := cxt_requests(log, "thread/turns/list")
	reverts := cxt_requests(log, "thread/revert")
	starts := cxt_requests(log, "thread/start")
	turns := cxt_requests(log, "turn/start")
	testing.expect_value(t, len(starts), 1) // same native thread, never restarted
	testing.expect_value(t, len(lists), 1)
	if len(lists) == 1 {
		lp := cxt_params(lists[0])
		testing.expect_value(t, json_obj_str(lp, "threadId", ""), "thr-1")
		testing.expect_value(t, json_obj_str(lp, "sortDirection", ""), "desc")
		testing.expect_value(t, json_obj_str(lp, "itemsView", ""), "summary")
		testing.expect_value(t, json_obj_int(lp, "limit", 0), 3) // expected(2) + 1
	}
	testing.expect_value(t, len(reverts), 1)
	if len(reverts) == 1 {
		rp := cxt_params(reverts[0])
		testing.expect_value(t, json_obj_str(rp, "threadId", ""), "thr-1")
		testing.expect_value(t, json_obj_str(rp, "beforeTurnId", ""), "turn-2")
	}
	if len(turns) == 4 {
		in0, _ := cxt_params(turns[3])["input"].(json.Array)
		if len(in0) > 0 do testing.expect_value(t, json_obj_str(in0[0].(json.Object), "text", ""), "history? two-edited")
	}
}

// Multi-page thread/turns/list pagination finds kept_turn_id across pages, and retrying when
// kept_turn_id is already the newest turn is an idempotent no-op (zero thread/revert calls).
@(test)
test_codex_server_revert_pagination_and_idempotent_retry :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("revpage")
	defer os.remove_all(dir)
	// Force page size 2 in the fake wrapper so 6 turns require 3 pages.
	wrapper := fmt.tprintf("%s/codex", dir)
	script := fmt.tprintf("%s/fake_codex_app_server.py", dir)
	_ = os.write_entire_file(wrapper, fmt.tprintf("#!/bin/sh\nCODEX_FAKE_PAGE_SIZE=2 CODEX_FAKE_LOG='%s' exec /usr/bin/python3 '%s'\n", log, script))
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)

	for i in 1 ..= 6 {
		cxt_turn(t, &d, dir, fmt.tprintf("msg-%d", i))
		testing.expect(t, cxt_pump(&d, nil), "turn finishes")
	}
	th := &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.messages[1].codex_turn_id, "turn-1")

	// Rewind all the way back to turn-1 (drops turn-2..turn-6 across 3 pages of size 2).
	store_thread_rewind(th, 2)
	testing.expect_value(t, th.codex_revert_to_turn_id, "turn-1")
	testing.expect_value(t, th.codex_revert_turns, 5)

	cxt_turn(t, &d, dir, "history? after-paged")
	testing.expect(t, cxt_pump(&d, nil), "paged revert turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.messages[3].text, "History:[turn-1] Got: history? after-paged")
	testing.expect_value(t, th.messages[3].codex_turn_id, "turn-7")
	testing.expect_value(t, len(cxt_requests(log, "thread/turns/list")), 3) // 6 turns / 2 per page = 3 pages
	reverts := cxt_requests(log, "thread/revert")
	testing.expect_value(t, len(reverts), 1)
	if len(reverts) == 1 do testing.expect_value(t, json_obj_str(cxt_params(reverts[0]), "beforeTurnId", ""), "turn-2")

	// Idempotent retry: simulate pending revert pointing to turn-7, which is ALREADY newest on server.
	th.codex_revert_to_turn_id = strings.clone("turn-7")
	th.codex_revert_turns = 1
	cxt_turn(t, &d, dir, "history? idempotent")
	testing.expect(t, cxt_pump(&d, nil), "idempotent turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.codex_revert_turns, 0)
	testing.expect_value(t, th.messages[5].text, "History:[turn-1,turn-7] Got: history? idempotent")
	// One extra list call, ZERO extra revert calls!
	testing.expect_value(t, len(cxt_requests(log, "thread/turns/list")), 4)
	testing.expect_value(t, len(cxt_requests(log, "thread/revert")), 1)
}

// Pre-upgrade thread without codex_turn_id on messages still reverts cleanly by turn count.
@(test)
test_codex_server_revert_count_fallback_legacy :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("revcount")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)

	cxt_turn(t, &d, dir, "first")
	testing.expect(t, cxt_pump(&d, nil), "turn 1")
	cxt_turn(t, &d, dir, "second")
	testing.expect(t, cxt_pump(&d, nil), "turn 2")
	cxt_turn(t, &d, dir, "third")
	testing.expect(t, cxt_pump(&d, nil), "turn 3")

	th := &d.state.threads[0]
	for &m in th.messages {
		delete(m.codex_turn_id)
		m.codex_turn_id = ""
	}
	store_thread_rewind(th, 2)
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.codex_revert_turns, 2)

	cxt_turn(t, &d, dir, "history? count-reverted")
	testing.expect(t, cxt_pump(&d, nil), "count revert finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_turns, 0)
	testing.expect_value(t, th.messages[3].text, "History:[turn-1] Got: history? count-reverted")
	testing.expect_value(t, len(cxt_requests(log, "thread/revert")), 1)
	testing.expect_value(t, len(cxt_requests(log, "thread/start")), 1)
}

// Revert failures (RPC error, repeated pagination cursor, missing kept_turn_id, gone rollout)
// fall back cleanly to a fresh session with handoff context so a turn never gets stuck.
@(test)
test_codex_server_revert_error_and_loop_fallbacks :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	cases := [?][2]string{
		{"thr-revert-fail", "turn-1"}, // thread/revert RPC error
		{"thr-list-fail", "turn-1"},   // thread/turns/list RPC error
		{"thr-loop-cursor", "turn-1"}, // repeated cursor loop guard
		{"thr-missing", "turn-999"},   // kept_turn_id not found in thread
		{"gone-99", "turn-1"},         // thread/resume fails (rollout gone)
	}
	for tc in cases {
		dir, log := cxt_setup(tc[0])
		defer os.remove_all(dir)
		// Seed thr-revert-fail / thr-missing with two turns in the fake's state file.
		if tc[0] == "thr-revert-fail" || tc[0] == "thr-missing" {
			_ = os.write_entire_file(fmt.tprintf("%s.state.json", log), fmt.tprintf(`{{"threads":{{"%s":{{"turns":["turn-1","turn-2"],"next_turn":2}}}},"next_thread":0}}`, tc[0]))
		}
		d: Daemon
		cxt_daemon(&d, dir, .Auto_Edit)
		defer cxt_cleanup(&d)
		th := &d.state.threads[0]
		th.codex_sid = strings.clone(tc[0])
		th.last_provider = .Codex
		th.codex_revert_to_turn_id = strings.clone(tc[1])
		th.codex_revert_turns = 1
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("codex"), text = strings.clone("Keep this context")})
		append(&th.messages, Store_Message{model_id = strings.clone("codex"), text = strings.clone("Kept reply"), codex_turn_id = strings.clone(tc[1])})

		cxt_turn(t, &d, dir, "retry prompt")
		testing.expectf(t, cxt_pump(&d, nil, 15_000), "%s: fallback turn finishes", tc[0])
		th = &d.state.threads[0]
		testing.expectf(t, len(th.last_error) == 0, "%s: no error, got %q", tc[0], th.last_error)
		testing.expectf(t, th.codex_sid != tc[0] && len(th.codex_sid) > 0, "%s: switched to fresh thread, got %q", tc[0], th.codex_sid)
		testing.expect_value(t, th.codex_revert_to_turn_id, "")
		testing.expect_value(t, th.codex_revert_turns, 0)
		testing.expect_value(t, th.messages[3].text, "Got: retry prompt")
		wire := cxt_read(log)
		testing.expectf(t, strings.contains(wire, `"method":"thread/start"`), "%s: fell back to thread/start", tc[0])
		testing.expectf(t, strings.contains(wire, "Keep this context"), "%s: fresh thread got handoff history", tc[0])
		if tc[0] == "thr-loop-cursor" {
			// Stopped immediately on repeated cursor instead of looping forever.
			testing.expect_value(t, len(cxt_requests(log, "thread/turns/list")), 2)
		}
	}
}

// Native thread/fork for mode:"fork": forks mid-thread via lastTurnId without touching the parent,
// trims legacy forks via thread/revert on the new thread, and falls back to handoff on error.
@(test)
test_codex_server_native_fork_and_fallback :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("fork")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)

	cxt_turn(t, &d, dir, "first")
	testing.expect(t, cxt_pump(&d, nil), "turn 1")
	cxt_turn(t, &d, dir, "second")
	testing.expect(t, cxt_pump(&d, nil), "turn 2")
	testing.expect_value(t, d.state.threads[0].codex_sid, "thr-1")

	// Fork mid-thread at keep=2 (through turn-1).
	nt := store_thread_branch_clone(&d.state.threads[0], 2, "t-fork", "Codex (fork)")
	append(&d.state.threads, nt)
	testing.expect_value(t, d.state.threads[1].codex_sid, "")
	testing.expect_value(t, d.state.threads[1].codex_fork_from_sid, "thr-1")
	testing.expect_value(t, d.state.threads[1].codex_fork_last_turn_id, "turn-1")

	cxt_turn_at(t, &d, 1, dir, "history? forked-q")
	testing.expect(t, cxt_pump(&d, nil), "fork turn finishes")
	ft := &d.state.threads[1]
	testing.expect_value(t, ft.last_error, "")
	testing.expect(t, len(ft.codex_sid) > 0 && ft.codex_sid != "thr-1", "fork got its own thread id")
	testing.expect_value(t, ft.codex_fork_from_sid, "")
	testing.expect_value(t, ft.codex_fork_last_turn_id, "")
	testing.expect_value(t, ft.messages[3].text, "History:[turn-1] Got: history? forked-q")
	forks := cxt_requests(log, "thread/fork")
	testing.expect_value(t, len(forks), 1)
	if len(forks) == 1 {
		fp := cxt_params(forks[0])
		testing.expect_value(t, json_obj_str(fp, "threadId", ""), "thr-1")
		testing.expect_value(t, json_obj_str(fp, "lastTurnId", ""), "turn-1")
		testing.expect(t, json_obj_bool(fp, "excludeTurns", false), "excludeTurns")
	}
	// Parent still has both turn-1 and turn-2 untouched!
	cxt_turn_at(t, &d, 0, dir, "history? parent-still-intact")
	testing.expect(t, cxt_pump(&d, nil), "parent turn finishes")
	testing.expect_value(t, d.state.threads[0].messages[5].text, "History:[turn-1,turn-2] Got: history? parent-still-intact")

	// Legacy mid-thread fork without recorded codex_turn_id: thread/fork then thread/revert on the fork.
	legacy_src := store_thread_branch_clone(&d.state.threads[0], 4, "t-leg-src", "Legacy src")
	legacy_src.codex_sid = strings.clone("thr-1")
	for &m in legacy_src.messages {
		delete(m.codex_turn_id)
		m.codex_turn_id = ""
	}
	leg_idx := len(d.state.threads)
	leg_fork := store_thread_branch_clone(&legacy_src, 2, "t-leg-fork", "Legacy (fork)")
	store_thread_destroy(&legacy_src)
	testing.expect_value(t, leg_fork.codex_fork_from_sid, "thr-1")
	testing.expect_value(t, leg_fork.codex_fork_last_turn_id, "")
	testing.expect_value(t, leg_fork.codex_revert_turns, 1)
	append(&d.state.threads, leg_fork)
	cxt_turn_at(t, &d, leg_idx, dir, "history? legacy-fork-trimmed")
	testing.expect(t, cxt_pump(&d, nil), "legacy fork turn finishes")
	lf := &d.state.threads[leg_idx]
	testing.expect_value(t, lf.last_error, "")
	testing.expect(t, len(lf.codex_sid) > 0 && lf.codex_sid != "thr-1")
	testing.expect_value(t, lf.codex_fork_from_sid, "")
	testing.expect_value(t, lf.codex_revert_turns, 0)
	// thr-1 had [turn-1, turn-2, turn-3]; trimming 1 turn on the fork leaves [turn-1, turn-2].
	testing.expect_value(t, lf.messages[3].text, "History:[turn-1,turn-2] Got: history? legacy-fork-trimmed")

	// Fallback when thread/fork fails or echoes parent id.
	for bad_sid in ([2]string{"thr-fork-fail", "thr-fork-same"}) {
		idx := len(d.state.threads)
		bad := Store_Thread{
			id = strings.clone(fmt.tprintf("t-%s", bad_sid)), title = strings.clone("Bad fork"),
			cwd = strings.clone(dir), model_id = strings.clone("codex"), group_idx = -1,
			perm_mode = .Auto_Edit, last_provider = .Codex,
			codex_fork_from_sid = strings.clone(bad_sid), codex_fork_last_turn_id = strings.clone("turn-1"),
		}
		append(&bad.messages, Store_Message{from_user = true, model_id = strings.clone("codex"), text = strings.clone("Fork context")})
		append(&bad.messages, Store_Message{model_id = strings.clone("codex"), text = strings.clone("Fork reply"), codex_turn_id = strings.clone("turn-1")})
		append(&d.state.threads, bad)
		cxt_turn_at(t, &d, idx, dir, "after-fail")
		testing.expect(t, cxt_pump(&d, nil), "fork fallback finishes")
		res := &d.state.threads[idx]
		testing.expect_value(t, res.last_error, "")
		testing.expect(t, len(res.codex_sid) > 0 && res.codex_sid != bad_sid, "got fresh thread id")
		testing.expect_value(t, res.codex_fork_from_sid, "")
		testing.expect_value(t, res.codex_fork_last_turn_id, "")
		testing.expect_value(t, res.messages[3].text, "Got: after-fail")
		testing.expect(t, strings.contains(cxt_read(log), "Fork context"), "fallback carried handoff context")
	}
}

// End-to-end daemon `branch_thread` op for both rewind (edit/retry) and fork on a Codex thread,
// verifying undo snapshot isolation and native Codex session preservation through daemon_launch_thread_turn.
@(test)
test_codex_server_branch_thread_op_end_to_end :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("branchop")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	g_ask_agent_bin_override[.Codex] = fmt.tprintf("%s/codex", dir)
	defer g_ask_agent_bin_override[.Codex] = ""

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer {
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
		cxt_cleanup(&d)
	}

	cxt_turn(t, &d, dir, "first")
	testing.expect(t, cxt_pump(&d, nil), "turn 1")
	cxt_turn(t, &d, dir, "second")
	testing.expect(t, cxt_pump(&d, nil), "turn 2")
	testing.expect_value(t, d.state.threads[0].codex_sid, "thr-1")
	testing.expect_value(t, d.state.threads[0].messages[1].codex_turn_id, "turn-1")
	testing.expect_value(t, d.state.threads[0].messages[3].codex_turn_id, "turn-2")

	// Daemon op: branch_thread rewind (edit turn 2 in place).
	daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-cx","mode":"rewind","keep":2,"prompt":"history? edited-2","model_id":"codex"}`)
	testing.expect_value(t, len(d.closed_undo), 1)
	if len(d.closed_undo) == 1 {
		// Pre-rewind undo snapshot must NOT lazily fork off the reverted thr-1.
		testing.expect_value(t, d.closed_undo[0].thread.codex_fork_from_sid, "")
		testing.expect_value(t, d.closed_undo[0].thread.codex_sid, "")
	}
	testing.expect(t, cxt_pump(&d, nil), "branch_thread rewind turn finishes")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.codex_revert_turns, 0)
	testing.expect_value(t, th.messages[3].text, "History:[turn-1] Got: history? edited-2")
	testing.expect_value(t, th.messages[3].codex_turn_id, "turn-3")
	testing.expect_value(t, len(cxt_requests(log, "thread/revert")), 1)
	testing.expect_value(t, len(cxt_requests(log, "thread/start")), 1)

	// Daemon op: branch_thread fork at keep=4 (pinned to turn-3) and send immediately.
	daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-cx","mode":"fork","keep":4,"new_thread_id":"t-cx-fork","prompt":"history? fork-q","model_id":"codex"}`)
	testing.expect(t, cxt_pump(&d, nil), "branch_thread fork turn finishes")
	fi := store_find_thread(&d.state, "t-cx-fork")
	if !testing.expect(t, fi >= 0, "forked thread created") do return
	ft := &d.state.threads[fi]
	testing.expect_value(t, ft.last_error, "")
	testing.expect(t, len(ft.codex_sid) > 0 && ft.codex_sid != "thr-1", "fork got new native codex thread")
	testing.expect_value(t, ft.codex_fork_from_sid, "")
	testing.expect_value(t, ft.messages[5].text, "History:[turn-1,turn-3] Got: history? fork-q")
	testing.expect_value(t, len(cxt_requests(log, "thread/fork")), 1)
}

// Writer-lock conflict on thread/resume (e.g. a superseded app-server releasing its lock) retries
// cleanly and completes native thread/revert without falling back to a fresh session; also verifies
// branch_thread supersedes an idle thread/sample job instead of dropping the rewind.
@(test)
test_codex_server_writer_conflict_retry_and_sample_supersede :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("writer-retry")
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s.state.json", log), `{"threads":{"thr-writer-busy":{"turns":["turn-1","turn-2"],"next_turn":2}},"next_thread":0}`)

	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	th := &d.state.threads[0]
	th.codex_sid = strings.clone("thr-writer-busy")
	th.last_provider = .Codex
	th.codex_revert_to_turn_id = strings.clone("turn-1")
	th.codex_revert_turns = 1
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("codex"), text = strings.clone("Keep me")})
	append(&th.messages, Store_Message{model_id = strings.clone("codex"), text = strings.clone("Kept"), codex_turn_id = strings.clone("turn-1")})

	cxt_turn(t, &d, dir, "history? after-lock-release")
	testing.expect(t, cxt_pump(&d, nil, 15_000), "retried resume + revert finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.codex_sid, "thr-writer-busy") // preserved, no fresh fallback!
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, th.messages[3].text, "History:[turn-1] Got: history? after-lock-release")
	testing.expect_value(t, len(cxt_requests(log, "thread/resume")), 2) // 1 conflict + 1 success
	testing.expect_value(t, len(cxt_requests(log, "thread/revert")), 1)
	testing.expect_value(t, len(cxt_requests(log, "thread/start")), 0)

	// Idle thread/sample job must be superseded by branch_thread so immediate edit/retry works.
	sample_job := Daemon_Job{thread_id = strings.clone(th.id), provider = .Codex, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	sample_job.live.idle = true
	sample_job.codex = new(Codex_Run)
	sample_job.codex.sample_id = 42
	append(&d.jobs, sample_job)
	defer {
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
	}
	daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-cx","mode":"rewind","keep":2}`)
	testing.expect_value(t, len(d.jobs), 0)
	testing.expect_value(t, len(d.state.threads[0].messages), 2)
	testing.expect_value(t, d.state.threads[0].codex_sid, "thr-writer-busy")
	testing.expect_value(t, d.state.threads[0].codex_revert_to_turn_id, "turn-1")
}

when ODIN_OS == .Darwin {
// Headless Metal visual end-to-end check: drives real app_frame + real daemon + fake codex
// app-server across Edit (native thread/revert) and Fork (native thread/fork).
// DIRI_CODEX_REVERT_PNG=<dir> writes PNG screenshots for visual inspection.
@(test)
test_codex_revert_visual_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	png, has_png := os.lookup_env("DIRI_CODEX_REVERT_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)

	dir_t, log_t := cxt_setup("visual")
	dir, log := strings.clone(dir_t), strings.clone(log_t)
	defer {os.remove_all(dir); delete(dir); delete(log)}
	home := fmt.aprintf("%s/home", dir)
	repo := fmt.aprintf("%s/parser", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(repo)
	defer {delete(home); delete(repo)}
	os.set_env("HOME", home)
	codex_override := fmt.aprintf("%s/codex", dir)
	defer delete(codex_override)
	g_ask_agent_bin_override[.Codex] = codex_override
	defer g_ask_agent_bin_override[.Codex] = ""
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		g_msg_act.edit_mi = -1
		g_msg_act.hov_mi = -1
		g_msg_act.alpha = 0
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F, n := 20) {for _ in 0 ..< n do _ = frame(f)}
	shot :: proc(f: ^F, png: string, has_png: bool, name: string) {
		if !has_png do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", png, name), f.qc, f.w, f.h, &bg[0])
	}

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("parser"), path = strings.clone(repo)})
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-cx"), title = strings.clone("Parser fix"),
		model_id = strings.clone("codex"), cwd = strings.clone(repo),
		group_idx = 0, perm_mode = .Auto_Edit, named = true,
	})
	defer {
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
		cxt_cleanup(&d)
	}

	f := F{w = 1120, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true

	peer := ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0) do return
	defer ac_disconnect(&g_app.client, peer)

	sync_ui :: proc(d: ^Daemon, f: ^F) {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"state","state":`)
		store_state_write_json(&sb, &d.state, true, true)
		strings.write_byte(&sb, '}')
		_ = daemon_client_apply_line(&g_app.client, strings.to_string(sb))
		settle(f, 12)
	}
	drain_ops :: proc(d: ^Daemon, peer: i32) {
		raw := ac_drain(peer)
		for line in strings.split_lines_iterator(&raw) {
			if len(strings.trim_space(line)) > 0 do daemon_handle_client_line(d, -1, line)
		}
	}

	// Run two Codex turns through fake app-server (establishing thr-1, turn-1, turn-2).
	cxt_turn(t, &d, dir, "Inspect src/parser.odin and fix the off-by-one bug.")
	testing.expect(t, cxt_pump(&d, nil), "turn 1")
	th := &d.state.threads[0]
	append(&th.messages[1].steps, strings.clone("Read src/parser.odin"), strings.clone("Edited src/parser.odin"), strings.clone("Run odin test src"))
	append(&th.messages[1].step_meta, Step_Meta{kind = .Read, status = .Done}, Step_Meta{kind = .Edit, add = 4, del = 2, status = .Done}, Step_Meta{kind = .Command, status = .Done})
	delete(th.messages[1].text)
	th.messages[1].text = strings.clone("Fixed the slice bound in `parse_chunk` (`i < len(buf)` instead of `i <= len(buf)`) and verified `odin test src` passes.")
	th.messages[1].worked_secs = 6
	th.ctx_used_tokens = 18_400
	th.ctx_window_tokens = 258_000

	cxt_turn(t, &d, dir, "Add JSON streaming output too.")
	testing.expect(t, cxt_pump(&d, nil), "turn 2")
	th = &d.state.threads[0]
	delete(th.messages[3].text)
	th.messages[3].text = strings.clone("Added a streaming JSON writer for parsed chunks.")
	th.messages[3].worked_secs = 4
	testing.expect_value(t, th.codex_sid, "thr-1")
	testing.expect_value(t, th.messages[1].codex_turn_id, "turn-1")
	testing.expect_value(t, th.messages[3].codex_turn_id, "turn-2")

	sync_ui(&d, &f)
	app_set_active_thread_id(&g_app, "t-cx")
	settle(&f, 16)
	// Hover Turn 2's prompt row so its message actions bar (Edit, Retry, Fork, Copy) is shown.
	for i in 0 ..< g_msg_act.row_count {
		row := g_msg_act.rows[i]
		if row.mi == 2 {
			cx := row.r.x + row.r.w * 0.5
			cy := row.r.y + row.r.h * 0.5
			for _ in 0 ..< 16 do _ = frame(&f, Event{kind = .Mouse_Move, x = cx, y = cy})
			break
		}
	}
	shot(&f, png, has_png, "01-before-edit")

	// Start editing Turn 2 in the composer and capture the Editing banner.
	prev_model := strings.clone(model_selected_id())
	defer {model_select_id(&g_app, prev_model); delete(prev_model)}
	model_select_id(&g_app, "codex")
	msg_actions_run(&g_app, .Edit, 2)
	composer_load_prompt(&g_app, "Instead, add a regression test for empty input.", nil)
	settle(&f, 16)
	shot(&f, png, has_png, "02-editing-turn")

	// Submit the edit -> app sends branch_thread(rewind) -> daemon runs native thread/revert on thr-1!
	testing.expect(t, msg_edit_submit(&g_app, "Instead, add a regression test for empty input."), "edit submit")
	drain_ops(&d, peer)
	testing.expect(t, cxt_pump(&d, nil), "native revert turn finishes")
	th = &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-1") // same native Codex thread preserved!
	testing.expect_value(t, th.codex_revert_to_turn_id, "")
	testing.expect_value(t, len(cxt_requests(log, "thread/revert")), 1)
	testing.expect_value(t, len(cxt_requests(log, "thread/start")), 1)
	delete(th.messages[3].text)
	th.messages[3].text = strings.clone("Added `test_parse_chunk_empty` for zero-length buffers and verified `odin test src` passes.")
	append(&th.messages[3].steps, strings.clone("Edited src/parser_tests.odin"), strings.clone("Run odin test src"))
	append(&th.messages[3].step_meta, Step_Meta{kind = .Edit, add = 14, del = 0, status = .Done}, Step_Meta{kind = .Command, status = .Done})
	th.messages[3].worked_secs = 3
	sync_ui(&d, &f)
	g_msg_act.hov_mi = -1
	settle(&f, 16)
	shot(&f, png, has_png, "03-after-native-revert")

	// Fork Turn 1 natively via branch_thread(fork) and run a branched follow-up.
	daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-cx","mode":"fork","keep":2,"new_thread_id":"t-cx-fork","prompt":"Compare recursive descent vs state machine for parse_chunk.","model_id":"codex"}`)
	testing.expect(t, cxt_pump(&d, nil), "native fork turn finishes")
	fi := store_find_thread(&d.state, "t-cx-fork")
	if !testing.expect(t, fi >= 0, "fork thread present") do return
	ft := &d.state.threads[fi]
	testing.expect(t, len(ft.codex_sid) > 0 && ft.codex_sid != "thr-1", "fork got new native thread id")
	testing.expect_value(t, len(cxt_requests(log, "thread/fork")), 1)
	delete(ft.messages[3].text)
	ft.messages[3].text = strings.clone("Recursive descent keeps `parse_chunk` compact; a table-driven state machine avoids stack depth on deeply nested payloads.")
	ft.messages[3].worked_secs = 4
	app_set_active_thread_id(&g_app, "t-cx-fork")
	sync_ui(&d, &f)
	settle(&f, 16)
	shot(&f, png, has_png, "04-after-native-fork")
}
}

// Stop on a frozen app-server that ignores turn/interrupt and SIGTERM: SIGKILL follows, the turn
// ends and the thread is free for the next message.
@(test)
test_codex_server_stop_kills_a_frozen_server :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log := cxt_setup("frozen")
	defer os.remove_all(dir)
	d: Daemon
	cxt_daemon(&d, dir, .Auto_Edit)
	defer cxt_cleanup(&d)
	cxt_turn(t, &d, dir, "frozen")
	streaming :: proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return len(d.jobs) > 0 && d.jobs[0].codex != nil && len(d.jobs[0].codex.turn_id) > 0 && strings.contains(th.messages[len(th.messages) - 1].text, "Working")
	}
	if !testing.expect(t, cxt_pump(&d, streaming), "streams") do return
	pid := d.jobs[0].pid
	stop_at := diri_awake_ms()
	daemon_stop_thread(&d, "t-cx")
	// The loop's own order: SIGTERM after the interrupt's grace, then SIGKILL after JOB_KILL_GRACE_MS.
	ended := cxt_pump(&d, nil, int(CODEX_SERVER_CANCEL_GRACE_MS + JOB_KILL_GRACE_MS + 8000))
	took := diri_awake_ms() - stop_at
	if !ended {
		testing.expect(t, false, "the turn ended")
		diri_proc_kill_group_hard(pid)
		return
	}
	testing.expectf(t, took >= CODEX_SERVER_CANCEL_GRACE_MS + JOB_KILL_GRACE_MS, "SIGKILL waits for both graces (%d ms)", took)
	th := &d.state.threads[0]
	testing.expect(t, !th.running, "not running")
	// turn/interrupt went first (the wait above covers its grace); the fake reads nothing, so it isn't in its log.
	testing.expect(t, len(cxt_read(fmt.tprintf("%s.frozen.pid", log))) > 0, "the fake froze")
}
