package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"

// The rows that came from Diri 1.0 (and herdr), in ~/.diri-odin/diri1_rows.json.
//
// Every 1.0 session gets one entry, keyed by its 1.0 id, the first time it is seen. The sidebar row
// is made from the entry, so it is there at launch before 1.0's files are read again, and even if
// they are gone. Its row, its terminal in the daemon and the agent in it (DIRI_SESSION_ID) share one
// id, "d1<hash>", made from the 1.0 id: the same session is the same row in every launch, so what
// hangs off it (settled, snoozed, split panes, children, messages) stays with it. On another machine
// the row is "r:d1<hash>", like every remote row.
//
//   Closed in Odin: the entry says so and the row never comes back; undo clears it.
//   New in 1.0: added by the next scan, at launch and while both apps are open.
//   Changed in 1.0: taken over unless the same thing was changed in Odin.
//   From an earlier Odin, which kept no such list: diri1_earlier.odin.
//   Gone from 1.0: kept. Only Odin closes an Odin row.
//   More sessions than rows: the rest wait here, newest first, and a line says how many.
//
// A row is always a terminal. Nothing here starts a process; opening the row does (diri1_launch.odin,
// or diri1_remote.odin for a session on another machine).

D1_IMPORT_RESERVE :: 128 // rows left free for what the user opens next
D1_RESCAN_S :: f32(30)

D1_Row :: struct {
	sid:      string,
	h:        u64,
	agent:    Tui_Agent_Kind,
	cwd:      string,
	project:  string,
	pname:    string,
	title:    string,
	titled:   bool,
	resume:   string,
	parent:   string,
	host:     string,
	ts:       i64,
	pinned:   bool,
	archived: i64, // settle the row when it is first made, as of then
	closed:   bool,
	taken:    bool, // another row already shows this conversation
	opened:   bool, // started in Odin: 1.0's later changes no longer apply
	// what 1.0 said last, to tell its changes from Odin's
	was_title:  string,
	was_pinned: bool,
	was_arch:   i64,
	launch:   D1_Launch,
	shown:    bool, // runtime: has had a row this run
	pending_split: bool,
	row:      string, // taken: the id of the row that shows it
}

D1_Rows :: struct {
	path:     string, // empty = in memory only (tests, renders)
	loaded:   bool,
	rows:     [dynamic]D1_Row,
	index:    map[u64]int,
	tabs:     [dynamic]string, // what is done once: 1.0 split tabs rebuilt, pinned projects ("p:<path>")
	dirty:    bool,
	writing:  bool,
	next_s:   f32,
	waiting:  int,  // entries with no room in the sidebar
	notice_s: f32,  // how long the line about them has been up
	scan:     Diri1_Migration_Scan, // arrived before the saved state did
	has_scan: bool,
	back_waits: bool, // it has sessions that started here, and what is here isn't known yet
	rescan_s: f32,
	src_mtime: i64,
}

d1_rows_default_path :: proc() -> string {
	return fmt.aprintf("%s/diri1_rows.json", diri_data_dir(context.temp_allocator))
}

d1_sid_hash :: proc(sid: string) -> u64 {
	return hash.fnv64a(transmute([]u8)sid)
}

// The row's id, and its terminal's. ("d1-<n>" were the row ids of earlier builds.)
d1_row_id :: proc(h: u64) -> string {return d1_term_id(h)}
d1_term_id :: proc(h: u64) -> string {return fmt.tprintf("d1%016x", h)}

@(private = "file")
d1_hex16 :: proc(s: string) -> (h: u64, ok: bool) {
	if len(s) != 16 do return
	for b in transmute([]u8)s {
		d: u64
		switch b {
		case '0' ..= '9': d = u64(b - '0')
		case 'a' ..= 'f': d = u64(b - 'a') + 10
		case: return 0, false
		}
		h = h << 4 | d
	}
	return h, true
}

// The entry's hash from a row id, local or remote.
d1_hash_of_row :: proc(id: string) -> (u64, bool) {
	if strings.has_prefix(id, "r:") do return d1_hash_of_term(id[2:])
	return d1_hash_of_term(id)
}

d1_hash_of_term :: proc(dt: string) -> (u64, bool) {
	if strings.has_prefix(dt, "d1") do return d1_hex16(dt[2:])
	return 0, false
}

@(private = "file")
d1_row_agent_id :: proc(r: ^D1_Row) -> string {
	return len(r.host) > 0 ? fmt.tprintf("r:%s", d1_term_id(r.h)) : d1_row_id(r.h)
}

// The row that shows a 1.0 session: its own, or the one that already had the conversation.
d1_row_of :: proc(app: ^App_State, sid: string) -> string {
	if len(sid) == 0 do return ""
	r := d1_row_find(&app.d1_rows, d1_sid_hash(sid))
	if r == nil do return ""
	if !r.taken do return d1_row_agent_id(r)
	if len(r.resume) > 0 do for i in 0 ..< app.agent_count do if dup_row_resume(&app.agents[i]) == r.resume do return agent_id(&app.agents[i])
	return strings.has_prefix(r.row, "term-") ? "" : r.row // "term-<n>" is another row in the next launch
}

d1_row_find :: proc(d: ^D1_Rows, h: u64) -> ^D1_Row {
	i, ok := d.index[h]
	return ok ? &d.rows[i] : nil
}

@(private = "file")
d1_row_destroy :: proc(r: ^D1_Row) {
	for s in ([?]string{r.sid, r.cwd, r.project, r.pname, r.title, r.resume, r.parent, r.host, r.was_title, r.row}) do delete(s)
	d1_launch_destroy(&r.launch)
	r^ = {}
}

d1_rows_destroy :: proc(d: ^D1_Rows) {
	for &r in d.rows do d1_row_destroy(&r)
	delete(d.rows)
	delete(d.index)
	for t in d.tabs do delete(t)
	delete(d.tabs)
	if d.has_scan do diri1_scan_destroy(&d.scan)
	delete(d.path)
	d^ = {}
}

@(private = "file")
d1_set :: proc(dst: ^string, v: string) -> bool {
	if dst^ == v do return false
	delete(dst^)
	dst^ = strings.clone(v)
	return true
}

@(private = "file")
d1_rows_append :: proc(d: ^D1_Rows, r: D1_Row) -> ^D1_Row {
	if d.index == nil do d.index = make(map[u64]int)
	d.index[r.h] = len(d.rows)
	append(&d.rows, r)
	return &d.rows[len(d.rows) - 1]
}

// ── File ─────────────────────────────────────────────────────────────────────

d1_rows_json :: proc(d: ^D1_Rows, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 1024 + len(d.rows) * 400, allocator)
	strings.write_string(&sb, "{\"version\":1,\"tabs\":[")
	for t, i in d.tabs {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, t)
	}
	strings.write_string(&sb, "],\"rows\":[")
	kv :: proc(sb: ^strings.Builder, k, v: string) {
		if len(v) == 0 do return
		fmt.sbprintf(sb, `,"%s":`, k)
		json_write_str(sb, v)
	}
	kb :: proc(sb: ^strings.Builder, k: string, v: bool) {
		if v do fmt.sbprintf(sb, `,"%s":true`, k)
	}
	for &r, i in d.rows {
		strings.write_string(&sb, i > 0 ? ",\n{\"sid\":" : "\n{\"sid\":")
		json_write_str(&sb, r.sid)
		kv(&sb, "agent", fmt.tprint(r.agent))
		kv(&sb, "cwd", r.cwd)
		kv(&sb, "project", r.project)
		kv(&sb, "pname", r.pname)
		kv(&sb, "title", r.title)
		kb(&sb, "titled", r.titled)
		kv(&sb, "resume", r.resume)
		kv(&sb, "parent", r.parent)
		kv(&sb, "host", r.host)
		fmt.sbprintf(&sb, `,"ts":%d`, r.ts)
		kb(&sb, "pinned", r.pinned)
		if r.archived != 0 do fmt.sbprintf(&sb, `,"archived":%d`, r.archived)
		kb(&sb, "closed", r.closed)
		kb(&sb, "taken", r.taken)
		kb(&sb, "opened", r.opened)
		kv(&sb, "row", r.row)
		kv(&sb, "was_title", r.was_title)
		kb(&sb, "was_pinned", r.was_pinned)
		if r.was_arch != 0 do fmt.sbprintf(&sb, `,"was_arch":%d`, r.was_arch)
		strings.write_string(&sb, `,"launch":`)
		d1_launch_write(&sb, &r.launch)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "\n]}\n")
	return strings.to_string(sb)
}

d1_rows_parse :: proc(d: ^D1_Rows, data: []u8) -> bool {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return false
	root, ok := v.(json.Object)
	if !ok do return false
	arr, aok := root["rows"].(json.Array)
	if !aok do return false
	tabs, _ := root["tabs"].(json.Array)
	for t in tabs do if s, is_s := t.(json.String); is_s do append(&d.tabs, strings.clone(string(s)))
	for e in arr {
		o := e.(json.Object) or_continue
		sid := json_obj_str(o, "sid", "")
		if len(sid) == 0 || d1_row_find(d, d1_sid_hash(sid)) != nil do continue
		lo, _ := o["launch"].(json.Object)
		d1_rows_append(d, D1_Row{
			sid = strings.clone(sid), h = d1_sid_hash(sid),
			agent = dterm_agent_from_name(json_obj_str(o, "agent", "Shell")),
			cwd = strings.clone(json_obj_str(o, "cwd", "")),
			project = strings.clone(json_obj_str(o, "project", "")),
			pname = strings.clone(json_obj_str(o, "pname", "")),
			title = strings.clone(json_obj_str(o, "title", "")),
			titled = json_obj_bool(o, "titled", false),
			resume = strings.clone(json_obj_str(o, "resume", "")),
			parent = strings.clone(json_obj_str(o, "parent", "")),
			host = strings.clone(json_obj_str(o, "host", "")),
			ts = json_obj_i64(o, "ts", 0),
			pinned = json_obj_bool(o, "pinned", false),
			archived = json_obj_i64(o, "archived", 0),
			closed = json_obj_bool(o, "closed", false),
			taken = json_obj_bool(o, "taken", false),
			opened = json_obj_bool(o, "opened", false),
			row = strings.clone(json_obj_str(o, "row", "")),
			was_title = strings.clone(json_obj_str(o, "was_title", "")),
			was_pinned = json_obj_bool(o, "was_pinned", false),
			was_arch = json_obj_i64(o, "was_arch", 0),
			launch = d1_launch_clone(d1_launch_read(lo)),
		})
	}
	return true
}

d1_rows_load :: proc(d: ^D1_Rows) {
	if d.loaded do return
	d.loaded = true
	if len(d.path) == 0 do return
	data, err := os.read_entire_file_from_path(d.path, context.temp_allocator)
	if err != nil do return
	if !d1_rows_parse(d, data) {
		// Never overwrite what can't be read: keep it next to the new one.
		_ = os.rename(d.path, fmt.tprintf("%s.unreadable", d.path))
	}
}

@(private = "file")
D1_Rows_Job :: struct {
	path:  string,
	bytes: string,
}

@(private = "file")
d1_rows_write_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^D1_Rows_Job)(p)
	_ = diri_atomic_write_file(strings.clone_to_cstring(j.path, context.temp_allocator), raw_data(j.bytes), i32(len(j.bytes)))
}

@(private = "file")
d1_rows_write_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	j := (^D1_Rows_Job)(p)
	delete(j.path)
	delete(j.bytes)
	free(j)
	g_app.d1_rows.writing = false
}

d1_rows_save :: proc(d: ^D1_Rows, now := false) {
	if !d.dirty || len(d.path) == 0 || (d.writing && !now) do return
	d.dirty = false
	body := d1_rows_json(d)
	diri_posix_mkdir_0700(strings.clone_to_cstring(d.path[:strings.last_index_byte(d.path, '/')], context.temp_allocator))
	if now || d != &g_app.d1_rows {
		_ = diri_atomic_write_file(strings.clone_to_cstring(d.path, context.temp_allocator), raw_data(body), i32(len(body)))
		return
	}
	j := new(D1_Rows_Job, runtime.heap_allocator())
	j.path = strings.clone(d.path, runtime.heap_allocator())
	j.bytes = strings.clone(body, runtime.heap_allocator())
	d.writing = true
	diri_os_dispatch_async_bg(d1_rows_write_work, d1_rows_write_done, j)
}

// ── From a scan ──────────────────────────────────────────────────────────────

// A row someone already has for this session: the same conversation, or (from an earlier import, whose
// rows weren't tied to 1.0's ids) the same terminal.
@(private = "file")
d1_existing_row :: proc(app: ^App_State, s: ^Diri1_Migrated_Session) -> string {
	if len(s.host) > 0 || len(s.launch.bad_host) > 0 do return ""
	if len(s.resume_id) > 0 do for i in 0 ..< app.agent_count do if dup_row_resume(&app.agents[i]) == s.resume_id do return agent_id(&app.agents[i])
	if len(s.resume_id) > 0 && app.client.has_state { // continued as a chat here
		for &th in app.client.state.threads do if th.claude_sid == s.resume_id || th.codex_sid == s.resume_id || th.gemini_sid == s.resume_id do return th.id
	}
	rows: for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.kind != .Terminal || a.dterm_id_len == 0 || a.term_agent != s.agent do continue
		for &r in app.d1_rows.rows do if r.taken && r.row == agent_id(a) do continue rows // another session's: two shells can look alike
		if _, ours := d1_hash_of_row(agent_id(a)); ours do continue
		if string(a.term_cwd_buf[:a.term_cwd_len]) != s.cwd || string(a.title_buf[:a.title_len]) != s.title do continue
		if a.term_resume_len == 0 && len(s.resume_id) == 0 && len(s.title) > 0 do return agent_id(a)
	}
	return ""
}

// Adds what is new and takes over what changed in 1.0. Returns how many entries are new.
d1_rows_merge :: proc(app: ^App_State, scan: ^Diri1_Migration_Scan) -> (added: int) {
	d := &app.d1_rows
	d1_rows_load(d)
	for &s in scan.sessions {
		if len(s.source_id) == 0 do continue
		arch := s.archived ? max(s.archived_unix, s.updated_unix, 1) : 0
		r := d1_row_find(d, d1_sid_hash(s.source_id))
		if r == nil && strings.has_prefix(s.source_id, HAND_BACK_PREFIX) && !d1_back_known(app) {
			d.back_waits = true
			continue
		}
		back, back_chat := hand_back_row(app, s.source_id) // hand_back.odin: it started here
		if r != nil && r.taken && back_chat && !s.not_run { // the chat went on in 1.0 as a terminal: that is the row now
			daemon_client_set_thread_archived(&app.client, back)
			r.taken, d.dirty = false, true
			_ = d1_set(&r.row, "")
			_ = d1_set(&r.resume, s.resume_id)
		}
		if r == nil {
			n := D1_Row{
				sid = strings.clone(s.source_id), h = d1_sid_hash(s.source_id), agent = s.agent,
				cwd = strings.clone(s.cwd), project = strings.clone(len(s.project_path) > 0 ? s.project_path : s.cwd), pname = strings.clone(s.project_name),
				title = strings.clone(s.title), titled = s.titled || (len(s.title) > 0 && s.title != tui_agent_display_name(s.agent)), resume = strings.clone(s.resume_id),
				parent = strings.clone(s.parent), host = strings.clone(s.host), ts = s.updated_unix,
				pinned = s.pinned, archived = arch,
				was_title = strings.clone(s.title), was_pinned = s.pinned, was_arch = arch,
				launch = d1_launch_clone(s.launch),
			}
			if len(s.launch.bad_host) > 0 do d1_set(&n.project, "") // a folder on that machine
			at := len(back) > 0 ? back : d1_existing_row(app, &s)
			if back_chat && !s.not_run {
				daemon_client_set_thread_archived(&app.client, back)
				at = ""
			}
			if len(at) > 0 do n.taken, n.row = true, strings.clone(at)
			n.closed = s.was_closed && !n.taken
			d1_rows_append(d, n)
			d.dirty = true
			if !n.taken && !n.closed do added += 1
			continue
		}
		if r.closed || r.taken do continue
		ch := false
		if r.was_title != s.title && len(s.title) > 0 {
			if r.title == r.was_title {
				_ = d1_set(&r.title, s.title)
				r.titled = s.titled
			}
			ch |= d1_set(&r.was_title, s.title)
		}
		if r.was_pinned != s.pinned {
			r.was_pinned, r.pinned, ch = s.pinned, s.pinned, true
		}
		if r.was_arch != arch {
			r.was_arch, r.archived, ch = arch, arch, true
		}
		if !r.opened {
			if len(s.resume_id) > 0 do ch |= d1_set(&r.resume, s.resume_id)
			if len(s.cwd) > 0 do ch |= d1_set(&r.cwd, s.cwd)
			if s.updated_unix > r.ts do r.ts, ch = s.updated_unix, true
			r.agent = s.agent
			d1_launch_destroy(&r.launch)
			r.launch = d1_launch_clone(s.launch)
		}
		if ch {
			d.dirty = true
			d1_row_refresh(app, r)
		}
	}
	return
}

@(private = "file")
d1_agent_fill :: proc(a: ^Agent_Thread, r: ^D1_Row) {
	title := d1_one_line(len(r.title) > 0 ? r.title : tui_agent_display_name(r.agent))
	a.title_len = copy(a.title_buf[:], title)
	a.has_key = false
	a.title_from_diri1 = r.titled
	a.pinned = r.pinned
	if len(r.resume) <= len(a.term_resume_buf) do a.term_resume_len = copy(a.term_resume_buf[:], r.resume)
	a.term_cwd_len = copy(a.term_cwd_buf[:], r.cwd) // the launch uses the entry's, which has no length limit
	if r.ts > 0 do a.sort_ts = r.ts
}

// An entry changed in 1.0 while its row is on screen.
@(private = "file")
d1_row_refresh :: proc(app: ^App_State, r: ^D1_Row) {
	if !r.shown do return
	i := find_agent_idx_by_id(app, d1_row_agent_id(r))
	if i < 0 do return
	d1_agent_fill(&app.agents[i], r)
	d1_settle_archived(app, &app.agents[i], r)
	sbg_mark_dirty(app, false)
}

// Archived in 1.0 = Settled here, dated when it was archived. Once: after that Odin decides.
@(private = "file")
d1_settle_archived :: proc(app: ^App_State, a: ^Agent_Thread, r: ^D1_Row) {
	if r.archived == 0 do return
	v, _ := ui_view_get(&app.ui_view, agent_id(a))
	defer app.d1_rows.dirty = true
	if v.unsettled_at >= r.archived { // taken out of Settled on the phone before the row was here
		r.archived = 0
		return
	}
	v.settled_at = r.archived
	v.settled_working = false
	v.unsettled_at, v.snoozed_until, v.snoozed_at, v.woke_at = 0, 0, 0, 0
	_ = ui_view_put(&app.ui_view, agent_id(a), v)
	ui_view_save(app)
	r.archived = 0
}

// ── To the sidebar ───────────────────────────────────────────────────────────

// The one place a 1.0 session becomes a row.
d1_row_make :: proc(app: ^App_State, r: ^D1_Row) -> int {
	if app.agent_count >= MAX_AGENTS do return -1
	idx := -1
	if len(r.host) > 0 {
		idx = d1_remote_row(app, r) // diri1_remote.odin
		if idx < 0 do return -1
	} else {
		keep := app.new_chat_group
		g := add_or_select_project_folder(app, r.project, r.pname)
		app.new_chat_group = keep
		idx = app.agent_count
		app.agents[idx] = Agent_Thread{
			kind         = .Terminal,
			term_slot    = -1, // starts when it is opened
			browser_slot = -1,
			note_slot    = -1,
			term_agent   = r.agent,
			group        = g,
		}
		a := &app.agents[idx]
		a.id_len = copy(a.id_buf[:], d1_row_id(r.h))
		a.term_group_path_len = copy(a.term_group_path_buf[:], strings.trim_right(r.project, "/"))
		if r.opened do a.dterm_id_len = copy(a.dterm_id_buf[:], d1_term_id(r.h))
		app.agent_count += 1
	}
	a := &app.agents[idx]
	d1_agent_fill(a, r)
	a.diri1_source_len = copy(a.diri1_source_buf[:], r.sid)
	if len(r.host) == 0 && len(r.launch.bad_host) == 0 && d1h_sid_ok(r.sid) do a.d1_sid_len = copy(a.d1_sid_buf[:], r.sid) // d1_holder.odin: while it still runs in 1.0, the row shows that terminal
	if p := d1_row_of(app, r.parent); len(p) > 0 do a.parent_id_len = copy(a.parent_id_buf[:], p)
	d1_settle_archived(app, a, r)
	r.shown = true
	return idx
}

// Makes the rows that don't have one yet: active ones first, pinned first, newest first.
d1_rows_show :: proc(app: ^App_State) -> (made: int) {
	d := &app.d1_rows
	order := make([dynamic]int, 0, len(d.rows), context.temp_allocator)
	have := make(map[u64]bool, 256, context.temp_allocator)
	for i in 0 ..< app.agent_count do if h, ok := d1_hash_of_row(agent_id(&app.agents[i])); ok do have[h] = true
	remote_ok := g_remote.booted
	for &r, i in d.rows {
		if r.h in have do r.shown = true
		if r.closed || r.taken || r.shown || (len(r.host) > 0 && !remote_ok) do continue
		append(&order, i)
	}
	if len(order) == 0 {
		d.waiting = 0
		return 0
	}
	context.user_ptr = d
	slice.sort_by(order[:], proc(x, y: int) -> bool {
		d := (^D1_Rows)(context.user_ptr)
		a, b := &d.rows[x], &d.rows[y]
		if (a.was_arch == 0) != (b.was_arch == 0) do return a.was_arch == 0
		if a.pinned != b.pinned do return a.pinned
		if a.ts != b.ts do return a.ts > b.ts
		return a.sid < b.sid
	})
	waiting := 0
	for i in order {
		if app.agent_count >= MAX_AGENTS - D1_IMPORT_RESERVE || d1_row_make(app, &d.rows[i]) < 0 {
			waiting += 1
			continue
		}
		made += 1
	}
	d.waiting = waiting
	if made > 0 {
		d1_notes_place(app) // diri1_notes.odin
		sbg_mark_dirty(app, false)
	}
	return
}

// A scan's sessions as rows. Safe to run again: nothing is added twice and closed rows stay closed.
apply_diri1_migration_scan :: proc(app: ^App_State, scan: ^Diri1_Migration_Scan) -> int {
	if scan == nil || !scan.found_diri1_dir do return 0
	_ = d1_rows_merge(app, scan)
	made := d1_rows_show(app)
	d1_earlier_numbers(app, scan) // diri1_earlier.odin
	if scan.earlier.ran do g_d1_earlier.ran = false // once. Its lists stay: a scan may be reading them
	for &p in scan.projects { // pinned ones show without sessions; each comes over once
		key := fmt.tprintf("p:%s", p.path)
		if !p.pinned || len(p.path) == 0 || slice.contains(app.d1_rows.tabs[:], key) do continue
		keep := app.new_chat_group
		if add_or_select_project_folder(app, p.path, p.name) < 0 do continue
		app.new_chat_group = keep
		append(&app.d1_rows.tabs, strings.clone(key))
		app.d1_rows.dirty = true
	}
	d1_notes_place(app) // diri1_notes.odin
	d1_splits_apply(app, scan.splits[:])
	d1_rows_save(&app.d1_rows)
	return made
}

// ── Split panes ──────────────────────────────────────────────────────────────

// Each of 1.0's split tabs once. A pane whose session has no row here is left out; a tab with more
// panes than a split holds keeps its sessions as separate rows.
d1_splits_apply :: proc(app: ^App_State, splits: []D1_Split) -> (made: int) {
	d := &app.d1_rows
	for &s in splits {
		if slice.contains(d.tabs[:], s.tab) do continue
		if len(s.panes) > MAX_SPLIT_PANES || len(s.nodes) > MAX_SPLIT_NODES do continue
		free_si := -1
		for si in 0 ..< MAX_SPLITS do if !app.splits[si].active {
			free_si = si
			break
		}
		if free_si < 0 do return
		sp := Split_Tab{active = true, pane_count = len(s.panes), node_count = len(s.nodes), focused = s.focused}
		live, known := 0, 0
		for sid, pi in s.panes {
			sp.panes[pi] = -1
			r := d1_row_find(d, d1_sid_hash(sid))
			if r == nil do continue
			known += 1
			i := find_agent_idx_by_id(app, d1_row_of(app, sid))
			if i < 0 do continue
			if si, _ := find_split_for_agent(app, i); si >= 0 do continue
			sp.panes[pi] = i
			split_set_pane_id(&sp, pi, agent_id(&app.agents[i]))
			live += 1
		}
		if known == 0 do continue
		append(&d.tabs, strings.clone(s.tab))
		d.dirty = true
		if live < 2 do continue
		for n, i in s.nodes do sp.nodes[i] = {dir = n.dir, pane = i8(n.pane), a = i8(n.a), b = i8(n.b), ratio = n.ratio}
		split_tree_ensure(&sp)
		for pi := sp.pane_count - 1; pi >= 0; pi -= 1 do if sp.panes[pi] < 0 do split_drop_pane(&sp, pi, nil)
		app.splits[free_si] = sp
		made += 1
	}
	if made > 0 do sbg_mark_dirty(app, false)
	return
}

// ── Keeping entries and rows together ────────────────────────────────────────

// Copies what changed in the sidebar into the entries; an entry whose row is gone was closed.
d1_rows_sync :: proc(app: ^App_State) {
	d := &app.d1_rows
	if len(d.rows) == 0 do return
	seen := make([]bool, len(d.rows), context.temp_allocator)
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		h := d1_hash_of_row(agent_id(a)) or_continue
		ri := d.index[h] or_continue
		r := &d.rows[ri]
		seen[ri] = true
		r.shown = true
		ch := r.closed
		r.closed = false
		if r.pinned != a.pinned do r.pinned, ch = a.pinned, true
		if t := string(a.title_buf[:a.title_len]); len(t) > 0 && t != r.title && t != d1_one_line(r.title) {
			ch |= d1_set(&r.title, t)
			r.titled = a.title_from_diri1 || a.named
		}
		if len(r.host) == 0 {
			if !r.opened && (a.dterm_id_len > 0 || a.term_slot >= 0) do r.opened, ch = true, true
			if r.opened {
				if a.term_agent != r.agent do r.agent, ch = a.term_agent, true
				if c := string(a.term_cwd_buf[:a.term_cwd_len]); len(c) > 0 && len(c) < len(a.term_cwd_buf) do ch |= d1_set(&r.cwd, c)
				if a.sort_ts > r.ts do r.ts, ch = a.sort_ts, true
			}
			if c := string(a.term_resume_buf[:a.term_resume_len]); len(c) > 0 do ch |= d1_set(&r.resume, c)
			if p := string(a.term_group_path_buf[:a.term_group_path_len]); len(p) > 0 && len(p) < len(a.term_group_path_buf) do ch |= d1_set(&r.project, p)
		}
		if ch do d.dirty = true
	}
	for &r, i in d.rows {
		if !r.shown || seen[i] || r.closed do continue
		r.closed = true
		d.dirty = true
	}
}

d1_rows_ready :: proc(app: ^App_State) -> bool {
	return app.prefs_synced_once && (len(app.layout_store.path) == 0 || app.layout_store.restored) && !sb_drag_active(&app.sb_drag)
}

// layout_store_restore_once, before the saved layout looks for its panes.
d1_rows_restore :: proc(app: ^App_State) {
	d1_rows_load(&app.d1_rows)
	_ = d1_rows_show(app)
}

// The daemon has said which chats and terminals there are, so a session that came back from 1.0 can
// be matched to its own.
@(private = "file")
d1_back_known :: proc(app: ^App_State) -> bool {
	return len(app.d1_rows.path) == 0 || (app.client.has_state && fam_app_heard(app))
}

// Every frame; once a second it does something.
d1_rows_tick :: proc(app: ^App_State) {
	d := &app.d1_rows
	if len(d.path) == 0 || !d1_rows_ready(app) do return
	if d.has_scan && (!d.back_waits || d1_back_known(app)) {
		d.back_waits = false
		_ = apply_diri1_migration_scan(app, &d.scan)
		if !d.back_waits {
			d.has_scan = false
			diri1_scan_destroy(&d.scan)
			term_old_d1_done(app) // term_family_app.odin
		}
	}
	if app.elapsed_sec < d.next_s do return
	d.next_s = app.elapsed_sec + 1
	d1_rows_sync(app)
	_ = d1_rows_show(app) // room appeared, or the hosts were read
	d1_rows_save(d)
	if app.elapsed_sec >= d.rescan_s {
		// Both apps open: 1.0's file changed, so look again.
		d.rescan_s = app.elapsed_sec + D1_RESCAN_S
		if !app.diri1_migrated_once || wl_diri1_import_off() do return
		dir := diri1_support_dir_default()
		if len(dir) == 0 do return
		fi, err := os.stat(fmt.tprintf("%s/state.json", dir), context.temp_allocator)
		if err != nil do return
		m := fi.modification_time._nsec
		if d.src_mtime != 0 && m != d.src_mtime do trigger_bg_diri1_migration()
		d.src_mtime = m
	}
}

// The scan is done (main thread). Takes ownership of `scan`.
d1_rows_take_scan :: proc(app: ^App_State, scan: ^Diri1_Migration_Scan) {
	d := &app.d1_rows
	if d.has_scan do diri1_scan_destroy(&d.scan)
	d.scan = scan^
	d.has_scan = true
	d.back_waits = false
	scan^ = {}
	d1_rows_tick(app)
}

// The app is quitting: what changed in the last second.
d1_rows_flush :: proc(app: ^App_State) {
	if len(app.d1_rows.path) == 0 || !d1_rows_ready(app) do return
	d1_rows_sync(app)
	d1_rows_save(&app.d1_rows, now = true)
}

// ── Hooks ────────────────────────────────────────────────────────────────────

// `"d1":{…}` for the daemon's record of this row's terminal, "" for other rows.
d1_rows_meta :: proc(app: ^App_State, a: ^Agent_Thread) -> string {
	h, ok := d1_hash_of_row(agent_id(a))
	if !ok do return ""
	r := d1_row_find(&app.d1_rows, h)
	if r == nil do return ""
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `,"d1":`)
	d1_launch_write(&sb, &r.launch)
	if a.parent_id_len > 0 {
		strings.write_string(&sb, `,"d1_parent":`)
		json_write_str(&sb, string(a.parent_id_buf[:a.parent_id_len]))
	}
	return strings.to_string(sb)
}

// The parent 1.0 knew, for the daemon, which keeps the parents of its terminals (dterm_family.odin).
d1_parent_from_meta :: proc(meta: string) -> string {
	if !strings.contains(meta, `"d1_parent"`) do return ""
	v, err := json.parse(transmute([]u8)meta, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != .None || !ok do return ""
	return strings.clone(json_obj_str(o, "d1_parent", ""))
}

// The folder to start in: the entry's, when the row's own copy was cut.
d1_rows_cwd :: proc(app: ^App_State, a: ^Agent_Thread, cwd: string) -> string {
	if len(cwd) < len(a.term_cwd_buf) do return cwd
	if h, ok := d1_hash_of_row(agent_id(a)); ok {
		if r := d1_row_find(&app.d1_rows, h); r != nil && len(r.cwd) > len(cwd) do return r.cwd
	}
	return cwd
}

// ui-state.json keeps what is saved about an entry whose row isn't there yet.
d1_rows_keeps :: proc(app: ^App_State, id: string) -> bool {
	h, ok := d1_hash_of_row(id)
	if !ok do return g_d1_earlier.ran && d1_old_number(id) > 0 // until the first scan is in
	d1_rows_load(&app.d1_rows)
	r := d1_row_find(&app.d1_rows, h)
	return r != nil && !r.closed && !r.shown
}

// ⌘K, History: a conversation that came from 1.0 opens as its terminal row, brought back if it was
// closed. False when 1.0 didn't have it.
d1_open_conversation :: proc(app: ^App_State, id: string) -> bool {
	if len(id) == 0 do return false
	for &r in app.d1_rows.rows {
		if r.resume != id || r.taken do continue
		idx := find_agent_idx_by_id(app, d1_row_agent_id(&r))
		if idx < 0 {
			r.closed, r.opened = false, false
			app.d1_rows.dirty = true
			idx = d1_row_make(app, &r)
		}
		if idx < 0 do return false
		expand_project_if_valid(app, app.agents[idx].group)
		select_agent(app, idx)
		sbg_mark_dirty(app, false)
		return true
	}
	return false
}
