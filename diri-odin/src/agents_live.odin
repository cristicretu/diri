package diri

// Agents a daemon was running when it died, stopped by the next one.
//
// Memory pressure, a force quit or a crash ends the daemon with SIGKILL, and its agents keep
// going: each runs in a session of its own, and one busy in a long tool call doesn't notice its
// pipes are gone until it next writes. The next daemon auto-resumes the interrupted turn
// (turn_resume.odin), so without this two agents would work on one conversation and one worktree.
//
// `agents.live` (next to state.json) lists "<pid> <start_us>" for every local agent this daemon
// runs, rewritten whenever that set changes. The start time pins the process: after a reboot, or
// days later, the pid may belong to something else, and then its start time differs.
//
// The sweep runs only once this daemon owns the socket (daemon_run): a second daemon started
// while the first still serves must never touch the first one's agents. Agents adopted from an
// upgrade handoff are this daemon's own and are skipped.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

Agent_Live :: struct {
	pid:      i32,
	start_us: i64,
}

agents_live_path :: proc(d: ^Daemon) -> string {
	return fmt.tprintf("%s/agents.live", dl_private_dir(d.state_path, d.sock_path))
}

agents_live_parse :: proc(s: string, allocator := context.temp_allocator) -> [dynamic]Agent_Live {
	out := make([dynamic]Agent_Live, 0, 8, allocator)
	for line in strings.split_lines(s, context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) != 2 do continue
		pid, ok1 := strconv.parse_int(f[0])
		start, ok2 := strconv.parse_i64(f[1])
		if ok1 && ok2 && pid > 1 && start > 0 do append(&out, Agent_Live{i32(pid), start})
	}
	return out
}

// A cheap fingerprint of the local agents' pids: the file is rewritten only when it changes.
@(private = "file")
agents_live_sig :: proc(d: ^Daemon) -> u64 {
	sig: u64 = 1469598103934665603
	for &j in d.jobs {
		if j.pid <= 1 || len(j.remote_host) > 0 do continue
		sig = (sig ~ u64(u32(j.pid))) * 1099511628211
	}
	return sig
}

// Called every loop turn; does nothing unless the agent set changed.
agents_live_tick :: proc(d: ^Daemon) {
	when ODIN_OS == .Windows do return
	sig := agents_live_sig(d)
	if sig == d.agents_live_sig do return
	d.agents_live_sig = sig
	sb := strings.builder_make(context.temp_allocator)
	for &j in d.jobs {
		if j.pid <= 1 || len(j.remote_host) > 0 do continue
		if start := diri_proc_start_us(j.pid); start > 0 do fmt.sbprintf(&sb, "%d %d\n", j.pid, start)
	}
	path := strings.clone_to_cstring(agents_live_path(d), context.temp_allocator)
	body := strings.to_string(sb)
	if len(body) == 0 {
		diri_unlink_file(path)
		return
	}
	_ = diri_atomic_write_file(path, raw_data(body), i32(len(body)))
}

// Once, after this daemon owns the socket and before it resumes any turn. Returns how many it stopped.
agents_live_sweep :: proc(d: ^Daemon, grace_ms := 1500) -> int {
	when ODIN_OS == .Windows do return 0
	path := agents_live_path(d)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return 0
	stale := make([dynamic]Agent_Live, 0, 8, context.temp_allocator)
	for a in agents_live_parse(string(data)) {
		if daemon_job_has_pid(d, a.pid) do continue // adopted over a handoff: ours
		if diri_proc_start_us(a.pid) != a.start_us do continue // gone, or the pid is someone else's now
		append(&stale, a)
	}
	for a in stale do diri_proc_kill_group(a.pid) // SIGTERM: the agent may save its transcript
	for waited := 0; waited < grace_ms; waited += 50 {
		left := 0
		for a in stale do if diri_proc_start_us(a.pid) == a.start_us do left += 1
		if left == 0 do break
		diri_sleep_ms(50)
	}
	for a in stale do if diri_proc_start_us(a.pid) == a.start_us do diri_proc_kill_group_hard(a.pid)
	if len(stale) > 0 do dlog("stopped %d agent%s the previous daemon left running", len(stale), len(stale) == 1 ? "" : "s")
	d.agents_live_sig = 0
	agents_live_tick(d) // what runs now (adopted agents), or nothing
	return len(stale)
}

@(private = "file")
daemon_job_has_pid :: proc(d: ^Daemon, pid: i32) -> bool {
	for &j in d.jobs do if j.pid == pid do return true
	return false
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_agents_live_parse_skips_junk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	got := agents_live_parse("12 34\n\n1 99\nx 5\n7 0\n40 50 60\n  41   51 \n")
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[0], Agent_Live{12, 34})
	testing.expect_value(t, got[1], Agent_Live{41, 51})
}

@(test)
test_agents_live_sweep_stops_orphan_and_spares_others :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("/tmp/diri-agents-live-%d", diri_getpid())
	_ = os.make_directory(dir)
	defer _ = os.remove_all(dir)

	spawn :: proc(dir: string) -> i32 {
		argv := []cstring{"/bin/sleep", "30", nil}
		pid, out_fd, err_fd: i32 = -1, -1, -1
		if diri_proc_spawn_argv(raw_data(argv), strings.clone_to_cstring(dir, context.temp_allocator), &pid, &out_fd, &err_fd) != 0 do return -1
		diri_fd_close(out_fd)
		diri_fd_close(err_fd)
		return pid
	}
	orphan := spawn(dir)
	adopted := spawn(dir)
	reused := spawn(dir) // its pid is in the file with another start time: someone else's now
	testing.expect(t, orphan > 0 && adopted > 0 && reused > 0)
	defer for p in ([]i32{orphan, adopted, reused}) {
		diri_proc_kill_group_hard(p)
		ec: i32
		for _ in 0 ..< 100 {
			if diri_proc_wait_nonblock(p, &ec) != 0 do break
			diri_sleep_ms(10)
		}
	}

	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer delete(d.jobs)
	append(&d.jobs, Daemon_Job{pid = adopted, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
	body := fmt.tprintf("%d %d\n%d %d\n%d %d\n", orphan, diri_proc_start_us(orphan), adopted, diri_proc_start_us(adopted), reused, diri_proc_start_us(reused) + 1)
	testing.expect(t, os.write_entire_file(agents_live_path(&d), transmute([]u8)body) == nil)

	testing.expect_value(t, agents_live_sweep(&d), 1)
	ec: i32 = -1
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(orphan, &ec) != 0 do break
		diri_sleep_ms(10)
	}
	testing.expect(t, ec != -1, "the orphan was stopped")
	testing.expect_value(t, diri_pid_alive(adopted), 1)
	testing.expect_value(t, diri_pid_alive(reused), 1)
	// The file now lists only what this daemon runs.
	data, _ := os.read_entire_file_from_path(agents_live_path(&d), context.temp_allocator)
	left := agents_live_parse(string(data))
	testing.expect_value(t, len(left), 1)
	if len(left) == 1 do testing.expect_value(t, left[0].pid, adopted)
}
