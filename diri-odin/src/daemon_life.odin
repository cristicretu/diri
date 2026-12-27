package diri

// The daemon's life in daemon.log: one timestamped line when it starts (pid, build, how it was
// started and by whom) and one when it ends (why), so a daemon that changed pid can be explained.
//
// On 2026-12-09 the daemon went from pid 85265 to 58811 and the log only had handoff lines. pid
// 85265 had been started detached (before launchd jobs) by a command run inside Diri 1.0, so it
// lived in Diri 1.0's process coalition, and every install's execve handoff kept it there. Closing
// Diri 1.0 and its leftovers in Activity Monitor SIGKILLed it along with the app. Hence:
//   - start says "via launchd job <label>", "via handoff", or "outside launchd": the last one shares
//     the coalition of whatever started it, and dies with it;
//   - an upgrade of a daemon outside launchd with nothing running restarts it in a launchd job of
//     its own instead of exec'ing in place (dlife_rehome);
//   - SIGKILL can't be logged, so `daemon.life` (next to the socket's state) records the running
//     daemon. It is removed whenever an exit is logged; the next start that still finds it says the
//     previous daemon ended without a word: SIGKILL (force quit, Activity Monitor, jetsam) or a
//     crash the handler couldn't log.
// Fatal signals are logged from a C handler (daemon_posix.c: diri_daemon_life_arm).
//
// Tests never reach the person's daemon: in test builds daemon_run, daemon_spawn and the CLI
// refuse any socket under the real ~/.diri-odin (the passwd home, whatever HOME says).

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"

g_daemon_started_by: string // `--started-by`: app, app-reconnect, client, cli, cli-upgrade, rehome
g_dlife_exit_reason: string // set where the daemon decides to end; logged by dlife_end
g_dlife_rehomed: bool       // dlife_rehome started a replacement; daemon_handoff.odin answers the CLI
g_dlife_rehome_build: string

// One timestamped line on stderr (the daemon's stdout/stderr are daemon.log).
dlog_as :: proc(who: string, format: string, args: ..any) {
	ts: [32]u8
	n := diri_log_timestamp(&ts[0], i32(len(ts)))
	line := fmt.tprintf("%s %s[%d]: %s\n", string(ts[:n]), who, diri_getpid(), fmt.tprintf(format, ..args))
	diri_fd_write_all(diri_stdio_fd(2), raw_data(line), i32(len(line))) // stderr is the log file; not "2" on Windows
}

dlog :: proc(format: string, args: ..any) {
	dlog_as("diri daemon", format, ..args)
}

// The log next to a scratch socket, so a test or a second daemon never writes the person's log.
daemon_log_path_for :: proc(custom_sock: string, allocator := context.allocator) -> string {
	if len(custom_sock) > 0 {
		if i := strings.last_index_byte(custom_sock, '/'); i > 0 do return fmt.aprintf("%s/daemon.log", custom_sock[:i], allocator = allocator)
	}
	return diri_default_log_path(allocator)
}

// "launchd job <label>" when this process is (or was exec'd from) one of our launchd jobs.
@(private = "file")
dlife_job :: proc() -> string {
	name := os.get_env("XPC_SERVICE_NAME", context.temp_allocator)
	if strings.has_prefix(name, DAEMON_JOB_PREFIX) || strings.has_prefix(name, RELAY_JOB_PREFIX) do return name
	return ""
}

// The daemon runs in a coalition of its own (a launchd job), so ending another app can't end it.
dlife_homed :: proc() -> bool {
	return len(dlife_job()) > 0
}

@(private = "file")
dlife_via :: proc() -> string {
	job := dlife_job()
	home := len(job) > 0 ? fmt.tprintf("launchd job %s", job) : "outside launchd: it dies with the app or terminal that started it"
	if len(g_daemon_resume_handoff) > 0 do return fmt.tprintf("handoff (%s)", home)
	return len(job) > 0 ? fmt.tprintf("launchd (%s)", home) : fmt.tprintf("detached (%s)", home)
}

dlife_marker_path :: proc(d: ^Daemon) -> string {
	return fmt.tprintf("%s/daemon.life", dl_private_dir(d.state_path, d.sock_path))
}

Dlife_Marker :: struct {
	pid:     i32,
	build:   string,
	started: i64,
	by:      string,
}

dlife_marker_parse :: proc(s: string) -> (m: Dlife_Marker, ok: bool) {
	for f in strings.fields(s, context.temp_allocator) {
		eq := strings.index_byte(f, '=')
		if eq <= 0 do continue
		k, v := f[:eq], f[eq + 1:]
		switch k {
		case "pid":
			n, nok := strconv.parse_int(v)
			if nok do m.pid = i32(n)
		case "build":   m.build = v
		case "started": m.started, _ = strconv.parse_i64(v)
		case "by":      m.by = v
		}
	}
	return m, m.pid > 0
}

@(private = "file")
dlife_local_time :: proc(unix_s: i64) -> string {
	buf := make([]u8, 32, context.temp_allocator)
	t: posix.time_t = posix.time_t(unix_s)
	lt: posix.tm
	off: i64 = 0
	if posix.localtime_r(&t, &lt) != nil do off = i64(lt.tm_gmtoff)
	n := diri_log_format_time(unix_s, off, raw_data(buf), i32(len(buf)))
	return string(buf[:n])
}

// What to say about the daemon a leftover marker describes, or "" when nothing needs saying.
dlife_previous_verdict :: proc(m: Dlife_Marker, self_pid: i32, resuming_handoff: bool, alive: bool) -> string {
	if m.pid == self_pid && resuming_handoff do return "" // this process before its exec
	if m.pid != self_pid && alive do return fmt.tprintf("previous daemon pid %d (build %s) is still running", m.pid, m.build)
	started := m.started > 0 ? dlife_local_time(m.started) : "?"
	return fmt.tprintf("previous daemon pid %d (build %s, started %s by %s) ended without logging an exit: killed with SIGKILL (force quit, Activity Monitor, memory pressure) or a crash", m.pid, m.build, started, len(m.by) > 0 ? m.by : "?")
}

dlife_begin :: proc(d: ^Daemon) {
	pid := diri_getpid()
	build := len(d.build_id) > 0 ? d.build_id : daemon_build_id(context.temp_allocator)
	marker := dlife_marker_path(d)
	cmarker := strings.clone_to_cstring(marker, context.temp_allocator)
	if data, err := os.read_entire_file_from_path(marker, context.temp_allocator); err == nil {
		if m, ok := dlife_marker_parse(string(data)); ok {
			alive := m.pid != pid && diri_pid_alive(m.pid) == 1
			if !(alive && g_daemon_started_by == "rehome") { // the daemon that started this one is about to exit
				if v := dlife_previous_verdict(m, pid, len(g_daemon_resume_handoff) > 0, alive); len(v) > 0 do dlog("%s", v)
			}
		}
	}
	by := len(g_daemon_started_by) > 0 ? g_daemon_started_by : "unknown"
	dlog("start: pid %d, build %s, via %s, started by %s, parent pid %d, socket %s", pid, build, dlife_via(), by, posix.getppid(), d.sock_path)
	body := fmt.tprintf("pid=%d build=%s started=%d by=%s\n", pid, build, time.to_unix_seconds(time.now()), by)
	_ = diri_atomic_write_file(cmarker, raw_data(body), i32(len(body)))
	when !ODIN_TEST {
		diri_daemon_life_arm(cmarker, pid)
		diri_crash_arm_signals() // crash_capture.m first, then the exit line
	}
}

dlife_end :: proc(d: ^Daemon) {
	reason := len(g_dlife_exit_reason) > 0 ? g_dlife_exit_reason : "quit"
	dlog("exit: %s", reason)
	marker := dlife_marker_path(d)
	// A rehomed replacement may already have written its own marker: only remove ours.
	if data, err := os.read_entire_file_from_path(marker, context.temp_allocator); err == nil {
		if m, ok := dlife_marker_parse(string(data)); ok && m.pid == diri_getpid() {
			diri_unlink_file(strings.clone_to_cstring(marker, context.temp_allocator))
		}
	}
}

dlife_not_started :: proc(sock, why: string) {
	by := len(g_daemon_started_by) > 0 ? g_daemon_started_by : "unknown"
	dlog("not started (%s, started by %s): %s", sock, by, why)
}

// An upgrade of a daemon that runs outside launchd, with nothing running: start the new build in
// a launchd job of its own and quit, instead of exec'ing in place (which keeps the old coalition).
// With agents or terminals running the in-place handoff is kept: they matter more.
dlife_rehome :: proc(d: ^Daemon, exe, build: string) -> bool {
	when ODIN_TEST do return false
	if dlife_homed() do return false
	if os.get_env("DIRI_DAEMON_NO_LAUNCHD", context.temp_allocator) == "1" || os.get_env("DIRI_DAEMON_NO_REHOME", context.temp_allocator) == "1" do return false
	if dterm_running_count() > 0 || len(d.title_jobs) > 0 || len(d.side_asks) > 0 || bg_compact_running_count(d) > 0 do return false
	for &j in d.jobs do if !j.exited do return false
	suggest_claude_cancel(d)

	daemon_save_state(d, now = true)
	if save_kept_holds() do return false // it would be lost
	tr_flush(d, true)
	csock := strings.clone_to_cstring(d.sock_path, context.temp_allocator)
	cstate := strings.clone_to_cstring(d.state_path, context.temp_allocator)
	clog := strings.clone_to_cstring(fmt.tprintf("%s/daemon.log", dl_private_dir(d.state_path, d.sock_path)), context.temp_allocator)
	diri_fd_close(d.listen_fd)
	d.listen_fd = -1
	diri_unlink_file(csock)
	dterm_service_stop(false) // releases <sock>.term; terminals are saved, none runs
	if g_daemon_lock_fd >= 0 { // the replacement takes it (daemon_run)
		diri_fd_close(g_daemon_lock_fd)
		g_daemon_lock_fd = -1
	}
	if daemon_spawn_exe(exe, clog, csock, cstate, "rehome") == 0 {
		for _ in 0 ..< 250 { // the CLI's next step expects a daemon on the socket
			if fd := diri_uds_connect(csock); fd >= 0 {
				diri_fd_close(fd)
				break
			}
			diri_sleep_ms(20)
		}
		g_dlife_rehomed = true
		g_dlife_rehome_build = strings.clone(build)
		g_dlife_exit_reason = fmt.aprintf("restarted in its own launchd job on build %s (it ran outside launchd)", build)
		d.quit_requested = true
		return true
	}
	// launchd and the detached spawn both failed: keep serving and hand off in place.
	g_daemon_lock_fd = diri_lock_file_wait(strings.clone_to_cstring(daemon_lock_path(d.sock_path), context.temp_allocator), 1000)
	d.listen_fd = diri_uds_listen(csock)
	if d.listen_fd < 0 {
		g_dlife_exit_reason = "lost its socket while restarting"
		d.quit_requested = true
		return false
	}
	_ = dterm_service_start(d.sock_path, d.state_path)
	return false
}

dlife_rehomed_event :: proc() -> string {
	return fmt.tprintf(`{{"ev":"daemon_upgraded","rehomed":true,"pid":0,"build":"%s","agents":0}`, g_dlife_rehome_build)
}

// ── Test isolation ───────────────────────────────────────────────────────────

// The person's real data folder: the passwd home, so a test that set HOME still can't reach it.
dlife_owner_data_dir :: proc() -> string {
	home := ""
	if pw := posix.getpwuid(posix.getuid()); pw != nil && pw.pw_dir != nil do home = string(pw.pw_dir)
	if len(home) == 0 do home = os.get_env("HOME", context.temp_allocator)
	return fmt.tprintf("%s/.diri-odin", home)
}

dlife_is_owner_path :: proc(path: string) -> bool {
	dir := dlife_owner_data_dir()
	return path == dir || strings.has_prefix(path, fmt.tprintf("%s/", dir))
}

// The daemon of this home: the person's real folder, or in a release build the folder $HOME names
// (the same in normal use; differs only under a changed HOME, as the update rehearsal runs). Only
// it takes over from Diri 1.0, gives sessions back, serves the phone and stays up while alone;
// a daemon on any other socket is a scratch one.
dlife_is_home_daemon :: proc(sock_path: string) -> bool {
	if dlife_is_owner_path(sock_path) do return true
	when ODIN_TEST {
		return false
	} else {
		dir := diri_data_dir(context.temp_allocator)
		return sock_path == dir || strings.has_prefix(sock_path, fmt.tprintf("%s/", dir))
	}
}

// Test builds only: true (refused, and said so) for a socket in the person's ~/.diri-odin.
dlife_refuse_owner_path :: proc(path: string) -> bool {
	if !dlife_is_owner_path(path) do return false
	fmt.eprintfln("test refused: %s is the real daemon's; use a scratch socket", path)
	return true
}

@(test)
test_daemon_tests_never_reach_the_real_daemon :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	real := fmt.tprintf("%s/daemon.sock", dlife_owner_data_dir())
	def := diri_default_sock_path(context.temp_allocator)
	testing.expectf(t, !dlife_is_owner_path(def), "test builds default to a scratch socket, got %s", def)
	testing.expect(t, !dlife_is_owner_path(daemon_log_path_for("/tmp/x/d.sock", context.temp_allocator)), "a scratch socket logs next to itself")
	testing.expect(t, dlife_is_owner_path(real), "the real socket is recognised")
	testing.expect(t, !dlife_is_owner_path(fmt.tprintf("%s-other/daemon.sock", dlife_owner_data_dir())), "a sibling folder is not the real one")
	// Each way into a daemon refuses the real socket before touching it.
	testing.expect_value(t, daemon_run(real, ""), 1)
	creal := strings.clone_to_cstring(real, context.temp_allocator)
	testing.expect(t, daemon_spawn(creal, creal, creal) != 0, "spawn refused")
	c: Daemon_Client
	c.sock_path = real
	testing.expect(t, !daemon_client_connect_or_spawn(&c), "the app's connect refused")
	testing.expect(t, !daemon_client_connected(&c))
	delete(c.rx_buf)
}

@(test)
test_daemon_life_marker_and_verdict :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	m, ok := dlife_marker_parse("pid=85265 build=f7e6c9eb started=1796817000 by=cli-upgrade\n")
	testing.expect(t, ok)
	testing.expect_value(t, m.pid, i32(85265))
	testing.expect_value(t, m.build, "f7e6c9eb")
	testing.expect_value(t, m.by, "cli-upgrade")
	_, bad := dlife_marker_parse("garbage")
	testing.expect(t, !bad, "no pid, no marker")

	// The same process after an exec handoff: nothing to report.
	testing.expect_value(t, dlife_previous_verdict(m, 85265, true, false), "")
	// A different, dead pid: it ended without logging an exit.
	v := dlife_previous_verdict(m, 58811, false, false)
	testing.expect(t, strings.contains(v, "pid 85265") && strings.contains(v, "without logging an exit") && strings.contains(v, "by cli-upgrade"), v)
	// The same pid without a handoff is pid reuse: still unexplained.
	testing.expect(t, len(dlife_previous_verdict(m, 85265, false, false)) > 0)
	testing.expect(t, strings.contains(dlife_previous_verdict(m, 58811, false, true), "still running"))
}

@(test)
test_daemon_life_timestamp_format :: proc(t: ^testing.T) {
	buf: [32]u8
	n := diri_log_format_time(1796821506, 7200, &buf[0], i32(len(buf))) // 2026-12-09 13:05:06 UTC
	testing.expect_value(t, string(buf[:n]), "2026-12-09 15:05:06.000")
	n = diri_log_format_time(951782400, 0, &buf[0], i32(len(buf))) // leap day
	testing.expect_value(t, string(buf[:n]), "2000-02-29 00:00:00.000")
	n = diri_log_timestamp(&buf[0], i32(len(buf)))
	testing.expect_value(t, n, i32(23))
}

@(test)
test_daemon_life_start_and_exit_lines :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	dir := fmt.tprintf("%s/dlife-%d", len(tmp) > 0 ? tmp : "/tmp", diri_getpid())
	diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	defer os.remove_all(dir)
	d: Daemon
	d.sock_path = fmt.tprintf("%s/d.sock", dir)
	d.state_path = fmt.tprintf("%s/state.json", dir)
	d.build_id = "b-test"
	marker := dlife_marker_path(&d)
	stale := "pid=999999 build=b-old started=1796817000 by=app\n"
	_ = os.write_entire_file(marker, transmute([]u8)stale)

	dlife_begin(&d)
	data, err := os.read_entire_file_from_path(marker, context.temp_allocator)
	testing.expect(t, err == nil, "marker written")
	m, ok := dlife_marker_parse(string(data))
	testing.expect(t, ok && m.pid == diri_getpid() && m.build == "b-test", string(data))
	dlife_end(&d)
	testing.expect(t, !os.exists(marker), "a logged exit removes the marker")

	// Someone else's marker (a rehomed replacement) survives this daemon's exit.
	other := "pid=1 build=b-new started=1 by=rehome\n"
	_ = os.write_entire_file(marker, transmute([]u8)other)
	dlife_end(&d)
	testing.expect(t, os.exists(marker), "the replacement's marker is kept")
}
