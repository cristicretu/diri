package diri

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"

// Sessions from Diri 1.0 that haven't been opened in Odin yet, on the phone. The app keeps them in
// diri1_rows.json (diri1_rows.odin) and starts one when its row is opened. Here the same file gives
// the rows, and opening one on the phone does what opening it on the Mac does, with or without the
// app: the same id, the same launch settings, 1.0's own terminal while the session still runs there,
// and never a second process for a conversation. From then on it is an ordinary terminal.
//
// Looking at the list, reading a screen or marking a row starts nothing. Streaming, sizing and typing
// do: that is what showing it on the phone asks for.

PHONE_WHY_TWIN :: "This conversation is already open in another session in Diri."

Phone_D1 :: struct {
	id, cwd, project, title, resume, parent, sid, launch: string, // `launch` is the entry's settings as JSON
	agent: Tui_Agent_Kind,
	ts:    i64,
}

@(private = "file")
g_open_mu: sync.Mutex // one start at a time, so two requests can't both find nothing running

// The phone's id for an entry: the row's, as the app makes it.
@(private = "file")
entry_id :: proc(r: ^D1_Row) -> string {
	return len(r.host) > 0 ? strings.concatenate({REMOTE_ID_PREFIX, d1_term_id(r.h)}, context.temp_allocator) : d1_term_id(r.h)
}

@(private = "file")
parent_id :: proc(d: ^D1_Rows, r: ^D1_Row) -> string {
	if len(r.parent) == 0 do return ""
	return phone_d1_row_id(d, d1_term_id(d1_sid_hash(r.parent)))
}

// The row that shows the 1.0 session `id` ("d1<hash>"); any other id is already a row's.
phone_d1_row_id :: proc(d: ^D1_Rows, id: string) -> string {
	h, ours := d1_hash_of_row(id)
	if !ours do return id
	p := d1_row_find(d, h)
	if p == nil do return ""
	if p.taken do return strings.has_prefix(p.row, "term-") ? "" : p.row
	return entry_id(p)
}

@(private = "file")
entry_title :: proc(r: ^D1_Row) -> string {
	t := d1_one_line(r.title)
	return len(t) > 0 ? t : tui_agent_display_name(r.agent)
}

// `al` holds everything the rows keep (phone_files' arena).
phone_d1_load :: proc(d: ^D1_Rows, dir: string, al: mem.Allocator) {
	d^ = {}
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/diri1_rows.json", dir), context.temp_allocator)
	if err != nil do return
	context.allocator = al
	_ = d1_rows_parse(d, data)
}

// The entries nothing else in the list shows. `have`: ids and conversations already listed.
phone_d1_list :: proc(l: ^Phone_List, have: ^map[string]bool) {
	now := diri_now_unix()
	d := &l.files.d1
	git := make(map[string]string, 64, context.temp_allocator) // many rows share a folder
	for &r in d.rows {
		if r.closed || r.taken do continue
		id := strings.clone(entry_id(&r), l.al)
		if have[id] || (len(r.resume) > 0 && have[r.resume]) do continue
		have[id] = true
		view := l.files.views[id]
		_ = sbg_step(&view, {status = .Idle}, now)
		settled := view.settled_at
		if r.archived > view.unsettled_at do settled = r.archived // the app hasn't made this row yet
		sb := strings.builder_make(l.al)
		phone_row_head(&sb, id, phone_kind_id(r.agent), r.cwd, strings.trim_right(r.project, "/"), entry_title(&r), "terminal")
		phone_list_saw_project(l, strings.trim_right(r.project, "/"), r.host)
		phone_row_parent(&sb, parent_id(d, &r), r.agent == .Shell)
		if len(r.host) > 0 do phone_row_str(&sb, "host", r.host)
		else if len(r.cwd) > 0 && len(r.launch.bad_host) == 0 {
			br, seen := git[r.cwd]
			if !seen {
				br = phone_git_branch(r.cwd)
				git[r.cwd] = br
			}
			if strings.contains(r.cwd, "/worktrees/") do phone_row_str(&sb, "worktreePath", r.cwd)
			if len(br) > 0 do phone_row_str(&sb, "gitBranch", br)
		}
		strings.write_string(&sb, `,"status":{"idle":{}}`)
		phone_row_times(&sb, r.ts, r.ts, r.ts, r.pinned, settled)
		strings.write_byte(&sb, '}')
		append(&l.rows, Phone_Row{id = id, json = strings.to_string(sb), sort = r.ts, snoozed = view.snoozed_until > 0, settled = settled > 0})
	}
}

// An entry on this Mac by its terminal's id, copied out.
phone_d1_entry :: proc(id: string) -> (e: Phone_D1, ok: bool) {
	h := d1_hash_of_term(id) or_return
	f := phone_files()
	defer phone_files_done(f)
	r := d1_row_find(&f.d1, h)
	if r == nil || r.closed || r.taken || len(r.host) > 0 do return
	c :: proc(s: string) -> string {return strings.clone(s, context.temp_allocator)}
	sb := strings.builder_make(context.temp_allocator)
	d1_launch_write(&sb, &r.launch)
	e = {
		id = c(id), cwd = c(len(r.cwd) > 0 ? r.cwd : r.project), project = c(strings.trim_right(r.project, "/")), title = c(entry_title(r)),
		resume = c(r.resume), parent = c(parent_id(&f.d1, r)), launch = strings.to_string(sb), agent = r.agent, ts = r.ts,
	}
	if len(r.launch.bad_host) == 0 && d1h_sid_ok(r.sid) do e.sid = c(r.sid)
	return e, true
}

// One on a host the app hasn't made a record for, as d1_remote_row makes it. Under phone_files' lock.
phone_d1_remote_record :: proc(f: ^Phone_Files, sid: string, allocator := context.temp_allocator) -> (o: Remote_Record, ok: bool) {
	h := d1_hash_of_term(sid) or_return
	r := d1_row_find(&f.d1, h)
	if r == nil || r.closed || r.taken || !remote_valid_target(r.host) do return
	return {
		sid = strings.clone(sid, allocator), host = strings.clone(r.host, allocator), agent = r.agent, cwd = strings.clone(r.cwd, allocator),
		title = strings.clone(entry_title(r), allocator), parent = strings.clone(parent_id(&f.d1, r), allocator), ts = r.ts,
		d1 = strings.clone(d1_remote_json(r), allocator),
	}, true
}

// A request about a terminal the daemon doesn't have (phone_term_do).
phone_d1_do :: proc(q: ^Phone_Term_Req) -> bool {
	e, ok := phone_d1_entry(q.id)
	if !ok do return true
	if q.end_it { // as on the Mac, closing the row ends the session if it still runs in 1.0
		if len(e.sid) == 0 || !d1h_live(d1h_dir(), e.sid) do return true
	} else if !q.start && q.cols == 0 {
		q.found, q.ok = true, true
		if q.grid != nil {
			q.grid.cols, q.grid.rows = 96, 30
			clear(&q.grid.cells)
			resize(&q.grid.cells, 96 * 30)
		}
		return true
	}
	q.why = d1_start(&e)
	q.found = true
	if len(q.why) > 0 do return true
	q.found = false
	return phone_term_thread_do(q)
}

// Whether something already runs the conversation, before a terminal starts it. `sid`: its session in
// Diri 1.0, if known. Comes back with the 1.0 session to attach to, or with why it can't be opened.
// `fresh`: the terminal is new, so a process of Diri's own is another session's.
phone_runs_elsewhere :: proc(agent: Tui_Agent_Kind, resume, sid: string, fresh: bool) -> (to: string, why: string) {
	if !dup_agent_resumes(agent) || !dup_id_ok(resume) || (len(sid) > 0 && d1h_live(d1h_dir(), sid)) do return sid, ""
	live := dup_scan_live(resume)
	if live.other_pid > 0 && (fresh || live.odin_pid == 0) {
		// A 1.0 session the row doesn't know about: the same terminal, not a second process.
		if s := d1h_sid_for_pid(d1h_dir(), live.other_pid); len(s) > 0 do return s, ""
		app := string(live.app_buf[:live.app_len])
		return sid, fmt.tprintf("This conversation is running in %s on your Mac. End it there, then open it here again.", len(app) > 0 ? app : "another app")
	}
	return sid, fresh && live.odin_pid > 0 ? PHONE_WHY_TWIN : ""
}

@(private = "file")
Start :: struct {
	hello: string,
	ok:    bool,
}

// ensure_terminal_spawned and its guard (dup_resume_blocks_spawn), without the app. "" = it runs.
@(private = "file")
d1_start :: proc(e: ^Phone_D1) -> (why: string) {
	sync.mutex_guard(&g_open_mu)
	q := Phone_Term_Req{id = e.id}
	if !phone_term_thread_do(&q) do return "Diri is restarting on your Mac."
	if q.found do return "" // another request started it meanwhile
	if len(e.resume) > 0 && dup_agent_resumes(e.agent) && dup_id_ok(e.resume) {
		for t in phone_term_rows() do if t.resume == e.resume do return PHONE_WHY_TWIN
		if phone_chat_has_conversation(e.resume) do return PHONE_WHY_TWIN
		e.sid, why = phone_runs_elsewhere(e.agent, e.resume, e.sid, true)
		if len(why) > 0 do return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"project":`)
	phone_json_str(&sb, e.project)
	phone_row_str(&sb, "title", e.title)
	fmt.sbprintf(&sb, `,"ts":%d,"d1":%s`, e.ts, e.launch)
	if len(e.parent) > 0 do phone_row_str(&sb, "d1_parent", e.parent)
	strings.write_byte(&sb, '}')
	hello := strings.builder_make(context.temp_allocator)
	strings.write_string(&hello, `{"create":true,"cols":96,"rows":30`)
	for kv in ([?][2]string{{"id", e.id}, {"agent", fmt.tprint(e.agent)}, {"cwd", e.cwd}, {"resume", e.resume}, {"d1", e.sid}, {"meta", strings.to_string(sb)}}) do phone_row_str(&hello, kv[0], kv[1])
	strings.write_byte(&hello, '}')
	s := Start{hello = strings.to_string(hello)}
	reached := phone_on_term(&s, proc(_: ^Daemon, s: ^Start) {s.ok = phone_dterm_attach(s.hello)})
	if !reached || !s.ok do return "Your Mac couldn't open this session."
	return ""
}

// Closed on the phone with the app quit: the entry says so, and the app doesn't show it again.
phone_d1_close :: proc(id: string) {
	id := id
	_ = phone_on_main(&id, proc(_: ^Daemon, id: ^string) {
		h, ok := d1_hash_of_row(id^)
		if !ok do return
		path := fmt.tprintf("%s/diri1_rows.json", phone_data_dir())
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do return
		context.allocator = context.temp_allocator
		d: D1_Rows
		if !d1_rows_parse(&d, data) do return // never replace a file that couldn't be read
		r := d1_row_find(&d, h)
		if r == nil || r.closed do return
		r.closed = true
		b := d1_rows_json(&d)
		_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(b), i32(len(b)))
	})
}

// The app's side: the phone acted on an entry that has no row because the sidebar is full.
phone_d1_app_act :: proc(app: ^App_State, id, action: string) {
	h, ok := d1_hash_of_row(id)
	if !ok do return
	r := d1_row_find(&app.d1_rows, h)
	if r == nil || r.closed || r.taken do return
	v, _ := ui_view_get(&app.ui_view, id)
	switch action {
	case "close":
		r.closed = true
		app.d1_rows.dirty = true
		return
	case "settle":
		v.settled_at = diri_now_unix()
		v.unsettled_at, v.snoozed_until, v.snoozed_at, v.woke_at = 0, 0, 0, 0
	case "unsettle":
		v.settled_at, v.unsettled_at = 0, diri_now_unix()
	case: return
	}
	_ = ui_view_put(&app.ui_view, id, v)
	ui_view_save(app)
}

@(private = "file")
Conversation :: struct {
	id:  string,
	has: bool,
}

// An open chat already continues this conversation.
phone_chat_has_conversation :: proc(id: string) -> bool {
	q := Conversation{id = id}
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Conversation) {
		for &th in d.state.threads do if !th.closed_bg && (th.claude_sid == q.id || th.codex_sid == q.id || th.gemini_sid == q.id) do q.has = true
	})
	return q.has
}
