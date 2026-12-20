#+build windows
package main

// stats.odin on Windows. There is no load average here: load_milli stays 0.

import "core:c"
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
agents_start :: proc(s: ^Serve, again := false) {
	a := &s.agents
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

// Probe all present agent CLIs in parallel (`exe --version`, shared 4 s budget).
agents_ask_versions :: proc(exes: []string, env: []string) -> []string {
	out := make([]string, len(exes), context.temp_allocator)
	cenv := cstrings(env)
	fds := make([]posix.FD, len(exes), context.temp_allocator)
	pids := make([]posix.pid_t, len(exes), context.temp_allocator)
	bufs := make([][dynamic]u8, len(exes), context.temp_allocator)
	for i in 0 ..< len(exes) {
		fds[i] = -1
		if len(exes[i]) == 0 do continue
		pid: posix.pid_t
		in_fd, out_fd: posix.FD = -1, -1
		if diri_proc_spawn_env(cstrings({exes[i], "--version"}), cenv, nil, &pid, &in_fd, &out_fd) != 0 do continue
		posix.close(in_fd)
		fds[i] = out_fd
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
		if r <= 0 do continue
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
		if fds[i] >= 0 do posix.close(fds[i])
		if pids[i] > 0 {
			posix.kill(pids[i], .SIGKILL) // whatever is left of it
			st: i32
			posix.waitpid(pids[i], &st, {})
		}
		if len(bufs[i]) > 0 do out[i] = string(bufs[i][:])
	}
	return out
}
