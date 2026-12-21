package diri

import "core:strings"
import "core:testing"
import "../sysport/posix"

@(private = "file")
stdin_rig :: proc() -> (r, w: posix.FD) {
	fds: [2]posix.FD
	_ = posix.pipe(&fds)
	posix.fcntl(fds[0], .SETFL, posix.O_NONBLOCK)
	posix.fcntl(fds[1], .SETFL, posix.O_NONBLOCK) // as diri_proc_spawn_argv_stdin leaves it
	return fds[0], fds[1]
}

// Reads what the pipe holds now (an agent catching up), flushing the daemon's queue in between.
@(private = "file")
stdin_drain :: proc(r: posix.FD, out: ^[dynamic]u8) -> (eof: bool) {
	buf: [65536]u8
	for _ in 0 ..< 10_000 {
		_ = daemon_stdin_flush()
		n := posix.read(r, raw_data(buf[:]), len(buf))
		if n == 0 do return true
		if n > 0 {
			append(out, ..buf[:n])
			continue
		}
		if len(g_daemon_stdin_out) == 0 do return false
	}
	return false
}

// #1604 follow-up: a prompt bigger than the pipe reached an agent that was slow to start reading
// as its first 64 KB; the rest was dropped and stdin closed. Now it waits in the daemon's queue.
@(test)
test_agent_stdin_queues_what_the_pipe_will_not_take :: proc(t: ^testing.T) {
	diri_posix_ignore_sigpipe() // as the daemon does: a write to an exited agent is an error, not a kill
	d: Daemon
	prev := g_daemon_out
	g_daemon_out = &d
	defer g_daemon_out = prev
	defer {
		for &q in g_daemon_stdin_out do delete(q.tx)
		clear(&g_daemon_stdin_out)
	}

	big := strings.repeat("x", 300_000, context.temp_allocator)
	{
		r, w := stdin_rig()
		defer posix.close(r)
		testing.expect(t, daemon_job_send_line(i32(w), big), "a big prompt is accepted without waiting")
		testing.expect(t, daemon_job_send_line(i32(w), "after"), "later lines queue behind it")
		testing.expect_value(t, len(g_daemon_stdin_out), 1)
		got := make([dynamic]u8, context.temp_allocator)
		_ = stdin_drain(r, &got)
		testing.expect_value(t, len(got), len(big) + 1 + len("after") + 1)
		testing.expect(t, string(got[:]) == strings.concatenate({big, "\nafter\n"}, context.temp_allocator), "every byte, in order")
		testing.expect_value(t, len(g_daemon_stdin_out), 0)
		posix.close(w)
	}
	{
		// A close asked for while input is queued waits for it: the agent reads all, then EOF.
		r, w := stdin_rig()
		defer posix.close(r)
		testing.expect(t, daemon_job_send_line(i32(w), big))
		daemon_job_close_stdin(i32(w))
		got := make([dynamic]u8, context.temp_allocator)
		testing.expect(t, stdin_drain(r, &got), "EOF once the queue is written")
		testing.expect_value(t, len(got), len(big) + 1)
	}
	{
		// A torn-down job drops its queue and closes at once.
		r, w := stdin_rig()
		defer posix.close(r)
		testing.expect(t, daemon_job_send_line(i32(w), big))
		daemon_job_drop_stdin(i32(w))
		testing.expect_value(t, len(g_daemon_stdin_out), 0)
		got := make([dynamic]u8, context.temp_allocator)
		testing.expect(t, stdin_drain(r, &got), "EOF right after what the pipe held")
		testing.expect(t, len(got) < len(big), "the rest was dropped")
	}
	{
		// The agent exited: the queue goes, nothing is written to a dead fd later.
		r, w := stdin_rig()
		testing.expect(t, daemon_job_send_line(i32(w), big))
		posix.close(r)
		testing.expect(t, !daemon_stdin_flush())
		testing.expect_value(t, len(g_daemon_stdin_out), 0)
		posix.close(w)
	}
	{
		// A small line still goes straight to the pipe.
		r, w := stdin_rig()
		defer posix.close(r)
		defer posix.close(w)
		testing.expect(t, daemon_job_send_line(i32(w), "hi"))
		testing.expect_value(t, len(g_daemon_stdin_out), 0)
	}
}
