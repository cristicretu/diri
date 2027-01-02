package diri

// T3 Code's chats, as T3 Code keeps them. Everything here only reads.
//
//   <home>/.t3/userdata/statev2.sqlite   0.1.0 and later
//   <home>/.t3/userdata/state.sqlite     before that
//   <home>/.t3/userdata/server-runtime.json   the pid of the T3 Code that is running
//
// statev2.sqlite also holds the old tables: a chat from before 0.1.0 is listed in the new ones, and
// its messages stay in the old ones until T3 Code opens it. Columns came one migration at a time,
// so the old tables are read by what they have.
//
// A chat runs on Claude Code or Codex underneath, and names the session there. When that session is
// still on disk in the usual place, Diri goes on with it. When it isn't (cleaned up, another account's
// folder, a worktree that is gone), the chat's own words are what goes on.
//
// t3_import.odin brings the chats over.

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

T3_MAX_MSGS  :: 200        // newest turns brought over, per chat
T3_MAX_BYTES :: 256 * 1024 // ... and of their text

T3_Kind :: enum u8 {
	V1,
	V2,
}

T3_Db :: struct {
	db:   Sqlite3,
	kind: T3_Kind,
	temp: string, // a copy to delete on close, "" = T3 Code's own file
}

// One chat, without its messages.
T3_Row :: struct {
	id, title:     string,
	provider:      string, // "claude", "codex", ... as daemon_resume_session_create names them; "" = one Diri doesn't have
	sid:           string, // its session in that agent
	model:         string,
	project:       string, // folder
	project_name:  string,
	worktree, cwd: string,
	updated:       i64,
	pinned:        bool,
	open:          bool, // in T3 Code's list: not archived, not settled
	asks:          bool, // it asks before each action
}

// ── Where ────────────────────────────────────────────────────────────────────

t3_dir :: proc(home: string, allocator := context.temp_allocator) -> string {
	h := strings.trim_right(home, "/\\")
	if v, ok := os.lookup_env("T3CODE_HOME", context.temp_allocator); ok {
		// Another home than the person's (a test, a render) never leads to their real chats.
		if v = strings.trim_right(v, "/\\"); path_abs(v) && strings.has_prefix(v, h) do return strings.clone(v, allocator)
	}
	return fmt.aprintf("%s/.t3", h, allocator = allocator)
}

t3_db_path :: proc(dir: string) -> (path: string, kind: T3_Kind) {
	if p := fmt.tprintf("%s/userdata/statev2.sqlite", dir); os.exists(p) do return p, .V2
	if p := fmt.tprintf("%s/userdata/state.sqlite", dir); os.exists(p) do return p, .V1
	return "", .V1
}

// ── Open ─────────────────────────────────────────────────────────────────────

@(private = "file")
t3_try :: proc(name: cstring, flags: c.int) -> Sqlite3 {
	db: Sqlite3
	if sqlite3_open_v2(name, &db, flags, nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return nil
	}
	sqlite3_busy_timeout(db, 200) // the daemon waits here
	st := sq_prepare(db, "SELECT count(*) FROM sqlite_master") // the file is only read now
	ok := st != nil && sqlite3_step(st) == SQLITE_ROW
	if st != nil do sqlite3_finalize(st)
	if ok do return db
	sqlite3_close_v2(db)
	return nil
}

@(private = "file")
t3_uri :: proc(path: string) -> cstring {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, len(path) > 0 && path[0] == '/' ? "file:" : "file:/") // "C:/…" needs the slash
	for b in transmute([]u8)path {
		switch b {
		case '%', '?', '#': fmt.sbprintf(&sb, "%%%02X", b)
		case '\\':          strings.write_byte(&sb, '/')
		case:               strings.write_byte(&sb, b)
		}
	}
	strings.write_string(&sb, "?immutable=1")
	return strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator)
}

// `scratch`: a folder for a copy, needed only after T3 Code was killed mid-write.
t3_open :: proc(dir, scratch: string) -> (out: T3_Db, ok: bool) {
	path: string
	path, out.kind = t3_db_path(dir)
	if len(path) == 0 do return
	ro := c.int(SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
	// While T3 Code is closed there is no shared-memory file. Apple's SQLite won't open the file
	// read-only then; the one on Linux and Windows does, and leaves a new -wal and -shm beside T3
	// Code's file. So the plain way is only for when T3 Code has it open, or it keeps no log.
	if os.exists(fmt.tprintf("%s-shm", path)) || !t3_is_wal(path) {
		if out.db = t3_try(strings.clone_to_cstring(path, context.temp_allocator), ro); out.db != nil do return out, true
	}
	// With nothing left in the log, the file alone is all of it.
	wal := fmt.tprintf("%s-wal", path)
	fi, err := os.stat(wal, context.temp_allocator)
	if err != nil || fi.size == 0 {
		SQLITE_OPEN_URI :: 0x00000040
		out.db = t3_try(t3_uri(path), ro | SQLITE_OPEN_URI)
		return out, out.db != nil
	}
	if len(scratch) == 0 do return
	to := fmt.aprintf("%s/t3-copy.sqlite", scratch)
	if os.copy_file(to, path) != nil || os.copy_file(fmt.tprintf("%s-wal", to), wal) != nil {
		t3_drop_copy(to)
		return
	}
	diri_posix_chmod_0600(to)
	diri_posix_chmod_0600(fmt.tprintf("%s-wal", to))
	out.temp = to
	out.db = t3_try(strings.clone_to_cstring(to, context.temp_allocator), c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX))
	if out.db == nil {
		t3_drop_copy(to)
		out.temp = ""
	}
	return out, out.db != nil
}

// The file's header says it keeps a log (write-ahead): bytes 18 and 19 are 2.
@(private = "file")
t3_is_wal :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	head: [20]u8
	n, _ := os.read(f, head[:])
	return n == len(head) && head[18] == 2 && head[19] == 2
}

@(private = "file")
t3_drop_copy :: proc(path: string) {
	for ext in ([]string{"", "-wal", "-shm"}) do os.remove(fmt.tprintf("%s%s", path, ext))
	delete(path)
}

t3_close :: proc(t: ^T3_Db) {
	if t.db != nil do sqlite3_close_v2(t.db)
	if len(t.temp) > 0 do t3_drop_copy(t.temp)
	t^ = {}
}

// ── Rows ─────────────────────────────────────────────────────────────────────

@(private = "file")
t3_has_table :: proc(db: Sqlite3, name: string) -> bool {
	st := sq_prepare(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1")
	if st == nil do return false
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, name)
	return sqlite3_step(st) == SQLITE_ROW
}

// "p.col", or NULL where this T3 Code didn't have it yet.
@(private = "file")
t3_col :: proc(db: Sqlite3, table, alias, col: string) -> string {
	st := sq_prepare(db, fmt.tprintf("SELECT 1 FROM pragma_table_info('%s') WHERE name='%s'", table, col))
	if st == nil do return "NULL"
	defer sqlite3_finalize(st)
	return sqlite3_step(st) == SQLITE_ROW ? fmt.tprintf("%s.%s", alias, col) : "NULL"
}

t3_unix :: proc(iso: string) -> i64 {
	if len(iso) == 0 do return 0
	t, n := time.iso8601_to_time_utc(iso)
	return n > 0 ? time.to_unix_seconds(t) : 0
}

// T3 Code's name for an agent, or for an account of one ("claudeAgent", "codex", "claude_work").
t3_provider :: proc(name: string) -> string {
	low := strings.to_lower(name, context.temp_allocator)
	switch {
	case strings.contains(low, "claude"):      return "claude"
	case strings.contains(low, "codex"):       return "codex"
	case strings.contains(low, "opencode"):    return "opencode"
	case strings.contains(low, "gemini"), strings.contains(low, "antigravity"): return "gemini"
	case strings.contains(low, "grok"), strings.contains(low, "cursor"): return "grok"
	}
	return ""
}

// The session named by T3 Code's own resume record: {"threadId", "resume"} for Claude, where threadId
// is T3 Code's, and {"threadId"} for the others.
@(private = "file")
t3_cursor_sid :: proc(provider, cursor: string) -> string {
	v, err := json.parse(transmute([]u8)cursor, allocator = context.temp_allocator)
	if err != nil do return ""
	o, _ := v.(json.Object)
	return json_obj_str(o, provider == "claude" ? "resume" : "threadId", "")
}

// Every chat that isn't deleted, newest first, or only `only`. Agents' own sub-chats are left out: their
// parent has the answer.
t3_rows :: proc(t: ^T3_Db, only := "", allocator := context.allocator) -> [dynamic]T3_Row {
	out := make([dynamic]T3_Row, allocator)
	seen := make(map[string]bool, 64, context.temp_allocator)
	runtime := t3_has_table(t.db, "provider_session_runtime")
	rt := runtime ? "r.resume_cursor_json, json_extract(r.runtime_payload_json,'$.cwd')" : "NULL, NULL"
	name := runtime ? "r.provider_name" : "NULL"
	rt_join := runtime ? "LEFT JOIN provider_session_runtime r ON r.thread_id = t.thread_id" : ""
	where_one := len(only) > 0 ? "AND t.thread_id = ?1" : ""
	if t.kind == .V2 && t3_has_table(t.db, "orchestration_v2_projection_threads") {
		t3_collect(t.db, &out, &seen, only, allocator, fmt.tprintf(
			`SELECT t.thread_id, t.title, coalesce(n.driver, %s, t.default_provider), json_extract(n.payload_json,'$.nativeThreadRef.nativeId'),
			json_extract(t.payload_json,'$.modelSelection.model'), p.workspace_root, p.title, json_extract(t.payload_json,'$.worktreePath'),
			t.updated_at, json_extract(t.payload_json,'$.pinnedAt'), t.archived_at, json_extract(t.payload_json,'$.settledOverride'),
			json_extract(t.payload_json,'$.settledAt'), t.runtime_mode, %s
			FROM orchestration_v2_projection_threads t
			LEFT JOIN projection_projects p ON p.project_id = t.project_id
			LEFT JOIN orchestration_v2_projection_provider_threads n ON n.provider_thread_id = t.active_provider_thread_id
			%s
			WHERE t.deleted_at IS NULL AND coalesce(json_extract(t.payload_json,'$.lineage.relationshipToParent'),'') <> 'subagent' %s
			ORDER BY t.updated_at DESC`,
			name, rt, rt_join, where_one))
	}
	if t3_has_table(t.db, "projection_threads") {
		T :: "projection_threads"
		t3_collect(t.db, &out, &seen, only, allocator, fmt.tprintf(
			`SELECT t.thread_id, t.title, %s, NULL, json_extract(%s,'$.model'), p.workspace_root, p.title, t.worktree_path, t.updated_at, %s, %s, %s, %s, %s, %s
			FROM projection_threads t LEFT JOIN projection_projects p ON p.project_id = t.project_id %s
			WHERE t.deleted_at IS NULL %s ORDER BY t.updated_at DESC`,
			name, t3_col(t.db, T, "t", "model_selection_json"), t3_col(t.db, T, "t", "pinned_at"),
			t3_col(t.db, T, "t", "archived_at"), t3_col(t.db, T, "t", "settled_override"), t3_col(t.db, T, "t", "settled_at"),
			t3_col(t.db, T, "t", "runtime_mode"), rt,
			rt_join, where_one))
	}
	return out
}

@(private = "file")
t3_collect :: proc(db: Sqlite3, out: ^[dynamic]T3_Row, seen: ^map[string]bool, only: string, allocator: mem.Allocator, sql: string) {
	st := sq_prepare(db, sql)
	if st == nil do return
	defer sqlite3_finalize(st)
	if len(only) > 0 do sq_bind_str(st, 1, only)
	for sqlite3_step(st) == SQLITE_ROW {
		id := sq_col_str(st, 0)
		if len(id) == 0 || id in seen do continue
		seen[strings.clone(id, context.temp_allocator)] = true
		r := T3_Row{
			id           = strings.clone(id, allocator),
			title        = strings.clone(strings.trim_space(sq_col_str(st, 1)), allocator),
			provider     = t3_provider(sq_col_str(st, 2)),
			model        = strings.clone(sq_col_str(st, 4), allocator),
			project      = strings.clone(strings.trim_right(path_clean(sq_col_str(st, 5)), "/"), allocator),
			project_name = strings.clone(sq_col_str(st, 6), allocator),
			worktree     = strings.clone(sq_col_str(st, 7), allocator),
			updated      = t3_unix(sq_col_str(st, 8)),
			pinned       = len(sq_col_str(st, 9)) > 0,
			asks         = sq_col_str(st, 13) == "approval-required",
			cwd          = strings.clone(sq_col_str(st, 15), allocator),
		}
		settled := sq_col_str(st, 11)
		r.open = len(sq_col_str(st, 10)) == 0 && settled != "settled" && (settled == "active" || len(sq_col_str(st, 12)) == 0)
		sid := sq_col_str(st, 3)
		if len(sid) == 0 do sid = t3_cursor_sid(r.provider, sq_col_str(st, 14))
		if diri1_is_safe_resume_id(sid) do r.sid = strings.clone(sid, allocator)
		append(out, r)
	}
}

t3_row_destroy :: proc(r: ^T3_Row, allocator := context.allocator) {
	for s in ([]string{r.id, r.title, r.sid, r.model, r.project, r.project_name, r.worktree, r.cwd}) do delete(s, allocator)
	r^ = {}
}

// ── Messages ─────────────────────────────────────────────────────────────────

// The newest turns, oldest first; what the agent wrote between two messages is one reply.
// Turns that were rolled back, or still wait in T3 Code's queue, never happened.
t3_messages :: proc(t: ^T3_Db, id: string, allocator := context.allocator, legacy: ^[dynamic]string = nil) -> [dynamic]Imported_Msg {
	out := make([dynamic]Imported_Msg, allocator)
	if t.kind == .V2 {
		ok := t3_read_messages(t.db, id, &out, allocator, legacy, `SELECT m.role, json_extract(m.payload_json,'$.text') FROM orchestration_v2_projection_messages m
			WHERE m.thread_id = ?1 AND m.role IN ('user','assistant') AND (m.run_id IS NULL OR m.run_id NOT IN
			(SELECT run_id FROM orchestration_v2_projection_runs WHERE thread_id = ?1 AND status IN ('rolled_back','queued')))
			ORDER BY m.created_at DESC, m.message_id DESC`)
		if ok && len(out) > 0 do return out
		if !t3_may_read_legacy(t.db, id, ok) do return nil
	}
	ok := t3_read_messages(t.db, id, &out, allocator, legacy, `SELECT role, text FROM projection_thread_messages
		WHERE thread_id = ?1 AND role IN ('user','assistant') ORDER BY created_at DESC, message_id DESC`)
	if !ok do return nil
	return out
}

// V1 can contain an old copy of a migrated chat. Only use it when the
// modern messages table is absent, or it has no transcript for this chat.
// In particular, filtering out a queued or rolled-back turn must not
// resurrect the same message from V1.
@(private = "file")
t3_may_read_legacy :: proc(db: Sqlite3, id: string, read_ok: bool) -> bool {
	if !read_ok {
		st := sq_prepare(db, "SELECT 1 FROM sqlite_master WHERE name='orchestration_v2_projection_messages'")
		if st == nil do return false
		defer sqlite3_finalize(st)
		return sqlite3_step(st) == SQLITE_DONE
	}
	st := sq_prepare(db, "SELECT 1 FROM orchestration_v2_projection_messages WHERE thread_id=?1 AND role IN ('user','assistant') LIMIT 1")
	if st == nil do return false
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, id)
	return sqlite3_step(st) == SQLITE_DONE
}

@(private = "file")
t3_read_messages :: proc(db: Sqlite3, id: string, out: ^[dynamic]Imported_Msg, allocator: mem.Allocator, legacy: ^[dynamic]string, sql: string) -> bool {
	st := sq_prepare(db, sql)
	if st == nil do return false
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, id)
	// The rows arrive backwards. Keep the question and all the parts of its
	// reply together. The search preview limit doesn't apply to a chat.
	parts := make([dynamic]string, context.temp_allocator)
	reply_bytes := 0
	left := T3_MAX_BYTES
	for len(out) < T3_MAX_MSGS && left > 0 {
		rc := sqlite3_step(st)
		if rc == SQLITE_DONE {
			// A transcript can start with the agent speaking.
			if reply_bytes > 0 && reply_bytes <= left {
				append(out, Imported_Msg{false, t3_join_reply(parts[:], allocator, legacy)})
			} else if reply_bytes > left && len(out) == 0 {
				append(out, Imported_Msg{false, strings.clone(T3_OMITTED, allocator)})
			}
			break
		}
		if rc != SQLITE_ROW {
			// A later sqlite3_step can fail after several complete turns.
			// Never publish a partial transcript, even if its first turn fits.
			if legacy != nil do clear(legacy)
			t3_messages_destroy(out, allocator)
			return false
		}
		text := sq_col_str(st, 1)
		if len(strings.trim_space(text)) == 0 do continue
		if sq_col_str(st, 0) != "user" {
			if reply_bytes > left do continue // oversized newest reply: still find its question
			if len(parts) > 0 do reply_bytes += 2 // the separator
			reply_bytes += len(text)
			if reply_bytes <= left do append(&parts, strings.clone(text, context.temp_allocator))
			else if len(out) > 0 do break
			continue
		}

		if len(out) + 1 + int(reply_bytes > 0) > T3_MAX_MSGS do break
		if len(text) + reply_bytes > left {
			if len(out) > 0 do break // the older turn doesn't fit
			// Even the newest turn exceeds the whole chat budget. Keep the
			// smaller message if possible. Never silently cut a code block or glyph.
			if reply_bytes > 0 && reply_bytes <= left - len(T3_OMITTED) && reply_bytes < len(text) {
				append(out, Imported_Msg{false, t3_join_reply(parts[:], allocator, legacy)})
				text = T3_OMITTED
			} else {
				if reply_bytes > 0 {
					append(out, Imported_Msg{false, strings.clone(T3_OMITTED, allocator)})
					left -= len(T3_OMITTED)
				}
				if len(text) > left do text = T3_OMITTED
			}
			append(out, Imported_Msg{true, strings.clone(text, allocator)})
			break
		}
		if reply_bytes > 0 do append(out, Imported_Msg{false, t3_join_reply(parts[:], allocator, legacy)})
		copy := strings.clone(text, allocator)
		append(out, Imported_Msg{true, copy})
		if legacy != nil do append(legacy, strings.trim_space(copy))
		left -= len(text) + reply_bytes
		clear(&parts)
		reply_bytes = 0
	}
	for i in 0 ..< len(out) / 2 do out[i], out[len(out) - 1 - i] = out[len(out) - 1 - i], out[i]
	return true
}

T3_OMITTED :: "[Message too long to import. Open it in T3 Code.]"

@(private = "file")
t3_join_reply :: proc(parts: []string, allocator: mem.Allocator, legacy: ^[dynamic]string) -> string {
	for i in 0 ..< len(parts) / 2 do parts[i], parts[len(parts) - 1 - i] = parts[len(parts) - 1 - i], parts[i]
	text := strings.join(parts, "\n\n", allocator)
	if legacy != nil {
		// Old previews stripped each row before joining. Reconstruct them from
		// the same SQLite snapshot, before the next reply reuses this buffer.
		for &part in parts do part = strings.trim_space(part)
		append(legacy, strings.join(parts, "\n\n", context.temp_allocator))
	}
	return text
}

t3_messages_destroy :: proc(msgs: ^[dynamic]Imported_Msg, allocator := context.allocator) {
	for m in msgs do delete(m.text, allocator)
	delete(msgs^)
	msgs^ = nil
}

// ── Running ──────────────────────────────────────────────────────────────────

// T3 Code is open: it notes its pid when it starts and removes the note when it quits.
t3_is_open :: proc(dir: string) -> bool {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/userdata/server-runtime.json", dir), context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return false
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != nil do return false
	o, _ := v.(json.Object)
	pid := i32(json_obj_i64(o, "pid", 0))
	if !dup_pid_alive(pid) do return false
	// Left by a crash, and the pid is another program's by now: that one started after the note.
	noted := t3_unix(json_obj_str(o, "startedAt", ""))
	if _, started, ok := dup_pid_info(pid); ok && noted > 0 && started > noted + 5 do return false
	return true
}

// T3 Code's agent is in a turn on this chat, waits for an answer in it, or is about to start one.
t3_chat_busy :: proc(t: ^T3_Db, id: string) -> bool {
	st: Sqlite3_Stmt
	if t.kind == .V2 {
		st = sq_prepare(t.db, "SELECT 1 FROM orchestration_v2_projection_runs WHERE thread_id = ?1 AND status IN ('preparing','queued','starting','running','waiting') LIMIT 1")
	} else {
		st = sq_prepare(t.db, "SELECT 1 FROM projection_thread_sessions WHERE thread_id = ?1 AND status IN ('starting','running') LIMIT 1")
	}
	if st == nil do return false
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, id)
	return sqlite3_step(st) == SQLITE_ROW
}

// When T3 Code last changed the chat. 0 = it no longer has it.
t3_updated :: proc(t: ^T3_Db, id: string) -> i64 {
	for table in ([]string{"orchestration_v2_projection_threads", "projection_threads"}) {
		st := sq_prepare(t.db, fmt.tprintf("SELECT updated_at FROM %s WHERE thread_id = ?1 AND deleted_at IS NULL", table))
		if st == nil do continue
		defer sqlite3_finalize(st)
		sq_bind_str(st, 1, id)
		if sqlite3_step(st) == SQLITE_ROW do return t3_unix(sq_col_str(st, 0))
	}
	return 0
}

// Changes whenever T3 Code writes anything.
t3_stamp :: proc(dir: string) -> (sig: u64) {
	path, _ := t3_db_path(dir)
	if len(path) == 0 do return 0
	for p in ([]string{path, fmt.tprintf("%s-wal", path)}) {
		fi, err := os.stat(p, context.temp_allocator)
		if err != nil do continue
		sig = sig * 1_099_511_628_211 ~ u64(fi.size) ~ u64(time.to_unix_nanoseconds(fi.modification_time))
	}
	return sig
}

// ── The agents' own sessions ─────────────────────────────────────────────────

// What Claude Code and Codex still have on disk, in the folders Diri's own agents use.
T3_Sessions :: struct {
	claude: map[string]string, // session -> its project folder's name under ~/.claude/projects
	codex:  map[string]bool,
}

t3_sessions_read :: proc(home: string, allocator := context.allocator) -> (s: T3_Sessions) {
	s.claude = make(map[string]string, 256, allocator)
	s.codex = make(map[string]bool, 256, allocator)
	h := strings.trim_right(home, "/\\")
	if dirs, err := os.read_all_directory_by_path(fmt.tprintf("%s/.claude/projects", h), context.temp_allocator); err == nil {
		for d in dirs {
			if d.type != .Directory do continue
			files, ferr := os.read_all_directory_by_path(d.fullpath, context.temp_allocator)
			if ferr != nil do continue
			folder := ""
			for f in files {
				if !strings.has_suffix(f.name, ".jsonl") do continue
				if len(folder) == 0 do folder = strings.clone(d.name, allocator)
				s.claude[strings.clone(f.name[:len(f.name) - 6], allocator)] = folder
			}
		}
	}
	t3_codex_walk(&s, fmt.tprintf("%s/.codex/sessions", h), 0, allocator)
	return
}

// sessions/2026/12/22/rollout-<time>-<id>.jsonl
@(private = "file")
t3_codex_walk :: proc(s: ^T3_Sessions, dir: string, depth: int, allocator: mem.Allocator) {
	ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for e in ents {
		if e.type == .Directory {
			if depth < 3 do t3_codex_walk(s, e.fullpath, depth + 1, allocator)
			continue
		}
		if !strings.has_prefix(e.name, "rollout-") || !strings.has_suffix(e.name, ".jsonl") || len(e.name) < 36 + 6 do continue
		stem := e.name[:len(e.name) - 6]
		s.codex[strings.clone(stem[len(stem) - 36:], allocator)] = true
	}
}

// The folder the chat goes on in, and its session when the agent can still open it there. Claude Code
// finds a session only from the folder it began in.
t3_place :: proc(r: ^T3_Row, s: ^T3_Sessions, home: string) -> (cwd, sid: string) {
	here :: proc(p, home: string) -> bool {
		return len(p) > 0 && path_abs(p) && (path_is_tcc_protected(p, home) || os.is_dir(p)) // looking there would ask the person first
	}
	switch {
	case here(r.worktree, home): cwd = r.worktree
	case len(r.worktree) == 0 && here(r.cwd, home): cwd = r.cwd
	case: cwd = r.project
	}
	if len(r.sid) == 0 do return
	switch r.provider {
	case "claude":
		if folder, ok := s.claude[r.sid]; ok && folder == dup_claude_project_dir(strings.trim_right(cwd, "/")) do sid = r.sid
	case "codex":
		if r.sid in s.codex do sid = r.sid
	}
	return
}
