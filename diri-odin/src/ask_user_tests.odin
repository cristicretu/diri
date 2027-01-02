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
	delete(d.reap_pids); delete(d.reap_hard)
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
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ask"), title = strings.clone("Ask"), model_id = strings.clone("claude-opus-5-5"), running = true, perm_mode = .Ask})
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

// A fake `codex app-server` asks with request_user_input_async (the questions ride on the
// agentMessage item); the daemon raises the card after the turn, and the answer resumes the thread
// as the next message.
@(test)
test_ask_codex_daemon_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ask_test_dir("codex")
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/fake.py", dir), FAKE_CODEX_APP_SERVER) // codex_server_tests.odin
	script := fmt.tprintf("%s/codex", dir)
	ask_test_script(script, dir, `#!/bin/sh
CODEX_FAKE_LOG="@D@/log.jsonl" exec /usr/bin/python3 "@D@/fake.py"
`)

	g_ask_agent_bin_override[.Codex] = script
	defer g_ask_agent_bin_override[.Codex] = ""

	spec := model_spec_by_id("gpt-6.2-sol")
	testing.expect_value(t, spec.provider, Agent_Provider.Codex)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx"), title = strings.clone("Codex"), model_id = strings.clone(spec.id), group_idx = -1})

	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-cx","group_idx":-1,"model_id":"gpt-6.2-sol","prompt":"ask","cwd":""}`)
	testing.expect_value(t, len(d.jobs), 1)
	testing.expect(t, ask_test_pump(&d, nil), "first turn finishes")
	th := &d.state.threads[0]
	if th.codex_sid != "thr-1" do fmt.eprintfln("codex round trip: no thread id; last_error=%q log=%q", th.last_error, ask_test_read(fmt.tprintf("%s/log.jsonl", dir)))
	testing.expect_value(t, th.codex_sid, "thr-1")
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
	rv := ask_test_read(fmt.tprintf("%s/log.jsonl", dir))
	testing.expect(t, strings.contains(rv, `"method":"thread/resume","params":{"threadId":"thr-1"`), rv)
	testing.expect(t, strings.contains(rv, `Which would you pick for a short break?\nTea`), rv)
	testing.expect_value(t, len(th.messages), 4)
	if len(th.messages) == 4 {
		testing.expect_value(t, len(th.messages[1].asked), 1)
		testing.expect_value(t, th.messages[2].text, "Which would you pick for a short break?\nTea")
		testing.expect_value(t, th.messages[3].text, "Got: Tea")
	}
	testing.expect(t, !pending_ask_active(&th.pending_ask), "no new question on the answer turn")
}

// Multiple choice, several questions in one call, a typed ("Other") answer and a dismissed
// question, answered with the exact lines the app writes (answer_cards_tests.odin): what reaches
// Claude is its own AskUserQuestion answer shape, and the turn goes on after each card.
@(test)
test_ask_claude_multi_questions_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ask_test_dir("claude-multi")
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/claude", dir)
	ask_test_script(script, dir, `#!/bin/bash
D="@D@"
read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-m"}'
echo '{"type":"control_request","request_id":"q-1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which checks should run before the release?","header":"Checks","options":[{"label":"Lint"},{"label":"Tests","description":"Unit and integration"},{"label":"Typecheck"},{"label":"Build"}],"multiSelect":true},{"question":"When should it ship?","header":"Release","options":[{"label":"Today"},{"label":"Tomorrow"}],"multiSelect":false},{"question":"Anything else?","header":"Notes","options":[{"label":"No"},{"label":"Yes"}],"multiSelect":false}]},"tool_use_id":"tu-m1"}}'
read -r a1; printf '%s\n' "$a1" > "$D/a1.json"
echo '{"type":"control_request","request_id":"q-2","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Tag the release?","header":"Tag","options":[{"label":"Yes"},{"label":"No"}],"multiSelect":false}]},"tool_use_id":"tu-m2"}}'
read -r a2; printf '%s\n' "$a2" > "$D/a2.json"
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Running lint and typecheck."}]},"session_id":"sess-m"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Running lint and typecheck.","session_id":"sess-m"}'
cat > /dev/null
`)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("s-a"), title = strings.clone("Release"), model_id = strings.clone("claude-opus-5-5"), running = true})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("prepare the release")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})
	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "prepare the release", context.temp_allocator, nil, nil, true)
	argv[0] = strings.clone_to_cstring(script, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("s-a"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-5"), pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = in_fd, started_at = diri_now_unix()})
	testing.expect(t, ask_job_send_prompt(&d.jobs[0], "prepare the release"))

	testing.expect(t, ask_test_pump(&d, ask_test_has_question), "three questions arrive as one card")
	pa := &d.state.threads[0].pending_ask
	testing.expect_value(t, len(pa.questions), 3)
	if len(pa.questions) == 3 {
		testing.expect(t, pa.questions[0].multi_select && !pa.questions[1].multi_select)
		testing.expect_value(t, len(pa.questions[0].options), 4)
	}
	// The card's answers: two toggles, a pick, and typed text in place of an option.
	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"s-a","id":"q-1","answers":["Lint, Typecheck","Tomorrow","Skip the changelog this time"]}`)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask), "answer clears the card")
	testing.expect(t, ask_test_pump(&d, proc(d: ^Daemon) -> bool {return pending_ask_active(&d.state.threads[0].pending_ask) && d.state.threads[0].pending_ask.id == "q-2"}), "the turn goes on to the next question")
	daemon_handle_client_line(&d, -1, `{"op":"ask_dismiss","thread_id":"s-a","id":"q-2"}`)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask), "dismiss clears the card")
	// A stale answer for a card already gone is ignored.
	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"s-a","id":"q-2","answers":["Yes"]}`)
	testing.expect(t, ask_test_pump(&d, nil), "turn finishes")

	a1 := strings.trim_space(ask_test_read(fmt.tprintf("%s/a1.json", dir)))
	testing.expect(t, strings.has_prefix(a1, `{"type":"control_response","response":{"subtype":"success","request_id":"q-1","response":{"behavior":"allow","updatedInput":{"questions":[`), a1)
	testing.expect(t, strings.has_suffix(a1, `"answers":{"Which checks should run before the release?":"Lint, Typecheck","When should it ship?":"Tomorrow","Anything else?":"Skip the changelog this time"}},"toolUseID":"tu-m1"}}}`), a1)
	testing.expect(t, strings.contains(a1, `"multiSelect":true`), "Claude's questions go back as it sent them")
	a2 := strings.trim_space(ask_test_read(fmt.tprintf("%s/a2.json", dir)))
	testing.expect_value(t, a2, `{"type":"control_response","response":{"subtype":"success","request_id":"q-2","response":{"behavior":"deny","message":"The user dismissed the question without answering.","toolUseID":"tu-m2"}}}`)

	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[1].text, "Running lint and typecheck.")
	testing.expect_value(t, len(th.messages[1].asked), 3)
	if len(th.messages[1].asked) == 3 {
		testing.expect_value(t, th.messages[1].asked[0].answer, "Lint, Typecheck")
		testing.expect_value(t, th.messages[1].asked[2].answer, "Skip the changelog this time")
	}
}

// Codex asking two questions at once: the card's two answers go back as one next message, each
// answer under its question, and the card is gone.
@(test)
test_ask_codex_two_questions_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ask_test_dir("codex2")
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/fake.py", dir), FAKE_CODEX_APP_SERVER) // codex_server_tests.odin
	script := fmt.tprintf("%s/codex", dir)
	ask_test_script(script, dir, `#!/bin/sh
CODEX_FAKE_LOG="@D@/log.jsonl" exec /usr/bin/python3 "@D@/fake.py"
`)
	g_ask_agent_bin_override[.Codex] = script
	defer g_ask_agent_bin_override[.Codex] = ""
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx2"), title = strings.clone("Codex"), model_id = strings.clone("gpt-6.2-sol"), group_idx = -1})

	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-cx2","group_idx":-1,"model_id":"gpt-6.2-sol","prompt":"ask2","cwd":""}`)
	testing.expect(t, ask_test_pump(&d, nil), "first turn finishes")
	th := &d.state.threads[0]
	testing.expect(t, pending_ask_active(&th.pending_ask), "async questions raised after the turn")
	testing.expect_value(t, len(th.pending_ask.questions), 2)
	if len(th.pending_ask.questions) == 2 {
		testing.expect_value(t, th.pending_ask.questions[1].question, "Add a cache?")
		testing.expect_value(t, th.pending_ask.questions[1].options[1].label, "No")
	}
	daemon_handle_client_line(&d, -1, `{"op":"ask_answer","thread_id":"t-cx2","id":"call_q2","answers":["SQLite","No"]}`)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask))
	testing.expect(t, ask_test_pump(&d, nil), "answer turn finishes")
	rv := ask_test_read(fmt.tprintf("%s/log.jsonl", dir))
	testing.expect(t, strings.contains(rv, `Which database?\nSQLite\n\nAdd a cache?\nNo`), rv)
	th = &d.state.threads[0]
	testing.expect_value(t, th.messages[len(th.messages) - 1].text, "Got: No")
	testing.expect(t, !pending_ask_active(&th.pending_ask))
}

// An actual child process reads the send before ⌘Z, and the next invocation resumes at the
// last *kept* block. The test agent never reads an account or writes a real transcript.
@(test)
test_undo_send_claude_process_and_next_launch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	diri_posix_ignore_sigpipe() // like the daemon, when a test process exits between two writes
	dir := ask_test_dir("undo-send")
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/claude", dir)
	code := `#!/bin/bash
read -r first
case "$first" in
  *'"uuid":"m-one"'*) uuid=kept-block ;;
  *'"uuid":"m-two"'*)
    echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Partial"}}}'
    exec sleep 30 ;;
  *'"uuid":"m-three"'*)
    case " $* " in *" --resume sess-test --resume-session-at kept-block --resume-drops-turn m-two "*) ;; *) exit 11 ;; esac
    uuid=next-block ;;
  *'"uuid":"m-four"'*)
    case " $* " in *" --resume-session-at "*) exit 13 ;; *" --resume sess-test "*) ;; *) exit 14 ;; esac
    uuid=last-block ;;
  *) exit 12 ;;
esac
echo '{"type":"assistant","uuid":"'"$uuid"'","session_id":"sess-test","message":{"content":[{"type":"text","text":"Reply"}]}}'
echo '{"type":"result","subtype":"success","session_id":"sess-test","is_error":false,"result":"Reply"}'
`
	// Like the real one, it knows a message only by a UUID.
	for jid in ([]string{"m-one", "m-two", "m-three", "m-four"}) do code, _ = strings.replace_all(code, jid, claude_msg_uuid(jid), context.temp_allocator)
	ask_test_script(script, dir, code)
	g_ask_agent_bin_override[.Claude] = script
	defer g_ask_agent_bin_override[.Claude] = ""
	d: Daemon
	store_state_init(&d.state)
	defer ask_test_daemon_cleanup(&d)
	defer turn_resume_daemon_destroy(&d.turn_resume)
	d.turn_resume.journal_path = fmt.aprintf("%s/turns.json", dir)
	send :: proc(d: ^Daemon, jid: string) {
		daemon_handle_client_line(d, -1, fmt.tprintf(`{{"op":"send","thread_id":"t-1-cabc","group_idx":-1,"model_id":"claude-opus-5-5","msg_id":"%s","prompt":"Try again"}}`, jid))
	}
	send(&d, "m-one")
	if !testing.expect(t, ask_test_pump(&d, nil)) do return
	th := &d.state.threads[0]
	testing.expect_value(t, th.messages[1].claude_uuid, "kept-block")
	send(&d, "m-two")
	partial :: proc(d: ^Daemon) -> bool {
		msgs := d.state.threads[0].messages[:]
		return len(msgs) == 4 && msgs[3].text == "Partial"
	}
	if !testing.expect(t, ask_test_pump(&d, partial, 5000)) do return
	daemon_handle_client_line(&d, -1, `{"op":"undo_send","thread_id":"t-1-cabc","msg_id":"m-two"}`)
	if !testing.expect(t, !th.running && len(th.messages) == 2 && len(d.jobs) == 0) do return
	for pid in d.reap_pids {
		ec: i32
		start := time.tick_now()
		for diri_proc_wait_nonblock(pid, &ec) == 0 && time.tick_since(start) < 3*time.Second do time.sleep(time.Millisecond)
		testing.expect(t, time.tick_since(start) < 3*time.Second, "agent stopped")
	}
	send(&d, "m-three")
	if !testing.expect(t, ask_test_pump(&d, nil)) do return
	testing.expect_value(t, th.claude_sid, "sess-test")
	testing.expect_value(t, th.claude_resume_at, "")
	if testing.expect_value(t, len(th.messages), 4) do testing.expect_value(t, th.messages[3].claude_uuid, "next-block")
	// One that waited for the turn before it can be taken back as well, once it has started.
	d.journal.pending_jid = strings.clone("m-four")
	_ = daemon_enqueue_message(&d, 0, model_spec_by_id("claude-opus-5-5"), "Try again", "", nil)
	testing.expect(t, daemon_maybe_drain_next_queued(&d, "t-1-cabc"))
	if !testing.expect(t, ask_test_pump(&d, nil)) do return
	if testing.expect_value(t, len(th.messages), 6) {
		testing.expect_value(t, th.messages[5].claude_uuid, "last-block")
		testing.expect(t, th.messages[5].undo_since != {})
	}
}
