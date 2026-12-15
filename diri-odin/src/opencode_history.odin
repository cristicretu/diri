package diri

// OpenCode sessions in History (⌘Y), Search (⌘K), iPhone History and Discovery/Welcome.
//
// Modern OpenCode stores sessions in SQLite (`~/.local/share/opencode/opencode.db`, or
// `$XDG_DATA_HOME/opencode/opencode.db` when set) with tables `session`, `message`, `part`
// (each message/part holds a JSON payload in `data`). Older installs stored one JSON file per
// session/message/part under `~/.local/share/opencode/storage/`.
//
// Everything here opens `opencode.db` read-only and never modifies OpenCode's state.
// Opening a session in Diri chat loads its recent turns and sets `acp_agent = "acp:opencode"`
// + `acp_sid = <session id>`, so the next reply resumes it via ACP `session/load`; opening in
// a terminal runs `opencode -s <session id>`.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

SRC_OPENCODE :: 6

// OpenCode's data directory under `home` (`$XDG_DATA_HOME/opencode` when inside `home`,
// `%LOCALAPPDATA%/opencode` on Windows when present, else `<home>/.local/share/opencode`).
opencode_data_dir :: proc(home: string, allocator := context.temp_allocator) -> string {
	h := strings.trim_right(home, "/\\")
	if len(h) == 0 do return ""
	if xdg, ok := os.lookup_env("XDG_DATA_HOME", context.temp_allocator); ok && len(xdg) > 1 {
		xt := strings.trim_right(xdg, "/\\")
		if strings.has_prefix(xt, h) {
			cand := fmt.tprintf("%s/opencode", xt)
			if os.exists(cand) do return strings.clone(cand, allocator)
		}
	}
	when ODIN_OS == .Windows {
		if la, ok := os.lookup_env("LOCALAPPDATA", context.temp_allocator); ok && len(la) > 1 {
			lt := strings.trim_right(la, "/\\")
			if strings.has_prefix(lt, h) {
				cand := fmt.tprintf("%s/opencode", lt)
				if os.exists(cand) do return strings.clone(cand, allocator)
			}
		}
	}
	return fmt.aprintf("%s/.local/share/opencode", h, allocator = allocator)
}

@(private = "file")
opencode_ms_to_unix :: proc(v: i64) -> i64 {
	if v > 10_000_000_000 do return v / 1000
	return v
}

@(private = "file")
opencode_is_placeholder_title :: proc(title: string) -> bool {
	return strings.has_prefix(title, "New session - ") || strings.has_prefix(title, "Child session - ")
}

// Combined mtime + size of `opencode.db` and its `-wal` sibling so WAL writes invalidate the cache.
@(private = "file")
opencode_db_stamp :: proc(db_path: string) -> (mtime, size: i64, ok: bool) {
	info, err := os.stat(db_path, context.temp_allocator)
	if err != nil || info.type != .Regular do return 0, 0, false
	mtime = time.time_to_unix(info.modification_time)
	size = info.size
	wal := fmt.tprintf("%s-wal", db_path)
	if wi, werr := os.stat(wal, context.temp_allocator); werr == nil && wi.type == .Regular {
		wm := time.time_to_unix(wi.modification_time)
		if wm > mtime do mtime = wm
		size += wi.size
	}
	return mtime, size, true
}

@(private = "file")
opencode_extract_text_part :: proc(raw: string, allocator: mem.Allocator) -> (text: string, ok: bool) {
	if len(raw) == 0 || !strings.contains(raw, `"text"`) do return "", false
	val, jerr := json.parse(transmute([]u8)raw, allocator = allocator)
	if jerr != .None do return "", false
	o, is_o := val.(json.Object)
	if !is_o do return "", false
	if json_obj_str(o, "type", "") != "text" do return "", false
	if json_obj_bool(o, "synthetic", false) || json_obj_bool(o, "ignored", false) do return "", false
	txt := strings.trim_space(json_obj_str(o, "text", ""))
	return txt, len(txt) > 0
}

@(private = "file")
opencode_parse_msg_meta :: proc(raw: string, allocator: mem.Allocator) -> (role, model_id: string, created_unix: i64) {
	if len(raw) == 0 do return
	val, jerr := json.parse(transmute([]u8)raw, allocator = allocator)
	if jerr != .None do return
	o, is_o := val.(json.Object)
	if !is_o do return
	role = json_obj_str(o, "role", "")
	if tv, has_t := o["time"]; has_t {
		if to, is_to := tv.(json.Object); is_to {
			created_unix = opencode_ms_to_unix(json_obj_i64(to, "created", 0))
		}
	}
	prov := json_obj_str(o, "providerID", "")
	mod := json_obj_str(o, "modelID", "")
	if (len(prov) == 0 || len(mod) == 0) {
		if mv, has_m := o["model"]; has_m {
			if mo, is_mo := mv.(json.Object); is_mo {
				if len(prov) == 0 do prov = json_obj_str(mo, "providerID", "")
				if len(mod) == 0 do mod = json_obj_str(mo, "modelID", "")
			}
		}
	}
	if len(prov) > 0 && len(mod) > 0 {
		model_id = fmt.aprintf("acp:opencode/%s/%s", prov, mod, allocator = allocator)
	}
	return
}

// ── Search index (SQLite `opencode.db` + legacy JSON fallback) ───────────────

@(private = "file")
search_index_opencode_db :: proc(db: Sqlite3, db_path: string, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	mtime, size, ok := opencode_db_stamp(db_path)
	if !ok do return
	stats.files_seen += 1

	if mu != nil do sync.mutex_lock(mu)
	rec := file_rec_load(db, db_path)
	if mu != nil do sync.mutex_unlock(mu)
	if rec.found && rec.mtime == mtime && rec.size == size do return

	oc, oc_ok := search_db_open(db_path, read_only = true)
	if !oc_ok do return
	defer search_db_close(oc)

	st_sess := sq_prepare(oc, `SELECT id, COALESCE(directory, ''), COALESCE(title, ''), COALESCE(time_created, 0), COALESCE(time_updated, 0)
		FROM session WHERE parent_id IS NULL AND time_archived IS NULL ORDER BY time_updated DESC`)
	if st_sess == nil do return
	defer sqlite3_finalize(st_sess)

	st_parts := sq_prepare(oc, `SELECT m.data, p.data, COALESCE(m.time_created, 0)
		FROM message m JOIN part p ON p.message_id = m.id
		WHERE m.session_id = ?
		ORDER BY m.time_created ASC, p.time_created ASC`)
	if st_parts == nil do return
	defer sqlite3_finalize(st_parts)

	if mu != nil do sync.mutex_lock(mu)
	defer if mu != nil do sync.mutex_unlock(mu)
	stats.files_parsed += 1
	_ = sq_exec(db, "BEGIN")
	defer _ = sq_exec(db, "COMMIT")

	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)

	for sqlite3_step(st_sess) == SQLITE_ROW {
		sid := strings.clone(sq_col_str(st_sess, 0), context.temp_allocator)
		if len(sid) == 0 do continue
		dir := strings.clone(sq_col_str(st_sess, 1), context.temp_allocator)
		title := strings.clone(sq_col_str(st_sess, 2), context.temp_allocator)
		tc := opencode_ms_to_unix(sq_col_i64(st_sess, 3))
		tu := opencode_ms_to_unix(sq_col_i64(st_sess, 4))
		ts := tu > 0 ? tu : tc

		acc := Session_Acc{sid = sid}
		session_load(db, sid, &acc)
		if acc.exists && acc.source == SRC_OPENCODE && acc.ts == ts && acc.path == db_path && acc.n_prompts > 0 {
			continue
		}
		if acc.exists do session_drop(db, sid)
		acc = Session_Acc{sid = sid, source = SRC_OPENCODE, cwd = dir, path = db_path}

		sqlite3_reset(st_parts)
		sq_bind_str(st_parts, 1, sid)
		for sqlite3_step(st_parts) == SQLITE_ROW {
			free_all(la.alloc)
			mraw := sq_col_str(st_parts, 0)
			if !strings.contains(mraw, `"user"`) do continue
			praw := sq_col_str(st_parts, 1)
			mts := opencode_ms_to_unix(sq_col_i64(st_parts, 2))
			role, _, m_created := opencode_parse_msg_meta(mraw, la.alloc)
			if role != "user" do continue
			txt, txt_ok := opencode_extract_text_part(praw, la.alloc)
			if !txt_ok || transcript_is_noise_prompt(txt) || transcript_is_slash_command(txt) do continue
			pts := m_created > 0 ? m_created : (mts > 0 ? mts : ts)
			session_add_prompt(db, &acc, txt, pts)
			stats.prompts_added += 1
		}
		if acc.n_prompts > 0 {
			if len(title) > 0 && !opencode_is_placeholder_title(title) {
				session_apply_title(db, &acc, title, 3)
			}
			if ts > acc.ts do acc.ts = ts
			session_save(db, &acc)
		}
	}
	file_rec_save(db, db_path, mtime, size, size, "")
}

// Legacy OpenCode JSON layout (`storage/session/<proj>/ses_*.json`, `storage/message/<sid>/`, `storage/part/<mid>/`).
@(private = "file")
search_index_opencode_legacy :: proc(db: Sqlite3, data_dir: string, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	sess_root := fmt.tprintf("%s/storage/session", data_dir)
	pdirs, err := os.read_all_directory_by_path(sess_root, context.temp_allocator)
	if err != nil do return
	for pd in pdirs {
		if pd.type != .Directory do continue
		files, ferr := os.read_all_directory_by_path(pd.fullpath, context.temp_allocator)
		if ferr != nil do continue
		for f in files {
			if f.type != .Regular || !strings.has_suffix(f.name, ".json") do continue
			stats.files_seen += 1
			mtime := time.time_to_unix(f.modification_time)
			size := f.size
			if mu != nil do sync.mutex_lock(mu)
			rec := file_rec_load(db, f.fullpath)
			if mu != nil do sync.mutex_unlock(mu)
			if rec.found && rec.mtime == mtime && rec.size == size do continue

			raw, rerr := os.read_entire_file_from_path(f.fullpath, context.temp_allocator)
			if rerr != nil || len(raw) == 0 do continue
			val, jerr := json.parse(raw, allocator = context.temp_allocator)
			so, is_o := val.(json.Object)
			if jerr != .None || !is_o do continue
			if len(json_obj_str(so, "parentID", "")) > 0 do continue
			sid := json_obj_str(so, "id", "")
			if len(sid) == 0 do continue
			ts: i64 = mtime
			if tv, has_t := so["time"]; has_t {
				if to, is_to := tv.(json.Object); is_to {
					if json_obj_i64(to, "archived", 0) > 0 do continue
					tu := opencode_ms_to_unix(json_obj_i64(to, "updated", 0))
					tc := opencode_ms_to_unix(json_obj_i64(to, "created", 0))
					if tu > 0 do ts = tu
					else if tc > 0 do ts = tc
				}
			}
			dir := json_obj_str(so, "directory", "")
			title := json_obj_str(so, "title", "")

			if mu != nil do sync.mutex_lock(mu)
			existing := Session_Acc{sid = sid}
			session_load(db, sid, &existing)
			already_from_db := existing.exists && existing.source == SRC_OPENCODE && strings.has_suffix(existing.path, ".db")
			if already_from_db {
				file_rec_save(db, f.fullpath, mtime, size, size, sid)
				if mu != nil do sync.mutex_unlock(mu)
				continue
			}
			stats.files_parsed += 1
			_ = sq_exec(db, "BEGIN")
			if existing.exists do session_drop(db, sid)
			acc := Session_Acc{sid = sid, source = SRC_OPENCODE, cwd = dir, path = f.fullpath}

			msgs, _, _ := opencode_read_legacy_session(data_dir, sid, context.temp_allocator)
			for m in msgs {
				if !m.from_user do continue
				if transcript_is_noise_prompt(m.text) || transcript_is_slash_command(m.text) do continue
				session_add_prompt(db, &acc, m.text, ts)
				stats.prompts_added += 1
			}
			if acc.n_prompts > 0 {
				if len(title) > 0 && !opencode_is_placeholder_title(title) do session_apply_title(db, &acc, title, 3)
				if ts > acc.ts do acc.ts = ts
				session_save(db, &acc)
			}
			file_rec_save(db, f.fullpath, mtime, size, size, sid)
			_ = sq_exec(db, "COMMIT")
			if mu != nil do sync.mutex_unlock(mu)
		}
	}
}

// search_index_transcripts: every OpenCode session on disk (SQLite DB + legacy JSON fallback).
search_index_opencode :: proc(db: Sqlite3, home: string, mu: ^sync.Mutex, stats: ^Transcript_Scan_Stats) {
	data_dir := opencode_data_dir(home, context.temp_allocator)
	if len(data_dir) == 0 do return
	db_path := fmt.tprintf("%s/opencode.db", data_dir)
	search_index_opencode_db(db, db_path, mu, stats)
	search_index_opencode_legacy(db, data_dir, mu, stats)
}

// ── Conversation import for resume ───────────────────────────────────────────

@(private = "file")
opencode_append_msg :: proc(msgs: ^[dynamic]Imported_Msg, from_user: bool, raw_text: string, allocator: mem.Allocator) {
	txt := strings.trim_space(raw_text)
	if len(txt) == 0 do return
	clipped := clip_utf8(txt, IMPORT_MAX_MSG_BYTES)
	if from_user {
		if len(msgs) > 0 && msgs[len(msgs) - 1].from_user && msgs[len(msgs) - 1].text == clipped do return
		append(msgs, Imported_Msg{true, strings.clone(clipped, allocator)})
	} else {
		if len(msgs) > 0 && !msgs[len(msgs) - 1].from_user {
			prev := &msgs[len(msgs) - 1]
			if len(prev.text) < IMPORT_MAX_MSG_BYTES {
				merged := strings.concatenate({prev.text, "\n\n", clipped}, allocator)
				delete(prev.text, allocator)
				prev.text = strings.clone(clip_utf8(merged, IMPORT_MAX_MSG_BYTES), allocator)
				delete(merged, allocator)
			}
		} else {
			append(msgs, Imported_Msg{false, strings.clone(clipped, allocator)})
		}
	}
	if len(msgs) > IMPORT_MAX_MSGS * 2 {
		drop := len(msgs) - IMPORT_MAX_MSGS
		for i in 0 ..< drop do delete(msgs[i].text, allocator)
		remove_range(msgs, 0, drop)
	}
}

@(private = "file")
opencode_trim_msgs :: proc(msgs: ^[dynamic]Imported_Msg, allocator: mem.Allocator) {
	if len(msgs) > IMPORT_MAX_MSGS {
		drop := len(msgs) - IMPORT_MAX_MSGS
		for i in 0 ..< drop do delete(msgs[i].text, allocator)
		remove_range(msgs, 0, drop)
	}
}

@(private = "file")
opencode_read_legacy_session :: proc(data_dir, sid: string, allocator: mem.Allocator) -> (msgs: [dynamic]Imported_Msg, cwd: string, model: string) {
	msgs = make([dynamic]Imported_Msg, 0, 16, allocator)
	Msg_Item :: struct {
		id:      string,
		role:    string,
		model:   string,
		created: i64,
	}
	msg_dir := fmt.tprintf("%s/storage/message/%s", data_dir, sid)
	entries, err := os.read_all_directory_by_path(msg_dir, context.temp_allocator)
	if err != nil do return
	items := make([dynamic]Msg_Item, 0, len(entries), context.temp_allocator)
	for e in entries {
		if e.type != .Regular || !strings.has_suffix(e.name, ".json") do continue
		raw, rerr := os.read_entire_file_from_path(e.fullpath, context.temp_allocator)
		if rerr != nil do continue
		role, mid_model, created := opencode_parse_msg_meta(string(raw), context.temp_allocator)
		if role != "user" && role != "assistant" do continue
		mid := strings.trim_suffix(e.name, ".json")
		if val, jerr := json.parse(raw, allocator = context.temp_allocator); jerr == .None {
			if o, is_o := val.(json.Object); is_o {
				if id := json_obj_str(o, "id", ""); len(id) > 0 do mid = id
			}
		}
		append(&items, Msg_Item{id = strings.clone(mid, context.temp_allocator), role = role, model = mid_model, created = created})
	}
	slice.sort_by(items[:], proc(a, b: Msg_Item) -> bool {
		if a.created != b.created do return a.created < b.created
		return a.id < b.id
	})
	last_model := ""
	for it in items {
		if len(it.model) > 0 do last_model = it.model
		pdir := fmt.tprintf("%s/storage/part/%s", data_dir, it.id)
		pents, perr := os.read_all_directory_by_path(pdir, context.temp_allocator)
		if perr != nil do continue
		slice.sort_by(pents, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for pe in pents {
			if pe.type != .Regular || !strings.has_suffix(pe.name, ".json") do continue
			praw, prerr := os.read_entire_file_from_path(pe.fullpath, context.temp_allocator)
			if prerr != nil do continue
			txt, tok := opencode_extract_text_part(string(praw), context.temp_allocator)
			if !tok do continue
			if it.role == "user" && (transcript_is_noise_prompt(txt) || transcript_is_slash_command(txt)) do continue
			opencode_append_msg(&msgs, it.role == "user", txt, allocator)
		}
	}
	opencode_trim_msgs(&msgs, allocator)
	if len(last_model) > 0 do model = strings.clone(last_model, allocator)
	return
}

// Reads the recent user + assistant text turns of an OpenCode session from `opencode.db` (or a
// legacy session JSON path), plus its working directory and last used model (`acp:opencode/...`).
opencode_read_conversation :: proc(path, sid: string, allocator := context.allocator) -> (msgs: [dynamic]Imported_Msg, cwd: string, model: string) {
	msgs = make([dynamic]Imported_Msg, 0, 16, allocator)
	if len(path) == 0 || len(sid) == 0 do return
	if strings.has_suffix(path, ".json") {
		if raw, err := os.read_entire_file_from_path(path, context.temp_allocator); err == nil {
			if val, jerr := json.parse(raw, allocator = context.temp_allocator); jerr == .None {
				if so, is_o := val.(json.Object); is_o {
					if d := json_obj_str(so, "directory", ""); len(d) > 0 do cwd = strings.clone(d, allocator)
				}
			}
		}
		if idx := strings.index(path, "/storage/session/"); idx > 0 {
			delete(msgs)
			lmsgs, _, lmod := opencode_read_legacy_session(path[:idx], sid, allocator)
			return lmsgs, cwd, lmod
		}
		return
	}

	oc, ok := search_db_open(path, read_only = true)
	if !ok do return
	defer search_db_close(oc)

	if st := sq_prepare(oc, "SELECT COALESCE(directory, '') FROM session WHERE id = ?"); st != nil {
		sq_bind_str(st, 1, sid)
		if sqlite3_step(st) == SQLITE_ROW {
			if d := sq_col_str(st, 0); len(d) > 0 do cwd = strings.clone(d, allocator)
		}
		sqlite3_finalize(st)
	}

	st := sq_prepare(oc, `SELECT m.data, p.data
		FROM message m JOIN part p ON p.message_id = m.id
		WHERE m.session_id = ?
		ORDER BY m.time_created ASC, p.time_created ASC`)
	if st == nil do return
	defer sqlite3_finalize(st)
	sq_bind_str(st, 1, sid)

	la: Line_Arena
	line_arena_init(&la)
	defer line_arena_end(&la)
	last_model := ""
	for sqlite3_step(st) == SQLITE_ROW {
		free_all(la.alloc)
		mraw := sq_col_str(st, 0)
		praw := sq_col_str(st, 1)
		role, mid_model, _ := opencode_parse_msg_meta(mraw, la.alloc)
		if len(mid_model) > 0 {
			delete(last_model)
			last_model = strings.clone(mid_model)
		}
		if role != "user" && role != "assistant" do continue
		txt, tok := opencode_extract_text_part(praw, la.alloc)
		if !tok do continue
		if role == "user" && (transcript_is_noise_prompt(txt) || transcript_is_slash_command(txt)) do continue
		opencode_append_msg(&msgs, role == "user", txt, allocator)
	}
	opencode_trim_msgs(&msgs, allocator)
	if len(last_model) > 0 {
		model = strings.clone(last_model, allocator)
		delete(last_model)
	}
	return
}

// ── Discovery / Welcome scan ─────────────────────────────────────────────────

// Scans OpenCode's `opencode.db` for projects and session counts (used by discovery.odin and welcome_import.odin).
scan_opencode_sessions :: proc(res: ^Discovery_Result, home: string) {
	data_dir := opencode_data_dir(home, context.temp_allocator)
	if len(data_dir) == 0 do return
	db_path := fmt.tprintf("%s/opencode.db", data_dir)
	oc, ok := search_db_open(db_path, read_only = true)
	if !ok do return
	defer search_db_close(oc)

	st := sq_prepare(oc, `SELECT COALESCE(s.directory, ''), COALESCE(s.title, ''), COALESCE(s.time_updated, s.time_created, 0)
		FROM session s
		WHERE s.parent_id IS NULL AND s.time_archived IS NULL
		  AND EXISTS (SELECT 1 FROM message m WHERE m.session_id = s.id)
		ORDER BY s.time_updated DESC`)
	if st == nil do return
	defer sqlite3_finalize(st)

	title_buf: [96]u8
	for sqlite3_step(st) == SQLITE_ROW {
		dir := sq_col_str(st, 0)
		if len(dir) <= 1 do continue
		p := find_or_add_project(res, dir)
		if p == nil do continue
		res.agents[4].session_count += 1 // 4 = OpenCode
		title := sq_col_str(st, 1)
		if opencode_is_placeholder_title(title) do title = ""
		tlen := copy(title_buf[:], title)
		ts := opencode_ms_to_unix(sq_col_i64(st, 2))
		record_project_thread(p, title_buf[:], tlen, ts, 4)
	}
}
