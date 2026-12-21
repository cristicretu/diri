package diri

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
	delete(d.reap_pids)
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
	r.thread_collab = strings.clone("plan")
	r.thread_model = strings.clone("gpt-5")
	r.approved_plan = strings.clone("1. Do it")
	r.plan_item = strings.clone("p1")
	append(&r.plan_text, ..transmute([]u8)string("### Fix\n1. Ch"))
	r.plan_shown = 8
	append(&r.items, Codex_Item{id = strings.clone("c1"), kind = strings.clone("commandExecution"), base = strings.clone("Run ls"), denied = true})
	append(&r.perms, Codex_Pending{rpc_id = strings.clone("4"), request_id = strings.clone("codex-2"), item_id = strings.clone("c1"), echo = strings.clone("{}"), kind = .Mcp})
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
	testing.expect_value(t, r2.prepare_id, 6)
	testing.expect_value(t, r2.thread_collab, "plan")
	testing.expect_value(t, r2.thread_model, "gpt-5")
	testing.expect_value(t, r2.approved_plan, "1. Do it")
	testing.expect_value(t, r2.plan_item, "p1")
	testing.expect_value(t, string(r2.plan_text[:]), "### Fix\n1. Ch")
	testing.expect_value(t, r2.plan_shown, 8)
	testing.expect_value(t, len(r2.items), 1)
	testing.expect(t, r2.items[0].denied)
	testing.expect_value(t, len(r2.perms), 1)
	testing.expect_value(t, r2.perms[0].request_id, "codex-2")
	testing.expect_value(t, r2.perms[0].kind, Codex_Ask_Kind.Mcp)
}

@(test)
test_codex_server_policy_and_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ap, sb := codex_server_policy(.Ask)
	testing.expect(t, ap == "untrusted" && sb == "read-only")
	ap, sb = codex_server_policy(.Unset) // the default (Auto) runs as full access for Codex
	testing.expect(t, ap == "never" && sb == "danger-full-access")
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
	testing.expect_value(t, th.perm_mode, Perm_Mode.Unset) // the chat's usual mode: Full access here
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
	if len(starts) == 2 do testing.expect_value(t, json_obj_str(cxt_params(starts[1]), "sandbox", ""), "danger-full-access")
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
