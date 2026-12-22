package diri

// What a new connection gets first.
//
// The daemon used to send every message of every chat to whoever connected, before they had said a
// word. The app asks for the newest messages only (state_tail.odin), so each time it opened it also
// read and parsed a copy of everything it was about to replace, and an agent's one-line tool call
// waited behind the same. Past DAEMON_OUT_MAX nobody could connect at all.
//
// Now the first line decides:
//   get_state             the state it asks for, then the rest of the greeting
//   {"op":"greet"}        the greeting, at once
//   {"op":"greet","state":false}  nothing: the caller only wants the answer to its next line
//   {"op":"greet","events":false}  nothing, and later only answers: not what happens in every chat
//   any other line        the greeting, then the answer, as before
// A connection that says nothing gets the greeting after GREET_WAIT, so programs written against the
// old behavior still work. Daemons from before this ignore "greet" and send everything.

import "core:bytes"
import "core:strings"
import "core:testing"
import "core:time"
import "../sysport/posix"

GREET_WAIT :: 30 * time.Millisecond
GREET_LINE :: `{"op":"greet"}`
GREET_QUIET_LINE :: `{"op":"greet","state":false}`
GREET_ANSWERS_LINE :: `{"op":"greet","events":false}`

@(private = "file")
greet_rest :: proc(d: ^Daemon, fd: i32) {
	daemon_send_line(fd, daemon_build_events_state_event(d, "events_state", context.temp_allocator))
	daemon_sched_send_state(d, fd)
	daemon_send_line(fd, accounts_build_event(&g_accounts)) // accounts.odin
	fam_daemon_send(fd) // term_family.odin
	cua_live_replay_to_client(fd) // cua_live.odin
}

@(private = "file")
greet_now :: proc(d: ^Daemon, c: ^Daemon_Client_Conn) {
	c.waiting = false
	fd := c.fd // the lines below may move d.clients
	daemon_send_line(fd, daemon_build_state_event(d, context.temp_allocator))
	greet_rest(d, fd)
}

// Before a client's line is handled. `rest`: get_state was first, so send the rest after its answer.
// done: the line was only about the greeting.
daemon_greet_line :: proc(d: ^Daemon, fd: i32, line: string) -> (done, rest: bool) {
	ci := daemon_client_index(d, fd)
	if ci < 0 do return
	first := d.clients[ci].waiting
	if len(line) < 64 && line == GREET_QUIET_LINE {
		d.clients[ci].waiting = false
		return true, false
	}
	if len(line) < 64 && line == GREET_ANSWERS_LINE {
		d.clients[ci].waiting, d.clients[ci].quiet = false, true
		return true, false
	}
	if len(line) < 64 && line == GREET_LINE {
		if first do greet_now(d, &d.clients[ci])
		return true, false
	}
	if !first do return
	if strings.has_prefix(line, STATE_PART_START) { // state_part.odin
		d.clients[ci].waiting = false
		return
	}
	if len(line) < 256 && strings.contains(line, `"get_state"`) {
		d.clients[ci].waiting = false
		return false, true
	}
	greet_now(d, &d.clients[ci])
	return
}

daemon_greet_after :: proc(d: ^Daemon, fd: i32) {
	if daemon_client_index(d, fd) >= 0 do greet_rest(d, fd)
}

// Those that have said nothing for GREET_WAIT (`all`: every one, before the daemon hands over).
// Returns how long the loop may sleep for the next one, or -1.
daemon_greet_tick :: proc(d: ^Daemon, all := false) -> (wait_ms: i32) {
	wait_ms = -1
	for i := 0; i < len(d.clients); i += 1 {
		c := &d.clients[i]
		if !c.waiting || c.out_dead do continue
		left := GREET_WAIT - time.tick_since(c.came)
		if all || left <= 0 {
			// The loop was busy, not the client: what it said is there, and is read next.
			fds, ready := [1]i32{c.fd}, [1]u8{}
			if !all && diri_fd_poll(raw_data(fds[:]), 1, 0, raw_data(ready[:])) > 0 && ready[0] != 0 do continue
			greet_now(d, c)
			continue
		}
		ms := i32(time.duration_milliseconds(left)) + 1
		wait_ms = wait_ms < 0 ? ms : min(wait_ms, ms)
	}
	return
}

// Where the first line in `rx` ends, or -1. `seen` is how much of it was looked at before: a line of
// megabytes arrives in thousands of reads, and looking through all of it after each took seconds.
rx_line_end :: proc(rx: []u8, seen: ^int) -> int {
	from := seen^ <= len(rx) ? seen^ : 0
	nl := bytes.index_byte(rx[from:], '\n')
	seen^ = nl < 0 ? len(rx) : 0
	return nl < 0 ? -1 : from + nl
}

@(test)
test_rx_line_end :: proc(t: ^testing.T) {
	rx := make([dynamic]u8)
	defer delete(rx)
	seen := 0
	testing.expect_value(t, rx_line_end(rx[:], &seen), -1)
	append(&rx, "abc")
	testing.expect_value(t, rx_line_end(rx[:], &seen), -1)
	testing.expect_value(t, seen, 3)
	append(&rx, "d\nef\n")
	testing.expect_value(t, rx_line_end(rx[:], &seen), 4)
	remove_range(&rx, 0, 5)
	testing.expect_value(t, rx_line_end(rx[:], &seen), 2)
	remove_range(&rx, 0, 3)
	testing.expect_value(t, rx_line_end(rx[:], &seen), -1)
	seen = 9 // the buffer was emptied meanwhile
	append(&rx, "\n")
	testing.expect_value(t, rx_line_end(rx[:], &seen), 0)
}

@(test)
test_a_new_connection_is_greeted_by_what_it_says_first :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	// What arrives after `line` ("" = nothing said): the "ev" of each line, whether the state came whole.
	says :: proc(t: ^testing.T, d: ^Daemon, line: string) -> (evs: string, whole, tail: int) {
		sv: [2]posix.FD
		if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
		defer diri_fd_close(i32(sv[1]))
		fd := i32(sv[0])
		append(&d.clients, Daemon_Client_Conn{fd = fd, waiting = true, came = time.tick_now()})
		defer {
			diri_fd_close(fd)
			clear(&d.clients)
		}
		testing.expect(t, daemon_greet_tick(d) > 0, "it gets a moment to speak")
		daemon_broadcast_line(d, `{"ev":"delta"}`) // not for it yet
		if len(line) > 0 {
			done, rest := daemon_greet_line(d, fd, line)
			if !done do daemon_handle_client_line(d, fd, line)
			if rest do daemon_greet_after(d, fd)
		} else {
			d.clients[0].came._nsec -= i64(GREET_WAIT)
			l := STATE_GET_LINE + "\n"
			diri_fd_write_all(i32(sv[1]), raw_data(l), i32(len(l)))
			testing.expect(t, daemon_greet_tick(d) < 0 && d.clients[0].waiting, "it spoke while the daemon was busy")
			got: [64]u8
			diri_fd_read_nonblock(fd, raw_data(got[:]), len(got))
		}
		testing.expect_value(t, daemon_greet_tick(d), -1)
		daemon_broadcast_line(d, `{"ev":"over"}`)
		rx: [dynamic]u8
		defer delete(rx)
		sb := strings.builder_make(context.temp_allocator)
		for {
			l, ok := mcp_uds_read_line(i32(sv[1]), &rx, 2000, context.temp_allocator)
			if !testing.expect(t, ok) || l == `{"ev":"over"}` do break
			if strings.has_prefix(l, `{"ev":"state"`) {
				if strings.contains(l, `"msg_all"`) do tail += 1
				else do whole += 1
			}
			e := l[min(len(l), 7):]
			strings.write_string(&sb, e[:max(0, strings.index_byte(e, '"'))])
			strings.write_byte(&sb, ' ')
		}
		return strings.to_string(sb), whole, tail
	}
	d: Daemon
	store_state_init(&d.state)
	defer {store_state_destroy(&d.state); delete(d.clients)}
	append(&d.state.threads, Store_Thread{id = strings.clone("t"), title = strings.clone("Chat"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1, live_from = -1})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("hi")})

	evs, whole, tail := says(t, &d, STATE_GET_LINE) // the app
	testing.expectf(t, whole == 0 && tail == 1 && strings.has_prefix(evs, "state events_state "), "%s", evs)
	all := evs
	evs, whole, tail = says(t, &d, `{"op": "get_state"}`)
	testing.expectf(t, whole == 1 && tail == 0 && evs == all, "%s", evs)
	evs, whole, tail = says(t, &d, "") // a program that waits for the state, as it could before
	testing.expectf(t, whole == 1 && tail == 0 && evs == all, "%s", evs)
	evs, whole, tail = says(t, &d, GREET_LINE)
	testing.expectf(t, whole == 1 && tail == 0 && evs == all, "%s", evs)
	evs, whole, tail = says(t, &d, GREET_QUIET_LINE)
	testing.expectf(t, evs == "", "%s", evs)
	evs, whole, tail = says(t, &d, `{"op":"ping"}`) // the greeting first, then the answer
	testing.expectf(t, whole == 1 && strings.has_prefix(evs, all) && strings.contains(evs, "pong"), "%s", evs)
}
