package diri

// Daemon -> client writes never wait for the client. Each connection has an output queue: a
// line is written now if the socket takes it, and the rest waits for the next loop turn. A
// client that stops reading (a stuck app, a CLI sleeping between polls) used to block the whole
// daemon for 0.5 s per line and was then dropped mid-line; now it only grows its own queue, and
// is dropped when that passes DAEMON_OUT_MAX on top of its largest line.
//
// Cost: nothing while every client keeps up (one write per line, as before). While one lags,
// the loop polls every 10 ms to flush it.

import "core:time"
import "../sysport/posix"

DAEMON_OUT_MAX :: 64 << 20

DAEMON_OUT_KEEP :: 1 << 20 // an emptied queue bigger than this gives its memory back

g_daemon_out_batch: bool // queue only; daemon_out_flush writes at the end of the loop turn (daemon_fleet.odin)
// True on the thread that owns the clients. The MCP gateway runs tools on threads of the same process,
// which write to sockets of their own: looking for those among the clients while the loop removed one
// crashed the daemon.
@(thread_local)
g_daemon_out_loop: bool
g_daemon_out: ^Daemon // set by daemon_run; nil in the app, the CLI and MCP (plain blocking writes)

// A queue can reach DAEMON_OUT_MAX; its memory goes back to the system when it is done (bg_temp.odin).
daemon_out_queue :: proc() -> [dynamic]u8 {return make([dynamic]u8, 0, 0, bg_page_allocator())}

@(private = "file")
out_client :: proc(fd: i32) -> ^Daemon_Client_Conn {
	if !g_daemon_out_loop || g_daemon_out == nil || fd < 0 do return nil
	for &c in g_daemon_out.clients do if c.fd == fd do return &c
	return nil
}

// Nonblocking write of as much of `b` as the socket takes. -1 on a dead socket.
@(private = "file")
out_write :: proc(fd: i32, b: []u8) -> int {
	n := 0
	for n < len(b) {
		w := posix.write(posix.FD(fd), raw_data(b[n:]), uint(len(b)) - uint(n))
		if w > 0 {
			n += int(w)
			continue
		}
		e := posix.errno()
		if e == .EINTR do continue
		if e == .EAGAIN || e == .EWOULDBLOCK do break
		return -1
	}
	return n
}

// daemon_send_line's path for daemon clients. False when the client is gone or over its cap
// (the loop then closes it).
daemon_out_send :: proc(c: ^Daemon_Client_Conn, line: string) -> bool {
	if c.out_dead do return false
	if len(c.tx) == 0 && !g_daemon_out_batch {
		n := out_write(c.fd, transmute([]u8)line)
		if n < 0 {
			c.out_dead = true
			return false
		}
		if n == len(line) {
			nl := u8('\n')
			if out_write(c.fd, []u8{nl}) == 1 do return true
			append(&c.tx, nl)
			return true
		}
		append(&c.tx, ..transmute([]u8)line[n:])
	} else {
		append(&c.tx, ..transmute([]u8)line)
	}
	append(&c.tx, '\n')
	// One line may be bigger than the limit by itself: all of a long history, for a client that asked
	// for it. Who doesn't read it is dropped once that much more is waiting.
	c.tx_big = max(c.tx_big, len(line))
	if len(c.tx) - c.tx_pos > DAEMON_OUT_MAX + c.tx_big {
		c.out_dead = true
		return false
	}
	return true
}

// Queued path when fd is a client of this daemon. handled=false: not a client, write directly.
daemon_out_try_send :: proc(fd: i32, line: string) -> (ok: bool, handled: bool) {
	c := out_client(fd)
	if c == nil do return false, false
	return daemon_out_send(c, line), true
}

// Once per loop turn: flush what each client will take. True while something still waits.
daemon_out_flush :: proc(d: ^Daemon) -> (pending: bool) {
	for &c in d.clients {
		if len(c.tx) == 0 || c.out_dead do continue
		n := out_write(c.fd, c.tx[c.tx_pos:])
		if n < 0 {
			c.out_dead = true
			continue
		}
		// Moving what is left to the front after every write made a long queue cost its length squared.
		c.tx_pos += n
		if c.tx_pos == len(c.tx) {
			c.tx_pos, c.tx_big = 0, 0
			clear(&c.tx)
			if cap(c.tx) > DAEMON_OUT_KEEP {
				alloc := c.tx.allocator
				delete(c.tx)
				c.tx = make([dynamic]u8, 0, 0, alloc)
			}
		} else {
			if c.tx_pos > DAEMON_OUT_KEEP && c.tx_pos > len(c.tx) / 2 {
				remove_range(&c.tx, 0, c.tx_pos)
				c.tx_pos = 0
			}
			pending = true
		}
	}
	return
}

DAEMON_DRAIN_MS :: 1000.0

// Before an exec: give every queue up to a second to drain; what's left travels in the handoff file.
// It goes as fast as the clients read. Sleeping 10 ms after each write moved one socket buffer (8 KB)
// a time, so the state the updated app had just asked for always took the whole second.
daemon_out_drain_before_exec :: proc(d: ^Daemon) {
	start := time.tick_now()
	fds := make([dynamic]posix.pollfd, 0, len(d.clients), context.temp_allocator)
	for {
		// Agent stdin has no handoff record: what an agent hasn't read by then is lost, as before.
		stdin_pending := daemon_stdin_flush()
		if !daemon_out_flush(d) && !stdin_pending do return
		if time.duration_milliseconds(time.tick_since(start)) >= DAEMON_DRAIN_MS do return
		clear(&fds)
		for &c in d.clients do if len(c.tx) > 0 && !c.out_dead do append(&fds, posix.pollfd{fd = posix.FD(c.fd), events = {.OUT}})
		if len(fds) == 0 {
			diri_sleep_ms(10)
		} else {
			posix.poll(&fds[0], posix.nfds_t(len(fds)), 10)
		}
	}
}

// Closes clients whose socket died or whose queue passed the cap.
daemon_out_reap :: proc(d: ^Daemon) {
	i := 0
	for i < len(d.clients) {
		if d.clients[i].out_dead {
			cua_ask_client_gone(d, d.clients[i].fd) // cua_ask.odin
			mcpx_ask_client_gone(d, d.clients[i].fd) // mcpx_ask.odin
			events_outbound_client_gone(d.clients[i].fd)
			diri_fd_close(d.clients[i].fd)
			delete(d.clients[i].rx_buf)
			delete(d.clients[i].tx)
			delete(d.clients[i].part)
			ordered_remove(&d.clients, i)
		} else {
			i += 1
		}
	}
}

// diri_fd_poll that also wakes when a lagging client's socket can take more (POLLOUT), so a
// queue drains at socket speed instead of one buffer per loop turn. Clients sit at
// fds[c_start ..< c_start + len(d.clients)].
// fds from `w_start` on are agent stdin with input queued (daemon_stdin_poll_fds): POLLOUT only.
daemon_out_poll :: proc(d: ^Daemon, fds: []i32, c_start: i32, timeout_ms: i32, ready: []u8, w_start := -1) {
	n := len(fds)
	pfds := make([]posix.pollfd, n, context.temp_allocator)
	for i in 0 ..< n {
		if w_start >= 0 && i >= w_start {
			pfds[i] = posix.pollfd{fd = posix.FD(fds[i]), events = {.OUT}}
			ready[i] = 0
			continue
		}
		pfds[i] = posix.pollfd{fd = posix.FD(fds[i]), events = {.IN}}
		ci := i - int(c_start)
		if ci >= 0 && ci < len(d.clients) && len(d.clients[ci].tx) > 0 && !d.clients[ci].out_dead {
			pfds[i].events += {.OUT}
		}
		ready[i] = 0
	}
	if posix.poll(&pfds[0], posix.nfds_t(n), i32(timeout_ms)) <= 0 do return
	for i in 0 ..< n {
		r := pfds[i].revents
		if .IN in r || .HUP in r || .ERR in r || .NVAL in r do ready[i] = 1
		if .OUT in r do ready[i] = 1 // the loop's nonblocking read is harmless; the flush below runs
	}
}

// ── Agent stdin ──────────────────────────────────────────────────────────────
// Daemon -> agent stdin gets the same treatment. A prompt bigger than the pipe (64 KB) was cut off
// when the agent had not started reading within 0.5 s: the write gave up and the turn's stdin was
// closed. What the pipe won't take now waits here; the loop polls those fds for POLLOUT and writes
// as the agent reads. A close asked for meanwhile happens once the queue is empty.
//
// Cost: nothing while agents keep up (one write per line, as before).

DAEMON_STDIN_MAX :: 256 << 20 // one agent's unread input; past it the write fails as before

Daemon_Stdin_Out :: struct {
	fd:          i32,
	tx:          [dynamic]u8,
	pos:         int,
	close_after: bool,
}

g_daemon_stdin_out: [dynamic]Daemon_Stdin_Out

@(private = "file")
stdin_out_find :: proc(fd: i32) -> int {
	for &q, i in g_daemon_stdin_out do if q.fd == fd do return i
	return -1
}

@(private = "file")
stdin_out_remove :: proc(i: int) {
	delete(g_daemon_stdin_out[i].tx)
	unordered_remove(&g_daemon_stdin_out, i)
}

// Writes one line to an agent's stdin without waiting for the agent. False: the pipe is gone or
// the agent left more than DAEMON_STDIN_MAX unread (the caller closes stdin, as before).
daemon_job_send_line :: proc(fd: i32, line: string) -> bool {
	if fd < 0 do return false
	if g_daemon_out == nil do return daemon_send_line(fd, line) // the app, CLI and tests: plain writes
	if i := stdin_out_find(fd); i >= 0 {
		q := &g_daemon_stdin_out[i]
		if len(q.tx) - q.pos + len(line) + 1 > DAEMON_STDIN_MAX {
			stdin_out_remove(i)
			return false
		}
		append(&q.tx, ..transmute([]u8)line)
		append(&q.tx, '\n')
		return true
	}
	n := out_write(fd, transmute([]u8)line)
	if n < 0 do return false
	if n == len(line) {
		nl := u8('\n')
		w := out_write(fd, []u8{nl})
		if w < 0 do return false
		if w == 1 do return true
	}
	if len(line) - n + 1 > DAEMON_STDIN_MAX do return false
	q := Daemon_Stdin_Out{fd = fd, tx = daemon_out_queue()}
	if n < len(line) do append(&q.tx, ..transmute([]u8)line[n:])
	append(&q.tx, '\n')
	append(&g_daemon_stdin_out, q)
	return true
}

// Closes an agent's stdin once what is queued for it has been written.
daemon_job_close_stdin :: proc(fd: i32) {
	if fd <= 0 do return
	if i := stdin_out_find(fd); i >= 0 {
		g_daemon_stdin_out[i].close_after = true
		return
	}
	diri_fd_close(fd)
}

// Closes an agent's stdin now and drops what is queued: its process is gone or being torn down.
daemon_job_drop_stdin :: proc(fd: i32) {
	if fd <= 0 do return
	if i := stdin_out_find(fd); i >= 0 do stdin_out_remove(i)
	diri_fd_close(fd)
}

// Once per loop turn: writes what each agent will take. True while something still waits.
daemon_stdin_flush :: proc() -> (pending: bool) {
	i := 0
	for i < len(g_daemon_stdin_out) {
		q := &g_daemon_stdin_out[i]
		n := out_write(q.fd, q.tx[q.pos:])
		if n >= 0 do q.pos += n
		if n < 0 || q.pos == len(q.tx) {
			// Done, or the agent closed its end (its exit is reported through stdout as before).
			if q.close_after do diri_fd_close(q.fd)
			stdin_out_remove(i)
			continue
		}
		if q.pos > DAEMON_OUT_KEEP && q.pos > len(q.tx) / 2 {
			remove_range(&q.tx, 0, q.pos)
			q.pos = 0
		}
		pending = true
		i += 1
	}
	return
}

// The stdin fds with something queued, for the loop's poll (POLLOUT only).
daemon_stdin_poll_fds :: proc(fds: ^[dynamic]i32) {
	for &q in g_daemon_stdin_out do append(fds, q.fd)
}
