package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Moving from T3 Code (t3_code.odin, t3_import.odin), on made-up T3 Code homes (t3_fixture.odin) and a
// daemon that is only its state. t3_send_tests.odin has the part that starts an agent.

T3_Rig :: struct {
	home, jdir: string,
	kind:       T3_Kind,
	d:          Daemon,
	db:         Sqlite3, // T3 Code's, open like T3 Code has it; nil once it is closed
	saved:      string,
}

t3_rig_begin :: proc(r: ^T3_Rig, tag: string, kind := T3_Kind.V2) {
	sync.mutex_lock(&g_dterm_test_mu) // HOME is the whole process's
	r.saved = test_home_save()
	r.home = wl_test_home(tag)
	r.kind = kind
	os.set_env("HOME", r.home)
	os.unset_env("T3CODE_HOME")
	for p in ([]string{"api", "site", "api-wt"}) do wl_mkdir_all(t3_at(r, p))
	r.db = t3_fix_open(r.home, kind)
	r.jdir = fmt.aprintf("%s/journal", r.home)
	t3_rig_daemon(r)
}

t3_rig_daemon :: proc(r: ^T3_Rig, load := false) {
	r.d = {}
	r.d.listen_fd = -1
	r.d.state_path = fmt.aprintf("%s/state.json", r.home)
	store_state_init(&r.d.state)
	if load do store_state_load(r.d.state_path, &r.d.state)
	journal_daemon_boot(&r.d, r.jdir)
}

t3_rig_drop_daemon :: proc(r: ^T3_Rig) {
	for &j in r.d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(r.d.jobs)
	delete(r.d.reap_pids); delete(r.d.reap_hard)
	for &u in r.d.closed_undo do store_thread_destroy(&u.thread)
	delete(r.d.closed_undo)
	t3_ledger_destroy(&r.d.t3.ledger)
	journal_daemon_close(&r.d)
	store_state_destroy(&r.d.state)
	delete(r.d.state_path)
}

t3_rig_end :: proc(r: ^T3_Rig) {
	t3_rig_drop_daemon(r)
	if r.db != nil do sqlite3_close_v2(r.db)
	wl_remove_tree(r.home)
	delete(r.home)
	delete(r.jdir)
	test_home_restore(r.saved)
	sync.mutex_unlock(&g_dterm_test_mu)
}

t3_at :: proc(r: ^T3_Rig, project: string) -> string {
	return fmt.tprintf("%s/code/%s", strings.trim_right(r.home, "/"), project)
}

// What the app asks for at launch, to the end.
t3_rig_import :: proc(r: ^T3_Rig) -> bool {
	daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"t3_import","on":true,"dir":"%s/.t3","home":"%s"}}`, r.home, r.home))
	if r.d.t3.job == nil do return false
	for _ in 0 ..< 10_000 {
		if r.d.t3.job == nil do return true
		t3_tick(&r.d)
	}
	return false
}

t3_rig_look :: proc(r: ^T3_Rig) {
	r.d.t3.next_ms, r.d.t3.stamp = 0, 0
	t3_tick(&r.d)
}

t3_rig_thread :: proc(r: ^T3_Rig, id: string) -> ^Store_Thread {
	ti := store_find_thread(&r.d.state, t3_tid(id))
	return ti >= 0 ? &r.d.state.threads[ti] : nil
}

// Its row in ⌘Y, `key` "" = none.
t3_rig_history :: proc(r: ^T3_Rig, id: string) -> Hist_Row {
	rows := make([dynamic]Hist_Row, context.temp_allocator)
	journal_history_rows(r.jdir, &rows, context.temp_allocator)
	for h in rows do if h.key == t3_tid(id) do return h
	return {}
}

// Claude Code's own transcript for a session begun in `cwd`.
t3_rig_session :: proc(r: ^T3_Rig, cwd, sid: string) {
	dir := fmt.tprintf("%s/.claude/projects/%s", r.home, dup_claude_project_dir(cwd))
	wl_mkdir_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/%s.jsonl", dir, sid), transmute([]u8)string("{}\n"))
}

// T3 Code is running (this very process stands in for it), or not.
t3_rig_running :: proc(r: ^T3_Rig, on: bool) {
	p := fmt.tprintf("%s/.t3/userdata/server-runtime.json", r.home)
	if on do _ = os.write_entire_file(p, transmute([]u8)fmt.tprintf(`{{"pid":%d,"startedAt":"%s"}}`, os.get_pid(), t3_fix_iso(diri_now_unix() + 60)))
	else do os.remove(p)
}

t3_rig_run :: proc(r: ^T3_Rig, id, status: string) {
	if r.kind == .V2 do _ = sq_exec(r.db, fmt.tprintf("INSERT OR REPLACE INTO orchestration_v2_projection_runs VALUES('r-%s','%s','%s')", id, id, status))
	else do _ = sq_exec(r.db, fmt.tprintf("INSERT OR REPLACE INTO projection_thread_sessions VALUES('%s','%s')", id, status))
}

T3_SID  :: "0b6f2c1e-7a3d-4c55-9e1f-2a4b6c8d0e1f"
T3_SID2 :: "1c7f3d2f-8b4e-4d66-8f20-3b5c7d9e1f20"
T3_SID3 :: "2d804e30-9c5f-4e77-9031-4c6d8eaf2031"

@(private = "file")
fill :: proc(r: ^T3_Rig) {
	talk := []string{"u:Add rate limiting", "a:Looking at the router.", "a:Done: 100 a minute."}
	t3_rig_session(r, t3_at(r, "api"), T3_SID)
	t3_fix_add(r.db, r.kind, {id = "open", title = "Rate limits", project = t3_at(r, "api"), provider = "claudeAgent", sid = T3_SID, model = "claude-opus-5-5", msgs = talk})
	t3_fix_add(r.db, r.kind, {id = "wt", title = "In a worktree", project = t3_at(r, "api"), worktree = t3_at(r, "api-wt"), provider = "codex", sid = T3_SID2, asks = true, msgs = talk})
	t3_fix_add(r.db, r.kind, {id = "gone", title = "Worktree is gone", project = t3_at(r, "api"), worktree = t3_at(r, "removed"), provider = "claude_work", sid = T3_SID3, msgs = talk})
	t3_fix_add(r.db, r.kind, {id = "old", title = "Last month", project = t3_at(r, "site"), provider = "claudeAgent", days_ago = 40, msgs = talk})
	t3_fix_add(r.db, r.kind, {id = "arch", title = "Archived", project = t3_at(r, "site"), provider = "claudeAgent", archived = true, msgs = talk})
	t3_fix_add(r.db, r.kind, {id = "empty", title = "Never used", project = t3_at(r, "site"), provider = "claudeAgent"})
}

@(test)
test_t3_chats_come_over :: proc(t: ^testing.T) {
	for kind in T3_Kind {
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-over", kind)
		defer t3_rig_end(r)
		fill(r)
		if kind == .V2 {
			t3_fix_add(r.db, kind, {id = "pin", title = "Pinned", project = t3_at(r, "site"), provider = "claudeAgent", days_ago = 40, pinned = true, msgs = {"u:Keep this"}})
			t3_fix_add(r.db, kind, {id = "settled", title = "Settled", project = t3_at(r, "site"), provider = "claudeAgent", settled = true, msgs = {"u:Ship it", "a:Shipped."}})
			t3_fix_add(r.db, kind, {id = "sub", title = "A subagent", project = t3_at(r, "site"), provider = "claudeAgent", subagent = true, msgs = {"u:Read the docs"}})
		}
		append(&r.d.state.threads, Store_Thread{id = strings.clone("t-mine"), title = strings.clone("Mine"), group_idx = -1})
		testing.expect(t, t3_rig_import(r), "the import runs to its end")

		testing.expect_value(t, r.d.state.threads[0].id, "t-mine") // what was here stays first
		testing.expect_value(t, len(r.d.state.threads), kind == .V2 ? 5 : 4)
		th := t3_rig_thread(r, "open")
		testing.expect(t, th != nil)
		if th == nil do continue
		testing.expect_value(t, th.title, "Rate limits")
		testing.expect_value(t, th.claude_sid, T3_SID)
		testing.expect_value(t, th.cwd, t3_at(r, "api"))
		testing.expect_value(t, r.d.state.groups[th.group_idx].path, t3_at(r, "api"))
		testing.expect_value(t, th.perm_mode, Perm_Mode.Unset)
		testing.expect_value(t, len(th.messages), 2)
		testing.expect_value(t, th.messages[0].text, "Add rate limiting")
		testing.expect_value(t, th.messages[1].text, "Looking at the router.\n\nDone: 100 a minute.")

		wt := t3_rig_thread(r, "wt")
		testing.expect(t, wt != nil)
		if wt == nil do continue
		testing.expect_value(t, wt.cwd, t3_at(r, "api-wt"))
		testing.expect_value(t, wt.group_idx, th.group_idx)
		testing.expect_value(t, wt.perm_mode, Perm_Mode.Ask)
		testing.expect_value(t, model_spec_by_id(wt.model_id).provider, Agent_Provider.Codex)
		testing.expect_value(t, wt.codex_sid, "") // that session is not on this disk: its words go on

		gone := t3_rig_thread(r, "gone")
		testing.expect(t, gone != nil)
		if gone != nil {
			testing.expect_value(t, gone.cwd, t3_at(r, "api"))
			testing.expect_value(t, gone.claude_sid, "")
			testing.expect(t, strings.contains(build_effective_prompt(gone, .Claude, "Go on", context.temp_allocator), "100 a minute"), "a new session is told what was said")
		}

		for id in ([]string{"old", "arch"}) {
			h := t3_rig_history(r, id)
			testing.expect(t, t3_rig_thread(r, id) == nil && h.closed, id)
			testing.expect_value(t, history_action_for(&h, false), Hist_Action.Reopen)
		}
		testing.expect(t, diri_now_unix() - t3_rig_history(r, "old").ts > 39 * 86_400, "⌘Y dates it by when it was used")
		testing.expect(t, t3_rig_thread(r, "empty") == nil && len(t3_rig_history(r, "empty").key) == 0)
		if kind == .V2 {
			testing.expect(t, t3_rig_thread(r, "pin") != nil && t3_rig_thread(r, "pin").pinned)
			testing.expect(t, t3_rig_history(r, "settled").closed)
			testing.expect(t, t3_rig_thread(r, "sub") == nil && len(t3_rig_history(r, "sub").key) == 0)
		}

		// ⌘⇧T is for what was closed in Diri.
		testing.expect(t, !journal_daemon_restore_closed(&r.d))
		daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"journal_reopen","thread_id":"%s"}}`, t3_tid("arch")))
		re := t3_rig_thread(r, "arch")
		testing.expect(t, re != nil && len(re.messages) == 2 && re.from_id == "arch", "⌘Y opens it with its messages")
	}
}

@(test)
test_t3_import_again_adds_only_what_is_new :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-again")
	defer t3_rig_end(r)
	fill(r)
	t3_rig_import(r)
	n, groups := len(r.d.state.threads), len(r.d.state.groups)
	daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"delete_thread","thread_id":"%s"}}`, t3_tid("wt")))
	daemon_save_state(&r.d)

	// Another day: Diri starts again, and T3 Code has one more chat.
	t3_rig_drop_daemon(r)
	t3_rig_daemon(r, load = true)
	t3_fix_add(r.db, r.kind, {id = "new", title = "New one", project = t3_at(r, "site"), provider = "claudeAgent", msgs = {"u:Hello"}})
	t3_rig_import(r)
	testing.expect_value(t, len(r.d.state.threads), n) // one closed, one new
	testing.expect_value(t, len(r.d.state.groups), groups)
	testing.expect(t, t3_rig_thread(r, "wt") == nil, "closed here stays closed")
	testing.expect(t, t3_rig_thread(r, "new") != nil)
	th := t3_rig_thread(r, "open")
	testing.expect(t, th != nil && th.from_id == "open" && th.from_at > 0, "state.json keeps where it came from")

	// A chat Diri already had, from ⌘Y or its own terminal, is not brought a second time.
	append(&r.d.state.threads, Store_Thread{id = strings.clone("t-known"), claude_sid = strings.clone(T3_SID2), group_idx = -1})
	t3_fix_add(r.db, r.kind, {id = "twin", title = "Twin", project = t3_at(r, "site"), provider = "claudeAgent", sid = T3_SID2, msgs = {"u:Hello"}})
	t3_rig_import(r)
	testing.expect(t, t3_rig_thread(r, "twin") == nil)

	// One that was settled goes on in T3 Code: it opens here.
	_ = sq_exec(r.db, fmt.tprintf("UPDATE orchestration_v2_projection_threads SET archived_at=NULL, updated_at='%s' WHERE thread_id='arch'", t3_fix_iso(diri_now_unix())))
	t3_rig_import(r)
	testing.expect(t, t3_rig_thread(r, "arch") != nil)
}

@(test)
test_t3_import_taken_back :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-off")
	defer t3_rig_end(r)
	fill(r)
	t3_rig_import(r)
	t3_turn_starts(&r.d, t3_rig_thread(r, "open")) // written in here
	daemon_handle_client_line(&r.d, -1, `{"op":"t3_import","on":false}`)
	testing.expect_value(t, len(r.d.state.threads), 1)
	testing.expect(t, t3_rig_thread(r, "open") != nil, "a chat used here stays")
	testing.expect_value(t, len(t3_rig_history(r, "old").key), 0)
	testing.expect_value(t, len(t3_rig_history(r, "arch").key), 0)

	t3_rig_import(r)
	testing.expect(t, t3_rig_thread(r, "wt") != nil && t3_rig_thread(r, "gone") != nil, "brought again")
	testing.expect(t, t3_rig_history(r, "old").closed)
	testing.expect_value(t, t3_rig_thread(r, "open").from_at, -1)
}

// T3 Code closed, open, and killed with work still in its log.
@(test)
test_t3_reads_beside_t3_code :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-open")
	defer t3_rig_end(r)
	fill(r)
	dir := t3_dir(r.home)
	path, _ := t3_db_path(dir)
	count :: proc(dir, scratch: string) -> int {
		db, ok := t3_open(dir, scratch)
		if !ok do return -1
		defer t3_close(&db)
		return len(t3_rows(&db, allocator = context.temp_allocator))
	}
	testing.expect_value(t, count(dir, ""), 6) // open

	// Killed: its log is there, the shared memory is not.
	crashed := fmt.tprintf("%s/crashed", r.home)
	wl_mkdir_all(fmt.tprintf("%s/userdata", crashed))
	to := fmt.tprintf("%s/userdata/statev2.sqlite", crashed)
	testing.expect(t, os.copy_file(to, path) == nil && os.copy_file(fmt.tprintf("%s-wal", to), fmt.tprintf("%s-wal", path)) == nil)
	os.set_env("HOME", crashed)
	testing.expect_value(t, count(crashed, r.home), 6)
	testing.expect(t, !os.exists(fmt.tprintf("%s/t3-copy.sqlite", r.home)), "the copy is deleted")
	os.set_env("HOME", r.home)

	// Closed: the log goes into the file.
	t3_fix_close(r.db, r.home)
	r.db = nil
	before, _ := os.stat(path, context.temp_allocator)
	testing.expect_value(t, count(dir, ""), 6)
	after, _ := os.stat(path, context.temp_allocator)
	testing.expect_value(t, after.modification_time._nsec, before.modification_time._nsec)
	testing.expect(t, !os.exists(fmt.tprintf("%s-wal", path)) && !os.exists(fmt.tprintf("%s-shm", path)), "nothing is left beside it")
	testing.expect_value(t, count(fmt.tprintf("%s/nothing", r.home), ""), -1)
}

// Chats a T3 Code from before 0.1.0 made: listed in the new tables, their messages still in the old ones.
@(test)
test_t3_old_messages_in_a_new_database :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-old-new")
	defer t3_rig_end(r)
	t3_fix_add(r.db, .V2, {id = "both", title = "From before", project = t3_at(r, "api"), provider = "claudeAgent"})
	t3_fix_say(r.db, .V1, "both", 1, diri_now_unix() - 900, "u:From the old tables")
	t3_fix_add(r.db, .V2, {id = "undone", title = "Undone", project = t3_at(r, "api"), provider = "claudeAgent", msgs = {"u:Kept"}})
	t3_fix_say(r.db, .V2, "undone", 7, diri_now_unix(), "u:Rolled back", run = "r-x")
	_ = sq_exec(r.db, "INSERT INTO orchestration_v2_projection_runs VALUES('r-x','undone','rolled_back')")
	t3_rig_import(r)
	th := t3_rig_thread(r, "both")
	testing.expect(t, th != nil && len(th.messages) == 1 && th.messages[0].text == "From the old tables")
	th = t3_rig_thread(r, "undone")
	testing.expect(t, th != nil && len(th.messages) == 1 && th.messages[0].text == "Kept")
}

@(test)
test_t3_chat_follows_t3_code :: proc(t: ^testing.T) {
	for kind in T3_Kind {
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-follow", kind)
		defer t3_rig_end(r)
		fill(r)
		t3_rig_import(r)
		spec := model_spec_by_id("claude-opus-5-5")
		table := kind == .V2 ? "orchestration_v2_projection_threads" : "projection_threads"
		say :: proc(r: ^T3_Rig, table: string, n: int, msg: string) {
			t3_fix_say(r.db, r.kind, "open", n, diri_now_unix() + i64(n), msg)
			_ = sq_exec(r.db, fmt.tprintf("UPDATE %s SET updated_at='%s' WHERE thread_id='open'", table, t3_fix_iso(diri_now_unix() + i64(n))))
		}

		// A turn begins in T3 Code.
		t3_rig_running(r, true)
		t3_rig_run(r, "open", "running")
		t3_rig_look(r)
		th := t3_rig_thread(r, "open")
		testing.expect(t, th.elsewhere, "its agent is at work in T3 Code")
		testing.expect_value(t, thread_turn(th), Turn_State.Working)
		testing.expect(t, gemini_banner(th, Rect{100, 700, 600, 48}, 0, .EN).card.w > 0, "the chat says so")
		testing.expect_value(t, live_choose(&r.d, th, spec, "", true), Send_Choice.Queue)
		testing.expect(t, !t3_rig_thread(r, "wt").elsewhere)

		// It ends: what was said there is here.
		say(r, table, 10, "u:And per user?")
		say(r, table, 11, "a:Per user too.")
		t3_rig_run(r, "open", kind == .V2 ? "completed" : "ready")
		t3_rig_look(r)
		th = t3_rig_thread(r, "open")
		testing.expect(t, !th.elsewhere)
		testing.expect_value(t, len(th.messages), 4)
		testing.expect_value(t, th.messages[3].text, "Per user too.")
		testing.expect_value(t, th.claude_sid, T3_SID)
		testing.expect(t, live_choose(&r.d, th, spec, "", false) != .Queue)

		// T3 Code died in the middle of a turn: nothing runs, whatever its file says.
		t3_rig_run(r, "open", "running")
		t3_rig_running(r, false)
		testing.expect(t, !t3_has_it(&r.d, th))

		// Written in here: T3 Code's later turns stay there, and a turn there still holds one here.
		t3_turn_starts(&r.d, th)
		say(r, table, 20, "u:Only in T3 Code")
		t3_rig_look(r)
		testing.expect_value(t, len(t3_rig_thread(r, "open").messages), 4)
		t3_rig_running(r, true)
		testing.expect(t, t3_has_it(&r.d, t3_rig_thread(r, "open")))
	}
}

@(test)
test_t3_code_open_or_not :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-pid")
	defer t3_rig_end(r)
	dir := t3_dir(r.home)
	note := fmt.tprintf("%s/userdata/server-runtime.json", dir)
	testing.expect(t, !t3_is_open(dir))
	t3_rig_running(r, true)
	testing.expect(t, t3_is_open(dir))
	when ODIN_OS != .Windows {
		_ = os.write_entire_file(note, transmute([]u8)fmt.tprintf(`{{"pid":%d,"startedAt":"2020-01-01T00:00:00.123Z"}}`, os.get_pid()))
		testing.expect(t, !t3_is_open(dir), "the pid went to another program")
	}
	_ = os.write_entire_file(note, transmute([]u8)string(`{"pid":0}`))
	testing.expect(t, !t3_is_open(dir))
	testing.expect_value(t, t3_unix("2026-12-23T10:00:00.250Z"), t3_unix("2026-12-23T10:00:00Z"))
	testing.expect_value(t, t3_unix("1970-01-02T00:00:00.000Z"), 86_400)
}

@(test)
test_t3_sidebar_cap :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-cap")
	defer t3_rig_end(r)
	_ = sq_exec(r.db, "BEGIN")
	for i in 0 ..< T3_MAX_OPEN + 20 do t3_fix_add(r.db, r.kind, {id = fmt.tprintf("c%03d", i), title = "One of many", project = t3_at(r, "api"), provider = "claudeAgent", days_ago = i / 20, msgs = {"u:Hello", "a:Hi."}})
	_ = sq_exec(r.db, "COMMIT")
	worst: time.Duration
	daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"t3_import","on":true,"dir":"%s/.t3","home":"%s"}}`, r.home, r.home))
	for r.d.t3.job != nil {
		t0 := time.tick_now()
		t3_tick(&r.d)
		worst = max(worst, time.tick_since(t0))
	}
	testing.expect_value(t, len(r.d.state.threads), T3_MAX_OPEN)
	testing.expect(t, t3_rig_history(r, "c119").closed && t3_rig_thread(r, "c000") != nil, "the newest are in the sidebar")
	testing.expectf(t, worst < 400 * time.Millisecond, "one turn of the daemon's loop took %v", worst)
}

@(test)
test_t3_long_turns :: proc(t: ^testing.T) {
	for kind in T3_Kind {
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-long", kind)
		defer t3_rig_end(r)
		pad := strings.repeat("x", 16 * 1024 - 1, context.temp_allocator)
		ask := fmt.tprintf("  %s🚀\n", pad)
		part := fmt.tprintf("%se\u0301", pad)
		tail := fmt.tprintf("    if ok:\n        %s👍🏽\n", pad)
		reply := fmt.tprintf("%s\n\n%s", part, tail)
		for id in ([]string{"chat", "closed"}) {
			t3_fix_add(r.db, kind, {id = id, title = "Review", project = t3_at(r, "api"), archived = id == "closed",
				msgs = {fmt.tprintf("u:%s", ask), fmt.tprintf("a:%s", part), fmt.tprintf("a:%s", tail)}})
		}
		testing.expect(t, t3_rig_import(r))
		daemon_save_state(&r.d)
		t3_rig_drop_daemon(r)
		t3_rig_daemon(r, load = true)
		journal_daemon_reopen(&r.d, t3_tid("closed"))
		for id in ([]string{"chat", "closed"}) {
			th := t3_rig_thread(r, id)
			testing.expect(t, th != nil && len(th.messages) == 2, id)
			if th == nil || len(th.messages) != 2 do continue
			testing.expect(t, th.messages[0].from_user && th.messages[0].text == ask, "complete question after reload")
			testing.expect(t, !th.messages[1].from_user && th.messages[1].text == reply, "all parts, indentation and modifiers")
		}
	}
}

@(test)
test_t3_repair_old_previews :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-repair")
	defer t3_rig_end(r)
	prefix := strings.repeat("z", 16 * 1024 - 3, context.temp_allocator)
	full := fmt.tprintf("%s👍🏽 and the rest", prefix)
	for id in ([]string{"following", "local", "edit", "queued"}) {
		t3_fix_add(r.db, r.kind, {id = id, title = "Preview", project = t3_at(r, "api"), msgs = {"u:Review", fmt.tprintf("a:%s", full)}})
	}
	testing.expect(t, t3_rig_import(r))
	for &th in r.d.state.threads {
		m := &th.messages[1]
		delete(m.text)
		m.text = strings.clone(prefix)
	}
	t3_turn_starts(&r.d, t3_rig_thread(r, "local"))
	append(&t3_rig_thread(r, "queued").queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("Wait")})
	edited := &t3_rig_thread(r, "edit").messages[0]
	delete(edited.text)
	edited.text = strings.clone("Edited")
	testing.expect(t, t3_rig_import(r))
	testing.expect(t, t3_rig_thread(r, "following").messages[1].text == full, "same source timestamp, missing tail recovered")
	for id in ([]string{"local", "edit", "queued"}) do testing.expect(t, t3_rig_thread(r, id).messages[1].text == prefix, id)
	testing.expect(t, t3_rig_thread(r, "edit").messages[0].text == "Edited")
}

@(test)
test_t3_chat_budget :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-budget")
	defer t3_rig_end(r)
	db := T3_Db{db = r.db, kind = r.kind}
	read :: proc(db: ^T3_Db, id: string, lines: []string) -> []Imported_Msg {
		for line, i in lines do t3_fix_say(db.db, db.kind, id, i, 1000 + i64(i), line)
		return t3_messages(db, id, context.temp_allocator)[:]
	}
	// The question and two newlines between the parts also count.
	big := strings.repeat("x", T3_MAX_BYTES - 4, context.temp_allocator)
	long := fmt.tprintf("a:%s", big)
	fit := read(&db, "exact", {"u:Old", "a:Old", "u:Q", long, "a:Z"})
	testing.expect(t, len(fit) == 2 && fit[0].text == "Q" && fit[1].text == fmt.tprintf("%s\n\nZ", big))
	over := read(&db, "over", {"u:Q", long, "a:👍🏽"})
	testing.expect(t, len(over) == 2 && over[0].text == "Q" && over[1].text == T3_OMITTED)
	recent := read(&db, "recent", {"u:Old", long, "u:New", "a:Reply"})
	testing.expect(t, len(recent) == 2 && recent[0].text == "New" && recent[1].text == "Reply")
	large_ask := read(&db, "large", {fmt.tprintf("u:%s and more", big), "a:Reply"})
	testing.expect(t, len(large_ask) == 2 && large_ask[0].text == T3_OMITTED && large_ask[1].text == "Reply")
	only := read(&db, "assistant-only", {long, "a:Will not fit"})
	testing.expect(t, len(only) == 1 && !only[0].from_user && only[0].text == T3_OMITTED)
	exact_only := read(&db, "assistant-fits", {long, "a:ok"})
	testing.expect(t, len(exact_only) == 1 && !exact_only[0].from_user && len(exact_only[0].text) == T3_MAX_BYTES)
	first := read(&db, "first", {"a:Hello", "u:1", "u:2"})
	testing.expect(t, len(first) == 3 && first[0].text == "Hello" && first[1].text == "1" && first[2].text == "2")
	for i in 0 ..< T3_MAX_MSGS + 2 do t3_fix_say(r.db, r.kind, "many", i, 1000 + i64(i), fmt.tprintf("u:%d", i))
	many := t3_messages(&db, "many", context.temp_allocator)
	testing.expect(t, len(many) == T3_MAX_MSGS && many[0].text == "2")
}

@(test)
test_t3_repair_multipart_preview :: proc(t: ^testing.T) {
	for kind in T3_Kind {
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-parts", kind)
		defer t3_rig_end(r)
		pad := strings.repeat("x", 16 * 1024, context.temp_allocator)
		tail := fmt.tprintf("    %s\n    return value\n", pad)
		for id in ([]string{"same", "edited"}) {
			t3_fix_add(r.db, kind, {id = id, title = "Review", project = t3_at(r, "api"),
				msgs = {"u:Review", "a:Here is the fix.\n", fmt.tprintf("a:%s", tail)}})
		}
		testing.expect(t, t3_rig_import(r))
		// The old importer trimmed each row before joining and clipping.
		prefix := clip_utf8(fmt.tprintf("Here is the fix.\n\n%s\n    return value", pad), 16 * 1024)
		edited := fmt.tprintf("X%s", prefix[1:])
		for id in ([]string{"same", "edited"}) {
			m := &t3_rig_thread(r, id).messages[1]
			delete(m.text)
			m.text = strings.clone(id == "same" ? prefix : edited)
		}
		testing.expect(t, t3_rig_import(r))
		testing.expect(t, t3_rig_thread(r, "same").messages[1].text == fmt.tprintf("Here is the fix.\n\n\n%s", tail), "restore the original indentation and tail")
		testing.expect(t, t3_rig_thread(r, "edited").messages[1].text == edited, "keep a locally edited preview")
	}
}

// A failing query is not an empty V2 conversation. V1 can contain an old
// snapshot of the same chat and SQLite can return rows before an error.
@(test)
test_t3_read_failure_does_not_replace_a_chat :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-read-error", .V2)
	defer t3_rig_end(r)
	for id in ([]string{"fallback", "no-backup", "partial"}) {
		t3_fix_add(r.db, .V2, {id = id, title = "Review", project = t3_at(r, "api"), msgs = {"u:Review", "a:Current"}})
	}
	t3_fix_say(r.db, .V1, "fallback", 0, 1700000000, "u:Obsolete")
	if !testing.expect(t, t3_rig_import(r)) do return
	for id in ([]string{"fallback", "no-backup", "partial"}) {
		th := t3_rig_thread(r, id)
		if !testing.expect(t, th != nil && len(th.messages) == 2 && th.messages[1].text == "Current") do return
	}
	before := t3_rig_thread(r, "fallback").from_at
	after := before + 120
	// An index allows SQLite to stream the newest complete turn before
	// evaluating the older, malformed row.
	testing.expect(t, sq_exec(r.db, "CREATE INDEX by_chat ON orchestration_v2_projection_messages(thread_id, created_at DESC, message_id DESC)"))
	t3_fix_say(r.db, .V2, "partial", 2, after - 1, "u:Why?")
	t3_fix_say(r.db, .V2, "partial", 3, after, "a:Second")
	testing.expect(t, sq_exec(r.db, "UPDATE orchestration_v2_projection_messages SET payload_json='{' WHERE message_id LIKE '%-001'"))
	testing.expect(t, sq_exec(r.db, fmt.tprintf("UPDATE orchestration_v2_projection_threads SET updated_at='%s'", t3_fix_iso(after))))
	t3_rig_look(r)
	for id in ([]string{"fallback", "no-backup", "partial"}) {
		th := t3_rig_thread(r, id)
		testing.expectf(t, len(th.messages) == 2 && th.messages[1].text == "Current", "%s lost its intact conversation", id)
		testing.expectf(t, th.from_at < after, "%s committed the unread revision", id)
	}
	// The source can be repaired without changing the thread timestamp.
	testing.expect(t, sq_exec(r.db, "UPDATE orchestration_v2_projection_messages SET payload_json=json_object('text','Recovered') WHERE message_id LIKE '%-001'"))
	t3_rig_look(r)
	for id in ([]string{"fallback", "no-backup", "partial"}) {
		th := t3_rig_thread(r, id)
		testing.expectf(t, th.from_at == after && len(th.messages) >= 2 && th.messages[1].text == "Recovered", "%s could not retry the same revision", id)
		if id == "partial" do testing.expect(t, len(th.messages) == 4 && th.messages[3].text == "Second")
	}
}

@(test)
test_t3_first_import_skips_failed_reads :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-first-error", .V2)
	defer t3_rig_end(r)
	for id in ([]string{"broken", "healthy"}) {
		t3_fix_add(r.db, .V2, {id = id, title = "Review", project = t3_at(r, "api"), msgs = {"u:Review", "a:Current"}})
	}
	t3_fix_say(r.db, .V1, "broken", 0, 1700000000, "u:Obsolete")
	testing.expect(t, sq_exec(r.db, "UPDATE orchestration_v2_projection_messages SET payload_json='{' WHERE thread_id='broken'"))
	testing.expect(t, t3_rig_import(r))
	testing.expect(t, t3_rig_thread(r, "healthy") != nil)
	testing.expect(t, t3_rig_thread(r, "broken") == nil, "a failed modern read must not import a stale legacy chat")
	testing.expect(t, sq_exec(r.db, "UPDATE orchestration_v2_projection_messages SET payload_json=json_object('text','Restored') WHERE thread_id='broken'"))
	testing.expect(t, t3_rig_import(r))
	th := t3_rig_thread(r, "broken")
	testing.expect(t, th != nil && len(th.messages) == 2 && th.messages[1].text == "Restored", "retry after a repair")
}

@(test)
test_t3_legacy_fallback_only_for_unmigrated_chats :: proc(t: ^testing.T) {
	r := new(T3_Rig)
	defer free(r)
	defer free_all(context.temp_allocator)
	t3_rig_begin(r, "t3-legacy-rows", .V2)
	defer t3_rig_end(r)
	db := T3_Db{db = r.db, kind = r.kind}
	for id in ([]string{"old", "rolled_back", "queued"}) {
		t3_fix_say(r.db, .V1, id, 0, 1000, "u:Legacy")
		if id == "old" do continue
		t3_fix_say(r.db, .V2, id, 0, 1001, "u:Legacy", run = id)
		testing.expect(t, sq_exec(r.db, fmt.tprintf("INSERT INTO orchestration_v2_projection_runs VALUES('%s','%s','%s')", id, id, id)))
		msgs := t3_messages(&db, id, context.temp_allocator)
		testing.expectf(t, len(msgs) == 0, "V1 brought back a %s message", id)
	}
	msgs := t3_messages(&db, "old", context.temp_allocator)
	testing.expect(t, len(msgs) == 1 && msgs[0].text == "Legacy")
	// Some old databases have no V2 messages table at all.
	testing.expect(t, sq_exec(r.db, "DROP TABLE orchestration_v2_projection_messages"))
	old := t3_messages(&db, "old", context.temp_allocator)
	testing.expect(t, len(old) == 1 && old[0].text == "Legacy", "still read a legacy-only database")
}
