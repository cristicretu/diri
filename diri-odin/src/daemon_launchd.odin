package diri

// The daemon runs outside the app's process coalition, so ending the app can't end it.
//
// macOS puts every process an app spawns in the app's coalition, and setsid / double fork don't
// leave it. When the app is force quit from the Dock, or dies while macOS won't let it keep
// background processes, loginwindow kills the coalition's "subordinates": the daemon, every
// terminal and every agent (Diri 1.0 lost whole fleets this way: PR #693, #742). A launchd job is
// the only way into a coalition of its own without private entitlements.
//
// So the app submits a transient launchd job (a plist bootstrapped from a private directory and
// deleted at once; never restarted, gone at logout, nothing installed). That job is a relay: it
// submits the daemon's job and exits. Jobs a coalition member submitted are unloaded with the
// coalition when macOS denies background running; jobs a launchd job submitted are not (1.0
// #742). Cost: ~60 ms more per daemon start (two `launchctl bootstrap`; 105 ms vs 47 ms measured), no extra process once the
// relay has exited, no file left behind. When launchd refuses (no GUI session, e.g. over ssh) the
// old detached spawn is used.
//
// Finished jobs stay listed by launchd until booted out; each daemon start boots out the finished
// ones for its own socket.

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:time"

DAEMON_JOB_PREFIX :: "dev.diri-odin.daemon."
RELAY_JOB_PREFIX  :: "dev.diri-odin.relay."
LAUNCHCTL         :: "/bin/launchctl"

@(private = "file")
dl_sock_tag :: proc(sock: string) -> string {
	return fmt.tprintf("%08x", hash.fnv32a(transmute([]u8)sock))
}

@(private = "file")
dl_xml :: proc(sb: ^strings.Builder, s: string) {
	for r in s {
		switch r {
		case '&': strings.write_string(sb, "&amp;")
		case '<': strings.write_string(sb, "&lt;")
		case '>': strings.write_string(sb, "&gt;")
		case '"': strings.write_string(sb, "&quot;")
		case: strings.write_rune(sb, r)
		}
	}
}

// Runs a command and waits for it (stdout/stderr discarded). Returns its exit code, -1 if it
// couldn't run.
dl_run :: proc(argv: []string, out: ^[dynamic]u8 = nil) -> int {
	cargv := make([dynamic]cstring, 0, len(argv) + 1, context.temp_allocator)
	for a in argv do append(&cargv, strings.clone_to_cstring(a, context.temp_allocator))
	append(&cargv, nil)
	pid, out_fd, err_fd: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(cargv), "", &pid, &out_fd, &err_fd) != 0 do return -1
	buf: [4096]u8
	code: i32 = -1
	for i := 0; i < 2000; i += 1 { // 10 s at most
		for {
			n := diri_fd_read_nonblock(out_fd, &buf[0], len(buf))
			if n <= 0 do break
			if out != nil do append(out, ..buf[:n])
		}
		for diri_fd_read_nonblock(err_fd, &buf[0], len(buf)) > 0 {}
		if diri_proc_wait_nonblock(pid, &code) != 0 do break
		diri_sleep_ms(5)
	}
	for {
		n := diri_fd_read_nonblock(out_fd, &buf[0], len(buf))
		if n <= 0 do break
		if out != nil do append(out, ..buf[:n])
	}
	diri_fd_close(out_fd)
	diri_fd_close(err_fd)
	return int(code)
}

@(private = "file")
dl_gui_domain :: proc() -> string {
	return fmt.tprintf("gui/%d", posix.getuid())
}

// Bootstraps `program` once as a transient job of the GUI domain, in a coalition of its own.
dl_bootstrap_job :: proc(label: string, program: []string, log: string, dir: string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>`)
	dl_xml(&sb, label)
	strings.write_string(&sb, "</string>\n<key>ProgramArguments</key><array>\n")
	for a in program {
		strings.write_string(&sb, "<string>")
		dl_xml(&sb, a)
		strings.write_string(&sb, "</string>\n")
	}
	strings.write_string(&sb, "</array>\n<key>RunAtLoad</key><true/>\n<key>KeepAlive</key><false/>\n")
	strings.write_string(&sb, "<key>AbandonProcessGroup</key><true/>\n<key>ProcessType</key><string>Interactive</string>\n")
	if len(log) > 0 {
		strings.write_string(&sb, "<key>StandardOutPath</key><string>")
		dl_xml(&sb, log)
		strings.write_string(&sb, "</string>\n<key>StandardErrorPath</key><string>")
		dl_xml(&sb, log)
		strings.write_string(&sb, "</string>\n")
	}
	// A job inherits nothing from its caller: carry this process's environment (the daemon has
	// always run with the app's).
	strings.write_string(&sb, "<key>EnvironmentVariables</key><dict>\n")
	if envs, err := os.environ(context.temp_allocator); err == nil {
		for e in envs {
			eq := strings.index_byte(e, '=')
			if eq <= 0 do continue
			k := e[:eq]
			if strings.has_prefix(k, "XPC_") || strings.has_prefix(k, "__CF") do continue
			strings.write_string(&sb, "<key>")
			dl_xml(&sb, k)
			strings.write_string(&sb, "</key><string>")
			dl_xml(&sb, e[eq + 1:])
			strings.write_string(&sb, "</string>\n")
		}
	}
	strings.write_string(&sb, "</dict>\n</dict></plist>\n")
	plist := fmt.tprintf("%s/%s.plist", dir, label)
	body := strings.to_string(sb)
	if diri_atomic_write_file(strings.clone_to_cstring(plist, context.temp_allocator), raw_data(body), i32(len(body))) != 0 do return false
	code := dl_run({LAUNCHCTL, "bootstrap", dl_gui_domain(), plist})
	diri_unlink_file(strings.clone_to_cstring(plist, context.temp_allocator))
	return code == 0
}

dl_private_dir :: proc(state: string, sock: string) -> string {
	base := len(state) > 0 ? state : sock
	if i := strings.last_index_byte(base, '/'); i > 0 do return base[:i]
	return "/tmp"
}

@(private = "file")
dl_stamp :: proc() -> string {
	return fmt.tprintf("%x%04x", time.now()._nsec / 1_000_000, diri_getpid() & 0xffff)
}

// The app (or a CLI) starts a daemon: through launchd when it can, else detached as before.
// `by` says who asked (app, app-reconnect, cli, cli-upgrade, rehome); the daemon logs it at start.
// 0 = started.
daemon_spawn :: proc(log, sock, state: cstring, by := "app") -> i32 {
	return daemon_spawn_exe("", log, sock, state, by)
}

// daemon_spawn with another binary (`exe`; empty = this one). daemon_life.odin's rehome starts
// the build an upgrade asked for.
daemon_spawn_exe :: proc(exe_in: string, log, sock, state: cstring, by: string) -> i32 {
	when ODIN_TEST {
		if dlife_refuse_owner_path(string(sock)) do return 1 // daemon_life.odin
	}
	exe := exe_in
	if len(exe) == 0 {
		buf: [4096]u8
		if n := diri_exe_path(&buf[0], i32(len(buf))); n > 0 do exe = strings.clone(string(buf[:n]), context.temp_allocator)
	}
	// launchd is macOS only. Elsewhere the attempt wrote this process's whole environment (keys and
	// tokens included) to a plist on disk and ran a launchctl that isn't there, on every daemon start.
	if ODIN_OS == .Darwin && len(exe) > 0 && os.get_env("DIRI_DAEMON_NO_LAUNCHD", context.temp_allocator) != "1" {
		ssock, sstate, slog := string(sock), string(state), string(log)
		tag := dl_sock_tag(ssock)
		stamp := dl_stamp()
		relay := fmt.tprintf("%s%s.%s", RELAY_JOB_PREFIX, tag, stamp)
		job := fmt.tprintf("%s%s.%s", DAEMON_JOB_PREFIX, tag, stamp)
		prog := []string{exe, "--daemon-relay", job, slog, ssock, sstate, by}
		if dl_bootstrap_job(relay, prog, slog, dl_private_dir(sstate, ssock)) do return 0
	}
	cexe: cstring = len(exe_in) > 0 ? strings.clone_to_cstring(exe_in, context.temp_allocator) : nil
	return diri_spawn_detached_daemon(cexe, log, sock, state, strings.clone_to_cstring(by, context.temp_allocator))
}

// `--daemon-relay <job> <log> <sock> <state> [<by>]`: runs as the relay job, submits the daemon's
// job and exits. If launchd refuses, serves as the daemon itself (still outside the app's coalition).
daemon_relay_main :: proc(args: []string) -> int {
	if len(args) < 4 do return 2
	job, log, sock, state := args[0], args[1], args[2], args[3]
	by := len(args) > 4 ? args[4] : ""
	buf: [4096]u8
	n := diri_exe_path(&buf[0], i32(len(buf)))
	if n <= 0 do return 1
	exe := string(buf[:n])
	prog := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&prog, exe, "--daemon", "--sock", sock)
	if len(state) > 0 do append(&prog, "--state", state)
	if len(by) > 0 do append(&prog, "--started-by", by)
	if dl_bootstrap_job(job, prog[:], log, dl_private_dir(state, sock)) do return 0
	dlog_as("diri relay", "launchd refused %s; serving directly", job) // daemon_life.odin
	argv := make([dynamic]cstring, 0, 10, context.temp_allocator)
	for a in prog do append(&argv, strings.clone_to_cstring(a, context.temp_allocator))
	append(&argv, nil)
	diri_exec_argv(argv[0], raw_data(argv))
	return 1
}

// Daemon start: boots out this socket's finished relay and daemon jobs (launchd keeps them
// listed after they exit). Never touches a running job or another socket's.
daemon_launchd_sweep :: proc(sock: string) {
	if os.get_env("XPC_SERVICE_NAME", context.temp_allocator) == "" do return // not started by launchd
	tag := dl_sock_tag(sock)
	out := make([dynamic]u8, 0, 16384, context.temp_allocator)
	if dl_run({LAUNCHCTL, "list"}, &out) != 0 do return
	for line in strings.split_lines(string(out[:]), context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) != 3 || f[0] != "-" do continue // running (has a pid) or not a job line
		label := f[2]
		if !(strings.has_prefix(label, fmt.tprintf("%s%s.", DAEMON_JOB_PREFIX, tag)) || strings.has_prefix(label, fmt.tprintf("%s%s.", RELAY_JOB_PREFIX, tag))) do continue
		_ = dl_run({LAUNCHCTL, "bootout", fmt.tprintf("%s/%s", dl_gui_domain(), label)})
	}
}

// Command line: starts a daemon the way the app does and waits for its socket. For tests.
daemon_spawn_cli :: proc(sock, state, log: string) -> int {
	csock := strings.clone_to_cstring(sock, context.temp_allocator)
	if daemon_spawn(strings.clone_to_cstring(log, context.temp_allocator), csock, strings.clone_to_cstring(state, context.temp_allocator), "cli") != 0 do return 1
	for _ in 0 ..< 250 {
		if fd := diri_uds_connect(csock); fd >= 0 {
			diri_fd_close(fd)
			return 0
		}
		diri_sleep_ms(20)
	}
	return 1
}
