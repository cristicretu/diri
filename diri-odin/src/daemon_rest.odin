package diri

// The daemon quits by itself once the app is closed and nothing is left for it to do, so a closed
// Diri uses no memory. Opening the app starts it again (daemon_client_connect_or_spawn). It stays
// for anything that has to go on without the app: a running agent or terminal, an ended tab whose
// text only it has, a schedule, an event route, the iPhone app, a session waiting for its usage limit, a takeover from Diri 1.0.

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

DAEMON_REST_AFTER              :: 20 * time.Second // quitting and reopening the app keeps the daemon
DAEMON_REST_AFTER_UNDO         :: 10 * time.Minute // sessions closed just now can still be reopened with undo
DAEMON_REST_SCRATCH_NO_CLIENT  :: 60 * time.Second // scratch/dev daemons outside ~/.diri-odin don't linger forever even if no client ever connected

Daemon_Rest :: struct {
	seen_client: bool, // started by hand or by a bench with no app yet: stays
	alone_since: time.Tick,
	alone:       bool,
}

daemon_rest_busy :: proc(d: ^Daemon) -> bool {
	if len(d.jobs) > 0 || len(d.title_jobs) > 0 || len(d.side_asks) > 0 || len(d.suggest_jobs) > 0 || bg_compact_running_count(d) > 0 || len(d.reap_pids) > 0 || len(d.schedules.gates) > 0 || claude_refresh_gate_active(d) do return true
	if len(d.events.pending_debounces) > 0 || events_outbound_busy() do return true
	if save_kept_holds() do return true // only this process has it (save_keep.odin)
	for &s in d.schedules.list do if !s.paused do return true
	for &r in d.events.config.routes do if r.enabled do return true
	for &a in d.state.pending_approvals do if a.status == .Pending do return true
	for &th in d.state.threads do if th.running || th.background || th.limit.resume_at > 0 || th.auto.at > 0 || (th.elsewhere && len(th.queued) > 0) do return true
	return dterm_running_count() > 0 || dterm_has_ended_tab() || phone_daemon_fd() >= 0 || d1_takeover_fd(d) >= 0
}

// Each loop turn. True: time to quit.
daemon_rest_tick :: proc(d: ^Daemon, now: time.Tick) -> bool {
	if d.headless do return false // headless server mode never triggers desktop idle-rest exit
	r := &d.rest
	if len(d.clients) > 0 {
		r.seen_client, r.alone = true, false
		return false
	}
	is_scratch := len(d.sock_path) > 0 && !dlife_is_home_daemon(d.sock_path) && !dlife_homed() && os.get_env("DIRI_DAEMON_NO_IDLE_EXIT", context.temp_allocator) != "1"
	if (!r.seen_client && !is_scratch) || daemon_rest_busy(d) {
		r.alone = false
		return false
	}
	if !r.alone {
		r.alone, r.alone_since = true, now
		return false
	}
	wait := DAEMON_REST_AFTER
	if !r.seen_client {
		wait = DAEMON_REST_SCRATCH_NO_CLIENT
	} else if len(d.closed_undo) > 0 || len(d.closed_redo) > 0 {
		wait = DAEMON_REST_AFTER_UNDO
	}
	return time.tick_diff(r.alone_since, now) >= wait
}

@(test)
test_daemon_rests_only_with_nothing_to_do :: proc(t: ^testing.T) {
	d: Daemon
	t0 := time.tick_now()
	later := time.tick_add(t0, DAEMON_REST_AFTER)
	testing.expect(t, !daemon_rest_tick(&d, t0) && !daemon_rest_tick(&d, later), "no app yet: stays")
	append(&d.clients, Daemon_Client_Conn{fd = -1})
	defer delete(d.clients)
	testing.expect(t, !daemon_rest_tick(&d, t0))
	clear(&d.clients)
	testing.expect(t, !daemon_rest_tick(&d, t0), "the app may come back")
	testing.expect(t, daemon_rest_tick(&d, later), "quits")

	append(&d.schedules.list, Schedule{})
	defer delete(d.schedules.list)
	testing.expect(t, !daemon_rest_tick(&d, later), "a schedule keeps it")
	d.schedules.list[0].paused = true
	testing.expect(t, !daemon_rest_tick(&d, later), "the wait starts again")
	testing.expect(t, daemon_rest_tick(&d, time.tick_add(later, DAEMON_REST_AFTER)), "a paused one doesn't")

	append(&d.state.threads, Store_Thread{limit = {resume_at = 5}})
	defer delete(d.state.threads)
	testing.expect(t, !daemon_rest_tick(&d, later), "a paused session resumes by itself")
}

@(test)
test_an_ended_tab_keeps_its_text :: proc(t: ^testing.T) {
	testing.expect(t, dterm_ended_tab(&Dterm{exited = true}), "ended, still open in the app")
	testing.expect(t, !dterm_ended_tab(&Dterm{exited = true, closed = true}), "closed by the person")
	testing.expect(t, !dterm_ended_tab(&Dterm{running = true}), "running is counted on its own")
}

@(test)
test_scratch_daemon_rests_and_socket_loss_detected :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// A scratch daemon in /tmp with no client ever connecting still rests after DAEMON_REST_SCRATCH_NO_CLIENT.
	d: Daemon
	d.sock_path = "/tmp/diri-scratch-rest/daemon.sock"
	t0 := time.tick_now()
	testing.expect(t, !daemon_rest_tick(&d, t0))
	testing.expect(t, !daemon_rest_tick(&d, time.tick_add(t0, DAEMON_REST_AFTER)), "waits 60s before resting without a client")
	testing.expect(t, daemon_rest_tick(&d, time.tick_add(t0, DAEMON_REST_SCRATCH_NO_CLIENT)), "scratch daemon exits instead of lingering forever")

	// Socket inode check catches deleted or replaced sockets.
	p := fmt.tprintf("/tmp/diri-sock-ino-%d", diri_getpid())
	_ = os.write_entire_file(p, transmute([]u8)string("a"))
	defer os.remove(p)
	ino := daemon_sock_inode(p)
	testing.expect(t, ino != 0 && daemon_sock_matches(p, ino))
	// Replaced: the new file is made while the old one still exists, so it can't share its inode.
	p2 := fmt.tprintf("%s.new", p)
	_ = os.write_entire_file(p2, transmute([]u8)string("b"))
	defer os.remove(p2)
	_ = os.rename(p2, p)
	testing.expect(t, daemon_sock_inode(p) != 0 && !daemon_sock_matches(p, ino), "replaced socket inode mismatch detected")
	_ = os.remove(p)
	testing.expect(t, !daemon_sock_matches(p, ino), "deleted socket detected")
}
