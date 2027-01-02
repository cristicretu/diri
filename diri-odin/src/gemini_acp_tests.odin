package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

FAKE_AGY_ACP :: #load("testdata/fake_agy_acp.py", string)

@(private = "file")
gem_test_setup :: proc(name: string) -> (dir, log, agy: string) {
	dir = fmt.tprintf("%s/diri-gem-acp-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	log = fmt.tprintf("%s/log.jsonl", dir)
	script := fmt.tprintf("%s/fake_agy_acp.py", dir)
	_ = os.write_entire_file(script, FAKE_AGY_ACP)
	agy = fmt.tprintf("%s/agy", dir)
	_ = os.write_entire_file(agy, fmt.tprintf("#!/bin/sh\nAGY_FAKE_LOG='%s' exec /usr/bin/python3 '%s' \"$@\"\n", log, script))
	_ = os.chmod(agy, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
gem_test_daemon :: proc(d: ^Daemon, mode: Perm_Mode, sid := "") {
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-gem"), title = strings.clone("Gemini"), model_id = strings.clone("gemini-4-neon-high"),
		cwd = strings.clone("/tmp"), perm_mode = mode, gemini_sid = strings.clone(sid), group_idx = -1,
	})
}

@(private = "file")
gem_test_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
}

// One Gemini turn the way daemon_launch_thread_turn starts it: `agy acp` argv, ACP begin, setup.
@(private = "file")
gem_test_turn :: proc(t: ^testing.T, d: ^Daemon, agy, prompt: string) {
	th := &d.state.threads[0]
	spec := Model_Spec{id = "gemini-4-neon-high", label = "Gemini 4 Neon", provider = .Gemini}
	fresh := acp_launch_prepare(th, spec, prompt, nil)
	effective := build_effective_prompt(th, .Gemini, prompt, context.temp_allocator)
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone(prompt)})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	th.running = true
	argv := gemini_acp_argv(nil, th.perm_mode)
	argv[0] = strings.clone_to_cstring(agy, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone(th.id), msg_idx = len(th.messages) - 1, provider = .Gemini, model_id = strings.clone(th.model_id), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	job := &d.jobs[len(d.jobs) - 1]
	acp_job_begin(d, job, effective, fresh, "/tmp")
	gemini_acp_job_setup(job, spec, th.perm_mode)
	// The servers session/new|load names (no daemon socket here): the fake has computer use only then.
	if len(job.acp.mcp_sock) == 0 {
		job.acp.mcp_exe = strings.clone("/fake/diri-odin")
		job.acp.mcp_sock = strings.clone("/fake/diri.sock")
		job.acp.mcp_cua = strings.clone("/fake/diri-cua")
	}
}

@(private = "file")
gem_test_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 30_000) -> bool {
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
gem_test_has_card :: proc(d: ^Daemon) -> bool {
	return len(d.state.threads[0].tool_approvals) > 0
}

@(private = "file")
gem_test_decide :: proc(d: ^Daemon, decision: string) {
	th := &d.state.threads[0]
	line := fmt.tprintf(`{{"op":"approval_decide","thread_id":"t-gem","id":"%s","decision":"%s"}}`, th.tool_approvals[0].id, decision)
	v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	_ = approvals_daemon_handle_op(d, "approval_decide", v.(json.Object))
}

@(private = "file")
gem_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

// Auto-edit, an old `agy -p` conversation: session/load takes its id, the model and mode are set
// before the prompt, computer use asks on the card, Deny shows a named denied step and a
// "Denied" row instead of a silent, empty reply.
@(test)
test_gemini_acp_computer_use_asks_and_deny_is_visible :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, log, agy := gem_test_setup("deny")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir) // g_approval_hooks is shared with acp_tests.odin
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}
	d: Daemon
	gem_test_daemon(&d, .Auto_Edit, "p-conv-1")
	defer gem_test_cleanup(&d)

	gem_test_turn(t, &d, agy, "use computer use to open a new tab in the browser")
	testing.expect(t, gem_test_pump(&d, gem_test_has_card), "the computer-use call becomes an approval card")
	th := &d.state.threads[0]
	if len(th.tool_approvals) == 0 do return
	a := &th.tool_approvals[0]
	testing.expect_value(t, a.title, "Computer use · open app")
	testing.expect_value(t, a.detail, "app: Safari")
	testing.expect(t, a.acp)
	testing.expect_value(t, a.rule_label, "Always allow open app")
	msg := &th.messages[len(th.messages) - 1]
	testing.expect_value(t, msg.steps[len(msg.steps) - 1], "Computer use · open app")

	gem_test_decide(&d, "deny")
	testing.expect(t, gem_test_pump(&d, nil), "turn ends")
	th = &d.state.threads[0]
	msg = &th.messages[len(th.messages) - 1]
	testing.expect_value(t, len(msg.steps), 1)
	if len(msg.steps) == 1 do testing.expect_value(t, msg.steps[0], "Denied: Computer use · open app")
	testing.expect_value(t, msg.text, "") // the replayed old reply is not shown again
	testing.expect_value(t, th.last_error, "") // the "Denied" row below says it; no second line
	testing.expect_value(t, len(msg.asked), 1)
	if len(msg.asked) == 1 do testing.expect(t, msg.asked[0].denied)
	testing.expect_value(t, len(th.tool_approvals), 0)

	wire := gem_test_read(log)
	testing.expect(t, strings.contains(wire, `ARGV ["acp"]`), "agy acp, no skip flag in Auto-edit")
	testing.expect(t, strings.contains(wire, `"method":"session/load","params":{"sessionId":"p-conv-1"`), "the -p conversation id resumes")
	testing.expect(t, strings.contains(wire, `"mcpServers":[{"name":"diri"`) && strings.contains(wire, `{"name":"diri-computer-use","command":"/fake/diri-cua"`), "Diri's servers go in the session, where agy waits for them")
	testing.expect(t, strings.contains(wire, `"session/set_model","params":{"sessionId":"p-conv-1","modelId":"gemini-4-neon-high"}`), "model + effort variant set")
	testing.expect(t, strings.contains(wire, `"session/set_mode","params":{"sessionId":"p-conv-1","modeId":"accept-edits"}`), "Auto-edit = accept-edits")
	testing.expect(t, strings.contains(wire, `"optionId":"deny"`), "Deny answered reject_once")
	testing.expect_value(t, th.gemini_sid, "p-conv-1")
}

// Allow once runs the tool; Plan denies without a card; Full passes the skip flag and nothing asks.
@(test)
test_gemini_acp_modes_allow_plan_full :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	acp_test_lock_dirs("/nonexistent-diri-gem") // g_approval_hooks is shared with acp_tests.odin
	defer acp_test_unlock_dirs()
	approvals_acp_install()
	defer g_approval_hooks = {}
	{
		dir, log, agy := gem_test_setup("allow")
		defer os.remove_all(dir)
		d: Daemon
		gem_test_daemon(&d, .Ask)
		defer gem_test_cleanup(&d)
		gem_test_turn(t, &d, agy, "open safari")
		testing.expect(t, gem_test_pump(&d, gem_test_has_card))
		if len(d.state.threads[0].tool_approvals) > 0 do gem_test_decide(&d, "allow")
		testing.expect(t, gem_test_pump(&d, nil))
		th := &d.state.threads[0]
		msg := &th.messages[len(th.messages) - 1]
		testing.expect_value(t, msg.text, "Opened Safari.")
		if len(msg.steps) > 0 do testing.expect_value(t, msg.steps[0], "Computer use · open app")
		testing.expect_value(t, th.last_error, "")
		testing.expect_value(t, th.gemini_sid, "agy-new-1") // new session saved for the next turn
		wire := gem_test_read(log)
		testing.expect(t, strings.contains(wire, `"method":"session/new"`))
		testing.expect(t, strings.contains(wire, `"modeId":"default"`), "Ask = agy default mode")
		testing.expect(t, strings.contains(wire, `"optionId":"allow"`))
	}
	{
		dir, log, agy := gem_test_setup("plan")
		defer os.remove_all(dir)
		d: Daemon
		gem_test_daemon(&d, .Plan)
		defer gem_test_cleanup(&d)
		gem_test_turn(t, &d, agy, "open safari")
		testing.expect(t, gem_test_pump(&d, nil))
		th := &d.state.threads[0]
		msg := &th.messages[len(th.messages) - 1]
		if len(msg.steps) > 0 do testing.expect_value(t, msg.steps[0], "Denied: Computer use · open app")
		testing.expect_value(t, th.last_error, "Gemini wasn't allowed to use this tool.")
		wire := gem_test_read(log)
		testing.expect(t, strings.contains(wire, `"modeId":"plan"`))
		testing.expectf(t, strings.contains(wire, `"optionId":"deny"`), "Plan denies without a card: %s", wire)
	}
	{
		dir, log, agy := gem_test_setup("full")
		defer os.remove_all(dir)
		d: Daemon
		gem_test_daemon(&d, .Full)
		defer gem_test_cleanup(&d)
		gem_test_turn(t, &d, agy, "open safari")
		testing.expect(t, gem_test_pump(&d, nil))
		th := &d.state.threads[0]
		testing.expect_value(t, th.messages[len(th.messages) - 1].text, "Opened Safari.")
		wire := gem_test_read(log)
		testing.expect(t, strings.contains(wire, `ARGV ["acp", "--dangerously-skip-permissions"]`))
		testing.expectf(t, !strings.contains(wire, `"session/set_mode"`), "Full sets no mode: %s", wire)
	}
}

@(test)
test_gemini_acp_model_404 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for sid in ([5]string{"404-early", "404-recover", "404-repeat", "404-text", "404-cancel"}) {
		dir, log, agy := gem_test_setup(sid)
		defer os.remove_all(dir)
		acp_test_lock_dirs(dir)
		defer acp_test_unlock_dirs()
		d: Daemon
		gem_test_daemon(&d, .Full, sid)
		defer gem_test_cleanup(&d)
		gem_test_turn(t, &d, agy, "check the file")
		testing.expect(t, gem_test_pump(&d, nil), sid)
		th := &d.state.threads[0]
		wire := gem_test_read(log)
		retry := sid != "404-early" && sid != "404-cancel"
		testing.expect(t, !th.gemini_retrying)
		testing.expect_value(t, strings.count(wire, `"method":"session/prompt"`), retry ? 2 : 1)
		testing.expect_value(t, strings.count(wire, `"text":"continue"`), retry ? 1 : 0)
		testing.expect_value(t, th.gemini_sid, sid)
		testing.expect_value(t, len(th.messages), 2)
		if sid == "404-recover" || sid == "404-text" {
			testing.expect_value(t, th.last_error, "")
			testing.expect_value(t, th.messages[1].text, sid == "404-text" ? "Checking.\n\nFinished." : "Finished.")
		} else {
			testing.expect(t, gemini_model_missing(th.last_error), sid)
		}
	}
}

@(test)
test_gemini_model_banner :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	th := new(Store_Thread, context.temp_allocator)
	append(&th.messages, Store_Message{model_id = "gemini-4-neon-high"})
	defer delete(th.messages)
	comp := Rect{10, 400, 270, 80}
	th.running, th.gemini_retrying = true, true
	pending := gemini_banner(th, comp, 36, .EN)
	testing.expect(t, pending.pad > 0 && pending.change.w == 0)
	th.gemini_retrying = false
	testing.expect_value(t, gemini_banner(th, comp, 0, .EN).pad, f32(0))
	th.running = false
	th.last_error = "NOT_FOUND (code 404): Requested entity was not found."
	for loc in Locale {
		b := gemini_banner(th, comp, 36, loc)
		testing.expect(t, b.card.y + b.card.h == comp.y - 36 - CHAT_NOTICE_GAP)
		testing.expect(t, b.change.w > 0 && b.change.x + b.change.w <= comp.x + comp.w)
	}
	th.messages[0].model_id = "claude-opus-5-5"
	testing.expect(t, !gemini_failed_404(th))
	testing.expect(t, !gemini_model_missing("HTTP 404 file not found"))
}

// Offline, agy opens the session with no models and then calls the chosen one unknown: say what is
// wrong. A model it really doesn't have keeps agy's own words.
@(test)
test_gemini_acp_offline_model_error :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	acp_test_lock_dirs("/nonexistent-diri-gem") // g_approval_hooks is shared with acp_tests.odin
	defer acp_test_unlock_dirs()
	for c in ([?][2]string{
		{"refused-offline", "Gemini couldn't load its models. Check your internet connection, then send again."},
		{"refused-listed", "Gemini can't use gemini-4-neon-high: Unknown model ID: gemini-4-neon-high"},
	}) {
		dir, log, agy := gem_test_setup(c[0])
		defer os.remove_all(dir)
		d: Daemon
		gem_test_daemon(&d, .Auto_Edit, c[0])
		defer gem_test_cleanup(&d)
		gem_test_turn(t, &d, agy, "hello")
		testing.expect(t, gem_test_pump(&d, nil), "turn ends")
		testing.expect_value(t, d.state.threads[0].last_error, c[1])
		testing.expect(t, !strings.contains(gem_test_read(log), `"session/prompt"`))
	}
}
