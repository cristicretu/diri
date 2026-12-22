package diri

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// A made-up T3 Code home for the tests and `--render-welcome`: the columns t3_code.odin reads, as
// T3 Code 0.1.17 (V2) and 0.0.x before settling and pinning (V1) make them.

T3_Fix_Chat :: struct {
	id, title, project: string, // project: a folder
	provider, sid:      string, // T3 Code's name for the agent, and the agent's session
	model:              string,
	worktree:           string,
	days_ago:           int,
	pinned, archived, settled, asks, subagent: bool,
	run:                string, // its last run's status, "" = none
	msgs:               []string, // "u:…" and "a:…"
}

t3_fix_iso :: proc(unix: i64) -> string {
	y, mo, da := time.date(time.unix(unix, 0))
	h, mi, s := time.clock_from_time(time.unix(unix, 0))
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02d.000Z", y, int(mo), da, h, mi, s)
}

t3_fix_open :: proc(home: string, kind := T3_Kind.V2) -> Sqlite3 {
	dir := fmt.tprintf("%s/.t3/userdata", home)
	wl_mkdir_all(dir)
	db: Sqlite3
	if sqlite3_open_v2(fmt.ctprintf("%s/%s", dir, kind == .V2 ? "statev2.sqlite" : "state.sqlite"), &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE), nil) != SQLITE_OK do return nil
	_ = sq_exec(db, "PRAGMA journal_mode=WAL")
	_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS projection_projects (project_id TEXT PRIMARY KEY, title TEXT, workspace_root TEXT, deleted_at TEXT)`)
	_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS provider_session_runtime (thread_id TEXT PRIMARY KEY, provider_name TEXT, resume_cursor_json TEXT, runtime_payload_json TEXT)`)
	_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, worktree_path TEXT, runtime_mode TEXT, model_selection_json TEXT, updated_at TEXT, deleted_at TEXT, archived_at TEXT)`)
	_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS projection_thread_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, role TEXT, text TEXT, created_at TEXT)`)
	_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS projection_thread_sessions (thread_id TEXT PRIMARY KEY, status TEXT)`)
	if kind == .V2 {
		_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, default_provider TEXT, runtime_mode TEXT, active_provider_thread_id TEXT, updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT)`)
		_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, driver TEXT, payload_json TEXT)`)
		_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT)`)
		_ = sq_exec(db, `CREATE TABLE IF NOT EXISTS orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT, role TEXT, created_at TEXT, payload_json TEXT)`)
	}
	return db
}

// As T3 Code leaves it when it quits: one file. Apple's SQLite would keep the log beside it.
t3_fix_close :: proc(db: Sqlite3, home: string, kind := T3_Kind.V2) {
	_ = sq_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
	sqlite3_close_v2(db)
	for ext in ([]string{"-wal", "-shm"}) do os.remove(fmt.tprintf("%s/.t3/userdata/%s%s", home, kind == .V2 ? "statev2.sqlite" : "state.sqlite", ext))
}

@(private = "file")
q :: proc(s: string) -> string {
	if len(s) == 0 do return "NULL"
	r, _ := strings.replace_all(s, "'", "''", context.temp_allocator)
	return fmt.tprintf("'%s'", r)
}

@(private = "file")
j :: proc(s: string) -> string {
	if len(s) == 0 do return "null"
	sb := strings.builder_make(context.temp_allocator)
	json_write_str(&sb, s)
	return strings.to_string(sb)
}

t3_fix_say :: proc(db: Sqlite3, kind: T3_Kind, id: string, n: int, at: i64, msg: string, run := "") {
	role := msg[0] == 'u' ? "user" : "assistant"
	if kind == .V2 {
		_ = sq_exec(db, fmt.tprintf("INSERT INTO orchestration_v2_projection_messages VALUES('%s-%03d','%s',%s,'%s','%s',%s)", id, n, id, q(run), role, t3_fix_iso(at), q(fmt.tprintf(`{{"text":%s}}`, j(msg[2:])))))
	} else {
		_ = sq_exec(db, fmt.tprintf("INSERT INTO projection_thread_messages VALUES('%s-%03d','%s','%s',%s,'%s')", id, n, id, role, q(msg[2:]), t3_fix_iso(at)))
	}
}

t3_fix_add :: proc(db: Sqlite3, kind: T3_Kind, ch: T3_Fix_Chat) {
	at := diri_now_unix() - i64(ch.days_ago) * 86_400 - 600
	project := strings.trim_right(ch.project, "/")
	_ = sq_exec(db, fmt.tprintf("INSERT OR IGNORE INTO projection_projects VALUES(%s,%s,%s,NULL)", q(project), q(project[strings.last_index_byte(project, '/') + 1:]), q(project)))
	mode := ch.asks ? "approval-required" : "full-access"
	archived := ch.archived ? q(t3_fix_iso(at)) : "NULL"
	model := fmt.tprintf(`{{"instanceId":%s,"model":%s}}`, j(ch.provider), j(ch.model))
	if kind == .V2 {
		_ = sq_exec(db, fmt.tprintf("INSERT INTO orchestration_v2_projection_provider_threads VALUES('n-%s',%s,%s)", ch.id, q(ch.provider), q(fmt.tprintf(`{{"nativeThreadRef":{{"nativeId":%s}}}}`, j(ch.sid)))))
		payload := fmt.tprintf(`{{"modelSelection":%s,"worktreePath":%s,"pinnedAt":%s,"settledOverride":%s,"settledAt":null,"lineage":{{"relationshipToParent":%s}}}}`,
			model, j(ch.worktree), j(ch.pinned ? t3_fix_iso(at) : ""), j(ch.settled ? "settled" : ""), j(ch.subagent ? "subagent" : ""))
		_ = sq_exec(db, fmt.tprintf("INSERT INTO orchestration_v2_projection_threads VALUES('%s',%s,%s,%s,'%s','n-%s','%s',%s,NULL,%s)",
			ch.id, q(project), q(ch.title), q(ch.provider), mode, ch.id, t3_fix_iso(at), archived, q(payload)))
		if len(ch.run) > 0 do _ = sq_exec(db, fmt.tprintf("INSERT INTO orchestration_v2_projection_runs VALUES('r-%s','%s','%s')", ch.id, ch.id, ch.run))
	} else {
		cursor := strings.contains(ch.provider, "claude") ? fmt.tprintf(`{{"threadId":"%s","resume":%s}}`, ch.id, j(ch.sid)) : fmt.tprintf(`{{"threadId":%s}}`, j(ch.sid))
		_ = sq_exec(db, fmt.tprintf("INSERT INTO provider_session_runtime VALUES('%s',%s,%s,%s)", ch.id, q(ch.provider), q(cursor), q(fmt.tprintf(`{{"cwd":%s}}`, j(project)))))
		_ = sq_exec(db, fmt.tprintf("INSERT INTO projection_threads VALUES('%s',%s,%s,%s,'%s',%s,'%s',NULL,%s)",
			ch.id, q(project), q(ch.title), q(ch.worktree), mode, q(model), t3_fix_iso(at), archived))
		if len(ch.run) > 0 do _ = sq_exec(db, fmt.tprintf("INSERT INTO projection_thread_sessions VALUES('%s','%s')", ch.id, ch.run))
	}
	for m, i in ch.msgs do t3_fix_say(db, kind, ch.id, i, at - i64(len(ch.msgs) - i) * 60, m)
}
