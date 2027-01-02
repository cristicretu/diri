package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
tr_test_dir :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-turn-resume-%s-%d-%d", strings.trim_right(base, "/"), name, os.get_pid(), time.now()._nsec)
	_ = os.make_directory_all(dir)
	return strings.clone(dir)
}

@(private = "file")
tr_test_make_daemon :: proc(dir: string) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	d.state_path = strings.clone(fmt.tprintf("%s/state.json", dir))
	store_state_init(&d.state)
	events_engine_init(&d.events)
	d.events.disable_spawn_in_tests = true
	return d
}

@(private = "file")
tr_test_free_daemon :: proc(d: ^Daemon) {
	if d == nil do return
	delete(d.state_path)
	events_engine_destroy(&d.events)
	for &j in d.jobs do daemon_job_destroy(&j)
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	store_state_destroy(&d.state)
	turn_resume_daemon_destroy(&d.turn_resume)
	delete(d.clients)
	free(d)
}

@(private = "file")
tr_test_add_thread :: proc(d: ^Daemon, id, sid, prompt: string, model_id := "claude-opus-5-5", archived := false, tainted := false, closed_bg := false) -> int {
	th := Store_Thread{
		id         = strings.clone(id),
		title      = strings.clone(id),
		cwd        = strings.clone("/tmp/work"),
		model_id   = strings.clone(model_id),
		archived   = archived,
		tainted    = tainted,
		closed_bg  = closed_bg,
		updated_at = 1000,
	}
	spec := model_spec_by_id(model_id)
	if len(sid) > 0 do thread_set_provider_sid(&th, spec.provider, sid)
	if len(prompt) > 0 {
		append(&th.messages, Store_Message{
			from_user = true,
			model_id  = strings.clone(model_id),
			text      = strings.clone(prompt),
			jid       = strings.clone(fmt.tprintf("m-%s-1", id)),
		})
		append(&th.messages, Store_Message{
			from_user = false,
			model_id  = strings.clone(model_id),
			text      = strings.clone("Partial progress before interruption."),
			jid       = strings.clone(fmt.tprintf("m-%s-1.a", id)),
		})
	}
	append(&d.state.threads, th)
	return len(d.state.threads) - 1
}

// 1. Journal lifecycle: start -> 0600 persisted (no prompts/secrets), SID update, normal finish removes,
//    explicit Stop removes so completed/stopped turns NEVER auto-resume.
@(test)
test_turn_resume_journal_lifecycle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := tr_test_dir("lifecycle")
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	d := tr_test_make_daemon(dir)
	defer tr_test_free_daemon(d)

	secret_prompt := "SECRET_PROMPT_TOKEN_9981_DO_NOT_LOG"
	tidx := tr_test_add_thread(d, "t-life", "", secret_prompt)
	th := &d.state.threads[tidx]
	spec := model_spec_by_id("claude-opus-5-5")

	// Start turn -> persisted atomically to interrupted_turns.json.
	turn_resume_on_start(d, th, 1, spec, "/tmp/work", now_override = 1_700_000_000)
	jpath := d.turn_resume.journal_path
	testing.expect(t, os.exists(jpath), "journal file created on turn start")

	// Verify 0600 permissions on POSIX.
	when ODIN_OS != .Windows {
		fi, serr := os.stat(jpath, context.temp_allocator)
		testing.expect(t, serr == nil, "stat journal file")
		if serr == nil {
			testing.expect_value(t, fi.mode, os.Permissions{.Read_User, .Write_User})
		}
	}

	// Verify NO prompt text / secret leaked into journal JSON.
	raw, rerr := os.read_entire_file_from_path(jpath, context.temp_allocator)
	testing.expect(t, rerr == nil && len(raw) > 0, "journal readable")
	testing.expect(t, !strings.contains(string(raw), secret_prompt), "journal must never persist prompt text or secrets")

	// Harness emits session/resume ID -> updated atomically on disk.
	thread_set_provider_sid(th, .Claude, "claude-sess-abc123")
	turn_resume_on_sid(d, th, .Claude, "claude-sess-abc123", now_override = 1_700_000_005)
	{
		loaded := make([dynamic]Active_Turn_Entry, 0, 4)
		defer {
			for &e in loaded do active_turn_entry_destroy(&e)
			delete(loaded)
		}
		testing.expect(t, turn_resume_journal_load(jpath, &loaded), "reload journal after sid update")
		testing.expect_value(t, len(loaded), 1)
		if len(loaded) == 1 {
			testing.expect_value(t, loaded[0].thread_id, "t-life")
			testing.expect_value(t, loaded[0].resume_id, "claude-sess-abc123")
			testing.expect_value(t, loaded[0].reason, Turn_Journal_Reason.Running)
			testing.expect_value(t, loaded[0].started_at_unix, i64(1_700_000_000))
			testing.expect_value(t, loaded[0].updated_at_unix, i64(1_700_000_005))
		}
	}

	// Normal completion removes entry immediately so it never auto-resumes.
	turn_resume_on_finish(d, th.id, true)
	{
		loaded := make([dynamic]Active_Turn_Entry, 0, 4)
		defer {
			for &e in loaded do active_turn_entry_destroy(&e)
			delete(loaded)
		}
		_ = turn_resume_journal_load(jpath, &loaded)
		testing.expect_value(t, len(loaded), 0)
	}

	// Start a second turn, then explicit user Stop/Cancel -> removed immediately and never resumes.
	turn_resume_on_start(d, th, 1, spec, "/tmp/work", now_override = 1_700_000_020)
	testing.expect_value(t, len(d.turn_resume.entries), 1)
	turn_resume_on_stop(d, th.id)
	testing.expect_value(t, len(d.turn_resume.entries), 0)
	{
		loaded := make([dynamic]Active_Turn_Entry, 0, 4)
		defer {
			for &e in loaded do active_turn_entry_destroy(&e)
			delete(loaded)
		}
		_ = turn_resume_journal_load(jpath, &loaded)
		testing.expect_value(t, len(loaded), 0)
	}
}

// 2. Planned update drain (.Update) vs unplanned crash/OOM/reboot (.Running left on disk).
@(test)
test_turn_resume_planned_update_vs_unplanned_crash :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := tr_test_dir("update-vs-crash")
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	now := i64(1_700_001_000)

	// Scenario A: Planned update marks live entries `.Update` before exit.
	{
		d1 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d1)
		tidx := tr_test_add_thread(d1, "t-upd", "sid-upd-1", "Finish migrating settings")
		turn_resume_on_start(d1, &d1.state.threads[tidx], 1, model_spec_by_id("claude-opus-5-5"), "/tmp/work", now - 30)
		turn_resume_mark_all_update(d1, now - 5)
		// Also simulate legacy journal leaving JOURNAL_INTERRUPTED on disk.
		d1.state.threads[tidx].last_error = strings.clone(JOURNAL_INTERRUPTED)
		daemon_save_state(d1)
	}
	{
		d2 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d2)
		_ = store_state_open(d2.state_path, &d2.state)
		q, p, live := turn_resume_daemon_boot(d2, now)
		testing.expect_value(t, q, 1)
		testing.expect_value(t, p, 0)
		testing.expect_value(t, live, 0)
		ti := store_find_thread(&d2.state, "t-upd")
		testing.expect(t, ti >= 0, "thread loaded")
		if ti >= 0 {
			testing.expect_value(t, d2.state.threads[ti].turn_resume.status, Turn_Resume_Status.Pending)
			testing.expect_value(t, d2.state.threads[ti].turn_resume.reason, Interrupt_Reason.Update)
			testing.expect_value(t, d2.state.threads[ti].last_error, "")
		}
		testing.expect_value(t, turn_resume_prompt_for(.Update), TURN_RESUME_PROMPT_UPDATE)
	}

	// Scenario B: Unplanned crash/OOM/reboot leaves `.Running` on disk -> reconciles as `.Unexpected`.
	{
		d1 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d1)
		tidx := tr_test_add_thread(d1, "t-oom", "sid-oom-1", "Run full test suite")
		turn_resume_on_start(d1, &d1.state.threads[tidx], 1, model_spec_by_id("claude-opus-5-5"), "/tmp/work", now - 20)
		// No finish, no stop, no mark_all_update -> simulates SIGKILL / OOM / reboot!
		daemon_save_state(d1)
	}
	{
		d2 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d2)
		_ = store_state_open(d2.state_path, &d2.state)
		q, p, live := turn_resume_daemon_boot(d2, now)
		testing.expect_value(t, q, 1)
		testing.expect_value(t, p, 0)
		testing.expect_value(t, live, 0)
		ti := store_find_thread(&d2.state, "t-oom")
		testing.expect(t, ti >= 0, "thread loaded")
		if ti >= 0 {
			testing.expect_value(t, d2.state.threads[ti].turn_resume.status, Turn_Resume_Status.Pending)
			testing.expect_value(t, d2.state.threads[ti].turn_resume.reason, Interrupt_Reason.Unexpected)
		}
		testing.expect_value(t, turn_resume_prompt_for(.Unexpected), TURN_RESUME_PROMPT_UNEXPECTED)
	}
}

// 3. Live-daemon reconciliation: still-running turns are NOT treated as interrupted.
@(test)
test_turn_resume_live_job_not_interrupted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := tr_test_dir("live-job")
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	now := i64(1_700_002_000)
	{
		d1 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d1)
		tidx := tr_test_add_thread(d1, "t-live", "sid-live-1", "Keep building")
		turn_resume_on_start(d1, &d1.state.threads[tidx], 1, model_spec_by_id("claude-opus-5-5"), "/tmp/work", now - 10)
		turn_resume_mark_all_update(d1, now - 2) // e.g. marked before handoff exec
		daemon_save_state(d1)
	}
	{
		d2 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d2)
		_ = store_state_open(d2.state_path, &d2.state)
		// Simulate handoff-adopted live job still running in d2.jobs.
		append(&d2.jobs, Daemon_Job{
			thread_id = strings.clone("t-live"),
			provider  = .Claude,
			model_id  = strings.clone("claude-opus-5-5"),
			pid       = 4242,
			stdout_fd = -1,
			stderr_fd = -1,
		})
		q, p, live := turn_resume_daemon_boot(d2, now)
		testing.expect_value(t, live, 1)
		testing.expect_value(t, q, 0)
		testing.expect_value(t, p, 0)
		ti := store_find_thread(&d2.state, "t-live")
		testing.expect(t, ti >= 0)
		if ti >= 0 {
			testing.expect_value(t, d2.state.threads[ti].turn_resume.status, Turn_Resume_Status.None)
		}
		testing.expect_value(t, len(d2.turn_resume.entries), 1)
		if len(d2.turn_resume.entries) == 1 {
			testing.expect_value(t, d2.turn_resume.entries[0].reason, Turn_Journal_Reason.Running)
		}
	}
}

// 4. Decision matrix + OOM crash-loop guard + manual Resume reset.
@(test)
test_turn_resume_decision_matrix_and_crash_loop :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := i64(1_700_010_000)

	mk_entry :: proc(reason: Turn_Journal_Reason, updated: i64, attempts := 0, last_res: i64 = 0, wait_app := false, wait_ask := false) -> Active_Turn_Entry {
		return Active_Turn_Entry{
			session_id           = "t-1",
			thread_id            = "t-1",
			resume_id            = "sid-1",
			provider             = .Claude,
			model_id             = "claude-opus-5-5",
			started_at_unix      = updated - 10,
			updated_at_unix      = updated,
			reason               = reason,
			resume_attempts      = attempts,
			last_resume_at_unix  = last_res,
			was_waiting_approval = wait_app,
			was_waiting_question = wait_ask,
		}
	}

	th := Store_Thread{id = "t-1", claude_sid = "sid-1", model_id = "claude-opus-5-5"}

	// Eligible .Unexpected -> Auto_Resume
	e1 := mk_entry(.Running, now - 60)
	p1 := turn_resume_decide(&e1, &th, false, true, now)
	testing.expect_value(t, p1.decision, Turn_Resume_Decision.Auto_Resume)
	testing.expect_value(t, p1.reason, Interrupt_Reason.Unexpected)

	// Eligible .Update -> Auto_Resume
	e2 := mk_entry(.Update, now - 15)
	p2 := turn_resume_decide(&e2, &th, false, true, now)
	testing.expect_value(t, p2.decision, Turn_Resume_Decision.Auto_Resume)
	testing.expect_value(t, p2.reason, Interrupt_Reason.Update)

	// Setting OFF -> Pause (.Disabled)
	p3 := turn_resume_decide(&e1, &th, false, false, now)
	testing.expect_value(t, p3.decision, Turn_Resume_Decision.Pause)
	testing.expect_value(t, p3.pause_cause, Turn_Pause_Cause.Disabled)

	// Stale (> 24h) -> Pause (.Stale)
	e_stale := mk_entry(.Running, now - TURN_RESUME_STALE_SECS - 10)
	p4 := turn_resume_decide(&e_stale, &th, false, true, now)
	testing.expect_value(t, p4.decision, Turn_Resume_Decision.Pause)
	testing.expect_value(t, p4.pause_cause, Turn_Pause_Cause.Stale)

	// Archived / tainted / closed_bg -> Skip
	th_arch := th; th_arch.archived = true
	testing.expect_value(t, turn_resume_decide(&e1, &th_arch, false, true, now).decision, Turn_Resume_Decision.Skip)
	th_taint := th; th_taint.tainted = true
	testing.expect_value(t, turn_resume_decide(&e1, &th_taint, false, true, now).decision, Turn_Resume_Decision.Skip)
	th_bg := th; th_bg.closed_bg = true
	testing.expect_value(t, turn_resume_decide(&e1, &th_bg, false, true, now).decision, Turn_Resume_Decision.Skip)

	// Waiting approval / question -> Pause (.Waiting_Input)
	e_wait := mk_entry(.Running, now - 30, wait_app = true)
	p_wait := turn_resume_decide(&e_wait, &th, false, true, now)
	testing.expect_value(t, p_wait.decision, Turn_Resume_Decision.Pause)
	testing.expect_value(t, p_wait.pause_cause, Turn_Pause_Cause.Waiting_Input)

	// Crash-loop guard: 2nd unexpected kill within 10-minute window -> Pause (.Crash_Loop)
	e_loop := mk_entry(.Running, now - 30, attempts = 1, last_res = now - 120)
	p_loop := turn_resume_decide(&e_loop, &th, false, true, now)
	testing.expect_value(t, p_loop.decision, Turn_Resume_Decision.Pause)
	testing.expect_value(t, p_loop.pause_cause, Turn_Pause_Cause.Crash_Loop)

	// Outside 10-minute window -> allowed to auto-resume again
	e_old_loop := mk_entry(.Running, now - 30, attempts = 1, last_res = now - TURN_RESUME_CRASH_LOOP_WINDOW_SECS - 60)
	p_old_loop := turn_resume_decide(&e_old_loop, &th, false, true, now)
	testing.expect_value(t, p_old_loop.decision, Turn_Resume_Decision.Auto_Resume)

	// End-to-end 2-OOM simulation: OOM #1 auto-resumes & persists resume_attempts=1 before launch;
	// OOM #2 within window trips crash-loop guard and pauses with manual Resume!
	dir := tr_test_dir("crash-loop-e2e")
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	{
		d1 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d1)
		ti := tr_test_add_thread(d1, "t-oom-loop", "sid-loop", "Heavy build")
		turn_resume_on_start(d1, &d1.state.threads[ti], 1, model_spec_by_id("claude-opus-5-5"), "/tmp/work", now - 100)
		daemon_save_state(d1)
	}
	// Boot #1 (after OOM #1): auto-resumes once and persists attempts=1 before launch.
	{
		d2 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d2)
		_ = store_state_open(d2.state_path, &d2.state)
		d2.turn_resume.dispatch_hook = proc(d: ^Daemon, tidx: int, reason: Interrupt_Reason, manual: bool) -> bool { return true }
		q, p, _ := turn_resume_daemon_boot(d2, now - 60)
		testing.expect_value(t, q, 1)
		testing.expect_value(t, p, 0)
		dispatched := turn_resume_daemon_tick(d2, now - 60)
		testing.expect_value(t, dispatched, 1)
		ti := store_find_thread(&d2.state, "t-oom-loop")
		testing.expect_value(t, d2.state.threads[ti].turn_resume.status, Turn_Resume_Status.Resumed)
		testing.expect_value(t, d2.state.threads[ti].turn_resume.resume_attempts, 1)
		daemon_save_state(d2)
		// Simulate OOM #2 right after launch (entry still on disk with resume_attempts=1)!
	}
	// Boot #2 (after OOM #2, 60s later): crash-loop guard trips -> Paused!
	{
		d3 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d3)
		_ = store_state_open(d3.state_path, &d3.state)
		dispatched_count := 0
		d3.turn_resume.dispatch_hook = proc(d: ^Daemon, tidx: int, reason: Interrupt_Reason, manual: bool) -> bool { return true }
		q, p, _ := turn_resume_daemon_boot(d3, now)
		testing.expect_value(t, q, 0)
		testing.expect_value(t, p, 1)
		dispatched_count = turn_resume_daemon_tick(d3, now)
		testing.expect_value(t, dispatched_count, 0)
		ti := store_find_thread(&d3.state, "t-oom-loop")
		testing.expect_value(t, d3.state.threads[ti].turn_resume.status, Turn_Resume_Status.Paused)
		testing.expect_value(t, d3.state.threads[ti].turn_resume.pause_cause, Turn_Pause_Cause.Crash_Loop)
		testing.expect_value(t, turn_resume_banner_text(.EN, &d3.state.threads[ti].turn_resume), "Paused after repeated restarts")

		// Manual Resume clears crash-loop guard and launches cleanly.
		testing.expect(t, turn_resume_manual_resume(d3, "t-oom-loop", now + 10), "manual resume succeeds")
		testing.expect_value(t, d3.state.threads[ti].turn_resume.status, Turn_Resume_Status.Resumed)
		testing.expect_value(t, d3.state.threads[ti].turn_resume.resume_attempts, 0)
	}
}

// 5. Bounded concurrency batching: 6 interrupted turns respect TURN_RESUME_MAX_CONCURRENT (3).
@(test)
test_turn_resume_bounded_concurrency :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := tr_test_dir("concurrency")
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	now := i64(1_700_020_000)
	{
		d1 := tr_test_make_daemon(dir)
		defer tr_test_free_daemon(d1)
		for i in 1 ..= 6 {
			tid := fmt.tprintf("t-batch-%d", i)
			sid := fmt.tprintf("sid-batch-%d", i)
			ti := tr_test_add_thread(d1, tid, sid, fmt.tprintf("Task %d", i))
			turn_resume_on_start(d1, &d1.state.threads[ti], 1, model_spec_by_id("claude-opus-5-5"), "/tmp/work", now - i64(70 - i * 10))
		}
		daemon_save_state(d1)
	}

	d2 := tr_test_make_daemon(dir)
	defer tr_test_free_daemon(d2)
	_ = store_state_open(d2.state_path, &d2.state)
	d2.turn_resume.dispatch_hook = proc(d: ^Daemon, tidx: int, reason: Interrupt_Reason, manual: bool) -> bool { return true }

	q, p, live := turn_resume_daemon_boot(d2, now)
	testing.expect_value(t, q, 6)
	testing.expect_value(t, p, 0)
	testing.expect_value(t, live, 0)

	// First tick launches at most TURN_RESUME_MAX_CONCURRENT (3).
	n1 := turn_resume_daemon_tick(d2, now)
	testing.expect_value(t, n1, TURN_RESUME_MAX_CONCURRENT)
	testing.expect_value(t, len(d2.turn_resume.active_resumed), TURN_RESUME_MAX_CONCURRENT)
	testing.expect_value(t, len(d2.turn_resume.pending), 6 - TURN_RESUME_MAX_CONCURRENT)

	// Another tick while 3 are still active launches 0 more.
	testing.expect_value(t, turn_resume_daemon_tick(d2, now + 1), 0)

	// Finishing 1 active turn opens 1 slot -> launches exactly 1 more.
	done_id := strings.clone(d2.turn_resume.active_resumed[0], context.temp_allocator)
	turn_resume_on_finish(d2, done_id, true)
	n2 := turn_resume_daemon_tick(d2, now + 2)
	testing.expect_value(t, n2, 1)
	testing.expect_value(t, len(d2.turn_resume.active_resumed), TURN_RESUME_MAX_CONCURRENT)
	testing.expect_value(t, len(d2.turn_resume.pending), 2)

	// Finish all 3 active -> drains the last 2.
	for len(d2.turn_resume.active_resumed) > 0 {
		id := strings.clone(d2.turn_resume.active_resumed[0], context.temp_allocator)
		turn_resume_on_finish(d2, id, true)
	}
	n3 := turn_resume_daemon_tick(d2, now + 3)
	testing.expect_value(t, n3, 2)
	testing.expect_value(t, len(d2.turn_resume.pending), 0)
}

// 6. Store_Prefs roundtrip, Thread_Turn_Resume JSON roundtrip, Settings toggle, and inline banner hit-testing.
@(test)
test_turn_resume_prefs_and_banner_hits :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// Prefs default ON and roundtrip false/true through JSON.
	s1: Store_State
	store_state_init(&s1)
	defer store_state_destroy(&s1)
	testing.expect(t, s1.prefs.auto_resume_turns, "auto_resume_turns defaults to true")

	s1.prefs.auto_resume_turns = false
	append(&s1.threads, Store_Thread{
		id          = strings.clone("t-rt"),
		model_id    = strings.clone("claude-opus-5-5"),
		turn_resume = Thread_Turn_Resume{
			status          = .Paused,
			reason          = .Unexpected,
			pause_cause     = .Crash_Loop,
			interrupted_at  = 1_700_000_000,
			resume_attempts = 2,
			last_resume_at  = 1_699_999_900,
		},
	})
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &s1, false)
	s2: Store_State
	store_state_init(&s2)
	defer store_state_destroy(&s2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s2), "parse state JSON")
	testing.expect(t, !s2.prefs.auto_resume_turns, "auto_resume_turns=false survives roundtrip")
	testing.expect_value(t, len(s2.threads), 1)
	if len(s2.threads) == 1 {
		tr := s2.threads[0].turn_resume
		testing.expect_value(t, tr.status, Turn_Resume_Status.Paused)
		testing.expect_value(t, tr.reason, Interrupt_Reason.Unexpected)
		testing.expect_value(t, tr.pause_cause, Turn_Pause_Cause.Crash_Loop)
		testing.expect_value(t, tr.resume_attempts, 2)
	}

	// Settings General row checks.
	testing.expect(t, settings_kind_is_switch(.Auto_Resume_Turns), "Auto_Resume_Turns is a switch")
	title, _ := settings_row_label(&g_app, .Auto_Resume_Turns)
	sub := settings_row_subtitle(&g_app, .Auto_Resume_Turns)
	testing.expect_value(t, title, "Resume interrupted sessions")
	testing.expect_value(t, sub, "Continue running chats automatically when Diri reopens after a restart or crash.")

	// Inline banner click hit-testing (Resume & Dismiss).
	saved_has := g_app.client.has_state
	saved_threads := g_app.client.state.threads
	saved_overlay := g_app.beh.overlay_count
	defer {
		g_app.client.has_state = saved_has
		g_app.client.state.threads = saved_threads
		g_app.beh.overlay_count = saved_overlay
		turn_resume_frame_begin()
	}

	th_list := make([dynamic]Store_Thread, 0, 1, context.temp_allocator)
	append(&th_list, Store_Thread{
		id          = "t-hit",
		model_id    = "claude-opus-5-5",
		turn_resume = Thread_Turn_Resume{
			status      = .Paused,
			reason      = .Unexpected,
			pause_cause = .Crash_Loop,
		},
	})
	g_app.client.has_state = true
	g_app.client.state.threads = th_list
	g_app.beh.overlay_count = 0

	quads := make([]Quad, 256, context.temp_allocator)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	theme := theme_build(.Neutral, true, false)
	vp := Rect{0, 0, 760, 400}

	turn_resume_frame_begin()
	bh := turn_resume_draw_banner(&dl, &g_app, &g_app.client.state.threads[0], 44, 120, 672, vp, &theme, -100, -100, false)
	testing.expect(t, bh > 0, "paused banner draws with non-zero height")

	res_r, ok_res := turn_resume_hit(.Resume)
	dis_r, ok_dis := turn_resume_hit(.Dismiss)
	testing.expect(t, ok_res && res_r.w > 0 && res_r.h > 0, "Resume button hit rect registered")
	testing.expect(t, ok_dis && dis_r.w > 0 && dis_r.h > 0, "Dismiss button hit rect registered")

	// Click Resume -> transitions local state to .Resumed.
	testing.expect(t, turn_resume_mouse_down(&g_app, res_r.x + res_r.w * 0.5, res_r.y + res_r.h * 0.5), "clicking Resume handled")
	testing.expect_value(t, g_app.client.state.threads[0].turn_resume.status, Turn_Resume_Status.Resumed)

	// Picked up again: the working line's own words, no notice.
	th0 := &g_app.client.state.threads[0]
	th0.running = true
	dl.count = 0
	turn_resume_frame_begin()
	testing.expect_value(t, turn_resume_draw_banner(&dl, &g_app, th0, 44, 120, 672, vp, &theme, -100, -100, false), 0)
	testing.expect_value(t, turn_resume_head_words(.EN, th0), "resumed after restart")

	// Dismiss, on the paused one only.
	th0.running = false
	th0.turn_resume.status = .Paused
	turn_resume_frame_begin()
	_ = turn_resume_draw_banner(&dl, &g_app, th0, 44, 120, 672, vp, &theme, -100, -100, false)
	x_r, ok_x := turn_resume_hit(.Dismiss)
	testing.expect(t, ok_x && turn_resume_mouse_down(&g_app, x_r.x + x_r.w * 0.5, x_r.y + x_r.h * 0.5), "clicking Dismiss handled")
	testing.expect(t, th0.turn_resume.dismissed && !turn_resume_banner_shown(th0), "dismissed notice is hidden")

	// In every language and at any width the buttons stay inside, off each other, and leave room for words.
	th0.turn_resume = {status = .Paused, reason = .Update}
	defer g_app.locale = .EN
	for loc in Locale {
		g_app.locale = loc
		for w := f32(220); w <= 700; w += 40 {
			l := turn_resume_banner_layout(&g_app, th0, w)
			at := w + TP_OUT
			testing.expect(t, l.btn_n > 0 && l.btns[0].act == .Resume)
			for b in l.btns[:l.btn_n] { // from the right
				testing.expectf(t, b.r.x >= 60 && b.r.x + b.r.w < at, "%v %v at %.0f: %v", loc, b.act, w, b.r)
				at = b.r.x
			}
		}
	}
}

// 7. Pre-SID interruption: re-dispatches original user prompt without duplicating the user bubble.
@(test)
test_turn_resume_pre_sid_no_duplicate_bubble :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := tr_test_dir("pre-sid")
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	d := tr_test_make_daemon(dir)
	defer tr_test_free_daemon(d)

	// Thread died on first turn before receiving any provider session ID, leaving an empty assistant placeholder.
	th := Store_Thread{
		id       = strings.clone("t-presid"),
		cwd      = strings.clone(dir),
		model_id = strings.clone("claude-opus-5-5"),
	}
	append(&th.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-5-5"),
		text      = strings.clone("Explain the daemon handoff protocol"),
		jid       = strings.clone("m-presid-1"),
	})
	append(&th.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-opus-5-5"),
		text      = strings.clone(""),
		jid       = strings.clone("m-presid-1.a"),
	})
	append(&d.state.threads, th)

	// Point Claude binary to `/usr/bin/true` so dispatch runs through the real daemon_submit/daemon_append_turn path safely.
	prev_bin := g_ask_agent_bin_override[.Claude]
	g_ask_agent_bin_override[.Claude] = "/usr/bin/true"
	defer g_ask_agent_bin_override[.Claude] = prev_bin

	ok := turn_resume_dispatch(d, 0, .Unexpected, false)
	testing.expect(t, ok, "pre-SID dispatch succeeds")
	// Count user bubbles: must still be exactly 1 (never duplicated!).
	user_count := 0
	for &m in d.state.threads[0].messages {
		if m.from_user do user_count += 1
	}
	testing.expect_value(t, user_count, 1)
	testing.expect_value(t, len(d.state.threads[0].messages), 2)
	testing.expect_value(t, d.state.threads[0].messages[0].jid, "m-presid-1")
	testing.expect_value(t, d.state.threads[0].messages[0].text, "Explain the daemon handoff protocol")
}

// 2x Retina headless Metal screenshots for visual PR verification:
//   odin test src -o:minimal -minimum-os-version:14.0 -define:TURN_RESUME_PNG_OUT=/tmp/diri-turn-resume-shots \
//     -define:ODIN_TEST_NAMES=diri.test_turn_resume_png \
//     "-extra-linker-flags:-framework Cocoa -framework CoreAudio -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO -lsqlite3"
TURN_RESUME_PNG_OUT :: #config(TURN_RESUME_PNG_OUT, "")

@(test)
test_turn_resume_png :: proc(t: ^testing.T) {
	when TURN_RESUME_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-turn-resume-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_dark := g_app.dark_mode
	saved_auto := g_app.auto_resume_turns
	saved_tab := g_app.settings_tab
	saved_sub := g_set_gen.sub
	defer {
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		g_app.dark_mode = saved_dark
		g_app.auto_resume_turns = saved_auto
		g_app.settings_tab = saved_tab
		g_set_gen.sub = saved_sub
		field_clear(&g_app.composer_field)
		turn_resume_frame_begin()
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(TURN_RESUME_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.active_agent = -1
	g_app.locale = .EN
	field_clear(&g_app.composer_field)
	g_composer_footer = {}

	render_chat :: proc(t: ^testing.T, w, h: f32, dark: bool, live: ^Store_Thread, hover_act: Turn_Resume_Act, path: string) {
		spec := model_spec_by_id("claude-opus-5-5")
		sm := size_metrics(.Default)
		col_x := f32(44.0)
		col_w := w - col_x * 2.0
		ch := composer_desired_height(&g_app.composer_field, col_w, false)
		comp_r := Rect{col_x, h - 22.0 - ch, col_w, ch}
		vp := Rect{0, 0, w, comp_r.y - 12.0}

		draw_pass :: proc(w, h: f32, dark: bool, live: ^Store_Thread, spec: Model_Spec, sm: Size_Metrics, col_x, col_w: f32, comp_r, vp: Rect, mx, my: f32) -> (dl: Draw_List, bg: Color) {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl = Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			bg = th.surfaces[1]
			bg[3] = 1
			draw_rect(&dl, Rect{0, 0, w, h}, bg, 0)
			turn_resume_frame_begin()

			cy := f32(28.0)
			for &m, mi in live.messages {
				if m.from_user {
					max_bw := user_bubble_max_w(col_w)
					_, bh, lh, used_w := chat_user_block_h(&m, col_w, sm.body_pt)
					bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
					br := Rect{col_x + col_w - bw, cy, bw, bh}
					draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
					u_wrap := max(60.0, max_bw - 28.0)
					u_fold := user_fold(m.text, u_wrap, sm.body_pt, lh, false, m.fold)
					user_bubble_draw_content(&dl, br, m.text, m.text, nil, 0, br.x + text_dx, br.y + 9.0, u_wrap, sm.body_pt, lh, u_fold, &th, nil, nil, -1, -1e6, -1e6)
					cy += bh + USER_TURN_GAP
				} else {
					if mi == 0 || live.messages[mi - 1].from_user {
						cy = draw_reply_head(&dl, .Named, cy, col_x, col_w, spec.label, .EN, &th)
					}
					if len(m.text) > 0 {
						cy += words_layout_or_draw_metal(&dl, m.text, false, col_x, cy, col_w, sm, &th, false, "Copy", "Copied", -1e6, -1e6, true) + 12.0
					}
				}
			}
			cy += turn_resume_draw_banner(&dl, &g_app, live, col_x, cy, col_w, vp, &th, mx, my, false)

			// Composer at bottom for realistic chat framing.
			ime: [4]f32
			_, _, mode_r, _ := draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id,
				live.running, false, false, 1.0, &th, .Default, -1e6, -1e6, false, &ime,
				nil, nil, &g_app.voice, &g_app.composer_voice_hit,
			)
			composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, -1e6, -1e6, false)
			return dl, bg
		}

		mx, my := f32(-1e6), f32(-1e6)
		if hover_act != .None {
			_, _ = draw_pass(w, h, dark, live, spec, sm, col_x, col_w, comp_r, vp, mx, my)
			if hr, ok := turn_resume_hit(hover_act); ok {
				mx = hr.x + hr.w * 0.5
				my = hr.y + hr.h * 0.5
			}
		}
		dl, bg := draw_pass(w, h, dark, live, spec, sm, col_x, col_w, comp_r, vp, mx, my)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 1. 01-turn-resumed-after-restart-dark.png
	{
		live := Store_Thread{
			id       = "t-shot-resumed",
			model_id = "claude-opus-5-5",
			running  = true,
			turn_resume = Thread_Turn_Resume{
				status = .Resumed,
				reason = .Unexpected,
			},
		}
		live.messages = make([dynamic]Store_Message, 0, 3, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Migrate the session store to atomic writes and add crash recovery tests for reboot and OOM kills."},
			Store_Message{text = "I updated `state_store.odin` to write through a temp file with `0600` permissions and `fsync` before rename.\n\nChecking the workspace after reopening: those changes are already in place, so I'm continuing directly with the reconciliation tests in `turn_resume_tests.odin`."},
		)
		render_chat(t, 760, 420, true, &live, .None, fmt.tprintf("%s/01-turn-resumed-after-restart-dark.png", TURN_RESUME_PNG_OUT))
	}

	// 2. 02-turn-paused-crash-loop-dark.png
	{
		live := Store_Thread{
			id       = "t-shot-paused",
			model_id = "claude-opus-5-5",
			running  = false,
			turn_resume = Thread_Turn_Resume{
				status          = .Paused,
				reason          = .Unexpected,
				pause_cause     = .Crash_Loop,
				resume_attempts = 2,
			},
		}
		live.messages = make([dynamic]Store_Message, 0, 2, context.temp_allocator)
		append(&live.messages,
			Store_Message{from_user = true, text = "Run the full Metal renderer fuzz suite across all 48 font sizes and profile peak RSS."},
			Store_Message{text = "Built the fuzz harness and started sweeping atlas packing at 4K scale. Peak memory climbed past 14 GB during the 36pt glyph stress pass before the process exited."},
		)
		render_chat(t, 760, 400, true, &live, .Dismiss, fmt.tprintf("%s/02-turn-paused-crash-loop-dark.png", TURN_RESUME_PNG_OUT))
	}

	// 3. 03-settings-auto-resume-dark.png (Real Settings › General dialog via app_frame)
	{
		F :: struct {
			w, h:  f32,
			quads: [^]Quad,
			cap:   i32,
			qc:    i32,
			bg:    [4]f32,
		}
		frame :: proc(f: ^F) {
			dark: bool
			ime: [4]f32
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, f.w, f.h, 1.0 / 60.0, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
		}
		f := F{w = 1040, h = 720}
		f.quads = diri_os_headless_quad_buf(&f.cap)
		app_init()
		g_app.onboarding.active = false
		g_app.dark_mode = true
		g_app.auto_resume_turns = true
		g_app.locale = .EN
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		g_app.settings_tab = .General
		g_set_gen.sub = .None
		for _ in 0 ..< 30 do frame(&f)
		bg := f.bg
		bg[3] = 1
		path := fmt.tprintf("%s/03-settings-auto-resume-dark.png", TURN_RESUME_PNG_OUT)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), f.qc, f.w, f.h, &bg[0]), path)
	}

	// 4. 04-turn-resumed-light.png (Light theme chat timeline showing both resumed & paused notices cleanly)
	{
		spec := model_spec_by_id("claude-opus-5-5")
		sm := size_metrics(.Default)
		w, h := f32(760), f32(470)
		col_x := f32(44.0)
		col_w := w - col_x * 2.0
		ch := composer_desired_height(&g_app.composer_field, col_w, false)
		comp_r := Rect{col_x, h - 22.0 - ch, col_w, ch}
		vp := Rect{0, 0, w, comp_r.y - 12.0}

		live_res := Store_Thread{
			id       = "t-light-res",
			model_id = "claude-opus-5-5",
			turn_resume = Thread_Turn_Resume{
				status = .Resumed,
				reason = .Update,
			},
		}
		live_res.messages = make([dynamic]Store_Message, 0, 2, context.temp_allocator)
		append(&live_res.messages,
			Store_Message{from_user = true, text = "Finish the daemon handoff tests and verify zero memory leaks under odin test."},
			Store_Message{text = "Picked back up after the update. The handoff adoption checks pass; running the leak detector over the full suite now."},
		)
		live_paused := Store_Thread{
			id       = "t-light-pause",
			model_id = "claude-opus-5-5",
			turn_resume = Thread_Turn_Resume{
				status      = .Paused,
				reason      = .Unexpected,
				pause_cause = .Disabled,
			},
		}

		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, false, false)
		bg := th.surfaces[1]
		bg[3] = 1
		draw_rect(&dl, Rect{0, 0, w, h}, bg, 0)
		turn_resume_frame_begin()

		cy := f32(28.0)
		for &m, mi in live_res.messages {
			if m.from_user {
				max_bw := user_bubble_max_w(col_w)
				_, bh, lh, used_w := chat_user_block_h(&m, col_w, sm.body_pt)
				bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
				br := Rect{col_x + col_w - bw, cy, bw, bh}
				draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
				u_wrap := max(60.0, max_bw - 28.0)
				u_fold := user_fold(m.text, u_wrap, sm.body_pt, lh, false, m.fold)
				user_bubble_draw_content(&dl, br, m.text, m.text, nil, 0, br.x + text_dx, br.y + 9.0, u_wrap, sm.body_pt, lh, u_fold, &th, nil, nil, -1, -1e6, -1e6)
				cy += bh + USER_TURN_GAP
			} else {
				cy = draw_reply_head(&dl, .Named, cy, col_x, col_w, spec.label, .EN, &th)
				cy += words_layout_or_draw_metal(&dl, m.text, false, col_x, cy, col_w, sm, &th, false, "Copy", "Copied", -1e6, -1e6, true) + 12.0
			}
		}
		cy += turn_resume_draw_banner(&dl, &g_app, &live_res, col_x, cy, col_w, vp, &th, -1e6, -1e6, false)
		cy += turn_resume_draw_banner(&dl, &g_app, &live_paused, col_x, cy, col_w, vp, &th, -1e6, -1e6, false)

		ime: [4]f32
		_, _, mode_r, _ := draw_ff_input_message(
			&dl, comp_r, &g_app.composer_field, "Ask anything", spec.label, spec.logo_id,
			false, false, false, 1.0, &th, .Default, -1e6, -1e6, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit,
		)
		composer_footer_draw(&dl, &g_app, mode_r, comp_r, &live_res, false, spec.provider, &th, -1e6, -1e6, false)

		path := fmt.tprintf("%s/04-turn-resumed-light.png", TURN_RESUME_PNG_OUT)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}
}
