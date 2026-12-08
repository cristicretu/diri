package diri

// Gemini (agy / Antigravity CLI) sessions in history and search, like Claude Code and Codex.
//
//   ~/.gemini/antigravity-cli/brain/<conversation id>/.system_generated/logs/transcript.jsonl
//       every conversation, headless (`agy -p`, what Diri chats run) and interactive: the
//       USER_INPUT steps hold the prompts as "<USER_REQUEST>...</USER_REQUEST>".
//   ~/.gemini/antigravity-cli/history.jsonl
//       interactive prompts {display, timestamp (ms), workspace, conversationId}; also the only
//       place that knows a conversation's folder.
//
// Both become SRC_GEMINI_HISTORY sessions keyed by the conversation id (prompts only; opening
// one seeds a Diri chat that resumes it with that id).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

SRC_GEMINI_HISTORY :: 5

// The request text of one USER_INPUT step, "" for anything else.
gemini_transcript_prompt :: proc(obj: json.Object) -> string {
	if json_obj_str(obj, "type", "") != "USER_INPUT" do return ""
	c := json_obj_str(obj, "content", "")
	if i := strings.index(c, "<USER_REQUEST>"); i >= 0 {
		c = c[i + len("<USER_REQUEST>"):]
		if e := strings.index(c, "</USER_REQUEST>"); e >= 0 do c = c[:e]
	}
	return strings.trim_space(c)
}

gemini_ts_from_iso :: proc(s: string) -> i64 {
	t, _, consumed := time.iso8601_to_time_and_offset(s)
	return consumed > 0 ? time.time_to_unix(t) : 0
}

search_index_gemini_transcript :: proc(db: Sqlite3, sid, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	need, from := file_needs_scan(&rec, mtime, size)
	if !need do return
	stats.files_parsed += 1
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	acc := Session_Acc{sid = sid, source = SRC_GEMINI_HISTORY}
	if from == 0 {
		session_drop(db, sid)
	} else {
		session_load(db, sid, &acc)
	}
	acc.source = SRC_GEMINI_HISTORY
	acc.path = path
	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, from) do return
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 || len(line) > SEARCH_LINE_MAX_BYTES || !strings.contains(line, `"USER_INPUT"`) do continue
		free_all(la.alloc)
		val, err := json.parse(transmute([]u8)line, allocator = la.alloc)
		if err != .None do continue
		obj, is_o := val.(json.Object)
		if !is_o do continue
		text := gemini_transcript_prompt(obj)
		if len(text) == 0 || transcript_is_noise_prompt(text) || transcript_is_slash_command(text) do continue
		session_add_prompt(db, &acc, text, gemini_ts_from_iso(json_obj_str(obj, "created_at", "")))
		stats.prompts_added += 1
	}
	if acc.n_prompts > 0 do session_save(db, &acc)
	file_rec_save(db, path, mtime, size, r.line_end, sid)
}

// history.jsonl: folders for transcript sessions, prompts for conversations whose transcript is gone.
search_index_gemini_history :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	need, from := file_needs_scan(&rec, mtime, size)
	if !need do return
	stats.files_parsed += 1
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	if from == 0 {
		ids := make([dynamic]string, 0, 64, context.temp_allocator)
		if st := sq_prepare(db, "SELECT sid FROM sessions WHERE source=? AND path=''"); st != nil {
			sq_bind_i64(st, 1, SRC_GEMINI_HISTORY)
			for sqlite3_step(st) == SQLITE_ROW do append(&ids, strings.clone(sq_col_str(st, 0), context.temp_allocator))
			sqlite3_finalize(st)
		}
		for id in ids do session_drop(db, id)
	}
	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, from) do return
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	accs := make(map[string]^Session_Acc, 64, context.temp_allocator)
	order := make([dynamic]^Session_Acc, 0, 64, context.temp_allocator)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 || len(line) > SEARCH_LINE_MAX_BYTES || !strings.contains(line, `"conversationId"`) do continue
		free_all(la.alloc)
		val, err := json.parse(transmute([]u8)line, allocator = la.alloc)
		if err != .None do continue
		obj, is_o := val.(json.Object)
		if !is_o do continue
		sid := json_obj_str(obj, "conversationId", "")
		text := strings.trim_space(json_obj_str(obj, "display", ""))
		if len(sid) == 0 do continue
		acc, has := accs[sid]
		if !has {
			acc = new(Session_Acc, context.temp_allocator)
			acc^ = Session_Acc{sid = strings.clone(sid, context.temp_allocator), source = SRC_GEMINI_HISTORY}
			session_load(db, acc.sid, acc)
			accs[acc.sid] = acc
			append(&order, acc)
		}
		if acc.exists && acc.source != SRC_GEMINI_HISTORY do continue
		if len(acc.cwd) == 0 {
			if ws := json_obj_str(obj, "workspace", ""); len(ws) > 0 do acc.cwd = strings.clone(ws, context.temp_allocator)
		}
		if len(acc.path) > 0 do continue // the transcript holds the prompts
		if len(text) == 0 || transcript_is_noise_prompt(text) || transcript_is_slash_command(text) do continue
		session_add_prompt(db, acc, text, json_obj_i64(obj, "timestamp", 0) / 1000)
		stats.prompts_added += 1
	}
	for acc in order {
		if acc.source == SRC_GEMINI_HISTORY && (acc.n_prompts > 0 || len(acc.path) > 0) do session_save(db, acc)
	}
	file_rec_save(db, path, mtime, size, r.line_end, "")
}

// search_index_transcripts: every agy conversation on disk, then the prompt history.
search_index_gemini :: proc(db: Sqlite3, home: string, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	root := fmt.tprintf("%s/.gemini/antigravity-cli", home)
	if dirs, err := os.read_all_directory_by_path(fmt.tprintf("%s/brain", root), context.temp_allocator); err == nil {
		for d in dirs {
			if d.type != .Directory || len(d.name) < 8 do continue
			tp := fmt.tprintf("%s/.system_generated/logs/transcript.jsonl", d.fullpath)
			info, serr := os.stat(tp, context.temp_allocator)
			if serr != nil do continue
			stats.files_seen += 1
			search_index_gemini_transcript(db, d.name, tp, time.time_to_unix(info.modification_time), info.size, mu, stats)
		}
	}
	hist := fmt.tprintf("%s/history.jsonl", root)
	if info, err := os.stat(hist, context.temp_allocator); err == nil {
		stats.files_seen += 1
		search_index_gemini_history(db, hist, time.time_to_unix(info.modification_time), info.size, mu, stats)
	}
}
