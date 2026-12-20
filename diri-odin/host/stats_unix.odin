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

@(private = "file")
g_cached_cores: u16

stats_disk :: proc(h: ^rp.Host_Stats) {
	st: posix.statvfs_t
	if posix.statvfs(strings.clone_to_cstring(home_dir(), context.temp_allocator), &st) == .OK {
		h.disk_free = u64(st.f_bavail) * u64(st.f_frsize)
		h.disk_total = u64(st.f_blocks) * u64(st.f_frsize)
	}
	if g_cached_cores == 0 {
		n := posix.sysconf(posix.SC(SC_NPROCESSORS_ONLN))
		if n > 0 do g_cached_cores = u16(min(n, 65535))
	}
	h.cores = g_cached_cores
}

agents_start :: proc(s: ^Serve, again := false) {
	a := &s.agents
	a.fd = -1
	p: [2]posix.FD
	if posix.pipe(&p) != .OK {
		a.ready = true
		return
	}
	pid := posix.fork()
	if pid == 0 {
		// Off the link: the child must never hold serve's stdin/stdout or holder sockets.
		if dn := posix.open("/dev/null", {.RDWR}); dn >= 0 {
			posix.dup2(dn, 0)
			posix.dup2(dn, 1)
			posix.dup2(dn, 2)
			if dn > 2 do posix.close(dn)
		}
		posix.close(p[0])
		for cn in s.conns {
			if cn.fd >= 0 && cn.fd != p[1] do posix.close(cn.fd)
		}
		env: []string
		if !again && s.env_done {
			env = s.login_env[:]
		} else {
			ls: Serve
			capture_login_env(&ls)
			env = ls.login_env[:]
		}
		out := agents_report(env)
		_ = posix.write(p[1], raw_data(out), len(out))
		posix.close(p[1])
		posix._exit(0)
	}
	posix.close(p[1])
	if pid < 0 {
		posix.close(p[0])
		a.ready = true
		return
	}
	set_nonblock(p[0])
	set_cloexec(p[0])
	a.pid, a.fd, a.at = pid, p[0], time.tick_now()
}

// Probe all present agent CLIs in parallel (`exe --version`, shared 4 s budget).
agents_ask_versions :: proc(exes: []string, env: []string) -> []string {
	out := make([]string, len(exes), context.temp_allocator)
	envp := make([dynamic]cstring, 0, len(env) + 1, context.temp_allocator)
	for e in env do append(&envp, strings.clone_to_cstring(e, context.temp_allocator))
	append(&envp, nil)

	fds := make([]posix.FD, len(exes), context.temp_allocator)
	pids := make([]posix.pid_t, len(exes), context.temp_allocator)
	bufs := make([][dynamic]u8, len(exes), context.temp_allocator)
	for i in 0 ..< len(exes) {
		fds[i] = -1
		if len(exes[i]) == 0 do continue
		p: [2]posix.FD
		if posix.pipe(&p) != .OK do continue
		set_cloexec(p[0])
		set_cloexec(p[1])
		cexe := strings.clone_to_cstring(exes[i], context.temp_allocator)
		argv := []cstring{cexe, "--version", nil}
		pid := posix.fork()
		if pid == 0 {
			if dn := posix.open("/dev/null", {.RDWR}); dn >= 0 {
				posix.dup2(dn, 0)
				posix.dup2(dn, 2)
				if dn > 2 do posix.close(dn)
			}
			posix.dup2(p[1], 1)
			posix.close(p[0])
			if p[1] > 2 do posix.close(p[1])
			posix.setsid()
			posix.execve(cexe, raw_data(argv), raw_data(envp[:]))
			posix._exit(127)
		}
		posix.close(p[1])
		if pid < 0 {
			posix.close(p[0])
			continue
		}
		set_nonblock(p[0])
		fds[i] = p[0]
		pids[i] = pid
		bufs[i] = make([dynamic]u8, 0, 128, context.temp_allocator)
	}

	start := time.tick_now()
	pfds := make([]posix.pollfd, len(exes), context.temp_allocator)
	idx_map := make([]int, len(exes), context.temp_allocator)
	tmp: [512]u8
	for {
		nfds := 0
		for i in 0 ..< len(exes) {
			if fds[i] < 0 do continue
			pfds[nfds] = {fd = fds[i], events = {.IN}}
			idx_map[nfds] = i
			nfds += 1
		}
		if nfds == 0 do break
		left := 4000 - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 do break
		r := posix.poll(raw_data(pfds), posix.nfds_t(nfds), c.int(left))
		if r < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		if r == 0 do continue
		for k in 0 ..< nfds {
			if pfds[k].revents == {} do continue
			i := idx_map[k]
			for len(bufs[i]) < 512 {
				n := posix.read(fds[i], &tmp[0], c.size_t(min(len(tmp), 512 - len(bufs[i]))))
				if n > 0 {
					append(&bufs[i], ..tmp[:n])
					continue
				}
				if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) do break
				posix.close(fds[i])
				fds[i] = -1
				break
			}
			if fds[i] >= 0 && len(bufs[i]) >= 512 {
				posix.close(fds[i])
				fds[i] = -1
			}
		}
	}

	for i in 0 ..< len(exes) {
		if fds[i] >= 0 {
			posix.close(fds[i])
			if pids[i] > 0 do posix.kill(-pids[i], .SIGKILL)
		}
		if pids[i] > 0 {
			st: c.int
			posix.waitpid(pids[i], &st, {})
		}
		if len(bufs[i]) > 0 do out[i] = string(bufs[i][:])
	}
	return out
}
