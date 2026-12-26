package diri

// One live process per conversation.
//
// A Claude / Codex / Gemini conversation id may run in at most one process: two processes resuming
// the same id append to the same transcript and fork or corrupt it. Before a terminal row starts
// `claude --resume <id>` (ensure_terminal_spawned) this file checks who already runs <id>:
//   - another Diri Odin row with a daemon terminal for it: that row is shown instead;
//   - a session running in Diri 1.0: the row is that live terminal (d1_holder.odin);
//   - a process in another app (a Terminal tab): nothing starts. The pane is a terminal holding
//     the conversation so far and one line saying where it runs; new turns appear as they are
//     written, and the conversation starts here by itself when that process ends.
// Live = a Claude session file (~/.claude/sessions/<pid>.json, checked against the process start
// time) or a process whose argv carries the id after --resume / --session-id / resume. Processes
// under this app or its daemon (same executable name) count as Diri Odin's own.
//
// Sidebar: rows are deduplicated by conversation id (dup_resume_reconcile, run when the row count
// changes). One row stays; the others are hidden, never ended. When more than one of them runs,
// the shown row's pane says how many copies run and offers to close the others.
//
// Cost: the scan runs only when a resume would start (a click), ~1 ms per 100 processes. A
// read-only pane waits for its process's exit and its transcript's writes (dispatch sources), so
// it does nothing while the other process is quiet. Nothing per frame otherwise beyond an int
// compare.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/darwin"
import "../sysport/posix"

DUP_MAX_VIEWS :: 8
DUP_MAX_MSGS :: 600            // read-only view: the newest turns kept (each clipped below)
DUP_MSG_MAX_BYTES :: 16 * 1024

Dup_Live :: struct {
	odin_pid:  i32, // a process under this app or its daemon
	other_pid: i32, // a process elsewhere
	app_buf:   [48]u8,
	app_len:   int, // where the other one runs ("Diri 1.0", "Terminal"); empty = unknown
}

Dup_Line :: struct {
	user: bool,
	text: string, // heap
}

// Why a read-only view has no turns to show.
Dup_Why :: enum u8 {
	None,
	Not_Found,   // no transcript file for the id
	Unreadable,  // the file is there but can't be read
	Unsupported, // an agent whose transcripts this app doesn't read
	No_Messages, // read, but nothing typed or replied yet
}

Dup_View :: struct {
	used:       bool,
	id_buf:     [64]u8,
	id_len:     int,
	app_buf:    [48]u8,
	app_len:    int,
	next_check: f64,
	ended:      bool, // nothing outside runs the conversation any more
	loading:    bool,
	lines:      [dynamic]Dup_Line,
	gen:        u32, // a load job lands only on the view it was started for
	agent:      Tui_Agent_Kind,
	resume_buf: [128]u8,
	resume_len: int,
	cwd_buf:    [1024]u8,
	cwd_len:    int,
	path:       string, // heap, once found
	offset:     i64,    // read up to here (a line start)
	size:       i64,    // file size at the last read
	why:        Dup_Why,
	dropped:    bool,   // older turns than DUP_MAX_MSGS were left out
	ts:         ^Term_Session, // the pane: no process, only the conversation so far
	stale:      bool,   // `ts` must be filled again
	fill_cols:  int,    // the width it was filled for
	watch:      i64,    // exit of the process + writes to the transcript (platform_macos.m)
	watch_pid:  i32,
	watch_file: bool,
	fired:      i32,    // atomic, set by the watch: 1 = the process ended, 2 = the transcript grew
}

Dup_State :: struct {
	views:        [DUP_MAX_VIEWS]Dup_View,
	last_count:   int,
	redirect_buf: [64]u8, // a row to show instead of the one that was about to start a copy
	redirect_len: int,
	close_r:      Rect, // last frame's Close the other copy (copies band)
	close_agent:  int,
	list_busy:    bool,
	list_reply:   string, // heap, filled by the background term_list
	running:      [MAX_AGENTS][24]u8, // daemon terminals the last term_list said run
	running_len:  [MAX_AGENTS]u8,
	running_n:    int,
	gen_seq:      u32,
}

g_dup: Dup_State
g_dup_claude_home: string // tests: where ~/.claude lives
g_dup_self_exe: string    // tests: executable name that counts as Diri Odin's own
g_dup_codex_home: string  // tests: where ~/.codex lives
g_dup_sync_load: bool     // tests: transcript loads run inline
g_dup_no_start: bool      // tests: an ended conversation isn't started here

foreign import dup_platform { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign dup_platform {
	// Sets bits of *fired (1 = `pid` exited, 2 = `path` was written, replaced or removed) and asks
	// for a frame. 0 = nothing to watch.
	diri_os_end_watch_start :: proc(pid: i32, path: cstring, fired: ^i32) -> i64 ---
	diri_os_end_watch_stop  :: proc(watch: i64) ---
}

// ── Detection ─────────────────────────────────────────────────────────────────

// Conversation ids are uuids or similar tokens; anything else is never matched.
dup_id_ok :: proc(id: string) -> bool {
	if len(id) < 8 || len(id) > 128 do return false
	for c in transmute([]u8)id {
		ok := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '_'
		if !ok do return false
	}
	return true
}

dup_agent_resumes :: proc(agent: Tui_Agent_Kind) -> bool {
	return agent != .Shell && agent != .Generic
}

// argv names conversation `id` as the one to run: `--resume id`, `-r id`, `--session-id id`,
// `resume id` (codex), or `--resume=id`.
// A branch (`--fork-session`) and a side question (`--no-session-persistence`) only read `id`.
dup_argv_names :: proc(argv: []string, id: string) -> bool {
	for a in argv do if a == "--fork-session" || a == "--no-session-persistence" do return false
	for a, i in argv {
		if i == 0 do continue
		if a == id {
			prev := argv[i - 1]
			if prev == "--resume" || prev == "-r" || prev == "--session-id" || prev == "resume" || prev == "--session" || prev == "--conversation" || prev == "-s" do return true
		}
		if strings.has_suffix(a, id) && (strings.has_prefix(a, "--resume=") || strings.has_prefix(a, "--session-id=") || strings.has_prefix(a, "--conversation=")) && len(a) - len(id) == strings.index_byte(a, '=') + 1 do return true
	}
	return false
}

dup_pid_info :: proc(pid: i32) -> (ppid: i32, start: i64, ok: bool) {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return
	return i32(bi.pbi_ppid), i64(bi.pbi_start_tvsec), true
}

@(private = "file")
dup_pid_exe :: proc(pid: i32, buf: []u8) -> string {
	n := darwin.proc_pidpath(posix.pid_t(pid), raw_data(buf), u32(len(buf)))
	if n > 0 do return string(buf[:n])
	// No path once the file is deleted. An update deletes the old app while its daemon still runs,
	// so use the path the process was started with.
	args := make([]u8, TERM_ARGS_MAX, context.temp_allocator)
	exe, _ := term_pid_argv(pid, args, nil)
	return string(buf[:copy(buf, exe)])
}

dup_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 do return false
	r := posix.kill(posix.pid_t(pid), posix.Signal(0))
	return r == .OK || posix.errno() == .EPERM
}

// "Diri 1.0" for Diri 1.0's bundle, else the bundle name ("Terminal"); "" when not in an app.
dup_app_label_for_path :: proc(path: string) -> string {
	if path_is_diri1(path) do return "Diri 1.0" // odin_copies.odin
	i := strings.index(path, ".app/")
	if i < 0 do return ""
	s := strings.last_index_byte(path[:i], '/')
	return path[s + 1:i]
}

// Owner of `pid`: Diri Odin's own (an ancestor runs our executable) or elsewhere, with the
// first enclosing app's name.
@(private = "file")
dup_classify :: proc(pid: i32, self_name: string, out_app: []u8) -> (odin: bool, app_len: int) {
	me := i32(posix.getpid())
	p := pid
	buf: [1024]u8
	for _ in 0 ..< 24 {
		if p <= 1 do break
		if p == me do return true, 0
		exe := dup_pid_exe(p, buf[:])
		if len(exe) > 0 {
			base := exe[strings.last_index_byte(exe, '/') + 1:]
			if p != pid && len(self_name) > 0 && base == self_name do return true, 0
			if app_len == 0 {
				if l := dup_app_label_for_path(exe); len(l) > 0 do app_len = copy(out_app, l)
			}
		}
		pp, _, ok := dup_pid_info(p)
		if !ok do break
		p = pp
	}
	return false, app_len
}

@(private = "file")
dup_self_name :: proc() -> string {
	if len(g_dup_self_exe) > 0 do return g_dup_self_exe
	buf: [1024]u8
	exe := dup_pid_exe(i32(posix.getpid()), buf[:])
	return strings.clone(exe[strings.last_index_byte(exe, '/') + 1:], context.temp_allocator)
}

@(private = "file")
dup_note :: proc(out: ^Dup_Live, pid: i32, self_name: string) {
	if pid <= 0 || pid == out.odin_pid || pid == out.other_pid do return
	app: [48]u8
	odin, n := dup_classify(pid, self_name, app[:])
	if odin {
		if out.odin_pid == 0 do out.odin_pid = pid
	} else if out.other_pid == 0 {
		out.other_pid = pid
		out.app_len = copy(out.app_buf[:], app[:n])
	}
}

// Who runs conversation `id` right now.
dup_scan_live :: proc(id: string) -> (out: Dup_Live) {
	if !dup_id_ok(id) do return
	self_name := dup_self_name()

	// Claude Code: one file per running process, naming its conversation.
	home := len(g_dup_claude_home) > 0 ? g_dup_claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
	dir := fmt.tprintf("%s/sessions", home)
	if ents, err := os.read_all_directory_by_path(dir, context.temp_allocator); err == nil {
		needle := fmt.tprintf(`"%s"`, id)
		for e in ents {
			if !strings.has_suffix(e.name, ".json") do continue
			data, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, e.name), context.temp_allocator)
			if rerr != nil || len(data) > 64 * 1024 || !strings.contains(string(data), needle) do continue
			v, perr := json.parse(data, allocator = context.temp_allocator)
			if perr != .None do continue
			o := v.(json.Object) or_continue
			if json_obj_str(o, "sessionId", "") != id do continue
			pid := i32(json_obj_i64(o, "pid", 0))
			if !dup_pid_alive(pid) do continue
			// A reused pid is another program: its start must match the file's.
			if started := json_obj_i64(o, "startedAt", 0); started > 0 {
				_, st, ok := dup_pid_info(pid)
				if !ok || abs(st - started / 1000) > 30 do continue
			}
			dup_note(&out, pid, self_name)
		}
	}

	// Every agent CLI: argv names the conversation.
	pids := make([]i32, 8192, context.temp_allocator)
	n := int(darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32))))
	me := i32(posix.getpid())
	args_buf := make([]u8, TERM_ARGS_MAX, context.temp_allocator)
	argv: [64]string
	for k in 0 ..< clamp(n, 0, len(pids)) {
		pid := pids[k]
		if pid <= 1 || pid == me || pid == out.odin_pid || pid == out.other_pid do continue
		_, argc := term_pid_argv(pid, args_buf, argv[:])
		if argc < 2 || !dup_argv_names(argv[:argc], id) do continue
		// A forked child that hasn't exec'd yet carries its parent's argv: the parent is the process.
		if pp, _, ok := dup_pid_info(pid); ok && pp > 1 {
			_, pargc := term_pid_argv(pp, args_buf, argv[:])
			if pargc >= 2 && dup_argv_names(argv[:pargc], id) do continue
		}
		dup_note(&out, pid, self_name)
	}
	return
}

// ── Rows ──────────────────────────────────────────────────────────────────────

dup_row_resume :: proc(a: ^Agent_Thread) -> string {
	if row_kind(a) != .Terminal || a.archived || len(row_resume_id(a)) == 0 || !dup_agent_resumes(row_term_agent(a)) || remote_agent_is(a) do return ""
	return row_resume_id(a)
}

// The row has (or had) a process: a daemon terminal or a pane open in this app.
@(private = "file")
dup_row_has_term :: proc(app: ^App_State, i: int) -> bool {
	a := &app.agents[i]
	return len(row_dterm_id(a)) > 0 || row_term(app, a) != nil
}

// A row other than `idx` that runs conversation `id` in Diri Odin. -1 = none.
dup_odin_twin :: proc(app: ^App_State, idx: int, id: string) -> int {
	if len(id) == 0 do return -1
	for i in 0 ..< app.agent_count {
		if i == idx || dup_row_resume(&app.agents[i]) != id do continue
		if dup_row_has_term(app, i) do return i
	}
	return -1
}

// Diri 1.0 import: a session already shown as a row is not added again.
dup_row_with_resume :: proc(app: ^App_State, id: string) -> bool {
	if len(id) == 0 do return false
	for i in 0 ..< app.agent_count do if dup_row_resume(&app.agents[i]) == id do return true
	return false
}

// One row per conversation id. Keeps the focused / visible / attached / daemon row (newest first),
// hides the rest. Hidden rows keep their terminals; nothing is ended.
dup_resume_reconcile :: proc(app: ^App_State) {
	changed := false
	done: [MAX_AGENTS]bool
	for i in 0 ..< app.agent_count {
		if done[i] do continue
		id := dup_row_resume(&app.agents[i])
		if len(id) == 0 {
			if td := row_terminal(&app.agents[i]); td != nil {
				changed |= td.dup_hidden
				td.dup_hidden, td.dup_copies = false, 0
			}
			continue
		}
		keeper, best := -1, -1
		best_ts: i64 = 0
		for j in i ..< app.agent_count {
			if dup_row_resume(&app.agents[j]) != id do continue
			done[j] = true
			td := row_terminal(&app.agents[j])
			score := 0
			if j == app.active_agent do score += 16
			if is_agent_visible(app, j) do score += 8
			if td.slot != nil do score += 4
			if td.dterm_id_len > 0 do score += 2
			if score > best || (score == best && app.agents[j].sort_ts > best_ts) {
				keeper, best, best_ts = j, score, app.agents[j].sort_ts
			}
		}
		for j in i ..< app.agent_count {
			if dup_row_resume(&app.agents[j]) != id do continue
			td := row_terminal(&app.agents[j])
			hide := j != keeper
			changed |= td.dup_hidden != hide
			td.dup_hidden = hide
			if hide do td.dup_copies = 0
		}
	}
	if changed do sbg_mark_dirty(app, false)
	dup_request_running(app)
}

// Hidden copies of `keeper`'s conversation that have a daemon terminal.
dup_extra_rows :: proc(app: ^App_State, keeper: int, out: []int, only_running := false) -> int {
	id := dup_row_resume(&app.agents[keeper])
	n := 0
	if len(id) == 0 do return 0
	for j in 0 ..< app.agent_count {
		if j == keeper || !row_dup_hidden(&app.agents[j]) || len(row_dterm_id(&app.agents[j])) == 0 do continue
		if dup_row_resume(&app.agents[j]) != id || n >= len(out) do continue
		if only_running && !dup_is_running(row_dterm_id(&app.agents[j])) do continue
		out[n] = j
		n += 1
	}
	return n
}

dup_is_running :: proc(dt: string) -> bool {
	for i in 0 ..< g_dup.running_n do if string(g_dup.running[i][:g_dup.running_len[i]]) == dt do return true
	return false
}

// Running copies come from the daemon's term_list, read off the main thread.
@(private = "file")
dup_request_running :: proc(app: ^App_State) {
	if len(g_dterm_sock) == 0 || g_dup.list_busy do return
	any_hidden := false
	for i in 0 ..< app.agent_count do if row_dup_hidden(&app.agents[i]) && len(row_dterm_id(&app.agents[i])) > 0 do any_hidden = true
	if !any_hidden {
		for i in 0 ..< app.agent_count {
			if td := row_terminal(&app.agents[i]); td != nil do td.dup_copies = 0
		}
		return
	}
	g_dup.list_busy = true
	diri_os_dispatch_async_bg(dup_list_work, dup_list_done, nil)
}

@(private = "file")
dup_list_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dup.list_reply = dterm_request(g_dterm_sock, `{"op":"term_list"}`, runtime.heap_allocator())
}

@(private = "file")
dup_list_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dup.list_busy = false
	dup_apply_running(&g_app, g_dup.list_reply)
	delete(g_dup.list_reply, runtime.heap_allocator())
	g_dup.list_reply = ""
	diri_os_request_render()
}

// Sets each shown row's dup_copies from a term_list reply: itself plus its hidden running copies.
dup_apply_running :: proc(app: ^App_State, reply: string) {
	running := make(map[string]bool, 16, context.temp_allocator)
	g_dup.running_n = 0
	if v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator); err == .None {
		if root, ok := v.(json.Object); ok {
			arr, _ := root["terms"].(json.Array)
			for e in arr {
				o := e.(json.Object) or_continue
				id := json_obj_str(o, "id", "")
				if !json_obj_bool(o, "running", false) || len(id) > 24 do continue
				running[id] = true
				if g_dup.running_n < MAX_AGENTS {
					g_dup.running_len[g_dup.running_n] = u8(copy(g_dup.running[g_dup.running_n][:], id))
					g_dup.running_n += 1
				}
			}
		}
	}
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		td := row_terminal(a)
		if td == nil do continue
		td.dup_copies = 0
		if td.dup_hidden || len(dup_row_resume(a)) == 0 do continue
		extras: [16]int
		n := dup_extra_rows(app, i, extras[:])
		c := 1
		for k in 0 ..< n {
			b := &app.agents[extras[k]]
			if row_dterm_id(b) in running do c += 1
		}
		if c > 1 do td.dup_copies = u8(min(c, 255))
	}
}

// Ends a daemon terminal the app has no pane for: attach, then Close.
dup_close_dterm :: proc(id: string) -> bool {
	if len(g_dterm_sock) == 0 || len(id) == 0 || len(id) > 24 || !dup_id_ok(id) do return false
	fd := diri_uds_connect(strings.clone_to_cstring(g_dterm_sock, context.temp_allocator))
	if fd < 0 do return false
	defer diri_fd_close(fd)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"term_attach","id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"cols":80,"rows":24}`)
	strings.write_byte(&sb, '\n')
	dterm_frame_write(&sb.buf, .Close, nil)
	return diri_fd_write_all(fd, raw_data(sb.buf[:]), i32(len(sb.buf))) == 0
}

// The shown row's "Close the other copies": ends every hidden running copy of its conversation.
dup_close_extras :: proc(app: ^App_State, keeper: int) {
	if keeper < 0 || keeper >= app.agent_count do return
	keep_id := strings.clone(agent_id(&app.agents[keeper]), context.temp_allocator)
	for {
		extras: [1]int
		k := find_agent_idx_by_id(app, keep_id)
		if k < 0 || dup_extra_rows(app, k, extras[:], only_running = true) == 0 do break
		j := extras[0]
		b := &app.agents[j]
		if row_term(app, b) != nil {
			row_release(app, b) // ends it in the daemon
		} else {
			_ = dup_close_dterm(row_dterm_id(b))
		}
		dtid := row_dterm_id(b)
		for i in 0 ..< g_dup.running_n do if string(g_dup.running[i][:g_dup.running_len[i]]) == dtid {
			g_dup.running_len[i] = 0 // ended
		}
		close_session_at(app, j, false)
	}
	if k := find_agent_idx_by_id(app, keep_id); k >= 0 {
		if td := row_terminal(&app.agents[k]); td != nil do td.dup_copies = 0
	}
	sbg_mark_dirty(app, false)
	diri_os_request_render()
}

// ── Spawn guard (ensure_terminal_spawned) ─────────────────────────────────────

// True: don't start a process for row `idx`. Either another row already runs the conversation
// (that row is shown next frame) or another app does (the pane turns read-only).
dup_resume_blocks_spawn :: proc(app: ^App_State, idx: int, resume_id: string) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	td := row_terminal(a)
	if td == nil || len(resume_id) == 0 || !dup_agent_resumes(td.agent) || !dup_id_ok(resume_id) do return false
	if td.dup_ext_pid > 0 {
		if dup_pid_alive(td.dup_ext_pid) do return true
		td.dup_ext_pid = 0 // it ended: look again
	}
	fresh := td.dterm_id_len == 0 // no daemon terminal yet: this would start a new process
	if fresh {
		if j := dup_odin_twin(app, idx, resume_id); j >= 0 {
			td.dup_hidden = true
			g_dup.redirect_len = copy(g_dup.redirect_buf[:], agent_id(&app.agents[j]))
			sbg_mark_dirty(app, false)
			diri_os_request_render()
			return true
		}
	}
	if d1h_row_attaches(a) do return false // the same live terminal, not a second process
	live := dup_scan_live(resume_id)
	// The other process may be a Diri 1.0 session this row doesn't know yet.
	if live.other_pid > 0 {
		if sid := d1h_sid_for_pid(d1h_dir(), live.other_pid); len(sid) > 0 && len(g_dterm_sock) > 0 {
			td.d1_sid_len = copy(td.d1_sid_buf[:], sid)
			return false
		}
	}
	// A row with a daemon terminal reattaches; its own process counts as Diri Odin's. It only
	// starts one when none runs, so it is held back when only another app runs the conversation.
	if live.other_pid > 0 && (fresh || live.odin_pid == 0) {
		td.dup_ext_pid = live.other_pid
		dup_view_open(a, resume_id, string(live.app_buf[:live.app_len]))
		return true
	}
	return false
}

// History "open as chat" on a conversation that runs somewhere: its terminal row instead (the
// focused row, or the read-only pane).
dup_resume_live_any :: proc(id: string) -> bool {
	if !dup_id_ok(id) do return false
	live := dup_scan_live(id)
	return live.odin_pid > 0 || live.other_pid > 0
}

// ── Read-only view ────────────────────────────────────────────────────────────

dup_view_find :: proc(agent_id: string) -> ^Dup_View {
	for &v in g_dup.views do if v.used && string(v.id_buf[:v.id_len]) == agent_id do return &v
	return nil
}

@(private = "file")
dup_lines_free :: proc(lines: ^[dynamic]Dup_Line) {
	for l in lines do delete(l.text)
	delete(lines^)
	lines^ = nil
}

@(private = "file")
dup_view_free :: proc(v: ^Dup_View) {
	if v.watch != 0 do diri_os_end_watch_stop(v.watch)
	if v.ts != nil do term_session_destroy(v.ts)
	dup_lines_free(&v.lines)
	delete(v.path)
	v^ = {} // gen 0: a job still running for this view is dropped when it lands
}

dup_view_free_for_test :: proc(v: ^Dup_View) {dup_view_free(v)}

dup_view_open :: proc(a: ^Agent_Thread, resume_id, app_label: string) {
	id := agent_id(a)
	v := dup_view_find(id)
	if v == nil {
		for &x in g_dup.views do if !x.used {
			v = &x
			break
		}
		if v == nil { // reuse the oldest slot
			dup_view_free(&g_dup.views[0])
			v = &g_dup.views[0]
		}
		v.used = true
		g_dup.gen_seq += 1
		v.gen = g_dup.gen_seq
		v.id_len = copy(v.id_buf[:], id)
	}
	v.app_len = copy(v.app_buf[:], app_label)
	v.ended = false
	v.agent = row_term_agent(a)
	v.resume_len = copy(v.resume_buf[:], resume_id)
	v.cwd_len = copy(v.cwd_buf[:], row_cwd(a))
	if v.ts == nil do v.ts = term_session_create(96, 30, g_app.dark_mode)
	v.stale = true
	dup_watch(v, row_dup_pid(a))
	if len(v.path) == 0 && !v.loading do dup_view_load(v)
}

// Watches the process and, once found, the transcript file.
@(private = "file")
dup_watch :: proc(v: ^Dup_View, pid: i32) {
	has_file := len(v.path) > 0
	if v.watch != 0 && v.watch_pid == pid && v.watch_file == has_file do return
	if v.watch != 0 do diri_os_end_watch_stop(v.watch)
	v.watch = diri_os_end_watch_start(pid, has_file ? strings.clone_to_cstring(v.path, context.temp_allocator) : nil, &v.fired)
	v.watch_pid, v.watch_file = pid, has_file
	if !dup_pid_alive(pid) do sync.atomic_or(&v.fired, 1) // gone before the watch
	if has_file do sync.atomic_or(&v.fired, 2) // written between the read and the watch
}

// The terminal the pane of row `a` shows while another app runs the conversation.
dup_view_term :: proc(a: ^Agent_Thread) -> ^Term_Session {
	if row_dup_pid(a) <= 0 do return nil
	v := dup_view_find(agent_id(a))
	return v != nil ? v.ts : nil
}

// ~/.claude/projects/<dir> for a cwd: every character but a letter or digit becomes '-'.
dup_claude_project_dir :: proc(cwd: string, allocator := context.temp_allocator) -> string {
	b := make([]u8, len(cwd), allocator)
	for c, i in transmute([]u8)cwd {
		ok := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		b[i] = ok ? c : '-'
	}
	return string(b)
}

@(private = "file")
dup_claude_home :: proc() -> string {
	return len(g_dup_claude_home) > 0 ? g_dup_claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
}

@(private = "file")
dup_codex_home :: proc() -> string {
	return len(g_dup_codex_home) > 0 ? g_dup_codex_home : fmt.tprintf("%s/.codex", os.get_env("HOME", context.temp_allocator))
}

// Where a conversation's transcript is. Claude: the cwd's project dir first, then every project
// dir (a session started in a worktree or another folder of the repo lives elsewhere). Codex: the
// rollout whose name ends in the id. "" with why = Not_Found / Unsupported.
dup_transcript_find :: proc(agent: Tui_Agent_Kind, id, cwd: string) -> (path: string, why: Dup_Why) {
	if !dup_id_ok(id) do return "", .Not_Found
	#partial switch agent {
	case .Claude:
		root := fmt.tprintf("%s/projects", dup_claude_home())
		if len(cwd) > 0 {
			p := fmt.tprintf("%s/%s/%s.jsonl", root, dup_claude_project_dir(strings.trim_right(cwd, "/")), id)
			if os.exists(p) do return p, .None
		}
		ents, err := os.read_all_directory_by_path(root, context.temp_allocator)
		if err != nil do return "", .Not_Found
		for e in ents {
			if e.type != .Directory do continue
			p := fmt.tprintf("%s/%s/%s.jsonl", root, e.name, id)
			if os.exists(p) do return p, .None
		}
		return "", .Not_Found
	case .Codex:
		files := make([dynamic]Transcript_File, 0, 64, context.temp_allocator)
		collect_jsonl_recursive(fmt.tprintf("%s/sessions", dup_codex_home()), 0, &files)
		suffix := fmt.tprintf("%s.jsonl", id)
		for f in files do if strings.has_suffix(f.path, suffix) do return f.path, .None
		return "", .Not_Found
	}
	return "", .Unsupported
}

// Appends a transcript's turns from byte `from` (a line start) to `out`, consecutive replies
// merged, at most DUP_MAX_MSGS kept. Returns the offset after the last complete line.
dup_read_transcript :: proc(path: string, agent: Tui_Agent_Kind, from: i64, out: ^[dynamic]Dup_Line) -> (end: i64, dropped: bool, ok: bool) {
	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, from) do return from, false, false
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	for {
		line, more := jsonl_reader_next(&r)
		if !more do break
		if len(line) == 0 do continue
		free_all(la.alloc)
		tl := agent == .Codex ? codex_parse_line(line, true, la.alloc) : claude_parse_line(line, true, la.alloc)
		if tl.kind != .Prompt && tl.kind != .Assistant do continue
		txt := strings.trim_space(tl.text)
		if len(txt) == 0 do continue
		dropped |= dup_lines_push(out, tl.kind == .Prompt, txt)
	}
	return r.line_end, dropped, true
}

// One turn onto `out`: a reply right after a reply joins it; the same prompt twice in a row
// (Codex logs it twice) is one. True when the oldest turn was dropped for room.
dup_lines_push :: proc(out: ^[dynamic]Dup_Line, user: bool, txt: string) -> (dropped: bool) {
	if n := len(out); n > 0 {
		last := &out[n - 1]
		if user && last.user && last.text == clip_utf8(txt, DUP_MSG_MAX_BYTES) do return
		if !user && !last.user {
			if len(last.text) < DUP_MSG_MAX_BYTES {
				merged := strings.concatenate({last.text, "\n\n", txt})
				delete(last.text)
				last.text = strings.clone(clip_utf8(merged, DUP_MSG_MAX_BYTES))
				delete(merged)
			}
			return
		}
	}
	if len(out) >= DUP_MAX_MSGS {
		delete(out[0].text)
		ordered_remove(out, 0)
		dropped = true
	}
	append(out, Dup_Line{user = user, text = strings.clone(clip_utf8(txt, DUP_MSG_MAX_BYTES))})
	return
}

Dup_Load_Job :: struct {
	view:    ^Dup_View,
	gen:     u32,
	agent:   Tui_Agent_Kind,
	id, cwd: string, // heap
	path:    string, // heap; "" = look it up
	from:    i64,
	known:   i64,    // file size at the last read: unchanged = nothing to do
	// result
	lines:   [dynamic]Dup_Line,
	end:     i64,
	size:    i64,
	why:     Dup_Why,
	dropped: bool,
	restart: bool,   // the file shrank (rewritten): lines replace the view's
	same:    bool,
}

// First load (lookup + whole transcript) or, once found, the lines appended since.
dup_view_load :: proc(v: ^Dup_View) {
	if v.loading do return
	job := new(Dup_Load_Job)
	job.view = v
	job.gen = v.gen
	job.agent = v.agent
	job.id = strings.clone(string(v.resume_buf[:v.resume_len]))
	job.cwd = strings.clone(string(v.cwd_buf[:v.cwd_len]))
	job.path = strings.clone(v.path)
	job.from = v.offset
	job.known = v.size
	v.loading = true
	if g_dup_sync_load {
		dup_load_run(job)
		dup_load_apply(job)
		return
	}
	diri_os_dispatch_async_bg(dup_load_work, dup_load_done, job)
}

dup_load_run :: proc(job: ^Dup_Load_Job) {
	if len(job.path) == 0 {
		p, why := dup_transcript_find(job.agent, job.id, job.cwd)
		if len(p) == 0 {
			job.why = why
			return
		}
		job.path = strings.clone(p)
		job.from, job.known = 0, -1
	}
	fi, err := os.stat(job.path, context.temp_allocator)
	if err != nil {
		job.why = .Unreadable
		return
	}
	job.size = fi.size
	if job.size == job.known {
		job.same = true
		job.end = job.from
		return
	}
	if job.size < job.from {
		job.restart = true
		job.from = 0
	}
	end, dropped, ok := dup_read_transcript(job.path, job.agent, job.from, &job.lines)
	if !ok {
		job.why = .Unreadable
		return
	}
	job.end, job.dropped = end, dropped
}

@(private = "file")
dup_load_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	dup_load_run((^Dup_Load_Job)(p))
}

@(private = "file")
dup_load_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	if dup_load_apply((^Dup_Load_Job)(p)) do diri_os_request_render()
}

// Lands a finished job on its view (main thread) and frees it. True when the view changed.
@(private = "file")
dup_load_apply :: proc(job: ^Dup_Load_Job) -> (changed: bool) {
	v := job.view
	if v.used && v.gen == job.gen {
		v.loading = false
		prev_why := v.why
		changed = job.restart
		if len(v.path) == 0 && len(job.path) > 0 do v.path = strings.clone(job.path)
		if job.restart {
			dup_lines_free(&v.lines)
			v.dropped = false
		}
		if !job.same && job.why == .None {
			added := false
			for l in job.lines {
				v.dropped |= dup_lines_push(&v.lines, l.user, l.text)
				added = true
			}
			v.dropped |= job.dropped
			v.offset, v.size = job.end, job.size
			changed |= added
		}
		v.why = job.why
		if v.why == .None && len(v.lines) == 0 do v.why = .No_Messages
		changed |= v.why != prev_why || len(v.lines) == 0
		if changed do v.stale = true
	}
	dup_lines_free(&job.lines)
	delete(job.id)
	delete(job.cwd)
	delete(job.path)
	free(job)
	return
}

// ── Per frame ─────────────────────────────────────────────────────────────────

dup_resume_tick :: proc(app: ^App_State) {
	g_dup.close_r = {}
	if app.agent_count != g_dup.last_count {
		g_dup.last_count = app.agent_count
		dup_resume_reconcile(app)
	}
	if g_dup.redirect_len > 0 {
		id := strings.clone(string(g_dup.redirect_buf[:g_dup.redirect_len]), context.temp_allocator)
		g_dup.redirect_len = 0
		if j := find_agent_idx_by_id(app, id); j >= 0 do select_agent(app, j)
	}
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		td := row_terminal(a)
		if td == nil || td.dup_ext_pid <= 0 || !is_agent_visible(app, i) do continue
		v := dup_view_find(agent_id(a))
		if v == nil do continue
		if sync.atomic_load(&v.fired) & 2 != 0 && !v.loading {
			if app.elapsed_sec < v.next_check { // written in bursts: at most twice a second
				diri_os_request_render_after(f64(v.next_check - app.elapsed_sec) * 1000 + 1)
			} else {
				v.next_check = app.elapsed_sec + 0.5
				sync.atomic_and(&v.fired, ~i32(2))
				dup_view_load(v)
				dup_watch(v, td.dup_ext_pid)
			}
		}
		if sync.atomic_load(&v.fired) & 1 == 0 || dup_pid_alive(td.dup_ext_pid) {
			if !v.watch_file && len(v.path) > 0 do dup_watch(v, td.dup_ext_pid)
			if v.stale || (v.ts != nil && v.fill_cols != v.ts.primary.cols) do dup_fill_term(app, v)
			continue
		}
		live := dup_scan_live(row_resume_id(a))
		if live.other_pid > 0 { // opened again elsewhere meanwhile
			td.dup_ext_pid = live.other_pid
			sync.atomic_and(&v.fired, ~i32(1))
			dup_watch(v, live.other_pid)
			v.app_len = copy(v.app_buf[:], string(live.app_buf[:live.app_len]))
			v.stale = true
			continue
		}
		v.ended = true
		if g_dup_no_start do continue
		// It ended: the conversation goes on here.
		td.dup_ext_pid = 0
		dup_view_free(v)
		_ = ensure_terminal_spawned(app, i)
		diri_os_request_render()
	}
}

// Writes the conversation into the pane's terminal: prompts after "> ", replies as they are, and
// last one dim line about where it runs.
@(private = "file")
dup_fill_term :: proc(app: ^App_State, v: ^Dup_View) {
	old := v.ts
	if old == nil do return
	ts := term_session_create(old.primary.cols, old.primary.rows, app.dark_mode)
	back := old.scroll_offset
	ts.cursor_visible = false
	sb := strings.builder_make(context.temp_allocator)
	loc := app.locale
	// Lines break between words at the pane's width; control characters never get through.
	put :: proc(sb: ^strings.Builder, txt: string, cols: int, at := 0) {
		col := at
		text := txt
		for word in strings.split_after_iterator(&text, " ") {
			w := 0
			for r in word {
				if r == '\n' do break
				w += term_rune_width(r)
			}
			if word[len(word) - 1] == ' ' do w -= 1
			if col > 0 && col + w > cols {
				strings.write_string(sb, "\r\n")
				col = 0
			}
			for r in word {
				switch {
				case r == '\n':
					strings.write_string(sb, "\r\n")
					col = 0
				case r == '\t':
					strings.write_string(sb, "    ")
					col += 4
				case r < 0x20 || (r >= 0x7f && r < 0xa0):
				case r == ' ' && col >= cols: // the break takes the space's place
				case:
					strings.write_rune(sb, r)
					col += term_rune_width(r)
					if col > cols do col -= cols // a word longer than a line
				}
			}
		}
	}
	cols := ts.primary.cols
	if v.dropped do fmt.sbprintf(&sb, "\x1b[2m%s\x1b[0m\r\n\r\n", fmt.tprintf(dstr(loc, .Older), len(v.lines)))
	for l in v.lines {
		strings.write_string(&sb, l.user ? "\x1b[1m> " : "")
		put(&sb, l.text, cols, l.user ? 2 : 0)
		strings.write_string(&sb, "\x1b[0m\r\n\r\n")
	}
	if len(v.lines) == 0 && !v.loading && (v.why != .None || v.size > 0) {
		strings.write_string(&sb, "\x1b[2m")
		put(&sb, dup_why_text(loc, v), cols)
		strings.write_string(&sb, "\x1b[0m\r\n\r\n")
	}
	where_ := string(v.app_buf[:v.app_len])
	strings.write_string(&sb, "\x1b[2m")
	put(&sb, len(where_) > 0 ? fmt.tprintf(dstr(loc, .Running_In), where_) : dstr(loc, .Running_Elsewhere), cols)
	strings.write_string(&sb, "\x1b[0m\x1b[?25l")
	term_feed(ts, transmute([]u8)strings.to_string(sb), app.elapsed_sec)
	ts.scroll_offset = back > 0 ? clamp(back, 0, len(ts.sb_lines)) : back
	v.ts = ts
	term_session_destroy(old)
	v.stale = false
	v.fill_cols = cols
}

dup_resume_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
	if g_dup.close_r.w > 0 && rect_contains(g_dup.close_r, x, y) {
		dup_close_extras(app, g_dup.close_agent)
		return true
	}
	return false
}

// ── Drawing ───────────────────────────────────────────────────────────────────

Dup_Str :: enum u8 {
	Running_In,        // "Running in %s. …" (the app)
	Running_Elsewhere,
	Not_Found,         // "… No file for it in %s."
	Unreadable,
	Unsupported,       // "… %s transcripts can't be read here."
	No_Messages,
	Older,             // "Showing the last %d messages."
	Copies,            // "%d copies of this conversation are running"
	Close_Other,
	Close_Others,      // "Close the other %d"
}

DUP_STRINGS := [Locale][Dup_Str]string{
	.EN = {
		.Running_In = "Running in %s. When it ends there, it continues here.",
		.Running_Elsewhere = "Running in another app. When it ends there, it continues here.",
		.Not_Found = "Couldn't find this conversation's history. No file for it in %s.",
		.Unreadable = "Couldn't find this conversation's history. Its file can't be read.",
		.Unsupported = "Couldn't find this conversation's history. %s transcripts can't be read here.",
		.No_Messages = "No messages in this conversation yet.",
		.Older = "Showing the last %d messages.",
		.Copies = "%d copies of this conversation are running.",
		.Close_Other = "Close the other copy",
		.Close_Others = "Close the other %d copies",
	},
	.ES = {
		.Running_In = "En marcha en %s. Cuando termine allí, continuará aquí.",
		.Running_Elsewhere = "En marcha en otra app. Cuando termine allí, continuará aquí.",
		.Not_Found = "No se encontró el historial de esta conversación. No hay ningún archivo en %s.",
		.Unreadable = "No se encontró el historial de esta conversación. Su archivo no se puede leer.",
		.Unsupported = "No se encontró el historial de esta conversación. Aquí no se pueden leer transcripciones de %s.",
		.No_Messages = "Esta conversación aún no tiene mensajes.",
		.Older = "Se muestran los últimos %d mensajes.",
		.Copies = "Hay %d copias de esta conversación en marcha.",
		.Close_Other = "Cerrar la otra copia",
		.Close_Others = "Cerrar las otras %d copias",
	},
	.ZH = {
		.Running_In = "正在 %s 中运行。在那里结束后会在此继续。",
		.Running_Elsewhere = "正在其他应用中运行。在那里结束后会在此继续。",
		.Not_Found = "找不到此对话的记录。%s 中没有它的文件。",
		.Unreadable = "找不到此对话的记录。它的文件无法读取。",
		.Unsupported = "找不到此对话的记录。此处无法读取 %s 的记录。",
		.No_Messages = "此对话还没有消息。",
		.Older = "显示最近 %d 条消息。",
		.Copies = "此对话有 %d 个副本正在运行。",
		.Close_Other = "关闭另一个",
		.Close_Others = "关闭其他 %d 个",
	},
	.JA = {
		.Running_In = "%s で実行中です。あちらが終了すると、ここで続きを再開します。",
		.Running_Elsewhere = "別のアプリで実行中です。あちらが終了すると、ここで続きを再開します。",
		.Not_Found = "この会話の履歴が見つかりませんでした。%s にファイルがありません。",
		.Unreadable = "この会話の履歴が見つかりませんでした。ファイルを読み込めません。",
		.Unsupported = "この会話の履歴が見つかりませんでした。%s のログはここでは読み込めません。",
		.No_Messages = "この会話にはまだメッセージがありません。",
		.Older = "直近 %d 件のメッセージを表示しています。",
		.Copies = "この会話のコピーが %d 件実行中です。",
		.Close_Other = "もう一方を閉じる",
		.Close_Others = "ほかの %d 件を閉じる",
	},
	.KO = {
		.Running_In = "%s에서 실행 중입니다. 그쪽에서 끝나면 여기서 이어집니다.",
		.Running_Elsewhere = "다른 앱에서 실행 중입니다. 그쪽에서 끝나면 여기서 이어집니다.",
		.Not_Found = "이 대화의 기록을 찾을 수 없습니다. %s에 파일이 없습니다.",
		.Unreadable = "이 대화의 기록을 찾을 수 없습니다. 파일을 읽을 수 없습니다.",
		.Unsupported = "이 대화의 기록을 찾을 수 없습니다. 여기서는 %s 기록을 읽을 수 없습니다.",
		.No_Messages = "이 대화에는 아직 메시지가 없습니다.",
		.Older = "최근 메시지 %d개를 표시합니다.",
		.Copies = "이 대화의 사본 %d개가 실행 중입니다.",
		.Close_Other = "다른 사본 닫기",
		.Close_Others = "다른 사본 %d개 닫기",
	},
}

dstr :: proc(loc: Locale, id: Dup_Str) -> string {
	return DUP_STRINGS[loc][id]
}

DUP_BAND_H :: f32(40)

// Where the terminal of row `ai` goes: below the copies band when there is one.
dup_resume_grid_rect :: proc(app: ^App_State, ai: int, vp: Rect) -> Rect {
	if ai >= 0 && ai < app.agent_count && row_dup_copies(&app.agents[ai]) > 1 && vp.h > DUP_BAND_H * 3 {
		return Rect{vp.x, vp.y + DUP_BAND_H, vp.w, vp.h - DUP_BAND_H}
	}
	return vp
}

dup_resume_pane :: proc(dl: ^Draw_List, app: ^App_State, ai: int, vp: Rect, th: ^Theme) -> (grid: Rect) {
	grid = dup_resume_grid_rect(app, ai, vp)
	if grid.y > vp.y {
		dup_draw_copies_band(dl, app, ai, Rect{vp.x, vp.y, vp.w, DUP_BAND_H}, th)
	}
	return
}

@(private = "file")
dup_button :: proc(dl: ^Draw_List, r: Rect, label: string, enabled: bool, th: ^Theme) {
	hov := enabled && rect_contains(r, g_tip.mx, g_tip.my)
	if enabled {
		draw_ff_button(dl, r, label, .Outline, th, .Compact, hov, false, false)
	} else {
		draw_rect(dl, r, Color{0, 0, 0, 0}, r.h * 0.5, th.border, 1.0)
		draw_text_center(dl, label, r, size_metrics(.Compact).body_pt - 0.5, th.text_muted, .Regular)
	}
}

@(private = "file")
dup_draw_copies_band :: proc(dl: ^Draw_List, app: ^App_State, ai: int, band: Rect, th: ^Theme) {
	loc := app.locale
	n := row_dup_copies(&app.agents[ai])
	label := n == 2 ? dstr(loc, .Close_Other) : fmt.tprintf(dstr(loc, .Close_Others), n - 1)
	pt: f32 = 12.5
	bw := measure_text(label, pt, .Regular) + 24
	bh: f32 = 26
	br := Rect{band.x + band.w - 12 - bw, band.y + (band.h - bh) * 0.5, bw, bh}
	draw_rect(dl, Rect{band.x, band.y + band.h - 1, band.w, 1}, th.border)
	draw_text_ellipsized(dl, fmt.tprintf(dstr(loc, .Copies), n), band.x + 16, band, max(0, br.x - band.x - 28), pt, th.text_secondary, .Regular)
	dup_button(dl, br, label, true, th)
	g_dup.close_r = br
	g_dup.close_agent = ai
}

@(private = "file")
dup_why_text :: proc(loc: Locale, v: ^Dup_View) -> string {
	switch v.why {
	case .None, .No_Messages:
		return dstr(loc, .No_Messages)
	case .Not_Found:
		return fmt.tprintf(dstr(loc, .Not_Found), v.agent == .Codex ? "~/.codex/sessions" : "~/.claude/projects")
	case .Unreadable:
		return dstr(loc, .Unreadable)
	case .Unsupported:
		return fmt.tprintf(dstr(loc, .Unsupported), tui_agent_display_name(v.agent))
	}
	return ""
}
