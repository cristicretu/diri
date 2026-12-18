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
import "core:time"
import "../sysport/posix"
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
	cols, rows: u16,
	created:   i64,
	origin:    string,
	why:       string, // a program that did not start: the reason, when there is more to say than that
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

holder_child_done :: proc(h: ^Holder, status: c.int) {
	h.child = 0
	holder_drain_master(h) // the agent's last output, still buffered in the PTY
	code := exit_code(status)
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
		if cols > 0 && rows > 0 do holder_resize(h, cols, rows)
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
		if r.ok do holder_resize(h, cols, rows)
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
	link, reply := holder_link()
	if link < 0 do return 2
	for !got {
		n := posix.read(link, &buf[0], len(buf))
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

	if !holder_detach() do return 3

	h := new(Holder)
	h.spec = spec
	h.sid = spec.sid
	h.client = -1
	h.ring = make([]u8, HOLDER_RING)
	h.created = time.time_to_unix(time.now())
	for e in spec.env do append(&h.envp, strings.clone_to_cstring(e))
	append(&h.envp, nil)
	h.origin = rp.repo_origin_for_dir(len(spec.cwd) > 0 ? spec.cwd : home_dir())

	fail :: proc(reply: posix.FD, msg: string) -> int {
		line := strings.concatenate({"err ", msg, "\n"}, context.temp_allocator)
		write_all(reply, transmute([]u8)line)
		return 4
	}
	h.cols, h.rows = spec.cols, spec.rows
	if err := holder_open_pty(h); len(err) > 0 do return fail(reply, err)

	mkdir_0700(root_dir())
	mkdir_0700(sock_dir())
	h.listen = uds_listen(sock_path(h.sid))
	if h.listen < 0 do return fail(reply, "socket")

	ended := holder_watch_ends()
	if ended < 0 do return fail(reply, "pipe")

	argv := spec.argv
	if len(argv) == 0 {
		argv = holder_login_shell_argv(h)
		h.shell_on = true
	}
	if !holder_spawn_child(h, argv) {
		posix.unlink(strings.clone_to_cstring(sock_path(h.sid), context.temp_allocator))
		return fail(reply, len(h.why) > 0 ? h.why : "fork")
	}
	holder_write_meta(h)

	ready := fmt.tprintf("ok %d\n", posix.getpid())
	write_all(reply, transmute([]u8)ready)
	holder_let_go(link, reply)

	rd: [64 * 1024]u8
	for {
		free_all(context.temp_allocator)
		pfds: [4]posix.pollfd
		pfds[0] = {fd = h.listen, events = {.IN}}
		pfds[1] = {fd = h.child > 0 ? h.master : -1, events = {.IN}}
		pfds[2] = {fd = ended, events = {.IN}}
		pfds[3] = {fd = h.client, events = {.IN}}
		if h.client >= 0 && rp.queue_len(&h.cout) > 0 do pfds[3].events += {.OUT}
		if posix.poll(&pfds[0], 4, holder_fg_timeout(h)) < 0 {
			if posix.errno() == .EINTR do continue
			return 5
		}
		if pfds[2].revents != {} {
			for posix.read(ended, &rd[0], 64) > 0 {}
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
						time.sleep(5 * time.Millisecond)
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
