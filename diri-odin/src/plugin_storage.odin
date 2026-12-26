package diri

// What plugins keep (`diri.storage`): one database, plugins/storage.sqlite, keyed by plugin, scope and
// key. The plugin's id comes from Diri, never from the plugin, so none can reach another's.

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

PLUGIN_STORE_MAX_KEYS      :: 2000
PLUGIN_STORE_MAX_VAL_BYTES :: 64 * 1024
PLUGIN_STORE_MAX_TOTAL     :: 10 * 1024 * 1024

Plugin_Storage :: struct {
	mu:   sync.Mutex,
	db:   Sqlite3,
	path: string,
}

g_plugin_storage: Plugin_Storage

plugin_storage_default_path :: proc(allocator := context.temp_allocator) -> string {
	return pjoin(diri_ensure_data_dir(), "plugins", "storage.sqlite", allocator = allocator)
}

plugin_storage_open :: proc(path: string = "") -> bool {
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	if g_plugin_storage.db != nil && (len(path) == 0 || g_plugin_storage.path == path) do return true
	p := len(path) > 0 ? path : plugin_storage_default_path()
	if g_plugin_storage.db != nil {
		sqlite3_close_v2(g_plugin_storage.db)
		g_plugin_storage.db = nil
		delete(g_plugin_storage.path)
		g_plugin_storage.path = ""
	}
	dir := filepath.dir(p)
	_ = os.make_directory_all(dir)

	cpath := strings.clone_to_cstring(p, context.temp_allocator)
	db: Sqlite3
	if sqlite3_open_v2(cpath, &db, c.int(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX), nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return false
	}
	sqlite3_busy_timeout(db, 500)
	_ = sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
	schema: cstring = `CREATE TABLE IF NOT EXISTS plugin_kv (
		plugin_id TEXT NOT NULL,
		scope TEXT NOT NULL,
		k TEXT NOT NULL,
		v TEXT NOT NULL,
		updated_at INTEGER NOT NULL,
		PRIMARY KEY (plugin_id, scope, k)
	);`
	if sqlite3_exec(db, schema, nil, nil, nil) != SQLITE_OK {
		sqlite3_close_v2(db)
		return false
	}
	g_plugin_storage.db = db
	g_plugin_storage.path = strings.clone(p)
	return true
}

plugin_storage_close :: proc() {
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	if g_plugin_storage.db != nil {
		sqlite3_close_v2(g_plugin_storage.db)
		g_plugin_storage.db = nil
	}
	if len(g_plugin_storage.path) > 0 {
		delete(g_plugin_storage.path)
		g_plugin_storage.path = ""
	}
}

@(private = "file")
valid_store_scope :: proc(scope: string) -> string {
	s := strings.trim_space(scope)
	if len(s) == 0 || len(s) > 128 do return "global"
	return s
}

plugin_storage_get :: proc(plugin_id, scope, key: string, allocator := context.temp_allocator) -> (val: string, found: bool) {
	if !plugin_storage_open() do return "", false
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	sc := valid_store_scope(scope)

	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "SELECT v FROM plugin_kv WHERE plugin_id=?1 AND scope=?2 AND k=?3", -1, &st, nil) != SQLITE_OK {
		return "", false
	}
	defer sqlite3_finalize(st)
	sqlite3_bind_text(st, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 2, raw_data(sc), c.int(len(sc)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 3, raw_data(key), c.int(len(key)), SQLITE_TRANSIENT)
	if sqlite3_step(st) == SQLITE_ROW {
		txt := sqlite3_column_text(st, 0)
		n := sqlite3_column_bytes(st, 0)
		if txt != nil && n > 0 {
			buf := make([]u8, int(n), allocator)
			copy(buf, ([^]u8)(txt)[:n])
			return string(buf), true
		}
		return "", true
	}
	return "", false
}

plugin_storage_set :: proc(plugin_id, scope, key, val: string) -> (ok: bool, err: string) {
	if len(key) == 0 || len(key) > 256 do return false, "invalid storage key"
	if len(val) > PLUGIN_STORE_MAX_VAL_BYTES do return false, "storage value exceeds 64 KB quota"
	if !plugin_storage_open() do return false, "storage unavailable"
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	sc := valid_store_scope(scope)

	// Byte-accurate quota check (CAST(v AS BLOB) counts UTF-8 bytes, not runes; accounts for overwrites)
	existed := false
	old_bytes: i64 = 0
	est: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "SELECT LENGTH(CAST(v AS BLOB)) FROM plugin_kv WHERE plugin_id=?1 AND scope=?2 AND k=?3", -1, &est, nil) == SQLITE_OK {
		defer sqlite3_finalize(est)
		sqlite3_bind_text(est, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
		sqlite3_bind_text(est, 2, raw_data(sc), c.int(len(sc)), SQLITE_TRANSIENT)
		sqlite3_bind_text(est, 3, raw_data(key), c.int(len(key)), SQLITE_TRANSIENT)
		if sqlite3_step(est) == SQLITE_ROW {
			existed = true
			old_bytes = sqlite3_column_int64(est, 0)
		}
	}

	qst: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(v AS BLOB))),0) FROM plugin_kv WHERE plugin_id=?1", -1, &qst, nil) == SQLITE_OK {
		defer sqlite3_finalize(qst)
		sqlite3_bind_text(qst, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
		if sqlite3_step(qst) == SQLITE_ROW {
			cnt := sqlite3_column_int64(qst, 0)
			tot := sqlite3_column_int64(qst, 1)
			if !existed && cnt >= PLUGIN_STORE_MAX_KEYS do return false, "plugin exceeded 2000-key storage quota"
			if (tot - old_bytes) + i64(len(val)) > PLUGIN_STORE_MAX_TOTAL do return false, "plugin exceeded 10 MB storage quota"
		}
	}

	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "INSERT OR REPLACE INTO plugin_kv (plugin_id, scope, k, v, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &st, nil) != SQLITE_OK {
		return false, "storage prepare failed"
	}
	defer sqlite3_finalize(st)
	sqlite3_bind_text(st, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 2, raw_data(sc), c.int(len(sc)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 3, raw_data(key), c.int(len(key)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 4, raw_data(val), c.int(len(val)), SQLITE_TRANSIENT)
	sqlite3_bind_int64(st, 5, time.now()._nsec / 1_000_000_000)
	if sqlite3_step(st) != SQLITE_DONE do return false, "storage write failed"
	return true, ""
}

plugin_storage_del :: proc(plugin_id, scope, key: string) -> bool {
	if !plugin_storage_open() do return false
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	sc := valid_store_scope(scope)
	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "DELETE FROM plugin_kv WHERE plugin_id=?1 AND scope=?2 AND k=?3", -1, &st, nil) != SQLITE_OK {
		return false
	}
	defer sqlite3_finalize(st)
	sqlite3_bind_text(st, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 2, raw_data(sc), c.int(len(sc)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 3, raw_data(key), c.int(len(key)), SQLITE_TRANSIENT)
	return sqlite3_step(st) == SQLITE_DONE
}

Plugin_Kv_Item :: struct {
	key: string,
	val: string,
}

// Newest first.
plugin_storage_list :: proc(plugin_id, scope, prefix: string, allocator := context.temp_allocator) -> [dynamic]Plugin_Kv_Item {
	out := make([dynamic]Plugin_Kv_Item, 0, 16, allocator)
	if !plugin_storage_open() do return out
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	sc := valid_store_scope(scope)
	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "SELECT k, v FROM plugin_kv WHERE plugin_id=?1 AND scope=?2 AND substr(k, 1, length(?3)) = ?3 ORDER BY updated_at DESC, k", -1, &st, nil) != SQLITE_OK do return out
	defer sqlite3_finalize(st)
	// A nil pointer would bind NULL, which nothing equals.
	pre := len(prefix) > 0 ? raw_data(prefix) : raw_data(string(" "))
	sqlite3_bind_text(st, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 2, raw_data(sc), c.int(len(sc)), SQLITE_TRANSIENT)
	sqlite3_bind_text(st, 3, pre, c.int(len(prefix)), SQLITE_TRANSIENT)
	for sqlite3_step(st) == SQLITE_ROW {
		k, v := sqlite3_column_text(st, 0), sqlite3_column_text(st, 1)
		kn, vn := sqlite3_column_bytes(st, 0), sqlite3_column_bytes(st, 1)
		if k == nil || kn <= 0 do continue
		append(&out, Plugin_Kv_Item{
			key = strings.clone(string(([^]u8)(k)[:kn]), allocator),
			val = v != nil && vn > 0 ? strings.clone(string(([^]u8)(v)[:vn]), allocator) : "",
		})
	}
	return out
}

plugin_storage_wipe_plugin :: proc(plugin_id: string) {
	if !plugin_storage_open() do return
	sync.mutex_lock(&g_plugin_storage.mu)
	defer sync.mutex_unlock(&g_plugin_storage.mu)
	st: Sqlite3_Stmt
	if sqlite3_prepare_v2(g_plugin_storage.db, "DELETE FROM plugin_kv WHERE plugin_id=?1", -1, &st, nil) != SQLITE_OK do return
	defer sqlite3_finalize(st)
	sqlite3_bind_text(st, 1, raw_data(plugin_id), c.int(len(plugin_id)), SQLITE_TRANSIENT)
	_ = sqlite3_step(st)
}
