#+build !windows
package main

// serve.odin on Linux and macOS: what it starts.

import "core:c"
import "core:strings"
import "core:sys/posix"

// `$SHELL -l -c env` on the host, 3 s budget; noisy rc output is dropped by the KEY= filter.
capture_login_env :: proc(s: ^Serve) {
	s.env_done = true
	shell := getenv("SHELL")
	if len(shell) == 0 do shell = "/bin/sh"
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return
	cshell := strings.clone_to_cstring(shell, context.temp_allocator)
	argv := []cstring{cshell, "-l", "-c", "env", nil}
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
		posix.execv(cshell, raw_data(argv))
		posix._exit(127)
	}
	posix.close(p[1])
	if pid < 0 {
		posix.close(p[0])
		return
	}
	data := make([dynamic]u8, context.temp_allocator)
	buf: [8192]u8
	deadline := 30 // x 100 ms
	for deadline > 0 {
		pfd := posix.pollfd{fd = p[0], events = {.IN}}
		r := posix.poll(&pfd, 1, 100)
		if r <= 0 {
			if r == 0 || posix.errno() == .EINTR {
				deadline -= 1
				continue
			}
			break
		}
		n := posix.read(p[0], &buf[0], len(buf))
		if n <= 0 do break
		append(&data, ..buf[:n])
	}
	posix.close(p[0])
	if deadline <= 0 do posix.kill(-pid, .SIGKILL)
	st: c.int
	posix.waitpid(pid, &st, {})
	rest := string(data[:])
	for line in strings.split_lines_iterator(&rest) {
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		valid := true
		for ch, i in transmute([]u8)line[:eq] {
			if !(ch == '_' || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (i > 0 && ch >= '0' && ch <= '9')) {
				valid = false
				break
			}
		}
		k := line[:eq]
		if !valid || k == "_" || k == "SHLVL" || k == "PWD" || k == "OLDPWD" do continue
		append(&s.login_env, strings.clone(k == "PATH" ? path_with_local(line) : line))
	}
}

// "PATH=..." with ~/.local/bin at its end if it isn't there: agents install themselves into it, and
// not every login shell looks there.
path_with_local :: proc(line: string) -> string {
	dir := strings.concatenate({home_dir(), "/.local/bin"}, context.temp_allocator)
	rest := line[len("PATH="):]
	for have in strings.split_iterator(&rest, ":") do if strings.trim_right(have, "/") == dir do return line
	return strings.concatenate({line, strings.has_suffix(line, "=") || strings.has_suffix(line, ":") ? "" : ":", dir}, context.temp_allocator)
}

// Starts this program as the session's holder and hands it the Spawn frame. What it answers: "ok
// <pid>", or why not ("" = nothing).
serve_start_holder :: proc(s: ^Serve, sid: string, frame: []u8) -> string {
	inp, outp: [2]posix.FD
	if posix.pipe(&inp) != .OK do return "pipe"
	if posix.pipe(&outp) != .OK {
		posix.close(inp[0]); posix.close(inp[1])
		return "pipe"
	}
	cself := strings.clone_to_cstring(s.self, context.temp_allocator)
	argv := []cstring{cself, "holder", nil}
	pid := posix.fork()
	if pid == 0 {
		posix.dup2(inp[0], 0)
		posix.dup2(outp[1], 1)
		posix.close(inp[1])
		posix.close(outp[0])
		if inp[0] > 2 do posix.close(inp[0])
		if outp[1] > 2 do posix.close(outp[1])
		posix.execv(cself, raw_data(argv))
		posix._exit(127)
	}
	posix.close(inp[0])
	posix.close(outp[1])
	if pid < 0 {
		posix.close(inp[1])
		posix.close(outp[0])
		return "fork"
	}
	write_all(inp[1], frame)
	posix.close(inp[1])
	line := make([dynamic]u8, context.temp_allocator)
	buf: [256]u8
	for tries := 0; tries < 50; tries += 1 {
		pfd := posix.pollfd{fd = outp[0], events = {.IN}}
		r := posix.poll(&pfd, 1, 100)
		if r <= 0 {
			if r == 0 || posix.errno() == .EINTR do continue
			break
		}
		n := posix.read(outp[0], &buf[0], len(buf))
		if n <= 0 do break
		append(&line, ..buf[:n])
		if strings.index_byte(string(line[:]), '\n') >= 0 do break
	}
	posix.close(outp[0])
	st: c.int
	posix.waitpid(pid, &st, {})
	return strings.trim_space(string(line[:]))
}
