package diri

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// FULL-TEXT SEARCH INDEX (~/.diri-odin/search.sqlite, SQLite FTS5 trigram)
//
// A trigram FTS5 table answers substring
// queries of 3+ characters; shorter words narrow the hits with LIKE. One store
// holds two kinds of document:
//   - every Diri thread message (kind 1, key = thread id, idx = message index)
//   - user prompts and titles of Claude Code / Codex sessions found on disk
//     (kind 2 / 3, key = native session id), so older sessions can be brought back.
// Everything here is synchronous and runs on background queues; the palette only
// ever reads finished result structs on the main thread.
// ═════════════════════════════════════════════════════════════════════════════

when ODIN_OS == .Windows {
	foreign import sqlite3_lib "system:winsqlite3.lib" // part of Windows 10 and later
} else {
	foreign import sqlite3_lib "system:sqlite3"
}

Sqlite3      :: distinct rawptr
Sqlite3_Stmt :: distinct rawptr

SQLITE_OK             :: 0
SQLITE_ROW            :: 100
SQLITE_DONE           :: 101
SQLITE_OPEN_READONLY  :: 0x00000001
SQLITE_OPEN_READWRITE :: 0x00000002
SQLITE_OPEN_CREATE    :: 0x00000004
SQLITE_OPEN_FULLMUTEX :: 0x00010000
SQLITE_TRANSIENT      :: ~uintptr(0)

@(default_calling_convention = "c")
foreign sqlite3_lib {
	sqlite3_open_v2           :: proc(filename: cstring, db: ^Sqlite3, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2          :: proc(db: Sqlite3) -> c.int ---
	sqlite3_exec              :: proc(db: Sqlite3, sql: cstring, cb: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_prepare_v2        :: proc(db: Sqlite3, sql: cstring, n: c.int, stmt: ^Sqlite3_Stmt, tail: ^cstring) -> c.int ---
	sqlite3_step              :: proc(stmt: Sqlite3_Stmt) -> c.int ---
	sqlite3_finalize          :: proc(stmt: Sqlite3_Stmt) -> c.int ---
	sqlite3_reset             :: proc(stmt: Sqlite3_Stmt) -> c.int ---
	sqlite3_bind_text         :: proc(stmt: Sqlite3_Stmt, idx: c.int, text: [^]u8, n: c.int, destructor: uintptr) -> c.int ---
	sqlite3_bind_int64        :: proc(stmt: Sqlite3_Stmt, idx: c.int, v: i64) -> c.int ---
	sqlite3_column_text       :: proc(stmt: Sqlite3_Stmt, col: c.int) -> [^]u8 ---
	sqlite3_column_bytes      :: proc(stmt: Sqlite3_Stmt, col: c.int) -> c.int ---
	sqlite3_column_int64      :: proc(stmt: Sqlite3_Stmt, col: c.int) -> i64 ---
	sqlite3_last_insert_rowid :: proc(db: Sqlite3) -> i64 ---
	sqlite3_busy_timeout      :: proc(db: Sqlite3, ms: c.int) -> c.int ---
}

SEARCH_SCHEMA_VERSION :: 1

DOC_MSG    :: 1 // Diri thread message
DOC_PROMPT :: 2 // user prompt of an on-disk agent session
DOC_TITLE  :: 3 // title of an on-disk agent session

SRC_CLAUDE        :: 1 // ~/.claude/projects/*/<sid>.jsonl
SRC_CODEX         :: 2 // ~/.codex/sessions/**/rollout-*.jsonl
SRC_CODEX_HISTORY :: 3 // ~/.codex/history.jsonl only (rollout gone: prompts, no resume)
SRC_CLAUDE_HISTORY :: 4 // ~/.claude/history.jsonl only (transcript gone: prompts, no resume)

SEARCH_DOC_MAX_BYTES  :: 64 * 1024 // longer messages index their first 64 KiB
SEARCH_LINE_MAX_BYTES :: 1024 * 1024
SEARCH_SNIPPET_LEAD   :: 24        // bytes of context kept before the first match
SEARCH_MAX_MSG_HITS   :: 6
SEARCH_MAX_OLDER_HITS :: 6
SEARCH_MAX_PER_THREAD :: 2
SEARCH_CANDIDATES     :: 2000      // newest index hits read per query
SEARCH_WORD_CHECK     :: 300       // newest candidates checked for word-start matches

// ── Thin SQLite helpers ───────────────────────────────────────────────────────

sq_exec :: proc(db: Sqlite3, sql: string) -> bool {
	cs := strings.clone_to_cstring(sql, context.temp_allocator)
	return sqlite3_exec(db, cs, nil, nil, nil) == SQLITE_OK
}

sq_prepare :: proc(db: Sqlite3, sql: string) -> Sqlite3_Stmt {
	st: Sqlite3_Stmt
	cs := strings.clone_to_cstring(sql, context.temp_allocator)
	if sqlite3_prepare_v2(db, cs, -1, &st, nil) != SQLITE_OK {
		if st != nil do sqlite3_finalize(st)
		return nil
	}
	return st
}

sq_bind_str :: proc(st: Sqlite3_Stmt, idx: int, s: string) {
	if len(s) == 0 {
		empty := [1]u8{0}
		sqlite3_bind_text(st, c.int(idx), raw_data(empty[:]), 0, SQLITE_TRANSIENT)
		return
	}
	sqlite3_bind_text(st, c.int(idx), raw_data(s), c.int(len(s)), SQLITE_TRANSIENT)
}

sq_bind_i64 :: proc(st: Sqlite3_Stmt, idx: int, v: i64) {
	sqlite3_bind_int64(st, c.int(idx), v)
}

// Column text as a view valid until the next step/reset/finalize.
sq_col_str :: proc(st: Sqlite3_Stmt, col: int) -> string {
	p := sqlite3_column_text(st, c.int(col))
	n := sqlite3_column_bytes(st, c.int(col))
	if p == nil || n <= 0 do return ""
	return string(p[:n])
}

sq_col_i64 :: proc(st: Sqlite3_Stmt, col: int) -> i64 {
	return sqlite3_column_int64(st, c.int(col))
}

// Runs a one-shot statement with string/int params given as `any` values.
sq_run :: proc(db: Sqlite3, sql: string, args: ..any) -> bool {
	st := sq_prepare(db, sql)
	if st == nil do return false
	defer sqlite3_finalize(st)
	sq_bind_args(st, args)
	rc := sqlite3_step(st)
	return rc == SQLITE_DONE || rc == SQLITE_ROW
}

sq_bind_args :: proc(st: Sqlite3_Stmt, args: []any) {
	for a, i in args {
		switch v in a {
		case string: sq_bind_str(st, i + 1, v)
		case int:    sq_bind_i64(st, i + 1, i64(v))
		case i64:    sq_bind_i64(st, i + 1, v)
		case bool:   sq_bind_i64(st, i + 1, v ? 1 : 0)
		}
	}
}

// ── Open / schema ─────────────────────────────────────────────────────────────

search_default_db_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/search.sqlite", diri_ensure_data_dir(), allocator = allocator)
}

search_db_open :: proc(path: string, read_only := false) -> (Sqlite3, bool) {
	db: Sqlite3
	cp := strings.clone_to_cstring(path, context.temp_allocator)
	flags: c.int = SQLITE_OPEN_FULLMUTEX | (read_only ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE))
	if sqlite3_open_v2(cp, &db, flags, nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return nil, false
	}
	sqlite3_busy_timeout(db, 2000)
	if read_only do return db, true

	// Owner-only file, like everything else in ~/.diri-odin.
	diri_posix_chmod_0600(path)
	_ = sq_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")

	ver: i64 = -1
	if st := sq_prepare(db, "PRAGMA user_version"); st != nil {
		if sqlite3_step(st) == SQLITE_ROW do ver = sq_col_i64(st, 0)
		sqlite3_finalize(st)
	}
	if ver != SEARCH_SCHEMA_VERSION {
		_ = sq_exec(db, "DROP TABLE IF EXISTS docs; DROP TABLE IF EXISTS fts; DROP TABLE IF EXISTS threads; DROP TABLE IF EXISTS sessions; DROP TABLE IF EXISTS files;")
	}
	ok := sq_exec(db, `
		CREATE TABLE IF NOT EXISTS docs(
			id INTEGER PRIMARY KEY, kind INTEGER NOT NULL, key TEXT NOT NULL,
			idx INTEGER NOT NULL, ts INTEGER NOT NULL, from_user INTEGER NOT NULL DEFAULT 0);
		CREATE INDEX IF NOT EXISTS docs_key ON docs(kind, key, idx);
		CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(body, tokenize='trigram');
		CREATE TABLE IF NOT EXISTS threads(
			tid TEXT PRIMARY KEY, title TEXT NOT NULL, msg_count INTEGER NOT NULL,
			last_len INTEGER NOT NULL, ts INTEGER NOT NULL);
		CREATE TABLE IF NOT EXISTS sessions(
			sid TEXT PRIMARY KEY, source INTEGER NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
			title_rank INTEGER NOT NULL, path TEXT NOT NULL, ts INTEGER NOT NULL, n_prompts INTEGER NOT NULL);
		CREATE TABLE IF NOT EXISTS files(
			path TEXT PRIMARY KEY, mtime INTEGER NOT NULL, size INTEGER NOT NULL,
			offset INTEGER NOT NULL, sid TEXT NOT NULL);
		CREATE TABLE IF NOT EXISTS origins(sid TEXT PRIMARY KEY, origin INTEGER NOT NULL);
	`)
	if ok && ver != SEARCH_SCHEMA_VERSION {
		_ = sq_exec(db, fmt.tprintf("PRAGMA user_version=%d", SEARCH_SCHEMA_VERSION))
	}
	if !ok {
		sqlite3_close_v2(db)
		return nil, false
	}
	return db, true
}

search_db_close :: proc(db: Sqlite3) {
	if db != nil do sqlite3_close_v2(db)
}

diri_posix_chmod_0600 :: proc(path: string) {
	_ = os.chmod(path, {.Read_User, .Write_User})
}

// ── Documents ─────────────────────────────────────────────────────────────────

search_clip_doc :: proc(text: string) -> string {
	if len(text) <= SEARCH_DOC_MAX_BYTES do return text
	cut := SEARCH_DOC_MAX_BYTES
	for cut > 0 && (text[cut] & 0xC0) == 0x80 do cut -= 1
	return text[:cut]
}

search_insert_doc :: proc(db: Sqlite3, kind: int, key: string, idx: int, ts: i64, from_user: bool, body: string) -> bool {
	b := strings.trim_space(body)
	if len(b) == 0 do return false
	if !sq_run(db, "INSERT INTO docs(kind, key, idx, ts, from_user) VALUES(?,?,?,?,?)", kind, key, idx, ts, from_user) do return false
	id := sqlite3_last_insert_rowid(db)
	return sq_run(db, "INSERT INTO fts(rowid, body) VALUES(?,?)", id, search_clip_doc(b))
}

search_delete_docs :: proc(db: Sqlite3, kind: int, key: string, from_idx: int = 0) {
	_ = sq_run(db, "DELETE FROM fts WHERE rowid IN (SELECT id FROM docs WHERE kind=? AND key=? AND idx>=?)", kind, key, from_idx)
	_ = sq_run(db, "DELETE FROM docs WHERE kind=? AND key=? AND idx>=?", kind, key, from_idx)
}

// ── Diri thread messages ──────────────────────────────────────────────────────

Search_Msg_In :: struct {
	text:      string,
	from_user: bool,
	ts:        i64,
}

Search_Thread_Sig :: struct {
	msg_count: int,
	last_len:  int,
	title:     string,
}

// Replaces messages [from_idx, ...) of one thread and records its signature.
search_db_index_thread :: proc(db: Sqlite3, tid, title: string, from_idx: int, msgs: []Search_Msg_In, msg_count, last_len: int, ts: i64) {
	_ = sq_exec(db, "BEGIN")
	search_delete_docs(db, DOC_MSG, tid, from_idx)
	for m, i in msgs {
		_ = search_insert_doc(db, DOC_MSG, tid, from_idx + i, m.ts > 0 ? m.ts : ts, m.from_user, m.text)
	}
	_ = sq_run(db, "INSERT OR REPLACE INTO threads(tid, title, msg_count, last_len, ts) VALUES(?,?,?,?,?)", tid, title, msg_count, last_len, ts)
	_ = sq_exec(db, "COMMIT")
}

search_db_delete_thread :: proc(db: Sqlite3, tid: string) {
	_ = sq_exec(db, "BEGIN")
	search_delete_docs(db, DOC_MSG, tid, 0)
	_ = sq_run(db, "DELETE FROM threads WHERE tid=?", tid)
	_ = sq_exec(db, "COMMIT")
}

// Loads every indexed thread's signature (keys and titles are cloned into `allocator`).
search_db_load_thread_sigs :: proc(db: Sqlite3, out: ^map[string]Search_Thread_Sig, allocator := context.allocator) {
	st := sq_prepare(db, "SELECT tid, msg_count, last_len, title FROM threads")
	if st == nil do return
	defer sqlite3_finalize(st)
	for sqlite3_step(st) == SQLITE_ROW {
		tid := strings.clone(sq_col_str(st, 0), allocator)
		out[tid] = Search_Thread_Sig{
			msg_count = int(sq_col_i64(st, 1)),
			last_len  = int(sq_col_i64(st, 2)),
			title     = strings.clone(sq_col_str(st, 3), allocator),
		}
	}
}

// ── Query ─────────────────────────────────────────────────────────────────────

Search_Hit :: struct {
	kind:       int, // DOC_MSG for Messages, DOC_PROMPT / DOC_TITLE for Older sessions
	source:     int, // SRC_* for older sessions
	idx:        int, // message index (DOC_MSG)
	ts:         i64,
	resumable:  bool,
	key_buf:    [96]u8,
	key_len:    int,
	title_buf:  [128]u8,
	title_len:  int,
	cwd_buf:    [256]u8,
	cwd_len:    int,
	path_buf:   [512]u8,
	path_len:   int,
	snip_buf:   [220]u8,
	snip_len:   int,
	hl:         [4][2]u16,
	hl_count:   int,
}

hit_key   :: proc(h: ^Search_Hit) -> string { return string(h.key_buf[:h.key_len]) }
hit_title :: proc(h: ^Search_Hit) -> string { return string(h.title_buf[:h.title_len]) }
hit_cwd   :: proc(h: ^Search_Hit) -> string { return string(h.cwd_buf[:h.cwd_len]) }
hit_path  :: proc(h: ^Search_Hit) -> string { return string(h.path_buf[:h.path_len]) }
hit_snip  :: proc(h: ^Search_Hit) -> string { return string(h.snip_buf[:h.snip_len]) }

set_buf :: proc(buf: []u8, s: string) -> int {
	n := min(len(s), len(buf))
	// Never cut a UTF-8 sequence in half.
	if n < len(s) {
		for n > 0 && (s[n] & 0xC0) == 0x80 do n -= 1
	}
	if n > 0 do copy(buf[:n], s[:n])
	return n
}

Search_Results :: struct {
	query_buf:   [256]u8,
	query_len:   int,
	msgs:        [SEARCH_MAX_MSG_HITS]Search_Hit,
	msg_count:   int,
	older:       [SEARCH_MAX_OLDER_HITS * 2]Search_Hit, // extra room: the main thread drops sessions already in Diri
	older_count: int,
}

Search_Tokens :: struct {
	long:       [8]string, // 3+ characters: served by the trigram index
	long_count: int,
	short:      [8]string, // 1-2 characters: LIKE narrowing on the hits
	short_count: int,
}

search_tokenize :: proc(query: string) -> Search_Tokens {
	toks: Search_Tokens
	q := query
	for tok in strings.fields_iterator(&q) {
		if utf8.rune_count_in_string(tok) >= 3 {
			if toks.long_count < len(toks.long) {
				toks.long[toks.long_count] = tok
				toks.long_count += 1
			}
		} else if toks.short_count < len(toks.short) {
			toks.short[toks.short_count] = tok
			toks.short_count += 1
		}
	}
	return toks
}

// FTS5 query: every long token as a quoted phrase (implicit AND).
search_fts_match_expr :: proc(toks: ^Search_Tokens, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for i in 0 ..< toks.long_count {
		if i > 0 do strings.write_byte(&sb, ' ')
		strings.write_byte(&sb, '"')
		for ch in transmute([]u8)toks.long[i] {
			if ch == '"' do strings.write_byte(&sb, '"')
			strings.write_byte(&sb, ch)
		}
		strings.write_byte(&sb, '"')
	}
	return strings.to_string(sb)
}

search_like_pattern :: proc(tok: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_byte(&sb, '%')
	for ch in transmute([]u8)tok {
		if ch == '%' || ch == '_' || ch == '\\' do strings.write_byte(&sb, '\\')
		strings.write_byte(&sb, ch)
	}
	strings.write_byte(&sb, '%')
	return strings.to_string(sb)
}

ascii_lower :: #force_inline proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? b + 32 : b
}

// Case-insensitive (ASCII) byte search; returns -1 when absent.
index_fold :: proc(hay, needle: string) -> int {
	if len(needle) == 0 do return 0
	if len(needle) > len(hay) do return -1
	first := ascii_lower(needle[0])
	outer: for i in 0 ..= len(hay) - len(needle) {
		if ascii_lower(hay[i]) != first do continue
		for j in 1 ..< len(needle) {
			if ascii_lower(hay[i + j]) != ascii_lower(needle[j]) do continue outer
		}
		return i
	}
	return -1
}

// One-line excerpt around the first match: whitespace collapsed, code marks dropped,
// `…` where text was cut, and up to 4 highlight ranges over every token occurrence.
search_build_snippet :: proc(text: string, toks: ^Search_Tokens, out: []u8, hl: ^[4][2]u16) -> (n: int, hl_count: int) {
	if len(out) < 8 do return 0, 0
	first := -1
	for i in 0 ..< toks.long_count {
		if p := index_fold(text, toks.long[i]); p >= 0 && (first < 0 || p < first) do first = p
	}
	for i in 0 ..< toks.short_count {
		if p := index_fold(text, toks.short[i]); p >= 0 && (first < 0 || p < first) do first = p
	}
	start := 0
	if first > SEARCH_SNIPPET_LEAD {
		start = first - SEARCH_SNIPPET_LEAD
		for start < first && (text[start] & 0xC0) == 0x80 do start += 1
		// Prefer starting at a word boundary when one is close.
		for k in start ..< min(first, start + 12) {
			if text[k] == ' ' || text[k] == '\n' {
				start = k + 1
				break
			}
		}
	}
	w := 0
	ell := "…"
	if start > 0 {
		copy(out[:len(ell)], ell)
		w = len(ell)
	}
	limit := len(out) - len(ell)
	prev_space := true
	i := start
	truncated := false
	for i < len(text) {
		ch := text[i]
		if ch == '`' {
			i += 1
			continue
		}
		if ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t' {
			if !prev_space {
				if w >= limit {
					truncated = true
					break
				}
				out[w] = ' '
				w += 1
				prev_space = true
			}
			i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(text[i:])
		if sz <= 0 do sz = 1
		if w + sz > limit {
			truncated = true
			break
		}
		copy(out[w:w + sz], text[i:i + sz])
		w += sz
		i += sz
		prev_space = false
	}
	for w > 0 && out[w - 1] == ' ' do w -= 1
	if truncated && w + len(ell) <= len(out) {
		copy(out[w:w + len(ell)], ell)
		w += len(ell)
	}
	snip := string(out[:w])

	// Highlights: every occurrence of every token, sorted, non-overlapping.
	ranges: [16][2]int
	rc := 0
	add_tok :: proc(snip, tok: string, ranges: ^[16][2]int, rc: ^int) {
		off := 0
		for rc^ < len(ranges) && off < len(snip) {
			p := index_fold(snip[off:], tok)
			if p < 0 do break
			ranges[rc^] = {off + p, off + p + len(tok)}
			rc^ += 1
			off += p + max(1, len(tok))
		}
	}
	for t in 0 ..< toks.long_count do add_tok(snip, toks.long[t], &ranges, &rc)
	for t in 0 ..< toks.short_count do add_tok(snip, toks.short[t], &ranges, &rc)
	slice.sort_by(ranges[:rc], proc(a, b: [2]int) -> bool { return a[0] < b[0] })
	last_end := -1
	for r in ranges[:rc] {
		if hl_count >= 4 do break
		if r[0] < last_end do continue
		hl[hl_count] = {u16(r[0]), u16(r[1])}
		hl_count += 1
		last_end = r[1]
	}
	return w, hl_count
}

is_word_byte :: #force_inline proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
}

// True when each token occurs somewhere at the start of a word (case-insensitive ASCII).
search_all_tokens_word_start :: proc(text: string, toks: ^Search_Tokens) -> bool {
	check :: proc(text, tok: string) -> bool {
		off := 0
		for off < len(text) {
			p := index_fold(text[off:], tok)
			if p < 0 do return false
			at := off + p
			if at == 0 || !is_word_byte(text[at - 1]) || !is_word_byte(tok[0]) do return true
			off = at + 1
		}
		return false
	}
	for i in 0 ..< toks.long_count do if !check(text, toks.long[i]) do return false
	for i in 0 ..< toks.short_count do if !check(text, toks.short[i]) do return false
	return true
}

Search_Cand :: struct {
	rowid: i64,
	kind:  int,
	key:   string,
	idx:   int,
	ts:    i64,
	word:  bool, // every token starts a word (ranked before mid-word substring hits)
}

// Runs one palette query. Message hits are capped per thread; session hits collapse to
// one row per session. `out` is fully overwritten.
search_db_query :: proc(db: Sqlite3, query: string, out: ^Search_Results) {
	out^ = {}
	out.query_len = set_buf(out.query_buf[:], query)
	toks := search_tokenize(query)
	if toks.long_count == 0 || db == nil do return

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "SELECT d.id, d.kind, d.key, d.idx, d.ts FROM fts JOIN docs d ON d.id = fts.rowid WHERE fts MATCH ?")
	for _ in 0 ..< toks.short_count do strings.write_string(&sb, " AND fts.body LIKE ? ESCAPE '\\'")
	fmt.sbprintf(&sb, " ORDER BY fts.rowid DESC LIMIT %d", SEARCH_CANDIDATES)
	st := sq_prepare(db, strings.to_string(sb))
	if st == nil do return
	sq_bind_str(st, 1, search_fts_match_expr(&toks))
	for i in 0 ..< toks.short_count do sq_bind_str(st, 2 + i, search_like_pattern(toks.short[i]))

	cands := make([dynamic]Search_Cand, 0, 64, context.temp_allocator)
	for sqlite3_step(st) == SQLITE_ROW {
		append(&cands, Search_Cand{
			rowid = sq_col_i64(st, 0),
			kind  = int(sq_col_i64(st, 1)),
			key   = strings.clone(sq_col_str(st, 2), context.temp_allocator),
			idx   = int(sq_col_i64(st, 3)),
			ts    = sq_col_i64(st, 4),
		})
	}
	sqlite3_finalize(st)

	// Newest first; ties keep later messages first.
	slice.stable_sort_by(cands[:], proc(a, b: Search_Cand) -> bool {
		if a.ts != b.ts do return a.ts > b.ts
		return a.rowid > b.rowid
	})

	body_st := sq_prepare(db, "SELECT body FROM fts WHERE rowid=?")
	defer if body_st != nil do sqlite3_finalize(body_st)
	thr_st := sq_prepare(db, "SELECT title FROM threads WHERE tid=?")
	defer if thr_st != nil do sqlite3_finalize(thr_st)
	ses_st := sq_prepare(db, "SELECT source, cwd, title, path, ts FROM sessions WHERE sid=?")
	defer if ses_st != nil do sqlite3_finalize(ses_st)

	fill_snip :: proc(body_st: Sqlite3_Stmt, rowid: i64, toks: ^Search_Tokens, h: ^Search_Hit) {
		if body_st == nil do return
		sqlite3_reset(body_st)
		sq_bind_i64(body_st, 1, rowid)
		if sqlite3_step(body_st) == SQLITE_ROW {
			h.snip_len, h.hl_count = search_build_snippet(sq_col_str(body_st, 0), toks, h.snip_buf[:], &h.hl)
		}
	}

	// Word-start matches ("odin" in "Odin version") rank before substrings ("coding").
	if body_st != nil {
		for i in 0 ..< min(len(cands), SEARCH_WORD_CHECK) {
			sqlite3_reset(body_st)
			sq_bind_i64(body_st, 1, cands[i].rowid)
			if sqlite3_step(body_st) == SQLITE_ROW do cands[i].word = search_all_tokens_word_start(sq_col_str(body_st, 0), &toks)
		}
	}

	per_thread := make(map[string]int, 16, context.temp_allocator)
	seen_sid := make(map[string]bool, 16, context.temp_allocator)
	for pass in 0 ..< 2 do for &cd in cands {
		if cd.word != (pass == 0) do continue
		if cd.kind == DOC_MSG {
			if out.msg_count >= len(out.msgs) do continue
			if per_thread[cd.key] >= SEARCH_MAX_PER_THREAD do continue
			per_thread[cd.key] += 1
			h := &out.msgs[out.msg_count]
			out.msg_count += 1
			h.kind = DOC_MSG
			h.idx = cd.idx
			h.ts = cd.ts
			h.key_len = set_buf(h.key_buf[:], cd.key)
			if thr_st != nil {
				sqlite3_reset(thr_st)
				sq_bind_str(thr_st, 1, cd.key)
				if sqlite3_step(thr_st) == SQLITE_ROW do h.title_len = set_buf(h.title_buf[:], sq_col_str(thr_st, 0))
			}
			fill_snip(body_st, cd.rowid, &toks, h)
		} else {
			if out.older_count >= len(out.older) do continue
			if seen_sid[cd.key] do continue
			seen_sid[cd.key] = true
			h := &out.older[out.older_count]
			out.older_count += 1
			h.kind = cd.kind
			h.idx = cd.idx
			h.ts = cd.ts
			h.key_len = set_buf(h.key_buf[:], cd.key)
			if ses_st != nil {
				sqlite3_reset(ses_st)
				sq_bind_str(ses_st, 1, cd.key)
				if sqlite3_step(ses_st) == SQLITE_ROW {
					h.source = int(sq_col_i64(ses_st, 0))
					h.cwd_len = set_buf(h.cwd_buf[:], sq_col_str(ses_st, 1))
					h.title_len = set_buf(h.title_buf[:], sq_col_str(ses_st, 2))
					h.path_len = set_buf(h.path_buf[:], sq_col_str(ses_st, 3))
					if sts := sq_col_i64(ses_st, 4); sts > 0 do h.ts = sts
				}
			}
			h.resumable = (h.source == SRC_CLAUDE || h.source == SRC_CODEX || h.source == SRC_OPENCODE) && h.path_len > 0
			fill_snip(body_st, cd.rowid, &toks, h)
		}
		if out.msg_count >= len(out.msgs) && out.older_count >= len(out.older) do break
	}
}

// ── Transcript line parsing (Claude Code + Codex) ─────────────────────────────

Transcript_Line_Kind :: enum {
	None,
	Prompt,    // a prompt the person typed
	Assistant, // assistant reply text
	Title,     // Claude ai-title / summary
	Meta,      // Codex session_meta (sid + cwd)
}

Transcript_Line :: struct {
	kind:       Transcript_Line_Kind,
	text:       string,
	ts:         i64,
	cwd:        string,
	sid:        string,
	title_rank: int,
	skip_file:  bool, // Codex sub-agent (guardian review) session: not a conversation to bring back
}

// "2026-12-07T20:00:03.154Z" -> unix seconds (UTC); 0 when unparsable.
parse_iso8601_unix :: proc(s: string) -> i64 {
	if len(s) < 19 do return 0
	num :: proc(s: string) -> (int, bool) {
		v := 0
		for ch in transmute([]u8)s {
			if ch < '0' || ch > '9' do return 0, false
			v = v * 10 + int(ch - '0')
		}
		return v, true
	}
	y, ok1 := num(s[0:4])
	mo, ok2 := num(s[5:7])
	d, ok3 := num(s[8:10])
	h, ok4 := num(s[11:13])
	mi, ok5 := num(s[14:16])
	se, ok6 := num(s[17:19])
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) || mo < 1 || mo > 12 do return 0
	// Howard Hinnant's days_from_civil
	yy := mo <= 2 ? y - 1 : y
	era := (yy >= 0 ? yy : yy - 399) / 400
	yoe := yy - era * 400
	mp := (mo + 9) % 12
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := i64(era) * 146097 + i64(doe) - 719468
	return days * 86400 + i64(h * 3600 + mi * 60 + se)
}

transcript_head :: proc(line: string) -> string {
	return line[:min(len(line), 1024)]
}

// Text a person would not call their prompt: injected context, command wrappers, tool noise.
transcript_is_noise_prompt :: proc(t: string) -> bool {
	s := strings.trim_space(t)
	if len(s) == 0 do return true
	noise := [?]string{
		"<", "Caveat:", "[Request interrupted", "# AGENTS.md", "[Diri ", "[Shared conversation context",
		"The following is the Codex agent history", "# Context from my IDE",
		"This session is being continued from a previous conversation",
	}
	for n in noise {
		if strings.has_prefix(s, n) do return true
	}
	return false
}

json_val_str :: proc(v: json.Value) -> string {
	if s, ok := v.(json.String); ok do return s
	return ""
}

// Concatenates `text` parts of a content array whose `type` is in `types`.
json_content_text :: proc(content: json.Value, types: []string, allocator := context.temp_allocator) -> string {
	if s, ok := content.(json.String); ok do return strings.clone(s, allocator)
	arr, is_arr := content.(json.Array)
	if !is_arr do return ""
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for item in arr {
		obj, is_o := item.(json.Object)
		if !is_o do continue
		ty := json_obj_str(obj, "type", "")
		match := false
		for t in types do if ty == t do match = true
		if !match do continue
		tx := json_obj_str(obj, "text", "")
		if transcript_is_noise_prompt(tx) do continue
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, "\n")
		strings.write_string(&sb, tx)
	}
	return strings.to_string(sb)
}

// Diri 1.0 sends a long paste (a scheduled run's prompt, say) as
// `<pasted_content id="…">text</pasted_content id="…">`. The text is what the person sent.
transcript_unwrap_pasted :: proc(txt: string, allocator := context.temp_allocator) -> string {
	if !strings.contains(txt, "<pasted_content") && !strings.contains(txt, "</pasted_content") do return txt
	sb := strings.builder_make(allocator)
	rest := txt
	for {
		i := strings.index(rest, "<pasted_content")
		j := strings.index(rest, "</pasted_content")
		k := i
		if k < 0 || (j >= 0 && j < k) do k = j
		if k < 0 {
			strings.write_string(&sb, rest)
			break
		}
		strings.write_string(&sb, rest[:k])
		e := strings.index_byte(rest[k:], '>')
		if e < 0 {
			strings.write_string(&sb, rest[k:])
			break
		}
		rest = rest[k + e + 1:]
	}
	return strings.to_string(sb)
}

// Parses one Claude Code transcript line. Strings are cloned into the temp allocator.
claude_parse_line :: proc(line: string, want_assistant := false, allocator := context.temp_allocator) -> Transcript_Line {
	context.temp_allocator = allocator
	out: Transcript_Line
	head := transcript_head(line)
	is_user := strings.contains(head, `"type":"user"`)
	is_asst := want_assistant && strings.contains(head, `"type":"assistant"`)
	is_title := strings.contains(head, `"type":"ai-title"`) || strings.contains(head, `"type":"summary"`)
	// Claude Code 2.1 writes "message" before "type" on assistant lines, often past the head. The
	// parsed "type" below decides; this only keeps unrelated lines from being parsed.
	if want_assistant && !is_user && !is_asst && !is_title && len(line) > len(head) do is_asst = strings.contains(line, `"type":"assistant"`)
	if !is_user && !is_asst && !is_title do return out
	if len(line) > SEARCH_LINE_MAX_BYTES do return out
	if is_user && strings.contains(line, `"tool_result"`) do return out

	val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return out
	obj, is_obj := val.(json.Object)
	if !is_obj do return out
	ty := json_obj_str(obj, "type", "")
	switch ty {
	case "ai-title":
		out.text = strings.clone(json_obj_str(obj, "aiTitle", ""), context.temp_allocator)
		if len(out.text) > 0 {
			out.kind = .Title
			out.title_rank = 3
		}
		return out
	case "summary":
		out.text = strings.clone(json_obj_str(obj, "summary", ""), context.temp_allocator)
		if len(out.text) > 0 {
			out.kind = .Title
			out.title_rank = 2
		}
		return out
	case "user", "assistant":
	case:
		return out
	}
	if json_obj_bool(obj, "isSidechain", false) || json_obj_bool(obj, "isMeta", false) do return out
	// Context-compaction summaries are written as user turns; nobody typed them.
	if json_obj_bool(obj, "isCompactSummary", false) || json_obj_bool(obj, "isVisibleInTranscriptOnly", false) do return out
	out.ts = parse_iso8601_unix(json_obj_str(obj, "timestamp", ""))
	out.cwd = strings.clone(json_obj_str(obj, "cwd", ""), context.temp_allocator)
	out.sid = strings.clone(json_obj_str(obj, "sessionId", ""), context.temp_allocator)
	mv, has_m := obj["message"]
	if !has_m do return out
	mobj, is_mo := mv.(json.Object)
	if !is_mo do return out
	cv, has_c := mobj["content"]
	if !has_c do return out
	if ty == "user" {
		txt := transcript_unwrap_pasted(json_content_text(cv, {"text"}))
		if transcript_is_noise_prompt(txt) do return out
		out.kind = .Prompt
		out.text = strings.trim_space(txt)
	} else {
		txt := json_content_text(cv, {"text"})
		if len(strings.trim_space(txt)) == 0 do return out
		out.kind = .Assistant
		out.text = txt
	}
	return out
}

// Parses one Codex rollout line (`~/.codex/sessions/**/rollout-*.jsonl`).
codex_parse_line :: proc(line: string, want_assistant := false, allocator := context.temp_allocator) -> Transcript_Line {
	context.temp_allocator = allocator
	out: Transcript_Line
	head := transcript_head(line)
	is_meta := strings.contains(head, `"type":"session_meta"`)
	is_item := strings.contains(head, `"type":"response_item"`)
	is_event := strings.contains(head, `"type":"event_msg"`) && strings.contains(head, `"user_message"`)
	if !is_meta && !is_item && !is_event do return out
	if len(line) > SEARCH_LINE_MAX_BYTES do return out
	if is_item && !strings.contains(line, `"role":"user"`) && !(want_assistant && strings.contains(line, `"role":"assistant"`)) do return out

	val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return out
	obj, is_obj := val.(json.Object)
	if !is_obj do return out
	out.ts = parse_iso8601_unix(json_obj_str(obj, "timestamp", ""))
	pv, has_p := obj["payload"]
	if !has_p do return out
	p, is_po := pv.(json.Object)
	if !is_po do return out
	ty := json_obj_str(obj, "type", "")
	switch ty {
	case "session_meta":
		out.kind = .Meta
		out.sid = strings.clone(json_obj_str(p, "id", ""), context.temp_allocator)
		out.cwd = strings.clone(json_obj_str(p, "cwd", ""), context.temp_allocator)
		if json_obj_str(p, "thread_source", "") == "guardian_review" do out.skip_file = true
		if sv, ok := p["source"]; ok {
			if _, is_o := sv.(json.Object); is_o do out.skip_file = true // {"subagent": ...}
		}
		if ts := parse_iso8601_unix(json_obj_str(p, "timestamp", "")); ts > 0 do out.ts = ts
	case "response_item":
		if json_obj_str(p, "type", "") != "message" do return out
		role := json_obj_str(p, "role", "")
		cv, has_c := p["content"]
		if !has_c do return out
		if role == "user" {
			txt := json_content_text(cv, {"input_text"})
			if transcript_is_noise_prompt(txt) do return out
			out.kind = .Prompt
			out.text = strings.trim_space(txt)
		} else if role == "assistant" && want_assistant {
			txt := json_content_text(cv, {"output_text"})
			if len(strings.trim_space(txt)) == 0 do return out
			out.kind = .Assistant
			out.text = txt
		}
	case "event_msg":
		if json_obj_str(p, "type", "") != "user_message" do return out
		txt := json_obj_str(p, "message", "")
		if transcript_is_noise_prompt(txt) do return out
		out.kind = .Prompt
		out.text = strings.clone(strings.trim_space(txt), context.temp_allocator)
	}
	return out
}

// ── Chunked JSONL reader (bounded memory; giant lines are skipped, not buffered) ──

Jsonl_Reader :: struct {
	f:          ^os.File,
	chunk:      []u8,
	chunk_len:  int,
	chunk_pos:  int,
	line:       [dynamic]u8,
	overflow:   bool, // current line exceeded SEARCH_LINE_MAX_BYTES: drop it
	file_off:   i64,  // absolute offset of chunk[0]
	line_end:   i64,  // absolute offset just past the last complete line returned
	eof:        bool,
}

jsonl_reader_open :: proc(r: ^Jsonl_Reader, path: string, from_offset: i64) -> bool {
	r^ = {}
	f, err := os.open(path)
	if err != nil do return false
	r.f = f
	if from_offset > 0 {
		if _, serr := os.seek(f, from_offset, .Start); serr != nil {
			os.close(f)
			r.f = nil
			return false
		}
	}
	r.chunk = make([]u8, 256 * 1024)
	r.line = make([dynamic]u8, 0, 16 * 1024)
	r.file_off = from_offset
	r.line_end = from_offset
	return true
}

jsonl_reader_close :: proc(r: ^Jsonl_Reader) {
	if r.f != nil do os.close(r.f)
	delete(r.chunk)
	delete(r.line)
	r.f = nil
}

// Next complete ('\n'-terminated) line. A trailing partial line is left for the next scan.
jsonl_reader_next :: proc(r: ^Jsonl_Reader) -> (line: string, ok: bool) {
	for {
		if r.chunk_pos >= r.chunk_len {
			if r.eof do return "", false
			r.file_off += i64(r.chunk_len)
			n, err := os.read(r.f, r.chunk)
			if n <= 0 || err != nil {
				r.eof = true
				r.chunk_len = 0
				r.chunk_pos = 0
				if n <= 0 do return "", false
			}
			r.chunk_len = max(n, 0)
			r.chunk_pos = 0
		}
		buf := r.chunk[r.chunk_pos:r.chunk_len]
		nl := -1
		for b, i in buf {
			if b == '\n' {
				nl = i
				break
			}
		}
		if nl < 0 {
			if !r.overflow {
				if len(r.line) + len(buf) > SEARCH_LINE_MAX_BYTES {
					r.overflow = true
					clear(&r.line)
				} else {
					append(&r.line, ..buf)
				}
			}
			r.chunk_pos = r.chunk_len
			continue
		}
		piece := buf[:nl]
		r.chunk_pos += nl + 1
		r.line_end = r.file_off + i64(r.chunk_pos)
		if r.overflow {
			r.overflow = false
			clear(&r.line)
			return "", true // a skipped giant line
		}
		if len(r.line) > 0 {
			append(&r.line, ..piece)
			s := string(r.line[:])
			clear(&r.line) // contents stay valid until the next append
			return s, true
		}
		return string(piece), true
	}
}

// ── Session bookkeeping ───────────────────────────────────────────────────────

Session_Acc :: struct {
	sid:        string,
	source:     int,
	cwd:        string,
	title:      string,
	title_rank: int,
	path:       string,
	ts:         i64,
	n_prompts:  int,
	exists:     bool,
}

session_load :: proc(db: Sqlite3, sid: string, acc: ^Session_Acc) {
	st := sq_prepare(db, "SELECT source, cwd, title, title_rank, path, ts, n_prompts FROM sessions WHERE sid=?")
	if st == nil do return
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, sid)
	if sqlite3_step(st) == SQLITE_ROW {
		acc.exists = true
		acc.source = int(sq_col_i64(st, 0))
		acc.cwd = strings.clone(sq_col_str(st, 1), context.temp_allocator)
		acc.title = strings.clone(sq_col_str(st, 2), context.temp_allocator)
		acc.title_rank = int(sq_col_i64(st, 3))
		acc.path = strings.clone(sq_col_str(st, 4), context.temp_allocator)
		acc.ts = sq_col_i64(st, 5)
		acc.n_prompts = int(sq_col_i64(st, 6))
	}
}

session_save :: proc(db: Sqlite3, acc: ^Session_Acc) {
	_ = sq_run(db, "INSERT OR REPLACE INTO sessions(sid, source, cwd, title, title_rank, path, ts, n_prompts) VALUES(?,?,?,?,?,?,?,?)",
		acc.sid, acc.source, acc.cwd, acc.title, acc.title_rank, acc.path, acc.ts, acc.n_prompts)
}

session_title_from_prompt :: proc(text: string) -> string {
	buf: [128]u8
	n := sanitize_thread_title(clip_utf8(strings.trim_space(text), 96), buf[:])
	return strings.clone(strings.trim_space(string(buf[:n])), context.temp_allocator)
}

session_apply_title :: proc(db: Sqlite3, acc: ^Session_Acc, title: string, rank: int) {
	t := strings.trim_space(title)
	if len(t) == 0 || rank < acc.title_rank do return
	if rank == acc.title_rank && t == acc.title do return
	acc.title = strings.clone(t, context.temp_allocator)
	acc.title_rank = rank
	// Real titles (not just the first prompt) are searchable on their own.
	if rank >= 2 {
		search_delete_docs(db, DOC_TITLE, acc.sid, 0)
		_ = search_insert_doc(db, DOC_TITLE, acc.sid, 0, acc.ts, false, t)
	}
}

session_add_prompt :: proc(db: Sqlite3, acc: ^Session_Acc, text: string, ts: i64) {
	if ts > acc.ts do acc.ts = ts
	if search_insert_doc(db, DOC_PROMPT, acc.sid, acc.n_prompts, ts > 0 ? ts : acc.ts, true, text) {
		acc.n_prompts += 1
		if acc.title_rank == 0 {
			acc.title = session_title_from_prompt(text)
			acc.title_rank = 1
		}
	}
}

session_drop :: proc(db: Sqlite3, sid: string) {
	search_delete_docs(db, DOC_PROMPT, sid, 0)
	search_delete_docs(db, DOC_TITLE, sid, 0)
	_ = sq_run(db, "DELETE FROM sessions WHERE sid=?", sid)
}

File_Rec :: struct {
	mtime:  i64,
	size:   i64,
	offset: i64,
	sid:    string,
	found:  bool,
}

file_rec_load :: proc(db: Sqlite3, path: string) -> File_Rec {
	r: File_Rec
	st := sq_prepare(db, "SELECT mtime, size, offset, sid FROM files WHERE path=?")
	if st == nil do return r
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, path)
	if sqlite3_step(st) == SQLITE_ROW {
		r.found = true
		r.mtime = sq_col_i64(st, 0)
		r.size = sq_col_i64(st, 1)
		r.offset = sq_col_i64(st, 2)
		r.sid = strings.clone(sq_col_str(st, 3), context.temp_allocator)
	}
	return r
}

file_rec_save :: proc(db: Sqlite3, path: string, mtime, size, offset: i64, sid: string) {
	_ = sq_run(db, "INSERT OR REPLACE INTO files(path, mtime, size, offset, sid) VALUES(?,?,?,?,?)", path, mtime, size, offset, sid)
}

// ── Transcript indexing (incremental by mtime/size; appends resume at the saved offset) ──

Transcript_Scan_Stats :: struct {
	files_seen:    int,
	files_parsed:  int,
	prompts_added: int,
}

file_stem :: proc(name: string) -> string {
	if dot := strings.last_index_byte(name, '.'); dot > 0 do return name[:dot]
	return name
}

// Returns true when the file needs (re)parsing; sets `from` to the byte offset to resume at.
file_needs_scan :: proc(rec: ^File_Rec, mtime, size: i64) -> (need: bool, from: i64) {
	if !rec.found do return true, 0
	if rec.mtime == mtime && rec.size == size do return false, 0
	if size < rec.offset do return true, 0 // rewritten / truncated
	return true, rec.offset
}

// Indexes one Claude Code transcript. `mu` (optional) is held only while writing.
search_index_claude_file :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	need, from := file_needs_scan(&rec, mtime, size)
	if !need do return
	stats.files_parsed += 1

	sid := file_stem(path[strings.last_index_any(path, "/\\" when ODIN_OS == .Windows else "/") + 1:]) // the session id is the file's name
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	acc := Session_Acc{sid = sid, source = SRC_CLAUDE, path = path}
	if from == 0 {
		session_drop(db, sid)
	} else {
		session_load(db, sid, &acc)
		acc.path = path
	}
	acc.source = SRC_CLAUDE

	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, from) do return
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 do continue
		free_all(la.alloc)
		tl := claude_parse_line(line, false, la.alloc)
		if len(acc.cwd) == 0 && len(tl.cwd) > 0 do acc.cwd = strings.clone(tl.cwd, context.temp_allocator)
		#partial switch tl.kind {
		case .Prompt:
			session_add_prompt(db, &acc, tl.text, tl.ts)
			stats.prompts_added += 1
		case .Title:
			session_apply_title(db, &acc, tl.text, tl.title_rank)
		}
	}
	if acc.ts == 0 do acc.ts = mtime
	if acc.n_prompts > 0 || acc.title_rank >= 2 do session_save(db, &acc)
	file_rec_save(db, path, mtime, size, r.line_end, sid)
}

search_index_codex_file :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	need, from := file_needs_scan(&rec, mtime, size)
	if !need do return
	stats.files_parsed += 1
	if from > 0 && rec.sid == "-" {
		file_rec_save(db, path, mtime, size, size, "-") // sub-agent session: never indexed
		return
	}

	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	acc := Session_Acc{source = SRC_CODEX, path = path}
	if from > 0 && len(rec.sid) > 0 {
		acc.sid = rec.sid
		session_load(db, rec.sid, &acc)
		acc.source = SRC_CODEX
		acc.path = path
	}
	last_prompt := ""
	skip := false

	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, from) do return
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 do continue
		free_all(la.alloc)
		tl := codex_parse_line(line, false, la.alloc)
		#partial switch tl.kind {
		case .Meta:
			if tl.skip_file {
				skip = true
			}
			if len(acc.sid) == 0 && len(tl.sid) > 0 {
				acc.sid = strings.clone(tl.sid, context.temp_allocator)
				prev: Session_Acc
				session_load(db, acc.sid, &prev)
				// Prompts known only from history.jsonl are replaced by the rollout's own.
				if prev.exists do session_drop(db, acc.sid)
			}
			if len(acc.cwd) == 0 do acc.cwd = strings.clone(tl.cwd, context.temp_allocator)
			if tl.ts > acc.ts do acc.ts = tl.ts
		case .Prompt:
			if skip || len(acc.sid) == 0 do continue
			if tl.text == last_prompt do continue // event_msg + response_item echo the same prompt
			last_prompt = strings.clone(tl.text, context.temp_allocator)
			session_add_prompt(db, &acc, tl.text, tl.ts)
			stats.prompts_added += 1
		}
		if skip do break
	}
	if skip {
		if len(acc.sid) > 0 do session_drop(db, acc.sid)
		file_rec_save(db, path, mtime, size, size, "-")
		return
	}
	if acc.ts == 0 do acc.ts = mtime
	if len(acc.sid) > 0 && acc.n_prompts > 0 do session_save(db, &acc)
	file_rec_save(db, path, mtime, size, r.line_end, acc.sid)
}

// `~/.codex/history.jsonl`: {"session_id","ts","text"} per prompt. Only sessions whose
// rollout is gone are kept from here (prompts-only, not resumable).
search_index_codex_history :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	need, from := file_needs_scan(&rec, mtime, size)
	if !need do return
	stats.files_parsed += 1
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	if from == 0 {
		// Rebuild every history-only session from scratch.
		ids := make([dynamic]string, 0, 64, context.temp_allocator)
		if st := sq_prepare(db, "SELECT sid FROM sessions WHERE source=?"); st != nil {
			sq_bind_i64(st, 1, SRC_CODEX_HISTORY)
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
	cur: Session_Acc
	flush :: proc(db: Sqlite3, cur: ^Session_Acc) {
		if len(cur.sid) > 0 && cur.source == SRC_CODEX_HISTORY && cur.n_prompts > 0 do session_save(db, cur)
	}
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 || len(line) > SEARCH_LINE_MAX_BYTES do continue
		free_all(la.alloc)
		val, err := json.parse(transmute([]u8)line, allocator = la.alloc)
		if err != .None do continue
		obj, is_o := val.(json.Object)
		if !is_o do continue
		sid := json_obj_str(obj, "session_id", "")
		text := json_obj_str(obj, "text", "")
		ts := i64(json_obj_int(obj, "ts", 0))
		if len(sid) == 0 || transcript_is_noise_prompt(text) do continue
		if sid != cur.sid {
			flush(db, &cur)
			cur = Session_Acc{sid = strings.clone(sid, context.temp_allocator), source = SRC_CODEX_HISTORY}
			session_load(db, cur.sid, &cur)
			if !cur.exists do cur.source = SRC_CODEX_HISTORY
		}
		if cur.source != SRC_CODEX_HISTORY do continue // the rollout already holds these prompts
		session_add_prompt(db, &cur, strings.trim_space(text), ts)
		stats.prompts_added += 1
	}
	flush(db, &cur)
	file_rec_save(db, path, mtime, size, r.line_end, "")
}

// A bare slash command ("/clear", "/model opus") is not a prompt anyone would search for.
transcript_is_slash_command :: proc(t: string) -> bool {
	s := strings.trim_space(t)
	if len(s) < 2 || s[0] != '/' do return false
	sp := strings.index_byte(s, ' ')
	word := sp < 0 ? s[1:] : s[1:sp]
	for ch in transmute([]u8)word {
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == ':'
		if !ok do return false
	}
	return len(word) > 0 && len(s) <= 48
}

// `~/.claude/history.jsonl`: {"display","timestamp"(ms),"project","sessionId"} per typed
// prompt (interactive Claude Code only). Keeps sessions whose transcript is gone, so they
// still show up in history (prompts-only, not resumable). Lines without a sessionId
// (older Claude Code) cannot be tied to a session and are skipped.
search_index_claude_history :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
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
		if st := sq_prepare(db, "SELECT sid FROM sessions WHERE source=?"); st != nil {
			sq_bind_i64(st, 1, SRC_CLAUDE_HISTORY)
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
	// Sessions interleave (several terminals at once): keep their accumulators by id.
	accs := make(map[string]^Session_Acc, 64, context.temp_allocator)
	order := make([dynamic]^Session_Acc, 0, 64, context.temp_allocator)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 || len(line) > SEARCH_LINE_MAX_BYTES do continue
		if !strings.contains(line, `"sessionId"`) do continue
		free_all(la.alloc)
		tl := claude_history_parse_line(line, la.alloc)
		if len(tl.sid) == 0 || len(tl.text) == 0 do continue
		acc, has := accs[tl.sid]
		if !has {
			acc = new(Session_Acc, context.temp_allocator)
			acc^ = Session_Acc{sid = strings.clone(tl.sid, context.temp_allocator), source = SRC_CLAUDE_HISTORY}
			session_load(db, acc.sid, acc)
			if !acc.exists do acc.source = SRC_CLAUDE_HISTORY
			accs[acc.sid] = acc
			append(&order, acc)
		}
		if acc.source != SRC_CLAUDE_HISTORY do continue // the transcript already holds these prompts
		if len(acc.cwd) == 0 && len(tl.cwd) > 0 do acc.cwd = strings.clone(tl.cwd, context.temp_allocator)
		session_add_prompt(db, acc, tl.text, tl.ts)
		stats.prompts_added += 1
	}
	for acc in order {
		if acc.source == SRC_CLAUDE_HISTORY && acc.n_prompts > 0 do session_save(db, acc)
	}
	file_rec_save(db, path, mtime, size, r.line_end, "")
}

// One `~/.claude/history.jsonl` line -> prompt (kind .Prompt), or kind .None for noise.
claude_history_parse_line :: proc(line: string, allocator := context.temp_allocator) -> Transcript_Line {
	out: Transcript_Line
	val, err := json.parse(transmute([]u8)line, allocator = allocator)
	if err != .None do return out
	obj, is_o := val.(json.Object)
	if !is_o do return out
	text := strings.trim_space(json_obj_str(obj, "display", ""))
	if transcript_is_noise_prompt(text) || transcript_is_slash_command(text) do return out
	out.kind = .Prompt
	out.sid = json_obj_str(obj, "sessionId", "")
	out.cwd = json_obj_str(obj, "project", "")
	out.text = text
	out.ts = json_obj_i64(obj, "timestamp", 0) / 1000
	return out
}

// `~/.codex/session_index.jsonl`: Codex's own thread names become session titles.
search_index_codex_titles :: proc(db: Sqlite3, path: string, mtime, size: i64, mu: ^sync.Mutex) {
	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	rec := file_rec_load(db, path)
	if rec.found && rec.mtime == mtime && rec.size == size do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")
	s := string(data)
	for line in strings.split_lines_iterator(&s) {
		if len(line) < 2 do continue
		val, jerr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if jerr != .None do continue
		obj, is_o := val.(json.Object)
		if !is_o do continue
		sid := json_obj_str(obj, "id", "")
		name := json_obj_str(obj, "thread_name", "")
		if len(sid) == 0 || len(name) == 0 do continue
		acc := Session_Acc{sid = sid}
		session_load(db, sid, &acc)
		if !acc.exists do continue
		before := acc.title
		session_apply_title(db, &acc, name, 3)
		if acc.title != before do session_save(db, &acc)
	}
	file_rec_save(db, path, mtime, size, size, "")
}

Transcript_File :: struct {
	path:  string,
	mtime: i64,
	size:  i64,
}

collect_jsonl_recursive :: proc(dir: string, depth: int, out: ^[dynamic]Transcript_File) {
	if depth > 5 do return
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for e in entries {
		if e.type == .Directory {
			collect_jsonl_recursive(e.fullpath, depth + 1, out)
		} else if e.type == .Regular && strings.has_suffix(e.name, ".jsonl") {
			append(out, Transcript_File{strings.clone(e.fullpath, context.temp_allocator), time.time_to_unix(e.modification_time), e.size})
		}
	}
}

// Full incremental pass over every known transcript root under `home`.
search_index_transcripts :: proc(db: Sqlite3, home: string, mu: ^sync.Mutex = nil) -> Transcript_Scan_Stats {
	stats: Transcript_Scan_Stats
	if db == nil || len(home) == 0 do return stats

	// 1. Claude Code: ~/.claude/projects/*/*.jsonl
	claude_files := make([dynamic]Transcript_File, 0, 256, context.temp_allocator)
	if dirs, err := os.read_all_directory_by_path(fmt.tprintf("%s/.claude/projects", home), context.temp_allocator); err == nil {
		for d in dirs {
			if d.type != .Directory do continue
			files, ferr := os.read_all_directory_by_path(d.fullpath, context.temp_allocator)
			if ferr != nil do continue
			for f in files {
				if f.type != .Regular || !strings.has_suffix(f.name, ".jsonl") do continue
				append(&claude_files, Transcript_File{strings.clone(f.fullpath, context.temp_allocator), time.time_to_unix(f.modification_time), f.size})
			}
		}
	}
	// Newest first, so recent sessions become searchable soonest on a cold index.
	slice.sort_by(claude_files[:], proc(a, b: Transcript_File) -> bool { return a.mtime > b.mtime })
	for f in claude_files {
		stats.files_seen += 1
		search_index_claude_file(db, f.path, f.mtime, f.size, mu, &stats)
	}

	// 2. Codex rollouts, then history.jsonl (needs to know which rollouts exist), then titles.
	codex_files := make([dynamic]Transcript_File, 0, 64, context.temp_allocator)
	collect_jsonl_recursive(fmt.tprintf("%s/.codex/sessions", home), 0, &codex_files)
	slice.sort_by(codex_files[:], proc(a, b: Transcript_File) -> bool { return a.mtime > b.mtime })
	for f in codex_files {
		stats.files_seen += 1
		search_index_codex_file(db, f.path, f.mtime, f.size, mu, &stats)
	}
	hist := fmt.tprintf("%s/.codex/history.jsonl", home)
	if info, err := os.stat(hist, context.temp_allocator); err == nil {
		stats.files_seen += 1
		search_index_codex_history(db, hist, time.time_to_unix(info.modification_time), info.size, mu, &stats)
	}
	chist := fmt.tprintf("%s/.claude/history.jsonl", home)
	if info, err := os.stat(chist, context.temp_allocator); err == nil {
		stats.files_seen += 1
		search_index_claude_history(db, chist, time.time_to_unix(info.modification_time), info.size, mu, &stats)
	}
	idx := fmt.tprintf("%s/.codex/session_index.jsonl", home)
	if info, err := os.stat(idx, context.temp_allocator); err == nil {
		search_index_codex_titles(db, idx, time.time_to_unix(info.modification_time), info.size, mu)
	}
	search_index_gemini(db, home, mu, &stats) // gemini_history.odin
	search_index_opencode(db, home, mu, &stats) // opencode_history.odin
	return stats
}

// ── Transcript -> Diri thread import (for "Older sessions") ────────────────────

Imported_Msg :: struct {
	from_user: bool,
	text:      string,
}

IMPORT_MAX_MSGS      :: 40
IMPORT_MAX_MSG_BYTES :: 16 * 1024

// Reads a whole transcript into its last IMPORT_MAX_MSGS turns (consecutive assistant
// text blocks merged). Strings are cloned into `allocator`.
transcript_read_conversation :: proc(path: string, source: int, allocator := context.allocator, sid := "") -> (msgs: [dynamic]Imported_Msg, cwd: string) {
	if source == SRC_OPENCODE {
		m, oc_cwd, oc_mod := opencode_read_conversation(path, sid, allocator)
		delete(oc_mod, allocator)
		return m, oc_cwd
	}
	msgs = make([dynamic]Imported_Msg, 0, 16, allocator)
	r: Jsonl_Reader
	if !jsonl_reader_open(&r, path, 0) do return
	defer jsonl_reader_close(&r)
	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	for {
		line, ok := jsonl_reader_next(&r)
		if !ok do break
		if len(line) == 0 do continue
		free_all(la.alloc)
		tl := source == SRC_CLAUDE ? claude_parse_line(line, true, la.alloc) : codex_parse_line(line, true, la.alloc)
		if len(cwd) == 0 && len(tl.cwd) > 0 do cwd = strings.clone(tl.cwd, allocator)
		#partial switch tl.kind {
		case .Prompt:
			if len(msgs) > 0 && msgs[len(msgs) - 1].from_user && msgs[len(msgs) - 1].text == clip_utf8(tl.text, IMPORT_MAX_MSG_BYTES) do continue
			append(&msgs, Imported_Msg{true, strings.clone(clip_utf8(tl.text, IMPORT_MAX_MSG_BYTES), allocator)})
		case .Assistant:
			if len(msgs) > 0 && !msgs[len(msgs) - 1].from_user {
				prev := &msgs[len(msgs) - 1]
				if len(prev.text) < IMPORT_MAX_MSG_BYTES {
					merged := strings.concatenate({prev.text, "\n\n", strings.trim_space(tl.text)}, allocator)
					delete(prev.text, allocator)
					prev.text = strings.clone(clip_utf8(merged, IMPORT_MAX_MSG_BYTES), allocator)
					delete(merged, allocator)
				}
			} else {
				append(&msgs, Imported_Msg{false, strings.clone(clip_utf8(strings.trim_space(tl.text), IMPORT_MAX_MSG_BYTES), allocator)})
			}
		}
		if len(msgs) > IMPORT_MAX_MSGS * 2 {
			drop := len(msgs) - IMPORT_MAX_MSGS
			for i in 0 ..< drop do delete(msgs[i].text, allocator)
			remove_range(&msgs, 0, drop)
		}
	}
	if len(msgs) > IMPORT_MAX_MSGS {
		drop := len(msgs) - IMPORT_MAX_MSGS
		for i in 0 ..< drop do delete(msgs[i].text, allocator)
		remove_range(&msgs, 0, drop)
	}
	return
}

clip_utf8 :: proc(s: string, max_bytes: int) -> string {
	if len(s) <= max_bytes do return s
	cut := max_bytes
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return s[:cut]
}

// Prompts of a history-only Codex session, oldest first.
search_db_session_prompts :: proc(db: Sqlite3, sid: string, allocator := context.allocator) -> [dynamic]Imported_Msg {
	out := make([dynamic]Imported_Msg, 0, 8, allocator)
	st := sq_prepare(db, "SELECT fts.body FROM docs d JOIN fts ON fts.rowid = d.id WHERE d.kind=? AND d.key=? ORDER BY d.idx")
	if st == nil do return out
	defer sqlite3_finalize(st)
	sq_bind_i64(st, 1, DOC_PROMPT)
	sq_bind_str(st, 2, sid)
	for sqlite3_step(st) == SQLITE_ROW {
		append(&out, Imported_Msg{true, strings.clone(sq_col_str(st, 0), allocator)})
	}
	if len(out) > IMPORT_MAX_MSGS {
		drop := len(out) - IMPORT_MAX_MSGS
		for i in 0 ..< drop do delete(out[i].text, allocator)
		remove_range(&out, 0, drop)
	}
	return out
}

// Per-line scratch memory for parsing transcripts: reset before every line, so a
// 50 MB transcript never holds more than one line's JSON at a time.
Line_Arena :: struct {
	arena: virtual.Arena,
	alloc: mem.Allocator,
}

// Initialise in place: the allocator points at `la.arena`.
line_arena_init :: proc(la: ^Line_Arena) {
	_ = virtual.arena_init_growing(&la.arena)
	la.alloc = virtual.arena_allocator(&la.arena)
}

line_arena_end :: proc(la: ^Line_Arena) {
	virtual.arena_destroy(&la.arena)
}
