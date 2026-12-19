#+build windows
package main

// holder.odin on Windows: a pseudoconsole instead of a PTY, opened together with the program in it.
// A FLAG_PLAIN or FLAG_PIPE_STDIN program gets no console at all: what one writes through a console
// arrives redrawn, wrapped to its width, and a chat's JSON must arrive as written.

import "core:c"
import "core:os"
import "core:strings"
import "core:time"
import "../sysport/posix"
import rp "../rproto"

// How long the last output may take to arrive once the program has ended. Something it left running
// can hold its output open for good.
DRAIN_MS :: 3000

@(private = "file")
g_end_w: posix.FD = -1

holder_spawn_child :: proc(h: ^Holder, argv: []string) -> bool {
	cargv := cstrings(argv)
	cwd := len(h.spec.cwd) > 0 && os.is_dir(h.spec.cwd) ? h.spec.cwd : home_dir()
	ccwd := strings.clone_to_cstring(cwd, context.temp_allocator)
	env := raw_data(h.envp[:])
	pid: posix.pid_t
	h.master = -1
	ok: bool
	if (h.spec.flags & (rp.FLAG_PLAIN | rp.FLAG_PIPE_STDIN)) != 0 && !h.shell_on {
		fed := (h.spec.flags & rp.FLAG_PIPE_STDIN) != 0 // otherwise its input is empty, not open
		ok = diri_proc_spawn_env(cargv, env, ccwd, &pid, fed ? &h.stdin_w : nil, &h.master) == 0
	} else {
		ok = diri_pty_spawn_env(cargv, env, ccwd, i32(max(h.cols, 10)), i32(max(h.rows, 4)), &pid, &h.master) == 0
	}
	if !ok {
		h.why = strings.concatenate({path_name(argv[0]), " isn't installed on this computer"})
		return false
	}
	h.child = pid
	diri_proc_notify_end(pid, g_end_w)
	return true
}

// PowerShell 7 if it's there, the one every Windows has otherwise.
holder_login_shell_argv :: proc(h: ^Holder) -> []string {
	path_env := ""
	for e in h.envp {
		s := string(e)
		if len(s) > 5 && env_same(s[:5], "PATH=") do path_env = s[5:]
	}
	out := make([]string, 2)
	out[0] = strings.clone(which("pwsh", path_env))
	if len(out[0]) == 0 do out[0] = "powershell.exe"
	out[1] = "-NoLogo"
	return out
}

// The program has ended: everything it wrote, then its console is done with.
holder_drain_master :: proc(h: ^Holder) {
	rd: [16 * 1024]u8
	start := time.tick_now()
	for h.master >= 0 {
		left := DRAIN_MS - int(time.duration_milliseconds(time.tick_since(start)))
		if left <= 0 || !wait_readable(h.master, left) do break
		n := posix.read(h.master, &rd[0], len(rd))
		if n < 0 && posix.errno() == .EAGAIN do continue
		if n <= 0 do break
		seq := h.head
		holder_ring_push(h, rd[:n])
		if h.client >= 0 do rp.write_data(&h.cout.buf, h.sid, seq, rd[:n])
		holder_fg_note(h)
	}
	if h.master >= 0 do posix.close(h.master)
	if h.stdin_w >= 0 do posix.close(h.stdin_w)
	h.master, h.stdin_w = -1, -1
}

holder_resize :: proc(h: ^Holder, cols, rows: u16) {
	h.cols, h.rows = cols, rows // the shell that takes the agent's place gets a console of this size
	diri_pty_resize(h.master, i32(max(cols, 10)), i32(max(rows, 4)))
}

exit_code :: proc(status: c.int) -> i32 {return i32(posix.WEXITSTATUS(status))}

// serve waits on a socket named on the command line (serve_windows.odin).
holder_link :: proc() -> (spec, reply: posix.FD) {
	if len(os.args) < 3 do return -1, -1
	path := slashes(os.args[2])
	// Started by Windows itself, it has the account's own environment, not the connection's: the home
	// folder is the one the socket is in.
	if i := strings.index(path, "/.diri-odin-host/"); i > 0 do os.set_env("USERPROFILE", path[:i])
	fd := uds_connect(path)
	return fd, fd
}

holder_detach :: proc() -> bool {return true} // started that way

holder_open_pty :: proc(h: ^Holder) -> string {
	h.master, h.stdin_r, h.stdin_w = -1, -1, -1
	return ""
}

holder_watch_ends :: proc() -> posix.FD {
	sp: [2]posix.FD
	if posix.pipe(&sp) != .OK do return -1
	set_nonblock(sp[0]) // it is read until it is empty
	g_end_w = sp[1]
	return sp[0]
}

holder_let_go :: proc(link, reply: posix.FD) {posix.close(link)}

holder_kill :: proc(h: ^Holder) {
	if h.child > 0 {
		posix.kill(-h.child, .SIGHUP)
		posix.kill(-h.child, .SIGTERM)
	}
	posix.unlink(strings.clone_to_cstring(sock_path(h.sid), context.temp_allocator))
	posix.unlink(strings.clone_to_cstring(meta_path(h.sid), context.temp_allocator))
	exit_now(0)
}

@(private = "file")
path_name :: proc(p: string) -> string {
	return p[strings.last_index_any(p, "/\\") + 1:]
}
