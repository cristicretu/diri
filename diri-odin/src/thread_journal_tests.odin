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
		if j.pid > 0 do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids)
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
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-e"), msg_idx = 3, pid = -1})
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
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-h-c1"), msg_idx = 1, pid = -1})
	journal_daemon_tick(&d)
	daemon_save_state(&d) // what the old daemon writes before exec
	jt_crash(&d)

	// exec worked: the job is adopted
	{
		n: Daemon
		jt_daemon(&n, dir)
		append(&n.jobs, Daemon_Job{thread_id = strings.clone("t-h-c1"), msg_idx = 1, pid = -1})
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
	for i in 0 ..< N {
		_ = journal_append(fd, journal_user_line({tid = "t-b", jid = fmt.tprintf("m-%d", i), text = prompt, ts = 1}), .None, &st)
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
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-s"), msg_idx = 1, pid = -1})
	chunk := strings.repeat("streamed words ", 40, context.temp_allocator)
	worst: time.Duration
	total: time.Duration
	FL :: 200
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
	}
	flush_us := f64(total) / FL / 1000
	stream_bytes := len(jt_read(fmt.tprintf("%s/%s", dir, JOURNAL_STREAM_FILE)))
	final_len := len(d.state.threads[0].messages[1].text)
	fmt.printfln("journal budget: append %.1f us/record (2 KB), fsync %.0f us, F_FULLFSYNC %.0f us, stream flush %.1f us avg / %.0f us worst at %d KB, stream file %d B for a %d B reply",
		write_us, fsync_us, full_us, flush_us, f64(worst) / 1000, final_len / 1024, stream_bytes, final_len)
	testing.expect(t, write_us < 200, "Enter adds a sub-millisecond write")
	testing.expect(t, flush_us < 2000, "a flush stays far under a frame")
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
