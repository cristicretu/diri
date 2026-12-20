#+build !windows
package main

// holder.odin on Linux and macOS: the PTY, the program in it, and letting go of the ssh session.

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import rp "../rproto"

g_sig_w: posix.FD = -1

@(private = "file")
on_sigchld :: proc "c" (s: posix.Signal) {
	b: u8 = 1
	posix.write(g_sig_w, &b, 1)
}

// Fork the PTY child: new session, the slave as controlling terminal, exec argv directly
// (never through a shell string). All allocation happens before fork.
holder_spawn_child :: proc(h: ^Holder, argv: []string) -> bool {
	path_env := ""
	for e in h.envp {
		s := string(e)
		if strings.has_prefix(s, "PATH=") do path_env = s[5:]
	}
	exe := which(argv[0], path_env)
	if len(exe) == 0 do exe = argv[0]
	cexe := strings.clone_to_cstring(exe)
	cargv := make([]cstring, len(argv) + 1)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a)
	cargv[len(argv)] = nil
	cwd := len(h.spec.cwd) > 0 ? h.spec.cwd : home_dir()
	ccwd := strings.clone_to_cstring(cwd)
	chome := strings.clone_to_cstring(home_dir())
	msg := fmt.caprintf("diri: cannot start %s\r\n", argv[0])

	pid := posix.fork()
	if pid < 0 do return false
	if pid == 0 {
		posix.setsid()
		fd := posix.open(h.slave, {.RDWR})
		if fd < 0 do posix._exit(126)
		ioctl(c.int(fd), TIOCSCTTY, rawptr(uintptr(0)))
		posix.dup2(h.stdin_r >= 0 ? h.stdin_r : fd, 0)
		if h.stdin_r >= 0 do posix.close(h.stdin_r)
		posix.dup2(fd, 1)
		posix.dup2(fd, 2)
		if fd > 2 do posix.close(fd)
		posix.close(h.master)
		if posix.chdir(ccwd) != .OK do posix.chdir(chome)
		posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
		posix.signal(.SIGHUP, auto_cast posix.SIG_DFL)
		posix.signal(.SIGCHLD, auto_cast posix.SIG_DFL)
		posix.execve(cexe, raw_data(cargv), raw_data(h.envp[:]))
		posix.write(1, transmute([^]u8)msg, c.size_t(len(msg)))
		posix._exit(127)
	}
	h.child = pid
	return true
}

holder_login_shell_argv :: proc(h: ^Holder) -> []string {
	shell := "/bin/sh"
	for e in h.envp {
		s := string(e)
		if strings.has_prefix(s, "SHELL=") && len(s) > 6 do shell = s[6:]
	}
	out := make([]string, 2)
	out[0] = shell
	out[1] = "-l"
	return out
}

holder_drain_master :: proc(h: ^Holder) {
	rd: [16 * 1024]u8
	for _ in 0 ..< 64 {
		n := posix.read(h.master, &rd[0], len(rd))
		if n <= 0 do break
		seq := h.head
		holder_ring_push(h, rd[:n])
		if h.client >= 0 do rp.write_data(&h.cout.buf, h.sid, seq, rd[:n])
		holder_fg_note(h)
	}
}

holder_resize :: proc(h: ^Holder, cols, rows: u16) {
	set_winsize(h.master, cols, rows)
}

exit_code :: proc(status: c.int) -> i32 {
	return posix.WIFEXITED(status) ? i32(posix.WEXITSTATUS(status)) : 128 + i32(posix.WTERMSIG(status))
}

// Where the spec comes from, and where "ok" or the reason goes.
holder_link :: proc() -> (spec, reply: posix.FD) {return STDIN, STDOUT}

// Detach from serve and the ssh session: new session, then fork so the holder is not a
// session leader and is reparented to init when serve exits.
holder_detach :: proc() -> bool {
	posix.setsid()
	if pid := posix.fork(); pid != 0 {
		posix._exit(pid < 0 ? 3 : 0)
	}
	posix.signal(.SIGHUP, auto_cast posix.SIG_IGN)
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	posix.umask(posix.S_IRWXG + posix.S_IRWXO)
	return true
}

// The PTY, and the stdin pipe of a FLAG_PIPE_STDIN program. "" or what failed.
holder_open_pty :: proc(h: ^Holder) -> string {
	h.master = posix.posix_openpt({.RDWR, .NOCTTY})
	if h.master < 0 || posix.grantpt(h.master) != .OK || posix.unlockpt(h.master) != .OK do return "openpt"
	set_cloexec(h.master)
	set_nonblock(h.master)
	h.slave = strings.clone_to_cstring(string(posix.ptsname(h.master)))
	set_winsize(h.master, h.cols, h.rows)
	h.stdin_r, h.stdin_w = -1, -1
	if (h.spec.flags & rp.FLAG_PIPE_STDIN) != 0 {
		p: [2]posix.FD
		if posix.pipe(&p) != .OK do return "pipe"
		h.stdin_r, h.stdin_w = p[0], p[1]
		set_cloexec(h.stdin_w)
	}
	return ""
}

// Readable whenever a program the holder started has ended.
holder_watch_ends :: proc() -> posix.FD {
	sp: [2]posix.FD
	if posix.pipe(&sp) != .OK do return -1
	set_cloexec(sp[0]); set_cloexec(sp[1])
	set_nonblock(sp[0]); set_nonblock(sp[1])
	g_sig_w = sp[1]
	posix.signal(.SIGCHLD, on_sigchld)
	return sp[0]
}

// The ssh session's streams: kept open, they would keep it from ending.
holder_let_go :: proc(link, reply: posix.FD) {
	if devnull := posix.open("/dev/null", {.RDWR}); devnull >= 0 {
		posix.dup2(devnull, 0)
		posix.dup2(devnull, 1)
		posix.dup2(devnull, 2)
		if devnull > 2 do posix.close(devnull)
	}
}

holder_kill :: proc(h: ^Holder) {
	session: posix.pid_t
	procs: [dynamic]End_Proc
	if end_program_runs(h) { // end.odin
		session = posix.getsid(h.child)
		if exe := fg_pid_exe(i32(h.child)); len(exe) > 0 && session > 0 {
			append(&procs, End_Proc{i32(h.child), strings.clone(exe)})
			end_tree(&procs, session)
		}
	}
	if len(procs) > 0 {
		for p in procs do posix.kill(posix.pid_t(p.pid), .SIGTERM) // once each: a second one means "now" to some
	} else if h.child > 0 {
		posix.kill(-h.child, .SIGHUP)
		posix.kill(-h.child, .SIGTERM)
	}
	posix.unlink(strings.clone_to_cstring(sock_path(h.sid), context.temp_allocator))
	posix.unlink(strings.clone_to_cstring(meta_path(h.sid), context.temp_allocator))
	if len(procs) > 0 {
		holder_close_client(h)
		holder_close_all_pending(h)
		posix.close(h.listen)
		posix.close(h.master)
		end_wait_and_kill(h.child, session, &procs)
	}
	exit_now(0)
}
