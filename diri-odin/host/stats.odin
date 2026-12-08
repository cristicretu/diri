package main

// Facts for Settings › Hosts (Stats_Req -> Stats). Everything is read on request from the kernel
// and the file system; nothing runs between requests. Agent CLI versions are looked up once per
// serve in a child process (login PATH, `<cli> --version`, a few seconds at most) and the answer
// rides on later replies, so a request never waits on it.

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"
import rp "../rproto"

STATS_AGENTS :: [?]string{"claude", "codex", "agy"}
STATS_AGENTS_BUDGET_S :: 20

// Not in core:sys/posix's SC enum.
SC_NPROCESSORS_ONLN :: 84 when ODIN_OS == .Linux else 58

Agents_Lookup :: struct {
	started: bool,
	ready:   bool,
	pid:     posix.pid_t,
	fd:      posix.FD,
	at:      time.Tick,
	buf:     [dynamic]u8,
}

serve_stats :: proc(s: ^Serve) {
	h := host_stats()
	for sid in list_sids() {
		if m, ok := read_meta(sid); ok && !m.exited && holder_alive(sid) do h.sessions += 1
	}
	agents_poll(&s.agents)
	h.agents = string(s.agents.buf[:])
	h.agents_ready = s.agents.ready
	rp.write_stats(&s.out, h)
}

stats_disk :: proc(h: ^rp.Host_Stats) {
	st: posix.statvfs_t
	if posix.statvfs(strings.clone_to_cstring(home_dir(), context.temp_allocator), &st) == .OK {
		h.disk_free = u64(st.f_bavail) * u64(st.f_frsize)
		h.disk_total = u64(st.f_blocks) * u64(st.f_frsize)
	}
	n := posix.sysconf(posix.SC(SC_NPROCESSORS_ONLN))
	if n > 0 do h.cores = u16(min(n, 65535))
}

agents_poll :: proc(a: ^Agents_Lookup) {
	if !a.started {
		a.started = true
		agents_start(a)
		return
	}
	if a.ready || a.fd < 0 do return
	buf: [1024]u8
	for {
		n := posix.read(a.fd, &buf[0], len(buf))
		if n > 0 {
			if len(a.buf) < 1024 do append(&a.buf, ..buf[:min(int(n), 1024 - len(a.buf))])
			continue
		}
		if n == 0 {
			agents_end(a)
		} else if time.duration_seconds(time.tick_since(a.at)) > STATS_AGENTS_BUDGET_S {
			posix.kill(a.pid, .SIGKILL)
			agents_end(a)
		}
		return
	}
}

agents_end :: proc(a: ^Agents_Lookup) {
	posix.close(a.fd)
	a.fd = -1
	st: c.int
	posix.waitpid(a.pid, &st, {})
	a.ready = true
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
		path_env := ""
		for e in ls.login_env do if strings.has_prefix(e, "PATH=") do path_env = e[5:]
		if len(path_env) == 0 do path_env = getenv("PATH")
		sb := strings.builder_make(context.temp_allocator)
		for name in STATS_AGENTS {
			exe := which(name, path_env)
			if len(exe) == 0 do continue
			v := agents_version(exe, ls.login_env[:])
			if len(v) > 0 {
				strings.write_string(&sb, name)
				strings.write_byte(&sb, ' ')
				strings.write_string(&sb, v)
				strings.write_byte(&sb, '\n')
			}
		}
		out := strings.to_string(sb)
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

// `exe --version` (4 s budget); the first word that starts with a digit: "2.1.332 (Claude Code)"
// and "codex-cli 0.154.0" both give the number.
agents_version :: proc(exe: string, env: []string) -> string {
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
	line := string(data[:])
	if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
	for w in strings.fields(line, context.temp_allocator) {
		v := strings.trim_prefix(w, "v")
		if len(v) > 0 && v[0] >= '0' && v[0] <= '9' && len(v) <= 32 do return v
	}
	return ""
}
