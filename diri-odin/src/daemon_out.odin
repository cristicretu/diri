package diri

// Daemon -> client writes never wait for the client. Each connection has an output queue: a
// line is written now if the socket takes it, and the rest waits for the next loop turn. A
// client that stops reading (a stuck app, a CLI sleeping between polls) used to block the whole
// daemon for 0.5 s per line and was then dropped mid-line; now it only grows its own queue, and
// is dropped when that passes DAEMON_OUT_MAX on top of its largest line.
//
// Cost: nothing while every client keeps up (one write per line, as before). While one lags,
// the loop polls every 10 ms to flush it.

import "../sysport/posix"

DAEMON_OUT_MAX :: 64 << 20

DAEMON_OUT_KEEP :: 1 << 20 // an emptied queue bigger than this gives its memory back

g_daemon_out_batch: bool // queue only; daemon_out_flush writes at the end of the loop turn (daemon_fleet.odin)
g_daemon_out: ^Daemon // set by daemon_run; nil in the app, the CLI and MCP (plain blocking writes)

// A queue can reach DAEMON_OUT_MAX; its memory goes back to the system when it is done (bg_temp.odin).
daemon_out_queue :: proc() -> [dynamic]u8 {return make([dynamic]u8, 0, 0, bg_page_allocator())}

@(private = "file")
out_client :: proc(fd: i32) -> ^Daemon_Client_Conn {
	if g_daemon_out == nil || fd < 0 do return nil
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

// Before an exec: give every queue up to ~1 s to drain; what's left travels in the handoff file.
daemon_out_drain_before_exec :: proc(d: ^Daemon) {
	for _ in 0 ..< 100 {
		if !daemon_out_flush(d) do return
		diri_sleep_ms(10)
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
			ordered_remove(&d.clients, i)
		} else {
			i += 1
		}
	}
}

// diri_fd_poll that also wakes when a lagging client's socket can take more (POLLOUT), so a
// queue drains at socket speed instead of one buffer per loop turn. Clients sit at
// fds[c_start ..< c_start + len(d.clients)].
daemon_out_poll :: proc(d: ^Daemon, fds: []i32, c_start: i32, timeout_ms: i32, ready: []u8) {
	n := len(fds)
	pfds := make([]posix.pollfd, n, context.temp_allocator)
	for i in 0 ..< n {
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
