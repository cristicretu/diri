package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

// Session history (⌘Y) for the iPhone app: live Diri chats and agent terminals, closed or lost
// conversations from the journal, and on-disk Claude Code / Codex / Gemini transcripts from
// search.sqlite. Opening a row selects, unarchives, reopens or resumes it on this Mac.

PHONE_HISTORY_DEFAULT_LIMIT :: 200
PHONE_HISTORY_MAX_LIMIT     :: 400

@(private = "file")
phone_history_db_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/search.sqlite", phone_data_dir(context.temp_allocator), allocator = allocator)
}

@(private = "file")
phone_history_home :: proc(allocator := context.temp_allocator) -> string {
	return strings.clone(strings.trim_right(os.get_env("HOME", context.temp_allocator), "/"), allocator)
}

@(private = "file")
Live_Hist :: struct {
	al:          mem.Allocator,
	rows:        [dynamic]Hist_Row,
	journal_dir: string,
}

@(private = "file")
collect_live_chats :: proc(d: ^Daemon, q: ^Live_Hist) {
	if len(d.journal.dir) > 0 do q.journal_dir = strings.clone(d.journal.dir, q.al)
	for &th in d.state.threads {
		if len(th.id) == 0 || th.closed_bg do continue
		if th.kind == .Other do continue
		r: Hist_Row
		r.kind = .Diri_Chat
		r.origin = .Gui
		r.agent = history_thread_agent(&th)
		r.archived = th.archived
		r.ts = th.updated_at
		r.key = strings.clone(th.id, q.al)
		sid := th.claude_sid
		if r.agent == .Codex && len(th.codex_sid) > 0 do sid = th.codex_sid
		if r.agent == .Gemini && len(th.gemini_sid) > 0 do sid = th.gemini_sid
		if (r.agent == .Grok || r.agent == .Cursor) && len(th.grok_sid) > 0 do sid = th.grok_sid
		if len(th.acp_sid) > 0 && (r.agent == .OpenCode || r.agent == .Generic || strings.has_prefix(th.model_id, ACP_MODEL_PREFIX)) do sid = th.acp_sid
		if len(sid) == 0 do sid = len(th.codex_sid) > 0 ? th.codex_sid : (len(th.gemini_sid) > 0 ? th.gemini_sid : (len(th.grok_sid) > 0 ? th.grok_sid : th.acp_sid))
		r.sid = strings.clone(sid, q.al)
		first := ""
		for &m in th.messages[min(th.blank, len(th.messages)):] {
			if m.from_user && len(strings.trim_space(m.text)) > 0 {
				first = m.text
				break
			}
		}
		r.prompt = strings.clone(history_one_line(first, HIST_PROMPT_CLIP), q.al)
		r.title = strings.clone(strings.trim_space(th.title), q.al)
		r.cwd = strings.clone(th.cwd, q.al)
		proj := th.cwd
		if th.group_idx >= 0 && th.group_idx < len(d.state.groups) && len(d.state.groups[th.group_idx].path) > 0 {
			proj = d.state.groups[th.group_idx].path
		}
		r.project = strings.clone(proj, q.al)
		append(&q.rows, r)
	}
}

@(private = "file")
section_wire :: proc(s: Hist_Section) -> string {
	switch s {
	case .Today:       return "today"
	case .Yesterday:   return "yesterday"
	case .This_Week:   return "thisWeek"
	case .Older:       return "older"
	case .Matches:     return "matches"
	case .In_Messages: return "inMessages"
	}
	return "older"
}

@(private = "file")
action_wire :: proc(a: Hist_Action) -> string {
	switch a {
	case .None:            return "none"
	case .Select:          return "select"
	case .Unarchive:       return "unarchive"
	case .Resume_Terminal: return "resumeTerminal"
	case .Resume_Chat:     return "resumeChat"
	case .Reopen:          return "reopen"
	}
	return "none"
}

@(private = "file")
kind_wire :: proc(k: Hist_Kind) -> string {
	switch k {
	case .Diri_Chat:     return "chat"
	case .Diri_Terminal: return "terminal"
	case .Transcript:    return "transcript"
	}
	return "transcript"
}

@(private = "file")
origin_wire :: proc(o: Hist_Origin) -> string {
	switch o {
	case .Unknown: return "unknown"
	case .Gui:     return "gui"
	case .Tui:     return "tui"
	}
	return "unknown"
}

phone_history :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	q_raw, _ := phone_query(r, "q")
	q := strings.trim_space(q_raw)
	if len(q) > 255 do q = clip_utf8(q, 255)
	limit := PHONE_HISTORY_DEFAULT_LIMIT
	if lstr, has := phone_query(r, "limit"); has {
		if n, ok := phone_parse_uint(lstr, PHONE_HISTORY_MAX_LIMIT); ok && n > 0 do limit = n
	}

	arena: mem.Dynamic_Arena
	al := phone_arena_begin(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	live := Live_Hist{al = al, rows = make([dynamic]Hist_Row, 0, 64, al)}
	if !phone_on_main(&live, collect_live_chats) {
		phone_unavailable(res)
		return
	}
	for t in phone_term_rows(al) {
		if t.agent == .Shell && len(t.resume) == 0 do continue
		row := Hist_Row{
			kind    = .Diri_Terminal,
			origin  = .Tui,
			agent   = t.agent,
			ts      = t.sort_ts > 0 ? t.sort_ts : t.updated,
			key     = t.id,
			sid     = t.resume,
			title   = t.title,
			cwd     = t.cwd,
			project = len(t.project) > 0 ? t.project : t.cwd,
		}
		append(&live.rows, row)
	}

	tr_rows := make([dynamic]Hist_Row, 0, 256, al)
	fts_keys := make([dynamic]string, 0, 64, al)
	db_path := phone_history_db_path()
	if db, ok := search_db_open(db_path, read_only = true); ok {
		defer search_db_close(db)
		_ = history_load_transcript_rows(db, nil, nil, &tr_rows, al)
		if len(q) > 0 do history_fts_keys(db, q, &fts_keys, al)
	}
	jdir := len(live.journal_dir) > 0 ? live.journal_dir : fmt.tprintf("%s/journal", phone_data_dir())
	_ = journal_history_rows(jdir, &tr_rows, al)

	merged := make([dynamic]Hist_Row, 0, len(live.rows) + len(tr_rows), al)
	history_merge(live.rows[:], tr_rows[:], &merged)

	view: Hist_View
	defer history_view_destroy(&view)
	now := diri_now_unix()
	history_build_view(merged[:], q, fts_keys[:], diri_os_local_day_start_unix(), now, &view)

	home := phone_history_home()
	sb := strings.builder_make(0, 16 * 1024, context.temp_allocator)
	strings.write_string(&sb, `{"items":[`)
	shown := min(len(view.items), limit)
	pbuf: [256]u8
	for i in 0 ..< shown {
		it := &view.items[i]
		row := &merged[it.row]
		if i > 0 do strings.write_byte(&sb, ',')
		raw_title := history_row_title(row)
		title := history_one_line(raw_title, 160)
		proj := history_home_relative(row.project, home, pbuf[:])
		act := history_action_for(row, false)
		alt := history_action_for(row, true)
		if act == .Resume_Terminal && history_resume_argv(row) == nil do act = .Resume_Chat
		has_alt := row.kind == .Transcript && row.resumable && history_resume_argv(row) != nil && alt != act

		strings.write_string(&sb, `{"key":`)
		phone_json_str(&sb, row.key)
		if len(row.sid) > 0 {
			strings.write_string(&sb, `,"sid":`)
			phone_json_str(&sb, row.sid)
		}
		fmt.sbprintf(&sb, `,"kind":"%s","origin":"%s","agent":`, kind_wire(row.kind), origin_wire(row.origin))
		phone_json_str(&sb, phone_kind_id(row.agent))
		fmt.sbprintf(&sb, `,"section":"%s","action":"%s"`, section_wire(it.section), action_wire(act))
		if has_alt do fmt.sbprintf(&sb, `,"altAction":"%s"`, action_wire(alt))
		strings.write_string(&sb, `,"title":`)
		phone_json_str(&sb, title)
		if len(proj) > 0 {
			strings.write_string(&sb, `,"project":`)
			phone_json_str(&sb, proj)
		}
		if len(row.cwd) > 0 {
			strings.write_string(&sb, `,"cwd":`)
			phone_json_str(&sb, row.cwd)
		}
		fmt.sbprintf(&sb, `,"ts":%d,"archived":%v,"closed":%v,"working":%v,"resumable":%v`,
			row.ts * 1000, row.archived, row.journal && row.closed, row.journal && row.working, row.resumable)
		if it.hl_count > 0 && len(raw_title) > 0 && len(title) == len(raw_title) {
			strings.write_string(&sb, `,"highlights":[`)
			for k in 0 ..< it.hl_count {
				if k > 0 do strings.write_byte(&sb, ',')
				fmt.sbprintf(&sb, `[%d,%d]`, it.hl[k][0], it.hl[k][1])
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"total":%d}`, len(view.items))
	phone_ok(res, strings.to_string(sb))
}

// ── Opening a history row ────────────────────────────────────────────────────

@(private = "file")
Hist_Open_Live :: struct {
	key:       string,
	sid:       string,
	allow_jr:  bool,
	found_id:  string, // heap
	is_term:   bool,
}

@(private = "file")
open_existing_or_journal :: proc(d: ^Daemon, q: ^Hist_Open_Live) {
	// Direct live chat match
	if ti := store_find_thread(&d.state, q.key); ti >= 0 && !d.state.threads[ti].closed_bg {
		if d.state.threads[ti].archived {
			d.state.threads[ti].archived = false
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		_ = phone_mark_row(d, q.key, .Chat, .Unsettle)
		phone_list_changed()
		q.found_id = strings.clone(d.state.threads[ti].id)
		return
	}
	// Existing resumed chat by sid or rs-<safe>
	if len(q.sid) > 0 {
		rs_id := fmt.tprintf("rs-%s", search_safe_id(q.sid))
		for &th in d.state.threads {
			if th.closed_bg do continue
			if th.id == rs_id || th.claude_sid == q.sid || th.codex_sid == q.sid || th.gemini_sid == q.sid || th.grok_sid == q.sid || th.acp_sid == q.sid {
				if th.archived {
					th.archived = false
					daemon_save_state(d)
					daemon_broadcast_state(d)
				}
				_ = phone_mark_row(d, th.id, .Chat, .Unsettle)
				phone_list_changed()
				q.found_id = strings.clone(th.id)
				return
			}
		}
	}
	if !q.allow_jr do return
	journal_daemon_reopen(d, q.key)
	if ti := store_find_thread(&d.state, q.key); ti >= 0 && !d.state.threads[ti].closed_bg {
		if d.state.threads[ti].archived {
			d.state.threads[ti].archived = false
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		_ = phone_mark_row(d, q.key, .Chat, .Unsettle)
		phone_list_changed()
		q.found_id = strings.clone(d.state.threads[ti].id)
	}
}

@(private = "file")
load_transcript_row :: proc(db: Sqlite3, sid: string, allocator := context.temp_allocator) -> (r: Hist_Row, ok: bool) {
	if db == nil || len(sid) == 0 do return
	st := sq_prepare(db, `SELECT s.sid, s.source, s.cwd, s.title, s.path, s.ts, COALESCE(o.origin, -1),
		(SELECT substr(f.body, 1, 200) FROM docs d JOIN fts f ON f.rowid = d.id WHERE d.kind = 2 AND d.key = s.sid AND d.idx = 0)
		FROM sessions s LEFT JOIN origins o ON o.sid = s.sid WHERE s.sid = ? LIMIT 1`)
	if st == nil {
		st = sq_prepare(db, `SELECT s.sid, s.source, s.cwd, s.title, s.path, s.ts, -1,
			(SELECT substr(f.body, 1, 200) FROM docs d JOIN fts f ON f.rowid = d.id WHERE d.kind = 2 AND d.key = s.sid AND d.idx = 0)
			FROM sessions s WHERE s.sid = ? LIMIT 1`)
	}
	if st == nil do return
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, sid)
	if sqlite3_step(st) != SQLITE_ROW do return
	r.kind = .Transcript
	r.source = int(sq_col_i64(st, 1))
	r.agent = history_agent_for_source(r.source)
	r.sid = strings.clone(sq_col_str(st, 0), allocator)
	r.key = r.sid
	r.cwd = strings.clone(sq_col_str(st, 2), allocator)
	r.project = r.cwd
	r.title = strings.clone(sq_col_str(st, 3), allocator)
	r.path = strings.clone(sq_col_str(st, 4), allocator)
	r.ts = sq_col_i64(st, 5)
	r.prompt = strings.clone(history_one_line(sq_col_str(st, 7), HIST_PROMPT_CLIP), allocator)
	r.resumable = (r.source == SRC_CLAUDE || r.source == SRC_CODEX || r.source == SRC_OPENCODE) && len(r.path) > 0 && os.exists(r.path)
	o := sq_col_i64(st, 6)
	if o >= 0 && o <= i64(max(Hist_Origin)) {
		r.origin = Hist_Origin(o)
	} else {
		head := ""
		if r.resumable && r.source != SRC_OPENCODE {
			head_buf := make([]u8, 64 * 1024, context.temp_allocator)
			head = read_file_head(r.path, head_buf)
		}
		r.origin = history_origin_from_head(head, r.source)
	}
	return r, true
}

@(private = "file")
Resume_Chat_Args :: struct {
	tid, provider, sid, title, cwd, gname, gpath, model: string,
	msgs:   []Imported_Msg,
	out_id: string, // heap
}

@(private = "file")
Resume_Term_Args :: struct {
	id, cwd, meta, sid: string,
	agent: Tui_Agent_Kind,
	ok:    bool,
}

phone_history_open :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	key := strings.trim_space(json_obj_str(o, "key", ""))
	kind := strings.trim_space(json_obj_str(o, "kind", ""))
	mode := strings.trim_space(json_obj_str(o, "mode", "default"))
	if len(key) == 0 || len(key) > 256 {
		phone_error(res, 400, "missing session key")
		return
	}
	for c in transmute([]u8)key do if c < 0x20 || c == 0x7f {
		phone_error(res, 400, "invalid session key")
		return
	}

	// 1. Live terminal match (by terminal id or by resumed sid).
	for t in phone_term_rows() {
		if t.id == key || (kind == "transcript" && len(t.resume) > 0 && t.resume == key) {
			Unsettle :: struct { id: string }
			u := Unsettle{t.id}
			_ = phone_on_main(&u, proc(d: ^Daemon, u: ^Unsettle) {
				_ = phone_mark_row(d, u.id, .Term, .Unsettle)
				phone_list_changed()
			})
			phone_spawned_row(res, t.id)
			return
		}
	}

	// 2. Live chat thread, existing resumed chat, or journal reopen.
	live := Hist_Open_Live{
		key      = key,
		sid      = kind == "transcript" ? key : "",
		allow_jr = kind != "transcript",
	}
	if !phone_on_main(&live, open_existing_or_journal) {
		phone_unavailable(res)
		return
	}
	defer delete(live.found_id)
	if len(live.found_id) > 0 {
		phone_spawned_row(res, strings.clone(live.found_id, context.temp_allocator))
		return
	}

	// 3. On-disk transcript from search.sqlite.
	db, db_ok := search_db_open(phone_history_db_path(), read_only = true)
	if !db_ok {
		phone_error(res, 404, "that session isn't in history any more")
		return
	}
	defer search_db_close(db)

	row, found := load_transcript_row(db, key)
	if !found {
		phone_error(res, 404, "that session isn't in history any more")
		return
	}

	act := history_action_for(&row, false)
	switch mode {
	case "chat":
		act = .Resume_Chat
	case "terminal":
		act = (row.resumable && history_resume_argv(&row) != nil) ? .Resume_Terminal : .Resume_Chat
	}
	if act == .Resume_Terminal && history_resume_argv(&row) == nil do act = .Resume_Chat

	if act == .Resume_Terminal {
		cwd := row.cwd
		if len(cwd) == 0 || !os.is_dir(cwd) do cwd = phone_history_home()
		if len(cwd) > 1 do cwd = strings.trim_right(cwd, "/")
		Proj :: struct { dir, project: string }
		pj := Proj{dir = cwd}
		reached_proj := phone_on_main(&pj, proc(d: ^Daemon, p: ^Proj) {
			if gi := phone_ensure_group(d, p.dir); gi >= 0 {
				p.project = strings.clone(strings.trim_right(d.state.groups[gi].path, "/"))
			}
		})
		if !reached_proj {
			phone_unavailable(res)
			return
		}
		defer delete(pj.project)
		project := strings.clone(pj.project, context.temp_allocator)
		title := history_one_line(history_row_title(&row), 160)
		if len(title) == 0 do title = tui_agent_display_name(row.agent)
		id_buf: [32]u8
		id := dterm_new_id(id_buf[:])
		now := diri_now_unix()
		meta := strings.builder_make(context.temp_allocator)
		strings.write_string(&meta, `{"project":`)
		phone_json_str(&meta, project)
		strings.write_string(&meta, `,"title":`)
		phone_json_str(&meta, title)
		fmt.sbprintf(&meta, `,"ts":%d}}`, now)

		ta := Resume_Term_Args{id = id, cwd = cwd, meta = strings.to_string(meta), sid = row.sid, agent = row.agent}
		reached := phone_on_term(&ta, proc(_: ^Daemon, a: ^Resume_Term_Args) {
			t, _ := dterm_int_create(a.id, a.agent, a.cwd, a.meta, 120, 32, resume = a.sid)
			a.ok = t != nil
			if a.ok do phone_term_changed(t)
		})
		if !reached || !ta.ok {
			phone_error(res, 500, "your Mac couldn't resume that terminal")
			return
		}
		Tell :: struct { id, row: string }
		rb := strings.builder_make(context.temp_allocator)
		strings.write_string(&rb, `,"row":{"agent":`)
		phone_json_str(&rb, fmt.tprint(row.agent))
		for kv in ([?][2]string{{"cwd", cwd}, {"project", project}, {"title", title}, {"dt", id}, {"resume", row.sid}}) {
			fmt.sbprintf(&rb, `,"%s":`, kv[0])
			phone_json_str(&rb, kv[1])
		}
		fmt.sbprintf(&rb, `,"ts":%d}}`, now)
		tell := Tell{id, strings.to_string(rb)}
		_ = phone_on_main(&tell, proc(d: ^Daemon, t: ^Tell) {
			_ = phone_tell_app(d, "new_term", "id", t.id, t.row)
		})
		phone_spawned_row(res, id)
		return
	}

	// Resume as chat thread.
	msgs: [dynamic]Imported_Msg
	cwd := row.cwd
	model := ""
	if row.resumable {
		tcwd: string
		if row.source == SRC_OPENCODE {
			msgs, tcwd, model = opencode_read_conversation(row.path, row.sid)
		} else {
			msgs, tcwd = transcript_read_conversation(row.path, row.source, sid = row.sid)
		}
		if len(cwd) == 0 && len(tcwd) > 0 do cwd = strings.clone(tcwd, context.temp_allocator)
		delete(tcwd)
	} else {
		msgs = search_db_session_prompts(db, row.sid)
	}
	defer delete(model)
	defer {
		for m in msgs do delete(m.text)
		delete(msgs)
	}
	first := len(msgs)
	total := 0
	for first > 0 && total + len(msgs[first - 1].text) <= SEARCH_RESUME_MAX_BYTES {
		total += len(msgs[first - 1].text)
		first -= 1
	}
	gpath, gname := "", ""
	if len(cwd) > 1 && path_abs(cwd) {
		gpath = resolve_canonical_repo_root(cwd)
		name_buf: [96]u8
		nn := resolve_project_display_name(gpath, name_buf[:])
		gname = strings.clone(string(name_buf[:nn]), context.temp_allocator)
	}
	provider := search_source_is_claude(row.source) ? "claude" : (row.source == SRC_GEMINI_HISTORY ? "gemini" : (row.source == SRC_OPENCODE ? "opencode" : "codex"))
	sid := row.resumable ? row.sid : ""
	if (row.source == SRC_GEMINI_HISTORY || row.source == SRC_OPENCODE) && len(row.path) > 0 do sid = row.sid
	tid := fmt.tprintf("rs-%s", search_safe_id(row.sid))
	title := history_one_line(history_row_title(&row), 160)

	args := Resume_Chat_Args{
		tid      = tid,
		provider = provider,
		sid      = sid,
		title    = title,
		cwd      = cwd,
		gname    = gname,
		gpath    = gpath,
		model    = model,
		msgs     = msgs[first:],
	}
	reached_chat := phone_on_main(&args, proc(d: ^Daemon, a: ^Resume_Chat_Args) {
		created := daemon_resume_session_create(d, a.tid, a.provider, a.sid, a.title, a.cwd, a.gname, a.gpath, a.msgs, a.model)
		if len(created) > 0 {
			a.out_id = strings.clone(created)
			phone_list_changed()
		}
	})
	if !reached_chat {
		phone_unavailable(res)
		return
	}
	defer delete(args.out_id)
	if len(args.out_id) == 0 {
		phone_error(res, 500, "your Mac couldn't resume that session")
		return
	}
	phone_spawned_row(res, strings.clone(args.out_id, context.temp_allocator))
}

_ :: time.Time{}
_ :: json.Null
