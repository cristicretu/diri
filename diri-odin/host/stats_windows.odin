#+build windows
package main

// stats.odin on Windows. There is no load average here: load_milli stays 0.

import "core:strings"
import "core:time"
import "../sysport/posix"
import rp "../rproto"

host_stats :: proc() -> (h: rp.Host_Stats) {
	f: [6]u64
	diri_host_facts(strings.clone_to_cstring(home_dir(), context.temp_allocator), &f)
	h.mem_total, h.mem_avail, h.disk_free, h.disk_total = f[0], f[1], f[2], f[3]
	h.cores = u16(min(f[4], 65535))
	h.uptime_s = f[5]
	return
}

// `diri-odin-host agents`: the lookup in a process of its own.
agents_start :: proc(a: ^Agents_Lookup) {
	a.fd = -1
	in_fd: posix.FD = -1
	if diri_proc_spawn_env(cstrings({self_path(""), "agents"}), nil, nil, &a.pid, &in_fd, &a.fd) != 0 {
		a.fd = -1
		a.ready = true
		return
	}
	posix.close(in_fd)
	a.at = time.tick_now()
}

agents_main :: proc() -> int {
	ls: Serve
	capture_login_env(&ls)
	write_all(stdout_fd(), transmute([]u8)agents_report(ls.login_env[:]))
	return 0
}

agents_ask_version :: proc(exe: string, env: []string) -> string {
	pid: posix.pid_t
	in_fd, out_fd: posix.FD = -1, -1
	if diri_proc_spawn_env(cstrings({exe, "--version"}), cstrings(env), nil, &pid, &in_fd, &out_fd) != 0 do return ""
	posix.close(in_fd)
	data := make([dynamic]u8, context.temp_allocator)
	buf: [512]u8
	start := time.tick_now()
	for len(data) < 512 {
		left := 4000 - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 || !wait_readable(out_fd, left) do break
		n := posix.read(out_fd, &buf[0], len(buf))
		if n < 0 && posix.errno() == .EAGAIN do continue
		if n <= 0 do break
		append(&data, ..buf[:n])
	}
	posix.close(out_fd)
	posix.kill(pid, .SIGKILL) // whatever is left of it
	st: i32
	posix.waitpid(pid, &st, {})
	return string(data[:])
}
