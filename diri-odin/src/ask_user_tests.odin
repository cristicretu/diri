package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
ask_test_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-ask-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
ask_test_script :: proc(path, dir, body: string) {
	text, _ := strings.replace_all(body, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(path, text)
	_ = os.chmod(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
}

@(private = "file")
ask_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

// Runs the daemon's job loop (daemon_run step 3) until `until` holds or every job is finished.
// Returns on the event, not on a clock: the timeout only stops a hung fake. It was 8 s, and a
// full-suite run on a loaded machine (parallel builds) could take longer to start the fake agent,
// so the turn "finished" with no output at all (empty codex_sid, no question).
@(private = "file")
ask_test_pump :: proc(d: ^Daemon, until: proc(d: ^Daemon) -> bool, timeout_ms: int = 120_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		if until != nil && until(d) do return true
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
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
ask_test_has_question :: proc(d: ^Daemon) -> bool {
	return len(d.state.threads) > 0 && pending_ask_active(&d.state.threads[0].pending_ask)
}

@(private = "file")
ask_test_daemon_cleanup :: proc(d: ^Daemon) {
	for &j in d.jobs {
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
	store_state_destroy(&d.state)
}

// A fake `claude` asks AskUserQuestion over the stdio control protocol, then a Bash permission;
// the daemon must hold the turn, answer with the person's choice, deny Bash, and close stdin on result.
@(test)
test_ask_claude_daemon_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ask_test_dir("claude")
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/claude", dir)
	ask_test_script(script, dir, `#!/bin/bash
D="@D@"
read -r first; printf '%s\n' "$first" > "$D/prompt.json"
printf '%s\n' "$*" > "$D/argv.txt"
echo '{"type":"system","subtype":"init","session_id":"sess-fake"}'
echo '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Pick a color?","header":"Color","options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}],"multiSelect":false}]},"tool_use_id":"toolu_1"}}'
read -r answer; printf '%s\n' "$answer" > "$D/answer.json"
echo '{"type":"control_request","request_id":"req-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"toolu_2"}}'
read -r deny; printf '%s\n' "$deny" > "$D/deny.json"
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Blue it is."}]},"session_id":"sess-fake"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Blue it is.","session_id":"sess-fake"}'
cat > /dev/null
echo eof > "$D/eof"
`)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ask"), title = strings.clone("Ask"), model_id = strings.clone("claude-opus-5-5"), running = true})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("can u ask user question?")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})

	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "can u ask user question?", context.temp_allocator, nil, nil, true)
	argv[0] = strings.clone_to_cstring(script, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-ask"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	testing.expect(t, ask_job_send_prompt(&d.jobs[0], "can u ask user question?"))

	testing.expect(t, ask_test_pump(&d, ask_test_has_question), "question arrives")
	pa := &d.state.threads[0].pending_ask
	testing.expect_value(t, pa.provider, "claude")
	testing.expect_value(t, pa.id, "req-1")
	testing.expect_value(t, len(pa.questions), 1)
	testing.expect_value(t, pa.questions[0].options[1].label, "Blue")
	testing.expect(t, len(d.jobs) == 1 && !d.jobs[0].exited, "turn waits for the person")

	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"t-ask","id":"req-1","answers":["Blue"]}`)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask), "answer clears the card")
	// Bash is an ordinary approval now (approvals.odin): the person denies it.
	testing.expect(t, ask_test_pump(&d, proc(d: ^Daemon) -> bool {return len(d.state.threads[0].tool_approvals) > 0}), "approval queued")
	daemon_handle_client_line(&d, -1, `{"op":"approval_decide","thread_id":"t-ask","id":"req-2","decision":"deny"}`)
	testing.expect(t, ask_test_pump(&d, nil), "turn finishes")

	ans := ask_test_read(fmt.tprintf("%s/answer.json", dir))
	testing.expect(t, strings.contains(ans, `"request_id":"req-1"`), ans)
	testing.expect(t, strings.contains(ans, `"behavior":"allow"`), ans)
	testing.expect(t, strings.contains(ans, `"answers":{"Pick a color?":"Blue"}`), ans)
	testing.expect(t, strings.contains(ans, `"updatedInput":{"questions":[{`) && strings.contains(ans, `"question":"Pick a color?"`), ans)
	den := ask_test_read(fmt.tprintf("%s/deny.json", dir))
	testing.expect(t, strings.contains(den, `"behavior":"deny"`) && strings.contains(den, `"request_id":"req-2"`), den)
	testing.expect(t, strings.contains(ask_test_read(fmt.tprintf("%s/prompt.json", dir)), `"text":"can u ask user question?"`))
	av := ask_test_read(fmt.tprintf("%s/argv.txt", dir))
	testing.expect(t, strings.contains(av, "--input-format stream-json --permission-prompt-tool stdio"), av)
	testing.expect(t, !strings.contains(av, "can u ask"), "prompt is not on argv")
	testing.expect(t, os.exists(fmt.tprintf("%s/eof", dir)), "stdin closed after result")

	th := &d.state.threads[0]
	testing.expect(t, !th.running)
	testing.expect_value(t, th.messages[1].text, "Blue it is.")
	testing.expect_value(t, len(th.messages[1].asked), 2) // the question, then the denied command
	if len(th.messages[1].asked) == 2 {
		testing.expect(t, th.messages[1].asked[1].denied)
		testing.expect_value(t, th.messages[1].asked[0].header, "Color")
		testing.expect_value(t, th.messages[1].asked[0].answer, "Blue")
	}
	testing.expect_value(t, th.claude_sid, "sess-fake")
}

// A fake `codex exec` asks with request_user_input_async (rollout only, plain text on stdout); the
// daemon raises the card after the turn, and the answer resumes the thread as the next message.
@(test)
test_ask_codex_daemon_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ask_test_dir("codex")
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/codex", dir)
	ask_test_script(script, dir, `#!/bin/bash
D="@D@"
case " $* " in
*" resume "*)
  printf '%s\n' "$@" > "$D/resume_argv.txt"
  echo '{"type":"thread.started","thread_id":"thr-fake-0001"}'
  echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Tea, nice."}}'
  echo '{"type":"turn.completed"}'
  ;;
*)
  mkdir -p "$D/sessions/2026/12/08"
  NOW=$(( $(date +%s) * 1000 + 1 ))
  echo '{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"call_q1","content":[{"type":"Text","text":"Which would you pick?"}],"delivery":"async","questions":[{"title":"Which would you pick for a short break?","options":["Coffee","Tea","A walk"]}]},"completed_at_ms":'"$NOW"'}}' > "$D/sessions/2026/12/08/rollout-2026-12-08T12-00-00-thr-fake-0001.jsonl"
  echo '{"type":"thread.started","thread_id":"thr-fake-0001"}'
  echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Which would you pick for a short break?\n- Coffee\n- Tea\n- A walk"}}'
  echo '{"type":"turn.completed"}'
  ;;
esac
`)

	g_ask_agent_bin_override[.Codex] = script
	g_ask_codex_home_override = dir
	defer {
		g_ask_agent_bin_override[.Codex] = ""
		g_ask_codex_home_override = ""
	}

	spec := model_spec_by_id("gpt-6.2-sol")
	testing.expect_value(t, spec.provider, Agent_Provider.Codex)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx"), title = strings.clone("Codex"), model_id = strings.clone(spec.id), group_idx = -1})

	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-cx","group_idx":-1,"model_id":"gpt-6.2-sol","prompt":"try it","cwd":""}`)
	testing.expect_value(t, len(d.jobs), 1)
	testing.expect(t, ask_test_pump(&d, nil), "first turn finishes")
	th := &d.state.threads[0]
	testing.expect_value(t, th.codex_sid, "thr-fake-0001")
	testing.expect(t, pending_ask_active(&th.pending_ask), "async question raised after the turn")
	testing.expect_value(t, th.pending_ask.provider, "codex")
	testing.expect_value(t, th.pending_ask.msg_idx, 1)
	if len(th.pending_ask.questions) == 1 {
		testing.expect_value(t, len(th.pending_ask.questions[0].options), 3)
	}

	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"t-cx","id":"call_q1","answers":["Tea"]}`)
	th = &d.state.threads[0]
	testing.expect(t, !pending_ask_active(&th.pending_ask))
	testing.expect_value(t, len(d.jobs), 1)
	testing.expect(t, ask_test_pump(&d, nil), "answer turn finishes")
	th = &d.state.threads[0]
	rv := ask_test_read(fmt.tprintf("%s/resume_argv.txt", dir))
	testing.expect(t, strings.contains(rv, "thr-fake-0001"), rv)
	testing.expect(t, strings.contains(rv, "Which would you pick for a short break?\nTea"), rv)
	testing.expect_value(t, len(th.messages), 4)
	if len(th.messages) == 4 {
		testing.expect_value(t, len(th.messages[1].asked), 1)
		testing.expect_value(t, th.messages[2].text, "Which would you pick for a short break?\nTea")
		testing.expect_value(t, th.messages[3].text, "Tea, nice.")
	}
	testing.expect(t, !pending_ask_active(&th.pending_ask), "no new question on the answer turn")
}
