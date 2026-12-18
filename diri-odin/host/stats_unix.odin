#+build !windows
package main

// stats.odin on Linux and macOS.

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"
import rp "../rproto"

// Not in core:sys/posix's SC enum.
SC_NPROCESSORS_ONLN :: 84 when ODIN_OS == .Linux else 58

stats_disk :: proc(h: ^rp.Host_Stats) {
	st: posix.statvfs_t
	if posix.statvfs(strings.clone_to_cstring(home_dir(), context.temp_allocator), &st) == .OK {
		h.disk_free = u64(st.f_bavail) * u64(st.f_frsize)
		h.disk_total = u64(st.f_blocks) * u64(st.f_frsize)
	}
	n := posix.sysconf(posix.SC(SC_NPROCESSORS_ONLN))
	if n > 0 do h.cores = u16(min(n, 65535))
}

agents_start :: proc(a: ^Agents_Lookup) {
	a.fd = -1
	p: [2]posix.FD
	if posix.pipe(&p) != .OK {
		a.ready = true
		return
	}
	pid := posix.fork()
	if pid == 0 {
		// Off the link: the child must never hold serve's stdin/stdout.
		dn := posix.open("/dev/null", {.RDWR})
		posix.dup2(dn, 0)
		posix.dup2(dn, 1)
		posix.dup2(dn, 2)
		posix.close(p[0])
		ls: Serve
		capture_login_env(&ls)
		out := agents_report(ls.login_env[:])
		_ = posix.write(p[1], raw_data(out), len(out))
		posix._exit(0)
	}
	posix.close(p[1])
	if pid < 0 {
		posix.close(p[0])
		a.ready = true
		return
	}
	posix.fcntl(p[0], .SETFL, posix.fcntl(p[0], .GETFL) | posix.O_NONBLOCK)
	posix.fcntl(p[0], .SETFD, posix.FD_CLOEXEC)
	a.pid, a.fd, a.at = pid, p[0], time.tick_now()
}

// What `exe --version` says (4 s budget).
agents_ask_version :: proc(exe: string, env: []string) -> string {
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return ""
	cexe := strings.clone_to_cstring(exe, context.temp_allocator)
	argv := []cstring{cexe, "--version", nil}
	envp := make([dynamic]cstring, 0, len(env) + 1, context.temp_allocator)
	for e in env do append(&envp, strings.clone_to_cstring(e, context.temp_allocator))
	append(&envp, nil)
	pid := posix.fork()
	if pid == 0 {
		dn := posix.open("/dev/null", {.RDWR})
		posix.dup2(dn, 0)
		posix.dup2(p[1], 1)
		posix.dup2(dn, 2)
		posix.close(p[0])
		posix.setsid()
		posix.execve(cexe, raw_data(argv), raw_data(envp[:]))
		posix._exit(127)
	}
	posix.close(p[1])
	if pid < 0 {
		posix.close(p[0])
		return ""
	}
	data := make([dynamic]u8, context.temp_allocator)
	buf: [512]u8
	left := 40 // x 100 ms
	for left > 0 && len(data) < 512 {
		pfd := posix.pollfd{fd = p[0], events = {.IN}}
		if posix.poll(&pfd, 1, 100) == 0 {
			left -= 1
			continue
		}
		n := posix.read(p[0], &buf[0], len(buf))
		if n <= 0 do break
		append(&data, ..buf[:n])
	}
	posix.close(p[0])
	if left <= 0 do posix.kill(-pid, .SIGKILL)
	st: c.int
	posix.waitpid(pid, &st, {})
	return string(data[:])
}
