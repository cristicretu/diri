package diri

// An agent that dies in the middle of a turn (killed by macOS under memory pressure, force quit,
// a crash) or exits because a transient network cut severed its connection picks its conversation
// up again by itself instead of leaving "exited with code 137" or "ECONNREFUSED" and a half-done
// task. Stop, a steer, a polite SIGTERM, an auth/4xx error, a tool denial, and a usage limit all
// stay ended. Strictly bounded per message (at most AUTO_RESUME_MAX for crashes, AUTO_RESUME_NET_MAX
// with backoff across a 30 s network cut), so an agent that fails every time is left alone.

import "core:strings"
import "core:testing"

AUTO_RESUME_MAX        :: 2
AUTO_RESUME_NET_MAX    :: 3
AUTO_RESUME_DELAY      :: i64(2) // seconds: memory pressure gets a moment to pass
AUTO_RESUME_PROMPT     :: "The agent stopped before it finished. Continue from there."
AUTO_RESUME_NET_PROMPT :: "The connection dropped before the agent finished. Continue from there."

Auto_Resume_Reason :: enum u8 {
	None,
	Crash,
	Network,
}

// Not saved: a restarted daemon marks the turn interrupted (thread_journal.odin).
Auto_Resume :: struct {
	at:     i64,                // unix seconds the daemon continues at; 0 = nothing planned
	n:      int,                // times continued since the last message someone sent
	reason: Auto_Resume_Reason, // why the retry was scheduled
}

g_auto_resume_due: i64 // earliest `at`; 0 = none

// Exit codes are 128 + signal (daemon_posix.c).
auto_resume_died :: proc(code: i32) -> bool {
	switch code - 128 {
	case 4, 5, 6, 8, 9, 10, 11: return true // ILL, TRAP, ABRT, FPE, KILL, BUS, SEGV
	}
	return false
}

// All local providers with resumable native/ACP session state.
auto_resume_provider_ok :: proc(p: Agent_Provider) -> bool {
	switch p {
	case .Claude, .Codex, .Gemini, .Grok, .Acp: return true
	}
	return false
}

// Escalating backoff for transient network disconnects: 5 s, 10 s, 15 s (covers a 30 s cut).
auto_resume_net_delay :: proc(attempt: int) -> i64 {
	switch {
	case attempt <= 0: return 5
	case attempt == 1: return 10
	}
	return 15
}

// True when a turn ended on a transport/network disconnect rather than an auth failure,
// invalid request, usage limit, SIGTERM, missing binary, or agent-side logic error.
auto_resume_transient_network :: proc(code: i32, err_text: string) -> bool {
	if code == 127 || code == 143 do return false
	if len(strings.trim_space(err_text)) == 0 do return false
	low := strings.to_lower(err_text, context.temp_allocator)
	for deny in ([?]string{
		"401", "403", "400 ", "404 ", "unauthorized", "invalid api key", "invalid_api_key",
		"authentication", "permission denied", "not allowed", "invalid_request",
		"model not found", "rate limit", "usage limit", "quota", "credit balance",
	}) {
		if strings.contains(low, deny) do return false
	}
	for sig in ([?]string{
		"econnrefused", "econnreset", "etimedout", "enetunreach", "ehostunreach",
		"eai_again", "enotfound", "epipe", "socket hang up", "fetch failed",
		"connection reset", "connection refused", "connection closed", "connection terminated",
		"network error", "network is unreachable", "stream disconnected", "stream ended unexpectedly",
		"tls handshake timeout", "unexpected eof", "502 bad gateway", "503 service unavailable",
		"504 gateway timeout", "overloaded_error",
	}) {
		if strings.contains(low, sig) do return true
	}
	return false
}

// When a turn ends, after usage_limit.odin had its say and before state is saved and broadcast.
auto_resume_on_finish :: proc(th: ^Store_Thread, job: ^Daemon_Job, now: i64) {
	if job.stopped_by_user || job.limit.hit do return
	if job.acp != nil && job.acp.killed do return
	if job.codex != nil && job.codex.killed do return
	if len(th.parent_id) > 0 || len(th.turn_by) > 0 || len(th.host) > 0 do return // whoever asked was told already
	if !auto_resume_provider_ok(job.provider) do return
	if len(thread_provider_sid(th, job.provider)) == 0 do return

	reason := Auto_Resume_Reason.None
	delay: i64 = 0
	if auto_resume_died(job.exit_code) {
		if th.auto.n >= AUTO_RESUME_MAX do return
		reason = .Crash
		delay = AUTO_RESUME_DELAY
	} else {
		err_msg := th.last_error
		// Only fall back to raw stderr when the process actually exited non-zero; a persistent
		// server that settles a successful turn with code 0 may still have old warnings in err_buf.
		if len(err_msg) == 0 && job.exit_code != 0 && len(job.err_buf) > 0 do err_msg = string(job.err_buf[:])
		if !auto_resume_transient_network(job.exit_code, err_msg) do return
		if th.auto.n >= AUTO_RESUME_NET_MAX do return
		reason = .Network
		delay = auto_resume_net_delay(th.auto.n)
	}

	delete(th.last_error)
	th.last_error = ""
	th.auto.reason = reason
	th.auto.at = now + delay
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
		reason := th.auto.reason
		th.auto.at = 0
		th.auto.reason = .None
		if th.running || th.archived || th.closed_bg do continue
		n := th.auto.n
		prompt := reason == .Network ? AUTO_RESUME_NET_PROMPT : AUTO_RESUME_PROMPT
		_ = daemon_submit(d, ti, model_spec_by_id(th.model_id), prompt, "", nil)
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
	testing.expect(t, !planned({exit_code = 137}, AUTO_RESUME_MAX), "not forever")
	testing.expect(t, !planned({exit_code = 137}, 0, "t-parent"), "a child's parent hears about it")
	testing.expect(t, !planned({exit_code = 137}, 0, "", ""), "no conversation to continue")
}
