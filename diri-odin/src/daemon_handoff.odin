package diri

// Daemon upgrade without stopping agents.
//
// Agents are the daemon's children and stream into pipes it holds. Stopping the daemon closes
// those pipes, so the next write kills the agent with SIGPIPE. Instead the daemon replaces its own
// program in place: it writes the in-flight run table to a handoff file, clears FD_CLOEXEC on the
// listen socket, client sockets and agent pipes, and execve()s the new build with
// `--daemon --resume-handoff <file>`. The pid does not change, so the agents stay its children
// (waitpid keeps working), the pipes stay open, and connected apps keep the same socket. No extra
// process exists at any point.
//
// Fail safe:
// - The target build is probed first (`<exe> --handoff-caps`). A build that cannot take over
//   (missing, not executable, too old to know the flag) is refused and nothing changes.
// - The handoff file is read back before exec. If exec itself fails, CLOEXEC is restored, the file
//   is removed and the old daemon carries on.
// - The core keys (listen_fd, clients[].fd, jobs[].pid/stdout_fd/stderr_fd/stdin_fd,
//   title_jobs[].pid/stdout_fd/stderr_fd, reap_pids) never change meaning. A daemon that finds a
//   newer `handoff` version adopts those fds and pids, drains the pipes to EOF and reaps the
//   children, but does not interpret their output. It never kills them.
//
// Terminal tabs are not involved: their PTYs belong to the app process, not the daemon.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sysport/posix"
import "core:testing"

when NATIVE_PLATFORM {
	foreign import handoff_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign handoff_lib {
		diri_build_uuid       :: proc(out: [^]u8, cap: i32) -> i32 ---
		diri_fd_set_cloexec   :: proc(fd: i32, on: i32) -> i32 ---
		diri_fd_valid         :: proc(fd: i32) -> i32 ---
		diri_path_executable  :: proc(path: cstring) -> i32 ---
		diri_exec_argv        :: proc(path: cstring, argv: [^]cstring) -> i32 ---
		diri_getpid           :: proc() -> i32 ---
		diri_pid_alive        :: proc(pid: i32) -> i32 ---
	}
}

HANDOFF_VERSION :: 1

// Set by build.sh (git sha). Also makes two otherwise identical builds link to different UUIDs.
DIRI_BUILD_TAG :: #config(DIRI_BUILD_TAG, "")

g_daemon_resume_handoff: string // main.odin: --resume-handoff <file>
g_handoff_exec_override: string // tests: exec this path instead of the probed one

// ── Identity ─────────────────────────────────────────────────────────────────

daemon_build_id :: proc(allocator := context.temp_allocator) -> string {
	buf: [40]u8
	n := diri_build_uuid(raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return strings.clone(DIRI_BUILD_TAG, allocator)
	return strings.clone(string(buf[:n]), allocator)
}

daemon_self_exe :: proc(allocator := context.temp_allocator) -> string {
	buf: [4096]u8
	n := diri_exe_path(raw_data(buf[:]), i32(len(buf)))
	return strings.clone(string(buf[:max(n, 0)]), allocator)
}

// `--handoff-caps`: one line the old daemon reads before it execs us.
daemon_handoff_print_caps :: proc() {
	fmt.printfln("diri-handoff %d %s %s", HANDOFF_VERSION, daemon_build_id(), DIRI_BUILD_TAG)
}

daemon_handoff_init :: proc(d: ^Daemon) {
	d.exe_path = daemon_self_exe(context.allocator)
	d.build_id = daemon_build_id(context.allocator)
}

// ── Hex for buffered bytes ───────────────────────────────────────────────────

@(private = "file")
hx_write :: proc(sb: ^strings.Builder, b: []u8) {
	H := "0123456789abcdef"
	strings.write_byte(sb, '"')
	for c in b {
		strings.write_byte(sb, H[c >> 4])
		strings.write_byte(sb, H[c & 15])
	}
	strings.write_byte(sb, '"')
}

@(private = "file")
hx_read :: proc(s: string, out: ^[dynamic]u8) {
	nib :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i := 0; i + 1 < len(s); i += 2 {
		hi, ok1 := nib(s[i])
		lo, ok2 := nib(s[i + 1])
		if !ok1 || !ok2 do return
		append(out, hi << 4 | lo)
	}
}

// ── Writing the handoff ──────────────────────────────────────────────────────

daemon_handoff_write_json :: proc(d: ^Daemon, sb: ^strings.Builder) {
	fmt.sbprintf(sb, `{{"handoff":%d,"from_pid":%d,"from_build":`, HANDOFF_VERSION, diri_getpid())
	json_write_str(sb, d.build_id)
	fmt.sbprintf(sb, `,"listen_fd":%d,"next_seq":%d,"clients":[`, d.listen_fd, d.next_seq)
	nc := 0
	for &c in d.clients {
		if c.out_dead do continue
		if nc > 0 do strings.write_byte(sb, ',')
		nc += 1
		fmt.sbprintf(sb, `{{"fd":%d,"rx":`, c.fd)
		hx_write(sb, c.rx_buf[:])
		strings.write_string(sb, `,"tx":`)
		hx_write(sb, c.tx[c.tx_pos:])
		if c.is_app do strings.write_string(sb, `,"app":true`)
		if c.tail do strings.write_string(sb, `,"tail":true`)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `],"jobs":[`)
	for &j, i in d.jobs {
		if i > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, `{{"pid":%d,"stdout_fd":%d,"stderr_fd":%d,"stdin_fd":%d,"thread_id":`, j.pid, j.stdout_fd, j.stderr_fd, j.stdin_fd)
		json_write_str(sb, j.thread_id)
		strings.write_string(sb, `,"provider":`)
		json_write_str(sb, provider_name(j.provider))
		strings.write_string(sb, `,"model_id":`)
		json_write_str(sb, j.model_id)
		fmt.sbprintf(sb, `,"msg_idx":%d,"started_at":%d,"duration_ms":%d,"turn_text_start":%d`, j.msg_idx, j.started_at, j.duration_ms, j.turn_text_start)
		fmt.sbprintf(sb, `,"got_text_delta":%v,"need_para_break":%v,"had_tool_steps":%v`, j.got_text_delta, j.need_para_break, j.had_tool_steps)
		fmt.sbprintf(sb, `,"stopped_by_user":%v,"exited":%v,"exit_code":%d,"drain_only":%v`, j.stopped_by_user, j.exited, j.exit_code, j.drain_only)
		if j.term_at_ms != 0 do fmt.sbprintf(sb, `,"term_at":%d`, j.term_at_ms) // SIGKILL pending (daemon_job_term)
		strings.write_string(sb, `,"out":`)
		hx_write(sb, j.out_buf[:])
		strings.write_string(sb, `,"err":`)
		hx_write(sb, j.err_buf[:])
		strings.write_string(sb, `,"tool_steps":[`)
		for k in 0 ..< j.tool_step_count {
			ref := &j.tool_steps[k]
			if k > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			json_write_str(sb, string(ref.id_buf[:ref.id_len]))
			fmt.sbprintf(sb, `,"idx":%d}`, ref.step_idx)
		}
		strings.write_byte(sb, ']')
		// Claude echoes the raw question JSON back in its answer; state.json does not keep it.
		strings.write_string(sb, `,"ask_raw":`)
		raw := ""
		if tidx := store_find_thread(&d.state, j.thread_id); tidx >= 0 do raw = d.state.threads[tidx].pending_ask.questions_raw
		json_write_str(sb, raw)
		acp_handoff_write(sb, &j) // acp_driver.odin
		codex_server_handoff_write(sb, &j) // codex_server.odin
		pi_handoff_write(sb, &j) // pi_driver.odin
		live_handoff_write(sb, &j) // live_turns.odin
		strings.write_string(sb, `,"account":`) // what it runs on; `account_moved`: its login is in another place since
		json_write_str(sb, limit_job_account(&j.limit))
		if limit_job_moved(&j.limit, j.provider) do strings.write_string(sb, `,"account_moved":true`)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `],"title_jobs":[`)
	for &tj, i in d.title_jobs {
		if i > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, `{{"pid":%d,"stdout_fd":%d,"stderr_fd":%d,"exited":%v,"exit_code":%d,"thread_id":`, tj.pid, tj.stdout_fd, tj.stderr_fd, tj.exited, tj.exit_code)
		json_write_str(sb, tj.thread_id)
		strings.write_string(sb, `,"out":`)
		hx_write(sb, tj.out_buf[:])
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `],"reap_pids":[`)
	n := 0
	for p in d.reap_pids {
		if n > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, "%d", p)
		n += 1
	}
	// Event trigger commands lose their pipes on exec (CLOEXEC); still reap them.
	for _, &cs in d.events.cmd_states {
		if cs.running && cs.pid > 0 {
			if n > 0 do strings.write_byte(sb, ',')
			fmt.sbprintf(sb, "%d", cs.pid)
			n += 1
		}
	}
	for p in phone_new_halt() { // phone_new_project.odin: a clone for the phone ends here
		if n > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, "%d", p)
		n += 1
	}
	strings.write_byte(sb, ']')
	if len(d.reap_hard) > 0 { // replaced agents still owed a SIGKILL
		strings.write_string(sb, `,"reap_hard":[`)
		for r, i in d.reap_hard {
			if i > 0 do strings.write_byte(sb, ',')
			fmt.sbprintf(sb, "[%d,%d]", r.pid, r.at_ms)
		}
		strings.write_byte(sb, ']')
	}
	handoff_write_closed(d, sb)
	bg_compact_handoff_write(d, sb) // bg_compaction.odin
	dterm_handoff_write(sb, &g_dterm_handoff_fds) // dterm_daemon.odin: terminal masters + saved screens
	phone_handoff_write(sb) // phone_net.odin
	strings.write_byte(sb, '}')
}

// Closed sessions (the ⌘⇧T undo list) live only in daemon memory: carry them over too.
@(private = "file")
handoff_write_closed :: proc(d: ^Daemon, sb: ^strings.Builder) {
	if len(d.closed_undo) == 0 do return
	tmp: Store_State
	tmp.threads = make([dynamic]Store_Thread, 0, len(d.closed_undo), context.temp_allocator)
	for u in d.closed_undo do append(&tmp.threads, u.thread) // shallow: written, never destroyed
	strings.write_string(sb, `,"closed":`)
	store_state_write_json(sb, &tmp, false)
	strings.write_string(sb, `,"closed_idx":[`)
	for u, i in d.closed_undo {
		if i > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, "%d", u.orig_idx)
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
handoff_adopt_closed :: proc(d: ^Daemon, root: json.Object) {
	co, ok := root["closed"].(json.Object)
	if !ok do return
	tmp: Store_State
	store_state_init(&tmp)
	defer store_state_destroy(&tmp)
	if !store_state_parse_obj(co, &tmp) do return
	idx, _ := root["closed_idx"].(json.Array)
	for &th, i in tmp.threads {
		oi := 0
		if i < len(idx) {
			if v, is_n := idx[i].(json.Integer); is_n do oi = int(v)
			if v, is_f := idx[i].(json.Float); is_f do oi = int(v)
		}
		append(&d.closed_undo, Closed_Thread_Entry{orig_idx = oi, thread = th})
		th = {} // moved
	}
}

@(private = "file")
handoff_fds :: proc(d: ^Daemon, out: ^[dynamic]i32) {
	if d.listen_fd >= 0 do append(out, d.listen_fd)
	for &c in d.clients do if c.fd >= 0 do append(out, c.fd)
	for &j in d.jobs {
		if j.stdout_fd >= 0 do append(out, j.stdout_fd)
		if j.stderr_fd >= 0 do append(out, j.stderr_fd)
		if j.stdin_fd > 0 do append(out, j.stdin_fd)
	}
	for &tj in d.title_jobs {
		if tj.stdout_fd >= 0 do append(out, tj.stdout_fd)
		if tj.stderr_fd >= 0 do append(out, tj.stderr_fd)
	}
	bg_compact_handoff_fds(d, out) // bg_compaction.odin
}

// Runs `<exe> --handoff-caps` and returns the handoff version and build it reports.
daemon_handoff_probe :: proc(exe: string) -> (version: int, build: string, ok: bool) {
	cexe := strings.clone_to_cstring(exe, context.temp_allocator)
	if diri_path_executable(cexe) == 0 do return 0, "", false
	// Never run a binary that doesn't know the flag: an older Diri would open its window instead.
	if bin, rerr := os.read_entire_file_from_path(exe, context.temp_allocator); rerr != nil || !strings.contains(string(bin), "diri-handoff %d") {
		return 0, "", false
	}
	argv := []cstring{cexe, "--handoff-caps", nil}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	if diri_proc_spawn_argv(raw_data(argv), "", &pid, &out_fd, &err_fd) != 0 do return 0, "", false
	defer {
		if out_fd >= 0 do diri_fd_close(out_fd)
		if err_fd >= 0 do diri_fd_close(err_fd)
	}
	buf := make([dynamic]u8, 0, 128, context.temp_allocator)
	tmp: [256]u8
	exited := false
	ec: i32 = 0
	for _ in 0 ..< 500 { // 5 s
		for out_fd >= 0 {
			n := diri_fd_read_nonblock(out_fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				if len(buf) < 512 do append(&buf, ..tmp[:n])
			} else if n < 0 {
				diri_fd_close(out_fd)
				out_fd = -1
			} else {
				break
			}
		}
		if !exited && diri_proc_wait_nonblock(pid, &ec) != 0 do exited = true
		if exited && out_fd < 0 do break
		diri_sleep_ms(10)
	}
	if !exited {
		diri_proc_kill_group(pid)
		for _ in 0 ..< 50 {
			if diri_proc_wait_nonblock(pid, &ec) != 0 do break
			diri_sleep_ms(10)
		}
		return 0, "", false
	}
	if ec != 0 do return 0, "", false
	line := strings.trim_space(string(buf[:]))
	if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
	parts := strings.fields(line, context.temp_allocator)
	if len(parts) < 3 || parts[0] != "diri-handoff" do return 0, "", false
	v, vok := strconv.parse_int(parts[1])
	if !vok || v < 1 do return 0, "", false
	return v, parts[2], true
}

// Replaces the daemon with `exe`, keeping every agent. Only returns when nothing changed:
// `err` says why. `noop` is true when `exe` is this very build and `force` is off.
daemon_handoff_exec :: proc(d: ^Daemon, exe: string, force := false) -> (err: string, noop: bool) {
	ver, build, ok := daemon_handoff_probe(exe)
	if !ok do return fmt.tprintf("%s can't take over running agents (missing, not executable, or too old)", exe), false
	if build == d.build_id && !force do return "", true
	events_outbound_drain(d) // its threads end with this process
	if save_kept_any() && !save_kept_retry(now = true) && save_kept_holds() do return "some changes aren't saved yet (is the disk full?)", false
	if dlife_rehome(d, exe, build) do return "", false // daemon_life.odin: nothing runs, so restart in a launchd job of its own
	// Windows has no exec: the daemon can't become the new build with agents and terminals still
	// attached, and trying parks the terminals only to undo it. It restarts on the new build once
	// nothing runs (dlife_rehome, above) and keeps serving until then.
	when ODIN_OS == .Windows do return "agents or terminals are running; the new build takes over once they finish", false
	_ = ver // an older target drains what it can't read; see the header comment

	// Parse every complete line now so the new daemon starts from a line boundary.
	for &j in d.jobs do daemon_drain_job_pipes(d, &j)
	turn_resume_mark_all_update(d) // turn_resume.odin: planned update restart
	daemon_save_state(d, now = true)
	if save_kept_holds() {
		turn_resume_unmark_update(d)
		return "the sessions couldn't be saved (is the disk full?)", false
	}
	tr_flush(d, true) // what the next daemon reads about turns that were cut off
	_ = daemon_greet_tick(d, all = true) // the next daemon takes every connection for greeted
	side_daemon_end(d) // side_chat_daemon.odin: asked again from the app
	suggest_claude_cancel(d) // suggest_claude.odin
	prewarm_clear(d) // daemon_prewarm.odin: kill standby & hand PID via reap_pids to new daemon
	daemon_out_drain_before_exec(d) // daemon_out.odin; leftovers travel as "tx"
	dterm_handoff_park() // dterm_daemon.odin: the terminal thread saves and stops (unparked if exec fails)

	base := len(d.state_path) > 0 ? d.state_path : d.sock_path
	path := fmt.tprintf("%s.handoff-%d.json", base, diri_getpid())
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	daemon_handoff_write_json(d, &sb)
	bytes := transmute([]u8)strings.to_string(sb)
	if diri_atomic_write_file(cpath, raw_data(bytes), i32(len(bytes))) != 0 {
		dterm_handoff_unpark()
		return "couldn't write the handoff file", false
	}
	if back, rerr := os.read_entire_file_from_path(path, context.temp_allocator); rerr != nil || string(back) != string(bytes) {
		diri_unlink_file(cpath)
		dterm_handoff_unpark()
		return "handoff file didn't read back", false
	}

	fds := make([dynamic]i32, 0, 16, context.temp_allocator)
	handoff_fds(d, &fds)
	append(&fds, ..g_dterm_handoff_fds[:]) // parked by daemon_handoff_write_json
	for fd in fds do diri_fd_set_cloexec(fd, 0)

	target := len(g_handoff_exec_override) > 0 ? g_handoff_exec_override : exe
	argv := make([dynamic]cstring, 0, 10, context.temp_allocator)
	append(&argv, strings.clone_to_cstring(target, context.temp_allocator))
	append(&argv, "--daemon")
	append(&argv, "--sock")
	append(&argv, strings.clone_to_cstring(d.sock_path, context.temp_allocator))
	if len(d.state_path) > 0 {
		append(&argv, "--state")
		append(&argv, strings.clone_to_cstring(d.state_path, context.temp_allocator))
	}
	append(&argv, "--resume-handoff")
	append(&argv, cpath)
	append(&argv, nil)
	dlog("exit: handing %d agents to %s", len(d.jobs), target) // daemon_life.odin
	errno := diri_exec_argv(argv[0], raw_data(argv))

	// Still here: exec failed. Undo and keep serving.
	turn_resume_unmark_update(d)
	for fd in fds do diri_fd_set_cloexec(fd, 1)
	dterm_handoff_unpark()
	diri_unlink_file(cpath)
	return fmt.tprintf("couldn't start %s (errno %d)", target, errno), false
}

// ── Resuming from a handoff (new daemon) ─────────────────────────────────────

@(private = "file")
handoff_adopt_fd :: proc(fd: int) -> i32 {
	if fd < 0 || fd > 1 << 20 do return -1
	f := i32(fd)
	if diri_fd_valid(f) == 0 do return -1
	diri_fd_set_cloexec(f, 1)
	return f
}

// Adopts the run table in `data`. Returns how many agents were adopted.
daemon_handoff_adopt :: proc(d: ^Daemon, data: []u8) -> int {
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None {
		dlog("handoff file unreadable (%v)", perr)
		return 0
	}
	root, is_obj := val.(json.Object)
	if !is_obj do return 0
	version := json_obj_int(root, "handoff", 0)
	known := version >= 1 && version <= HANDOFF_VERSION

	if fd := handoff_adopt_fd(json_obj_int(root, "listen_fd", -1)); fd >= 0 do d.listen_fd = fd
	dterm_handoff_adopt(root, handoff_adopt_fd) // dterm_daemon.odin: terminals keep running
	phone_handoff_adopt(root) // phone_net.odin
	if known do d.next_seq = i64(json_obj_int(root, "next_seq", 0))

	if cv, ok := root["clients"].(json.Array); ok {
		for v in cv {
			o := v.(json.Object) or_continue
			fd := handoff_adopt_fd(json_obj_int(o, "fd", -1))
			if fd < 0 do continue
			c := Daemon_Client_Conn{fd = fd, tx = daemon_out_queue(), is_app = json_obj_bool(o, "app", false), tail = json_obj_bool(o, "tail", false)}
			if known {
				hx_read(json_obj_str(o, "rx", ""), &c.rx_buf)
				hx_read(json_obj_str(o, "tx", ""), &c.tx)
			}
			append(&d.clients, c)
		}
	}

	adopted := 0
	if jv, ok := root["jobs"].(json.Array); ok {
		for v in jv {
			o := v.(json.Object) or_continue
			pid := i32(json_obj_int(o, "pid", 0))
			if pid <= 0 do continue
			j := Daemon_Job{
				pid       = pid,
				stdout_fd = handoff_adopt_fd(json_obj_int(o, "stdout_fd", -1)),
				stderr_fd = handoff_adopt_fd(json_obj_int(o, "stderr_fd", -1)),
				stdin_fd  = handoff_adopt_fd(json_obj_int(o, "stdin_fd", -1)),
				thread_id = strings.clone(json_obj_str(o, "thread_id", "")),
				model_id  = strings.clone(json_obj_str(o, "model_id", "")),
				msg_idx   = -1,
			}
			if j.stdin_fd == 0 do j.stdin_fd = -1
			if known do j.term_at_ms = i64(json_obj_int(o, "term_at", 0)) // the awake clock is the machine's: same after exec
			prov, prov_ok := provider_from_name(json_obj_str(o, "provider", ""))
			tidx := store_find_thread(&d.state, j.thread_id)
			if known && prov_ok && tidx < 0 && len(j.thread_id) > 0 && !json_obj_bool(o, "drain_only", false) {
				// Its record didn't reach the state file: keep the reply in a new record instead
				// of reading it into nothing.
				tidx = handoff_recover_thread(d, j.thread_id, j.model_id)
				o["msg_idx"] = json.Integer(0)
				o["turn_text_start"] = json.Integer(0)
			}
			if !known || !prov_ok || tidx < 0 || json_obj_bool(o, "drain_only", false) {
				// Unknown layout: keep the child alive, read its pipes to EOF, reap it.
				j.drain_only = true
				if tidx >= 0 do d.state.threads[tidx].running = true
			} else {
				j.provider = prov
				acp_handoff_read(o, &j) // acp_driver.odin
				codex_server_handoff_read(o, &j) // codex_server.odin
				pi_handoff_read(o, &j) // pi_driver.odin
				live_handoff_read(o, &j) // live_turns.odin
				limit_job_set_account(&j.limit, json_obj_str(o, "account", ""), prov)
				if json_obj_bool(o, "account_moved", false) do j.limit.swaps, j.limit.shared = -1, true
				j.msg_idx = json_obj_int(o, "msg_idx", -1)
				j.started_at = i64(json_obj_int(o, "started_at", 0))
				j.duration_ms = i64(json_obj_int(o, "duration_ms", 0))
				j.turn_text_start = json_obj_int(o, "turn_text_start", 0)
				j.got_text_delta = json_obj_bool(o, "got_text_delta", false)
				j.need_para_break = json_obj_bool(o, "need_para_break", false)
				j.had_tool_steps = json_obj_bool(o, "had_tool_steps", false)
				j.stopped_by_user = json_obj_bool(o, "stopped_by_user", false)
				j.exited = json_obj_bool(o, "exited", false)
				j.exit_code = i32(json_obj_int(o, "exit_code", 0))
				hx_read(json_obj_str(o, "out", ""), &j.out_buf)
				hx_read(json_obj_str(o, "err", ""), &j.err_buf)
				if tv, has_t := o["tool_steps"].(json.Array); has_t {
					for sv in tv {
						so := sv.(json.Object) or_continue
						if j.tool_step_count >= len(j.tool_steps) do break
						id := json_obj_str(so, "id", "")
						ref := &j.tool_steps[j.tool_step_count]
						n := min(len(id), len(ref.id_buf))
						copy(ref.id_buf[:n], id[:n])
						ref.id_len = n
						ref.step_idx = json_obj_int(so, "idx", -1)
						j.tool_step_count += 1
					}
				}
				th := &d.state.threads[tidx]
				th.running = true
				if raw := json_obj_str(o, "ask_raw", ""); len(raw) > 0 && pending_ask_active(&th.pending_ask) {
					delete(th.pending_ask.questions_raw)
					th.pending_ask.questions_raw = strings.clone(raw)
				}
			}
			append(&d.jobs, j)
			adopted += 1
		}
	}

	if tv, ok := root["title_jobs"].(json.Array); ok {
		for v in tv {
			o := v.(json.Object) or_continue
			pid := i32(json_obj_int(o, "pid", 0))
			if pid <= 0 do continue
			tj := Daemon_Title_Job{
				pid       = pid,
				stdout_fd = handoff_adopt_fd(json_obj_int(o, "stdout_fd", -1)),
				stderr_fd = handoff_adopt_fd(json_obj_int(o, "stderr_fd", -1)),
				thread_id = strings.clone(json_obj_str(o, "thread_id", "")),
			}
			if known {
				tj.exited = json_obj_bool(o, "exited", false)
				tj.exit_code = i32(json_obj_int(o, "exit_code", 0))
				hx_read(json_obj_str(o, "out", ""), &tj.out_buf)
			} else {
				// Can't trust the buffered title; a failed exit code makes the poller drop it.
				tj.exit_code = 1
			}
			append(&d.title_jobs, tj)
		}
	}

	if known do handoff_adopt_closed(d, root)
	bg_compact_handoff_adopt(d, root, known, handoff_adopt_fd) // bg_compaction.odin
	if rv, ok := root["reap_pids"].(json.Array); ok {
		for v in rv {
			if p, is_n := v.(json.Integer); is_n && p > 0 do append(&d.reap_pids, i32(p))
			if p, is_f := v.(json.Float); is_f && p > 0 do append(&d.reap_pids, i32(p))
		}
	}
	if hv, ok := root["reap_hard"].(json.Array); ok && known {
		for v in hv {
			a := v.(json.Array) or_continue
			if len(a) != 2 do continue
			num :: proc(v: json.Value) -> (i64, bool) {
				#partial switch n in v {
				case json.Integer: return i64(n), true
				case json.Float: return i64(n), true
				}
				return 0, false
			}
			pid, pok := num(a[0])
			at, aok := num(a[1])
			if pok && aok && pid > 0 do append(&d.reap_hard, Reap_Due{i32(pid), at})
		}
	}
	return adopted
}

// Daemon boot, after state.json is loaded: adopt a handoff if there is one, then make `running`
// mean "has a live agent" (state.json keeps it true while a turn runs, which a crash can leave
// stale).
daemon_handoff_resume :: proc(d: ^Daemon) {
	daemon_handoff_init(d)
	adopted := 0
	if len(g_daemon_resume_handoff) > 0 {
		path := g_daemon_resume_handoff
		if data, rerr := os.read_entire_file_from_path(path, context.temp_allocator); rerr == nil {
			adopted = daemon_handoff_adopt(d, data)
		} else {
			dlog("handoff file %s unreadable", path)
		}
		diri_unlink_file(strings.clone_to_cstring(path, context.temp_allocator))
	}
	daemon_handoff_sweep_files(d)
	for &th in d.state.threads {
		ji := daemon_find_job(d, th.id)
		th.running = ji >= 0 && live_main_busy(&d.jobs[ji]) // live_turns.odin: not while only its background work runs
	}
	if len(g_daemon_resume_handoff) > 0 {
		dlog("resumed %d agents and %d connections (build %s)", adopted, len(d.clients), d.build_id)
		daemon_save_state(d)
		ev: string
		eev := daemon_build_events_state_event(d, "events_state", context.temp_allocator)
		up := fmt.tprintf(`{{"ev":"daemon_upgraded","pid":%d,"build":"%s","agents":%d}`, diri_getpid(), d.build_id, adopted)
		for &c in d.clients {
			// One that takes newest messages first asks for them when it hears "daemon_upgraded"
			// (client.odin). Every message of every chat, sent before that, only made it wait.
			if !c.tail {
				if len(ev) == 0 do ev = daemon_build_state_event(d, context.temp_allocator)
				daemon_send_line(c.fd, ev)
			}
			daemon_send_line(c.fd, eev)
			daemon_send_line(c.fd, up)
		}
	}
}

// Handoff files an exec never read: the Mac restarted, or memory pressure ended the new image,
// mid-update. state.json was saved before each was written, so they only hold a run table whose
// processes are gone, often tens of MB each. Runs with daemon_run's lock held: no other daemon
// is writing one.
daemon_handoff_sweep_files :: proc(d: ^Daemon) {
	base := len(d.state_path) > 0 ? d.state_path : d.sock_path
	slash := strings.last_index_byte(base, '/')
	if slash <= 0 do return
	dir, prefix := base[:slash], fmt.tprintf("%s.handoff-", base[slash + 1:])
	fis, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return
	for fi in fis {
		if !strings.has_prefix(fi.name, prefix) || !strings.has_suffix(fi.name, ".json") do continue
		full := fmt.tprintf("%s/%s", dir, fi.name)
		if full == g_daemon_resume_handoff do continue
		diri_unlink_file(strings.clone_to_cstring(full, context.temp_allocator))
		dlog("removed %s, left by an update that didn't finish", fi.name)
	}
}

// ── Socket ops ───────────────────────────────────────────────────────────────

daemon_status_json :: proc(d: ^Daemon, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"ev":"daemon_status","pid":%d,"handoff":%d,"build":`, diri_getpid(), HANDOFF_VERSION)
	json_write_str(&sb, d.build_id)
	strings.write_string(&sb, `,"exe":`)
	json_write_str(&sb, d.exe_path)
	fmt.sbprintf(&sb, `,"now":%d,"agents":[`, diri_now_unix())
	n := 0
	for &j in d.jobs {
		if j.exited do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		title := ""
		if tidx := store_find_thread(&d.state, j.thread_id); tidx >= 0 do title = d.state.threads[tidx].title
		strings.write_string(&sb, `{"thread_id":`)
		json_write_str(&sb, j.thread_id)
		strings.write_string(&sb, `,"title":`)
		json_write_str(&sb, title)
		strings.write_string(&sb, `,"provider":`)
		json_write_str(&sb, j.drain_only ? "unknown" : provider_name(j.provider))
		fmt.sbprintf(&sb, `,"pid":%d,"started_at":%d`, j.pid, j.started_at)
		if pe := proc_res_find(d.proc_res.entries[:], j.thread_id); pe != nil {
			fmt.sbprintf(&sb, `,"rss_bytes":%d,"cpu_pct":%.1f,"proc_count":%d,"runaway":%v`, pe.rss_bytes, pe.cpu_pct, pe.proc_count, pe.runaway)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// daemon.odin routes "hello", "daemon_status", "daemon_upgrade" and "shutdown" here.
// Returns true when the op was handled.
daemon_handoff_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> bool {
	switch op {
	case "daemon_status":
		daemon_send_line(client_fd, daemon_status_json(d))
	case "daemon_upgrade":
		exe := json_obj_str(obj, "exe", "")
		if len(exe) == 0 do exe = d.exe_path
		err, noop := daemon_handoff_exec(d, exe, json_obj_bool(obj, "force", false))
		if g_dlife_rehomed {
			daemon_send_line(client_fd, dlife_rehomed_event()) // daemon_life.odin
			return true
		}
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"ev":"daemon_upgrade","ok":%v,"noop":%v,"error":`, len(err) == 0, noop)
		json_write_str(&sb, err)
		strings.write_byte(&sb, '}')
		daemon_send_line(client_fd, strings.to_string(sb))
	case "ping": // daemon_watchdog.odin: the app checks this loop still runs
		daemon_send_line(client_fd, daemon_pong_line())
	case "hello":
		// A newer app installed at the same path as this daemon's binary: that file is now the
		// newer build, so switch to it. Apps run from elsewhere (dev builds) never trigger this.
		build := json_obj_str(obj, "build", "")
		exe := json_obj_str(obj, "exe", "")
		if ci := daemon_client_index(d, client_fd); ci >= 0 do d.clients[ci].is_app = true
		mcpx_asks_send(client_fd) // mcpx_ask.odin: questions waiting for the person
		mcpx_elicit_daemon_sync_apps(d)
		mcpx_elicit_send(client_fd) // mcpx_elicit.odin: pending MCP form elicitations
		if len(build) > 0 && build != d.build_id && len(exe) > 0 && (exe == d.exe_path || daemon_newer_install(exe, d.exe_path)) {
			if err, _ := daemon_handoff_exec(d, exe); len(err) > 0 {
				dlog("automatic upgrade failed: %s", err)
			}
		}
	case "shutdown":
		running := dterm_running_count() // terminals end with the daemon too (dterm_daemon.odin)
		for &j in d.jobs do if !j.exited do running += 1
		if running > 0 && !json_obj_bool(obj, "force", false) {
			daemon_send_line(client_fd, fmt.tprintf(`{{"ev":"shutdown","ok":false,"running":%d}`, running))
			return true
		}
		if save_kept_any() && !save_kept_retry(now = true) && !json_obj_bool(obj, "force", false) && save_kept_holds() {
			daemon_send_line(client_fd, `{"ev":"shutdown","ok":false,"running":0,"unsaved":true}`)
			return true
		}
		for &j in d.jobs {
			j.stopped_by_user = true
			diri_proc_kill_group(j.pid)
		}
		prewarm_clear(d) // daemon_prewarm.odin: tear down standby immediately on shutdown
		bg_compact_cancel(d) // bg_compaction.odin: never leave compaction forks running on shutdown
		daemon_save_state(d, now = true)
		if save_kept_any() do _ = save_kept_retry(now = true)
		d.quit_requested = true
		g_dlife_exit_reason = running > 0 ? fmt.aprintf("stopped from the command line, ending %d running", running) : "stopped from the command line"
		daemon_send_line(client_fd, `{"ev":"shutdown","ok":true}`)
	case:
		return false
	}
	return true
}

// ── App side ─────────────────────────────────────────────────────────────────

// Tells the daemon which build is connecting (see "hello" above).
daemon_client_send_hello :: proc(c: ^Daemon_Client) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"hello","build":`)
	json_write_str(&sb, daemon_build_id())
	strings.write_string(&sb, `,"exe":`)
	json_write_str(&sb, daemon_self_exe())
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

// Nothing on disk can be running when no daemon answers (crash, reboot).
store_state_clear_running :: proc(s: ^Store_State) {
	for &th in s.threads do th.running = false
}

// ── Command line: --daemon-status / --daemon-stop / --daemon-upgrade ────────

Cli_Conn :: struct {
	fd:  i32,
	buf: [dynamic]u8,
	seen: int, // of buf (rx_line_end)
}

cli_connect :: proc(sock: string) -> (Cli_Conn, bool) {
	when ODIN_TEST {
		if dlife_refuse_owner_path(sock) do return {fd = -1}, false // daemon_life.odin
	}
	fd := diri_uds_connect(strings.clone_to_cstring(sock, context.temp_allocator))
	if fd < 0 do return {fd = -1}, false
	c := Cli_Conn{fd = fd, buf = make([dynamic]u8, 0, 4096, context.temp_allocator)}
	_ = cli_send(&c, GREET_QUIET_LINE) // only the answers: not every chat first (daemon_greet.odin)
	return c, true
}

cli_close :: proc(c: ^Cli_Conn) {
	if c.fd >= 0 do diri_fd_close(c.fd)
	c.fd = -1
}

// Reads lines until one has an "ev" in `want` (returned parsed) or the timeout passes.
// `closed` reports that the daemon hung up.
cli_wait :: proc(c: ^Cli_Conn, want: []string, timeout_ms: int) -> (obj: json.Object, ok: bool, closed: bool) {
	tmp: [65536]u8
	// Real time: a big state event arrives in many small reads, and counting poll wakeups
	// used to spend the whole budget before the answer came (an upgrade then took a handoff
	// daemon for one that predates it).
	start := time.tick_now()
	for {
		for {
			nl := rx_line_end(c.buf[:], &c.seen)
			if nl < 0 do break
			line := strings.clone(string(c.buf[:nl]), context.temp_allocator)
			remove_range(&c.buf, 0, nl + 1)
			wanted := false
			for w in want do if strings.contains(line, fmt.tprintf(`"ev":"%s"`, w)) do wanted = true
			if !wanted do continue
			v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			if err != .None do continue
			o := v.(json.Object) or_continue
			ev := json_obj_str(o, "ev", "")
			for w in want do if w == ev do return o, true, false
		}
		if c.fd < 0 || int(time.duration_milliseconds(time.tick_since(start))) >= timeout_ms do return nil, false, c.fd < 0
		fds := [1]i32{c.fd}
		ready := [1]u8{}
		_ = diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:]))
		for {
			n := diri_fd_read_nonblock(c.fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				append(&c.buf, ..tmp[:n])
			} else {
				if n < 0 do cli_close(c)
				break
			}
		}
	}
}

cli_send :: proc(c: ^Cli_Conn, line: string) -> bool {
	return daemon_send_line(c.fd, line)
}

Cli_Agent :: struct {
	title:      string,
	provider:   string,
	pid:        int,
	started_at: i64,
}

// Running agents from the daemon. Daemons from before this change don't know "daemon_status";
// their state broadcast still says which threads run (no pid). `modern` tells them apart.
@(private = "file")
cli_running :: proc(c: ^Cli_Conn) -> (agents: [dynamic]Cli_Agent, modern: bool, build: string, ok: bool) {
	agents = make([dynamic]Cli_Agent, 0, 8, context.temp_allocator)
	cli_send(c, `{"op":"daemon_status"}`)
	o, got, _ := cli_wait(c, {"daemon_status"}, 5000)
	if !got && c.fd >= 0 {
		// Busy or old. A late daemon_status still proves a handoff daemon.
		cli_send(c, `{"op":"get_state"}`)
		o, got, _ = cli_wait(c, {"daemon_status", "state"}, 5000)
		if got && json_obj_str(o, "ev", "") == "state" {
			return cli_legacy_running(o), false, "", true
		}
	}
	if got {
		if av, is_a := o["agents"].(json.Array); is_a {
			for v in av {
				a := v.(json.Object) or_continue
				append(&agents, Cli_Agent{
					title      = json_obj_str(a, "title", ""),
					provider   = json_obj_str(a, "provider", ""),
					pid        = json_obj_int(a, "pid", 0),
					started_at = i64(json_obj_int(a, "started_at", 0)),
				})
			}
		}
		return agents, true, json_obj_str(o, "build", ""), true
	}
	return agents, false, "", false
}

// Running threads from a daemon that predates daemon_status (its state broadcast; no pids).
@(private = "file")
cli_legacy_running :: proc(o: json.Object) -> [dynamic]Cli_Agent {
	agents := make([dynamic]Cli_Agent, 0, 8, context.temp_allocator)
	if so, is_o := o["state"].(json.Object); is_o {
		if tv, is_a := so["threads"].(json.Array); is_a {
			for v in tv {
				t := v.(json.Object) or_continue
				if !json_obj_bool(t, "running", false) do continue
				append(&agents, Cli_Agent{title = json_obj_str(t, "title", ""), provider = json_obj_str(t, "last_provider", "")})
			}
		}
	}
	return agents
}

cli_elapsed :: proc(secs: i64) -> string {
	if secs < 0 do return "-"
	if secs < 60 do return fmt.tprintf("%ds", secs)
	if secs < 3600 do return fmt.tprintf("%dm%02ds", secs / 60, secs % 60)
	return fmt.tprintf("%dh%02dm", secs / 3600, (secs % 3600) / 60)
}

// One agent per line: pid, provider, elapsed, title (tab separated; "-" when unknown).
@(private = "file")
cli_print_agents :: proc(agents: []Cli_Agent, indent := "") {
	now := diri_now_unix()
	for a in agents {
		title, _ := strings.replace_all(a.title, "\t", " ", context.temp_allocator)
		title, _ = strings.replace_all(title, "\n", " ", context.temp_allocator)
		pid := a.pid > 0 ? fmt.tprintf("%d", a.pid) : "-"
		el := a.started_at > 0 ? cli_elapsed(now - a.started_at) : "-"
		fmt.printfln("%s%s\t%s\t%s\t%s", indent, pid, len(a.provider) > 0 ? a.provider : "-", el, title)
	}
}

daemon_cli_status :: proc(sock: string) -> int {
	c, ok := cli_connect(sock)
	if !ok {
		fmt.eprintln("Daemon is not running.")
		return 1
	}
	defer cli_close(&c)
	agents, _, _, got := cli_running(&c)
	if !got {
		fmt.eprintln("Daemon did not answer.")
		return 1
	}
	if len(agents) == 0 do fmt.println("No agents running.")
	cli_print_agents(agents[:])
	return 0
}

// Waits for the daemon to close the connection (it exits on shutdown).
@(private = "file")
cli_wait_closed :: proc(c: ^Cli_Conn, timeout_ms: int) -> bool {
	_, _, closed := cli_wait(c, {"__never__"}, timeout_ms)
	return closed
}

daemon_cli_stop :: proc(sock: string, force: bool) -> int {
	c, ok := cli_connect(sock)
	if !ok {
		fmt.println("Daemon is not running.")
		return 0
	}
	defer cli_close(&c)
	agents, _, _, _ := cli_running(&c)
	if len(agents) > 0 && !force {
		fmt.printfln("Not stopping: %d agent%s running.", len(agents), len(agents) == 1 ? " is" : "s are")
		cli_print_agents(agents[:], "  ")
		fmt.println("Stopping the daemon ends them. Use --daemon-upgrade to switch builds without stopping them, or --daemon-stop --force to end them.")
		return 1
	}
	cli_send(&c, force ? `{"op":"shutdown","force":true}` : `{"op":"shutdown"}`)
	if o, answered, _ := cli_wait(&c, {"shutdown"}, 5000); answered && !json_obj_bool(o, "ok", false) {
		if json_obj_bool(o, "unsaved", false) {
			fmt.println("The daemon has changes it can't save yet (is the disk full?) and keeps running. Free up some space and try again, or use --daemon-stop --force to stop it and lose them.")
		} else {
			fmt.println("An agent just started, so the daemon keeps running. Use --daemon-stop --force to end it.")
		}
		return 1
	}
	if !cli_wait_closed(&c, 5000) {
		fmt.eprintln("Daemon did not stop within 5 s.")
		return 1
	}
	fmt.println("Daemon stopped.")
	return 0
}

daemon_cli_upgrade :: proc(sock, state, log: string, wait, force: bool) -> int {
	c, ok := cli_connect(sock)
	if !ok {
		fmt.println("Daemon is not running; the app starts it.")
		return 0
	}
	defer cli_close(&c)
	self := daemon_self_exe()
	mine := daemon_build_id()

	agents, modern, build, got := cli_running(&c)
	if !got {
		fmt.eprintln("Daemon did not answer.")
		return 1
	}
	if modern {
		if build == mine && !force {
			fmt.println("Daemon already runs this build.")
			return 0
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"daemon_upgrade","exe":`)
		json_write_str(&sb, self)
		fmt.sbprintf(&sb, `,"force":%v}`, force)
		cli_send(&c, strings.to_string(sb))
		o, got_r, _ := cli_wait(&c, {"daemon_upgraded", "daemon_upgrade"}, 20000)
		if !got_r {
			fmt.eprintln("No answer from the daemon after the upgrade request.")
			return 1
		}
		if json_obj_bool(o, "rehomed", false) {
			fmt.printfln("Nothing was running, so the daemon restarted in its own launchd job on build %s.", json_obj_str(o, "build", ""))
			return 0
		}
		if json_obj_str(o, "ev", "") == "daemon_upgrade" {
			if json_obj_bool(o, "noop", false) {
				fmt.println("Daemon already runs this build.")
				return 0
			}
			fmt.eprintfln("Upgrade refused, the old daemon keeps running: %s", json_obj_str(o, "error", ""))
			return 1
		}
		fmt.printfln("Daemon (pid %d) now runs build %s; %d agent%s kept running.",
			json_obj_int(o, "pid", 0), json_obj_str(o, "build", ""), json_obj_int(o, "agents", 0),
			json_obj_int(o, "agents", 0) == 1 ? "" : "s")
		return 0
	}

	// A daemon from before handoff existed: it can only be stopped, which ends its agents.
	if len(agents) > 0 {
		fmt.printfln("The running daemon is too old to hand over its agents. %d running:", len(agents))
		cli_print_agents(agents[:], "  ")
		if !wait {
			fmt.println("Re-run with --wait to switch once they finish.")
			return 2
		}
		fmt.println("Waiting for them to finish...")
		for len(agents) > 0 {
			diri_sleep_ms(2000)
			agents, _, _, got = cli_running(&c)
			if !got {
				fmt.eprintln("Lost the daemon while waiting.")
				return 1
			}
		}
	}
	// Without "force": a daemon that can hand over refuses while any agent runs, adopted ones
	// included, so this can never end an agent even if it was taken for an old daemon.
	cli_send(&c, `{"op":"shutdown"}`)
	if o, got_s, _ := cli_wait(&c, {"shutdown"}, 5000); got_s && !json_obj_bool(o, "ok", false) {
		if json_obj_bool(o, "unsaved", false) {
			fmt.println("The daemon has changes it can't save yet (is the disk full?) and was left as it was. Free up some space and try again.")
			return 1
		}
		n := json_obj_int(o, "running", 0)
		fmt.printfln("The daemon has %d agent%s running and was left as it was. Run --daemon-upgrade again to switch builds without stopping them.", n, n == 1 ? "" : "s")
		return 2
	}
	if !cli_wait_closed(&c, 5000) {
		fmt.eprintln("Old daemon did not stop within 5 s.")
		return 1
	}
	csock := strings.clone_to_cstring(sock, context.temp_allocator)
	for _ in 0 ..< 100 { // the old daemon unlinks its socket on exit
		if fd := diri_uds_connect(csock); fd >= 0 {
			diri_fd_close(fd)
			diri_sleep_ms(20)
			continue
		}
		break
	}
	if daemon_spawn(strings.clone_to_cstring(log, context.temp_allocator), csock, strings.clone_to_cstring(state, context.temp_allocator), "cli-upgrade") != 0 {
		fmt.eprintln("Couldn't start the new daemon; the app starts one when it opens.")
		return 1
	}
	for _ in 0 ..< 100 {
		if fd := diri_uds_connect(csock); fd >= 0 {
			diri_fd_close(fd)
			fmt.println("Replaced the old daemon (it had no running agents).")
			return 0
		}
		diri_sleep_ms(20)
	}
	fmt.eprintln("New daemon did not come up; the app starts one when it opens.")
	return 1
}

daemon_cli_flags: map[string]bool // main.odin: --daemon-status / --daemon-upgrade / --force / --wait

daemon_cli_main :: proc(is_stop: bool, sock, state, log: string) -> int {
	force := daemon_cli_flags["--force"]
	if daemon_cli_flags["--daemon-upgrade"] do return daemon_cli_upgrade(sock, state, log, daemon_cli_flags["--wait"], force)
	if is_stop do return daemon_cli_stop(sock, force)
	return daemon_cli_status(sock)
}

// App has no daemon (it crashed, was replaced by --daemon-upgrade, or wasn't up yet when the app
// opened): keep looking, and start one if none answers. An upgrade by exec never gets here: the socket stays open.
g_reconnect_last_ms: i64
g_daemon_spawned_ms: i64 // when this app last started one

// A busy Mac (just after a restart, say) can take many seconds to bring up a daemon that was asked
// for. Until then only look for it: starting more would slow it further.
DAEMON_SPAWN_GRACE_MS :: 20_000

daemon_spawn_due :: proc(now_ms, spawned_ms: i64) -> bool {
	return spawned_ms == 0 || now_ms < spawned_ms || now_ms - spawned_ms >= DAEMON_SPAWN_GRACE_MS
}

// Whether the tick below should look for the daemon now.
daemon_reconnect_due :: proc(expected, connected, busy: bool, now_ms, last_ms: i64) -> bool {
	return expected && !connected && !busy && now_ms - last_ms >= 2000
}

daemon_reconnect_tick :: proc() {
	if daemon_client_connected(&g_app.client) {
		g_app.client.expected = true
		return
	}
	if len(g_app.client.sock_path) == 0 do return
	now := time.to_unix_nanoseconds(time.now()) / 1_000_000
	if !daemon_reconnect_due(g_app.client.expected, false, g_daemon_needs_spawn || g_bg_daemon_in_flight, now, g_reconnect_last_ms) do return
	g_reconnect_last_ms = now
	g_bg_daemon_in_flight = true
	diri_os_dispatch_async_bg(bg_daemon_reconnect_work, bg_daemon_spawn_done, nil)
}

bg_daemon_reconnect_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	csock := strings.clone_to_cstring(g_app.client.sock_path, context.temp_allocator)
	// Give a daemon that is restarting a moment before starting another one.
	for _ in 0 ..< 10 {
		if fd := diri_uds_connect(csock); fd >= 0 {
			g_bg_daemon_fd = fd
			return
		}
		diri_sleep_ms(100)
	}
	if !daemon_spawn_due(time.to_unix_nanoseconds(time.now()) / 1_000_000, g_daemon_spawned_ms) do return
	bg_daemon_spawn_work(rawptr(uintptr(1))) // connects or respawns ("app-reconnect"), then sets g_bg_daemon_fd
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
handoff_test_script :: proc(path, body: string) -> bool {
	if !os.exists(path) {
		_ = os.write_entire_file(path, transmute([]u8)body)
	}
	return os.chmod(path, os.Permissions_Default_File | {.Execute_User}) == nil
}

// The Windows installer puts each version in its own folder (`<root>\versions\2.0.10\diri-odin.exe`),
// so after an update the app's path never equals the daemon's and the old daemon served on forever
// (a 2.0.7 daemon under a 2.0.10 app). The same root and file name with a newer version folder is
// the same install, updated. An older app (run from an old folder by hand) never downgrades it.
daemon_newer_install :: proc(app_exe, daemon_exe: string) -> bool {
	split :: proc(p: string) -> (root, ver, name: string, ok: bool) {
		s, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
		parts := strings.split(s, "/", context.temp_allocator)
		if len(parts) < 4 || !strings.equal_fold(parts[len(parts) - 3], "versions") do return
		ver = parts[len(parts) - 2]
		if len(ver) == 0 || ver[0] < '0' || ver[0] > '9' do return
		return strings.join(parts[:len(parts) - 3], "/", context.temp_allocator), ver, parts[len(parts) - 1], true
	}
	ar, av, an, aok := split(app_exe)
	dr, dv, dn, dok := split(daemon_exe)
	if !aok || !dok || !strings.equal_fold(ar, dr) || !strings.equal_fold(an, dn) do return false
	return wn_version_less(dv, av) // whats_new.odin: "2.0.10" > "2.0.9"
}

@(test)
test_daemon_newer_install :: proc(t: ^testing.T) {
	root :: `C:\Users\u\AppData\Local\Programs\Diri\versions`
	testing.expect(t, daemon_newer_install(root + `\2.0.10\diri-odin.exe`, "C:/Users/u/AppData/Local/Programs/Diri/versions/2.0.7/diri-odin.exe"), "an update is the same install")
	testing.expect(t, !daemon_newer_install(root + `\2.0.7\diri-odin.exe`, root + `\2.0.10\diri-odin.exe`), "an older app never downgrades")
	testing.expect(t, !daemon_newer_install(root + `\2.0.10\diri-odin.exe`, root + `\2.0.10\diri-odin.exe`), "same version is not newer")
	testing.expect(t, !daemon_newer_install(`D:\dev\versions\2.0.10\diri-odin.exe`, root + `\2.0.7\diri-odin.exe`), "another root is another install")
	testing.expect(t, !daemon_newer_install(`C:\build\windows\diri-odin.exe`, root + `\2.0.7\diri-odin.exe`), "a dev build never takes over")
	testing.expect(t, !daemon_newer_install(root + `\beta\diri-odin.exe`, root + `\2.0.7\diri-odin.exe`), "a folder that isn't a version")
}

@(test)
test_handoff_json_roundtrip_keeps_run_table :: proc(t: ^testing.T) {
	// The handoff parks and lists the process-wide terminal service: not while a terminal test runs it.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	d.build_id = "b-old"
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-h"), title = strings.clone("Handoff"), model_id = strings.clone(DEFAULT_MODEL_ID)})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("hi")})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("Hel")})
	d.state.threads[0].pending_ask = Pending_Ask{id = strings.clone("r1"), provider = strings.clone("claude"), msg_idx = 1, questions_raw = strings.clone(`[{"q":1}]`)}
	append(&d.state.threads[0].pending_ask.questions, Agent_Question{question = strings.clone("Pick?")})
	j := Daemon_Job{thread_id = strings.clone("t-h"), msg_idx = 1, provider = .Claude, model_id = strings.clone("m"), pid = 4242, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1, started_at = 77, got_text_delta = true, had_tool_steps = true, term_at_ms = 987_654}
	append(&d.reap_pids, 5151) // a replaced agent still owed a SIGKILL
	append(&d.reap_hard, Reap_Due{5151, 123_456})
	defer {delete(d.reap_pids); delete(d.reap_hard)}
	append(&j.out_buf, ..transmute([]u8)string(`{"type":"stream_event","partial`))
	copy(j.tool_steps[0].id_buf[:], "toolu_1")
	j.tool_steps[0].id_len = 7
	j.tool_steps[0].step_idx = 0
	j.tool_step_count = 1
	append(&d.jobs, j)
	sb := strings.builder_make(context.temp_allocator)
	daemon_handoff_write_json(&d, &sb)

	n: Daemon
	n.listen_fd = -1
	store_state_init(&n.state)
	defer {
		for &jj in n.jobs do daemon_job_destroy(&jj)
		delete(n.jobs)
		delete(n.clients)
		delete(n.title_jobs)
		delete(n.reap_pids); delete(n.reap_hard)
		store_state_destroy(&n.state)
	}
	append(&n.state.threads, Store_Thread{id = strings.clone("t-h"), title = strings.clone("Handoff"), model_id = strings.clone(DEFAULT_MODEL_ID)})
	append(&n.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("hi")})
	append(&n.state.threads[0].messages, Store_Message{text = strings.clone("Hel")})
	n.state.threads[0].pending_ask = Pending_Ask{id = strings.clone("r1"), provider = strings.clone("claude"), msg_idx = 1}
	append(&n.state.threads[0].pending_ask.questions, Agent_Question{question = strings.clone("Pick?")})
	testing.expect_value(t, daemon_handoff_adopt(&n, transmute([]u8)strings.to_string(sb)), 1)
	testing.expect_value(t, len(n.jobs), 1)
	a := &n.jobs[0]
	testing.expect_value(t, a.pid, i32(4242))
	testing.expect_value(t, a.drain_only, false)
	testing.expect_value(t, a.provider, Agent_Provider.Claude)
	testing.expect_value(t, a.msg_idx, 1)
	testing.expect_value(t, a.started_at, i64(77))
	testing.expect_value(t, a.term_at_ms, i64(987_654)) // a stop in its grace still ends in SIGKILL
	testing.expect_value(t, len(n.reap_hard), 1)
	if len(n.reap_hard) == 1 do testing.expect(t, n.reap_hard[0] == Reap_Due{5151, 123_456})
	testing.expect_value(t, string(a.out_buf[:]), `{"type":"stream_event","partial`)
	testing.expect_value(t, a.tool_step_count, 1)
	testing.expect_value(t, string(a.tool_steps[0].id_buf[:a.tool_steps[0].id_len]), "toolu_1")
	testing.expect(t, n.state.threads[0].running, "adopted thread runs")
	testing.expect_value(t, n.state.threads[0].pending_ask.questions_raw, `[{"q":1}]`)
}

@(test)
test_handoff_unknown_version_drains_and_never_kills :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	script := "/tmp/diri-handoff-test-agent.sh"
	_ = os.remove(script)
	testing.expect(t, handoff_test_script(script, "#!/bin/sh\nsleep 0.3\nhead -c 300000 /dev/zero | tr '\\000' x\necho\nexit 7\n"))
	argv := []cstring{strings.clone_to_cstring(script, context.temp_allocator), nil}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv(raw_data(argv), "", &pid, &out_fd, &err_fd), 0)
	data := fmt.tprintf(`{{"handoff":999,"listen_fd":-1,"jobs":[{{"pid":%d,"stdout_fd":%d,"stderr_fd":%d,"stdin_fd":-1,"thread_id":"t-x","provider":"claude","something_new":{{"x":1} }],"reap_pids":[]}`, pid, out_fd, err_fd)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.clients)
		delete(d.title_jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-x"), title = strings.clone("X"), model_id = strings.clone(DEFAULT_MODEL_ID)})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("keep me")})
	testing.expect_value(t, daemon_handoff_adopt(&d, transmute([]u8)data), 1)
	testing.expect(t, d.jobs[0].drain_only, "unknown version is drain-only")
	// Drain like the daemon loop: 300 KB is far past a pipe buffer, so an undrained child would block.
	ec: i32 = -1
	for _ in 0 ..< 500 {
		daemon_drain_job_pipes(&d, &d.jobs[0])
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		diri_sleep_ms(10)
	}
	testing.expect_value(t, ec, i32(7)) // exited on its own, not by a signal
	testing.expect_value(t, d.state.threads[0].messages[0].text, "keep me")
}

// exec fails after the target passed its probe: the old daemon must keep everything.
@(test)
test_handoff_exec_failure_keeps_old_daemon :: proc(t: ^testing.T) {
	// The handoff parks and lists the process-wide terminal service: not while a terminal test runs it.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	fake := "/tmp/diri-handoff-test-caps.sh"
	_ = os.remove(fake)
	testing.expect(t, handoff_test_script(fake, "#!/bin/sh\n# diri-handoff %d\necho 'diri-handoff 1 other-build t'\n"))
	agent := "/tmp/diri-handoff-test-agent2.sh"
	_ = os.remove(agent)
	testing.expect(t, handoff_test_script(agent, "#!/bin/sh\nsleep 0.4\necho done\n"))
	argv := []cstring{strings.clone_to_cstring(agent, context.temp_allocator), nil}
	pid, out_fd, err_fd: i32 = -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv(raw_data(argv), "", &pid, &out_fd, &err_fd), 0)

	state := "/tmp/diri-handoff-test-state.json"
	d: Daemon
	d.listen_fd = -1
	d.state_path = state
	d.sock_path = "/tmp/diri-handoff-test.sock"
	d.build_id = "this-build"
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		store_state_destroy(&d.state)
		_ = os.remove(state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-e"), title = strings.clone("E"), model_id = strings.clone(DEFAULT_MODEL_ID), running = true})
	append(&d.state.threads[0].messages, Store_Message{text = strings.clone("")})
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-e"), provider = .Claude, pid = pid, stdout_fd = out_fd, stderr_fd = err_fd, stdin_fd = -1})

	g_handoff_exec_override = "/nonexistent/diri-odin"
	defer g_handoff_exec_override = ""
	d.fleet.on = true // inside the loop, where writes wait for its end: an exec never gets there
	d.fleet.turns.due = true
	err, noop := daemon_handoff_exec(&d, fake)
	testing.expect(t, !d.fleet.turns.due && !d.fleet.save.due, "everything is on disk before the exec")
	d.fleet.on = false
	testing.expect(t, len(err) > 0 && !noop, "exec failure is reported")
	testing.expect(t, !os.exists(fmt.tprintf("%s.handoff-%d.json", state, diri_getpid())), "handoff file removed")
	testing.expect_value(t, len(d.jobs), 1)
	testing.expect(t, diri_pid_alive(pid) == 1, "agent untouched")

	// Probe failure (not executable / not a Diri build) changes nothing either.
	err2, _ := daemon_handoff_exec(&d, "/nonexistent/other")
	testing.expect(t, len(err2) > 0)

	ec: i32 = -1
	for _ in 0 ..< 300 {
		daemon_drain_job_pipes(&d, &d.jobs[0])
		if diri_proc_wait_nonblock(pid, &ec) != 0 do break
		diri_sleep_ms(10)
	}
	testing.expect_value(t, ec, i32(0))
}

// Index of the connection with this fd, or -1 when it was dropped.
daemon_client_index :: proc(d: ^Daemon, fd: i32) -> int {
	for c, i in d.clients do if c.fd == fd do return i
	return -1
}

@(private = "file")
handoff_recover_thread :: proc(d: ^Daemon, id, model_id: string) -> int {
	th := Store_Thread{
		id         = strings.clone(id),
		title      = strings.clone("Recovered conversation"),
		model_id   = strings.clone(model_id),
		updated_at = diri_now_unix(),
	}
	append(&th.messages, Store_Message{model_id = strings.clone(model_id), started_at = diri_now_unix()})
	inject_at(&d.state.threads, 0, th)
	return 0
}

// The app asks for its state and says hello in one breath, so an update finds megabytes queued for it.
// All of it has to reach the app before the exec: what is left goes through the handoff file.
@(test)
test_a_reading_client_gets_everything_before_the_exec :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
	diri_posix_ignore_sigpipe()
	_ = posix.fcntl(sv[0], .SETFL, posix.O_NONBLOCK)
	d: Daemon
	d.listen_fd = -1
	append(&d.clients, Daemon_Client_Conn{fd = i32(sv[0]), tx = daemon_out_queue()})
	defer {
		delete(d.clients[0].tx)
		delete(d.clients)
	}
	SIZE :: 6 << 20
	resize(&d.clients[0].tx, SIZE)
	for &b, i in d.clients[0].tx do b = u8(i * 7)

	Reader :: struct {fd: i32, got: int, bad: bool}
	r := Reader{fd = i32(sv[1])}
	th := thread.create_and_start_with_poly_data(&r, proc(r: ^Reader) {
		buf: [65536]u8
		for {
			n := posix.read(posix.FD(r.fd), &buf[0], len(buf))
			if n <= 0 do return
			for b, i in buf[:n] do if b != u8((r.got + i) * 7) do r.bad = true
			r.got += int(n)
		}
	})
	daemon_out_drain_before_exec(&d)
	testing.expect_value(t, len(d.clients[0].tx) - d.clients[0].tx_pos, 0)
	diri_fd_close(i32(sv[0]))
	thread.join(th)
	thread.destroy(th)
	diri_fd_close(i32(sv[1]))
	testing.expect_value(t, r.got, SIZE)
	testing.expect(t, !r.bad, "in order")
}

// One that has stopped reading holds the update up for a second, as before, and loses nothing.
@(test)
test_a_stuck_client_cannot_hold_up_the_exec :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
	_ = posix.fcntl(sv[0], .SETFL, posix.O_NONBLOCK)
	d: Daemon
	d.listen_fd = -1
	append(&d.clients, Daemon_Client_Conn{fd = i32(sv[0]), tx = daemon_out_queue()})
	defer {
		delete(d.clients[0].tx)
		delete(d.clients)
		diri_fd_close(i32(sv[0]))
		diri_fd_close(i32(sv[1]))
	}
	resize(&d.clients[0].tx, 4 << 20)
	start := time.tick_now()
	daemon_out_drain_before_exec(&d)
	ms := time.duration_milliseconds(time.tick_since(start))
	testing.expectf(t, ms >= 900 && ms < 5000, "%.0f ms", ms)
	c := &d.clients[0]
	testing.expect(t, !c.out_dead && len(c.tx) - c.tx_pos > 3 << 20, "the rest travels in the handoff file")
}

// The new daemon tells every client it took over. One that takes newest messages first asks for them
// then, so it isn't sent every message of every chat before that; the others still are.
@(test)
test_the_next_daemon_knows_who_asks_for_the_state :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	sv: [2][2]posix.FD
	for &p in sv do if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &p) == .OK) do return
	old: Daemon
	old.listen_fd = -1
	append(&old.clients, Daemon_Client_Conn{fd = i32(sv[0][0]), is_app = true, tail = true}, Daemon_Client_Conn{fd = i32(sv[1][0])})
	defer delete(old.clients)
	sb := strings.builder_make(context.temp_allocator)
	daemon_handoff_write_json(&old, &sb)
	path := fmt.tprintf("%s/handoff-tail-%d.json", diri_ensure_data_dir(), os.get_pid())
	testing.expect(t, os.write_entire_file(path, strings.to_string(sb)) == nil)

	n: Daemon
	n.listen_fd = -1
	store_state_init(&n.state)
	append(&n.state.threads, Store_Thread{id = strings.clone("t"), title = strings.clone("Chat"), model_id = strings.clone(DEFAULT_MODEL_ID), group_idx = -1, live_from = -1})
	append(&n.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("hi")})
	g_daemon_resume_handoff = path
	daemon_handoff_resume(&n)
	g_daemon_resume_handoff = ""
	defer {
		for &c in n.clients {
			delete(c.rx_buf)
			delete(c.tx)
		}
		delete(n.clients)
		delete(n.exe_path)
		delete(n.build_id)
		store_state_destroy(&n.state)
		for p in sv {
			diri_fd_close(i32(p[0]))
			diri_fd_close(i32(p[1]))
		}
	}
	if !testing.expect_value(t, len(n.clients), 2) do return
	testing.expect(t, n.clients[0].tail && n.clients[0].is_app && !n.clients[1].tail)
	heard: [2]string
	for p, i in sv {
		rx: [dynamic]u8
		defer delete(rx)
		all := strings.builder_make(context.temp_allocator)
		for {
			l, ok := mcp_uds_read_line(i32(p[1]), &rx, 2000, context.temp_allocator)
			if !testing.expect(t, ok) do break
			v, _ := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
			o, _ := v.(json.Object)
			ev := json_obj_str(o, "ev", "")
			strings.write_string(&all, ev)
			strings.write_byte(&all, ' ')
			if ev == "daemon_upgraded" do break
		}
		heard[i] = strings.to_string(all)
	}
	testing.expect_value(t, heard[0], "events_state daemon_upgraded ")
	testing.expect_value(t, heard[1], "state events_state daemon_upgraded ")
}
