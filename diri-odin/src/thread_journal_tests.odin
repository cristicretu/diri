package diri

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// A crash is simulated the way kill -9 behaves: what write(2) returned is on disk, nothing else
// runs (no finish, no save). The next daemon loads state.json and replays the journal.

@(private = "file")
jt_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-journal-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
jt_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
jt_daemon :: proc(d: ^Daemon, dir: string, load := true) {
	d^ = {}
	d.listen_fd = -1
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	if load do store_state_load(d.state_path, &d.state)
}

// What kill -9 leaves: agents die with their parent's pipes, fds close, memory is gone.
@(private = "file")
jt_crash :: proc(d: ^Daemon) {
	for &j in d.jobs {
		// A reaped pid may already belong to another test's agent: kill only live ones.
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	for &u in d.closed_undo do store_thread_destroy(&u.thread)
	delete(d.closed_undo)
	journal_daemon_close(d)
	store_state_destroy(&d.state)
}

@(private = "file")
jt_thread :: proc(d: ^Daemon, tid: string) -> ^Store_Thread {
	ti := store_find_thread(&d.state, tid)
	return ti >= 0 ? &d.state.threads[ti] : nil
}

@(private = "file")
jt_history_has :: proc(dir, tid, prompt_part: string) -> bool {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	rows := make([dynamic]Hist_Row, context.temp_allocator)
	journal_history_rows(dir, &rows, virtual.arena_allocator(&arena))
	for &r in rows do if r.key == tid && strings.contains(r.prompt, prompt_part) do return true
	return false
}

// Kill point 1: Enter pressed, the daemon never heard of it (socket down mid-swap).
@(test)
test_journal_kill_after_enter :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("enter")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	g_journal_test_gui_dir = jdir
	defer {
		journal_close(&g_journal_gui.fd)
		delete(g_journal_gui.dir)
		g_journal_gui.dir = ""
		g_journal_test_gui_dir = ""
	}

	c: Daemon_Client
	store_state_init(&c.state)
	defer store_state_destroy(&c.state)
	append(&c.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone("/tmp/proj")})
	long_prompt := strings.repeat("Build our own computer-use agent, fast and parallel. ", 60, context.temp_allocator)
	id := send_instant_begin(&c, 0, "gemini-4-neon-high", long_prompt, "/tmp/proj", nil, .Default, true) // waiting on a worktree: nothing sent
	defer {
		for len(c.provisional) > 0 do send_instant_forget(&c, c.provisional[0].id)
		delete(c.provisional)
	}
	testing.expect(t, strings.contains(jt_read(fmt.tprintf("%s/threads.jsonl", jdir)), id), "on disk at Enter")

	d: Daemon
	jt_daemon(&d, dir)
	append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone("/tmp/proj")})
	res := journal_daemon_boot(&d, jdir)
	defer jt_crash(&d)
	testing.expect_value(t, res.threads_added, 1)
	th := jt_thread(&d, id)
	testing.expect(t, th != nil, "thread restored")
	if th != nil {
		testing.expect_value(t, len(th.messages), 1)
		testing.expect_value(t, th.messages[0].text, long_prompt)
		testing.expect_value(t, th.group_idx, 0)
		testing.expect_value(t, th.last_error, JOURNAL_INTERRUPTED)
		testing.expect(t, !th.running)
	}
	testing.expect(t, jt_history_has(jdir, id, "computer-use agent"), "in history")
}

@(private = "file")
JT_FAKE_CLAUDE :: `#!/bin/bash
read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-durable"}'
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"First half of the reply."}]},"session_id":"sess-durable"}'
echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":{"description":"List files","command":"ls"}}]},"session_id":"sess-durable"}'
touch "@D@/streamed"
exec sleep 30
`

@(private = "file")
jt_setup_agent :: proc(dir: string) {
	script := fmt.tprintf("%s/claude", dir)
	body, _ := strings.replace_all(JT_FAKE_CLAUDE, "@D@", dir, context.temp_allocator)
	_ = os.write_entire_file(script, body)
	_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	g_ask_agent_bin_override[.Claude] = script
}

@(private = "file")
jt_pump_until_journaled :: proc(d: ^Daemon, jdir, needle: string) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 20_000 {
		for &j in d.jobs do daemon_drain_job_pipes(d, &j)
		journal_daemon_tick(d)
		if strings.contains(jt_read(fmt.tprintf("%s/stream.jsonl", jdir)), needle) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

Jt_Kill_Point :: enum {
	After_Daemon_Took_It, // state.json + journal written, agent spawned, no output yet
	Mid_Stream,           // reply text and a step streamed
	Mid_Stream_No_State,  // ... and state.json never had the thread (the reported loss)
}

@(private = "file")
jt_run_kill :: proc(t: ^testing.T, kp: Jt_Kill_Point) {
	dir := jt_dir(fmt.tprintf("kill%d", int(kp)))
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	jt_setup_agent(dir)
	defer g_ask_agent_bin_override[.Claude] = ""

	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-1-cabc"), title = strings.clone("Durable"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-1-cabc","msg_id":"m-1-aa","group_idx":-1,"model_id":"claude-opus-5-5","prompt":"Keep this conversation safe","cwd":""}`)
	testing.expect_value(t, len(d.jobs), 1)
	if kp != .After_Daemon_Took_It {
		testing.expect(t, jt_pump_until_journaled(&d, jdir, "First half"), "reply journaled within the flush interval")
		testing.expect(t, jt_pump_until_journaled(&d, jdir, "List files"), "step journaled")
	}
	jt_crash(&d) // kill -9
	if kp == .Mid_Stream_No_State do os.remove(fmt.tprintf("%s/state.json", dir))

	n: Daemon
	jt_daemon(&n, dir)
	res := journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	th := jt_thread(&n, "t-1-cabc")
	testing.expect(t, th != nil, "thread exists after restart")
	if th == nil do return
	testing.expect_value(t, len(th.messages), 2)
	if len(th.messages) == 2 {
		testing.expect_value(t, th.messages[0].text, "Keep this conversation safe")
		testing.expect_value(t, th.messages[0].jid, "m-1-aa")
		if kp != .After_Daemon_Took_It {
			// text before a tool call is shown as a step (daemon_demote_text_into_steps)
			all := strings.concatenate({th.messages[1].text, strings.join(th.messages[1].steps[:], "\n", context.temp_allocator)}, context.temp_allocator)
			testing.expect(t, strings.contains(all, "First half of the reply."), all)
			testing.expect(t, strings.contains(all, "List files"), all)
		}
	}
	testing.expect_value(t, th.last_error, JOURNAL_INTERRUPTED)
	testing.expect(t, !th.running)
	testing.expect_value(t, len(res.interrupted), 1)
	if kp != .After_Daemon_Took_It do testing.expect_value(t, th.claude_sid, "sess-durable") // a follow-up resumes the CLI session
	testing.expect(t, jt_history_has(jdir, "t-1-cabc", "Keep this conversation"), "in history")

	// Idempotent: a second restart changes nothing and marks nothing again.
	daemon_save_state(&n)
	m: Daemon
	jt_daemon(&m, dir)
	res2 := journal_daemon_boot(&m, jdir)
	defer jt_crash(&m)
	testing.expect(t, !res2.changed, "replay twice = replay once")
	testing.expect_value(t, len(m.state.threads), len(n.state.threads))
	if th2 := jt_thread(&m, "t-1-cabc"); th2 != nil do testing.expect_value(t, len(th2.messages), 2)
}

// One test: the fake agent override is process-wide.
@(test)
test_journal_kill_points :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for kp in Jt_Kill_Point do jt_run_kill(t, kp)
}

// Kill point: the turn finished in the agent but the daemon died before the end record.
// And a finished turn is never marked interrupted.
@(test)
test_journal_turn_end_and_before_end :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("end")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-e"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("one")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	journal_daemon_turn_begin(&d, th, 0, 1)
	delete(th.messages[1].text)
	th.messages[1].text = strings.clone("done answer")
	th.messages[1].worked_secs = 3
	job: Daemon_Job
	journal_daemon_turn_end(&d, th, &job)
	daemon_save_state(&d)
	// second turn: streamed, then killed before its end record
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("two")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	journal_daemon_turn_begin(&d, th, 2, 3)
	delete(th.messages[3].text)
	th.messages[3].text = strings.clone("partial second")
	d.journal.last_flush = {}
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-e"), msg_idx = 3, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	journal_daemon_tick(&d)
	jt_crash(&d)

	n: Daemon
	jt_daemon(&n, dir)
	res := journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	nt := jt_thread(&n, "t-e")
	testing.expect(t, nt != nil)
	if nt == nil do return
	testing.expect_value(t, len(nt.messages), 4)
	if len(nt.messages) == 4 {
		testing.expect_value(t, nt.messages[1].text, "done answer")
		testing.expect_value(t, nt.messages[3].text, "partial second")
	}
	testing.expect_value(t, len(res.interrupted), 1) // only the second turn
	testing.expect_value(t, nt.last_error, JOURNAL_INTERRUPTED)
}

// During a handoff the new daemon adopts the agent: its turn is running, not interrupted, and
// the replay leaves the live reply alone. If the swap dies instead, the turn is interrupted.
@(test)
test_journal_during_handoff :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("handoff")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-h-c1"), model_id = strings.clone("gemini-4-neon-high"), group_idx = -1, running = true})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("long gemini prompt")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	journal_daemon_turn_begin(&d, th, 0, 1)
	delete(th.messages[1].text)
	th.messages[1].text = strings.clone("streaming")
	d.journal.last_flush = {}
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-h-c1"), msg_idx = 1, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	journal_daemon_tick(&d)
	daemon_save_state(&d) // what the old daemon writes before exec
	jt_crash(&d)

	// exec worked: the job is adopted
	{
		n: Daemon
		jt_daemon(&n, dir)
		append(&n.jobs, Daemon_Job{thread_id = strings.clone("t-h-c1"), msg_idx = 1, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
		res := journal_daemon_boot(&n, jdir)
		testing.expect_value(t, len(res.interrupted), 0)
		if nt := jt_thread(&n, "t-h-c1"); nt != nil do testing.expect_value(t, nt.last_error, "")
		jt_crash(&n)
	}
	// the new daemon died too: nothing runs it any more
	{
		n: Daemon
		jt_daemon(&n, dir)
		os.remove(n.state_path)
		store_state_destroy(&n.state)
		store_state_init(&n.state)
		res := journal_daemon_boot(&n, jdir)
		testing.expect_value(t, res.threads_added, 1)
		testing.expect_value(t, len(res.interrupted), 1)
		if nt := jt_thread(&n, "t-h-c1"); nt != nil {
			testing.expect_value(t, nt.messages[1].text, "streaming")
			testing.expect_value(t, nt.model_id, "gemini-4-neon-high")
		}
		jt_crash(&n)
	}
}

// A torn last record (crash mid-write) is skipped; everything before it survives, and the
// next record written after it is readable.
@(test)
test_journal_corrupt_tail :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("tail")
	defer os.remove_all(dir)
	fd := journal_open(dir, JOURNAL_THREADS_FILE)
	_ = journal_append(fd, journal_user_line({tid = "t-a", jid = "m-a", text = "kept one", turn = true, ts = 10}))
	_ = journal_append(fd, journal_user_line({tid = "t-b", jid = "m-b", text = "kept two", ts = 11}))
	last := journal_user_line({tid = "t-c", jid = "m-c", text = "torn record", ts = 12})
	_ = journal_append(fd, last)
	journal_close(&fd)
	path := fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE)
	data := jt_read(path)
	_ = os.write_entire_file(path, transmute([]u8)data[:len(data) - len(last) / 2]) // cut mid-record

	jr: Journal_Replay
	journal_load(&jr, dir, true)
	testing.expect_value(t, jr.bad, 1)
	testing.expect(t, "t-a" in jr.by_id && "t-b" in jr.by_id)
	testing.expect(t, !("t-c" in jr.by_id), "torn record skipped")
	journal_replay_destroy(&jr)

	fd = journal_open(dir, JOURNAL_THREADS_FILE) // starts on a fresh line
	_ = journal_append(fd, journal_user_line({tid = "t-d", jid = "m-d", text = "after the tear", ts = 13}))
	journal_close(&fd)
	journal_load(&jr, dir, true)
	testing.expect(t, "t-d" in jr.by_id, "record after a torn tail is readable")
	testing.expect_value(t, jr.bad, 1)
	journal_replay_destroy(&jr)

	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	journal_load(&jr, dir, false)
	res := journal_apply(&jr, &st, nil)
	journal_replay_destroy(&jr)
	testing.expect_value(t, res.threads_added, 3)
}

// A chat with three finished turns, in state.json and in the journal (reply text in stream.jsonl).
@(private = "file")
jt_three_turns :: proc(d: ^Daemon) {
	M :: "claude-opus-5-5"
	th := Store_Thread{id = strings.clone("t-w"), title = strings.clone("Rewind"), model_id = strings.clone(M), group_idx = -1, claude_sid = strings.clone("sess-old")}
	for i in 1 ..= 3 {
		jid := fmt.tprintf("m-%d", i)
		ajid := fmt.tprintf("m-%d.a", i)
		append(&th.messages, Store_Message{from_user = true, text = fmt.aprintf("prompt %d", i), jid = strings.clone(jid)})
		append(&th.messages, Store_Message{text = fmt.aprintf("reply %d", i), jid = strings.clone(ajid), worked_secs = 2})
		_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-w", jid = jid, text = fmt.tprintf("prompt %d", i), model = M, group_idx = -1, turn = true, ts = i64(i * 10)}))
		_ = journal_append(d.journal.threads_fd, journal_sid_line("t-w", "claude", "sess-old"))
		_ = journal_append(d.journal.stream_fd, fmt.tprintf(`{{"r":"a","th":"t-w","j":"%s","ts":%d,"ta":0,"t":"reply %d"}}`, ajid, i * 10, i))
		_ = journal_append(d.journal.threads_fd, journal_end_line("t-w", ajid, "", 2, false))
	}
	append(&d.state.threads, th)
	daemon_save_state(d)
}

// Messages cut by edit, retry or revert stay cut after a restart, and the agent session that still
// holds them is not picked up again. Also when state.json is gone and the journal is all there is.
@(test)
test_journal_rewind_stays_cut :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for lost_state in ([2]bool{false, true}) {
		dir := jt_dir(lost_state ? "rewind-lost" : "rewind")
		defer os.remove_all(dir)
		jdir := fmt.tprintf("%s/journal", dir)
		d: Daemon
		jt_daemon(&d, dir, false)
		journal_daemon_boot(&d, jdir)
		jt_three_turns(&d)
		daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-w","mode":"rewind","keep":2}`)
		testing.expect_value(t, len(d.state.threads[0].messages), 2)
		jt_crash(&d)
		if lost_state do os.remove(fmt.tprintf("%s/state.json", dir))

		for _ in 0 ..< 2 { // and the restart after that
			n: Daemon
			jt_daemon(&n, dir)
			journal_daemon_boot(&n, jdir)
			defer jt_crash(&n)
			th := jt_thread(&n, "t-w")
			testing.expect(t, th != nil)
			if th == nil do return
			testing.expectf(t, len(th.messages) == 2, "lost=%v: %d messages, want 2", lost_state, len(th.messages))
			testing.expectf(t, len(th.claude_sid) == 0, "lost=%v: the old session is back", lost_state)
		}
	}
}

// Edit and send: only the new prompt follows what was kept.
@(test)
test_journal_rewind_and_resend :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("rewind-send")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	jt_setup_agent(dir)
	defer g_ask_agent_bin_override[.Claude] = ""
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	jt_three_turns(&d)
	daemon_handle_client_line(&d, -1, `{"op":"branch_thread","thread_id":"t-w","mode":"rewind","keep":2,"prompt":"edited prompt"}`)
	testing.expect_value(t, len(d.state.threads[0].messages), 4)
	jt_crash(&d)

	n: Daemon
	jt_daemon(&n, dir)
	journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	th := jt_thread(&n, "t-w")
	testing.expect(t, th != nil)
	if th == nil do return
	testing.expect_value(t, len(th.messages), 4)
	if len(th.messages) == 4 do testing.expect_value(t, th.messages[2].text, "edited prompt")
}

// Auto-resume takes out the empty reply of the interrupted turn and answers again: with the agent's
// session under a new id, without one under the same id. Neither leaves a blank reply behind.
@(test)
test_journal_resumed_turn_leaves_no_blank_reply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for has_sid in ([2]bool{true, false}) {
		dir := jt_dir(has_sid ? "blank-sid" : "blank")
		defer os.remove_all(dir)
		jdir := fmt.tprintf("%s/journal", dir)
		jt_setup_agent(dir)
		defer g_ask_agent_bin_override[.Claude] = ""
		M :: "claude-opus-5-5"
		d: Daemon
		jt_daemon(&d, dir, false)
		journal_daemon_boot(&d, jdir)
		th := Store_Thread{id = strings.clone("t-b"), title = strings.clone("Blank"), model_id = strings.clone(M), group_idx = -1}
		if has_sid do th.claude_sid = strings.clone("sess-1")
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("go"), jid = strings.clone("m-1")})
		append(&th.messages, Store_Message{jid = strings.clone("m-1.a")})
		append(&d.state.threads, th)
		_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-b", jid = "m-1", text = "go", model = M, group_idx = -1, turn = true, ts = 10}))
		testing.expect(t, turn_resume_dispatch(&d, 0, .Unexpected, false), "resumed")
		testing.expect_value(t, len(d.state.threads[0].messages), 2)
		reply := strings.clone(d.state.threads[0].messages[1].jid, context.temp_allocator)
		jt_crash(&d)

		n: Daemon
		jt_daemon(&n, dir)
		journal_daemon_boot(&n, jdir)
		defer jt_crash(&n)
		nth := jt_thread(&n, "t-b")
		testing.expect(t, nth != nil)
		if nth == nil do return
		testing.expectf(t, len(nth.messages) == 2, "sid=%v: %d messages, want 2", has_sid, len(nth.messages))
		if len(nth.messages) == 2 do testing.expect_value(t, nth.messages[1].jid, reply)
	}
}

// Closing keeps a conversation in history; replay does not put it back in the sidebar; history
// can reopen it; the app's own id and a daemon-minted id for one message become one thread.
@(test)
test_journal_close_history_reopen :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("close")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	defer jt_crash(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-x"), title = strings.clone("Closed one"), model_id = strings.clone("gpt-6.2-sol"), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("remember the pelican")})
	append(&th.messages, Store_Message{text = strings.clone("ok")})
	journal_daemon_turn_begin(&d, th, 0, 1)
	job: Daemon_Job
	journal_daemon_turn_end(&d, th, &job)
	daemon_handle_client_line(&d, -1, `{"op":"delete_thread","thread_id":"t-x"}`)
	testing.expect(t, jt_thread(&d, "t-x") == nil)
	// the ⌘Z stack is memory: gone after a restart
	for &u in d.closed_undo do store_thread_destroy(&u.thread)
	clear(&d.closed_undo)
	daemon_save_state(&d)

	// older daemon: the app wrote the prompt under its id, the daemon minted another
	fd := journal_open(jdir, JOURNAL_THREADS_FILE)
	_ = journal_append(fd, journal_user_line({tid = "t-9-capp", jid = "m-9-x", text = "minted elsewhere", ts = 9}))
	_ = journal_append(fd, journal_user_line({tid = "t-9-1", jid = "m-9-x", text = "minted elsewhere", turn = true, ts = 9}))
	_ = journal_append(fd, journal_end_line("t-9-1", "m-9-x.a", "", 1, false))
	journal_close(&fd)

	n: Daemon
	jt_daemon(&n, dir)
	journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	testing.expect(t, jt_thread(&n, "t-x") == nil, "closed stays closed")
	testing.expect(t, jt_thread(&n, "t-9-1") != nil)
	testing.expect(t, jt_thread(&n, "t-9-capp") == nil, "one thread per message")
	testing.expect(t, jt_history_has(jdir, "t-x", "pelican"), "closed conversation is in history")

	rows := make([dynamic]Hist_Row, context.temp_allocator)
	journal_history_rows(jdir, &rows, context.temp_allocator)
	diri := []Hist_Row{{kind = .Diri_Chat, key = "t-9-1"}}
	merged := make([dynamic]Hist_Row, context.temp_allocator)
	history_merge(diri, rows[:], &merged)
	seen_x, dup := false, 0
	for &r in merged {
		if r.key == "t-x" {
			seen_x = true
			testing.expect_value(t, history_action_for(&r, false), Hist_Action.Reopen)
		}
		if r.key == "t-9-1" do dup += 1
	}
	testing.expect(t, seen_x)
	testing.expect_value(t, dup, 1)

	daemon_handle_client_line(&n, -1, `{"op":"journal_reopen","thread_id":"t-x"}`)
	rt := jt_thread(&n, "t-x")
	testing.expect(t, rt != nil, "reopened from the journal")
	if rt != nil {
		testing.expect_value(t, len(rt.messages), 2)
		testing.expect_value(t, rt.title, "Closed one")
	}
}

// Write budget: Enter adds one write(2) (+ fsync off the main thread); streaming adds one
// delta record per 200 ms per running reply.
@(test)
test_journal_write_budget :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("budget")
	defer os.remove_all(dir)
	fd := journal_open(dir, JOURNAL_THREADS_FILE)
	defer journal_close(&fd)
	st: Journal_Stats
	prompt := strings.repeat("A long prompt with pasted context. ", 60, context.temp_allocator) // ~2 KB
	N :: 500
	write_samples: [N]f64
	for i in 0 ..< N {
		line := journal_user_line({tid = "t-b", jid = fmt.tprintf("m-%d", i), text = prompt, ts = 1})
		w0 := st.write_ns
		_ = journal_append(fd, line, .None, &st)
		write_samples[i] = f64(st.write_ns - w0) / 1000
	}
	write_us := f64(st.write_ns) / f64(N) / 1000
	fs: Journal_Stats
	for _ in 0 ..< 20 {
		_ = journal_append(fd, `{"r":"x","th":"t-b"}`, .Fsync, &fs)
	}
	fsync_us := f64(fs.fsync_ns) / f64(fs.fsyncs) / 1000
	ff: Journal_Stats
	for _ in 0 ..< 5 do journal_sync(fd, .Full, &ff)
	full_us := f64(ff.fsync_ns) / f64(ff.fsyncs) / 1000

	// Streaming: a 120 KB reply growing 600 B per flush, 50 steps.
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, dir)
	defer jt_crash(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-s"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")})
	append(&th.messages, Store_Message{text = strings.clone("")})
	journal_daemon_turn_begin(&d, th, 0, 1)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-s"), msg_idx = 1, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	chunk := strings.repeat("streamed words ", 40, context.temp_allocator)
	worst: time.Duration
	total: time.Duration
	FL :: 200
	flush_samples: [FL]f64
	for i in 0 ..< FL {
		m := &d.state.threads[0].messages[1]
		nt := strings.concatenate({m.text, chunk})
		delete(m.text)
		m.text = nt
		if i % 4 == 0 do append(&m.steps, strings.clone(fmt.tprintf("step %d", i)))
		d.journal.last_flush = {}
		t0 := time.tick_now()
		journal_daemon_tick(&d)
		el := time.tick_since(t0)
		total += el
		worst = max(worst, el)
		flush_samples[i] = time.duration_microseconds(el)
	}
	flush_us := f64(total) / FL / 1000
	stream_bytes := len(jt_read(fmt.tprintf("%s/%s", dir, JOURNAL_STREAM_FILE)))
	final_len := len(d.state.threads[0].messages[1].text)
	fmt.printfln("journal budget: append %.1f us/record (2 KB), fsync %.0f us, F_FULLFSYNC %.0f us, stream flush %.1f us avg / %.0f us worst at %d KB, stream file %d B for a %d B reply",
		write_us, fsync_us, full_us, flush_us, f64(worst) / 1000, final_len / 1024, stream_bytes, final_len)
	// Medians always gate (perf_gate.odin); means, which one stalled write can move, only in
	// strict runs.
	testing.expectf(t, perf_median(write_samples[:]) < 200, "Enter adds a sub-millisecond write (median %.1f us)", perf_median(write_samples[:]))
	testing.expectf(t, perf_median(flush_samples[:]) < 2000, "a flush stays far under a frame (median %.1f us)", perf_median(flush_samples[:]))
	if perf_tests_strict() {
		testing.expect(t, write_us < 200, "Enter adds a sub-millisecond write")
		testing.expect(t, flush_us < 2000, "a flush stays far under a frame")
	}
	testing.expect(t, stream_bytes < final_len * 2, "deltas, not repeated snapshots")

	// Replay of what was just written.
	jr: Journal_Replay
	t0 := time.tick_now()
	journal_load(&jr, dir, false)
	load_ms := time.duration_milliseconds(time.tick_since(t0))
	defer journal_replay_destroy(&jr)
	m, ok := jr.by_jid[d.state.threads[0].messages[1].jid]
	testing.expect(t, ok)
	if ok do testing.expect_value(t, string(m.text[:]), d.state.threads[0].messages[1].text)
	fmt.printfln("journal replay: %d lines, %d KB in %.1f ms", jr.lines, jr.bytes / 1024, load_ms)
}

// Gemini (agy) conversations on disk are indexed like Claude and Codex ones.
@(test)
test_gemini_history_index :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	home := jt_dir("gemini")
	defer os.remove_all(home)
	logs := fmt.tprintf("%s/.gemini/antigravity-cli/brain/fecce7d9-7f09-4595-b783-efc2233a5e36/.system_generated/logs", home)
	_ = os.make_directory_all(logs)
	_ = os.write_entire_file(fmt.tprintf("%s/transcript.jsonl", logs), transmute([]u8)string(
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-08T11:26:13Z","content":"<USER_REQUEST>\nWhat if we make our own computer use agent?\n</USER_REQUEST>"}` + "\n" +
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-08T11:26:13Z"}` + "\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.gemini/antigravity-cli/history.jsonl", home), transmute([]u8)string(
		`{"display":"what about other tools","timestamp":1796682795617,"workspace":"/Users/x/fun/anara","conversationId":"bf8e6330-bb13-4887-8fff-7ed88dbfd8aa"}` + "\n" +
		`{"display":"ignored, transcript has it","timestamp":1796729173000,"workspace":"/Users/x/fun/dirijor","conversationId":"fecce7d9-7f09-4595-b783-efc2233a5e36"}` + "\n"))
	db, ok := search_db_open(fmt.tprintf("%s/search.sqlite", home))
	testing.expect(t, ok)
	defer search_db_close(db)
	_ = search_index_transcripts(db, home)
	_ = search_index_transcripts(db, home) // incremental: no duplicates

	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	rows := make([dynamic]Hist_Row, context.temp_allocator)
	ls := history_load_transcript_rows(db, nil, nil, &rows, virtual.arena_allocator(&arena))
	testing.expect_value(t, ls.by_source[SRC_GEMINI_HISTORY], 2)
	for &r in rows {
		testing.expect_value(t, r.agent, Tui_Agent_Kind.Gemini)
		if r.sid == "fecce7d9-7f09-4595-b783-efc2233a5e36" {
			testing.expect(t, strings.contains(r.prompt, "computer use agent"), r.prompt)
			testing.expect_value(t, r.cwd, "/Users/x/fun/dirijor")
		}
	}
	res: Search_Results
	search_db_query(db, "computer use agent", &res)
	testing.expect(t, res.older_count + res.msg_count > 0, "prompt is searchable")
}

@(private = "file")
jt_history_row :: proc(dir, tid: string) -> (row: Hist_Row, ok: bool) {
	rows := make([dynamic]Hist_Row, context.temp_allocator)
	journal_history_rows(dir, &rows, context.temp_allocator)
	for r in rows do if r.key == tid do return r, true
	return
}

// ⌘W never deletes: the whole thread (even messages older than the journal) is on disk, in
// history, and ⌘⇧T brings it back after the ⌘Z memory is gone.
@(test)
test_journal_close_never_deletes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("closeall")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	append(&d.state.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/tmp/p")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-legacy"), title = strings.clone("Old chat"), model_id = strings.clone("gemini-4-neon-high"), group_idx = 0, gemini_sid = strings.clone("conv-1")})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("a prompt from before the journal")})
	append(&th.messages, Store_Message{text = strings.clone("its answer")})
	daemon_handle_client_line(&d, -1, `{"op":"delete_thread","thread_id":"t-legacy"}`)
	testing.expect(t, jt_thread(&d, "t-legacy") == nil, "gone from the sidebar")
	testing.expect_value(t, len(d.closed_undo), 1)
	jt_crash(&d) // the ⌘Z stack dies with the daemon

	n: Daemon
	jt_daemon(&n, dir)
	journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	testing.expect(t, jt_thread(&n, "t-legacy") == nil, "closed stays closed after restart")
	r, ok := jt_history_row(jdir, "t-legacy")
	testing.expect(t, ok, "in history")
	if ok {
		testing.expect(t, r.closed && !r.working)
		testing.expect_value(t, r.title, "Old chat")
		testing.expect(t, strings.contains(r.prompt, "before the journal"), r.prompt)
		testing.expect_value(t, r.sid, "conv-1")
	}
	daemon_handle_client_line(&n, -1, `{"op":"restore_closed"}`) // ⌘⇧T
	rt := jt_thread(&n, "t-legacy")
	testing.expect(t, rt != nil, "⌘⇧T reopens from disk")
	if rt != nil {
		testing.expect_value(t, len(rt.messages), 2)
		testing.expect_value(t, rt.messages[1].text, "its answer")
		testing.expect_value(t, rt.group_idx, 0)
	}
	r2, _ := jt_history_row(jdir, "t-legacy")
	testing.expect(t, !r2.closed, "reopened")
}

// Closing a session whose agent works does not stop it: hidden from the apps, marked in history,
// closed for real when the reply ends; ⌘⇧T brings it back meanwhile. Bulk close does the same.
@(test)
test_journal_close_while_working :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("closebg")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	defer jt_crash(&d)
	append(&d.state.groups, Store_Group{name = strings.clone("p"), path = strings.clone("/tmp/p")})
	for id in ([]string{"t-w1", "t-w2"}) {
		append(&d.state.threads, Store_Thread{id = strings.clone(id), model_id = strings.clone("gemini-4-neon-high"), group_idx = 0, running = true})
		th := &d.state.threads[len(d.state.threads) - 1]
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("long gemini prompt")})
		append(&th.messages, Store_Message{text = strings.clone("")})
		journal_daemon_turn_begin(&d, th, 0, 1)
		append(&d.jobs, Daemon_Job{thread_id = strings.clone(id), msg_idx = 1, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	}

	daemon_handle_client_line(&d, -1, `{"op":"delete_thread","thread_id":"t-w1"}`)
	w1 := jt_thread(&d, "t-w1")
	testing.expect(t, w1 != nil && w1.closed_bg, "kept while its agent works")
	testing.expect(t, !d.jobs[0].stopped_by_user, "agent not stopped")
	testing.expect(t, !strings.contains(daemon_build_state_event(&d), `"t-w1"`), "apps no longer list it")
	r, ok := jt_history_row(jdir, "t-w1")
	testing.expect(t, ok && r.working, "history marks it as still working")

	daemon_handle_client_line(&d, -1, `{"op":"close_group_threads","group_idx":0}`)
	w2 := jt_thread(&d, "t-w2")
	testing.expect(t, w2 != nil && w2.closed_bg, "bulk close keeps it running too")
	testing.expect(t, !d.jobs[1].stopped_by_user)

	daemon_handle_client_line(&d, -1, `{"op":"restore_closed"}`) // ⌘⇧T while still working
	w2 = jt_thread(&d, "t-w2")
	testing.expect(t, w2 != nil && !w2.closed_bg, "newest background close comes back")

	// t-w1's reply ends
	if w1 = jt_thread(&d, "t-w1"); w1 != nil {
		delete(w1.messages[1].text)
		w1.messages[1].text = strings.clone("finished in the background")
		w1.messages[1].worked_secs = 5
		journal_daemon_turn_end(&d, w1, &d.jobs[0])
	}
	daemon_job_destroy(&d.jobs[0])
	ordered_remove(&d.jobs, 0)
	journal_daemon_tick(&d)
	testing.expect(t, jt_thread(&d, "t-w1") == nil, "closed once the reply ended")
	testing.expect_value(t, len(d.closed_undo), 1)
	r, ok = jt_history_row(jdir, "t-w1")
	testing.expect(t, ok && r.closed && !r.working)
	snap, sok := journal_closed_snapshot(jdir, "t-w1")
	testing.expect(t, sok, "final snapshot on disk")
	if sok {
		testing.expect_value(t, snap.messages[1].text, "finished in the background")
		store_thread_destroy(&snap)
	}

	// Explicit Stop is the only thing that kills: still the old path.
	daemon_handle_client_line(&d, -1, `{"op":"stop","thread_id":"t-w2"}`)
	testing.expect(t, d.jobs[0].stopped_by_user, "Stop stops")
}

@(test)
test_key_guard_drops_destructive_keys_after_focus :: proc(t: ^testing.T) {
	g: Key_Guard
	t0 := time.tick_now()
	at :: proc(t0: time.Tick, ms: int) -> time.Tick { return time.tick_add(t0, time.Duration(ms) * time.Millisecond) }
	mk :: proc(key: Key_Code, mods: u32) -> Event { return Event{kind = .Key_Down, key = key, mods = mods} }

	_ = key_guard_step(&g, false, t0, nil) // launched, window not key yet
	evs := []Event{mk(.W, MOD_CMD), mk(.Backspace, MOD_CMD), mk(.Delete, 0), mk(.A, 0), mk(.T, MOD_CMD)}
	testing.expect_value(t, key_guard_step(&g, true, at(t0, 1000), evs), 3) // became key now: ⌘W 100 ms later
	testing.expect_value(t, evs[0].kind, Event_Kind.None)
	testing.expect_value(t, evs[1].kind, Event_Kind.None)
	testing.expect_value(t, evs[2].kind, Event_Kind.None)
	testing.expect_value(t, evs[3].kind, Event_Kind.Key_Down) // typing passes
	testing.expect_value(t, evs[4].kind, Event_Kind.Key_Down)

	evs2 := []Event{mk(.W, MOD_CMD)}
	testing.expect_value(t, key_guard_step(&g, true, at(t0, 1200), evs2), 1) // 200 ms in
	evs3 := []Event{mk(.W, MOD_CMD)}
	testing.expect_value(t, key_guard_step(&g, true, at(t0, 1350), evs3), 0) // 350 ms: deliberate
	testing.expect_value(t, evs3[0].kind, Event_Kind.Key_Down)

	_ = key_guard_step(&g, false, at(t0, 5000), nil) // another app
	evs4 := []Event{mk(.W, MOD_CMD)}
	testing.expect_value(t, key_guard_step(&g, true, at(t0, 9000), evs4), 1) // back: guarded again
}

// A turn that answers a reply from another session comes back after a crash as that reply, not as
// something the person typed, and is not mistaken for an unfinished turn or a history prompt.
@(test)
test_journal_relay_turn_replays_as_reply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("relay")
	defer os.remove_all(dir)
	lines := []string{
		journal_user_line({tid = "t-p", jid = "m-1", text = "check the tests", model = "claude-opus-5-5", group_idx = -1, turn = true, ts = 10}),
		journal_end_line("t-p", "m-1.a", "", 3, false),
		journal_user_line({tid = "t-p", jid = "m-2", text = "All 12 pass.", model = "claude-opus-5-5", group_idx = -1, turn = true, ts = 20, from = "t-kid"}),
		journal_end_line("t-p", "m-2.a", "", 2, false),
	}
	data := strings.concatenate({strings.join(lines, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE), transmute([]u8)data)

	jr: Journal_Replay
	journal_load(&jr, dir, true)
	defer journal_replay_destroy(&jr)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	running: map[string]bool
	defer delete(running)
	res := journal_apply(&jr, &st, running)
	testing.expect_value(t, len(res.interrupted), 0)
	ti := store_find_thread(&st, "t-p")
	testing.expect(t, ti >= 0)
	if ti < 0 do return
	th := &st.threads[ti]
	testing.expect_value(t, len(th.messages), 4)
	if len(th.messages) == 4 {
		testing.expect(t, th.messages[0].from_user && !th.messages[2].from_user, "only the first is the person's")
		testing.expect(t, th.messages[2].mention.is_cross_agent && th.messages[2].mention.child_thread_id == "t-kid", "shown as the reply it was")
	}
	testing.expect(t, jt_history_has(dir, "t-p", "check the tests"), "history keeps the person's prompt")
}

// A follow-up taken back out of the queue (removed, cleared, or edited, which removes it and queues
// the new text under a new id) never ran and never comes back after a restart. One still waiting
// stays in the queue, not in the chat.
@(test)
test_journal_unqueued_followups_stay_gone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("unqueue")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)

	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	th := Store_Thread{id = strings.clone("t-q"), title = strings.clone("Queue"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("start"), jid = strings.clone("m-1")})
	append(&th.messages, Store_Message{text = strings.clone("on it"), jid = strings.clone("m-1.a"), worked_secs = 3})
	append(&d.state.threads, th)
	_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-q", jid = "m-1", text = "start", model = "claude-opus-5-5", group_idx = -1, turn = true, ts = 10}))
	queue :: proc(d: ^Daemon, jid, text: string, before := "") -> string {
		d.journal.pending_jid = strings.clone(jid) // what daemon_handle_send takes from the app
		return daemon_enqueue_message(d, 0, model_spec_by_id("claude-opus-5-5"), text, "", nil, before = before)
	}
	q_removed := queue(&d, "m-2", "removed one")
	q_draft := queue(&d, "m-3", "first draft")
	_ = queue(&d, "m-4", "cleared one")
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"remove_queued","thread_id":"t-q","queue_id":"%s"}}`, q_removed))
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"remove_queued","thread_id":"t-q","queue_id":"%s"}}`, q_draft)) // Edit
	daemon_handle_client_line(&d, -1, `{"op":"clear_queued","thread_id":"t-q"}`)
	_ = queue(&d, "m-5", "edited text")
	testing.expect_value(t, len(d.state.threads[0].queued), 1)
	jt_crash(&d) // or an update restart: state.json is current either way

	n: Daemon
	jt_daemon(&n, dir)
	journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	nth := jt_thread(&n, "t-q")
	testing.expect(t, nth != nil)
	if nth == nil do return
	testing.expect_value(t, len(nth.messages), 2)
	for &m in nth.messages do testing.expectf(t, m.jid == "m-1" || m.jid == "m-1.a", "came back as sent: %s", m.jid)
	testing.expect_value(t, len(nth.queued), 1)
	if len(nth.queued) == 1 do testing.expect_value(t, nth.queued[0].jid, "m-5")
	testing.expect(t, len(nth.last_error) == 0, "nothing looks interrupted")
	testing.expect(t, jt_history_has(jdir, "t-q", "start"), "history keeps the chat")
}

// Follow-ups taken back before the `d` record existed left only their queued records. Replay leaves
// one out only when the snapshot proves it was removed; every other unsent prompt still comes back.
@(test)
test_journal_old_unqueued_followups :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	M :: "claude-opus-5-5"
	Case :: struct {
		name:         string,
		app_rec:      bool, // the app's record at Enter (only the daemon's when false: phone, MCP)
		daemon_rec:   bool, // the daemon took it and queued it
		later_turn:   i64,  // ts of a turn after it, 0 = none
		in_snapshot:  bool, // the thread, with the turns, is in state.json
		still_queued: bool,
		back:         bool, // comes back in the chat
	}
	cases := []Case{
		{"removed before the fix", true, true, 30, true, false, false},
		{"Enter, daemon never took it", true, false, 30, true, false, true},
		{"queued from the phone", false, true, 30, true, false, true},
		{"no turn after it in the snapshot", true, true, 0, true, false, true},
		{"turn in the same second", true, true, 20, true, false, true},
		{"thread rebuilt from the journal", true, true, 30, false, false, true},
		{"still waiting in the queue", true, true, 30, true, true, false},
	}
	for c in cases {
		dir := jt_dir("oldq")
		defer os.remove_all(dir)
		lines := make([dynamic]string, context.temp_allocator)
		append(&lines, journal_user_line({tid = "t-o", jid = "m-1", text = "start", model = M, group_idx = -1, turn = true, ts = 10}))
		append(&lines, journal_end_line("t-o", "m-1.a", "", 3, false))
		queued := journal_user_line({tid = "t-o", jid = "m-2", text = "a follow-up", model = M, group_idx = -1, ts = 20})
		if c.app_rec do append(&lines, queued)
		if c.daemon_rec do append(&lines, queued)
		if c.later_turn > 0 {
			append(&lines, journal_user_line({tid = "t-o", jid = "m-3", text = "next", model = M, group_idx = -1, turn = true, ts = c.later_turn}))
			append(&lines, journal_end_line("t-o", "m-3.a", "", 2, false))
		}
		data := strings.concatenate({strings.join(lines[:], "\n", context.temp_allocator), "\n"}, context.temp_allocator)
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE), transmute([]u8)data)

		st: Store_State
		store_state_init(&st)
		defer store_state_destroy(&st)
		if c.in_snapshot {
			th := Store_Thread{id = strings.clone("t-o"), model_id = strings.clone(M), group_idx = -1}
			append(&th.messages, Store_Message{from_user = true, text = strings.clone("start"), jid = strings.clone("m-1")})
			append(&th.messages, Store_Message{text = strings.clone("ok"), jid = strings.clone("m-1.a"), worked_secs = 3})
			if c.later_turn > 0 {
				append(&th.messages, Store_Message{from_user = true, text = strings.clone("next"), jid = strings.clone("m-3")})
				append(&th.messages, Store_Message{text = strings.clone("done"), jid = strings.clone("m-3.a"), worked_secs = 2})
			}
			if c.still_queued do append(&th.queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("a follow-up"), jid = strings.clone("m-2")})
			append(&st.threads, th)
		}
		jr: Journal_Replay
		journal_load(&jr, dir, true)
		defer journal_replay_destroy(&jr)
		running: map[string]bool
		defer delete(running)
		_ = journal_apply(&jr, &st, running)
		ti := store_find_thread(&st, "t-o")
		testing.expectf(t, ti >= 0, "%s: thread there", c.name)
		if ti < 0 do continue
		got := false
		for &m in st.threads[ti].messages do if m.jid == "m-2" do got = true
		testing.expectf(t, got == c.back, "%s: back in the chat = %v, want %v", c.name, got, c.back)
	}
}

@(private = "file")
Jt_Ghost_Fixture :: enum {
	Trailing,      // five ghosts at the end, as a 2.0.9 update restart left them
	Prompt_After,  // the chat went on after them
	Running,       // its agent is running
	Approval_At,   // a tool approval points at the first ghost
	Ask_At,        // so does a pending question
	Recovered,     // no turn after them: the daemon died before saving its queue, the next start put them back
}

// What a 2.0.9 update restart saved: a chat with a turn, five follow-ups taken back out of the queue
// (an edit's old and new text, one whose text was sent again later under a new id, two removed),
// that turn, and the five appended after it as if sent.
@(private = "file")
jt_ghost_fixture :: proc(dir: string, f: Jt_Ghost_Fixture) -> Store_State {
	M :: "claude-opus-5-5"
	lines := make([dynamic]string, context.temp_allocator)
	append(&lines, journal_user_line({tid = "t-g", jid = "m-1", text = "start", model = M, group_idx = -1, turn = true, ts = 100}))
	append(&lines, journal_end_line("t-g", "m-1.a", "", 3, false))
	ghosts := [5]string{"m-2", "m-3", "m-4", "m-5", "m-6"}
	texts := [5]string{"fix the button", "fix the button and the link", "run the tests", "also lint", "and deploy"}
	for g, i in ghosts {
		q := journal_user_line({tid = "t-g", jid = g, text = texts[i], model = M, group_idx = -1, ts = 110 + i64(i)})
		append(&lines, q, q) // the app's at Enter, the daemon's when it queued it
	}
	if f != .Recovered {
		append(&lines, journal_user_line({tid = "t-g", jid = "m-7", text = "run the tests", model = M, group_idx = -1, turn = true, ts = 130}))
		append(&lines, journal_end_line("t-g", "m-7.a", "", 2, false))
	}
	if f == .Prompt_After {
		append(&lines, journal_user_line({tid = "t-g", jid = "m-8", text = "thanks", model = M, group_idx = -1, turn = true, ts = 140}))
		append(&lines, journal_end_line("t-g", "m-8.a", "", 1, false))
	}
	_ = os.make_directory_all(dir)
	data := strings.concatenate({strings.join(lines[:], "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE), transmute([]u8)data)

	st: Store_State
	store_state_init(&st)
	th := Store_Thread{id = strings.clone("t-g"), model_id = strings.clone(M), group_idx = -1, updated_at = 200}
	msg :: proc(th: ^Store_Thread, user: bool, jid, text: string) {
		append(&th.messages, Store_Message{from_user = user, text = strings.clone(text), jid = strings.clone(jid), worked_secs = user ? 0 : 2})
	}
	msg(&th, true, "m-1", "start")
	msg(&th, false, "m-1.a", "on it")
	if f != .Recovered {
		msg(&th, true, "m-7", "run the tests")
		msg(&th, false, "m-7.a", "all pass")
	}
	for g, i in ghosts do msg(&th, true, g, texts[i])
	if f == .Prompt_After {
		msg(&th, true, "m-8", "thanks")
		msg(&th, false, "m-8.a", "welcome")
	}
	if f == .Approval_At do append(&th.tool_approvals, Tool_Approval{id = strings.clone("ap-1"), msg_idx = 4})
	if f == .Ask_At do th.pending_ask = Pending_Ask{id = strings.clone("ask-1"), provider = strings.clone("codex"), msg_idx = 5}
	append(&st.threads, th)
	append(&st.threads, Store_Thread{id = strings.clone("t-kid"), parent_id = strings.clone("t-g"), group_idx = -1, parent_synced_msg_count = 9})
	return st
}

// Taken-back follow-ups an older replay saved at the end of a chat are removed, once, and stay gone.
// Anything with a message after it, a running chat, or one whose approval or question points there
// is left exactly as it is.
@(test)
test_journal_saved_ghosts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for f in Jt_Ghost_Fixture {
		dir := jt_dir(fmt.tprintf("ghosts%d", int(f)))
		defer os.remove_all(dir)
		st := jt_ghost_fixture(dir, f)
		defer store_state_destroy(&st)
		want := len(st.threads[0].messages)
		if f == .Trailing do want = 4
		jr: Journal_Replay
		journal_load(&jr, dir, true)
		running := make(map[string]bool, context.temp_allocator)
		if f == .Running do running["t-g"] = true
		res := journal_apply(&jr, &st, running)
		journal_replay_destroy(&jr)
		th := &st.threads[0]
		testing.expectf(t, len(th.messages) == want, "%v: %d messages, want %d", f, len(th.messages), want)
		testing.expectf(t, len(res.taken_back) == (f == .Trailing ? 5 : 0), "%v: %d removed", f, len(res.taken_back))
		testing.expectf(t, th.updated_at == 200, "%v: the chat does not turn unread", f)
		if f != .Recovered do testing.expectf(t, len(th.last_error) == 0, "%v: nothing looks interrupted", f) // a recovered prompt is: it never ran
		testing.expect_value(t, st.threads[1].parent_synced_msg_count, f == .Trailing ? 4 : 9)
	}

	// Through a daemon start: the `d` records are written, and the next start changes nothing.
	dir := jt_dir("ghosts-boot")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	st := jt_ghost_fixture(jdir, .Trailing)
	store_state_save_atomic(fmt.tprintf("%s/state.json", dir), &st, true)
	store_state_destroy(&st)
	d: Daemon
	jt_daemon(&d, dir)
	res := journal_daemon_boot(&d, jdir)
	testing.expect_value(t, len(res.taken_back), 5)
	if th := jt_thread(&d, "t-g"); th != nil do testing.expect_value(t, len(th.messages), 4)
	testing.expect_value(t, strings.count(jt_read(fmt.tprintf("%s/threads.jsonl", jdir)), `"r":"d"`), 5)
	jt_crash(&d)
	n: Daemon
	jt_daemon(&n, dir)
	res2 := journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	testing.expect(t, !res2.changed, "replay twice = replay once")
	if th := jt_thread(&n, "t-g"); th != nil do testing.expect_value(t, len(th.messages), 4)

	// Removed with this version, then an older Diri put it back at the end: its `d` record is proof enough.
	ddir := jt_dir("ghosts-d")
	defer os.remove_all(ddir)
	q := journal_user_line({tid = "t-d", jid = "m-2", text = "removed", model = "claude-opus-5-5", group_idx = -1, ts = 110})
	dl := []string{
		journal_user_line({tid = "t-d", jid = "m-1", text = "start", model = "claude-opus-5-5", group_idx = -1, turn = true, ts = 100}),
		q, q, journal_unqueued_line("t-d", "m-2"),
	}
	ddata := strings.concatenate({strings.join(dl, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", ddir, JOURNAL_THREADS_FILE), transmute([]u8)ddata)
	dst: Store_State
	store_state_init(&dst)
	defer store_state_destroy(&dst)
	dth := Store_Thread{id = strings.clone("t-d"), group_idx = -1}
	append(&dth.messages, Store_Message{from_user = true, text = strings.clone("start"), jid = strings.clone("m-1")})
	append(&dth.messages, Store_Message{text = strings.clone("ok"), jid = strings.clone("m-1.a"), worked_secs = 1})
	append(&dth.messages, Store_Message{from_user = true, text = strings.clone("removed"), jid = strings.clone("m-2")})
	append(&dst.threads, dth)
	djr: Journal_Replay
	journal_load(&djr, ddir, true)
	defer journal_replay_destroy(&djr)
	_ = journal_apply(&djr, &dst, make(map[string]bool, context.temp_allocator))
	testing.expect_value(t, len(dst.threads[0].messages), 2)
}

// The window behind jr_taken_back: a follow-up taken off the queue and launched after a later turn,
// whose turn record never reaches the journal (here: the write fails), then the daemon dies. The
// saved chat holds it under its id, so it is kept, not judged taken back.
@(test)
test_journal_popped_followup_without_turn_record_is_kept :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("popwin")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	jt_setup_agent(dir)
	defer g_ask_agent_bin_override[.Claude] = ""
	M :: "claude-opus-5-5"

	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	th := Store_Thread{id = strings.clone("t-w"), title = strings.clone("Window"), model_id = strings.clone(M), group_idx = -1}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("start"), jid = strings.clone("m-1")})
	append(&th.messages, Store_Message{text = strings.clone("ok"), jid = strings.clone("m-1.a"), worked_secs = 1})
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("first follow-up"), jid = strings.clone("m-a")})
	append(&th.messages, Store_Message{text = strings.clone("done"), jid = strings.clone("m-a.a"), worked_secs = 1})
	append(&d.state.threads, th)
	_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-w", jid = "m-1", text = "start", model = M, group_idx = -1, turn = true, ts = 10}))
	// The turn before it started after it was queued.
	_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-w", jid = "m-a", text = "first follow-up", model = M, group_idx = -1, turn = true, ts = diri_now_unix() + 1000}))
	_ = journal_append(d.journal.threads_fd, journal_user_line({tid = "t-w", jid = "m-b", text = "second follow-up", model = M, group_idx = -1, ts = diri_now_unix()})) // the app's, at Enter
	d.journal.pending_jid = strings.clone("m-b")
	_ = daemon_enqueue_message(&d, 0, model_spec_by_id(M), "second follow-up", "", nil) // the daemon's
	daemon_save_state(&d)

	journal_close(&d.journal.threads_fd) // its turn record can't be written
	delete(d.journal.dir)
	d.journal.dir = strings.clone("/dev/null/journal")
	defer save_kept_forget()
	testing.expect(t, daemon_pop_and_launch_queued(&d, 0, 0, false), "launched")
	testing.expect_value(t, len(d.state.threads[0].queued), 0)
	for l in strings.split_lines(jt_read(fmt.tprintf("%s/threads.jsonl", jdir)), context.temp_allocator) {
		testing.expect(t, !(strings.contains(l, `"j":"m-b"`) && strings.contains(l, `"turn":true`)), "no turn record for it")
	}
	jt_crash(&d)

	n: Daemon
	jt_daemon(&n, dir)
	res := journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	testing.expect_value(t, len(res.taken_back), 0)
	nth := jt_thread(&n, "t-w")
	testing.expect(t, nth != nil)
	if nth == nil do return
	count := 0
	for &m in nth.messages do if m.jid == "m-b" do count += 1
	testing.expect_value(t, count, 1)
}

// A full disk cut a record short and the next one landed on its line: the whole one still counts.
@(test)
test_journal_reads_a_record_after_a_cut_one :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/diri-journal-cut-%d", diri_getpid())
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	a := journal_user_line({tid = "t-a", jid = "m-a", text = "first", ts = 1, group_idx = -1})
	b := journal_user_line({tid = "t-b", jid = "m-b", text = `says {"r":"u"} in it`, ts = 2, group_idx = -1})
	_ = os.write_entire_file(fmt.tprintf("%s/threads.jsonl", dir), fmt.tprintf("%s%s\n", a[:len(a) / 2], b))
	jr: Journal_Replay
	journal_load(&jr, dir, true)
	defer journal_replay_destroy(&jr)
	testing.expect_value(t, jr.bad, 0)
	m, ok := jr.by_jid["m-b"]
	testing.expect(t, ok && string(m.text[:]) == `says {"r":"u"} in it`)
}

// state.json is older than the journal (a failed save, an older copy restored): a turn that only the
// journal holds proves nothing about the queue, so a follow-up that was still waiting comes back.
@(test)
test_journal_stale_snapshot_keeps_waiting_followup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	M :: "claude-opus-5-5"
	dir := jt_dir("stalesnap")
	defer os.remove_all(dir)
	first := journal_user_line({tid = "t-s", jid = "m-2", text = "first follow-up", model = M, group_idx = -1, ts = 20})
	waiting := journal_user_line({tid = "t-s", jid = "m-3", text = "still waiting", model = M, group_idx = -1, ts = 21})
	lines := []string{
		journal_user_line({tid = "t-s", jid = "m-1", text = "start", model = M, group_idx = -1, turn = true, ts = 10}),
		first, first, waiting, waiting,
		journal_end_line("t-s", "m-1.a", "", 3, false),
		journal_user_line({tid = "t-s", jid = "m-2", text = "first follow-up", model = M, group_idx = -1, turn = true, ts = 30}),
	}
	data := strings.concatenate({strings.join(lines, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE), transmute([]u8)data)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	th := Store_Thread{id = strings.clone("t-s"), model_id = strings.clone(M), group_idx = -1}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("start"), jid = strings.clone("m-1")})
	append(&th.messages, Store_Message{text = strings.clone("ok"), jid = strings.clone("m-1.a"), worked_secs = 3})
	append(&st.threads, th)
	jr: Journal_Replay
	journal_load(&jr, dir, true)
	defer journal_replay_destroy(&jr)
	res := journal_apply(&jr, &st, make(map[string]bool, context.temp_allocator))
	testing.expect_value(t, len(res.taken_back), 0)
	got := 0
	for &m in st.threads[0].messages do if m.jid == "m-3" do got += 1
	testing.expect_value(t, got, 1)
}

// Each process writes what a full disk held back when it can, so the app's record of a message can
// come after the daemon's word that it was taken out, or that its chat was closed.
@(test)
test_journal_late_app_record_brings_nothing_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("lateapp")
	defer os.remove_all(dir)
	gone := journal_user_line({tid = "t-l", jid = "m-2", text = "taken out", group_idx = -1, ts = 11})
	last := journal_user_line({tid = "t-l", jid = "m-1", text = "start", group_idx = -1, ts = 10})
	lines := []string{
		journal_user_line({tid = "t-l", jid = "m-1", text = "start", group_idx = -1, turn = true, ts = 10}),
		gone,
		`{"r":"d","th":"t-l","j":"m-2","ts":12}`,
		`{"r":"x","th":"t-l","ts":13}`,
		last, gone,
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, JOURNAL_THREADS_FILE), fmt.tprintf("%s\n", strings.join(lines, "\n", context.temp_allocator)))
	jr: Journal_Replay
	journal_load(&jr, dir, true)
	defer journal_replay_destroy(&jr)
	testing.expect(t, jr.by_id["t-l"].closed, "still closed")
	testing.expect(t, !("m-2" in jr.by_jid), "still taken out")
}

// Deliver a note's first message to the fake CLI, lose the daemon mid-reply,
// then recover the conversation by the ID still on the original block.
@(test)
test_note_chat_journal_restart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("note")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	jt_setup_agent(dir)
	defer g_ask_agent_bin_override[.Claude] = ""
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	append(&d.state.groups, Store_Group{name = strings.clone("other"), path = strings.clone("/different")})
	append(&d.state.groups, Store_Group{name = strings.clone("store"), path = strings.clone(dir)})
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, "launch", "Store", dir)
	note_doc_from_markdown(&doc, CHAT_NOTE_MD)
	tid := send_instant_new_id(context.temp_allocator)
	doc.blocks[3].chat = note_chat_link(tid)
	testing.expect(t, note_doc_save(&doc, dir))
	wire := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&wire, "{{\"op\":\"send\",\"thread_id\":\"%s\",\"msg_id\":\"m-1-aa\",\"group_idx\":0,\"new_local_only\":true,\"perm_mode\":\"ask\",\"model_id\":\"claude-opus-5-5\",\"cwd\":", tid)
	json_write_str(&wire, dir)
	strings.write_string(&wire, ",\"prompt\":")
	form := Note_Chat_Form{lit = make(map[u64]bool, context.temp_allocator)}
	note_chat_light(&form, &doc, 3)
	json_write_str(&wire, note_chat_prompt(&doc, 3, &form))
	strings.write_byte(&wire, '}')
	daemon_handle_client_line(&d, -1, strings.to_string(wire))
	daemon_handle_client_line(&d, -1, strings.to_string(wire))
	testing.expect_value(t, len(d.jobs), 1)
	if th := jt_thread(&d, tid); th != nil {
		testing.expect(t, len(th.queued) == 0 && th.perm_mode == .Ask && th.cwd == dir && th.group_idx == 1)
	}
	testing.expect(t, jt_pump_until_journaled(&d, jdir, "First half"))
	turn_resume_daemon_destroy(&d.turn_resume)
	jt_crash(&d)
	n: Daemon
	jt_daemon(&n, dir)
	journal_daemon_boot(&n, jdir)
	defer jt_crash(&n)
	if !testing.expect(t, note_doc_load("launch", &doc, dir)) do return
	link := doc.blocks[3].chat
	th := jt_thread(&n, string(link.id[:link.n]))
	if !testing.expect(t, th != nil && len(th.messages) == 2) do return
	testing.expect(t, th.id == tid && !doc.blocks[3].checked && !th.running && len(n.jobs) == 0)
	testing.expect(t, strings.contains(th.messages[0].text, "768px") && !strings.contains(th.messages[0].text, "375px"))
}

// The GUI journals before the daemon sees a send. If the project disappeared,
// both reopen and startup must recover the message as interrupted, never run it.
@(test)
test_note_chat_refused_replay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := jt_dir("note-refused")
	defer os.remove_all(dir)
	jdir := fmt.tprintf("%s/journal", dir)
	d: Daemon
	jt_daemon(&d, dir, false)
	journal_daemon_boot(&d, jdir)
	defer jt_crash(&d)
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	defer daemon_client_destroy(&c)
	peer := ac_connect(&c)
	if !testing.expect(t, peer >= 0) do return
	defer ac_disconnect(&c, peer)
	g_journal_test_gui_dir = jdir
	defer {
		journal_close(&g_journal_gui.fd)
		delete(g_journal_gui.dir)
		g_journal_gui.dir = ""
		g_journal_test_gui_dir = ""
	}
	append(&c.state.groups, Store_Group{name = strings.clone("gone"), path = strings.clone(dir)})
	for closed in ([2]bool{false, true}) do for reopen in ([2]bool{true, false}) {
		if closed && reopen do continue
		tid := strings.clone(send_instant_begin(&c, 0, "claude-opus-5-5", "Layout", dir, nil, .Default, false, note_perm = .Ask), context.temp_allocator)
		line := strings.trim_space(ac_drain(peer))
		if !testing.expect(t, strings.contains(line, "new_local_only")) do return
		daemon_handle_client_line(&d, peer, line)
		testing.expect(t, len(d.jobs) == 0 && jt_thread(&d, tid) == nil)
		testing.expect(t, !send_instant_note_refused(&c, tid, "wrong-id"))
		_ = daemon_client_poll(&c)
		p := send_instant_find(&c, tid)
		testing.expect(t, p != nil && p.phase == .Failed && p.not_sent)
		if closed do journal_gui_record_closed(&c, tid) // close_session_at
		send_instant_forget(&c, tid)
		if closed {
			n: Daemon
			jt_daemon(&n, dir)
			journal_daemon_boot(&n, jdir)
			defer jt_crash(&n)
			testing.expect(t, jt_thread(&n, tid) == nil, "closed stays closed")
			journal_daemon_reopen(&n, tid)
			testing.expect(t, jt_thread(&n, tid) != nil, "and history still has it")
		} else if reopen {
			journal_daemon_reopen(&d, tid)
			th := jt_thread(&d, tid)
			testing.expect(t, th != nil && !th.running && th.last_error == JOURNAL_INTERRUPTED)
		} else {
			n: Daemon
			jt_daemon(&n, dir)
			journal_daemon_boot(&n, jdir)
			defer jt_crash(&n)
			th := jt_thread(&n, tid)
			testing.expect(t, th != nil && !th.running && th.last_error == JOURNAL_INTERRUPTED && len(n.jobs) == 0)
		}
	}
}

// The daemon went away before the agent had a session: the first message goes out again as it was
// reviewed, and not at all when its folder is gone. Also when only the journal has the chat.
@(test)
test_note_chat_resumes_as_a_note :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	for from_state in ([2]bool{true, false}) {
		dir := jt_dir(from_state ? "note-again" : "note-again-j")
		defer os.remove_all(dir)
		jdir := fmt.tprintf("%s/journal", dir)
		jt_setup_agent(dir)
		defer g_ask_agent_bin_override[.Claude] = ""
		proj := fmt.tprintf("%s/proj", dir)
		_ = os.make_directory(proj)
		d: Daemon
		jt_daemon(&d, dir, false)
		journal_daemon_boot(&d, jdir)
		append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(proj)})
		tid := send_instant_new_id(context.temp_allocator)
		daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"send","thread_id":"%s","msg_id":"m-7-aa","group_idx":0,"new_local_only":true,"perm_mode":"ask","model_id":"claude-opus-5-5","cwd":"%s","prompt":"Fix @main.odin"}}`, tid, proj))
		th := jt_thread(&d, tid)
		if !testing.expect(t, th != nil && len(d.jobs) == 1 && th.messages[0].from_note) do return
		daemon_save_state(&d)
		jt_crash(&d)
		if !from_state do _ = os.remove(fmt.tprintf("%s/state.json", dir))
		_ = os.remove_all(proj)

		n: Daemon
		jt_daemon(&n, dir)
		journal_daemon_boot(&n, jdir)
		defer jt_crash(&n)
		th = jt_thread(&n, tid)
		if !testing.expectf(t, th != nil && th.messages[0].from_note, "state=%v", from_state) do return
		ti := store_find_thread(&n.state, tid)
		_ = turn_resume_dispatch(&n, ti, .Unexpected, true)
		testing.expect(t, len(n.jobs) == 0 && !n.state.threads[ti].running && len(n.state.threads[ti].last_error) > 0, "not in another folder")
	}
}

@(test)
test_journal_keeps_the_permissions :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	for from_state in ([2]bool{true, false}) {
		dir := jt_dir(from_state ? "perm-state" : "perm-journal")
		defer os.remove_all(dir)
		jdir := fmt.tprintf("%s/journal", dir)
		jt_setup_agent(dir)
		defer g_ask_agent_bin_override[.Claude] = ""
		proj := fmt.tprintf("%s/proj", dir)
		_ = os.make_directory(proj)
		d: Daemon
		jt_daemon(&d, dir, false)
		journal_daemon_boot(&d, jdir)
		append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(proj)})
		d.state.prefs.auto_resume_turns = true
		daemon_save_state(&d) // last snapshot before the new chat
		snapshot := jt_read(d.state_path)
		tid := send_instant_new_id(context.temp_allocator)
		daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"send","thread_id":"%s","msg_id":"m-7-aa","group_idx":0,"new_local_only":true,"perm_mode":"ask","model_id":"claude-opus-5-5","cwd":"%s","prompt":"Fix @main.odin"}}`, tid, proj))
		th := jt_thread(&d, tid)
		if !testing.expect(t, th != nil && len(d.jobs) == 1 && th.messages[0].from_note) do return
		testing.expect_value(t, th.perm_mode, Perm_Mode.Ask)
		if from_state do daemon_save_state(&d)
		jt_crash(&d)
		turn_resume_daemon_destroy(&d.turn_resume)
		if !from_state do testing.expect(t, os.write_entire_file(d.state_path, snapshot) == nil)

		n: Daemon
		jt_daemon(&n, dir)
		journal_daemon_boot(&n, jdir)
		defer jt_crash(&n)
		defer turn_resume_daemon_destroy(&n.turn_resume)
		th = jt_thread(&n, tid)
		if !testing.expectf(t, th != nil && th.messages[0].from_note, "state=%v", from_state) do return
		ti := store_find_thread(&n.state, tid)
		queued, _, _ := turn_resume_daemon_boot(&n)
		if !testing.expect_value(t, queued, 1) do return
		testing.expect_value(t, turn_resume_daemon_tick(&n), 1)
		testing.expect_value(t, len(n.jobs), 1)
		testing.expectf(t, perm_mode_resolved(perm_mode_for_thread(&n.state, &n.state.threads[ti])) == .Ask, "state=%v, resumed with %v", from_state, perm_mode_resolved(perm_mode_for_thread(&n.state, &n.state.threads[ti])))
	}
}

// A chat the snapshot has, but not its last turn: that turn's permissions count. What the snapshot
// says stands when it has every turn, and with records from before they were written down.
@(test)
test_journal_permissions_of_an_older_snapshot :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	M :: "claude-opus-5-5"
	turn :: proc(jid: string, ts: i64, perm: Perm_Mode) -> string {
		return journal_user_line({tid = "t-p", jid = jid, text = jid, model = M, group_idx = -1, turn = true, ts = ts, perm = perm})
	}
	old, _ := strings.replace_all(turn("m-2", 20, .Unset), `,"pm":""`, "", context.temp_allocator)
	app := journal_user_line({tid = "t-p", jid = "m-1", text = "m-1", model = M, group_idx = -1, ts = 30, perm = .Full})
	Case :: struct {
		lines: []string,
		has:   []string, // messages in the snapshot
		saved: Perm_Mode,
		want:  Perm_Mode,
	}
	cases := []Case{
		{{turn("m-1", 10, .Full), turn("m-2", 20, .Ask)}, {"m-1", "m-1.a"}, .Full, .Ask},
		{{turn("m-1", 10, .Ask), turn("m-2", 20, .Unset)}, {"m-1", "m-1.a"}, .Ask, .Unset},
		{{turn("m-1", 10, .Full), turn("m-2", 20, .Full)}, {"m-1", "m-1.a", "m-2", "m-2.a"}, .Ask, .Ask}, // changed since
		{{turn("m-1", 10, .Ask), old}, {"m-1", "m-1.a", "m-2", "m-2.a"}, .Plan, .Plan},
		{{turn("m-1", 10, .Ask), app}, {}, .Unset, .Ask}, // the app's record, late
	}
	for c, n in cases {
		dir := jt_dir(fmt.tprintf("perm-%d", n))
		defer os.remove_all(dir)
		_ = os.make_directory(dir)
		fd := journal_open(dir, JOURNAL_THREADS_FILE)
		for l in c.lines do _ = journal_append(fd, l)
		journal_close(&fd)
		jr: Journal_Replay
		journal_load(&jr, dir, false)
		defer journal_replay_destroy(&jr)
		st: Store_State
		defer store_state_destroy(&st)
		if len(c.has) > 0 {
			th := Store_Thread{id = strings.clone("t-p"), title = strings.clone("p"), model_id = strings.clone(M), group_idx = -1, perm_mode = c.saved}
			for j in c.has do append(&th.messages, Store_Message{jid = strings.clone(j), text = strings.clone(j), from_user = !strings.has_suffix(j, ".a")})
			append(&st.threads, th)
		}
		_ = journal_apply(&jr, &st, nil)
		if testing.expect_value(t, len(st.threads), 1) do testing.expectf(t, st.threads[0].perm_mode == c.want, "case %d: %v", n, st.threads[0].perm_mode)
	}
}
