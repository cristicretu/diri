package diri

// A daemon that is alive but frozen: the app is connected, the socket accepts, and nothing ever
// comes back. Reconnecting can't help (a new connection reaches the same frozen loop), and the
// only fix a person had was to find the process and kill it. The app does that now:
//
//   - while it is used, it pings the daemon when nothing has arrived for WD_IDLE_PING_MS;
//   - a daemon that has answered pings before and then stays silent for DAEMON_FROZEN_MS after
//     one, or that never sent a byte since the app connected, is frozen;
//   - the app sends that exact process (pid and start time, so never a reused pid) SIGABRT, so
//     its crash report shows where it was stuck, then SIGKILL, and drops the connection;
//   - daemon_reconnect_tick starts a new daemon, which stops the agents the frozen one left
//     (agents_live.odin) and resumes their turns (turn_resume.odin).
//
// Time is the machine's awake time (diri_awake_ms): a Mac that slept with a ping out didn't wait
// for it, and neither did its daemon. An older daemon that never answers pings is only ever judged
// by the never-a-byte rule, which every daemon build meets by sending its state on connect.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../sysport/posix"

DAEMON_FROZEN_MS :: 30_000
WD_IDLE_PING_MS :: 15_000
WD_CHECK_MS :: 2_000 // a frame this often while a ping is out (an idle window draws none)

Daemon_Watchdog :: struct {
	connected_ms: i64, // 0 = not yet seen connected
	ping_out_ms:  i64, // 0 = no ping waiting for an answer
	last_rx_ms:   i64,
	any_rx:       bool, // a byte arrived since this connection began
	pong_ok:      bool, // this daemon answers pings
	pid:          i32,  // from its pong
	start_us:     i64,
}

Wd_Action :: enum u8 {
	None,
	Ping,
	Frozen,
}

// The decision, apart from any clock or socket. `rx` = bytes arrived since the last step.
daemon_watchdog_step :: proc(w: ^Daemon_Watchdog, now_ms: i64, rx: bool) -> Wd_Action {
	if w.connected_ms == 0 {
		w^ = {connected_ms = now_ms, last_rx_ms = now_ms}
	}
	if rx {
		w.any_rx = true
		w.last_rx_ms = now_ms
		w.ping_out_ms = 0
		return .None
	}
	if !w.any_rx && now_ms - w.connected_ms >= DAEMON_FROZEN_MS do return .Frozen
	if w.ping_out_ms != 0 {
		if w.pong_ok && now_ms - w.ping_out_ms >= DAEMON_FROZEN_MS do return .Frozen
		return .None
	}
	if now_ms - w.last_rx_ms >= WD_IDLE_PING_MS {
		w.ping_out_ms = now_ms
		return .Ping
	}
	return .None
}

DAEMON_PING_LINE :: `{"op":"ping"}`

// The daemon's answer (daemon_handoff.odin: "ping").
daemon_pong_line :: proc() -> string {
	pid := diri_getpid()
	return fmt.tprintf(`{{"ev":"pong","pid":%d,"start_us":%d}`, pid, diri_proc_start_us(pid))
}

daemon_watchdog_take_pong :: proc(c: ^Daemon_Client, pid: i32, start_us: i64) {
	c.watchdog.pong_ok = true
	c.watchdog.pid = pid
	c.watchdog.start_us = start_us
}

// Each app frame, after the socket was read.
daemon_watchdog_tick :: proc(c: ^Daemon_Client) {
	when ODIN_TEST do return
	if !c.expected do return // headless renders and probes have no daemon to watch
	if !daemon_client_connected(c) {
		c.watchdog = {}
		c.rx_seen = false
		return
	}
	now := diri_awake_ms()
	rx := c.rx_seen
	c.rx_seen = false
	switch daemon_watchdog_step(&c.watchdog, now, rx) {
	case .None:
	case .Ping:
		_ = daemon_client_write_line(c, DAEMON_PING_LINE)
	case .Frozen:
		w := c.watchdog
		dlog_as("diri", "daemon frozen: nothing for %d s%s; stopping it", (now - max(w.ping_out_ms, w.connected_ms)) / 1000, w.pong_ok ? " after a ping" : " since connecting")
		daemon_watchdog_stop_frozen(c)
		daemon_client_disconnect(c)
		c.watchdog = {}
		g_reconnect_last_ms = 0 // look for (and start) a daemon on the next frame
		diri_os_request_render()
		return
	}
	if c.watchdog.ping_out_ms != 0 || !c.watchdog.any_rx do diri_os_request_render_after(WD_CHECK_MS)
}

// SIGABRT (its crash report says where it was stuck), then SIGKILL. Only the process that is
// provably the daemon: its pong's pid and start time, or else the daemon.life marker's.
daemon_watchdog_stop_frozen :: proc(c: ^Daemon_Client) {
	when ODIN_OS == .Windows {
		return
	} else {
		pid := daemon_watchdog_target(c)
		if pid <= 1 || pid == diri_getpid() do return
		posix.kill(posix.pid_t(pid), .SIGABRT)
		for _ in 0 ..< 40 {
			if diri_pid_alive(pid) == 0 do return
			diri_sleep_ms(50)
		}
		posix.kill(posix.pid_t(pid), .SIGKILL)
	}
}

daemon_watchdog_target :: proc(c: ^Daemon_Client) -> i32 {
	w := c.watchdog
	if w.pid > 1 && w.start_us > 0 && diri_proc_start_us(w.pid) == w.start_us do return w.pid
	marker := fmt.tprintf("%s/daemon.life", dl_private_dir(c.state_path, c.sock_path))
	data, err := os.read_entire_file_from_path(marker, context.temp_allocator)
	if err != nil do return 0
	m, ok := dlife_marker_parse(string(data))
	if !ok || m.started <= 0 do return 0
	start := diri_proc_start_us(m.pid)
	if start <= 0 do return 0
	// The marker is written within a moment of the process starting: a reused pid started
	// at some other time.
	if d := m.started - start / 1_000_000; d < -1 || d > 10 do return 0
	return m.pid
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_watchdog_answering_daemon_is_never_frozen :: proc(t: ^testing.T) {
	w: Daemon_Watchdog
	now: i64 = 1_000_000
	testing.expect_value(t, daemon_watchdog_step(&w, now, true), Wd_Action.None)
	w.pong_ok = true
	pings := 0
	for i in 0 ..< 200 { // 400 s of 2 s frames; every ping answered by the next frame
		now += 2000
		a := daemon_watchdog_step(&w, now, i % 9 == 8)
		testing.expect(t, a != .Frozen)
		if a == .Ping {
			pings += 1
			now += 2000
			testing.expect_value(t, daemon_watchdog_step(&w, now, true), Wd_Action.None)
		}
	}
	testing.expect(t, pings > 0, "an idle connection is pinged")
}

@(test)
test_watchdog_silent_after_ping_is_frozen :: proc(t: ^testing.T) {
	w: Daemon_Watchdog
	now: i64 = 5_000
	_ = daemon_watchdog_step(&w, now, true)
	w.pong_ok = true
	got_ping := false
	frozen_at: i64 = 0
	for _ in 0 ..< 40 {
		now += 2000
		switch daemon_watchdog_step(&w, now, false) {
		case .Ping:   got_ping = true
		case .Frozen: frozen_at = now
		case .None:
		}
		if frozen_at != 0 do break
	}
	testing.expect(t, got_ping)
	testing.expect(t, frozen_at != 0, "silence after a ping is frozen")
	testing.expect(t, frozen_at - 5_000 >= WD_IDLE_PING_MS + DAEMON_FROZEN_MS, "not before the full wait")
}

@(test)
test_watchdog_old_daemon_without_pong_is_left_alone :: proc(t: ^testing.T) {
	w: Daemon_Watchdog
	now: i64 = 5_000
	_ = daemon_watchdog_step(&w, now, true) // its state arrived
	for _ in 0 ..< 200 {
		now += 2000
		testing.expect(t, daemon_watchdog_step(&w, now, false) != .Frozen, "no pong support: never judged by pings")
	}
}

@(test)
test_watchdog_never_a_byte_is_frozen :: proc(t: ^testing.T) {
	w: Daemon_Watchdog
	now: i64 = 5_000
	testing.expect_value(t, daemon_watchdog_step(&w, now, false), Wd_Action.None)
	frozen := false
	for _ in 0 ..< 20 {
		now += 2000
		if daemon_watchdog_step(&w, now, false) == .Frozen {
			frozen = true
			break
		}
	}
	testing.expect(t, frozen)
	testing.expect(t, now - 5_000 >= DAEMON_FROZEN_MS)
}

@(test)
test_watchdog_ping_waits_for_its_answer :: proc(t: ^testing.T) {
	w: Daemon_Watchdog
	now: i64 = 5_000
	_ = daemon_watchdog_step(&w, now, true)
	w.pong_ok = true
	// The app was idle (no frames) for a minute; its first frame after that pings once.
	now += 60_000
	testing.expect_value(t, daemon_watchdog_step(&w, now, false), Wd_Action.Ping)
	now += 2000
	testing.expect_value(t, daemon_watchdog_step(&w, now, false), Wd_Action.None)
	now += 2000
	testing.expect_value(t, daemon_watchdog_step(&w, now, true), Wd_Action.None) // the pong
	testing.expect_value(t, w.ping_out_ms, i64(0))
	now += 2000
	testing.expect_value(t, daemon_watchdog_step(&w, now, false), Wd_Action.None) // not again so soon
}

@(test)
test_watchdog_stops_only_the_provable_daemon :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("/tmp/diri-watchdog-%d", diri_getpid())
	_ = os.make_directory(dir)
	defer _ = os.remove_all(dir)
	argv := []cstring{"/bin/sleep", "30", nil}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv(raw_data(argv), strings.clone_to_cstring(dir, context.temp_allocator), &pid, &out_fd, &err_fd), 0)
	diri_fd_close(out_fd)
	diri_fd_close(err_fd)
	defer {
		diri_proc_kill_group_hard(pid)
		ec: i32
		for _ in 0 ..< 100 {
			if diri_proc_wait_nonblock(pid, &ec) != 0 do break
			diri_sleep_ms(10)
		}
	}
	posix.kill(posix.pid_t(pid), .SIGSTOP) // frozen
	start := diri_proc_start_us(pid)
	c: Daemon_Client
	c.sock_path = fmt.tprintf("%s/daemon.sock", dir)
	c.state_path = fmt.tprintf("%s/state.json", dir)
	marker := fmt.tprintf("%s/daemon.life", dir)

	// Nothing to go on: nothing is touched.
	testing.expect_value(t, daemon_watchdog_target(&c), i32(0))
	// A marker for this pid written a day before it started: the pid was reused.
	_ = os.write_entire_file(marker, transmute([]u8)fmt.tprintf("pid=%d build=x started=%d by=app\n", pid, start / 1_000_000 - 86_400))
	testing.expect_value(t, daemon_watchdog_target(&c), i32(0))
	// The marker its own start wrote.
	_ = os.write_entire_file(marker, transmute([]u8)fmt.tprintf("pid=%d build=x started=%d by=app\n", pid, start / 1_000_000))
	testing.expect_value(t, daemon_watchdog_target(&c), pid)
	// A pong's pid and start time win over the marker; a wrong start time is refused.
	_ = os.remove(marker)
	daemon_watchdog_take_pong(&c, pid, start + 1)
	testing.expect_value(t, daemon_watchdog_target(&c), i32(0))
	daemon_watchdog_take_pong(&c, pid, start)
	testing.expect_value(t, daemon_watchdog_target(&c), pid)

	daemon_watchdog_stop_frozen(&c) // SIGABRT stays pending on a stopped process: SIGKILL ends it
	ec: i32 = -1
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		diri_sleep_ms(10)
	}
	testing.expect(t, ec != -1, "the frozen process was stopped")
}
