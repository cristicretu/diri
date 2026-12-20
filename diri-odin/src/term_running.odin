package diri

// What runs in a terminal besides its shell, and ending it when the terminal is closed.
//
// A shell at its prompt with no jobs runs nothing: closing it keeps it for ⌘Z (main.odin:
// close_session_at). With a program or background jobs in it the app asks first (sidebar_close.odin), then the terminal is ended for good: the
// program and everything it started get SIGTERM, and SIGKILL when they are still there after
// TERM_END_KILL_MS. A shell in raw use ignores SIGTERM, so its process group alone is not enough.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "../sysport/posix"

TERM_END_KILL_MS :: 6_000
TERM_TREE_MAX    :: 4096

// ── The program ──────────────────────────────────────────────────────────────

// What a shell was started to run ("sh build.sh", "bash -c …"), "" for one that shows a prompt.
term_shell_runs :: proc(argv: []string) -> string {
	if len(argv) == 0 do return ""
	shell := strings.trim_prefix(prog_base(argv[0]), "-")
	skip := false
	for a in argv[1:] {
		if skip {
			skip = false
			continue
		}
		switch {
		case a == "--rcfile" || a == "--init-file" || a == "-o" || a == "+o" || a == "-O" || a == "+O":
			skip = true
		case a == "--command":
			return shell
		case strings.has_prefix(a, "--"), strings.has_prefix(a, "+"):
		case strings.has_prefix(a, "-"):
			when ODIN_OS != .Windows { // "-lc"; PowerShell's flags are words
				if strings.contains(a, "c") do return shell
				if strings.contains(a, "s") do return "" // reads what is typed; the rest are arguments
			}
		case ODIN_OS == .Windows && !strings.contains(a, "."):
		case:
			return prog_base(a)
		}
	}
	return ""
}

// The program's name as the question says it, "" for a shell at its prompt.
term_prog_running :: proc(p: ^Term_Prog) -> string {
	if p.agent != .Shell do return tui_agent_display_name(p.agent)
	if p.at_shell do return string(p.runs_buf[:p.runs_len])
	return term_prog_name(p)
}

// What a terminal runs: the program in front, else the jobs its shell has in the background or paused.
Term_Run :: struct {
	name: string,
	jobs: int,
}

term_runs :: proc(r: Term_Run) -> bool {return len(r.name) > 0 || r.jobs > 0}

// Background and paused jobs of the shell `shell`, and of a shell in it that is at its prompt. A job is
// a process group of its own on the same terminal, so a pipeline is one, and neither what the prompt
// runs in the shell's own group nor a helper on another terminal is. Hosts count the same way
// (host/fg.odin: fg_jobs). Windows has no jobs of this kind.
term_jobs :: proc(shell, fg: i32, depth := 0) -> (n: int) {
	when ODIN_OS != .Windows {
		path: [1024]u8
		if shell <= 0 || depth > 8 || !term_is_shell_name(prog_base(pid_exe(shell, path[:]))) do return
		own, session := i32(posix.getpgid(posix.pid_t(shell))), posix.getsid(posix.pid_t(shell))
		kids: [512]i32
		seen := make([dynamic]i32, context.temp_allocator)
		got := tn_proc_listchildpids(shell, &kids[0], size_of(kids))
		next: for k in kids[:clamp(int(got), 0, len(kids))] {
			if k <= 1 do continue
			g := i32(posix.getpgid(posix.pid_t(k)))
			if g <= 0 || g == own || posix.getsid(posix.pid_t(k)) != session do continue
			if g == fg {
				n += term_jobs(k, fg, depth + 1)
				continue
			}
			for s in seen do if s == g do continue next
			if strings.contains(pid_exe(k, path[:]), TERM_PROMPT_HELPER) do continue
			append(&seen, g)
		}
		n += len(seen)
	}
	return
}

TERM_PROMPT_HELPER :: "gitstatusd" // Powerlevel10k's, one for every shell

// What a terminal runs, read now when its PTY is here, else as last reported. Temp allocator.
term_running :: proc(ts: ^Term_Session) -> (r: Term_Run) {
	if ts == nil || ts.exited do return
	if ts.master_fd >= 0 && !ts.dterm && !ts.remote {
		cwd: [1024]u8
		if p, _, _, ok := term_fg_inspect(ts.master_fd, cwd[:]); ok {
			r.name = strings.clone(term_prog_running(&p), context.temp_allocator)
			if len(r.name) == 0 do r.jobs = term_jobs(ts.pid, tn_tcgetpgrp(ts.master_fd))
			return
		}
	}
	if !ts.tn.valid do return
	r.name = strings.clone(term_prog_running(&ts.tn.prog), context.temp_allocator)
	if len(r.name) == 0 do r.jobs = ts.tn.jobs
	return
}

// ── Daemon (terminal thread) ─────────────────────────────────────────────────

// {"op":"term_running","ids":[…]}: the program in each of these terminals, and how many jobs the ones
// without a program have. Idle ones are left out.
dterm_running_reply :: proc(o: json.Object) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"term_running","running":{`)
	n := 0
	jobs := strings.builder_make(context.temp_allocator)
	ids, _ := o["ids"].(json.Array)
	for v in ids {
		id, _ := v.(json.String)
		t := dterm_int_find(string(id))
		if t == nil || !t.running do continue
		r := term_running(t.ts)
		if r.jobs > 0 {
			if strings.builder_len(jobs) > 0 do strings.write_byte(&jobs, ',')
			json_write_str(&jobs, t.id)
			fmt.sbprintf(&jobs, ":%d", r.jobs)
		}
		if len(r.name) == 0 do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		json_write_str(&sb, t.id)
		strings.write_byte(&sb, ':')
		json_write_str(&sb, r.name)
	}
	strings.write_string(&sb, `},"jobs":{`)
	strings.write_string(&sb, strings.to_string(jobs))
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
Term_Ending :: struct {
	procs:   [dynamic]Agent_Live, // pid and start time: a pid that came round again is left alone
	session: i32, // terminal session id: detached (setsid) children live in another session
	at:      i64, // when what is left is killed
}

@(private = "file")
g_term_ending: [dynamic]Term_Ending

@(private = "file")
tree_add :: proc(out: ^[dynamic]Agent_Live, pid: i32) {
	start := diri_proc_start_us(pid)
	if start == 0 do return // gone, or not ours
	for a in out do if a.pid == pid do return
	append(out, Agent_Live{pid, start})
}

// The processes in `out` and all they started, staying within `session`.
@(private = "file")
tree_grow :: proc(out: ^[dynamic]Agent_Live, session: i32) {
	when ODIN_OS != .Windows {
		for i := 0; i < len(out) && len(out) < TERM_TREE_MAX; i += 1 {
			kids: [512]i32
			n := tn_proc_listchildpids(out[i].pid, &kids[0], size_of(kids))
			for k in kids[:clamp(int(n), 0, len(kids))] {
				if k <= 1 do continue
				if session > 0 && i32(posix.getsid(posix.pid_t(k))) != session do continue
				tree_add(out, k)
			}
		}
	}
}

// Asks `pid` and everything under it to end. dterm_ending_tick kills what doesn't.
dterm_end_tree :: proc(pid: i32) {
	when ODIN_OS == .Windows {
		diri_proc_kill_group(pid) // ends the whole tree at once
	} else {
		session := i32(posix.getsid(posix.pid_t(pid)))
		if session <= 0 do return
		e := Term_Ending{session = session, at = dterm_now_ms() + TERM_END_KILL_MS}
		tree_add(&e.procs, pid)
		tree_grow(&e.procs, session)
		if len(e.procs) == 0 {
			delete(e.procs)
			return
		}
		for a in e.procs do _ = posix.kill(posix.pid_t(a.pid), .SIGTERM) // once each: a second one means "now" to some
		append(&g_term_ending, e)
	}
}

// When the loop must next look, 0 = nothing is ending.
dterm_ending_due :: proc() -> (due: i64) {
	for e in g_term_ending do if due == 0 || e.at < due do due = e.at
	return
}

// `all`: the daemon is stopping or handing over, so there is no later.
dterm_ending_tick :: proc(now: i64, all := false) {
	when ODIN_OS != .Windows {
		for i := len(g_term_ending) - 1; i >= 0; i -= 1 {
			e := &g_term_ending[i]
			if !all && now < e.at do continue
			for k := len(e.procs) - 1; k >= 0; k -= 1 {
				if diri_proc_start_us(e.procs[k].pid) != e.procs[k].start_us do unordered_remove(&e.procs, k)
			}
			tree_grow(&e.procs, e.session) // what the ones that ignored it started since
			for a in e.procs {
				if diri_proc_start_us(a.pid) == a.start_us do _ = posix.kill(posix.pid_t(a.pid), .SIGKILL)
			}
			delete(e.procs)
			unordered_remove(&g_term_ending, i)
		}
		if len(g_term_ending) == 0 && cap(g_term_ending) > 0 {
			delete(g_term_ending)
			g_term_ending = {}
		}
	}
}

// ── App ──────────────────────────────────────────────────────────────────────

// For each of `ids`, what runs in that terminal; nothing for a shell at its prompt without jobs and for
// every other kind of session. The daemon is asked now: what a row shows can be a moment old, and a row not
// opened since launch shows nothing. Temp allocator.
term_rows_running :: proc(app: ^App_State, ids: []Sbsel_Id) -> []Term_Run {
	out := make([]Term_Run, len(ids), context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_running","ids":[`)
	asked := 0
	for &d, k in ids {
		i := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if i < 0 || row_kind(&app.agents[i]) != .Terminal do continue
		a := &app.agents[i]
		ts := row_term(app, a)
		out[k] = term_running(ts)
		if remote_agent_is(a) || len(row_dterm_id(a)) == 0 || (ts != nil && !ts.dterm) do continue
		if asked > 0 do strings.write_byte(&sb, ',')
		asked += 1
		json_write_str(&sb, row_dterm_id(a))
	}
	if asked == 0 || len(g_dterm_sock) == 0 do return out
	strings.write_string(&sb, "]}")
	v, err := json.parse(transmute([]u8)dterm_request(g_dterm_sock, strings.to_string(sb), context.temp_allocator), allocator = context.temp_allocator)
	if err != .None do return out
	root, _ := v.(json.Object)
	running, ok := root["running"].(json.Object)
	jobs, _ := root["jobs"].(json.Object)
	if !ok do return out // a daemon from before this: what the rows show has to do
	for &d, k in ids {
		i := find_agent_idx_by_id(app, sbsel_id_str(&d))
		if i < 0 do continue
		a := &app.agents[i]
		if row_kind(a) != .Terminal || remote_agent_is(a) || len(row_dterm_id(a)) == 0 do continue
		if ts := row_term(app, a); ts != nil && !ts.dterm do continue
		out[k] = {json_obj_str(running, row_dterm_id(a), ""), int(json_obj_i64(jobs, row_dterm_id(a), 0))}
	}
	return out
}

// Ends what the row has open, also a terminal the app hasn't opened since launch: the daemon still
// runs that one, and would bring its row back at the next launch.
term_row_end :: proc(app: ^App_State, a: ^Agent_Thread) {
	if row_kind(a) == .Terminal && row_term(app, a) == nil && !remote_agent_is(a) && len(row_dterm_id(a)) > 0 && len(g_dterm_sock) > 0 {
		_ = dterm_request(g_dterm_sock, fmt.tprintf(`{{"op":"term_close","id":"%s"}}`, row_dterm_id(a)), context.temp_allocator)
	}
	row_release(app, a)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_term_shell_runs :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		for c in ([][]string{{"-zsh"}, {"/bin/bash", "-l"}, {"bash", "--rcfile", "/x/rc", "-i"}, {"zsh", "-o", "vi"}, {"sh", "-s", "arg"}, {}}) {
			testing.expect_value(t, term_shell_runs(c), "")
		}
		testing.expect_value(t, term_shell_runs({"sh", "scripts/build.sh", "--fast"}), "build.sh")
		testing.expect_value(t, term_shell_runs({"/bin/bash", "-e", "/x/deploy"}), "deploy")
		testing.expect_value(t, term_shell_runs({"/bin/zsh", "-lc", "make"}), "zsh")
	}
	say :: proc(argv: []string) -> string {
		p := term_prog_classify(argv[0], argv)
		return strings.clone(term_prog_running(&p), context.temp_allocator)
	}
	defer free_all(context.temp_allocator)
	testing.expect_value(t, say({"/bin/sleep", "600"}), "sleep")
	testing.expect_value(t, say({"/usr/bin/vim", "a.txt"}), "vim")
	testing.expect_value(t, say({"/opt/bin/claude"}), "Claude Code")
	testing.expect_value(t, say({"/bin/zsh", "-l"}), "")
}

// A program that ignores SIGTERM, with a child in a process group of its own: both are gone after the
// wait, and not before it.
@(test)
test_dterm_end_tree_kills_what_ignores_it :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		test_app_wide_lock() // the list of what is ending belongs to the one terminal service
		defer test_app_wide_unlock()
		file := fmt.tprintf("/tmp/diri-end-tree-%d", diri_getpid())
		defer _ = os.remove(file)
		script := fmt.tprintf("trap '' TERM HUP; set -m; (while :; do sleep 0.1; done) & echo $! > %s; wait; while :; do sleep 0.1; done", file)
		argv := []cstring{"/bin/bash", "-c", strings.clone_to_cstring(script, context.temp_allocator), nil}
		pid, mfd: i32 = -1, -1
		if !testing.expect_value(t, diri_pty_spawn(raw_data(argv), "", 80, 24, &pid, &mfd), 0) do return
		kid: i32
		for _ in 0 ..< 200 {
			data, err := os.read_entire_file_from_path(file, context.temp_allocator)
			if err == nil && len(data) > 1 {
				n := 0
				for c in data do if c >= '0' && c <= '9' do n = n * 10 + int(c - '0')
				kid = i32(n)
				break
			}
			diri_sleep_ms(20)
		}
		if !testing.expect(t, kid > 1, "the child started") do return
		dterm_end_tree(pid)
		diri_fd_close(mfd)
		diri_sleep_ms(300)
		due := dterm_ending_due()
		testing.expect(t, due > 0)
		dterm_ending_tick(due - 1)
		testing.expect(t, diri_proc_start_us(pid) != 0 && diri_proc_start_us(kid) != 0, "they get time to end")
		dterm_ending_tick(due)
		testing.expect_value(t, dterm_ending_due(), 0)
		code: i32
		for _ in 0 ..< 200 {
			if diri_proc_wait_nonblock(pid, &code) != 0 && diri_proc_start_us(kid) == 0 do break
			diri_sleep_ms(20)
		}
		testing.expect_value(t, diri_proc_start_us(kid), 0)
	}
}

// A detached child that called setsid() lives in its own session and must survive when another job
// in the terminal triggers a tree kill (both SIGTERM and SIGKILL).
@(test)
test_dterm_end_tree_spares_detached_setsid_child :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		defer free_all(context.temp_allocator)
		test_app_wide_lock()
		defer test_app_wide_unlock()
		det_file := fmt.tprintf("/tmp/diri-end-det-%d", diri_getpid())
		job_file := fmt.tprintf("/tmp/diri-end-job-%d", diri_getpid())
		defer {
			_ = os.remove(det_file)
			_ = os.remove(job_file)
		}
		// Job control is off at first so python3 is not a pgid leader and os.setsid() succeeds while
		// remaining a direct child of the PTY shell; then set -m starts a stubborn job in its own pgid.
		script := fmt.tprintf(
			`trap '' TERM HUP; python3 -c 'import os, sys, time; os.setsid(); open(sys.argv[1], "w").write(str(os.getpid()) + "\n"); time.sleep(60)' %s & ` +
			`while [ ! -s %s ]; do sleep 0.02; done; set -m; (while :; do sleep 0.1; done) & echo $! > %s; wait; while :; do sleep 0.1; done`,
			det_file, det_file, job_file,
		)
		argv := []cstring{"/bin/bash", "-c", strings.clone_to_cstring(script, context.temp_allocator), nil}
		pid, mfd: i32 = -1, -1
		if !testing.expect_value(t, diri_pty_spawn(raw_data(argv), "", 80, 24, &pid, &mfd), 0) do return
		read_pid :: proc(path: string) -> i32 {
			data, err := os.read_entire_file_from_path(path, context.temp_allocator)
			if err != nil || len(data) <= 1 do return 0
			n := 0
			for c in data do if c >= '0' && c <= '9' do n = n * 10 + int(c - '0')
			return i32(n)
		}
		det_pid, job_pid: i32
		for _ in 0 ..< 250 {
			if det_pid <= 1 do det_pid = read_pid(det_file)
			if job_pid <= 1 do job_pid = read_pid(job_file)
			if det_pid > 1 && job_pid > 1 do break
			diri_sleep_ms(20)
		}
		defer if det_pid > 1 do _ = posix.kill(posix.pid_t(det_pid), .SIGKILL)
		if !testing.expect(t, det_pid > 1 && job_pid > 1, "both detached and same-session children started") do return
		session := posix.getsid(posix.pid_t(pid))
		testing.expect(t, posix.getsid(posix.pid_t(job_pid)) == session, "job is in terminal session")
		testing.expect(t, posix.getsid(posix.pid_t(det_pid)) != session, "detached child is in another session")
		det_start := diri_proc_start_us(det_pid)
		testing.expect(t, det_start != 0, "detached child alive before end")

		dterm_end_tree(pid)
		diri_fd_close(mfd)
		diri_sleep_ms(200)
		due := dterm_ending_due()
		testing.expect(t, due > 0)
		dterm_ending_tick(due)
		code: i32
		for _ in 0 ..< 200 {
			if diri_proc_wait_nonblock(pid, &code) != 0 && diri_proc_start_us(job_pid) == 0 do break
			diri_sleep_ms(20)
		}
		testing.expect_value(t, diri_proc_start_us(job_pid), 0)
		diri_sleep_ms(100)
		testing.expect_value(t, diri_proc_start_us(det_pid), det_start)
	}
}

@(test)
test_sbc_utf8_and_remove_group_regressions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	// 1. 32+ byte non-ASCII process name must truncate on a valid UTF-8 rune boundary.
	long_utf8 := "测试进程名称超过三十二字节长度" // 15 CJK chars = 45 bytes
	runs := []Term_Run{{name = long_utf8}}
	testing.expect(t, sbc_note_runs(app, runs))
	got := string(app.sbc.run_buf[:app.sbc.run_len])
	testing.expect(t, len(got) > 0 && len(got) <= len(app.sbc.run_buf))
	testing.expect(t, utf8.valid_string(got), "run_buf must stay valid UTF-8")
	p := term_prog_classify("/bin/sh", {"/bin/sh", long_utf8})
	testing.expect(t, utf8.valid_string(string(p.runs_buf[:p.runs_len])), "runs_buf must stay valid UTF-8")

	// 2. "End and remove" still removes the group if all its rows exit while the dialog is open,
	//    and resets st.remove to false after confirming.
	app.group_count = 2
	app.groups[0].name_len = copy(app.groups[0].name_buf[:], "first")
	app.groups[1].name_len = copy(app.groups[1].name_buf[:], "second")
	app.agent_count = 1
	app.agents[0].group = 1
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-1")
	one: [1]Sbsel_Id
	sbsel_id_set(&one[0], "t-1")
	sbc_ask_ids(app, one[:], remove = true, remove_group = 1)
	// Row exits while modal is open.
	app.agent_count = 0
	title, name, _, ok := sbc_facts(app)
	testing.expect_value(t, title, "Remove this project?")
	testing.expect_value(t, name, "second")
	testing.expect_value(t, ok, "End and remove")
	testing.expect(t, sbc_confirm_key(app, Event{kind = .Key_Down, key = .Enter}))
	testing.expect_value(t, app.group_count, 1)
	testing.expect_value(t, app.sbc.remove, false)
	testing.expect_value(t, app.sbc.remove_group, -1)
}
