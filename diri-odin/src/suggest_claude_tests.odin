package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"

// suggest_claude.odin: what Sonnet is given, what is done with its answer, and when it is stopped.
// A script stands in for the CLI.

@(private = "file")
Sug_Rig :: struct {
	d:    Daemon,
	c:    Daemon_Client,
	peer: i32,
	dir:  string,
}

@(private = "file")
sug_begin :: proc(t: ^testing.T, r: ^Sug_Rig, script: string) -> bool {
	r.dir = fmt.aprintf("%s/diri-suggest-%d-%d", os.get_env("TMPDIR", context.temp_allocator), posix.getpid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(r.dir)
	bin := fmt.aprintf("%s/claude", r.dir)
	body := fmt.tprintf("#!/bin/sh\necho \"$@\" > '%s/argv'\necho \"$DISABLE_PROMPT_CACHING $CLAUDE_CODE_DISABLE_CLAUDE_MDS\" > '%s/env'\ncat > '%s/stdin'\n%s\n", r.dir, r.dir, r.dir, script)
	_ = os.write_entire_file(bin, transmute([]u8)body)
	posix.chmod(strings.clone_to_cstring(bin, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	g_suggest_test_bin = bin
	r.d.listen_fd = -1
	store_state_init(&r.d.state)
	append(&r.d.state.threads, Store_Thread{id = strings.clone("t-sug"), title = strings.clone("S"), model_id = strings.clone("claude-opus-5-6"), group_idx = -1})
	th := &r.d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("fix the login form")})
	append(&th.messages, Store_Message{text = strings.clone("Fixed. Want me to commit it?")})
	append(&r.d.jobs, Daemon_Job{thread_id = strings.clone("t-sug"), msg_idx = 1, provider = .Claude, model_id = strings.clone("claude-opus-5-6"), stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	r.peer = ac_connect(&r.c)
	append(&r.d.clients, Daemon_Client_Conn{fd = r.peer})
	return testing.expect(t, r.peer >= 0)
}

@(private = "file")
sug_end :: proc(r: ^Sug_Rig) {
	suggest_claude_drop(&r.d)
	for pid in r.d.reap_pids {
		code: i32
		for _ in 0 ..< 200 {
			if diri_proc_wait_nonblock(pid, &code) != 0 do break
			time.sleep(5 * time.Millisecond)
		}
	}
	delete(r.d.reap_pids); delete(r.d.reap_hard)
	for &j in r.d.jobs do daemon_job_destroy(&j)
	delete(r.d.jobs)
	delete(r.d.clients)
	store_state_destroy(&r.d.state)
	ac_disconnect(&r.c, r.peer)
	daemon_client_destroy(&r.c)
	_ = os.remove_all(r.dir)
	delete(g_suggest_test_bin)
	g_suggest_test_bin = ""
	delete(r.dir)
}

// Runs the loop's part until nothing is being asked, then says what the app was told ("" = nothing).
@(private = "file")
sug_wait :: proc(r: ^Sug_Rig) -> string {
	for _ in 0 ..< 1000 {
		if len(r.d.suggest_jobs) == 0 do break
		suggest_claude_tick(&r.d)
		time.sleep(5 * time.Millisecond)
	}
	return ac_drain(r.c.fd.? or_else -1)
}

@(private = "file")
sug_file :: proc(r: ^Sug_Rig, name: string) -> string {
	data, _ := os.read_entire_file(fmt.tprintf("%s/%s", r.dir, name), context.temp_allocator)
	return string(data)
}

@(test)
test_suggest_claude_asks_a_small_model :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		r: Sug_Rig
		defer sug_end(&r)
		if !sug_begin(t, &r, "echo 'yes, commit it'") do return
		suggest_claude_start(&r.d, &r.d.jobs[0])
		testing.expect_value(t, len(r.d.suggest_jobs), 1)
		heard := sug_wait(&r)
		testing.expect(t, strings.contains(heard, `"ev":"prompt_suggestion","thread_id":"t-sug","msg_idx":1,"text":"yes, commit it"`), heard)
		argv := sug_file(&r, "argv")
		testing.expect(t, strings.contains(argv, "--model sonnet --effort low --no-session-persistence --tools  --strict-mcp-config"), argv)
		testing.expect(t, !strings.contains(argv, "login form"), "the chat isn't in the process list")
		testing.expect_value(t, strings.trim_space(sug_file(&r, "env")), "1 1")
		testing.expect(t, strings.contains(sug_file(&r, "stdin"), "Want me to commit it?"))
	}
}

@(test)
test_suggest_claude_stops_when_nobody_waits :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		r: Sug_Rig
		defer sug_end(&r)
		if !sug_begin(t, &r, "sleep 30; echo late") do return
		th := &r.d.state.threads[0]
		job := &r.d.jobs[0]

		suggest_claude_start(&r.d, job)
		suggest_claude_tick(&r.d)
		testing.expect_value(t, len(r.d.suggest_jobs), 1)
		th.running = true // they sent the next message themselves
		suggest_claude_tick(&r.d)
		testing.expect(t, len(r.d.suggest_jobs) == 0 && len(r.d.reap_pids) == 1, "stopped at once")
		th.running = false

		suggest_claude_start(&r.d, job)
		daemon_handle_client_line(&r.d, -1, `{"op":"save_prefs","prefs":{"prompt_suggestions":false}}`)
		suggest_claude_tick(&r.d)
		testing.expect_value(t, len(r.d.suggest_jobs), 0)
		suggest_claude_start(&r.d, job)
		testing.expect(t, len(r.d.suggest_jobs) == 0, "switched off: not asked")
		r.d.state.prefs.prompt_suggestions = true

		suggest_claude_start(&r.d, job)
		r.d.suggest_jobs[0].since_ms -= SUGGEST_WAIT_MS + 1
		suggest_claude_tick(&r.d)
		testing.expect(t, len(r.d.suggest_jobs) == 0, "too slow")

		// Turns with nothing to follow.
		job.stopped_by_user = true
		suggest_claude_start(&r.d, job)
		job.stopped_by_user = false
		job.exit_code = 1
		suggest_claude_start(&r.d, job)
		job.exit_code = 0
		job.provider = .Codex // it suggests its own (codex_server.odin)
		suggest_claude_start(&r.d, job)
		job.provider = .Claude
		testing.expect_value(t, len(r.d.suggest_jobs), 0)
		testing.expect(t, !strings.contains(ac_drain(r.c.fd.? or_else -1), "prompt_suggestion\","), "and none was shown")
	}
}

@(test)
test_suggest_claude_failed_cli_shows_nothing :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		r: Sug_Rig
		defer sug_end(&r)
		if !sug_begin(t, &r, "echo 'Not logged in'; exit 1") do return
		suggest_claude_start(&r.d, &r.d.jobs[0])
		testing.expect_value(t, sug_wait(&r), "")
	}
}

@(test)
test_suggest_claude_text :: proc(t: ^testing.T) {
	testing.expect_value(t, suggest_claude_text("yes, commit it\n"), "yes, commit it")
	testing.expect_value(t, suggest_claude_text(`"merge it"`), "merge it")
	testing.expect_value(t, suggest_claude_text("NONE"), "")
	testing.expect_value(t, suggest_claude_text("None.\n"), "")
	testing.expect_value(t, suggest_claude_text("none of the tests ran, run them"), "none of the tests ran, run them")
	testing.expect_value(t, suggest_claude_text("The person would likely say:\n\nmerge it"), "") // reasoning, not a message
	testing.expect_value(t, suggest_claude_text(""), "")
}

// The same size for a chat of any length: the first message, the last few, and the end of the reply.
@(test)
test_suggest_claude_prompt_is_the_end_of_the_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th: Store_Thread
	defer delete(th.messages)
	big := strings.repeat("é", 50_000, context.temp_allocator)
	for i in 0 ..< 40 {
		append(&th.messages, Store_Message{from_user = true, text = fmt.tprintf("ask %d %s", i, big)})
		append(&th.messages, Store_Message{text = fmt.tprintf("%s reply %d", big, i)})
	}
	p := suggest_claude_prompt(&th)
	testing.expect(t, len(p) < 12_000, fmt.tprintf("%d bytes", len(p)))
	for want in ([]string{"ask 0 ", "ask 36 ", "ask 39 ", "reply 38", "reply 39\n</agent>\n\nWrite the person's next message."}) do testing.expect(t, strings.contains(p, want), want)
	testing.expect(t, !strings.contains(p, "ask 35 ") && !strings.contains(p, "ask 1 "))
	for r in p do if r == '\uFFFD' {
		testing.fail_now(t, "cut inside a character")
	}

	append(&th.messages, Store_Message{from_user = true, text = "one more"})
	testing.expect_value(t, suggest_claude_prompt(&th), "") // no reply yet
	append(&th.messages, Store_Message{})
	testing.expect_value(t, suggest_claude_prompt(&th), "") // it said nothing
}
