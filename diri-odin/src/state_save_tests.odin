package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
sst_start :: proc(d: ^Daemon, name: string) -> (dir: string) {
	dir = fmt.tprintf("%s/diri-state-save-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	sst_boot(d, dir)
	return
}

@(private = "file")
sst_boot :: proc(d: ^Daemon, dir: string) {
	d^ = {listen_fd = -1, state_path = fmt.tprintf("%s/state.json", dir)}
	store_state_init(&d.state)
	_ = store_state_load(d.state_path, &d.state)
	_ = journal_daemon_boot(d)
	d.fleet.on = true
}

@(private = "file")
sst_crash :: proc(d: ^Daemon) {
	journal_daemon_close(d)
	store_state_destroy(&d.state)
}

@(private = "file")
sst_seed :: proc(d: ^Daemon) -> ^Store_Thread {
	th := Store_Thread{id = strings.clone("t-a"), group_idx = -1, title = strings.clone("a"), model_id = strings.clone(DEFAULT_MODEL_ID), claude_sid = strings.clone("s1")}
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(DEFAULT_MODEL_ID), text = strings.clone("before the journal")})
	append(&th.messages, Store_Message{model_id = strings.clone(DEFAULT_MODEL_ID), text = strings.clone("an old answer"), worked_secs = 2})
	chat_effort_pin(&th, model_spec_by_id(DEFAULT_MODEL_ID)) // as the daemon does when it starts
	append(&d.state.threads, th)
	daemon_save_state(d)
	return &d.state.threads[0]
}

@(private = "file")
sst_set :: proc(s: ^string, v: string) {
	delete(s^)
	s^ = strings.clone(v)
}

// A whole turn and a look at another chat are not worth ten megabytes, and a crash right after loses
// none of the turn: not its text (shorter at the end than while it streamed), its steps or its time.
@(test)
test_a_turn_waits_and_survives_a_crash :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	dir := sst_start(&d, "turn")
	defer os.remove_all(dir)
	th := sst_seed(&d)
	writes := d.state_save.writes

	spec := model_spec_by_id(DEFAULT_MODEL_ID)
	idx := daemon_append_turn(&d, th, spec, "a new question", "", nil, {}, true)
	th.running = true
	daemon_save_state(&d)
	m := &th.messages[idx]
	sst_set(&m.text, "Let me look at the files first")
	daemon_save_state(&d)
	append(&m.steps, strings.clone("Let me look at the files first"), strings.clone("Ran make"))
	append(&m.step_meta, Step_Meta{kind = .Narration}, Step_Meta{kind = .Command, status = .Running})
	sst_set(&m.text, "")
	daemon_save_state(&d)
	m.step_meta[1].status = .Done
	sst_set(&m.text, "Done.")
	m.worked_secs = 7
	th.running = false
	th.ctx_used_tokens = 1234
	job: Daemon_Job
	journal_daemon_turn_end(&d, th, &job)
	daemon_save_state(&d)
	sst_set(&d.state.prefs.last_active_thread_id, "t-a")
	daemon_save_state(&d)
	testing.expect_value(t, d.state_save.writes, writes)
	testing.expect(t, d.state_save.waiting)
	sst_crash(&d)

	sst_boot(&d, dir)
	defer sst_crash(&d)
	th = &d.state.threads[0]
	if !testing.expect_value(t, len(th.messages), 4) do return
	testing.expect_value(t, th.messages[2].text, "a new question")
	a := &th.messages[3]
	testing.expect_value(t, a.text, "Done.")
	testing.expect_value(t, len(a.steps), 2)
	testing.expect(t, len(a.step_meta) == 2 && a.step_meta[1].status == .Done)
	testing.expect_value(t, a.worked_secs, 7)
	testing.expect_value(t, th.last_error, "")
}

// The reply is in state.json half written, and the crash comes after it ended.
@(test)
test_a_saved_half_reply_ends_as_the_journal_says :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	dir := sst_start(&d, "half")
	defer os.remove_all(dir)
	th := sst_seed(&d)
	idx := daemon_append_turn(&d, th, model_spec_by_id(DEFAULT_MODEL_ID), "go", "", nil, {}, true)
	sst_set(&th.messages[idx].text, "words that become a step later on")
	daemon_save_state(&d, now = true)
	m := &th.messages[idx]
	append(&m.steps, strings.clone("words that become a step later on"))
	sst_set(&m.text, "Short.")
	m.worked_secs = 5
	sst_set(&th.claude_sid, "s2")
	job: Daemon_Job
	journal_daemon_turn_end(&d, th, &job)
	sst_crash(&d) // before any save

	sst_boot(&d, dir)
	defer sst_crash(&d)
	a := &d.state.threads[0].messages[idx]
	testing.expect_value(t, a.text, "Short.")
	testing.expect_value(t, len(a.steps), 1)
	testing.expect_value(t, a.worked_secs, 5)
	testing.expect_value(t, d.state.threads[0].claude_sid, "s2")
}

// What the journal can't bring back is written at once.
@(test)
test_only_the_journals_own_waits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	dir := sst_start(&d, "now")
	defer os.remove_all(dir)
	defer sst_crash(&d)
	_ = sst_seed(&d)
	idx := daemon_append_turn(&d, &d.state.threads[0], model_spec_by_id(DEFAULT_MODEL_ID), "go", "", nil, {}, true)
	daemon_save_state(&d)
	testing.expect(t, d.state_save.waiting)

	Change :: struct {
		what: string,
		make: proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message),
	}
	for c in ([]Change {
		{"pin", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {th.pinned = !th.pinned}},
		{"title", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {sst_set(&th.title, "b")}},
		{"session id", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {sst_set(&th.claude_sid, "s9")}},
		{"error", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {sst_set(&th.last_error, "no")}},
		{"stopped", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {th.stopped = true}},
		{"waiting message", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&th.queued, Queued_Message{id = strings.clone("q"), prompt = strings.clone("next")})}},
		{"permission mode", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {th.perm_mode = .Full}},
		{"approval rule", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&d.state.approval_rules, Approval_Rule{project = strings.clone("/w"), tool = strings.clone("Bash"), pattern = strings.clone("make")})}},
		{"answered question", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&m.asked, Message_Ask_Answer{question = strings.clone("Q"), answer = strings.clone("A")})}},
		{"reply from another chat", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&th.messages, Store_Message{text = strings.clone("hi"), mention = {relay = true, is_cross_agent = true}})}},
		{"text put in without the journal", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {sst_set(&th.messages[1].text, "an old answer, edited")}},
		{"messages cut", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {store_message_destroy(m); ordered_remove(&th.messages, 3)}},
		{"theme", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {d.state.prefs.dark_mode = !d.state.prefs.dark_mode}},
		{"project", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&d.state.groups, Store_Group{name = strings.clone("w"), path = strings.clone("/w")})}},
		{"new chat", proc(d: ^Daemon, th: ^Store_Thread, m: ^Store_Message) {append(&d.state.threads, Store_Thread{id = strings.clone("t-b"), title = strings.clone("b")})}},
	}) {
		before := d.state_save.writes
		th := &d.state.threads[0]
		c.make(&d, th, &th.messages[idx])
		daemon_save_state(&d)
		testing.expectf(t, d.state_save.writes == before + 1, "%s: written at once", c.what)
		daemon_save_state(&d)
		testing.expectf(t, d.state_save.writes == before + 1, "%s: and once", c.what)
	}
}

// The agent's place in the chat moves on every turn. It is worth a write when it passes a group
// message, which the agent would otherwise be given twice.
@(test)
test_the_agents_place_waits_until_it_passes_a_group_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	dir := sst_start(&d, "place")
	defer os.remove_all(dir)
	defer sst_crash(&d)
	th := sst_seed(&d)
	n := d.state_save.writes
	group_apply_main_sync(th, 1, nil)
	group_apply_main_sync(th, 2, nil)
	daemon_save_state(&d)
	testing.expect(t, d.state_save.writes == n && d.state_save.waiting, "nothing between: it waits")

	append(&th.messages, Store_Message{text = strings.clone("from another agent"), mention = {is_cross_agent = true}})
	daemon_save_state(&d)
	testing.expect_value(t, d.state_save.writes, n + 1)
	group_apply_main_sync(th, 3, nil)
	daemon_save_state(&d)
	testing.expect(t, d.state_save.writes == n + 2 && !d.state_save.waiting, "it read the group message: written at once")
	group_apply_main_sync(th, 3, {2})
	daemon_save_state(&d)
	testing.expect_value(t, d.state_save.writes, n + 3)
}

@(test)
test_a_waiting_save_comes_in_time :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer save_kept_forget()
	d: Daemon
	dir := sst_start(&d, "time")
	defer os.remove_all(dir)
	defer sst_crash(&d)
	th := sst_seed(&d)
	n := d.state_save.writes
	th.ctx_used_tokens = 1
	daemon_save_state(&d)
	ms := fleet_flush(&d)
	testing.expect(t, ms > 0 && i64(ms) <= i64(STATE_SAVE_WAIT / time.Millisecond), "the loop comes back for it")
	since := d.state_save.since
	daemon_save_state(&d)
	testing.expect(t, d.state_save.since == since, "one more doesn't put it off")
	d.state_save.since = time.tick_add(since, -STATE_SAVE_WAIT)
	testing.expect_value(t, fleet_flush(&d), i32(-1))
	testing.expect(t, d.state_save.writes == n + 1 && !d.state_save.waiting)

	daemon_save_state(&d, now = true)
	testing.expect_value(t, d.state_save.writes, n + 2)

	// The journal waits for the disk itself: nothing may lean on it.
	fd := i32(-1)
	testing.expect(t, !append_or_keep(&fd, fmt.tprintf("%s/none/such", dir), "x.jsonl", `{"n":1}`))
	th.ctx_used_tokens = 2
	daemon_save_state(&d)
	testing.expect(t, d.state_save.writes == n + 3 && d.state.journal_at == {}, "written, and without a claim about the journal")
}

@(test)
test_journal_at_is_read_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a, b: Store_State
	defer {store_state_destroy(&a); store_state_destroy(&b)}
	body := `{"version":1,"journal_threads_at":12,"journal_stream_at":3400000000,"threads":[]}`
	testing.expect(t, store_state_parse_json(transmute([]u8)string(body), &a))
	root, _ := store_parse(.State, transmute([]u8)string(body))
	testing.expect(t, root != nil && store_state_parse_whole(root, &b))
	testing.expect_value(t, a.journal_at, Journal_At{12, 3400000000})
	testing.expect_value(t, b.journal_at, a.journal_at)
}
