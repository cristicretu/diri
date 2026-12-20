package main

// `diri-odin-host holder <sid>`: one per terminal. Owns the PTY and the agent's process group,
// keeps the last HOLDER_RING bytes of output with absolute sequence numbers, and serves one
// attached client over ~/.diri-odin-host/s/<sid>.sock. It outlives `serve` and the ssh link:
// a reconnecting client attaches with the sequence it last saw and gets exactly the bytes it
// missed (or, if the ring overflowed meanwhile, the oldest kept byte and an explicit gap).
//
// Idle cost: blocked in poll(-1); no timers, no heartbeats. Memory: the ring + one bounded
// client queue.

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import rp "../rproto"

HOLDER_RING :: 512 * 1024
CLIENT_OUT_MAX :: 4 << 20

Holder :: struct {
	sid:       string,
	spec:      rp.Spawn_Req,
	envp:      [dynamic]cstring,
	slave:     cstring,
	master:    posix.FD,
	child:     posix.pid_t, // 0 = nothing running in the PTY
	ring:      []u8,
	head:      u64, // total bytes ever read from the PTY
	listen:    posix.FD,
	client:    posix.FD,
	cin:       rp.Queue,
	cout:      rp.Queue,
	exited:    bool,
	code:      i32,
	shell_on:  bool, // the return-to-shell login shell is (or was) running
	created:   i64,
	origin:    string,
	frame:     [dynamic]u8,
	// Foreground program report (fg.odin)
	fg_due:     i64, // monotonic ms of the pending check, 0 = none
	fg_checked: i64,
	fg_sig:     string,
	fg_pid:     i32,
	fg_exe:     string,
	fg_argv:    [dynamic]string,
	fg_cwd:     string,
	fg_jobs:    u16,
	// FLAG_PIPE_STDIN: the agent's stdin (-1 = the PTY)
	stdin_r:    posix.FD,
	stdin_w:    posix.FD,
}

g_sig_w: posix.FD = -1

@(private = "file")
on_sigchld :: proc "c" (s: posix.Signal) {
	b: u8 = 1
	posix.write(g_sig_w, &b, 1)
}

holder_ring_start :: proc(h: ^Holder) -> u64 {
	return h.head > HOLDER_RING ? h.head - HOLDER_RING : 0
}

holder_ring_push :: proc(h: ^Holder, data: []u8) {
	for b in data {
		h.ring[h.head % HOLDER_RING] = b
		h.head += 1
	}
}

// Bytes [from, h.head) as Data frames into the client queue.
holder_queue_range :: proc(h: ^Holder, from: u64) {
	seq := from
	chunk: [32 * 1024]u8
	for seq < h.head {
		n := min(int(h.head - seq), len(chunk))
		for i in 0 ..< n do chunk[i] = h.ring[(seq + u64(i)) % HOLDER_RING]
		rp.write_data(&h.cout.buf, h.sid, seq, chunk[:n])
		seq += u64(n)
	}
}

holder_close_client :: proc(h: ^Holder) {
	if h.client >= 0 do posix.close(h.client)
	h.client = -1
	rp.queue_destroy(&h.cin)
	rp.queue_destroy(&h.cout)
}

holder_flush :: proc(h: ^Holder) {
	if h.client < 0 do return
	q := rp.queue_bytes(&h.cout)
	if len(q) == 0 do return
	n := write_some(h.client, q)
	if n < 0 {
		holder_close_client(h)
		return
	}
	rp.queue_consume(&h.cout, n)
	// A client that stopped reading is dropped, never waited on: PTY reads must not block.
	// It re-attaches from the last sequence it parsed.
	if rp.queue_len(&h.cout) > CLIENT_OUT_MAX do holder_close_client(h)
}

holder_write_meta :: proc(h: ^Holder) {
	sb := strings.builder_make(context.temp_allocator)
	clean :: proc(s: string) -> string {
		out, _ := strings.replace_all(s, "\n", " ", context.temp_allocator)
		return out
	}
	fmt.sbprintf(&sb, "agent=%s\ntitle=%s\ncwd=%s\norigin=%s\ncreated=%d\nbuild=%s\npid=%d\n",
		clean(h.spec.agent), clean(h.spec.title), clean(h.spec.cwd), clean(h.origin), h.created, BUILD_ID, posix.getpid())
	if h.exited do fmt.sbprintf(&sb, "exit=%d\n", h.code)
	write_file_0600(meta_path(h.sid), transmute([]u8)strings.to_string(sb))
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

holder_child_done :: proc(h: ^Holder, status: c.int) {
	h.child = 0
	holder_drain_master(h) // the agent's last output, still buffered in the PTY
	code: i32 = posix.WIFEXITED(status) ? i32(posix.WEXITSTATUS(status)) : 128 + i32(posix.WTERMSIG(status))
	// An agent quitting lands in the login shell, never a dead pane.
	if (h.spec.flags & rp.FLAG_RETURN_SHELL) != 0 && !h.shell_on && len(h.spec.argv) > 0 {
		h.shell_on = true
		if holder_spawn_child(h, holder_login_shell_argv(h)) do return
	}
	h.exited = true
	h.code = code
	holder_write_meta(h)
	if h.client >= 0 {
		w, s := rp.begin(&h.cout.buf, .Exited)
		rp.put_str(w, h.sid)
		rp.put_i32(w, h.code)
		rp.end(w, s)
		holder_flush(h)
	}
}

holder_reap :: proc(h: ^Holder) {
	if h.child <= 0 do return
	st: c.int
	if posix.waitpid(h.child, &st, {.NOHANG}) == h.child do holder_child_done(h, st)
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
		posix.close(h.listen)
		posix.close(h.master)
		end_wait_and_kill(h.child, session, &procs)
	}
	posix._exit(0)
}

holder_on_frame :: proc(h: ^Holder, t: rp.Msg, payload: []u8) {
	r := rp.reader(payload)
	#partial switch t {
	case .Hello:
		hello, ok := rp.read_hello(payload)
		if !ok || rp.hello_compatible(hello) != .None {
			rp.write_error(&h.cout.buf, .Version, "holder protocol mismatch")
			holder_flush(h)
			holder_close_client(h)
		}
	case .Attach:
		sid := rp.get_str(&r)
		from := rp.get_u64(&r)
		cols := rp.get_u16(&r)
		rows := rp.get_u16(&r)
		if !r.ok || sid != h.sid do return
		if cols > 0 && rows > 0 do set_winsize(h.master, cols, rows)
		start := from
		lo := holder_ring_start(h)
		if from < lo || from > h.head do start = lo // gap (overflow) or a foreign incarnation
		w, s := rp.begin(&h.cout.buf, .Attached)
		rp.put_str(w, h.sid)
		rp.put_u8(w, 1)
		rp.put_u64(w, start)
		rp.put_str(w, "")
		rp.end(w, s)
		holder_queue_range(h, start)
		holder_fg_send(h) // the program the client may have missed while detached
		if h.exited {
			w2, s2 := rp.begin(&h.cout.buf, .Exited)
			rp.put_str(w2, h.sid)
			rp.put_i32(w2, h.code)
			rp.end(w2, s2)
		}
	case .Data:
		_ = rp.get_str(&r)
		_ = rp.get_u64(&r)
		b := rp.get_bytes(&r)
		// A stdin pipe keeps input sent before the agent has started (a chat prompt).
		if r.ok && (h.child > 0 || h.stdin_w >= 0) {
			write_all(h.stdin_w >= 0 ? h.stdin_w : h.master, b)
			holder_fg_note(h)
		}
	case .Resize:
		_ = rp.get_str(&r)
		cols := rp.get_u16(&r)
		rows := rp.get_u16(&r)
		if r.ok do set_winsize(h.master, cols, rows)
	case .Detach:
		holder_close_client(h)
	case .Kill:
		holder_kill(h)
	}
}

holder_main :: proc() -> int {
	// The spec arrives as one Spawn frame on stdin from `serve`.
	inq: rp.Queue
	buf: [64 * 1024]u8
	spec: rp.Spawn_Req
	got := false
	for !got {
		n := posix.read(0, &buf[0], len(buf))
		if n <= 0 do return 2
		append(&inq.buf, ..buf[:n])
		t, payload, _, st := rp.next_frame(rp.queue_bytes(&inq))
		if st == .Too_Big do return 2
		if st == .Ok {
			if t != .Spawn do return 2
			ok: bool
			spec, ok = rp.read_spawn(payload)
			if !ok || !rp.valid_sid(spec.sid) do return 2
			got = true
		}
	}

	// Detach from serve and the ssh session: new session, then fork so the holder is not a
	// session leader and is reparented to init when serve exits.
	posix.setsid()
	if pid := posix.fork(); pid != 0 {
		posix._exit(pid < 0 ? 3 : 0)
	}
	posix.signal(.SIGHUP, auto_cast posix.SIG_IGN)
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	posix.umask(posix.S_IRWXG + posix.S_IRWXO)

	h := new(Holder)
	h.spec = spec
	h.sid = spec.sid
	h.client = -1
	h.ring = make([]u8, HOLDER_RING)
	h.created = i64(posix.time(nil))
	for e in spec.env do append(&h.envp, strings.clone_to_cstring(e))
	append(&h.envp, nil)
	h.origin = rp.repo_origin_for_dir(len(spec.cwd) > 0 ? spec.cwd : home_dir())

	fail :: proc(msg: string) -> int {
		line := strings.concatenate({"err ", msg, "\n"}, context.temp_allocator)
		write_all(1, transmute([]u8)line)
		return 4
	}
	h.master = posix.posix_openpt({.RDWR, .NOCTTY})
	if h.master < 0 || posix.grantpt(h.master) != .OK || posix.unlockpt(h.master) != .OK do return fail("openpt")
	set_cloexec(h.master)
	set_nonblock(h.master)
	h.slave = strings.clone_to_cstring(string(posix.ptsname(h.master)))
	set_winsize(h.master, spec.cols, spec.rows)
	h.stdin_r, h.stdin_w = -1, -1
	if (spec.flags & rp.FLAG_PIPE_STDIN) != 0 {
		p: [2]posix.FD
		if posix.pipe(&p) != .OK do return fail("pipe")
		h.stdin_r, h.stdin_w = p[0], p[1]
		set_cloexec(h.stdin_w)
	}

	mkdir_0700(root_dir())
	mkdir_0700(sock_dir())
	h.listen = uds_listen(sock_path(h.sid))
	if h.listen < 0 do return fail("socket")

	sp: [2]posix.FD
	if posix.pipe(&sp) != .OK do return fail("pipe")
	set_cloexec(sp[0]); set_cloexec(sp[1])
	set_nonblock(sp[0]); set_nonblock(sp[1])
	g_sig_w = sp[1]
	posix.signal(.SIGCHLD, on_sigchld)

	argv := spec.argv
	if len(argv) == 0 {
		argv = holder_login_shell_argv(h)
		h.shell_on = true
	}
	if !holder_spawn_child(h, argv) {
		posix.unlink(strings.clone_to_cstring(sock_path(h.sid), context.temp_allocator))
		return fail("fork")
	}
	holder_write_meta(h)

	ready := fmt.tprintf("ok %d\n", posix.getpid())
	write_all(1, transmute([]u8)ready)
	if devnull := posix.open("/dev/null", {.RDWR}); devnull >= 0 {
		posix.dup2(devnull, 0)
		posix.dup2(devnull, 1)
		posix.dup2(devnull, 2)
		if devnull > 2 do posix.close(devnull)
	}

	rd: [64 * 1024]u8
	for {
		free_all(context.temp_allocator)
		pfds: [4]posix.pollfd
		pfds[0] = {fd = h.listen, events = {.IN}}
		pfds[1] = {fd = h.child > 0 ? h.master : -1, events = {.IN}}
		pfds[2] = {fd = sp[0], events = {.IN}}
		pfds[3] = {fd = h.client, events = {.IN}}
		if h.client >= 0 && rp.queue_len(&h.cout) > 0 do pfds[3].events += {.OUT}
		if posix.poll(&pfds[0], 4, holder_fg_timeout(h)) < 0 {
			if posix.errno() == .EINTR do continue
			return 5
		}
		if pfds[2].revents != {} {
			for posix.read(sp[0], &rd[0], 64) > 0 {}
			holder_reap(h)
		}
		if pfds[1].revents != {} && h.child > 0 {
			n := posix.read(h.master, &rd[0], len(rd))
			if n > 0 {
				seq := h.head
				holder_ring_push(h, rd[:n])
				holder_fg_note(h)
				if h.client >= 0 {
					rp.write_data(&h.cout.buf, h.sid, seq, rd[:n])
					holder_flush(h)
				}
			} else if n == 0 || (posix.errno() != .EINTR && posix.errno() != .EAGAIN) {
				// Slave side closed: the child is exiting. Collect it (bounded wait).
				for _ in 0 ..< 200 {
					if h.child <= 0 do break
					holder_reap(h)
					if h.child > 0 {
						ts := posix.timespec{tv_nsec = 5_000_000}
						posix.nanosleep(&ts, nil)
					}
				}
			}
		}
		if pfds[0].revents != {} {
			fd := posix.accept(h.listen, nil, nil)
			if fd >= 0 {
				// One controller: a new attach revokes the previous one.
				holder_close_client(h)
				set_cloexec(fd)
				set_nonblock(fd)
				h.client = fd
			}
		}
		if h.client >= 0 && pfds[3].revents & {.IN, .HUP, .ERR} != {} {
			n := posix.read(h.client, &rd[0], len(rd))
			if n <= 0 {
				if n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR) do holder_close_client(h)
			} else {
				append(&h.cin.buf, ..rd[:n])
				for h.client >= 0 {
					t, payload, used, st := rp.next_frame(rp.queue_bytes(&h.cin))
					if st == .Too_Big {
						holder_close_client(h)
						break
					}
					if st != .Ok do break
					holder_on_frame(h, t, payload)
					if h.client >= 0 do rp.queue_consume(&h.cin, used)
				}
			}
		}
		holder_fg_check(h)
		holder_flush(h)
	}
}
