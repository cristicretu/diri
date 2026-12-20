package main

// Facts for Settings › Hosts (Stats_Req -> Stats). Everything is read on request from the kernel
// and the file system; nothing runs between requests. Agent CLI versions are looked up once per
// serve in a child process (login PATH, `<cli> --version`, a few seconds at most) and the answer
// rides on later replies, so a request never waits on it. A request can ask for a new look.

import "core:c"
import "core:strings"
import "../sysport/posix"
import "core:time"
import rp "../rproto"

STATS_AGENTS :: [?]string{"claude", "codex", "agy"}
STATS_AGENTS_BUDGET_S :: 20

Agents_Lookup :: struct {
	started: bool,
	ready:   bool,
	pid:     posix.pid_t,
	fd:      posix.FD,
	at:      time.Tick,
	buf:     [dynamic]u8,
}

// `again`: an agent has just been installed, so what was found before doesn't count.
serve_stats :: proc(s: ^Serve, again := false) {
	if again && s.agents.started {
		if !s.agents.ready && s.agents.fd >= 0 {
			posix.kill(s.agents.pid, .SIGKILL)
			agents_end(&s.agents)
		}
		clear(&s.agents.buf)
		s.agents.started, s.agents.ready = false, false
	}
	h := host_stats()
	sdir := sock_dir()
	for sid in list_sids_in(sdir) {
		if exited, ok := meta_exited_in(sdir, sid); ok && !exited && serve_holder_alive(s, sdir, sid) do h.sessions += 1
	}
	agents_poll(s, again)
	h.agents = string(s.agents.buf[:])
	h.agents_ready = s.agents.ready
	rp.write_stats(&s.out, h)
}

agents_poll :: proc(s: ^Serve, again := false) {
	a := &s.agents
	if !a.started {
		a.started = true
		agents_start(s, again)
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

// One "name version" per line for the agent CLIs on `env`'s PATH (probed in parallel).
agents_report :: proc(env: []string) -> string {
	path_env := ""
	for e in env do if strings.has_prefix(e, "PATH=") do path_env = e[5:]
	if len(path_env) == 0 do path_env = getenv("PATH")
	exes: [len(STATS_AGENTS)]string
	for name, i in STATS_AGENTS {
		exes[i] = which(name, path_env)
	}
	outputs := agents_ask_versions(exes[:], env)
	sb := strings.builder_make(context.temp_allocator)
	for name, i in STATS_AGENTS {
		if len(exes[i]) == 0 do continue
		v := agents_version(outputs[i])
		if len(v) > 0 {
			strings.write_string(&sb, name)
			strings.write_byte(&sb, ' ')
			strings.write_string(&sb, v)
			strings.write_byte(&sb, '\n')
		}
	}
	return strings.to_string(sb)
}

// The first word that starts with a digit: "2.1.332 (Claude Code)" and "codex-cli 0.154.0" both
// give the number.
agents_version :: proc(said: string) -> string {
	line := said
	if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
	for w in strings.fields(line, context.temp_allocator) {
		v := strings.trim_prefix(w, "v")
		if len(v) > 0 && v[0] >= '0' && v[0] <= '9' && len(v) <= 32 do return v
	}
	return ""
}
