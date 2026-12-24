package diri

// Zero-subprocess, zero-sleep tests powered by explicit Runtime_Caps structs.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

// ── Fake harness ─────────────────────────────────────────────────────────────

@(private = "file")
Cap_Fake :: struct {
	now_ms:        i64,
	sleep_total:   i64,
	pid_self:      i32,
	// Fake filesystem (in-memory).
	executable:    map[string]bool,
	files:         map[string][]u8,
	fail_write:    bool,
	corrupt_read:  string, // path whose read_file returns corrupted bytes
	unlinked:      [dynamic]string,
	// Fake process / fd state.
	spawn_ok:      bool,
	spawn_pid:     i32,
	stdout_chunks: [dynamic]string,
	chunk_idx:     int,
	wait_after:    int, // polls before process exits (-1 = hangs until killed)
	wait_polls:    int,
	exit_code:     i32,
	killed_pids:   [dynamic]i32,
	sent_lines:    [dynamic]string,
	send_fail:     bool,
	closed_fds:    [dynamic]i32,
	cloexec_ops:   [dynamic][2]i32, // {fd, on ? 1 : 0}
	exec_errno:    i32,
	exec_called:   int,
}

@(private = "file")
cap_fake_destroy :: proc(f: ^Cap_Fake) {
	delete(f.executable)
	for k, v in f.files {
		delete(k)
		delete(v)
	}
	delete(f.files)
	for s in f.unlinked do delete(s)
	delete(f.unlinked)
	delete(f.stdout_chunks)
	delete(f.killed_pids)
	for s in f.sent_lines do delete(s)
	delete(f.sent_lines)
	delete(f.closed_fds)
	delete(f.cloexec_ops)
}

@(private = "file")
cap_fake_set_file :: proc(f: ^Cap_Fake, path, body: string, executable := false) {
	if old, exists := f.files[path]; exists {
		delete(old)
		f.files[path] = transmute([]u8)strings.clone(body)
	} else {
		f.files[strings.clone(path)] = transmute([]u8)strings.clone(body)
	}
	if executable do f.executable[path] = true
}

@(private = "file")
cap_fake_caps :: proc(f: ^Cap_Fake) -> Runtime_Caps {
	return Runtime_Caps{
		clock = Clock_Cap{
			ctx = f,
			now_ms = proc(p: rawptr) -> i64 {
				return (^Cap_Fake)(p).now_ms
			},
			now_unix = proc(p: rawptr) -> i64 {
				return (^Cap_Fake)(p).now_ms / 1000
			},
			sleep_ms = proc(p: rawptr, ms: i32) {
				ff := (^Cap_Fake)(p)
				ff.now_ms += i64(ms)
				ff.sleep_total += i64(ms)
			},
		},
		fs = Fs_Cap{
			ctx = f,
			is_executable = proc(p: rawptr, path: string) -> bool {
				return (^Cap_Fake)(p).executable[path]
			},
			read_file = proc(p: rawptr, path: string, allocator: runtime.Allocator) -> ([]u8, bool) {
				ff := (^Cap_Fake)(p)
				if len(ff.corrupt_read) > 0 && path == ff.corrupt_read {
					return transmute([]u8)strings.clone("corrupted", allocator), true
				}
				data, ok := ff.files[path]
				if !ok do return nil, false
				out := make([]u8, len(data), allocator)
				copy(out, data)
				return out, true
			},
			atomic_write = proc(p: rawptr, path: string, data: []u8) -> bool {
				ff := (^Cap_Fake)(p)
				if ff.fail_write do return false
				cp := make([]u8, len(data))
				copy(cp, data)
				if old, exists := ff.files[path]; exists {
					delete(old)
					ff.files[path] = cp
				} else {
					ff.files[strings.clone(path)] = cp
				}
				return true
			},
			unlink = proc(p: rawptr, path: string) {
				ff := (^Cap_Fake)(p)
				append(&ff.unlinked, strings.clone(path))
				if path in ff.files {
					k, v := delete_key(&ff.files, path)
					delete(k)
					delete(v)
				}
			},
		},
		proc_ = Proc_Cap{
			ctx = f,
			getpid = proc(p: rawptr) -> i32 {
				ff := (^Cap_Fake)(p)
				return ff.pid_self > 0 ? ff.pid_self : 9001
			},
			spawn_argv = proc(p: rawptr, argv: []cstring, cwd: string) -> (pid, out_fd, err_fd: i32, ok: bool) {
				ff := (^Cap_Fake)(p)
				if !ff.spawn_ok do return -1, -1, -1, false
				return ff.spawn_pid > 0 ? ff.spawn_pid : 4242, 101, 102, true
			},
			fd_read_nonblock = proc(p: rawptr, fd: i32, buf: []u8) -> i32 {
				ff := (^Cap_Fake)(p)
				if ff.chunk_idx >= len(ff.stdout_chunks) do return -1 // EOF
				chunk := ff.stdout_chunks[ff.chunk_idx]
				ff.chunk_idx += 1
				if len(chunk) == 0 do return 0 // EAGAIN
				n := min(len(chunk), len(buf))
				copy(buf[:n], chunk[:n])
				return i32(n)
			},
			fd_close = proc(p: rawptr, fd: i32) {
				append(&(^Cap_Fake)(p).closed_fds, fd)
			},
			fd_set_cloexec = proc(p: rawptr, fd: i32, on: bool) {
				append(&(^Cap_Fake)(p).cloexec_ops, [2]i32{fd, on ? 1 : 0})
			},
			wait_nonblock = proc(p: rawptr, pid: i32) -> (exit_code: i32, exited: bool) {
				ff := (^Cap_Fake)(p)
				ff.wait_polls += 1
				if ff.wait_after < 0 {
					// Hung until explicitly killed.
					for k in ff.killed_pids do if k == pid do return 137, true
					return 0, false
				}
				if ff.wait_polls >= ff.wait_after do return ff.exit_code, true
				return 0, false
			},
			kill_group = proc(p: rawptr, pid: i32) {
				append(&(^Cap_Fake)(p).killed_pids, pid)
			},
			exec_argv = proc(p: rawptr, path: cstring, argv: []cstring) -> i32 {
				ff := (^Cap_Fake)(p)
				ff.exec_called += 1
				return ff.exec_errno
			},
			send_line = proc(p: rawptr, fd: i32, line: string) -> bool {
				ff := (^Cap_Fake)(p)
				if ff.send_fail do return false
				append(&ff.sent_lines, strings.clone(line))
				return true
			},
		},
	}
}

// ── ACP driver tests via Runtime_Caps ────────────────────────────────────────

@(test)
test_caps_acp_cancel_grace_kills_after_deadline :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := Cap_Fake{now_ms = 10_000}
	defer cap_fake_destroy(&f)
	caps := cap_fake_caps(&f)

	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	r := new(Acp_Run)
	r.phase = .Prompt
	r.session_id = strings.clone("sess-42")
	job := Daemon_Job{pid = 777, stdin_fd = 9, acp = r}
	defer acp_run_free(&job)

	testing.expect(t, acp_job_cancel_with(&d, &job, &caps), "cancel sends session/cancel")
	testing.expect_value(t, len(f.sent_lines), 1)
	testing.expect(t, strings.contains(f.sent_lines[0], `"method":"session/cancel"`), "cancel JSON-RPC sent")
	testing.expect(t, strings.contains(f.sent_lines[0], `"sess-42"`), "cancel names session")
	testing.expect_value(t, r.cancel_at_ms, i64(10_000))

	// Exactly at grace deadline: still alive.
	f.now_ms = 10_000 + ACP_CANCEL_GRACE_MS
	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 0)
	testing.expect(t, !r.killed, "not killed at exact boundary")

	// 1 ms past grace deadline: process group is killed once.
	f.now_ms = 10_000 + ACP_CANCEL_GRACE_MS + 1
	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 1)
	testing.expect_value(t, f.killed_pids[0], i32(777))
	testing.expect(t, r.killed, "marked killed")

	// Further ticks never double-kill.
	f.now_ms += 10_000
	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 1)
}

@(test)
test_caps_acp_close_grace_and_completed_cancel :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := Cap_Fake{now_ms = 5_000}
	defer cap_fake_destroy(&f)
	caps := cap_fake_caps(&f)

	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	// Completed turn past cancel grace is not killed while not in Closing phase.
	r := new(Acp_Run)
	r.phase = .Prompt
	r.cancel_at_ms = 1_000
	r.completed = true
	job := Daemon_Job{pid = 888, acp = r}
	defer acp_run_free(&job)

	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 0)

	// Closing phase past ACP_CLOSE_GRACE_MS triggers kill.
	r.phase = .Closing
	r.close_at_ms = 5_000
	f.now_ms = 5_000 + ACP_CLOSE_GRACE_MS
	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 0)

	f.now_ms = 5_000 + ACP_CLOSE_GRACE_MS + 1
	acp_job_tick_with(&d, &job, &caps)
	testing.expect_value(t, len(f.killed_pids), 1)
	testing.expect_value(t, f.killed_pids[0], i32(888))
}

@(test)
test_caps_acp_send_failure_closes_stdin :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := Cap_Fake{now_ms = 1_000, send_fail = true}
	defer cap_fake_destroy(&f)
	caps := cap_fake_caps(&f)

	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	r := new(Acp_Run)
	r.phase = .Prompt
	r.session_id = strings.clone("s1")
	job := Daemon_Job{pid = 55, stdin_fd = 17, acp = r}
	defer acp_run_free(&job)

	testing.expect(t, !acp_job_cancel_with(&d, &job, &caps), "cancel reports write failure")
	testing.expect_value(t, job.stdin_fd, i32(-1))
	testing.expect_value(t, len(f.closed_fds), 1)
	testing.expect_value(t, f.closed_fds[0], i32(17))
}

// ── Daemon handoff tests via Runtime_Caps ────────────────────────────────────

@(test)
test_caps_handoff_probe_cases_without_subprocess :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Not executable -> refused immediately.
	{
		f := Cap_Fake{}
		defer cap_fake_destroy(&f)
		caps := cap_fake_caps(&f)
		_, _, ok := daemon_handoff_probe_with("/virtual/missing", &caps)
		testing.expect(t, !ok, "missing binary refused")
	}

	// 2. Executable without handoff marker -> refused before spawning.
	{
		f := Cap_Fake{spawn_ok = true}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/old-diri", "plain binary without marker", true)
		caps := cap_fake_caps(&f)
		_, _, ok := daemon_handoff_probe_with("/virtual/old-diri", &caps)
		testing.expect(t, !ok, "old binary without marker refused")
		testing.expect_value(t, f.wait_polls, 0)
	}

	// 3. Valid caps split across chunks + EAGAIN -> parsed cleanly.
	{
		f := Cap_Fake{spawn_ok = true, spawn_pid = 313, wait_after = 2, exit_code = 0}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/new-diri", "elf ... diri-handoff %d ...", true)
		append(&f.stdout_chunks, "diri-hand", "", "off 1 build-xyz g1234\n")
		caps := cap_fake_caps(&f)
		ver, build, ok := daemon_handoff_probe_with("/virtual/new-diri", &caps)
		testing.expect(t, ok, "valid probe accepted")
		testing.expect_value(t, ver, 1)
		testing.expect_value(t, build, "build-xyz")
		testing.expect_value(t, len(f.killed_pids), 0)
	}

	// 4. Hung probe -> killed after 5 s of virtual sleeps (zero wall sleep).
	{
		f := Cap_Fake{spawn_ok = true, spawn_pid = 616, wait_after = -1}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/hung-diri", "elf ... diri-handoff %d ...", true)
		append(&f.stdout_chunks, "")
		caps := cap_fake_caps(&f)
		_, _, ok := daemon_handoff_probe_with("/virtual/hung-diri", &caps)
		testing.expect(t, !ok, "hung probe fails")
		testing.expect_value(t, len(f.killed_pids), 1)
		testing.expect_value(t, f.killed_pids[0], i32(616))
		testing.expect_value(t, f.sleep_total, i64(5000))
	}
}

@(test)
test_caps_handoff_exec_rollback_without_os_calls :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	make_daemon :: proc(d: ^Daemon) {
		d.listen_fd = 11
		d.sock_path = "/virtual/diri.sock"
		d.state_path = "" // keeps daemon_save_state a pure no-op
		d.build_id = "build-old"
		store_state_init(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-1"), title = strings.clone("T"), model_id = strings.clone(DEFAULT_MODEL_ID), running = true})
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-1"), provider = .Claude, pid = 500, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	}
	free_daemon :: proc(d: ^Daemon) {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}

	// 1. Same build without force -> noop, no exec attempted.
	{
		f := Cap_Fake{spawn_ok = true, wait_after = 1, pid_self = 77}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/diri", "diri-handoff %d", true)
		append(&f.stdout_chunks, "diri-handoff 1 build-old g1\n")
		caps := cap_fake_caps(&f)
		d: Daemon
		make_daemon(&d)
		defer free_daemon(&d)
		err, noop := daemon_handoff_exec_with(&d, "/virtual/diri", false, &caps)
		testing.expect_value(t, err, "")
		testing.expect(t, noop, "same build is a noop")
		testing.expect_value(t, f.exec_called, 0)
	}

	// 2. Readback mismatch -> unlinks handoff file and never clears CLOEXEC or execs.
	{
		f := Cap_Fake{spawn_ok = true, wait_after = 1, pid_self = 77, corrupt_read = "/virtual/diri.sock.handoff-77.json"}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/diri", "diri-handoff %d", true)
		append(&f.stdout_chunks, "diri-handoff 1 build-new g2\n")
		caps := cap_fake_caps(&f)
		d: Daemon
		make_daemon(&d)
		defer free_daemon(&d)
		err, noop := daemon_handoff_exec_with(&d, "/virtual/diri", false, &caps)
		testing.expect(t, len(err) > 0 && !noop, "readback mismatch fails")
		testing.expect_value(t, len(f.unlinked), 1)
		testing.expect_value(t, f.unlinked[0], "/virtual/diri.sock.handoff-77.json")
		testing.expect_value(t, len(f.cloexec_ops), 0)
		testing.expect_value(t, f.exec_called, 0)
	}

	// 3. exec_argv returns EACCES -> restores CLOEXEC on listen_fd and unlinks handoff file.
	{
		f := Cap_Fake{spawn_ok = true, wait_after = 1, pid_self = 77, exec_errno = 13}
		defer cap_fake_destroy(&f)
		cap_fake_set_file(&f, "/virtual/diri", "diri-handoff %d", true)
		append(&f.stdout_chunks, "diri-handoff 1 build-new g2\n")
		caps := cap_fake_caps(&f)
		d: Daemon
		make_daemon(&d)
		defer free_daemon(&d)
		err, noop := daemon_handoff_exec_with(&d, "/virtual/diri", false, &caps)
		testing.expect(t, strings.contains(err, "errno 13") && !noop, "exec errno reported")
		testing.expect_value(t, f.exec_called, 1)
		testing.expect_value(t, len(f.cloexec_ops), 2)
		testing.expect_value(t, f.cloexec_ops[0], [2]i32{11, 0}) // cleared before exec
		testing.expect_value(t, f.cloexec_ops[1], [2]i32{11, 1}) // restored after failure
		testing.expect_value(t, len(f.unlinked), 1)
		testing.expect_value(t, f.unlinked[0], "/virtual/diri.sock.handoff-77.json")
	}
}
