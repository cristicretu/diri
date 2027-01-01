package diri

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"

// ── Starting a command ───────────────────────────────────────────────────────
// os.process_start forks this (many-threaded) process. When the command can't start, e.g. its folder
// was deleted, the fork calls exit(), which runs AppKit's exit handlers in a half-copied process and
// crashes: a macOS crash report for the app, though the app was fine. The fork also inherits whatever
// another thread just opened, and a program holding a copy of a pipe keeps its reader waiting.
// posix_spawn has neither problem. Same arguments and results.

foreign import proc_libc { SYSTEM_LIB }

@(default_calling_convention = "c", private = "file")
foreign proc_libc {
	posix_spawn_file_actions_addopen :: proc(fa: rawptr, fd: c.int, path: cstring, oflag: c.int, mode: posix.mode_t) -> c.int ---
	posix_spawn_file_actions_addchdir_np :: proc(fa: rawptr, path: cstring) -> c.int ---
}

@(private = "file")
PROC_SPAWN_FLAGS :: c.short(0x4000 when ODIN_OS == .Darwin else 0) // POSIX_SPAWN_CLOEXEC_DEFAULT
@(private = "file")
PROC_SPAWN_OWN_GROUP :: c.short(0x80 when ODIN_OS == .Windows else 0x0002) // Windows: own Job (.own); Darwin/Linux: POSIX_SPAWN_SETPGROUP (default pgroup 0 = child pid)

proc_start :: proc(desc: os.Process_Desc, own_group := false) -> (process: os.Process, err: os.Error) {
	if len(desc.command) == 0 do return {}, .Invalid_Path
	exe := desc.command[0]
	if ODIN_OS != .Windows && strings.index_byte(exe, '/') < 0 { // Windows' own posix_spawn looks on PATH
		found := ""
		path := os.get_env("PATH", context.temp_allocator)
		for dir in strings.split_iterator(&path, ":") {
			if len(dir) == 0 do continue
			full := strings.concatenate({dir, "/", exe}, context.temp_allocator)
			if os.is_file(full) && posix.access(strings.clone_to_cstring(full, context.temp_allocator), {.X_OK}) == .OK {
				found = full
				break
			}
		}
		if len(found) == 0 do return {}, .Not_Exist
		exe = found
	}
	argv := make([]cstring, len(desc.command) + 1, context.temp_allocator)
	for a, i in desc.command do argv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	env := posix.process_environ()
	if desc.env != nil {
		cenv := make([]cstring, len(desc.env) + 1, context.temp_allocator)
		for e, i in desc.env do cenv[i] = strings.clone_to_cstring(e, context.temp_allocator)
		env = raw_data(cenv)
	}
	fa: [256]u8 // opaque posix_spawn_file_actions_t
	at: [512]u8 // opaque posix_spawnattr_t
	posix_spawn_file_actions_init(&fa)
	defer posix_spawn_file_actions_destroy(&fa)
	posix_spawnattr_init(&at)
	defer posix_spawnattr_destroy(&at)
	flags := PROC_SPAWN_FLAGS
	if own_group do flags |= PROC_SPAWN_OWN_GROUP
	posix_spawnattr_setflags(&at, flags)
	for f, i in ([3]^os.File{desc.stdin, desc.stdout, desc.stderr}) {
		if f != nil do posix_spawn_file_actions_adddup2(&fa, c.int(os.fd(f)), c.int(i))
		else do posix_spawn_file_actions_addopen(&fa, c.int(i), "/dev/null", c.int(2), {}) // O_RDWR
	}
	if len(desc.working_dir) > 0 do posix_spawn_file_actions_addchdir_np(&fa, strings.clone_to_cstring(desc.working_dir, context.temp_allocator))
	pid: posix.pid_t
	if r := posix.posix_spawn(&pid, strings.clone_to_cstring(exe, context.temp_allocator), &fa, &at, raw_data(argv), env); r != .NONE {
		return {}, os.Platform_Error(r)
	}
	process, _ = os.process_open(int(pid))
	process.pid = int(pid)
	return process, nil
}

// ── Running a command and capturing its output, without spinning ─────────────
// core:os's process_exec waits for output by polling both pipes with a zero timeout in a loop, so
// it burns a whole core for as long as the command runs. In the live app a `gh pr list`, `git
// diff` or `git status` behind the workspace card or PR tracking held 80-90 % of a core for 1-3 s
// with nobody touching the window (`sample` of the installed app: 2,886 of 3,227 ms of a
// background worker in os.pipe_has_data). This is the same call with the same results; it
// blocks in poll() until a pipe has data or closes, and reads 64 KiB at a time.
// `timeout_ms` > 0: the command and all it started are ended after that long, and `err` is .Timeout.
proc_exec :: proc(
	desc: os.Process_Desc,
	allocator: runtime.Allocator,
	timeout_ms := 0,
	output_limits := [2]int{}, // stdout and stderr, in bytes. Zero means unlimited.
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
		process = proc_start(d, own_group = timeout_ms > 0) or_return
	}
	// On Windows a timed command also owns a Job and a process handle in
	// win_start's child table. os.process_wait closes only Odin's handle.
	// Reap the table entry after the last wait, including on early returns.
	defer if ODIN_OS == .Windows && timeout_ms > 0 do _ = diri_proc_wait_nonblock(i32(process.pid), nil)
	started := time.tick_now()

	out_b := make([dynamic]byte, allocator)
	err_b := make([dynamic]byte, allocator)
	buf: [65536]u8 = ---
	fds := [2]posix.pollfd{{fd = posix.FD(os.fd(stdout_r)), events = {.IN}}, {fd = posix.FD(os.fd(stderr_r)), events = {.IN}}}
	open := 2
	for open > 0 {
		wait := i32(-1)
		if timeout_ms > 0 {
			left := timeout_ms - int(time.duration_milliseconds(time.tick_since(started)))
			if left <= 0 {
				err = .Timeout
				break
			}
			wait = i32(left)
		}
		if posix.poll(raw_data(fds[:]), 2, wait) < 0 {
			if posix.errno() == .EINTR do continue
			err = os.Platform_Error(posix.errno())
			break
		}
		for i in 0 ..< 2 {
			if fds[i].fd < 0 || fds[i].revents == {} do continue
			n := posix.read(fds[i].fd, raw_data(buf[:]), len(buf))
			if n > 0 {
				dst := i == 0 ? &out_b : &err_b
				if output_limits[i] > 0 && len(dst^) + int(n) > output_limits[i] {
					err = .Short_Buffer
					break
				}
				append(dst, ..buf[:n])
			} else if n == 0 || posix.errno() != .EINTR && posix.errno() != .EAGAIN {
				fds[i].fd = -1 // EOF (or a dead pipe): poll ignores negative fds
				open -= 1
			}
		}
		if err != nil do break
	}
	// Closing both pipes does not imply the child has exited.
	if err == nil && timeout_ms > 0 {
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(started)))
		state, err = os.process_wait(process, timeout = time.Duration(max(0, left)) * time.Millisecond)
		if state.exited do return state, out_b[:], err_b[:], err
		err = .Timeout
	}
	stdout = out_b[:]
	stderr = err_b[:]
	if (err == .Timeout || err == .Short_Buffer) && timeout_ms > 0 && process.pid > 1 { // asked first: git puts its lock files away
		diri_proc_kill_group(i32(process.pid))
		state, _ = os.process_wait(process, timeout = 3 * time.Second)
		diri_proc_kill_group_hard(i32(process.pid))
		if !state.exited do state, _ = os.process_wait(process)
		return
	}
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

@(test)
test_proc_exec_ends_a_command_that_takes_too_long :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		t0 := time.tick_now()
		// The child it left behind keeps the pipes open; it has to go too.
		_, out, _, err := proc_exec(os.Process_Desc{command = {"/bin/sh", "-c", "echo on; sleep 60 & wait"}}, context.temp_allocator, timeout_ms = 300)
		testing.expect_value(t, err, os.Error(os.General_Error.Timeout))
		testing.expect_value(t, string(out), "on\n")
		testing.expect(t, time.duration_seconds(time.tick_since(t0)) < 10, "it was ended")
		st, _, _, ok := proc_exec(os.Process_Desc{command = {"/bin/sh", "-c", "exit 0"}}, context.temp_allocator, timeout_ms = 10_000)
		testing.expect(t, ok == nil && st.exit_code == 0, "one that is quick is left alone")
	}
}

// This thread's CPU time: other tests running in parallel don't count.
@(private = "file")
proc_exec_test_cpu_ms :: proc() -> f64 {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return f64(ts.tv_sec) * 1000 + f64(ts.tv_nsec) / 1e6
}

@(test)
test_proc_start_failures_are_errors :: proc(t: ^testing.T) {
	_, _, _, e1 := proc_exec(os.Process_Desc{command = {"/bin/echo", "x"}, working_dir = "/nonexistent-folder-for-diri"}, context.temp_allocator)
	testing.expect(t, e1 != nil, "a folder that is gone")
	_, _, _, e2 := proc_exec(os.Process_Desc{command = {"no-such-program-for-diri"}}, context.temp_allocator)
	testing.expect(t, e2 != nil, "a program that isn't installed")
	_, out, _, e3 := proc_exec(os.Process_Desc{command = {"sh", "-c", "pwd; echo $A; ls /dev/fd | wc -l"}, working_dir = "/usr", env = {"A=b", "PATH=/usr/bin:/bin"}}, context.temp_allocator)
	testing.expect_value(t, e3, nil)
	testing.expect(t, strings.has_prefix(string(out), "/usr\nb\n"), string(out))
}
