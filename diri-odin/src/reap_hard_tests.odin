#+build darwin, linux
package diri

import "core:testing"

// A replaced agent that ignores SIGTERM gets SIGKILL once its grace is up; a reaped one is
// forgotten, since its pid may be someone else's by then. Any number of them at once.
@(test)
test_replaced_agent_ignoring_sigterm_is_killed :: proc(t: ^testing.T) {
	d: Daemon
	defer {delete(d.reap_pids); delete(d.reap_hard)}
	N :: 10 // more than any fixed list would hold
	pids: [N]i32
	fds: [N * 3]i32
	defer for fd in fds do if fd > 0 do diri_fd_close(fd)
	argv := []cstring{"/bin/sh", "-c", "trap '' TERM; while :; do sleep 1; done", nil}
	for i in 0 ..< N {
		pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
		if !testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0) do return
		pids[i] = pid
		fds[i * 3], fds[i * 3 + 1], fds[i * 3 + 2] = in_fd, out_fd, err_fd
	}
	defer for p in pids do if p > 0 do diri_proc_kill_group_hard(p) // only if a check failed: ours, by pid
	diri_sleep_ms(200) // the traps are set
	for p in pids {
		diri_proc_kill_group(p)
		append(&d.reap_pids, p)
		daemon_reap_hard_later(&d, p)
	}
	testing.expect_value(t, len(d.reap_hard), N)

	reap :: proc(d: ^Daemon, pid: i32) -> bool {
		ec: i32 = 0
		if diri_proc_wait_nonblock(pid, &ec) == 0 do return false
		for p, i in d.reap_pids do if p == pid {ordered_remove(&d.reap_pids, i); break}
		return true
	}
	daemon_reap_hard_tick(&d) // before the grace: left alone
	diri_sleep_ms(300)
	for p in pids do if !testing.expect(t, !reap(&d, p), "SIGTERM alone doesn't end it") do return
	testing.expect_value(t, len(d.reap_hard), N)

	for &r in d.reap_hard do r.at_ms = diri_awake_ms() // the grace is up
	daemon_reap_hard_tick(&d)
	testing.expect_value(t, len(d.reap_hard), 0)
	for &p in pids {
		gone := false
		for _ in 0 ..< 200 {
			if reap(&d, p) {gone = true; break}
			diri_sleep_ms(10)
		}
		testing.expect(t, gone, "SIGKILL ended it")
		if gone do p = 0
	}

	// Reaped before its time: the entry goes, nothing is signalled.
	append(&d.reap_hard, Reap_Due{pid = 999_999, at_ms = diri_awake_ms() + 60_000})
	daemon_reap_hard_tick(&d)
	testing.expect_value(t, len(d.reap_hard), 0)
}
