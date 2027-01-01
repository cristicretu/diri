package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../sysport/posix"

// Hermetic tests for Claude native ScheduleWakeup / CronCreate / CronDelete / CronList support
// (claude_self_schedule.odin, live_turns.odin, daemon_handoff.odin, family_line.odin).

@(private = "file")
ss_parse_obj :: proc(raw: string) -> json.Object {
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	return o
}

@(test)
test_claude_self_schedule_wakeup_delay_and_stop :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// CLAUDE_CHAT_NO_TOOLS unlocks ScheduleWakeup/Cron* while keeping ReportFindings disallowed.
	testing.expect_value(t, CLAUDE_CHAT_NO_TOOLS, "ReportFindings")
	testing.expect(t, !strings.contains(CLAUDE_CHAT_NO_TOOLS, "ScheduleWakeup"))
	testing.expect(t, !strings.contains(CLAUDE_CHAT_NO_TOOLS, "CronCreate"))
	testing.expect(t, !strings.contains(CLAUDE_CHAT_NO_TOOLS, "CronDelete"))
	testing.expect(t, !strings.contains(CLAUDE_CHAT_NO_TOOLS, "CronList"))

	// Step labels are plain, anti-slop sentence case.
	lbl5 := format_claude_tool_step("ScheduleWakeup", ss_parse_obj(`{"delaySeconds":300}`), true)
	testing.expect_value(t, lbl5, "Scheduled wakeup in 5m")
	lbl_min := format_claude_tool_step("ScheduleWakeup", ss_parse_obj(`{"delaySeconds":5}`), true)
	testing.expect_value(t, lbl_min, "Scheduled wakeup in 1m")
	lbl_max := format_claude_tool_step("ScheduleWakeup", ss_parse_obj(`{"delaySeconds":9999}`), true)
	testing.expect_value(t, lbl_max, "Scheduled wakeup in 1h")
	lbl_stop := format_claude_tool_step("ScheduleWakeup", ss_parse_obj(`{"stop":true}`), true)
	testing.expect_value(t, lbl_stop, "Stopped scheduled wakeup")
	lbl_cron := format_claude_tool_step("CronCreate", ss_parse_obj(`{"cron":"*/5 * * * *"}`), true)
	testing.expect_value(t, lbl_cron, "Scheduled cron (*/5 * * * *)")
	lbl_del := format_claude_tool_step("CronDelete", ss_parse_obj(`{"id":"a1b2c3d4"}`), true)
	testing.expect_value(t, lbl_del, "Cancelled scheduled cron")
	lbl_list := format_claude_tool_step("CronList", nil, false)
	testing.expect_value(t, lbl_list, "Listed scheduled crons")

	// Wakeup stays pending until its due time even if woken early by something else.
	t0 := i64(1_700_000_000_000)
	mins :: proc(n: i64) -> i64 { return n * 60 * 1000 }
	s: Claude_Self_Schedule
	defer claude_self_schedule_destroy(&s)

	claude_self_schedule_observe_tool_use(&s, "w1", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":1200}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "w1", false, "scheduled")
	claude_self_schedule_woke(&s, t0 + mins(2))
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + mins(3)), Claude_Self_Schedule_Kind.Wakeup)
	claude_self_schedule_woke(&s, t0 + mins(20))
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + mins(20)), Claude_Self_Schedule_Kind.None)

	// Unfired wakeup clamped to 60s lapses after 60s + 60s grace.
	claude_self_schedule_observe_tool_use(&s, "w2", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":5}`), true, t0)
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + 100 * 1000), Claude_Self_Schedule_Kind.Wakeup)
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + 60 * 1000 + CLAUDE_WAKE_GRACE_MS), Claude_Self_Schedule_Kind.None)

	// Each call replaces the single wakeup, and {stop: true} ends it.
	for n, idx in ([3]i64{600, 900, 1200}) {
		claude_self_schedule_observe_tool_use(&s, fmt.tprintf("wr%d", idx), "ScheduleWakeup", ss_parse_obj(fmt.tprintf(`{{"delaySeconds":%d}}`, n)), true, t0)
	}
	claude_self_schedule_woke(&s, t0 + mins(20))
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + mins(20)), Claude_Self_Schedule_Kind.None)

	claude_self_schedule_observe_tool_use(&s, "ws1", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":600}`), true, t0)
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.Wakeup)
	claude_self_schedule_observe_tool_use(&s, "ws2", "ScheduleWakeup", ss_parse_obj(`{"stop":true}`), true, t0)
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.None)

	// Missing delaySeconds stays pending indefinitely until the next autonomous wake.
	claude_self_schedule_observe_tool_use(&s, "wu", "ScheduleWakeup", nil, false, t0)
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + mins(600)), Claude_Self_Schedule_Kind.Wakeup)
	wa, _ := claude_self_schedule_status(&s, t0 + mins(600))
	testing.expect_value(t, wa, i64(-1))
	claude_self_schedule_woke(&s, t0 + mins(1))
	testing.expect_value(t, claude_self_schedule_pending(&s, t0 + mins(1)), Claude_Self_Schedule_Kind.None)
}

@(test)
test_claude_self_schedule_cron_lifecycle_and_rollback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	t0 := i64(1_700_000_000_000)

	// Whole-word matching for cron IDs.
	testing.expect(t, claude_ss_names_word("job abc123 (hourly)", "abc123"))
	testing.expect(t, claude_ss_names_word("abc123", "abc123"))
	testing.expect(t, !claude_ss_names_word("job abc1234", "abc123"))
	testing.expect(t, !claude_ss_names_word("job xabc123", "abc123"))
	testing.expect(t, !claude_ss_names_word("anything", ""))

	s: Claude_Self_Schedule
	defer claude_self_schedule_destroy(&s)

	// Failed/denied ScheduleWakeup rolls back to the prior wakeup.
	claude_self_schedule_observe_tool_use(&s, "w1", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":600}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "w1", false, "scheduled")
	claude_self_schedule_observe_tool_use(&s, "w2", "ScheduleWakeup", ss_parse_obj(`{"stop":true}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "w2", true, "denied by permission policy")
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.Wakeup)

	// Failed new ScheduleWakeup when none existed rolls back to none.
	claude_self_schedule_clear(&s)
	claude_self_schedule_observe_tool_use(&s, "w3", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":300}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "w3", true, "tool denied")
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.None)

	// CronCreate + CronDelete lifecycle, duplicate delete, and failed delete rollback.
	claude_self_schedule_observe_tool_use(&s, "c1", "CronCreate", ss_parse_obj(`{"cron":"*/5 * * * *"}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "c1", false, "Scheduled recurring job a1b2c3d4 (*/5 * * * *)")
	claude_self_schedule_observe_tool_use(&s, "c2", "CronCreate", ss_parse_obj(`{"cron":"7 * * * *"}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "c2", false, "Scheduled recurring job e5f6a7b8 (7 * * * *)")
	claude_self_schedule_observe_tool_use(&s, "c3", "CronCreate", ss_parse_obj(`{}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "c3", true, "invalid cron")
	testing.expect_value(t, len(s.crons), 2)

	// Deleting a1b2c3d4 twice removes only a1b2c3d4, leaving e5f6a7b8 active.
	for cid in ([2]string{"d1", "d2"}) {
		claude_self_schedule_observe_tool_use(&s, cid, "CronDelete", ss_parse_obj(`{"id":"a1b2c3d4"}`), true, t0)
		claude_self_schedule_observe_tool_result(&s, cid, false, "Cancelled a1b2c3d4")
	}
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.Cron)
	testing.expect_value(t, len(s.crons), 1)

	// Failed delete leaves the remaining cron intact.
	claude_self_schedule_observe_tool_use(&s, "d3", "CronDelete", ss_parse_obj(`{"id":"e5f6a7b8"}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "d3", true, "no such job")
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.Cron)

	// Successful delete clears the last cron.
	claude_self_schedule_observe_tool_use(&s, "d4", "CronDelete", ss_parse_obj(`{"id":"e5f6a7b8"}`), true, t0)
	claude_self_schedule_observe_tool_result(&s, "d4", false, "Cancelled e5f6a7b8")
	testing.expect_value(t, claude_self_schedule_pending(&s, t0), Claude_Self_Schedule_Kind.None)
}

@(private = "file")
Ss_Live_Harness :: struct {
	d:    Daemon,
	in_r: posix.FD,
}

@(private = "file")
ss_live_begin :: proc(h: ^Ss_Live_Harness) -> (th: ^Store_Thread, job: ^Daemon_Job) {
	fds: [2]posix.FD
	posix.pipe(&fds)
	h.in_r = fds[0]
	posix.fcntl(h.in_r, .SETFL, posix.O_NONBLOCK)
	h.d.listen_fd = -1
	store_state_init(&h.d.state)
	append(&h.d.state.threads, Store_Thread{
		id        = strings.clone("t-ss"),
		title     = strings.clone("Deploy monitor"),
		model_id  = strings.clone("claude-opus-5-5"),
		group_idx = -1,
		running   = true,
	})
	th = &h.d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("Check the deploy again in 5 minutes."), jid = strings.clone("m-1")})
	append(&th.messages, Store_Message{text = strings.clone(""), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-1.a")})
	append(&h.d.jobs, Daemon_Job{
		thread_id = strings.clone("t-ss"),
		msg_idx   = 1,
		provider  = .Claude,
		model_id  = strings.clone("claude-opus-5-5"),
		pid       = 0,
		stdout_fd = -1,
		stderr_fd = -1,
		stdin_fd  = i32(fds[1]),
	})
	job = &h.d.jobs[0]
	live_begin(job, "m-1", model_spec_by_id("claude-opus-5-5"))
	return
}

@(private = "file")
ss_live_end :: proc(h: ^Ss_Live_Harness) {
	for &j in h.d.jobs {
		if j.stdin_fd > 0 {
			posix.close(posix.FD(j.stdin_fd))
			j.stdin_fd = -1
		}
		daemon_job_destroy(&j)
	}
	delete(h.d.jobs)
	for &u in h.d.closed_undo do store_thread_destroy(&u.thread)
	delete(h.d.closed_undo)
	delete(h.d.reap_pids)
	delete(h.d.journal.pending_jid)
	turn_resume_daemon_destroy(&h.d.turn_resume)
	posix.close(h.in_r)
	store_state_destroy(&h.d.state)
}

@(private = "file")
ss_feed :: proc(h: ^Ss_Live_Harness, lines: ..string) {
	for s in lines do daemon_process_job_line(&h.d, &h.d.jobs[0], s)
}

@(private = "file")
ss_read_stdin :: proc(h: ^Ss_Live_Harness) -> string {
	buf := make([]u8, 64 << 10, context.temp_allocator)
	n := posix.read(h.in_r, raw_data(buf), len(buf))
	return string(buf[:max(n, 0)])
}

@(test)
test_claude_self_schedule_live_turns_keepalive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved_clock := g_live_now_ms_override
	defer g_live_now_ms_override = saved_clock

	t0 := i64(1_750_000_000_000)
	g_live_now_ms_override = t0

	// 1. Keepalive past normal idle close, user can still message live, graceful close after wake fires.
	{
		h: Ss_Live_Harness
		th, job := ss_live_begin(&h)
		defer ss_live_end(&h)
		d := &h.d
		spec := model_spec_by_id("claude-opus-5-5")

		ss_feed(&h,
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-1","isReplay":true}`,
			`{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu-w1","name":"ScheduleWakeup","input":{}}},"parent_tool_use_id":null}`,
			`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-w1","name":"ScheduleWakeup","input":{"delaySeconds":300}}]},"parent_tool_use_id":null}`,
			`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-w1","content":"Scheduled wakeup in 300s"}]},"parent_tool_use_id":null}`,
			`{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"I will check the deploy again in 5 minutes."}},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"I will check the deploy again in 5 minutes.","session_id":"s-ss"}`,
		)
		testing.expect(t, !th.running, "visible turn settled cleanly")
		testing.expect(t, job.stdin_fd > 0, "stdin kept open across scheduled wakeup")
		testing.expect(t, job.live.idle, "job is idle waiting for wakeup")
		testing.expect_value(t, len(th.messages[1].steps), 1)
		testing.expect_value(t, th.messages[1].steps[0], "Scheduled wakeup in 5m")

		live_sync_thread(d, th)
		testing.expect(t, th.background && th.only_scheduled && !th.only_commands, "synced as passive scheduled wait")
		testing.expect(t, th.wakeup_at == (t0 / 1000) + 300, "wakeup_at synced to clients")
		testing.expect(t, th.live_ok, "live follow-ups enabled")
		testing.expect_value(t, thread_turn(th), Turn_State.Idle)

		// Advancing well past LIVE_IDLE_CLOSE_MS (2s) keeps stdin open!
		g_live_now_ms_override = t0 + 10_000
		live_tick(d, job)
		testing.expect(t, job.stdin_fd > 0, "still open after 10s (past 2s idle close)")
		g_live_now_ms_override = t0 + 150_000
		live_tick(d, job)
		testing.expect(t, job.stdin_fd > 0, "still open after 150s")

		// User can send a follow-up message directly into the live process without losing the wakeup.
		_ = ss_read_stdin(&h)
		testing.expect_value(t, daemon_submit(d, 0, spec, "Also check logs", "", nil), Send_Choice.Live)
		written := ss_read_stdin(&h)
		testing.expect(t, strings.contains(written, `"text":"Also check logs"`), "sent into live stdin")
		k2 := strings.clone(d.state.threads[0].messages[2].jid, context.temp_allocator)
		ss_feed(&h,
			fmt.tprintf(`{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"x"}}]}},"parent_tool_use_id":null,"uuid":"%s","isReplay":true}}`, k2),
			`{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Logs look clean so far."}},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Logs look clean so far.","session_id":"s-ss"}`,
		)
		testing.expect(t, !d.state.threads[0].running && job.stdin_fd > 0, "wakeup still holds process after user follow-up")

		// At due time (t0 + 300s), Claude wakes up autonomously, finishes without rescheduling -> stdin closes!
		g_live_now_ms_override = t0 + 300_000
		ss_feed(&h,
			`{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Deploy is green now."}},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Deploy is green now.","session_id":"s-ss"}`,
		)
		testing.expect(t, job.stdin_fd <= 0, "stdin closed cleanly once wakeup fired and turn finished")
		testing.expect_value(t, claude_self_schedule_pending(&job.live.self_sched, g_live_now_ms_override), Claude_Self_Schedule_Kind.None)
	}

	// 2. Unfired wakeup expires after due + 60s grace and closes stdin cleanly on idle timeout.
	{
		g_live_now_ms_override = t0
		h: Ss_Live_Harness
		_, job := ss_live_begin(&h)
		defer ss_live_end(&h)
		d := &h.d

		ss_feed(&h,
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-1","isReplay":true}`,
			`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-w2","name":"ScheduleWakeup","input":{"delaySeconds":60}}]},"parent_tool_use_id":null}`,
			`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-w2","content":"ok"}]},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Waiting 1m.","session_id":"s-ss"}`,
		)
		testing.expect(t, job.stdin_fd > 0)

		// Inside grace window (60s + 59s): still open.
		g_live_now_ms_override = t0 + 119_000
		live_tick(d, job)
		testing.expect(t, job.stdin_fd > 0, "open inside 60s grace window")

		// Past grace window (60s + 60s): pruned and idle timer armed.
		g_live_now_ms_override = t0 + 120_000
		live_tick(d, job)
		testing.expect(t, !job.live.self_sched.wakeup.active, "expired wakeup pruned")
		testing.expect(t, job.live.idle_ms == g_live_now_ms_override, "idle close timer armed")

		// After LIVE_IDLE_CLOSE_MS: stdin closes gracefully!
		g_live_now_ms_override = t0 + 120_000 + LIVE_IDLE_CLOSE_MS
		live_tick(d, job)
		testing.expect(t, job.stdin_fd <= 0, "stdin closed after grace + idle close")
	}

	// 3. Stop, Close, and Archive all cancel self-schedule and reap cleanly.
	{
		// Stop:
		g_live_now_ms_override = t0
		h: Ss_Live_Harness
		_, job := ss_live_begin(&h)
		defer ss_live_end(&h)
		ss_feed(&h,
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-1","isReplay":true}`,
			`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-w3","name":"ScheduleWakeup","input":{"delaySeconds":600}}]},"parent_tool_use_id":null}`,
			`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-w3","content":"ok"}]},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Scheduled.","session_id":"s-ss"}`,
		)
		testing.expect(t, job.stdin_fd > 0)
		daemon_stop_thread(&h.d, "t-ss")
		testing.expect(t, job.stdin_fd <= 0, "Stop closes waiting stdin")
		testing.expect(t, claude_self_schedule_empty(&job.live.self_sched), "Stop clears self_sched")
	}
	{
		// Close:
		g_live_now_ms_override = t0
		h: Ss_Live_Harness
		_, _ = ss_live_begin(&h)
		defer ss_live_end(&h)
		ss_feed(&h,
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-1","isReplay":true}`,
			`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-c1","name":"CronCreate","input":{"cron":"*/5 * * * *"}}]},"parent_tool_use_id":null}`,
			`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-c1","content":"Scheduled recurring job abcd1234"}]},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Cron active.","session_id":"s-ss"}`,
		)
		testing.expect_value(t, len(h.d.jobs), 1)
		testing.expect(t, journal_daemon_close_thread(&h.d, "t-ss"))
		testing.expect_value(t, len(h.d.jobs), 0)
		testing.expect_value(t, len(h.d.state.threads), 0)
	}
	{
		// Archive:
		g_live_now_ms_override = t0
		h: Ss_Live_Harness
		th, _ := ss_live_begin(&h)
		defer ss_live_end(&h)
		ss_feed(&h,
			`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"parent_tool_use_id":null,"uuid":"m-1","isReplay":true}`,
			`{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-w4","name":"ScheduleWakeup","input":{"delaySeconds":600}}]},"parent_tool_use_id":null}`,
			`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-w4","content":"ok"}]},"parent_tool_use_id":null}`,
			`{"type":"result","subtype":"success","is_error":false,"result":"Scheduled.","session_id":"s-ss"}`,
		)
		th.archived = true
		claude_self_schedule_cancel_on_close(&h.d, th)
		testing.expect_value(t, len(h.d.jobs), 0)
	}
}

@(test)
test_claude_self_schedule_daemon_handoff_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved_clock := g_live_now_ms_override
	defer g_live_now_ms_override = saved_clock

	t0 := i64(1_760_000_000_000)
	g_live_now_ms_override = t0

	// Build source daemon with an active Claude job carrying wakeup + crons + deleted IDs.
	fds: [2]posix.FD
	posix.pipe(&fds)
	defer posix.close(fds[0])

	src: Daemon
	src.listen_fd = -1
	store_state_init(&src.state)
	defer {
		for &j in src.jobs {
			// fd ownership transferred to dst in adopt test; don't close twice
			j.stdin_fd = -1
			daemon_job_destroy(&j)
		}
		delete(src.jobs)
		store_state_destroy(&src.state)
	}
	append(&src.state.threads, Store_Thread{
		id        = strings.clone("t-ho"),
		title     = strings.clone("Handoff Wakeup"),
		model_id  = strings.clone("claude-opus-5-5"),
		group_idx = -1,
		running   = false,
	})
	append(&src.state.threads[0].messages,
		Store_Message{from_user = true, text = strings.clone("poll"), jid = strings.clone("m-ho")},
		Store_Message{text = strings.clone("waiting"), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-ho.a")},
	)
	append(&src.jobs, Daemon_Job{
		pid       = 4242,
		thread_id = strings.clone("t-ho"),
		msg_idx   = 1,
		provider  = .Claude,
		model_id  = strings.clone("claude-opus-5-5"),
		stdout_fd = -1,
		stderr_fd = -1,
		stdin_fd  = i32(fds[1]),
	})
	j := &src.jobs[0]
	live_begin(j, "m-ho", model_spec_by_id("claude-opus-5-5"))
	j.live.ready = true
	j.live.idle = true
	j.live.fresh = true
	claude_self_schedule_observe_tool_use(&j.live.self_sched, "w1", "ScheduleWakeup", ss_parse_obj(`{"delaySeconds":900}`), true, t0)
	claude_self_schedule_observe_tool_result(&j.live.self_sched, "w1", false, "scheduled")
	claude_self_schedule_observe_tool_use(&j.live.self_sched, "c1", "CronCreate", ss_parse_obj(`{"cron":"*/10 * * * *"}`), true, t0)
	claude_self_schedule_observe_tool_result(&j.live.self_sched, "c1", false, "Scheduled recurring job deadbeef (*/10 * * * *)")
	claude_self_schedule_observe_tool_use(&j.live.self_sched, "c2", "CronCreate", ss_parse_obj(`{"cron":"0 * * * *"}`), true, t0)
	claude_self_schedule_observe_tool_result(&j.live.self_sched, "c2", false, "Scheduled recurring job cafebabe (0 * * * *)")
	claude_self_schedule_observe_tool_use(&j.live.self_sched, "d1", "CronDelete", ss_parse_obj(`{"id":"deadbeef"}`), true, t0)
	claude_self_schedule_observe_tool_result(&j.live.self_sched, "d1", false, "Cancelled deadbeef")

	sb := strings.builder_make(context.temp_allocator)
	daemon_handoff_write_json(&src, &sb)
	payload := strings.to_string(sb)
	testing.expect(t, strings.contains(payload, `"self_sched"`), "handoff JSON includes self_sched")

	// Adopt into a brand new Daemon and verify state + keepalive survive upgrade intact.
	dst: Daemon
	dst.listen_fd = -1
	store_state_init(&dst.state)
	defer {
		for &dj in dst.jobs {
			if dj.stdin_fd > 0 {
				posix.close(posix.FD(dj.stdin_fd))
				dj.stdin_fd = -1
			}
			daemon_job_destroy(&dj)
		}
		delete(dst.jobs)
		store_state_destroy(&dst.state)
	}
	append(&dst.state.threads, Store_Thread{
		id        = strings.clone("t-ho"),
		title     = strings.clone("Handoff Wakeup"),
		model_id  = strings.clone("claude-opus-5-5"),
		group_idx = -1,
		running   = false,
	})
	append(&dst.state.threads[0].messages,
		Store_Message{from_user = true, text = strings.clone("poll"), jid = strings.clone("m-ho")},
		Store_Message{text = strings.clone("waiting"), model_id = strings.clone("claude-opus-5-5"), jid = strings.clone("m-ho.a")},
	)

	adopted := daemon_handoff_adopt(&dst, transmute([]u8)payload)
	testing.expect_value(t, adopted, 1)
	testing.expect_value(t, len(dst.jobs), 1)
	dj := &dst.jobs[0]
	testing.expect(t, dj.live.idle && dj.live.ready && dj.stdin_fd > 0, "adopted idle live job with open stdin")
	testing.expect(t, dj.live.self_sched.wakeup.active && dj.live.self_sched.wakeup.has_due)
	testing.expect_value(t, dj.live.self_sched.wakeup.due_ms, t0 + 900_000)
	testing.expect_value(t, dj.live.self_sched.wakeup.delay_s, i64(900))
	testing.expect_value(t, len(dj.live.self_sched.crons), 1)
	testing.expect(t, claude_ss_names_word(dj.live.self_sched.crons[0], "cafebabe"))
	testing.expect_value(t, len(dj.live.self_sched.deleted), 1)
	testing.expect_value(t, dj.live.self_sched.deleted[0], "deadbeef")

	// Ticking past LIVE_IDLE_CLOSE_MS on the upgraded daemon still keeps stdin open!
	g_live_now_ms_override = t0 + 30_000
	live_tick(&dst, dj)
	testing.expect(t, dj.stdin_fd > 0, "adopted daemon keeps waiting wakeup alive")
	live_sync_thread(&dst, &dst.state.threads[0])
	testing.expect(t, dst.state.threads[0].only_scheduled && dst.state.threads[0].wakeup_at == (t0 / 1000) + 900 && dst.state.threads[0].cron_count == 1)
}

// Headless Metal 2x Retina visual capture of a settled Claude chat with an active scheduled wakeup.
// Set DIRI_SELF_SCHEDULE_PNG=<dir> to write dark, light, and hover-Stop screenshots for inspection.
@(test)
test_claude_self_schedule_visual_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/self-schedule-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer { wl_remove_tree(home); delete(home) }
	png_dir, has_png := os.lookup_env("DIRI_SELF_SCHEDULE_PNG", context.allocator)
	defer if has_png do delete(png_dir)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_fam, g_fam_page = {}, {}
		g_app.active_agent = -1
		g_marks_still_fixed = false
		g_frame_test_dt = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_marks_still_fixed = true

	now := diri_now_unix()
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-wake"}},"groups":[{{"name":"diri","path":"%s/diri"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"s-wake","group_idx":0,"title":"Monitor staging deploy","cwd":"%s/diri","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"background":true,"only_scheduled":true,"live_ok":true,"wakeup_at":%d,"updated_at":%d,"messages":[`, home, now + 300, now - 8)
	fmt.sbprintf(&b, `{{"from_user":true,"text":"Watch the staging deploy and let me know once the health checks settle."}},`)
	fmt.sbprintf(&b, `{{"started_at":%d,"worked_secs":14,"model_id":"claude-opus-5-5","text":"Staging rollout is at 2/4 pods with no error spikes so far. I will check again in 5 minutes and report once all pods pass readiness.","steps":["Run kubectl rollout status deploy/api -n staging","Scheduled wakeup in 5m"],"step_meta":["c:d","o:d"]}}]}}`, now - 22)
	fmt.sbprintf(&b, `,{{"id":"s-idle","group_idx":0,"title":"Release notes draft","cwd":"%s/diri","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Summarize the release diff."}},{{"started_at":%d,"worked_secs":9,"model_id":"claude-opus-5-5","text":"Drafted the changelog grouped by daemon, UI, and tests."}}]}}`, home, now - 1800, now - 1810)
	fmt.sbprintf(&b, "]}")

	if !sc_load(t, home, strings.to_string(b), "s-wake") do return
	// Expand steps on the settled reply so the "Scheduled wakeup in 5m" step is visible in the work log.
	if ti := store_find_thread(&g_app.client.state, "s-wake"); ti >= 0 && len(g_app.client.state.threads[ti].messages) > 1 {
		g_app.client.state.threads[ti].messages[1].steps_user_toggled = true
		g_app.client.state.threads[ti].messages[1].steps_expanded = true
		g_app.client.dirty_version += 1
		sync_app_from_daemon(&g_app)
	}

	w: f32 = 1280
	h: f32 = 820
	render_frame :: proc(w, h: f32, evs: []Event = nil) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(evs), i32(len(evs)), w, h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
	save_png :: proc(dir, name: string, w, h: f32) -> bool {
		for _ in 0 ..< 30 do render_frame(w, h)
		bg := g_sc.bg
		bg[3] = 1
		path := fmt.tprintf("%s/%s", dir, name)
		return diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), g_sc.qc, w, h, &bg[0])
	}

	g_app.dark_mode = true
	for _ in 0 ..< 30 do render_frame(w, h)

	// Verify quiet, settled UX state (no spinning Working indicator, no Stop blocking composer).
	wake_ai := find_agent_idx_by_id(&g_app, "s-wake")
	testing.expect(t, wake_ai >= 0, "wake agent found")
	if wake_ai < 0 do return
	a := &g_app.agents[wake_ai]
	testing.expect_value(t, resolve_agent_status(a), Thread_Status.Left_On)
	testing.expect(t, !row_working(a), "settled scheduled wait never spins as working")
	live := app_active_store_thread(&g_app)
	testing.expect(t, !thread_composer(&g_app, live, model_spec_by_id(live.model_id)).stop, "composer ready to send immediately")
	testing.expect(t, g_fam.pad > 0, "quiet waiting line reserves space above composer")
	testing.expect(t, g_fam.line_box.w > 0, "waiting line bounds recorded")
	testing.expect(t, g_fam.line_r.w == 0, "scheduled line does not open an empty family overlay")
	testing.expect(t, g_fam.stop_r.w == 0, "Stop hidden until pointer hovers line")

	// Hover the waiting line above the composer to verify subtle Stop appears on hover.
	ly := g_fam.line_box.y + g_fam.line_box.h * 0.5
	hx := g_fam.line_box.x + g_fam.line_box.w - 16
	if has_png && len(png_dir) > 0 {
		testing.expect(t, save_png(png_dir, "self-schedule-dark.png", w, h), "dark png")

		g_app.dark_mode = false
		testing.expect(t, save_png(png_dir, "self-schedule-light.png", w, h), "light png")

		g_app.dark_mode = true
		for _ in 0 ..< 10 do render_frame(w, h)
	}
	ev := [1]Event{{kind = .Mouse_Move, x = hx, y = ly}}
	render_frame(w, h, ev[:])
	render_frame(w, h)
	testing.expect(t, g_fam.stop_r.w > 0, "Stop revealed on hover over scheduled wakeup line")
	testing.expect_value(t, g_fam.stop_ai, wake_ai)
	if has_png && len(png_dir) > 0 {
		testing.expect(t, save_png(png_dir, "self-schedule-hover-stop-dark.png", w, h), "hover stop dark png")
	}
}
