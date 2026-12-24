package diri

// Explicit runtime capabilities for stateful subsystems (clock, filesystem, process/fd ops).
//
// Production paths pass `nil` (or `runtime_caps_default()`) to use real OS calls directly.
// Tests can populate only the fields they need on a stack struct and pass `&caps` to run
// timeouts, probes, handoffs, and kill paths deterministically without spawning real processes,
// writing temp scripts, or calling `time.sleep`.

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"

Clock_Cap :: struct {
	ctx:      rawptr,
	now_ms:   proc(ctx: rawptr) -> i64,
	now_unix: proc(ctx: rawptr) -> i64,
	sleep_ms: proc(ctx: rawptr, ms: i32),
}

Fs_Cap :: struct {
	ctx:           rawptr,
	read_file:     proc(ctx: rawptr, path: string, allocator: runtime.Allocator) -> ([]u8, bool),
	atomic_write:  proc(ctx: rawptr, path: string, data: []u8) -> bool,
	unlink:        proc(ctx: rawptr, path: string),
	is_executable: proc(ctx: rawptr, path: string) -> bool,
}

Proc_Cap :: struct {
	ctx:              rawptr,
	getpid:           proc(ctx: rawptr) -> i32,
	spawn_argv:       proc(ctx: rawptr, argv: []cstring, cwd: string) -> (pid, out_fd, err_fd: i32, ok: bool),
	fd_read_nonblock: proc(ctx: rawptr, fd: i32, buf: []u8) -> i32,
	fd_close:         proc(ctx: rawptr, fd: i32),
	fd_set_cloexec:   proc(ctx: rawptr, fd: i32, on: bool),
	wait_nonblock:    proc(ctx: rawptr, pid: i32) -> (exit_code: i32, exited: bool),
	kill_group:       proc(ctx: rawptr, pid: i32),
	exec_argv:        proc(ctx: rawptr, path: cstring, argv: []cstring) -> i32,
	send_line:        proc(ctx: rawptr, fd: i32, line: string) -> bool,
}

Runtime_Caps :: struct {
	clock: Clock_Cap,
	fs:    Fs_Cap,
	proc_: Proc_Cap,
}

// ── OS defaults ──────────────────────────────────────────────────────────────

@(private = "file")
os_cap_now_ms :: proc(_: rawptr) -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
os_cap_now_unix :: proc(_: rawptr) -> i64 {
	return diri_now_unix()
}

@(private = "file")
os_cap_sleep_ms :: proc(_: rawptr, ms: i32) {
	diri_sleep_ms(ms)
}

@(private = "file")
os_cap_read_file :: proc(_: rawptr, path: string, allocator: runtime.Allocator) -> ([]u8, bool) {
	data, err := os.read_entire_file_from_path(path, allocator)
	return data, err == nil
}

@(private = "file")
os_cap_atomic_write :: proc(_: rawptr, path: string, data: []u8) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return diri_atomic_write_file(cpath, raw_data(data), i32(len(data))) == 0
}

@(private = "file")
os_cap_unlink :: proc(_: rawptr, path: string) {
	diri_unlink_file(strings.clone_to_cstring(path, context.temp_allocator))
}

@(private = "file")
os_cap_is_executable :: proc(_: rawptr, path: string) -> bool {
	return diri_path_executable(strings.clone_to_cstring(path, context.temp_allocator)) != 0
}

@(private = "file")
os_cap_getpid :: proc(_: rawptr) -> i32 {
	return diri_getpid()
}

@(private = "file")
os_cap_spawn_argv :: proc(_: rawptr, argv: []cstring, cwd: string) -> (pid, out_fd, err_fd: i32, ok: bool) {
	ccwd := strings.clone_to_cstring(cwd, context.temp_allocator)
	rc := diri_proc_spawn_argv(raw_data(argv), ccwd, &pid, &out_fd, &err_fd)
	return pid, out_fd, err_fd, rc == 0
}

@(private = "file")
os_cap_fd_read_nonblock :: proc(_: rawptr, fd: i32, buf: []u8) -> i32 {
	return diri_fd_read_nonblock(fd, raw_data(buf), i32(len(buf)))
}

@(private = "file")
os_cap_fd_close :: proc(_: rawptr, fd: i32) {
	diri_fd_close(fd)
}

@(private = "file")
os_cap_fd_set_cloexec :: proc(_: rawptr, fd: i32, on: bool) {
	diri_fd_set_cloexec(fd, on ? 1 : 0)
}

@(private = "file")
os_cap_wait_nonblock :: proc(_: rawptr, pid: i32) -> (exit_code: i32, exited: bool) {
	rc := diri_proc_wait_nonblock(pid, &exit_code)
	return exit_code, rc != 0
}

@(private = "file")
os_cap_kill_group :: proc(_: rawptr, pid: i32) {
	diri_proc_kill_group(pid)
}

@(private = "file")
os_cap_exec_argv :: proc(_: rawptr, path: cstring, argv: []cstring) -> i32 {
	return diri_exec_argv(path, raw_data(argv))
}

@(private = "file")
os_cap_send_line :: proc(_: rawptr, fd: i32, line: string) -> bool {
	return daemon_send_line(fd, line)
}

runtime_caps_default :: proc() -> Runtime_Caps {
	return Runtime_Caps{
		clock = Clock_Cap{
			now_ms   = os_cap_now_ms,
			now_unix = os_cap_now_unix,
			sleep_ms = os_cap_sleep_ms,
		},
		fs = Fs_Cap{
			read_file     = os_cap_read_file,
			atomic_write  = os_cap_atomic_write,
			unlink        = os_cap_unlink,
			is_executable = os_cap_is_executable,
		},
		proc_ = Proc_Cap{
			getpid           = os_cap_getpid,
			spawn_argv       = os_cap_spawn_argv,
			fd_read_nonblock = os_cap_fd_read_nonblock,
			fd_close         = os_cap_fd_close,
			fd_set_cloexec   = os_cap_fd_set_cloexec,
			wait_nonblock    = os_cap_wait_nonblock,
			kill_group       = os_cap_kill_group,
			exec_argv        = os_cap_exec_argv,
			send_line        = os_cap_send_line,
		},
	}
}

// ── Nil-safe dispatch helpers ────────────────────────────────────────────────

cap_now_ms :: proc(caps: ^Runtime_Caps) -> i64 {
	if caps != nil && caps.clock.now_ms != nil do return caps.clock.now_ms(caps.clock.ctx)
	return os_cap_now_ms(nil)
}

cap_now_unix :: proc(caps: ^Runtime_Caps) -> i64 {
	if caps != nil && caps.clock.now_unix != nil do return caps.clock.now_unix(caps.clock.ctx)
	return os_cap_now_unix(nil)
}

cap_sleep_ms :: proc(caps: ^Runtime_Caps, ms: i32) {
	if caps != nil && caps.clock.sleep_ms != nil {
		caps.clock.sleep_ms(caps.clock.ctx, ms)
		return
	}
	os_cap_sleep_ms(nil, ms)
}

cap_read_file :: proc(caps: ^Runtime_Caps, path: string, allocator := context.temp_allocator) -> ([]u8, bool) {
	if caps != nil && caps.fs.read_file != nil do return caps.fs.read_file(caps.fs.ctx, path, allocator)
	return os_cap_read_file(nil, path, allocator)
}

cap_atomic_write :: proc(caps: ^Runtime_Caps, path: string, data: []u8) -> bool {
	if caps != nil && caps.fs.atomic_write != nil do return caps.fs.atomic_write(caps.fs.ctx, path, data)
	return os_cap_atomic_write(nil, path, data)
}

cap_unlink :: proc(caps: ^Runtime_Caps, path: string) {
	if caps != nil && caps.fs.unlink != nil {
		caps.fs.unlink(caps.fs.ctx, path)
		return
	}
	os_cap_unlink(nil, path)
}

cap_is_executable :: proc(caps: ^Runtime_Caps, path: string) -> bool {
	if caps != nil && caps.fs.is_executable != nil do return caps.fs.is_executable(caps.fs.ctx, path)
	return os_cap_is_executable(nil, path)
}

cap_getpid :: proc(caps: ^Runtime_Caps) -> i32 {
	if caps != nil && caps.proc_.getpid != nil do return caps.proc_.getpid(caps.proc_.ctx)
	return os_cap_getpid(nil)
}

cap_spawn_argv :: proc(caps: ^Runtime_Caps, argv: []cstring, cwd: string) -> (pid, out_fd, err_fd: i32, ok: bool) {
	if caps != nil && caps.proc_.spawn_argv != nil do return caps.proc_.spawn_argv(caps.proc_.ctx, argv, cwd)
	return os_cap_spawn_argv(nil, argv, cwd)
}

cap_fd_read_nonblock :: proc(caps: ^Runtime_Caps, fd: i32, buf: []u8) -> i32 {
	if caps != nil && caps.proc_.fd_read_nonblock != nil do return caps.proc_.fd_read_nonblock(caps.proc_.ctx, fd, buf)
	return os_cap_fd_read_nonblock(nil, fd, buf)
}

cap_fd_close :: proc(caps: ^Runtime_Caps, fd: i32) {
	if caps != nil && caps.proc_.fd_close != nil {
		caps.proc_.fd_close(caps.proc_.ctx, fd)
		return
	}
	os_cap_fd_close(nil, fd)
}

cap_fd_set_cloexec :: proc(caps: ^Runtime_Caps, fd: i32, on: bool) {
	if caps != nil && caps.proc_.fd_set_cloexec != nil {
		caps.proc_.fd_set_cloexec(caps.proc_.ctx, fd, on)
		return
	}
	os_cap_fd_set_cloexec(nil, fd, on)
}

cap_wait_nonblock :: proc(caps: ^Runtime_Caps, pid: i32) -> (exit_code: i32, exited: bool) {
	if caps != nil && caps.proc_.wait_nonblock != nil do return caps.proc_.wait_nonblock(caps.proc_.ctx, pid)
	return os_cap_wait_nonblock(nil, pid)
}

cap_kill_group :: proc(caps: ^Runtime_Caps, pid: i32) {
	if caps != nil && caps.proc_.kill_group != nil {
		caps.proc_.kill_group(caps.proc_.ctx, pid)
		return
	}
	os_cap_kill_group(nil, pid)
}

cap_exec_argv :: proc(caps: ^Runtime_Caps, path: cstring, argv: []cstring) -> i32 {
	if caps != nil && caps.proc_.exec_argv != nil do return caps.proc_.exec_argv(caps.proc_.ctx, path, argv)
	return os_cap_exec_argv(nil, path, argv)
}

cap_send_line :: proc(caps: ^Runtime_Caps, fd: i32, line: string) -> bool {
	if caps != nil && caps.proc_.send_line != nil do return caps.proc_.send_line(caps.proc_.ctx, fd, line)
	return os_cap_send_line(nil, fd, line)
}
