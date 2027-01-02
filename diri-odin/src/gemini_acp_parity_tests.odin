package diri

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Hermetic tests for Antigravity (`agy acp`) T3 parity:
//   1. _meta.antigravity.eagerMcpServers (agy >= 1.5.26) & eager MCP tool naming
//   2. interaction_* ask_question routing -> AskUserQuestion card (never auto-approved)
//   3. Run update_steps -> live Plan checklist (never raw tool steps)
//   4. session/resume, session/fork, additionalDirectories, workspace+attachments fs/read_text_file
//   5. Silent failures & poisoned sessions (QUOTA_EXHAUSTED, VALIDATION_REQUIRED, INVALID_MEDIA,
//      mediaresolve budget, thinking signature, stream idle timeout, transport EOF, SQLite error step)
//   6. Subagent batch/swarm visibility & forwarded <childUuid>:<callId> routing

@(private = "file")
gp_make_daemon :: proc(d: ^Daemon, mode: Perm_Mode, sid := "", fork_sid := "", cwd := "/tmp") {
	d^ = {}
	d.listen_fd = -1
	store_state_init(&d.state)
	th := Store_Thread{
		id            = strings.clone("t-gem-p"),
		title         = strings.clone("Gemini Parity"),
		model_id      = strings.clone("gemini-4-neon-high"),
		cwd           = strings.clone(cwd),
		perm_mode     = mode,
		gemini_sid    = strings.clone(sid),
		fork_from_sid = strings.clone(fork_sid),
		last_provider = .Gemini,
		group_idx     = -1,
	}
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone("Earlier prompt")})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("Earlier reply")})
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone("Current prompt")})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	append(&d.state.threads, th)
}

@(private = "file")
gp_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
	agent_events_clear_thread("t-gem-p")
}

// Creates a temporary fake agy script with custom Python body and spawns a Gemini ACP turn.
@(private = "file")
gp_spawn_turn :: proc(
	t: ^testing.T,
	d: ^Daemon,
	dir, py_body, prompt: string,
	attachments: []string = nil,
	with_cua := true,
) -> (log_path: string) {
	log_path = fmt.tprintf("%s/wire.log", dir)
	script := fmt.tprintf("%s/fake.py", dir)
	_ = os.write_entire_file(script, py_body)
	agy := fmt.tprintf("%s/agy", dir)
	_ = os.write_entire_file(agy, fmt.tprintf("#!/bin/sh\nAGY_FAKE_LOG='%s' exec /usr/bin/python3 '%s' \"$@\"\n", log_path, script))
	_ = os.chmod(agy, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	th := &d.state.threads[0]
	spec := Model_Spec{id = "gemini-4-neon-high", label = "Gemini 4 Neon", provider = .Gemini}
	fresh := acp_launch_prepare(th, spec, prompt, attachments)
	effective := build_effective_prompt(th, .Gemini, prompt, context.temp_allocator, attachments)
	th.running = true
	argv := gemini_acp_argv(attachments, th.perm_mode)
	argv[0] = strings.clone_to_cstring(agy, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{
		thread_id  = strings.clone(th.id),
		msg_idx    = len(th.messages) - 1,
		provider   = .Gemini,
		model_id   = strings.clone(th.model_id),
		pid        = pid,
		stdout_fd  = out_fd,
		stderr_fd  = err_fd,
		stdin_fd   = in_fd,
		started_at = diri_now_unix(),
	})
	job := &d.jobs[len(d.jobs) - 1]
	acp_job_begin(d, job, effective, fresh, th.cwd, .Default, attachments, attachments)
	gemini_acp_job_setup(job, spec, th.perm_mode)
	job.acp.mcp_exe = strings.clone("/fake/diri-odin")
	job.acp.mcp_sock = strings.clone("/fake/diri.sock")
	if with_cua do job.acp.mcp_cua = strings.clone("/fake/diri-cua")
	return log_path
}

@(private = "file")
gp_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 15_000) -> bool {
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
gp_tmp_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-gp-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
gp_read_file :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
gp_has_pending_ask :: proc(d: ^Daemon) -> bool {
	return len(d.state.threads) > 0 && pending_ask_active(&d.state.threads[0].pending_ask)
}

// 1. Eager MCP servers on agy >= 1.5.26 + eager MCP tool display & rule mapping.
@(test)
test_gemini_eager_mcp_servers_and_titles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r := Acp_Run{
		provider      = .Gemini,
		can_eager_mcp = true,
		mcp_exe       = "/a/diri-odin",
		mcp_sock      = "/a/diri.sock",
		mcp_cua       = "/a/diri-cua",
	}
	eager := gemini_eager_mcp_servers(&r)
	testing.expect_value(t, len(eager), 2)
	if len(eager) == 2 {
		testing.expect_value(t, eager[0], "diri")
		testing.expect_value(t, eager[1], CUA_MCP_SERVER_NAME)
	}
	r.mcp_cua = ""
	eager2 := gemini_eager_mcp_servers(&r)
	testing.expect_value(t, len(eager2), 1)
	if len(eager2) == 1 do testing.expect_value(t, eager2[0], "diri")

	r.can_eager_mcp = false
	testing.expect_value(t, len(gemini_eager_mcp_servers(&r)), 0)

	// Eager MCP tool titles map cleanly to server/tool names & display labels.
	srv, tl, ok := agy_eager_mcp_from_title("Run mcp_diri_diri_list_sessions")
	testing.expect(t, ok)
	testing.expect_value(t, srv, "diri")
	testing.expect_value(t, tl, "diri_list_sessions")
	testing.expect_value(t, mcp_tool_display(srv, tl), "Diri · list sessions")

	srv2, tl2, ok2 := agy_eager_mcp_from_title("Running mcp_diri-computer-use_cua_open?")
	testing.expect(t, ok2)
	testing.expect_value(t, srv2, "diri-computer-use")
	testing.expect_value(t, tl2, "cua_open")
	testing.expect_value(t, mcp_tool_display(srv2, tl2), "Computer use · open")

	_, _, bad := agy_eager_mcp_from_title("Run ls -la")
	testing.expect(t, !bad)
}

// 2. `interaction_*` ask_question routes to AskUserQuestion card even in Full access mode,
//    never auto-approves or creates a tool approval card, and replies with selected optionId.
@(test)
test_gemini_acp_ask_question_never_auto_approves :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := gp_tmp_dir("ask")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}

	py := `import json, os, sys
LOG = os.environ["AGY_FAKE_LOG"]
def log(s): open(LOG, "a").write(s.rstrip("\n") + "\n")
def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
pending = None
for line in sys.stdin:
    log(line)
    m = json.loads(line)
    meth, mid, p = m.get("method"), m.get("id"), m.get("params", {})
    if meth == "initialize":
        send({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentInfo":{"version":"1.6.4"},"agentCapabilities":{"loadSession":True,"sessionCapabilities":{"resume":{},"fork":{},"additionalDirectories":{}}}}})
    elif meth == "session/new":
        send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"sid-ask"}})
    elif meth in ("session/set_model", "session/set_mode"):
        send({"jsonrpc":"2.0","id":mid,"result":{}})
    elif meth == "session/prompt":
        send({"jsonrpc":"2.0","method":"session/request_permission","id":"q1","params":{
            "sessionId": p["sessionId"],
            "toolCall": {"toolCallId": "interaction_99", "title": "Which database should we use?", "kind": "other"},
            "options": [
                {"optionId": "opt_pg", "name": "PostgreSQL", "kind": "allow_once"},
                {"optionId": "opt_sq", "name": "SQLite", "kind": "allow_once"},
            ]
        }})
        pending = (mid, p["sessionId"])
    elif meth is None and mid == "q1" and pending:
        pmid, sid = pending
        pending = None
        oid = m.get("result", {}).get("outcome", {}).get("optionId", "")
        send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Picked " + oid}}}})
        send({"jsonrpc":"2.0","id":pmid,"result":{"stopReason":"end_turn"}})
`
	d: Daemon
	gp_make_daemon(&d, .Full) // Full access! Must STILL show AskUserQuestion card!
	defer gp_cleanup(&d)

	log_path := gp_spawn_turn(t, &d, dir, py, "help me pick")
	testing.expect(t, gp_pump(&d, gp_has_pending_ask), "interaction_* routes to pending_ask even in Full access")
	th := &d.state.threads[0]
	testing.expect_value(t, len(th.tool_approvals), 0) // never a generic Allow/Deny card
	testing.expect(t, pending_ask_active(&th.pending_ask))
	testing.expect_value(t, th.pending_ask.provider, "acp")
	if len(th.pending_ask.questions) == 1 {
		testing.expect_value(t, th.pending_ask.questions[0].question, "Which database should we use?")
		testing.expect_value(t, len(th.pending_ask.questions[0].options), 2)
		testing.expect_value(t, th.pending_ask.questions[0].options[1].label, "SQLite")
	}

	// Answer via ask_daemon_handle_op using the displayed label ("SQLite").
	ans_json := fmt.tprintf(`{{"op":"ask_answer","thread_id":"t-gem-p","id":"%s","answers":["SQLite"]}}`, th.pending_ask.id)
	v, _ := json.parse(transmute([]u8)ans_json, allocator = context.temp_allocator)
	testing.expect(t, ask_daemon_handle_op(&d, "ask_answer", v.(json.Object)))
	testing.expect(t, !pending_ask_active(&th.pending_ask))
	testing.expect(t, gp_pump(&d, nil), "turn finishes after answering ask_question")

	th = &d.state.threads[0]
	msg := &th.messages[len(th.messages) - 1]
	testing.expect_value(t, msg.text, "Picked opt_sq")
	testing.expect_value(t, len(msg.asked), 1)
	if len(msg.asked) == 1 {
		testing.expect_value(t, msg.asked[0].question, "Which database should we use?")
		testing.expect_value(t, msg.asked[0].answer, "SQLite")
	}
	wire := gp_read_file(log_path)
	testing.expect(t, strings.contains(wire, `"_meta":{"antigravity":{"eagerMcpServers":["diri","diri-computer-use"]}}`), wire)
	testing.expect(t, strings.contains(wire, `"id":"q1","result":{"outcome":{"outcome":"selected","optionId":"opt_sq"}}`), wire)
}

// 3. `Run update_steps` -> Diri live Plan checklist instead of raw tool steps.
@(test)
test_gemini_update_steps_becomes_live_plan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := gp_tmp_dir("plan")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	gp_make_daemon(&d, .Auto_Edit, "sid-plan")
	defer gp_cleanup(&d)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-p"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "do work", "", "/tmp")
	job.acp.phase = Acp_Prompt{id = 5}
	job.acp.session_id = strings.clone("sid-plan")

	U :: proc(d: ^Daemon, job: ^Daemon_Job, upd: string) {
		daemon_process_job_line(d, job, fmt.tprintf(`{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"sid-plan","update":%s}}}}`, upd))
	}

	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"us-1","title":"Run update_steps","kind":"other","status":"in_progress","rawInput":{"steps":[{"title":"Inspect protocol","status":"done"},{"title":"Wire plan checklist","status":"in_progress"},{"title":"Run tests","status":"pending"}]}}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"us-1","status":"completed"}`)

	msg := &d.state.threads[0].messages[3]
	testing.expect_value(t, len(msg.steps), 1)
	if len(msg.steps) == 1 do testing.expect_value(t, msg.steps[0], "Updated plan")
	for s in msg.steps {
		testing.expect(t, !strings.contains(s, "update_steps"), s)
		testing.expect(t, s != "Used a tool", s)
	}
	ev := agent_events_for_thread("t-gem-p")
	testing.expect(t, ev != nil && len(ev.todos) == 3, "live plan checklist populated")
	if ev != nil && len(ev.todos) == 3 {
		testing.expect_value(t, ev.todos[0].text, "Inspect protocol")
		testing.expect_value(t, ev.todos[0].status, Agent_Todo_Status.Completed)
		testing.expect_value(t, ev.todos[1].text, "Wire plan checklist")
		testing.expect_value(t, ev.todos[1].status, Agent_Todo_Status.In_Progress)
		testing.expect_value(t, ev.todos[2].text, "Run tests")
		testing.expect_value(t, ev.todos[2].status, Agent_Todo_Status.Pending)
	}
}

// 4. `session/resume`, native Gemini `session/fork`, and `additionalDirectories`.
@(test)
test_gemini_session_resume_fork_and_additional_dirs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := gp_tmp_dir("resfork")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	att_dir := fmt.tprintf("%s/att", dir)
	_ = os.make_directory_all(att_dir)
	att_file := fmt.tprintf("%s/note.txt", att_dir)
	_ = os.write_entire_file(att_file, "hello")

	py := `import json, os, sys
LOG = os.environ["AGY_FAKE_LOG"]
def log(s): open(LOG, "a").write(s.rstrip("\n") + "\n")
def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    log(line)
    m = json.loads(line)
    meth, mid, p = m.get("method"), m.get("id"), m.get("params", {})
    if meth == "initialize":
        send({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentInfo":{"version":"1.6.4"},"agentCapabilities":{"loadSession":True,"sessionCapabilities":{"resume":{},"fork":{},"additionalDirectories":{}}}}})
    elif meth == "session/resume":
        send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":p["sessionId"]}})
    elif meth == "session/fork":
        send({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"forked-sid-2"}})
    elif meth in ("session/set_model", "session/set_mode"):
        send({"jsonrpc":"2.0","id":mid,"result":{}})
    elif meth == "session/prompt":
        send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":p["sessionId"],"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok " + p["sessionId"]}}}})
        send({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}})
`
	// Part A: session/resume with additionalDirectories and eagerMcpServers.
	{
		d: Daemon
		gp_make_daemon(&d, .Auto_Edit, "existing-sid-1", "", dir)
		defer gp_cleanup(&d)
		log_path := gp_spawn_turn(t, &d, dir, py, "continue", {att_file})
		testing.expect(t, gp_pump(&d, nil))
		th := &d.state.threads[0]
		testing.expect_value(t, th.messages[3].text, "ok existing-sid-1")
		wire := gp_read_file(log_path)
		testing.expect(t, strings.contains(wire, `"method":"session/resume"`), wire)
		testing.expect(t, !strings.contains(wire, `"method":"session/load"`), "resume preferred over load")
		testing.expect(t, strings.contains(wire, `"additionalDirectories":[`), wire)
		testing.expect(t, strings.contains(wire, att_dir), wire)
		testing.expect(t, strings.contains(wire, `"eagerMcpServers":["diri","diri-computer-use"]`), wire)
	}

	// Part B: native Gemini branch clone -> session/fork saves new sessionId and clears fork_from_sid.
	{
		d: Daemon
		gp_make_daemon(&d, .Auto_Edit, "parent-gem-sid", "", dir)
		defer gp_cleanup(&d)
		// Trim trailing empty placeholder so src ends on a completed assistant message.
		store_message_destroy(&d.state.threads[0].messages[3])
		store_message_destroy(&d.state.threads[0].messages[2])
		resize(&d.state.threads[0].messages, 2)
		forked := store_thread_branch_clone(&d.state.threads[0], 2, "t-gem-fork", "Gemini Parity (fork)")
		testing.expect_value(t, forked.fork_from_sid, "parent-gem-sid")
		testing.expect_value(t, forked.gemini_sid, "")
		testing.expect_value(t, forked.last_provider, Agent_Provider.Gemini)
		testing.expect(t, !code_mode_locked(&forked), "Gemini fork must not lock Claude code_mode")

		// Swap forked thread to index 0 and run its first turn.
		store_thread_destroy(&d.state.threads[0])
		d.state.threads[0] = forked
		append(&d.state.threads[0].messages, Store_Message{from_user = true, model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("branch question")})
		append(&d.state.threads[0].messages, Store_Message{model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("")})

		dir2 := gp_tmp_dir("fork")
		defer os.remove_all(dir2)
		log_path := gp_spawn_turn(t, &d, dir2, py, "branch question", {att_file})
		testing.expect(t, gp_pump(&d, nil))
		th := &d.state.threads[0]
		testing.expect_value(t, th.gemini_sid, "forked-sid-2")
		testing.expect_value(t, th.fork_from_sid, "")
		testing.expect_value(t, th.messages[3].text, "ok forked-sid-2")
		wire := gp_read_file(log_path)
		testing.expect(t, strings.contains(wire, `"method":"session/fork"`), wire)
		testing.expect(t, strings.contains(wire, `"sessionId":"parent-gem-sid"`), wire)
		testing.expect(t, strings.contains(wire, `"additionalDirectories":[`), wire)
	}
}

// 4b. Workspace + attachments-scoped fs/read_text_file: containment, symlinks, line/limit, binary.
@(test)
test_gemini_client_read_text_file_scoping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := gp_tmp_dir("fsread")
	defer os.remove_all(root)
	ws := fmt.tprintf("%s/ws", root)
	att := fmt.tprintf("%s/att", root)
	outside := fmt.tprintf("%s/outside", root)
	_ = os.make_directory_all(ws)
	_ = os.make_directory_all(att)
	_ = os.make_directory_all(outside)

	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", ws), "line1\nline2\nline3\nline4")
	_ = os.write_entire_file(fmt.tprintf("%s/bin.dat", ws), "abc\x00def")
	_ = os.write_entire_file(fmt.tprintf("%s/spec.md", att), "attached text")
	_ = os.write_entire_file(fmt.tprintf("%s/secret.txt", outside), "TOP SECRET")
	_ = os.symlink(fmt.tprintf("%s/secret.txt", outside), fmt.tprintf("%s/link_file.txt", ws))
	_ = os.symlink(outside, fmt.tprintf("%s/link_dir", ws))

	call :: proc(ws: string, adds: []string, raw_json: string) -> (string, int) {
		v, _ := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
		c, code, _ := acp_read_client_text_file(ws, adds, v.(json.Object))
		return c, code
	}

	// Workspace relative read with 1-indexed line & limit
	c1, e1 := call(ws, {att}, `{"path":"a.txt","line":2,"limit":2}`)
	testing.expect_value(t, e1, 0)
	testing.expect_value(t, c1, "line2\nline3")

	// Attachment folder read
	c2, e2 := call(ws, {att}, fmt.tprintf(`{{"path":"%s/spec.md"}}`, att))
	testing.expect_value(t, e2, 0)
	testing.expect_value(t, c2, "attached text")

	// Path traversal rejected
	_, e3 := call(ws, {att}, `{"path":"../outside/secret.txt"}`)
	testing.expect(t, e3 != 0, "path traversal must be rejected")

	// Direct symlink escape rejected
	_, e4 := call(ws, {att}, `{"path":"link_file.txt"}`)
	testing.expect(t, e4 != 0, "file symlink escaping workspace must be rejected")

	// Intermediate directory symlink escape rejected
	_, e5 := call(ws, {att}, `{"path":"link_dir/secret.txt"}`)
	testing.expect(t, e5 != 0, "dir symlink escaping workspace must be rejected")

	// Binary NUL file rejected
	_, e6 := call(ws, {att}, `{"path":"bin.dat"}`)
	testing.expect(t, e6 != 0, "binary file must be rejected")
}

// 5. Silent failures & poisoned sessions: QUOTA_EXHAUSTED, VALIDATION_REQUIRED, INVALID_MEDIA,
//    mediaresolve budget, thinking signature, stream idle timeout, transport EOF, and SQLite DB error step.
@(test)
test_gemini_silent_failures_and_poisoned_sessions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(1798377600) // fixed anchor

	// QUOTA_EXHAUSTED with ISO-8601 quotaResetTimeStamp
	q1 := gemini_classify_failure_text(`Status: RESOURCE_EXHAUSTED, Details: [map[reason:QUOTA_EXHAUSTED quotaResetTimeStamp:2026-12-27T14:00:00Z]]`, "end_turn", false, now)
	testing.expect_value(t, q1.kind, Gemini_Failure_Kind.Quota_Exhausted)
	testing.expect(t, q1.quota_hit && q1.reset_known && q1.reset_at > 0)

	// QUOTA_EXHAUSTED with Resets in Go duration
	q2 := gemini_classify_failure_text(`Error 429: Quota exceeded. Resets in 4m42s.`, "refusal", false, now)
	testing.expect_value(t, q2.kind, Gemini_Failure_Kind.Quota_Exhausted)
	testing.expect(t, q2.quota_hit && q2.reset_known)
	testing.expect_value(t, q2.reset_at, now + 4*60 + 42)

	// VALIDATION_REQUIRED with verification URL + chat_error_verify_url extraction
	val_json := `{"error":{"code":403,"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","domain":"cloudcode-pa.googleapis.com","reason":"VALIDATION_REQUIRED","metadata":{"validation_url":"https://accounts.google.com/verify?token=abc"}}]}}`
	vf := gemini_classify_failure_text(val_json, "end_turn", false, now)
	testing.expect_value(t, vf.kind, Gemini_Failure_Kind.Validation_Required)
	testing.expect_value(t, vf.verification_url, "https://accounts.google.com/verify?token=abc")
	disp, vurl := chat_error_verify_url(vf.message)
	testing.expect_value(t, disp, "Verify your Google account, then retry this turn.")
	testing.expect_value(t, vurl, "https://accounts.google.com/verify?token=abc")

	// Poisoned sessions
	p1 := gemini_classify_failure_text("mediaresolve: request inline media budget exceeded", "end_turn", false, now)
	testing.expect(t, p1.poisoned && p1.kind == .Poisoned_Media_Budget)

	p2 := gemini_classify_failure_text("Error 400, Message: Unable to process input: the file or media data is empty, corrupted, or malformed., Status: INVALID_ARGUMENT", "end_turn", false, now)
	testing.expect(t, p2.poisoned && p2.kind == .Poisoned_Media)

	p3 := gemini_classify_failure_text("messages.2.content.0.thinking.signature: Field required", "end_turn", false, now)
	testing.expect(t, p3.poisoned && p3.kind == .Poisoned_Thinking_Signature)

	// Stream idle timeout & transport EOF
	t1 := gemini_classify_failure_text("request failed: stream idle timeout", "end_turn", true, now)
	testing.expect(t, t1.kind == .Stream_Idle_Timeout && t1.can_continue)

	t2 := gemini_classify_failure_text(`stream reading error: unexpected EOF`, "end_turn", false, now)
	testing.expect(t, t2.kind == .Transport_Error && !t2.can_continue)

	// Content safety filter: the final turn error agy hands back after its own retries run out.
	cb1 := gemini_classify_failure_text("generating and executing: A response attempt was blocked by content safety filters: This request was blocked by Gemini's filters. They can occasionally trigger by mistake on safe coding, security, or biology-related queries. Please try rephrasing your prompt.\nOutput retries exhausted after 4 attempts", "end_turn", true, now)
	testing.expect(t, cb1.kind == .Content_Blocked && len(cb1.message) > 0, "safety block classified")
	testing.expect(t, !cb1.poisoned && !cb1.can_continue && !cb1.quota_hit, "safety block is not poisoned, continued, or a quota hit")

	// The wording from agy's own error step, and with the `refusal` stop reason it can carry: must land
	// on Content_Blocked, never be mistaken for a spent quota by the refusal branch below it.
	cb2 := gemini_classify_failure_text("Error: A response attempt was blocked by content safety filters\nPlease provide a response that complies with content policies, or briefly explain to the user why you cannot help with this request", "refusal", true, now)
	testing.expect_value(t, cb2.kind, Gemini_Failure_Kind.Content_Blocked)
	testing.expect(t, !cb2.quota_hit, "safety block with a refusal stop reason is not a quota hit")

	// End-to-end SQLite silent error step detection -> clears poisoned th.gemini_sid!
	db_dir := gp_tmp_dir("sqlitedb")
	defer os.remove_all(db_dir)
	g_gemini_db_dir_override = db_dir
	defer g_gemini_db_dir_override = ""

	sid := "conv-poison-1"
	db_path := fmt.tprintf("%s/%s.db", db_dir, sid)
	db: Sqlite3
	testing.expect_value(t, sqlite3_open_v2(strings.clone_to_cstring(db_path, context.temp_allocator), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil), SQLITE_OK)
	if db != nil {
		_ = sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)", nil, nil, nil)
		_ = sqlite3_exec(db, "INSERT INTO steps VALUES (1, 15, 'ok')", nil, nil, nil)
		_ = sqlite3_exec(db, "INSERT INTO steps VALUES (2, 17, 'mediaresolve: request inline media budget exceeded')", nil, nil, nil)
		sqlite3_close_v2(db)
	}

	testing.expect_value(t, gemini_session_db_last_idx(sid), i64(2))
	_, err_txt, found := gemini_session_db_error_after(sid, 1)
	testing.expect(t, found)
	testing.expect(t, strings.contains(err_txt, "mediaresolve: request inline media budget exceeded"))

	// Drive acp_on_answer with silent end_turn + SQLite poisoned error -> thread's gemini_sid is cleared!
	acp_test_lock_dirs(db_dir)
	defer acp_test_unlock_dirs()
	d: Daemon
	gp_make_daemon(&d, .Auto_Edit, sid)
	defer gp_cleanup(&d)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-p"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "hi", "", "/tmp")
	job.acp.phase = Acp_Prompt{id = 9}
	job.acp.session_id = strings.clone(sid)
	job.acp.db_start_idx = 1

	daemon_process_job_line(&d, job, `{"jsonrpc":"2.0","id":9,"result":{"stopReason":"end_turn"}}`)
	testing.expect(t, job.acp.poisoned, "silent SQLite error marks session poisoned")
	testing.expect_value(t, d.state.threads[0].gemini_sid, "") // cleared so next turn starts fresh!
	testing.expect(t, strings.contains(job.acp.error, "fresh session"), job.acp.error)
}

// A Gemini turn whose every planner step is content-filtered loops silently for minutes while agy retries.
// acp_job_tick watches agy's session log and ends the turn once the blocks pile well past what a transient
// block recovers in, while a turn that recovers within agy's ~4 retries is left to finish on its own.
@(test)
test_gemini_content_safety_doom_loop_cancel :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	BLK :: "response was blocked by content safety filters: This request was blocked by the model filters."

	// Build a session DB whose steps after `start` are `blocks` content-safety blocks, laid down the way
	// agy does: each retry a PLANNER_RESPONSE(15) + ERROR_MESSAGE(17) pair, with an occasional injected
	// SYSTEM_MESSAGE(101). `tail_clean` appends a genuine reply after them (a turn that recovered).
	build :: proc(dir, sid: string, blocks: int, tail_clean: bool) {
		db: Sqlite3
		path := fmt.tprintf("%s/%s.db", dir, sid)
		if sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil) != SQLITE_OK do return
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB);")
		strings.write_string(&sb, "INSERT INTO steps VALUES (1, 15, 'the earlier reply, before this turn');")
		idx := 2
		for i in 0 ..< blocks {
			if i == 3 { // agy interjects its own line mid-loop: must not reset the streak
				fmt.sbprintf(&sb, "INSERT INTO steps VALUES (%d, 101, 'SYSTEM_MESSAGE keep going');", idx); idx += 1
			}
			fmt.sbprintf(&sb, "INSERT INTO steps VALUES (%d, 15, '%s');", idx, BLK); idx += 1
			fmt.sbprintf(&sb, "INSERT INTO steps VALUES (%d, 17, 'Error: A %s');", idx, BLK); idx += 1
		}
		if tail_clean do fmt.sbprintf(&sb, "INSERT INTO steps VALUES (%d, 15, 'here is the answer you asked for');", idx)
		_ = sqlite3_exec(db, strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator), nil, nil, nil)
		sqlite3_close_v2(db)
	}

	dir := gp_tmp_dir("safety-loop")
	defer os.remove_all(dir)
	g_gemini_db_dir_override = dir
	defer g_gemini_db_dir_override = ""
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	// The streak counts ERROR_MESSAGE blocks since the turn start, skips the SYSTEM_MESSAGE, and stops at
	// a genuine reply: well past agy's retries is a doom loop; within them, or recovered, is not.
	build(dir, "loop", 10, false)
	testing.expect_value(t, gemini_session_db_safety_streak("loop", 1), 10)
	build(dir, "few", 4, false)
	testing.expect_value(t, gemini_session_db_safety_streak("few", 1), 4) // agy's own budget: left to finish
	build(dir, "recovered", 10, true)
	testing.expect_value(t, gemini_session_db_safety_streak("recovered", 1), 0) // a reply since the last block
	testing.expect_value(t, gemini_session_db_safety_streak("loop", 100), 0)    // nothing after this turn's start

	// Drive the daemon tick on the doom-loop session: it surfaces the block and asks agy to end the turn.
	r_fd, w_fd, perr := os.pipe()
	testing.expect(t, perr == nil)
	defer os.close(r_fd)
	defer os.close(w_fd)
	d: Daemon
	gp_make_daemon(&d, .Auto_Edit, "loop")
	defer gp_cleanup(&d)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-loop"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = 999999, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(os.fd(w_fd))})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "hi", "", "/tmp")
	job.acp.phase = Acp_Prompt{id = 9}
	job.acp.session_id = strings.clone("loop")
	job.acp.db_start_idx = 1

	acp_job_tick(&d, job)
	testing.expect_value(t, job.acp.error, GEMINI_CONTENT_BLOCKED_MSG)
	cancelled := false
	if p, on := job.acp.phase.(Acp_Prompt); on do cancelled = p.cancel_at_ms > 0
	testing.expect(t, cancelled, "doom loop asks agy to end the turn")
	testing.expect(t, !job.acp.killed, "the process is not killed on the spot: agy gets the cancel grace")

	// A turn still inside agy's retry budget is left alone: no cancel, no error yet.
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-few"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = 999998, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(os.fd(w_fd))})
	job2 := &d.jobs[1]
	acp_job_begin(&d, job2, "hi", "", "/tmp")
	job2.acp.phase = Acp_Prompt{id = 9}
	job2.acp.session_id = strings.clone("few")
	job2.acp.db_start_idx = 1
	acp_job_tick(&d, job2)
	testing.expect_value(t, job2.acp.error, "")
	if p, on := job2.acp.phase.(Acp_Prompt); on do testing.expect_value(t, p.cancel_at_ms, i64(0))
}

// A refused request (2.0.20: a tool schema Gemini didn't take) is the turn's error, in agy's words: not
// also the reply, and never the bytes of agy's log record.
@(test)
test_gemini_refused_request_reads_as_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pb :: proc(field: int, body: string) -> string { // one length-delimited field
		sb := strings.builder_make(context.temp_allocator)
		for v in ([2]int{field << 3 | 2, len(body)}) {
			n := v
			for n >= 0x80 {
				strings.write_byte(&sb, u8(n & 0x7f) | 0x80)
				n >>= 7
			}
			strings.write_byte(&sb, u8(n))
		}
		strings.write_string(&sb, body)
		return strings.to_string(sb)
	}
	cat :: proc(parts: ..string) -> string { return strings.concatenate(parts, context.temp_allocator) }

	// The record agy 1.6.4 wrote, with its IDs and lengths.
	REFUSED :: "INVALID_ARGUMENT (code 400): * GenerateContentRequest.tools[0].function_declarations[38].parameters.properties[blocks].items: missing field."
	head := cat("\x08\x11\x20\x03", pb(5, cat(pb(1, "\x08\xf9\x91\xc5\xd9\x06"), "\x18\x05", pb(20, pb(1, "cd6c56d3-f84c-4ad3-ba81-8d7f0f819817")))))
	record :: proc(head, msg, body: string) -> string {
		return cat(head, pb(24, cat(pb(3, cat(pb(1, "Agent execution terminated due to error."), pb(2, msg), pb(3, "HTTP 400 Bad Request\nSherlog: \nTraceID: 0x1d"), pb(5, body), "\x38\x90\x03", pb(9, msg))), "\x28\x01")))
	}
	rec := record(head, REFUSED, `{"error":{"code":400}}`)
	msg, detail := gemini_error_step_text(transmute([]u8)rec)
	testing.expect_value(t, msg, REFUSED)
	testing.expect(t, strings.contains(detail, "HTTP 400 Bad Request"), detail)
	testing.expect(t, !strings.contains(detail, "cd6c56d3"), detail)

	// Cut anywhere (GEMINI_DB_PAYLOAD_LIMIT), it stays readable text or nothing.
	for n in 0 ..= len(rec) {
		m, _ := gemini_error_step_text(transmute([]u8)rec[:n])
		for ch in transmute([]u8)m do if ch < 0x20 || ch >= 0x80 {
			testing.expectf(t, false, "cut at %d shows %q", n, m)
			break
		}
	}

	// The same line as a warning in the reply is taken out of it; a reply that opens with ⚠ stays.
	d1, _, taken := gemini_warning_chunk_failure("\n⚠ " + REFUSED, false, 0)
	testing.expect(t, taken)
	testing.expect_value(t, d1, REFUSED)
	for prose in ([?]string{"⚠ This deletes the table.", "⚠️ WARNING: back up first", "⚠ HTTP (code 400) means a bad request", "INVALID_ARGUMENT (code 400): is what you saw"}) {
		_, _, hit := gemini_warning_chunk_failure(prose, false, 0)
		testing.expect(t, !hit, prose)
	}

	// What only the record says still counts: the warning has no link, its JSON body does.
	dir := gp_tmp_dir("refused")
	defer os.remove_all(dir)
	g_gemini_db_dir_override = dir
	defer g_gemini_db_dir_override = ""
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	DENIED :: "PERMISSION_DENIED (code 403): Verify your account to continue."
	verify := `{"error":{"code":403,"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","domain":"cloudcode-pa.googleapis.com","reason":"VALIDATION_REQUIRED","metadata":{"validation_url":"https://accounts.google.com/verify?t=1"}}]}}`
	cases := [?]struct {sid, rec, chunk, want: string} {
		{"refused-a", rec, "⚠ " + REFUSED, REFUSED},
		{"refused-b", rec, "", REFUSED},
		{"refused-c", record(head, DENIED, verify), "⚠ " + DENIED, "Verify your Google account, then retry this turn.\nhttps://accounts.google.com/verify?t=1"},
		{"refused-d", "\x08\x11\xff\xfe", "", "Antigravity stopped this turn because of an error."},
	}
	for c_ in cases {
		db: Sqlite3
		path := fmt.tprintf("%s/%s.db", dir, c_.sid)
		testing.expect_value(t, sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil), SQLITE_OK)
		sql := strings.builder_make(context.temp_allocator)
		strings.write_string(&sql, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB); INSERT INTO steps VALUES (2, 17, x'")
		for b in transmute([]u8)c_.rec do fmt.sbprintf(&sql, "%02x", b)
		strings.write_string(&sql, "')")
		testing.expect_value(t, sqlite3_exec(db, strings.clone_to_cstring(strings.to_string(sql), context.temp_allocator), nil, nil, nil), SQLITE_OK)
		sqlite3_close_v2(db)

		d: Daemon
		gp_make_daemon(&d, .Auto_Edit, c_.sid)
		defer gp_cleanup(&d)
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-p"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
		job := &d.jobs[0]
		acp_job_begin(&d, job, "hi", "", "/tmp")
		job.acp.phase = Acp_Prompt{id = 9}
		job.acp.session_id = strings.clone(c_.sid)
		job.acp.db_start_idx = 1
		before := strings.clone(d.state.threads[0].messages[3].text, context.temp_allocator)
		if len(c_.chunk) > 0 {
			daemon_process_job_line(&d, job, fmt.tprintf(`{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"%s","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"%s"}}}}}}}}`, c_.sid, c_.chunk))
		}
		daemon_process_job_line(&d, job, `{"jsonrpc":"2.0","id":9,"result":{"stopReason":"end_turn"}}`)
		testing.expect_value(t, job.acp.error, c_.want)
		testing.expect_value(t, d.state.threads[0].messages[3].text, before)
	}
}

// 6. Subagent batch launches, native swarm labels, forwarded <childUuid>:<callId> routing, and non-zero exitCode.
@(test)
test_gemini_subagent_visibility_and_forwarded_children :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := gp_tmp_dir("sub")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	gp_make_daemon(&d, .Auto_Edit, "11111111-1111-1111-1111-111111111111")
	defer gp_cleanup(&d)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-gem-p"), msg_idx = 3, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	job := &d.jobs[0]
	acp_job_begin(&d, job, "investigate", "", "/tmp")
	job.acp.phase = Acp_Prompt{id = 7}
	job.acp.session_id = strings.clone("11111111-1111-1111-1111-111111111111")

	U :: proc(d: ^Daemon, job: ^Daemon_Job, upd: string) {
		daemon_process_job_line(d, job, fmt.tprintf(`{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"11111111-1111-1111-1111-111111111111","update":%s}}}}`, upd))
	}

	// Single subagent launch via `Run start_subagent`
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"sub-1","title":"Running start_subagent","kind":"other","status":"in_progress","rawInput":{"Role":"Codebase Researcher","Prompt":"Find all ACP drivers"}}`)
	// Forwarded child tool call `<childUuid>:<callId>` routes to \x1eC under sub-1, NOT root steps!
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"22222222-2222-2222-2222-222222222222:tc-read-1","title":"Read acp_driver.odin","kind":"read","status":"in_progress","rawInput":{"AbsolutePath":"/repo/src/acp_driver.odin"}}`)
	// Settle sub-1
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"sub-1","status":"completed","rawOutput":"Found 3 files."}`)

	// Batch subagents launch
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"sub-batch","title":"Run invoke_subagent","kind":"other","status":"in_progress","rawInput":{"Subagents":[{"Role":"Reviewer","Prompt":"Check leaks"},{"Role":"Tester","Prompt":"Check edge cases"}]}}`)
	U(&d, job, `{"sessionUpdate":"tool_call_update","toolCallId":"sub-batch","status":"completed","rawOutput":"Both done"}`)

	// Native swarm coordination tool label + non-zero exitCode on execute
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"sw-1","title":"Run read_board","kind":"other","status":"completed","rawInput":{"status":true}}`)
	U(&d, job, `{"sessionUpdate":"tool_call","toolCallId":"cmd-1","title":"Run go test","kind":"execute","status":"completed","rawInput":{"CommandLine":"go test ./..."},"rawOutput":{"exitCode":1,"combinedOutput":"FAIL"}}`)

	msg := &d.state.threads[0].messages[3]
	launches, child_acts, results := 0, 0, 0
	has_swarm_lbl, has_failed_cmd, leaked_child := false, false, false
	for s in msg.steps {
		switch subagent_record_kind(s) {
		case 'S': launches += 1
		case 'C':
			child_acts += 1
			testing.expect(t, strings.contains(s, "Read src/acp_driver.odin"), s)
		case 'R': results += 1
		case 0:
			if s == "Read swarm status" do has_swarm_lbl = true
			if s == "Failed: Run go test ./..." do has_failed_cmd = true
			if strings.contains(s, "acp_driver.odin") do leaked_child = true
		}
	}
	testing.expect_value(t, launches, 3)   // 1 single + 2 batch
	testing.expect_value(t, child_acts, 1) // forwarded child call nested under sub-1
	testing.expect_value(t, results, 3)    // all 3 settled
	testing.expect(t, has_swarm_lbl, "swarm read_board(status:true) -> 'Read swarm status'")
	testing.expect(t, has_failed_cmd, "non-zero exitCode marks execute step Failed")
	testing.expect(t, !leaked_child, "forwarded child tool call must not leak into parent root steps")
}

// 7. Daemon upgrade handoff preserves Resume/Fork phases and new capability/ask flags.
@(test)
test_gemini_acp_handoff_new_phases_and_fields :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for ph in ([2]Acp_Phase{Acp_Resume{11}, Acp_Fork{12}}) {
		job: Daemon_Job
		job.acp = new(Acp_Run)
		job.acp.phase = ph
		job.acp.can_eager_mcp = true
		job.acp.can_resume = true
		job.acp.can_fork = true
		job.acp.can_add_dirs = true
		job.acp.fork_sid = strings.clone("parent-1")
		job.acp.db_start_idx = 42
		append(&job.acp.perms, Acp_Pending_Perm{
			rpc_id     = strings.clone(`"q1"`),
			request_id = strings.clone("acp-ask-1"),
			tool_call  = strings.clone("interaction_1"),
			is_ask     = true,
		})
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"x":1`)
		acp_handoff_write(&sb, &job)
		strings.write_byte(&sb, '}')
		v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		back: Daemon_Job
		acp_handoff_read(v.(json.Object), &back)
		testing.expect_value(t, back.acp.phase, ph)
		testing.expect(t, back.acp.can_eager_mcp && back.acp.can_resume && back.acp.can_fork && back.acp.can_add_dirs)
		testing.expect_value(t, back.acp.fork_sid, "parent-1")
		testing.expect_value(t, back.acp.db_start_idx, i64(42))
		testing.expect_value(t, len(back.acp.perms), 1)
		if len(back.acp.perms) == 1 do testing.expect(t, back.acp.perms[0].is_ask)
		acp_run_free(&job)
		acp_run_free(&back)
	}
}

when ODIN_OS == .Darwin {
	@(test)
	test_gemini_acp_parity_visual_cards :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		context.allocator = runtime.default_allocator()

		out_dir, has_out := os.lookup_env("DIRI_GEMINI_PARITY_PNG", context.allocator)
		if !has_out || len(out_dir) == 0 {
			delete(out_dir)
			return // visual capture runs on demand
		}
		defer delete(out_dir)
		_ = os.make_directory_all(out_dir)

		saved := test_home_save()
		home := fmt.aprintf("%s/../build/test-homes/gem-parity-vis-%d", #directory, os.get_pid())
		wl_remove_tree(home)
		_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
		_ = os.make_directory_all(fmt.tprintf("%s/app", home))
		defer {
			test_home_restore(saved)
			wl_remove_tree(home)
			delete(home)
		}

		testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
		qcap: i32 = 0
		quads := diri_os_headless_quad_buf(&qcap)
		diri_os_wake_owner_only(true)
		os.set_env("HOME", home)
		app_init()
		g_app.ui_view.path = ""
		g_app.onboarding.active = false
		g_app.client.has_state = true
		g_app.dark_mode = true
		defer {
			field_clear(&g_app.composer_field)
			thread_drafts_destroy(&g_app)
			agent_events_clear_thread("t-gem-vis")
			diri_os_wake_owner_only(false)
			store_state_destroy(&g_app.client.state)
			g_app.client.state = {}
			g_app.agent_count, g_app.active_agent = 0, -1
		}

		render_shot :: proc(t: ^testing.T, quads: [^]Quad, qcap: i32, dir, name: string, w: f32 = 1040, h: f32 = 720) {
			qc: i32 = 0
			bg: [4]f32
			dirty: bool
			ime: [4]f32
			for _ in 0 ..< 8 {
				diri_os_headless_frame_tick()
				_ = app_frame(nil, 0, w, h, 1.0 / 60, quads, qcap, &qc, &bg, &dirty, &ime)
			}
			bg[3] = 1
			full := fmt.tprintf("%s/%s", dir, name)
			cp := strings.clone_to_cstring(full, context.temp_allocator)
			testing.expectf(t, diri_os_headless_render_png(cp, qc, w, h, &bg[0]), "render %s", full)
		}

		load_state :: proc(json_s: string) {
			store_state_destroy(&g_app.client.state)
			store_state_init(&g_app.client.state)
			_ = store_state_parse_json(transmute([]u8)json_s, &g_app.client.state)
			g_app.client.dirty_version += 1
			g_app.client.roster_version += 1
			sync_app_from_daemon(&g_app)
			select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-gem-vis"))
			g_app.chat_scroll.offset = 0
		}

		now := diri_now_unix()

		// 1A. BEFORE: Run update_steps shown as raw step + interaction_* shown as generic Allow/Deny approval card.
		agent_events_clear_thread("t-gem-vis")
		load_state(fmt.tprintf(
			`{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"t-gem-vis","group_idx":0,"title":"Database migration","cwd":"%s/app","model_id":"gemini-4-neon-high","last_provider":"gemini","running":true,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Help me set up local storage for session metadata and ask before picking the engine."}},{{"model_id":"gemini-4-neon-high","text":"","steps":["Run update_steps","Which database should we use?"]}}],"tool_approvals":[{{"id":"acp-1","tool":"other","title":"Which database should we use?","detail":"","msg_idx":1,"created_at":%d,"acp":true}}]}}]}}`,
			home, home, now, now,
		))
		render_shot(t, quads, qcap, out_dir, "01-before-ask-and-plan.png")

		// 1B. AFTER: Run update_steps converted into live Plan checklist + interaction_* routed to AskUserQuestion card.
		agent_events_clear_thread("t-gem-vis")
		plan_evs := agent_events_parse_line(.Acp, `{"sessionUpdate":"plan","entries":[{"content":"Inspect existing storage schema","priority":"medium","status":"completed"},{"content":"Choose storage engine with user","priority":"medium","status":"in_progress"},{"content":"Wire migration and unit tests","priority":"medium","status":"pending"}]}`)
		agent_events_apply("t-gem-vis", plan_evs)
		load_state(fmt.tprintf(
			`{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"t-gem-vis","group_idx":0,"title":"Database migration","cwd":"%s/app","model_id":"gemini-4-neon-high","last_provider":"gemini","running":true,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Help me set up local storage for session metadata and ask before picking the engine."}},{{"model_id":"gemini-4-neon-high","text":"","steps":["Updated plan"]}}],"pending_ask":{{"id":"acp-ask-1","provider":"acp","tool_use_id":"interaction_1","msg_idx":1,"questions":[{{"header":"Question","question":"Which database should we use?","multiSelect":false,"options":[{{"label":"PostgreSQL"}},{{"label":"SQLite"}},{{"label":"DuckDB"}}]}}]}}}}]}}`,
			home, home, now,
		))
		render_shot(t, quads, qcap, out_dir, "01-after-ask-and-plan.png")

		// 2A. BEFORE: Unparsed Google account verification error dumps raw JSON/URL with no Verify button.
		agent_events_clear_thread("t-gem-vis")
		load_state(fmt.tprintf(
			`{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"t-gem-vis","group_idx":0,"title":"Database migration","cwd":"%s/app","model_id":"gemini-4-neon-high","last_provider":"gemini","running":false,"last_error":"Gemini declined to answer.","updated_at":%d,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Run the migration check."}},{{"model_id":"gemini-4-neon-high","text":"","steps":[]}}]}}]}}`,
			home, home, now,
		))
		render_shot(t, quads, qcap, out_dir, "02-before-validation-error.png")

		// 2B. AFTER: VALIDATION_REQUIRED shows clean sentence + primary "Verify account" button.
		load_state(fmt.tprintf(
			`{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"t-gem-vis","group_idx":0,"title":"Database migration","cwd":"%s/app","model_id":"gemini-4-neon-high","last_provider":"gemini","running":false,"last_error":"Verify your Google account, then retry this turn.\nhttps://accounts.google.com/verify?token=example","updated_at":%d,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Run the migration check."}},{{"model_id":"gemini-4-neon-high","text":"","steps":[]}}]}}]}}`,
			home, home, now,
		))
		render_shot(t, quads, qcap, out_dir, "02-after-validation-error.png")

		// 3. AFTER: Subagents (batch + forwarded child step) and QUOTA_EXHAUSTED pause with reset timer.
		s1 := subagent_make_record('S', {"sub-1", fmt.tprintf("%d", now - 8), "0", "Codebase Researcher", "Audit ACP session capabilities and eager MCP setup"}, context.temp_allocator)
		c1 := subagent_make_record('C', {"sub-1", "", "Read src/acp_driver.odin"}, context.temp_allocator)
		r1 := subagent_make_record('R', {"sub-1", "done", "4200", "Verified session/resume, session/fork, and eagerMcpServers."}, context.temp_allocator)
		s2 := subagent_make_record('S', {"sub-batch#1", fmt.tprintf("%d", now - 4), "0", "Reviewer", "Check memory ownership and daemon handoff"}, context.temp_allocator)
		r2 := subagent_make_record('R', {"sub-batch#1", "done", "2100", "Zero leaks in tracking allocator."}, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"groups":[{{"name":"diri","path":"%s/app"}}],"threads":[{{"id":"t-gem-vis","group_idx":0,"title":"Antigravity ACP audit","cwd":"%s/app","model_id":"gemini-4-neon-high","last_provider":"gemini","running":false,"limit_at":%d,"limit_known":true,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"gemini-4-neon-high","text":"Audit the Antigravity ACP driver in parallel."}},{{"model_id":"gemini-4-neon-high","text":"Both subagents finished their checks. Pausing until the quota window resets to apply the final patch.","steps":[`, home, home, now + 1800, now)
		for st, i in ([5]string{s1, c1, r1, s2, r2}) {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, st)
		}
		strings.write_string(&sb, `]}]}]}`)
		load_state(strings.to_string(sb))
		render_shot(t, quads, qcap, out_dir, "03-after-subagents-and-quota.png")
	}
}
