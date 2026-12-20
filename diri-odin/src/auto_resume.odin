package diri

// An agent that dies in the middle of a turn (killed by macOS under memory pressure, force quit,
// a crash) picks its conversation up again by itself instead of leaving "exited with code 137"
// and a half-done task. Only for a death by signal that Diri didn't send: Stop, a steer, an agent
// that ends with an error of its own and a polite SIGTERM all stay ended. At most twice per
// message someone sends, so an agent that dies every time is left alone.
//
// A turn that ended because the network went is picked up too, once there is a way out again: first
// after a few seconds, then further and further apart (NETWORK_WAITS). The CLIs have tried for
// minutes of their own before they give up. Messages waiting their turn stay in the queue meanwhile
// (daemon_finish_job), and the wait is saved: an update or a restart in between doesn't lose it.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

AUTO_RESUME_MAX    :: 2
AUTO_RESUME_DELAY  :: i64(2) // seconds: memory pressure gets a moment to pass
AUTO_RESUME_PROMPT :: "The agent stopped before it finished. Continue from there."

// After a death, not saved: a restarted daemon marks the turn interrupted (thread_journal.odin).
Auto_Resume :: struct {
	at:      i64,  // unix seconds the daemon continues at; 0 = nothing planned
	n:       int,  // times continued since the last message someone sent
	network: bool, // it waits for the connection
}

NETWORK_WAITS  :: [?]i64{10, 60, 300, 900, 1800, 3600}
NETWORK_PROMPT :: "The connection was lost before the agent finished. Continue from there."
NETWORK_NOTE   :: "Diri continues when the connection is back."
NETWORK_LOOK   :: i64(10) // seconds between looks while there is no way out

@(private = "file")
network_wait :: proc(n: int) -> i64 {
	waits := NETWORK_WAITS
	when ODIN_OS != .Windows && !ODIN_TEST { // scripts/daemon_chaos_e2e.py
		if v, ok := strconv.parse_i64(os.get_env("DIRI_TEST_NETWORK_RETRY_S", context.temp_allocator)); ok do return v
	}
	return waits[min(n, len(waits) - 1)]
}

// What the CLIs say when they can't reach their model. Not a certificate or a sign-in page: waiting
// doesn't fix those.
auto_resume_lost_connection :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 2000 do return false
	low := strings.to_lower(text, context.temp_allocator)
	for s in ([?]string{"certificate", "ssl", "sign in", "log in", "mcp", "invalid"}) do if strings.contains(low, s) do return false
	PHRASES := [?]string{
		"unable to connect to api", "can't reach the api", "connection error", "check your internet connection",
		"connection lost while your computer was asleep", "error sending request for url", "stream disconnected before completion",
		"enotfound", "econnreset", "econnrefused", "etimedout", "enetunreach", "enetdown", "ehostunreach", "eai_again",
		"could not resolve host", "network is unreachable", "network is down",
	}
	for s in PHRASES do if strings.contains(low, s) do return true
	return false
}

g_auto_resume_due: i64 // earliest `at`; 0 = none

// Exit codes are 128 + signal (daemon_posix.c).
auto_resume_died :: proc(code: i32) -> bool {
	switch code - 128 {
	case 4, 5, 6, 8, 9, 10, 11: return true // ILL, TRAP, ABRT, FPE, KILL, BUS, SEGV
	}
	return false
}

@(private = "file")
auto_resume_lost :: proc(th: ^Store_Thread, job: ^Daemon_Job) -> bool {
	return (job.failed || job.exit_code != 0) && !auto_resume_died(job.exit_code) && auto_resume_lost_connection(th.last_error)
}

// Whether what waits behind this turn keeps waiting: the chat goes on by itself, or the person sends
// it. What another agent asked of a chat that won't go on is sent, so its failure is heard of.
auto_resume_holds_queue :: proc(th: ^Store_Thread, job: ^Daemon_Job) -> bool {
	if th.auto.at > 0 do return true
	return auto_resume_lost(th, job) && len(th.queued) > 0 && len(th.queued[0].by) == 0 && len(th.parent_id) == 0
}

// When a turn ends, after usage_limit.odin had its say and before state is saved and broadcast.
auto_resume_on_finish :: proc(th: ^Store_Thread, job: ^Daemon_Job, now: i64) {
	if job.stopped_by_user || job.limit.hit do return
	if th.closed_bg do return
	network := auto_resume_lost(th, job)
	if !network && !auto_resume_died(job.exit_code) do return
	if len(th.parent_id) > 0 || len(th.turn_by) > 0 || len(th.host) > 0 do return // whoever asked was told already
	if job.provider != .Claude && job.provider != .Codex do return
	if th.auto.n >= (network ? len(NETWORK_WAITS) : AUTO_RESUME_MAX) || len(thread_provider_sid(th, job.provider)) == 0 do return
	said := network ? fmt.aprintf("%s\n%s", th.last_error, NETWORK_NOTE) : ""
	delete(th.last_error)
	th.last_error = said
	th.auto.network = network
	th.auto.at = now + (network ? network_wait(th.auto.n) : AUTO_RESUME_DELAY)
	if g_auto_resume_due == 0 || th.auto.at < g_auto_resume_due do g_auto_resume_due = th.auto.at
}

// One compare per loop turn until something is due.
auto_resume_tick :: proc(d: ^Daemon) {
	if g_auto_resume_due == 0 || diri_now_unix() < g_auto_resume_due do return
	now := diri_now_unix()
	g_auto_resume_due = 0
	offline := -1 // not looked yet
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for &th in d.state.threads {
		if th.auto.at == 0 do continue
		if th.auto.at <= now && th.auto.network {
			if offline < 0 do offline = diri_net_route() == 0 ? 1 : 0
			if offline == 1 do th.auto.at = now + NETWORK_LOOK
		}
		if th.auto.at <= now do append(&ids, strings.clone(th.id, context.temp_allocator))
		else if g_auto_resume_due == 0 || th.auto.at < g_auto_resume_due do g_auto_resume_due = th.auto.at
	}
	for id in ids {
		ti := store_find_thread(&d.state, id)
		if ti < 0 do continue
		th := &d.state.threads[ti]
		th.auto.at = 0
		if th.running || th.archived || th.closed_bg {
			th.auto.at = now
			if auto_resume_let_go(th) do daemon_save_state(d)
			continue
		}
		n, network := th.auto.n, th.auto.network
		_ = daemon_submit(d, ti, model_spec_by_id(th.model_id), network ? NETWORK_PROMPT : AUTO_RESUME_PROMPT, "", nil)
		if ti = store_find_thread(&d.state, id); ti >= 0 do d.state.threads[ti].auto.n = n + 1
	}
}

// A saved wait goes on.
auto_resume_boot :: proc(d: ^Daemon) {
	for &th in d.state.threads do if th.auto.at > 0 do g_auto_resume_due = 1
}

// The person stopped the chat, closed it or took its error away: it waits for them. True if it was
// going to continue.
auto_resume_let_go :: proc(th: ^Store_Thread) -> bool {
	was := th.auto
	th.auto = {}
	if was.at == 0 do return false
	if was.network && strings.has_suffix(th.last_error, "\n" + NETWORK_NOTE) {
		said := strings.clone(th.last_error[:len(th.last_error) - len(NETWORK_NOTE) - 1])
		delete(th.last_error)
		th.last_error = said
	}
	return true
}

// Any new turn ends the wait; one that someone sent starts the count again.
auto_resume_on_launch :: proc(th: ^Store_Thread) {
	th.auto = {}
}

@(test)
test_auto_resume_only_after_a_death_nobody_asked_for :: proc(t: ^testing.T) {
	planned :: proc(job: Daemon_Job, n := 0, parent := "", sid := "s-1", error := "", wait := AUTO_RESUME_DELAY) -> bool {
		j := job
		th := Store_Thread{parent_id = parent, claude_sid = sid, auto = {n = n}, last_error = strings.clone(error)}
		defer delete(th.last_error)
		due := g_auto_resume_due
		defer g_auto_resume_due = due
		auto_resume_on_finish(&th, &j, 100)
		return th.auto.at == 100 + wait
	}
	OFF :: "API Error: Unable to connect to API (ENOTFOUND)"
	testing.expect(t, planned({exit_code = 1}, error = OFF, wait = 10), "the network went")
	testing.expect(t, planned({failed = true}, error = OFF, wait = 10), "its process stays")
	testing.expect(t, !planned({}, error = OFF, wait = 10), "answered since")
	testing.expect(t, planned({exit_code = 1}, n = 3, error = OFF, wait = 900), "and stays away")
	testing.expect(t, !planned({exit_code = 1}, n = len(NETWORK_WAITS), error = OFF, wait = 3600), "not forever")
	testing.expect(t, !planned({exit_code = 1, stopped_by_user = true}, error = OFF, wait = 10), "Stop")
	for s in ([?]string{"Unable to connect to API: SSL certificate verification failed", "Unable to connect to API: sign in to network or proxy", "Not logged in · Please run /login", "MCP server x: ECONNREFUSED", ""}) {
		testing.expectf(t, !auto_resume_lost_connection(s), "waiting doesn't fix %q", s)
	}
	for s in ([?]string{"stream disconnected before completion: error sending request for url (https://x/responses)", "Connection lost while your computer was asleep", "API Error: Connection error."}) {
		testing.expectf(t, auto_resume_lost_connection(s), "%q", s)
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

@(test)
test_a_lost_connection_holds_the_queue :: proc(t: ^testing.T) {
	OFF :: "API Error: Unable to connect to API (ENOTFOUND)"
	holds :: proc(job: Daemon_Job, error: string, by := "", parent := "") -> bool {
		j := job
		th := Store_Thread{last_error = error, parent_id = parent}
		q := [1]Queued_Message{{by = by}}
		th.queued = {}
		append(&th.queued, q[0])
		defer delete(th.queued)
		return auto_resume_holds_queue(&th, &j)
	}
	testing.expect(t, holds({exit_code = 1}, OFF))
	testing.expect(t, holds({failed = true}, OFF))
	testing.expect(t, !holds({exit_code = 1}, "Agent exited with code 1"), "another failure: the next may work")
	testing.expect(t, !holds({}, "Claude couldn't switch models and answered with the one before."))
	testing.expect(t, !holds({exit_code = 1}, OFF, parent = "t-p"), "its parent hears of each")
	testing.expect(t, !holds({exit_code = 1}, OFF, by = "t-other"))
	testing.expect(t, !holds({}, OFF), "answered since")

	th := Store_Thread{auto = {at = 5, network = true}, last_error = strings.clone(OFF + "\n" + NETWORK_NOTE)}
	defer delete(th.last_error)
	testing.expect(t, auto_resume_let_go(&th) && th.auto.at == 0)
	testing.expect_value(t, th.last_error, OFF)
	testing.expect(t, !auto_resume_let_go(&th))
}
