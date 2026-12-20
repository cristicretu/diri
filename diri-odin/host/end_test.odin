#+build !windows
package main

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
test_end_wait_empty_exe_returns_immediately :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	procs: [dynamic]End_Proc
	defer delete(procs)
	// Simulate an empty exe (e.g. fg_pid_exe failed on a racing/reaped child):
	// end_wait_and_kill must treat it as gone immediately rather than hanging 6s.
	append(&procs, End_Proc{pid = 999_999, exe = ""})
	start := time.tick_now()
	end_wait_and_kill(0, 0, &procs)
	elapsed_ms := time.duration_milliseconds(time.tick_since(start))
	testing.expect_value(t, len(procs), 0)
	testing.expectf(t, elapsed_ms < 1000, "empty exe hung for %.0f ms", elapsed_ms)
}

@(test)
test_end_tree_skips_detached_setsid_child :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p_det, p_same: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&p_det), posix.result.OK) do return
	if !testing.expect_value(t, posix.pipe(&p_same), posix.result.OK) {
		posix.close(p_det[0]); posix.close(p_det[1])
		return
	}

	parent := posix.fork()
	if parent == 0 {
		posix.close(p_det[0]); posix.close(p_same[0])
		posix.setsid()

		if det := posix.fork(); det == 0 {
			posix.close(p_same[1])
			_ = posix.setsid()
			me := i32(posix.getpid())
			posix.write(p_det[1], ([^]u8)(&me), size_of(me))
			posix.close(p_det[1])
			for {
				ts := posix.timespec{tv_sec = 60}
				posix.nanosleep(&ts, nil)
			}
		}
		posix.close(p_det[1])

		if same := posix.fork(); same == 0 {
			me := i32(posix.getpid())
			posix.write(p_same[1], ([^]u8)(&me), size_of(me))
			posix.close(p_same[1])
			for {
				ts := posix.timespec{tv_sec = 60}
				posix.nanosleep(&ts, nil)
			}
		}
		posix.close(p_same[1])

		for {
			ts := posix.timespec{tv_sec = 60}
			posix.nanosleep(&ts, nil)
		}
	}
	posix.close(p_det[1]); posix.close(p_same[1])
	defer {
		posix.close(p_det[0])
		posix.close(p_same[0])
	}
	if !testing.expect(t, parent > 0, "fork parent") do return

	det_pid, same_pid: i32
	n_det := posix.read(p_det[0], ([^]u8)(&det_pid), size_of(det_pid))
	n_same := posix.read(p_same[0], ([^]u8)(&same_pid), size_of(same_pid))
	defer {
		if det_pid > 1 do posix.kill(posix.pid_t(det_pid), .SIGKILL)
		if same_pid > 1 do posix.kill(posix.pid_t(same_pid), .SIGKILL)
		posix.kill(parent, .SIGKILL)
		st: c.int
		posix.waitpid(parent, &st, {})
	}
	if !testing.expect(t, n_det == size_of(det_pid) && det_pid > 1, "detached child started") do return
	if !testing.expect(t, n_same == size_of(same_pid) && same_pid > 1, "same-session child started") do return

	session := posix.getsid(parent)
	testing.expect(t, session > 0 && posix.getsid(posix.pid_t(same_pid)) == session, "same child is in parent session")
	testing.expect(t, posix.getsid(posix.pid_t(det_pid)) != session, "detached child is in a different session")

	exe := fg_pid_exe(i32(parent))
	if !testing.expect(t, len(exe) > 0, "parent exe") do return
	procs: [dynamic]End_Proc
	defer {
		for p in procs do delete(p.exe)
		delete(procs)
	}
	append(&procs, End_Proc{i32(parent), strings.clone(exe)})
	end_tree(&procs, session)

	has_same, has_det := false, false
	for p in procs {
		if p.pid == same_pid do has_same = true
		if p.pid == det_pid do has_det = true
	}
	testing.expect(t, has_same, "same-session child included in end_tree")
	testing.expect(t, !has_det, "detached setsid() child excluded from end_tree")
}
