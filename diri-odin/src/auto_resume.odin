package diri

// An agent that dies in the middle of a turn (killed by macOS under memory pressure, force quit,
// a crash) picks its conversation up again by itself instead of leaving "exited with code 137"
// and a half-done task. Only for a death by signal that Diri didn't send: Stop, a steer, an agent
// that ends with an error of its own and a polite SIGTERM all stay ended. At most twice per
// message someone sends, so an agent that dies every time is left alone.

import "core:strings"
import "core:testing"

AUTO_RESUME_MAX    :: 2
AUTO_RESUME_DELAY  :: i64(2) // seconds: memory pressure gets a moment to pass
AUTO_RESUME_PROMPT :: "The agent stopped before it finished. Continue from there."

// Not saved: a restarted daemon marks the turn interrupted (thread_journal.odin).
Auto_Resume :: struct {
	at: i64, // unix seconds the daemon continues at; 0 = nothing planned
	n:  int, // times continued since the last message someone sent
}

g_auto_resume_due: i64 // earliest `at`; 0 = none

// Exit codes are 128 + signal (daemon_posix.c).
auto_resume_died :: proc(code: i32) -> bool {
	switch code - 128 {
	case 4, 5, 6, 8, 9, 10, 11: return true // ILL, TRAP, ABRT, FPE, KILL, BUS, SEGV
	}
	return false
}

// When a turn ends, after usage_limit.odin had its say and before state is saved and broadcast.
auto_resume_on_finish :: proc(th: ^Store_Thread, job: ^Daemon_Job, now: i64) {
	if job.stopped_by_user || job.superseded_by_steer || job.limit.hit || !auto_resume_died(job.exit_code) do return
	if len(th.parent_id) > 0 || len(th.turn_by) > 0 || len(th.host) > 0 do return // whoever asked was told already
	if job.provider != .Claude && job.provider != .Codex do return
	if th.auto.n >= AUTO_RESUME_MAX || len(thread_provider_sid(th, job.provider)) == 0 do return
	delete(th.last_error)
	th.last_error = ""
	th.auto.at = now + AUTO_RESUME_DELAY
	if g_auto_resume_due == 0 || th.auto.at < g_auto_resume_due do g_auto_resume_due = th.auto.at
}

// One compare per loop turn until something is due.
auto_resume_tick :: proc(d: ^Daemon) {
	if g_auto_resume_due == 0 || diri_now_unix() < g_auto_resume_due do return
	now := diri_now_unix()
	g_auto_resume_due = 0
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for &th in d.state.threads {
		if th.auto.at == 0 do continue
		if th.auto.at <= now do append(&ids, strings.clone(th.id, context.temp_allocator))
		else if g_auto_resume_due == 0 || th.auto.at < g_auto_resume_due do g_auto_resume_due = th.auto.at
	}
	for id in ids {
		ti := store_find_thread(&d.state, id)
		if ti < 0 do continue
		th := &d.state.threads[ti]
		th.auto.at = 0
		if th.running || th.archived || th.closed_bg do continue
		n := th.auto.n
		_ = daemon_submit(d, ti, model_spec_by_id(th.model_id), AUTO_RESUME_PROMPT, "", nil)
		if ti = store_find_thread(&d.state, id); ti >= 0 do d.state.threads[ti].auto.n = n + 1
	}
}

// Any new turn ends the wait; one that someone sent starts the count again.
auto_resume_on_launch :: proc(th: ^Store_Thread) {
	th.auto = {}
}

@(test)
test_auto_resume_only_after_a_death_nobody_asked_for :: proc(t: ^testing.T) {
	planned :: proc(job: Daemon_Job, n := 0, parent := "", sid := "s-1") -> bool {
		j := job
		th := Store_Thread{parent_id = parent, claude_sid = sid, auto = {n = n}}
		due := g_auto_resume_due
		defer g_auto_resume_due = due
		auto_resume_on_finish(&th, &j, 100)
		return th.auto.at == 100 + AUTO_RESUME_DELAY
	}
	testing.expect(t, planned({exit_code = 137}), "SIGKILL")
	testing.expect(t, planned({exit_code = 139}), "a crash")
	testing.expect(t, !planned({exit_code = 143}), "SIGTERM is someone asking")
	testing.expect(t, !planned({exit_code = 1}), "its own error")
	testing.expect(t, !planned({}), "a normal end")
	testing.expect(t, !planned({exit_code = 137, stopped_by_user = true}), "Stop")
	testing.expect(t, !planned({exit_code = 137, superseded_by_steer = true}), "a steer")
	testing.expect(t, !planned({exit_code = 137}, AUTO_RESUME_MAX), "not forever")
	testing.expect(t, !planned({exit_code = 137}, 0, "t-parent"), "a child's parent hears about it")
	testing.expect(t, !planned({exit_code = 137}, 0, "", ""), "no conversation to continue")
}
