package diri

import "base:runtime"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"

// ── Running a command and capturing its output, without spinning ─────────────
// core:os's process_exec waits for output by polling both pipes with a zero timeout in a loop, so
// it burns a whole core for as long as the command runs. In the live app a `gh pr list`, `git
// diff` or `git status` behind the workspace card or PR tracking held 80-90 % of a core for 1-3 s
// with nobody touching the window (`sample` of the installed app: 2,886 of 3,227 ms of a
// background worker in os.pipe_has_data). This is the same call with the same results; it
// blocks in poll() until a pipe has data or closes, and reads 64 KiB at a time.
proc_exec :: proc(
	desc: os.Process_Desc,
	allocator: runtime.Allocator,
) -> (
	state: os.Process_State,
	stdout: []byte,
	stderr: []byte,
	err: os.Error,
) {
	stdout_r, stdout_w := os.pipe() or_return
	defer os.close(stdout_r)
	stderr_r, stderr_w := os.pipe() or_return
	defer os.close(stderr_r)

	process: os.Process
	{
		// The write ends close here whatever happens, so the read ends see EOF when the child exits.
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		d := desc
		d.stdout = stdout_w
		d.stderr = stderr_w
		process = os.process_start(d) or_return
	}

	out_b := make([dynamic]byte, allocator)
	err_b := make([dynamic]byte, allocator)
	buf: [65536]u8 = ---
	fds := [2]posix.pollfd{{fd = posix.FD(os.fd(stdout_r)), events = {.IN}}, {fd = posix.FD(os.fd(stderr_r)), events = {.IN}}}
	open := 2
	for open > 0 {
		if posix.poll(raw_data(fds[:]), 2, -1) < 0 {
			if posix.errno() == .EINTR do continue
			err = os.Platform_Error(posix.errno())
			break
		}
		for i in 0 ..< 2 {
			if fds[i].fd < 0 || fds[i].revents == {} do continue
			n := posix.read(fds[i].fd, raw_data(buf[:]), len(buf))
			if n > 0 {
				append(i == 0 ? &out_b : &err_b, ..buf[:n])
			} else if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN {
				fds[i].fd = -1 // EOF (or a dead pipe): poll ignores negative fds
				open -= 1
			}
		}
	}
	stdout = out_b[:]
	stderr = err_b[:]
	if err != nil {
		state, _ = os.process_wait(process, timeout = 0)
		if !state.exited {
			_ = os.process_kill(process)
			state, _ = os.process_wait(process)
		}
		return
	}
	state, err = os.process_wait(process)
	return
}

@(test)
test_proc_exec_captures_output_without_spinning :: proc(t: ^testing.T) {
	cpu0 := proc_exec_test_cpu_ms()
	t0 := time.tick_now()
	st, out, errb, err := proc_exec(os.Process_Desc{command = {"/bin/sh", "-c", "printf hello; sleep 0.4; printf ' world'; printf oops >&2; exit 3"}}, context.temp_allocator)
	wall := time.duration_milliseconds(time.tick_since(t0))
	cpu := proc_exec_test_cpu_ms() - cpu0
	testing.expect_value(t, err, nil)
	testing.expect(t, st.exited, "the command exited")
	testing.expect_value(t, st.exit_code, 3)
	testing.expect_value(t, string(out), "hello world")
	testing.expect_value(t, string(errb), "oops")
	testing.expect(t, wall >= 380, "waited for the command")
	// The old loop spent the whole 400 ms on CPU. Other tests run beside this one, so the bound
	// is generous; it still catches a spin.
	testing.expectf(t, cpu < 150, "%.1f ms CPU for a 400 ms command", cpu)

	// More than one pipe buffer of output, and an empty stderr.
	st2, out2, err2b, e2 := proc_exec(os.Process_Desc{command = {"/bin/sh", "-c", "head -c 300000 /dev/zero"}}, context.temp_allocator)
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, st2.exit_code, 0)
	testing.expect_value(t, len(out2), 300000)
	testing.expect_value(t, len(err2b), 0)
}

// This thread's CPU time: other tests running in parallel don't count.
@(private = "file")
proc_exec_test_cpu_ms :: proc() -> f64 {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return f64(ts.tv_sec) * 1000 + f64(ts.tv_nsec) / 1e6
}
