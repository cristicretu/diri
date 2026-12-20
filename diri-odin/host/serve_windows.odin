#+build windows
package main

// serve.odin on Windows: what it starts.

import "core:fmt"
import "core:strings"
import "core:time"
import "../sysport/posix"
import rp "../rproto"

// The SSH server gives the connection the user's whole environment; there is no login shell to ask.
// The folders agents install themselves into come last in PATH, for installers that don't add them.
capture_login_env :: proc(s: ^Serve) {
	s.env_done = true
	has_path := false
	dirs := rp.WIN_AGENT_DIRS
	extra := dirs[:]
	for &dir in extra do dir = strings.concatenate({home_dir(), "/", dir}, context.temp_allocator)
	env := posix.process_environ()
	for i := 0; env[i] != nil; i += 1 {
		e := string(env[i])
		eq := strings.index_byte(e, '=')
		if eq <= 0 do continue
		if !env_same(e[:eq], "PATH") {
			append(&s.login_env, strings.clone(e))
			continue
		}
		has_path = true
		append(&s.login_env, path_with(e[eq + 1:], extra))
	}
	if !has_path do append(&s.login_env, path_with("", extra))
}

// "PATH=" and `path`, with the folders of `extra` it doesn't have after it.
path_with :: proc(path: string, extra: []string) -> string {
	sb := strings.builder_make()
	strings.write_string(&sb, "PATH=")
	strings.write_string(&sb, strings.trim_right(path, ";"))
	for dir in extra {
		found := false
		rest := path
		for have in strings.split_iterator(&rest, ";") do if strings.equal_fold(strings.trim_right(slashes(have), "/"), dir) do found = true
		if found do continue
		if strings.builder_len(sb) > 5 do strings.write_byte(&sb, ';')
		back, _ := strings.replace_all(dir, "/", "\\", context.temp_allocator)
		strings.write_string(&sb, back)
	}
	return strings.to_string(sb)
}

// Starts this program as the session's holder and hands it the Spawn frame, over a socket made for
// this one exchange: the frame has the session's environment in it, so it never goes in a file or on a
// command line. What the holder answers: "ok <pid>", or why not ("" = nothing).
serve_start_holder :: proc(s: ^Serve, sid: string, frame: []u8) -> string {
	mkdir_0700(root_dir())
	mkdir_0700(sock_dir())
	path := strings.concatenate({sock_dir(), "/", sid, ".start"}, context.temp_allocator)
	lfd := uds_listen(path)
	if lfd < 0 do return "socket"
	defer {
		posix.close(lfd)
		posix.unlink(strings.clone_to_cstring(path, context.temp_allocator))
	}
	argv := cstrings({s.self, "holder", path})
	// The holder has to outlive this connection. An SSH server that ends everything the connection
	// started, and won't let a program out of that, leaves asking Windows itself to start it.
	if diri_proc_start_apart(argv, 1) <= 0 {
		if !start_through_windows(s.self, path) && diri_proc_start_apart(argv, 0) <= 0 do return "cannot start the helper"
	}
	if !wait_readable(lfd, 10_000) do return ""
	fd := posix.accept(lfd, nil, nil)
	if fd < 0 do return ""
	defer posix.close(fd)
	if !write_all(fd, frame) do return ""
	line := make([dynamic]u8, context.temp_allocator)
	buf: [256]u8
	for strings.index_byte(string(line[:]), '\n') < 0 {
		if !wait_readable(fd, 10_000) do break
		n := posix.read(fd, &buf[0], len(buf))
		if n < 0 && posix.errno() == .EAGAIN do continue
		if n <= 0 do break
		append(&line, ..buf[:n])
	}
	return strings.trim_prefix(strings.trim_space(string(line[:])), "err ")
}

// Win32_Process.Create: the program is the system's child, in no job of ours.
start_through_windows :: proc(exe, path: string) -> bool {
	quoted :: proc(s: string) -> string {
		back, _ := strings.replace_all(s, "/", "\\", context.temp_allocator)
		out, _ := strings.replace_all(back, "'", "''", context.temp_allocator)
		return out
	}
	script := fmt.tprintf(
		`$ErrorActionPreference='Stop'; $h=New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{{ShowWindow=[uint16]0}}; exit (Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{{CommandLine='"%s" holder "%s"';ProcessStartupInformation=$h}}).ReturnValue`,
		quoted(exe), quoted(path),
	)
	pid: posix.pid_t
	in_fd, out_fd: posix.FD = -1, -1
	if diri_proc_spawn_env(cstrings({"powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script}), nil, nil, &pid, &in_fd, &out_fd) != 0 do return false
	posix.close(in_fd)
	defer posix.close(out_fd)
	// Drain out_fd until EOF (PowerShell exit) or 20 s budget: avoids both the 100 ms polling
	// latency and any pipe-full deadlock if PowerShell writes verbose/error output.
	buf: [4096]u8
	start := time.tick_now()
	timed_out := false
	for {
		left := 20_000 - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 {
			timed_out = true
			break
		}
		if !wait_readable(out_fd, left) {
			timed_out = true
			break
		}
		n := posix.read(out_fd, &buf[0], len(buf))
		if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do continue
		if n <= 0 do break
	}
	st: i32
	if timed_out {
		posix.kill(pid, .SIGKILL)
		posix.waitpid(pid, &st, {})
		return false
	}
	if posix.waitpid(pid, &st, {}) == pid do return posix.WEXITSTATUS(st) == 0
	return false
}
