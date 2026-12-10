package diri

// One live process per conversation.
//
// A Claude / Codex / Gemini conversation id may run in at most one process: two processes resuming
// the same id append to the same transcript and fork or corrupt it. Before a terminal row starts
// `claude --resume <id>` (ensure_terminal_spawned) this file checks who already runs <id>:
//   - another Diri Odin row with a daemon terminal for it: that row is shown instead;
//   - a process outside Diri Odin (Diri 1.0, a Terminal tab): nothing starts. The pane shows the
//     transcript read-only, a line saying where it is open, and Continue here, which works once that
//     process has ended.
// Live = a Claude session file (~/.claude/sessions/<pid>.json, checked against the process start
// time) or a process whose argv carries the id after --resume / --session-id / resume. Processes
// under this app or its daemon (same executable name) count as Diri Odin's own.
//
// Sidebar: rows are deduplicated by conversation id (dup_resume_reconcile, run when the row count
// changes). One row stays; the others are hidden, never ended. When more than one of them runs,
// the shown row's pane says how many copies run and offers to close the others.
//
// Cost: the scan runs only when a resume would start (a click), ~1 ms per 100 processes. A
// read-only pane on screen checks its process with kill(pid, 0) once a second. Nothing per frame
// otherwise beyond an int compare.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/darwin"
import "core:sys/posix"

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
	next_check: f32,
	ended:      bool, // nothing outside runs the conversation any more: Continue here works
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
	back:       f32,    // scrolled up from the newest turn, in points (0 = follows new turns)
	heights:    [dynamic]f32, // per turn at h_w; -1 = not measured
	h_w:        f32,
	body_r:     Rect,   // last drawn transcript area (wheel events)
	drawn:      u64,    // g_dup.frame it was last drawn in
}

Dup_State :: struct {
	views:        [DUP_MAX_VIEWS]Dup_View,
	last_count:   int,
	redirect_buf: [64]u8, // a row to show instead of the one that was about to start a copy
	redirect_len: int,
	cont_r:       Rect, // last frame's Continue here (read-only pane)
	cont_agent:   int,
	close_r:      Rect, // last frame's Close the other copy (copies band)
	close_agent:  int,
	list_busy:    bool,
	list_reply:   string, // heap, filled by the background term_list
	running:      [MAX_AGENTS][24]u8, // daemon terminals the last term_list said run
	running_len:  [MAX_AGENTS]u8,
	running_n:    int,
	gen_seq:      u32,
	frame:        u64,
}

g_dup: Dup_State
g_dup_claude_home: string // tests: where ~/.claude lives
g_dup_self_exe: string    // tests: executable name that counts as Diri Odin's own
g_dup_codex_home: string  // tests: where ~/.codex lives
g_dup_sync_load: bool     // tests: transcript loads run inline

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
dup_argv_names :: proc(argv: []string, id: string) -> bool {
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

@(private = "file")
dup_pid_info :: proc(pid: i32) -> (ppid: i32, start: i64, ok: bool) {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return
	return i32(bi.pbi_ppid), i64(bi.pbi_start_tvsec), true
}

@(private = "file")
dup_pid_exe :: proc(pid: i32, buf: []u8) -> string {
	n := darwin.proc_pidpath(posix.pid_t(pid), raw_data(buf), u32(len(buf)))
	return n > 0 ? string(buf[:n]) : ""
}

dup_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 do return false
	r := posix.kill(posix.pid_t(pid), posix.Signal(0))
	return r == .OK || posix.errno() == .EPERM
}

// "Diri 1.0" for Diri 1.0's bundle, else the bundle name ("Terminal"); "" when not in an app.
dup_app_label_for_path :: proc(path: string) -> string {
	i := strings.index(path, ".app/")
	if i < 0 do return ""
	s := strings.last_index_byte(path[:i], '/')
	name := path[s + 1:i]
	low := strings.to_lower(name, context.temp_allocator)
	if low == "diri" || low == "dirijor" do return "Diri 1.0"
	return name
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

@(private = "file")
dup_row_resume :: proc(a: ^Agent_Thread) -> string {
	if a.kind != .Terminal || a.archived || a.term_resume_len == 0 || !dup_agent_resumes(a.term_agent) || remote_agent_is(a) do return ""
	return string(a.term_resume_buf[:a.term_resume_len])
}

// The row has (or had) a process: a daemon terminal or a pane open in this app.
@(private = "file")
dup_row_has_term :: proc(app: ^App_State, i: int) -> bool {
	a := &app.agents[i]
	return a.dterm_id_len > 0 || (a.term_slot >= 0 && a.term_slot < MAX_TERM_SESSIONS && app.terms[a.term_slot] != nil)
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
			if app.agents[i].dup_hidden {
				app.agents[i].dup_hidden = false
				changed = true
			}
			app.agents[i].dup_copies = 0
			continue
		}
		keeper, best := -1, -1
		best_ts: i64 = 0
		for j in i ..< app.agent_count {
			if dup_row_resume(&app.agents[j]) != id do continue
			done[j] = true
			score := 0
			if j == app.active_agent do score += 16
			if is_agent_visible(app, j) do score += 8
			if app.agents[j].term_slot >= 0 do score += 4
			if app.agents[j].dterm_id_len > 0 do score += 2
			if score > best || (score == best && app.agents[j].sort_ts > best_ts) {
				keeper, best, best_ts = j, score, app.agents[j].sort_ts
			}
		}
		for j in i ..< app.agent_count {
			if dup_row_resume(&app.agents[j]) != id do continue
			hide := j != keeper
			if app.agents[j].dup_hidden != hide {
				app.agents[j].dup_hidden = hide
				changed = true
			}
			if hide do app.agents[j].dup_copies = 0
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
		if j == keeper || !app.agents[j].dup_hidden || app.agents[j].dterm_id_len == 0 do continue
		if dup_row_resume(&app.agents[j]) != id || n >= len(out) do continue
		if only_running && !dup_is_running(string(app.agents[j].dterm_id_buf[:app.agents[j].dterm_id_len])) do continue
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
	for i in 0 ..< app.agent_count do if app.agents[i].dup_hidden && app.agents[i].dterm_id_len > 0 do any_hidden = true
	if !any_hidden {
		for i in 0 ..< app.agent_count do app.agents[i].dup_copies = 0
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
		a.dup_copies = 0
		if a.dup_hidden || len(dup_row_resume(a)) == 0 do continue
		extras: [16]int
		n := dup_extra_rows(app, i, extras[:])
		c := 1
		for k in 0 ..< n {
			b := &app.agents[extras[k]]
			if string(b.dterm_id_buf[:b.dterm_id_len]) in running do c += 1
		}
		if c > 1 do a.dup_copies = u8(min(c, 255))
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
		if b.term_slot >= 0 && b.term_slot < MAX_TERM_SESSIONS && app.terms[b.term_slot] != nil {
			term_session_destroy(app.terms[b.term_slot]) // ends it in the daemon
			app.terms[b.term_slot] = nil
			b.term_slot = -1
		} else {
			_ = dup_close_dterm(string(b.dterm_id_buf[:b.dterm_id_len]))
		}
		dtid := string(b.dterm_id_buf[:b.dterm_id_len])
		for i in 0 ..< g_dup.running_n do if string(g_dup.running[i][:g_dup.running_len[i]]) == dtid {
			g_dup.running_len[i] = 0 // ended
		}
		close_session_at(app, j, false)
	}
	if k := find_agent_idx_by_id(app, keep_id); k >= 0 do app.agents[k].dup_copies = 0
	sbg_mark_dirty(app, false)
	diri_os_request_render()
}

// ── Spawn guard (ensure_terminal_spawned) ─────────────────────────────────────

// True: don't start a process for row `idx`. Either another row already runs the conversation
// (that row is shown next frame) or another app does (the pane turns read-only).
dup_resume_blocks_spawn :: proc(app: ^App_State, idx: int, resume_id: string) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	if len(resume_id) == 0 || !dup_agent_resumes(a.term_agent) || !dup_id_ok(resume_id) do return false
	if a.dup_ext_pid > 0 {
		if dup_pid_alive(a.dup_ext_pid) do return true
		if v := dup_view_find(agent_id(a)); v != nil && !v.ended do return true // Continue here decides
		a.dup_ext_pid = 0
	}
	fresh := a.dterm_id_len == 0 // no daemon terminal yet: this would start a new process
	if fresh {
		if j := dup_odin_twin(app, idx, resume_id); j >= 0 {
			a.dup_hidden = true
			g_dup.redirect_len = copy(g_dup.redirect_buf[:], agent_id(&app.agents[j]))
			sbg_mark_dirty(app, false)
			diri_os_request_render()
			return true
		}
	}
	live := dup_scan_live(resume_id)
	// A row with a daemon terminal reattaches; its own process counts as Diri Odin's. It only
	// starts one when none runs, so it is held back when only another app runs the conversation.
	if live.other_pid > 0 && (fresh || live.odin_pid == 0) {
		a.dup_ext_pid = live.other_pid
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
	dup_lines_free(&v.lines)
	delete(v.heights)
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
	v.agent = a.term_agent
	v.resume_len = copy(v.resume_buf[:], resume_id)
	v.cwd_len = copy(v.cwd_buf[:], string(a.term_cwd_buf[:a.term_cwd_len]))
	if len(v.path) == 0 && !v.loading do dup_view_load(v)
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
			clear(&v.heights)
			v.dropped = false
		}
		if !job.same && job.why == .None {
			added := false
			for l in job.lines {
				before := len(v.lines)
				last := before > 0 ? len(v.lines[before - 1].text) : 0
				if dup_lines_push(&v.lines, l.user, l.text) {
					v.dropped = true
					if len(v.heights) > 0 do ordered_remove(&v.heights, 0)
				}
				// A reply that grew is measured again.
				if len(v.lines) == before && before > 0 && len(v.lines[before - 1].text) != last && before - 1 < len(v.heights) do v.heights[before - 1] = -1
				added = true
			}
			v.dropped |= job.dropped
			v.offset, v.size = job.end, job.size
			changed |= added
		}
		v.why = job.why
		if v.why == .None && len(v.lines) == 0 do v.why = .No_Messages
		changed |= v.why != prev_why || len(v.lines) == 0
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
	g_dup.cont_r, g_dup.close_r = {}, {}
	if app.agent_count != g_dup.last_count {
		g_dup.last_count = app.agent_count
		dup_resume_reconcile(app)
	}
	if g_dup.redirect_len > 0 {
		id := strings.clone(string(g_dup.redirect_buf[:g_dup.redirect_len]), context.temp_allocator)
		g_dup.redirect_len = 0
		if j := find_agent_idx_by_id(app, id); j >= 0 do select_agent(app, j)
	}
	g_dup.frame += 1
	// Read-only panes on screen, once a second: new lines in the transcript (read off the main
	// thread), and has the other process ended?
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.dup_ext_pid <= 0 || !is_agent_visible(app, i) do continue
		v := dup_view_find(agent_id(a))
		if v == nil do continue
		if app.elapsed_sec < v.next_check {
			diri_os_request_render_after(f64(v.next_check - app.elapsed_sec) * 1000 + 1)
			continue
		}
		v.next_check = app.elapsed_sec + 1
		diri_os_request_render_after(1001)
		dup_view_load(v)
		if v.ended || dup_pid_alive(a.dup_ext_pid) do continue
		live := dup_scan_live(string(a.term_resume_buf[:a.term_resume_len]))
		if live.other_pid > 0 {
			a.dup_ext_pid = live.other_pid
		} else {
			v.ended = true
		}
	}
}

// "Continue here": the other process has ended; start the conversation in this pane.
dup_continue_here :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	v := dup_view_find(agent_id(a))
	if v == nil || !v.ended do return
	a.dup_ext_pid = 0
	dup_view_free(v)
	_ = ensure_terminal_spawned(app, idx) // checks again: blocked again if it opened elsewhere meanwhile
	diri_os_request_render()
}

dup_resume_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
	if g_dup.cont_r.w > 0 && rect_contains(g_dup.cont_r, x, y) {
		dup_continue_here(app, g_dup.cont_agent)
		return true
	}
	if g_dup.close_r.w > 0 && rect_contains(g_dup.close_r, x, y) {
		dup_close_extras(app, g_dup.close_agent)
		return true
	}
	return false
}

// Wheel over a read-only transcript. dy > 0 shows older turns.
dup_resume_scroll :: proc(app: ^App_State, x, y, dy: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
	for &v in g_dup.views {
		if !v.used || v.drawn + 1 < g_dup.frame || !rect_contains(v.body_r, x, y) do continue
		v.back = max(0, v.back + dy)
		sm := size_metrics(app.size_tier)
		// Not past the oldest turn: measure up to where the scroll would reach.
		total := DUP_PAD_BOTTOM + DUP_PAD_TOP
		for i := len(v.lines) - 1; i >= 0; i -= 1 {
			total += dup_line_h(&v, i, v.h_w, sm)
			if total >= v.back + v.body_r.h do break
		}
		if v.dropped do total += DUP_OLDER_H
		v.back = clamp(v.back, 0, max(0, total - v.body_r.h))
		diri_os_request_render()
		return true
	}
	return false
}

// ── Drawing ───────────────────────────────────────────────────────────────────

Dup_Str :: enum u8 {
	Running_In,        // "Running in %s"
	Running_Elsewhere,
	Ended_In,          // "Ended in %s"
	Ended_Elsewhere,
	Continue_Here,
	Loading,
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
		.Running_In = "Running in %s",
		.Running_Elsewhere = "Running in another app",
		.Ended_In = "Ended in %s",
		.Ended_Elsewhere = "Ended in the other app",
		.Continue_Here = "Continue here",
		.Loading = "Loading…",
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
		.Running_In = "En marcha en %s",
		.Running_Elsewhere = "En marcha en otra app",
		.Ended_In = "Terminada en %s",
		.Ended_Elsewhere = "Terminada en la otra app",
		.Continue_Here = "Continuar aquí",
		.Loading = "Cargando…",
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
		.Running_In = "正在 %s 中运行",
		.Running_Elsewhere = "正在其他应用中运行",
		.Ended_In = "已在 %s 中结束",
		.Ended_Elsewhere = "已在其他应用中结束",
		.Continue_Here = "在此继续",
		.Loading = "正在载入…",
		.Not_Found = "找不到此对话的记录。%s 中没有它的文件。",
		.Unreadable = "找不到此对话的记录。它的文件无法读取。",
		.Unsupported = "找不到此对话的记录。此处无法读取 %s 的记录。",
		.No_Messages = "此对话还没有消息。",
		.Older = "显示最近 %d 条消息。",
		.Copies = "此对话有 %d 个副本正在运行。",
		.Close_Other = "关闭另一个",
		.Close_Others = "关闭其他 %d 个",
	},
}

dstr :: proc(loc: Locale, id: Dup_Str) -> string {
	return DUP_STRINGS[loc][id]
}

DUP_BAND_H :: f32(40)

// The pane of terminal row `ai`. handled = the read-only view was drawn (no terminal). Otherwise
// `grid` is where the terminal goes (below the copies band when there is one).
dup_resume_pane :: proc(dl: ^Draw_List, app: ^App_State, ai: int, vp: Rect, th: ^Theme) -> (grid: Rect, handled: bool) {
	grid = vp
	if ai < 0 || ai >= app.agent_count do return
	a := &app.agents[ai]
	if a.dup_ext_pid > 0 {
		if v := dup_view_find(agent_id(a)); v != nil {
			dup_draw_view(dl, app, ai, v, vp, th)
			return vp, true
		}
	}
	if a.dup_copies > 1 && vp.h > DUP_BAND_H * 3 {
		dup_draw_copies_band(dl, app, ai, Rect{vp.x, vp.y, vp.w, DUP_BAND_H}, th)
		grid = Rect{vp.x, vp.y + DUP_BAND_H, vp.w, vp.h - DUP_BAND_H}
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
	n := int(app.agents[ai].dup_copies)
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

DUP_PAD_TOP :: f32(20)
DUP_PAD_BOTTOM :: f32(20)
DUP_OLDER_H :: f32(36)
DUP_USER_LH :: f32(20)

// Height of turn `i` at column width `col_w`, cached until the width changes.
@(private = "file")
dup_line_h :: proc(v: ^Dup_View, i: int, col_w: f32, sm: Size_Metrics) -> f32 {
	if v.h_w != col_w {
		clear(&v.heights)
		v.h_w = col_w
	}
	for len(v.heights) < len(v.lines) do append(&v.heights, -1)
	if v.heights[i] >= 0 do return v.heights[i]
	l := v.lines[i]
	h: f32
	if l.user {
		_, th_h := user_text_measure(l.text, max(60.0, user_bubble_max_w(col_w) - 28.0), sm.body_pt, DUP_USER_LH)
		h = th_h + 18.0 + USER_TURN_GAP
	} else {
		th: Theme
		h = words_layout_or_draw_metal(nil, l.text, false, 0, 0, col_w, sm, &th, false, "", "", -1, -1, true) + 8.0 + USER_TURN_GAP
	}
	v.heights[i] = h
	return h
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

@(private = "file")
dup_draw_view :: proc(dl: ^Draw_List, app: ^App_State, ai: int, v: ^Dup_View, vp: Rect, th: ^Theme) {
	loc := app.locale
	where_ := string(v.app_buf[:v.app_len])
	line: string
	if v.ended {
		line = len(where_) > 0 ? fmt.tprintf(dstr(loc, .Ended_In), where_) : dstr(loc, .Ended_Elsewhere)
	} else {
		line = len(where_) > 0 ? fmt.tprintf(dstr(loc, .Running_In), where_) : dstr(loc, .Running_Elsewhere)
	}
	pt: f32 = 12.5
	bh: f32 = 28
	cont := dstr(loc, .Continue_Here)
	bw := measure_text(cont, pt, .Regular) + 28
	band := Rect{vp.x, vp.y + vp.h - TERM_END_BAND_H, vp.w, TERM_END_BAND_H}
	draw_rect(dl, Rect{band.x, band.y, band.w, 1}, th.border)
	br := Rect{band.x + band.w - 12 - bw, band.y + (band.h - bh) * 0.5, bw, bh}
	draw_text_ellipsized(dl, line, band.x + 16, band, max(0, br.x - band.x - 28), pt, th.text_secondary, .Regular)
	dup_button(dl, br, cont, v.ended, th)
	if v.ended {
		g_dup.cont_r = br
		g_dup.cont_agent = ai
	}

	// Transcript, newest at the bottom, read-only, drawn like the chat: prompts in bubbles on the
	// right, replies as Markdown on the column.
	body := Rect{vp.x, vp.y, vp.w, max(0, band.y - vp.y)}
	v.body_r = body
	v.drawn = g_dup.frame
	col_x, col_w := chat_lane_column(body.x, body.w, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
	if col_w < 80 do return
	old := clip_push(dl, body)
	defer dl.clip = old
	if len(v.lines) == 0 {
		msg := v.loading || (v.why == .None && v.size == 0) ? dstr(loc, .Loading) : dup_why_text(loc, v)
		if measure_text(msg, pt, .Regular) <= col_w {
			draw_text_center(dl, msg, Rect{body.x, body.y + body.h * 0.5 - 10, body.w, 20}, pt, th.text_muted, .Regular)
		} else {
			_ = draw_text_wrapped(dl, msg, col_x, body.y + body.h * 0.5 - 18, col_w, pt, 18, th.text_muted, .Regular)
		}
		return
	}
	sm := size_metrics(app.size_tier)
	if v.h_w != col_w do v.back = 0 // reflowed: back to the newest turn
	y := body.y + body.h - DUP_PAD_BOTTOM + v.back
	max_bw := user_bubble_max_w(col_w)
	i := len(v.lines) - 1
	for ; i >= 0; i -= 1 {
		h := dup_line_h(v, i, col_w, sm)
		top := y - h
		if top > body.y + body.h {
			y = top
			continue
		}
		if y < body.y do break
		l := v.lines[i]
		if l.user {
			used_w, th_h := user_text_measure(l.text, max(60.0, max_bw - 28.0), sm.body_pt, DUP_USER_LH)
			bub_w := min(max_bw, max(used_w + 28.0, 56.0))
			r := Rect{col_x + col_w - bub_w, top, bub_w, th_h + 18.0}
			draw_surface(dl, r, 2, USER_BUBBLE_R, th, 0)
			u_clip := clip_push(dl, r)
			_, _ = user_text_layout(dl, l.text, r.x + 14, r.y + 9, max(60.0, max_bw - 28.0), sm.body_pt, DUP_USER_LH, th.text, th)
			dl.clip = u_clip
		} else {
			_ = words_layout_or_draw_metal(dl, l.text, false, col_x, top, col_w, sm, th, false, "", "", -1, -1, true)
		}
		y = top
	}
	if i < 0 && v.dropped && y - DUP_OLDER_H >= body.y - DUP_OLDER_H {
		draw_text(dl, fmt.tprintf(dstr(loc, .Older), len(v.lines)), col_x, y - DUP_OLDER_H + 14, 12, th.text_muted, .Regular)
	}
}
