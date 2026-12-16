package cua

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// ZERO-TOKEN CROSS-APP OS DATA BUS (`@pipe:<dataset>`)
//
// Bulk structured rows flow directly between apps and skills inside Odin at
// native speed with zero LLM token overhead. Datasets live in-memory behind a
// thread-safe cache and persist atomically (0600 temp-file + rename) as JSONL
// under `~/.diri-odin/pipes/<safe_name>.jsonl` (or `DIRI_CUA_PIPE_DIR`).
// ═════════════════════════════════════════════════════════════════════════════

PIPE_NAME_MAX_LEN    :: 64
PIPE_ENV_DIR         :: "DIRI_CUA_PIPE_DIR"
PIPE_SAMPLE_CELL_CAP :: 48

Pipe_Row :: map[string]string

Pipe_Dataset :: struct {
	name:       string,
	path:       string,
	arena:      mem.Dynamic_Arena,
	rows:       [dynamic]Pipe_Row,
	columns:    [dynamic]string,
	col_intern: map[string]string,
	disk_size:  i64,
	disk_mtime: i64,
}

Pipe_Meta :: struct {
	name:    string,
	ref:     string,
	rows:    int,
	columns: []string,
	bytes:   i64,
}

@(private = "file")
g_pipe_mu: sync.Mutex

@(private = "file")
g_pipe_cache: map[string]^Pipe_Dataset

@(private = "file")
g_pipe_tmp_seq: u64

// Validates and normalizes `"@pipe:creators"` or `"creators"` -> `"creators"`.
// Strictly allows `[a-zA-Z0-9_-]{1,64}` to block path traversal (`..`, `/`, `\`, etc.).
pipe_normalize_name :: proc(raw: string, allocator := context.temp_allocator) -> (name: string, ok: bool) {
	s := strings.trim_space(raw)
	if strings.has_prefix(s, "@pipe:") {
		s = s[len("@pipe:"):]
	}
	if len(s) == 0 || len(s) > PIPE_NAME_MAX_LEN do return "", false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		valid := (c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '_' || c == '-'
		if !valid do return "", false
	}
	return strings.clone(s, allocator), true
}

pipe_format_ref :: proc(name: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("@pipe:%s", name, allocator = allocator)
}

pipe_root_dir :: proc(allocator := context.temp_allocator) -> string {
	if env := strings.trim_space(os.get_env(PIPE_ENV_DIR, context.temp_allocator)); len(env) > 0 {
		return strings.clone(strings.trim_right(env, "\\/"), allocator)
	}
	home := cua_home_dir(context.temp_allocator)
	if len(home) > 0 {
		return fmt.aprintf("%s/.diri-odin/pipes", strings.trim_right(home, "\\/"), allocator = allocator)
	}
	return fmt.aprintf("%s/diri-odin-pipes", strings.trim_right(cua_tmp_dir(context.temp_allocator), "\\/"), allocator = allocator)
}

pipe_file_path :: proc(safe_name: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s.jsonl", pipe_root_dir(context.temp_allocator), safe_name, allocator = allocator)
}

pipe_row_clone :: proc(src: Pipe_Row, allocator := context.allocator) -> Pipe_Row {
	dst := make(Pipe_Row, len(src), allocator)
	for k, v in src {
		dst[strings.clone(k, allocator)] = strings.clone(v, allocator)
	}
	return dst
}

pipe_row_destroy :: proc(row: ^Pipe_Row) {
	if row == nil do return
	for k, v in row^ {
		delete(k)
		delete(v)
	}
	delete(row^)
	row^ = nil
}

pipe_rows_destroy :: proc(rows: []Pipe_Row) {
	for &r in rows {
		pipe_row_destroy(&r)
	}
	delete(rows)
}

pipe_meta_list_destroy :: proc(list: []Pipe_Meta) {
	for m in list {
		delete(m.name)
		delete(m.ref)
		for c in m.columns do delete(c)
		delete(m.columns)
	}
	delete(list)
}

@(private = "file")
pipe_dataset_destroy :: proc(ds: ^Pipe_Dataset) {
	if ds == nil do return
	delete(ds.rows)
	delete(ds.columns)
	delete(ds.col_intern)
	mem.dynamic_arena_destroy(&ds.arena)
	delete(ds.name)
	delete(ds.path)
	free(ds)
}

// Clears the in-process dataset cache without touching files on disk.
// Useful for tests verifying full persistence round-trips across reloads.
pipe_reset_cache :: proc() {
	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)
	for _, ds in g_pipe_cache {
		pipe_dataset_destroy(ds)
	}
	delete(g_pipe_cache)
	g_pipe_cache = nil
}

@(private = "file")
pipe_mkdir_private :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if cua_is_symlink(dir) do return false
	when ODIN_OS == .Windows {
		_ = os.make_directory_all(dir)
		return cua_is_dir(dir)
	} else {
		cur := strings.builder_make(context.temp_allocator)
		parts := strings.split(dir, "/", context.temp_allocator)
		if len(dir) > 0 && dir[0] == '/' do strings.write_byte(&cur, '/')
		for p in parts {
			if len(p) == 0 do continue
			if strings.builder_len(cur) > 1 || (strings.builder_len(cur) == 1 && strings.to_string(cur)[0] != '/') {
				strings.write_byte(&cur, '/')
			}
			strings.write_string(&cur, p)
			cua_mkdir_owner_component(strings.to_string(cur))
		}
		cua_chmod_owner_dir(dir)
		return cua_is_dir(dir)
	}
}

@(private = "file")
pipe_intern_col_unlocked :: proc(ds: ^Pipe_Dataset, col: string) -> string {
	if interned, ok := ds.col_intern[col]; ok do return interned
	al := mem.dynamic_arena_allocator(&ds.arena)
	owned := strings.clone(col, al)
	ds.col_intern[owned] = owned
	append(&ds.columns, owned)
	return owned
}

@(private = "file")
pipe_clone_row_into_dataset_unlocked :: proc(ds: ^Pipe_Dataset, src: Pipe_Row) -> Pipe_Row {
	al := mem.dynamic_arena_allocator(&ds.arena)
	dst := make(Pipe_Row, len(src), al)
	for k, v in src {
		ik := pipe_intern_col_unlocked(ds, k)
		dst[ik] = strings.clone(v, al)
	}
	return dst
}

@(private = "file")
pipe_json_value_to_string :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	switch val in v {
	case json.String:
		return strings.clone(val, allocator)
	case json.Integer:
		return fmt.aprintf("%d", val, allocator = allocator)
	case json.Float:
		iv := i64(val)
		if f64(iv) == val {
			return fmt.aprintf("%d", iv, allocator = allocator)
		}
		return fmt.aprintf("%g", val, allocator = allocator)
	case json.Boolean:
		return strings.clone(val ? "true" : "false", allocator)
	case json.Null:
		return strings.clone("", allocator)
	case json.Array, json.Object:
		raw, merr := json.marshal(v, allocator = allocator)
		if merr == nil do return string(raw)
		return strings.clone("", allocator)
	}
	return strings.clone("", allocator)
}

pipe_row_from_json :: proc(obj: json.Object, allocator := context.temp_allocator) -> Pipe_Row {
	row := make(Pipe_Row, len(obj), allocator)
	for k, v in obj {
		row[strings.clone(k, allocator)] = pipe_json_value_to_string(v, allocator)
	}
	return row
}

// Fast JSON string unescaper for JSONL lines (avoids allocating a full json.Value AST per row).
@(private = "file")
pipe_scan_json_string :: proc(s: string, pos: ^int, allocator := context.allocator) -> (out: string, ok: bool) {
	i := pos^
	if i >= len(s) || s[i] != '"' do return "", false
	i += 1
	start := i
	has_escape := false
	for i < len(s) {
		b := s[i]
		if b == '"' {
			pos^ = i + 1
			if !has_escape {
				return strings.clone(s[start:i], allocator), true
			}
			break
		}
		if b == '\\' {
			has_escape = true
			i += 2
			continue
		}
		i += 1
	}
	if !has_escape {
		return "", false // unterminated string
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	j := start
	for j < len(s) {
		b := s[j]
		if b == '"' {
			pos^ = j + 1
			return strings.to_string(sb), true
		}
		if b == '\\' {
			j += 1
			if j >= len(s) {
				strings.builder_destroy(&sb)
				return "", false
			}
			esc := s[j]
			switch esc {
			case '"', '\\', '/': strings.write_byte(&sb, esc)
			case 'b':            strings.write_byte(&sb, '\b')
			case 'f':            strings.write_byte(&sb, '\f')
			case 'n':            strings.write_byte(&sb, '\n')
			case 'r':            strings.write_byte(&sb, '\r')
			case 't':            strings.write_byte(&sb, '\t')
			case 'u':
				if j + 4 >= len(s) {
					strings.builder_destroy(&sb)
					return "", false
				}
				cp, cp_ok := strconv.parse_u64_of_base(s[j + 1:j + 5], 16)
				if !cp_ok {
					strings.builder_destroy(&sb)
					return "", false
				}
				j += 4
				buf, n := utf8.encode_rune(rune(cp))
				strings.write_bytes(&sb, buf[:n])
			case:
				strings.write_byte(&sb, esc)
			}
			j += 1
			continue
		}
		strings.write_byte(&sb, b)
		j += 1
	}
	strings.builder_destroy(&sb)
	return "", false
}

@(private = "file")
pipe_skip_ws :: proc(s: string, pos: ^int) {
	for pos^ < len(s) {
		c := s[pos^]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			pos^ += 1
		} else {
			break
		}
	}
}

// Fast-path JSONL flat object parser; falls back to `json.parse` for nested arrays/objects.
@(private = "file")
pipe_parse_jsonl_line :: proc(line: string, ds: ^Pipe_Dataset) -> (row: Pipe_Row, ok: bool) {
	s := strings.trim_space(line)
	if len(s) < 2 || s[0] != '{' do return nil, false

	al := mem.dynamic_arena_allocator(&ds.arena)
	pos := 1
	pipe_skip_ws(s, &pos)
	row = make(Pipe_Row, max(4, len(ds.columns)), al)
	if pos < len(s) && s[pos] == '}' {
		return row, true
	}

	fallback := false
	for pos < len(s) {
		pipe_skip_ws(s, &pos)
		k, kok := pipe_scan_json_string(s, &pos, context.temp_allocator)
		if !kok {
			fallback = true
			break
		}
		pipe_skip_ws(s, &pos)
		if pos >= len(s) || s[pos] != ':' {
			fallback = true
			break
		}
		pos += 1
		pipe_skip_ws(s, &pos)
		if pos >= len(s) {
			fallback = true
			break
		}
		v: string
		if s[pos] == '"' {
			vok: bool
			v, vok = pipe_scan_json_string(s, &pos, al)
			if !vok {
				fallback = true
				break
			}
		} else if s[pos] == '{' || s[pos] == '[' {
			fallback = true
			break
		} else {
			vstart := pos
			for pos < len(s) && s[pos] != ',' && s[pos] != '}' && s[pos] != ' ' && s[pos] != '\t' && s[pos] != '\r' {
				pos += 1
			}
			raw_tok := s[vstart:pos]
			if raw_tok == "null" {
				v = ""
			} else {
				v = strings.clone(raw_tok, al)
			}
		}
		ik := pipe_intern_col_unlocked(ds, k)
		row[ik] = v
		pipe_skip_ws(s, &pos)
		if pos < len(s) && s[pos] == ',' {
			pos += 1
			continue
		}
		if pos < len(s) && s[pos] == '}' {
			return row, true
		}
		fallback = true
		break
	}

	if fallback {
		jv, jerr := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
		if jerr != .None do return nil, false
		jobj, is_obj := jv.(json.Object)
		if !is_obj do return nil, false
		row = make(Pipe_Row, len(jobj), al)
		for k, val in jobj {
			ik := pipe_intern_col_unlocked(ds, k)
			row[ik] = pipe_json_value_to_string(val, al)
		}
		return row, true
	}
	return nil, false
}

// Fast chunked JSON string writer (copies clean ASCII spans in one slice write instead of byte-by-byte).
@(private = "file")
pipe_write_json_string_fast :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	start := 0
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b >= 0x20 && b != '"' && b != '\\' do continue
		if i > start do strings.write_string(sb, s[start:i])
		switch b {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:      fmt.sbprintf(sb, "\\u%04x", b)
		}
		start = i + 1
	}
	if start < len(s) do strings.write_string(sb, s[start:])
	strings.write_byte(sb, '"')
}

@(private = "file")
pipe_write_row_json :: proc(sb: ^strings.Builder, row: Pipe_Row, col_order: []string) {
	strings.write_byte(sb, '{')
	written := 0
	for col in col_order {
		v, ok := row[col]
		if !ok do continue
		if written > 0 do strings.write_byte(sb, ',')
		pipe_write_json_string_fast(sb, col)
		strings.write_byte(sb, ':')
		pipe_write_json_string_fast(sb, v)
		written += 1
	}
	if written < len(row) {
		for k, v in row {
			seen := false
			for col in col_order {
				if col == k {
					seen = true
					break
				}
			}
			if seen do continue
			if written > 0 do strings.write_byte(sb, ',')
			pipe_write_json_string_fast(sb, k)
			strings.write_byte(sb, ':')
			pipe_write_json_string_fast(sb, v)
			written += 1
		}
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
pipe_persist_unlocked :: proc(ds: ^Pipe_Dataset) -> string {
	if cua_is_symlink(ds.path) do return "refusing to write symlinked pipe file"
	parent := filepath.dir(ds.path)
	if !pipe_mkdir_private(parent) do return "could not create pipe directory"

	// Pre-format `"<col>":` prefixes once for all rows (massive speedup on 10k+ datasets).
	col_prefixes := make([]string, len(ds.columns), context.temp_allocator)
	for col, ci in ds.columns {
		psb := strings.builder_make(0, len(col) + 4, context.temp_allocator)
		pipe_write_json_string_fast(&psb, col)
		strings.write_byte(&psb, ':')
		col_prefixes[ci] = strings.to_string(psb)
	}

	est_cap := max(256, len(ds.rows) * 112)
	sb := strings.builder_make(0, est_cap, context.temp_allocator)
	for row in ds.rows {
		strings.write_byte(&sb, '{')
		written := 0
		for col, ci in ds.columns {
			v, ok := row[col]
			if !ok do continue
			if written > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, col_prefixes[ci])
			pipe_write_json_string_fast(&sb, v)
			written += 1
		}
		strings.write_string(&sb, "}\n")
	}

	g_pipe_tmp_seq += 1
	tmp := fmt.tprintf("%s/.%s.jsonl.tmp.%d.%d", parent, ds.name, os.get_pid(), g_pipe_tmp_seq)
	if !cua_write_private_file(tmp, sb.buf[:]) {
		return "could not write pipe temp file"
	}
	cua_chmod_owner_file(tmp)
	if !cua_rename_atomic(tmp, ds.path) {
		cua_unlink_file(tmp)
		return "could not atomically commit pipe file"
	}
	if fi, serr := os.stat(ds.path, context.temp_allocator); serr == nil {
		ds.disk_size = fi.size
		ds.disk_mtime = fi.modification_time._nsec
	} else {
		ds.disk_size = i64(len(sb.buf))
		ds.disk_mtime = 0
	}
	return ""
}

@(private = "file")
pipe_get_or_load_unlocked :: proc(safe_name: string) -> (ds: ^Pipe_Dataset, err: string) {
	path := pipe_file_path(safe_name, context.temp_allocator)
	fi, serr := os.stat(path, context.temp_allocator)
	file_exists := serr == nil

	if cached, found := g_pipe_cache[path]; found {
		if file_exists {
			if cached.disk_size == fi.size && cached.disk_mtime == fi.modification_time._nsec {
				return cached, ""
			}
		} else if cached.disk_size == 0 && len(cached.rows) == 0 {
			return cached, ""
		}
		// File changed externally or was deleted on disk — drop stale cache entry.
		old_key := cached.path
		delete_key(&g_pipe_cache, old_key)
		pipe_dataset_destroy(cached)
	}

	ds = new(Pipe_Dataset)
	ds.name = strings.clone(safe_name)
	ds.path = strings.clone(path)
	mem.dynamic_arena_init(&ds.arena, context.allocator, context.allocator, 256 * 1024)
	ds.rows = make([dynamic]Pipe_Row, 0, 32)
	ds.columns = make([dynamic]string, 0, 8)
	ds.col_intern = make(map[string]string, 8)

	if file_exists {
		if cua_is_symlink(path) {
			pipe_dataset_destroy(ds)
			return nil, "refusing to read symlinked pipe file"
		}
		bytes, rerr := os.read_entire_file(path, context.temp_allocator)
		if rerr != nil {
			pipe_dataset_destroy(ds)
			return nil, "could not read pipe file"
		}
		ds.disk_size = fi.size
		ds.disk_mtime = fi.modification_time._nsec
		text := string(bytes)
		line_start := 0
		for i := 0; i <= len(text); i += 1 {
			if i == len(text) || text[i] == '\n' {
				if i > line_start {
					line := text[line_start:i]
					if row, rok := pipe_parse_jsonl_line(line, ds); rok {
						append(&ds.rows, row)
					}
				}
				line_start = i + 1
			}
		}
	}

	if g_pipe_cache == nil {
		g_pipe_cache = make(map[string]^Pipe_Dataset, 16)
	}
	g_pipe_cache[ds.path] = ds
	return ds, ""
}

// Appends rows into `@pipe:<name>`, optionally deduplicating on `dedupe_by` key column.
pipe_append :: proc(
	raw_name: string,
	rows: []Pipe_Row,
	dedupe_by := "",
) -> (added: int, total: int, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return 0, 0, "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	ds, lerr := pipe_get_or_load_unlocked(safe)
	if len(lerr) > 0 do return 0, 0, lerr

	seen: map[string]bool
	if len(dedupe_by) > 0 {
		seen = make(map[string]bool, len(ds.rows) + len(rows), context.temp_allocator)
		for existing in ds.rows {
			if kv, has_k := existing[dedupe_by]; has_k {
				tk := strings.trim_space(kv)
				if len(tk) > 0 do seen[tk] = true
			}
		}
	}

	if len(rows) > 0 {
		reserve(&ds.rows, len(ds.rows) + len(rows))
	}
	for r in rows {
		if len(dedupe_by) > 0 {
			if kv, has_k := r[dedupe_by]; has_k {
				tk := strings.trim_space(kv)
				if len(tk) > 0 {
					if tk in seen do continue
					seen[tk] = true
				}
			}
		}
		cloned := pipe_clone_row_into_dataset_unlocked(ds, r)
		append(&ds.rows, cloned)
		added += 1
	}

	if added > 0 || ds.disk_size == 0 {
		perr := pipe_persist_unlocked(ds)
		if len(perr) > 0 do return added, len(ds.rows), perr
	}
	return added, len(ds.rows), ""
}

// Replaces all rows in `@pipe:<name>` atomically (used by `pipe` filter/transform into a destination).
pipe_replace :: proc(
	raw_name: string,
	rows: []Pipe_Row,
	dedupe_by := "",
) -> (written: int, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return 0, "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	ds, lerr := pipe_get_or_load_unlocked(safe)
	if len(lerr) > 0 do return 0, lerr

	// Clear existing rows & columns before writing new ones.
	clear(&ds.rows)
	clear(&ds.columns)
	clear(&ds.col_intern)
	mem.dynamic_arena_free_all(&ds.arena)

	seen: map[string]bool
	if len(dedupe_by) > 0 {
		seen = make(map[string]bool, len(rows), context.temp_allocator)
	}
	reserve(&ds.rows, len(rows))
	for r in rows {
		if len(dedupe_by) > 0 {
			if kv, has_k := r[dedupe_by]; has_k {
				tk := strings.trim_space(kv)
				if len(tk) > 0 {
					if tk in seen do continue
					seen[tk] = true
				}
			}
		}
		cloned := pipe_clone_row_into_dataset_unlocked(ds, r)
		append(&ds.rows, cloned)
		written += 1
	}

	perr := pipe_persist_unlocked(ds)
	if len(perr) > 0 do return written, perr
	return written, ""
}

@(private = "file")
pipe_merge_row_into_unlocked :: proc(ds: ^Pipe_Dataset, dst: ^Pipe_Row, src: Pipe_Row) {
	al := mem.dynamic_arena_allocator(&ds.arena)
	for k, v in src {
		ik := pipe_intern_col_unlocked(ds, k)
		dst^[ik] = strings.clone(v, al)
	}
}

// Merges `row` into an existing row matched by `merge_key`, or inserts if no match exists.
pipe_upsert :: proc(
	raw_name: string,
	row: Pipe_Row,
	merge_key: string,
) -> (updated: bool, total: int, err: string) {
	one := [1]Pipe_Row{row}
	upd, _, tot, uerr := pipe_upsert_batch(raw_name, one[:], merge_key)
	return upd > 0, tot, uerr
}

// Batch O(N) upsert by `merge_key` with one atomic JSONL write.
pipe_upsert_batch :: proc(
	raw_name: string,
	rows: []Pipe_Row,
	merge_key: string,
) -> (updated_cnt: int, inserted_cnt: int, total: int, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return 0, 0, 0, "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	ds, lerr := pipe_get_or_load_unlocked(safe)
	if len(lerr) > 0 do return 0, 0, 0, lerr

	idx_map: map[string]int
	if len(merge_key) > 0 {
		idx_map = make(map[string]int, len(ds.rows) + len(rows), context.temp_allocator)
		for existing, i in ds.rows {
			if kv, has_k := existing[merge_key]; has_k {
				tk := strings.trim_space(kv)
				if len(tk) > 0 {
					idx_map[tk] = i
				}
			}
		}
	}

	for r in rows {
		matched_idx := -1
		tk := ""
		if len(merge_key) > 0 {
			if kv, has_k := r[merge_key]; has_k {
				tk = strings.trim_space(kv)
				if len(tk) > 0 {
					if idx, found := idx_map[tk]; found {
						matched_idx = idx
					}
				}
			}
		}
		if matched_idx >= 0 {
			pipe_merge_row_into_unlocked(ds, &ds.rows[matched_idx], r)
			updated_cnt += 1
		} else {
			cloned := pipe_clone_row_into_dataset_unlocked(ds, r)
			new_idx := len(ds.rows)
			append(&ds.rows, cloned)
			if len(merge_key) > 0 && len(tk) > 0 {
				idx_map[tk] = new_idx
			}
			inserted_cnt += 1
		}
	}

	if updated_cnt > 0 || inserted_cnt > 0 || ds.disk_size == 0 {
		perr := pipe_persist_unlocked(ds)
		if len(perr) > 0 do return updated_cnt, inserted_cnt, len(ds.rows), perr
	}
	return updated_cnt, inserted_cnt, len(ds.rows), ""
}

@(private = "file")
pipe_str_contains_ci :: proc(haystack, needle_lower: string) -> bool {
	if len(needle_lower) == 0 do return true
	if len(haystack) < len(needle_lower) do return false
	// Fast ASCII case-insensitive substring search (zero allocations in hot 10k-row loop!).
	nl := len(needle_lower)
	limit := len(haystack) - nl
	for i := 0; i <= limit; i += 1 {
		matched := true
		for j := 0; j < nl; j += 1 {
			c := haystack[i + j]
			if c >= 'A' && c <= 'Z' do c += 32
			if c != needle_lower[j] {
				matched = false
				break
			}
		}
		if matched do return true
	}
	return false
}

@(private = "file")
pipe_row_matches_filter :: proc(row: Pipe_Row, field, contains_lower, not_contains_lower: string) -> bool {
	if len(field) > 0 {
		val := row[field] or_else ""
		if len(contains_lower) > 0 && !pipe_str_contains_ci(val, contains_lower) do return false
		if len(not_contains_lower) > 0 && pipe_str_contains_ci(val, not_contains_lower) do return false
		return true
	}
	if len(contains_lower) > 0 {
		hit := false
		for _, v in row {
			if pipe_str_contains_ci(v, contains_lower) {
				hit = true
				break
			}
		}
		if !hit do return false
	}
	if len(not_contains_lower) > 0 {
		for _, v in row {
			if pipe_str_contains_ci(v, not_contains_lower) do return false
		}
	}
	return true
}

// Queries rows with optional filtering, numeric/lexicographic sorting, and pagination.
pipe_query :: proc(
	raw_name: string,
	filter_field := "",
	filter_contains := "",
	filter_not_contains := "",
	sort_by := "",
	desc := false,
	offset := 0,
	limit := 0,
	allocator := context.allocator,
) -> (rows: []Pipe_Row, total_matched: int, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return nil, 0, "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	ds, lerr := pipe_get_or_load_unlocked(safe)
	if len(lerr) > 0 do return nil, 0, lerr

	has_filter := len(filter_contains) > 0 || len(filter_not_contains) > 0
	fc_low := len(filter_contains) > 0 ? strings.to_lower(filter_contains, context.temp_allocator) : ""
	fnc_low := len(filter_not_contains) > 0 ? strings.to_lower(filter_not_contains, context.temp_allocator) : ""

	matched := make([dynamic]int, 0, len(ds.rows), context.temp_allocator)
	if !has_filter {
		for i in 0 ..< len(ds.rows) do append(&matched, i)
	} else {
		for r, i in ds.rows {
			if pipe_row_matches_filter(r, filter_field, fc_low, fnc_low) {
				append(&matched, i)
			}
		}
	}

	total_matched = len(matched)
	if total_matched == 0 do return nil, 0, ""

	if len(sort_by) > 0 && len(matched) > 1 {
		Sort_Item :: struct {
			idx:     int,
			val:     string,
			num:     f64,
			is_num:  bool,
		}
		items := make([]Sort_Item, len(matched), context.temp_allocator)
		for row_idx, i in matched {
			v := ds.rows[row_idx][sort_by] or_else ""
			tv := strings.trim_space(v)
			n, nok := strconv.parse_f64(tv)
			items[i] = Sort_Item{idx = row_idx, val = v, num = n, is_num = nok}
		}
		if desc {
			slice.sort_by(items, proc(a, b: Sort_Item) -> bool {
				if a.is_num && b.is_num {
					if a.num != b.num do return a.num > b.num
				}
				return a.val > b.val
			})
		} else {
			slice.sort_by(items, proc(a, b: Sort_Item) -> bool {
				if a.is_num && b.is_num {
					if a.num != b.num do return a.num < b.num
				}
				return a.val < b.val
			})
		}
		for it, i in items do matched[i] = it.idx
	}

	start := max(0, offset)
	if start >= total_matched do return nil, total_matched, ""
	end := total_matched
	if limit > 0 {
		end = min(total_matched, start + limit)
	}

	out := make([]Pipe_Row, end - start, allocator)
	for i in start ..< end {
		out[i - start] = pipe_row_clone(ds.rows[matched[i]], allocator)
	}
	return out, total_matched, ""
}

// Returns a tiny ~120-byte JSON summary `{pipe, rows, columns, sample}` so the LLM
// never pays tens of thousands of tokens to inspect bulk datasets.
pipe_summary :: proc(
	raw_name: string,
	sample_n := 3,
	allocator := context.allocator,
) -> (summary_json: string, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return "", "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	ds, lerr := pipe_get_or_load_unlocked(safe)
	if len(lerr) > 0 do return "", lerr

	sb := strings.builder_make(0, 256, allocator)
	strings.write_string(&sb, `{"pipe":`)
	write_json_string(&sb, pipe_format_ref(safe, context.temp_allocator))
	fmt.sbprintf(&sb, `,"rows":%d,"columns":[`, len(ds.rows))
	for c, ci in ds.columns {
		if ci > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, c)
	}
	strings.write_string(&sb, `],"sample":[`)
	n_samp := min(max(0, sample_n), len(ds.rows))
	for i in 0 ..< n_samp {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_byte(&sb, '{')
		w := 0
		for col in ds.columns {
			v, has_v := ds.rows[i][col]
			if !has_v do continue
			if w > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, col)
			strings.write_byte(&sb, ':')
			if len(v) > PIPE_SAMPLE_CELL_CAP {
				write_json_string(&sb, fmt.tprintf("%s...", utf8_truncate_bytes(v, PIPE_SAMPLE_CELL_CAP)))
			} else {
				write_json_string(&sb, v)
			}
			w += 1
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb), ""
}

// Lists all persisted datasets under the pipe directory.
pipe_list :: proc(allocator := context.allocator) -> []Pipe_Meta {
	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	dir := pipe_root_dir(context.temp_allocator)
	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	if rerr != nil do return nil

	out := make([dynamic]Pipe_Meta, 0, len(entries), allocator)
	for fi in entries {
		if fi.type == .Directory do continue
		if !strings.has_suffix(fi.name, ".jsonl") do continue
		stem := fi.name[:len(fi.name) - len(".jsonl")]
		safe, ok := pipe_normalize_name(stem, context.temp_allocator)
		if !ok do continue
		ds, lerr := pipe_get_or_load_unlocked(safe)
		if len(lerr) > 0 do continue
		cols := make([]string, len(ds.columns), allocator)
		for c, ci in ds.columns do cols[ci] = strings.clone(c, allocator)
		append(&out, Pipe_Meta{
			name    = strings.clone(safe, allocator),
			ref     = pipe_format_ref(safe, allocator),
			rows    = len(ds.rows),
			columns = cols,
			bytes   = ds.disk_size,
		})
	}
	slice.sort_by(out[:], proc(a, b: Pipe_Meta) -> bool {
		return a.name < b.name
	})
	return out[:]
}

// Deletes a pipe dataset from memory and disk.
pipe_clear :: proc(raw_name: string) -> (existed: bool, err: string) {
	safe, ok := pipe_normalize_name(raw_name, context.temp_allocator)
	if !ok do return false, "invalid pipe name (must match [a-zA-Z0-9_-]{1,64})"

	sync.mutex_lock(&g_pipe_mu)
	defer sync.mutex_unlock(&g_pipe_mu)

	path := pipe_file_path(safe, context.temp_allocator)
	if cached, found := g_pipe_cache[path]; found {
		existed = true
		old_k := cached.path
		delete_key(&g_pipe_cache, old_k)
		pipe_dataset_destroy(cached)
	}
	if cua_lstat_exists(path) {
		existed = true
		cua_unlink_file(path)
	}
	return existed, ""
}

// Renders a lightweight template string like `"Hi {name}! Loved {bio}"` using `row`.
// Supports `{{` / `}}` literal braces.
pipe_format_template :: proc(tpl: string, row: Pipe_Row, allocator := context.allocator) -> string {
	if strings.index_byte(tpl, '{') < 0 && strings.index_byte(tpl, '}') < 0 {
		return strings.clone(tpl, allocator)
	}
	sb := strings.builder_make(0, len(tpl) + 32, allocator)
	i := 0
	for i < len(tpl) {
		if tpl[i] == '{' {
			if i + 1 < len(tpl) && tpl[i + 1] == '{' {
				strings.write_byte(&sb, '{')
				i += 2
				continue
			}
			close := strings.index_byte(tpl[i + 1:], '}')
			if close >= 0 {
				key := strings.trim_space(tpl[i + 1 : i + 1 + close])
				if val, ok := row[key]; ok {
					strings.write_string(&sb, val)
				}
				i = i + 1 + close + 1
				continue
			}
		} else if tpl[i] == '}' && i + 1 < len(tpl) && tpl[i + 1] == '}' {
			strings.write_byte(&sb, '}')
			i += 2
			continue
		}
		strings.write_byte(&sb, tpl[i])
		i += 1
	}
	return strings.to_string(sb)
}

// Declarative column renaming and template formatting right inside Odin:
// copies `row` and applies every `target_col -> template` entry in `field_map`.
pipe_transform_map :: proc(
	row: Pipe_Row,
	field_map: map[string]string,
	allocator := context.allocator,
) -> Pipe_Row {
	out := pipe_row_clone(row, allocator)
	for dst_col, tpl in field_map {
		val := pipe_format_template(tpl, row, allocator)
		if old_v, exists := out[dst_col]; exists {
			delete(old_v, allocator)
			for mk in out {
				if mk == dst_col {
					out[mk] = val
					break
				}
			}
		} else {
			out[strings.clone(dst_col, allocator)] = val
		}
	}
	return out
}

// Formats a `pipe_op` JSON execution (`{"op":"pipe", "action":"list"|"peek"|"write"|"filter"|"clear", ...}`)
// for `cua_act` so agents can inspect, filter, transform, or clear pipes in <1ms.
pipe_exec_act_op :: proc(aobj: json.Object, allocator := context.temp_allocator) -> (result_json: string, err_msg: string) {
	act := strings.to_lower(strings.trim_space(jstr(aobj, "action", "peek")), context.temp_allocator)
	pipe_ref := strings.trim_space(jstr(aobj, "pipe", jstr(aobj, "from", jstr(aobj, "name"))))

	switch act {
	case "list":
		metas := pipe_list(context.temp_allocator)
		sb := strings.builder_make(0, 256, allocator)
		strings.write_string(&sb, `{"action":"list","pipes":[`)
		for m, i in metas {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"pipe":`)
			write_json_string(&sb, m.ref)
			strings.write_string(&sb, `,"name":`)
			write_json_string(&sb, m.name)
			fmt.sbprintf(&sb, `,"rows":%d,"bytes":%d,"columns":[`, m.rows, m.bytes)
			for c, ci in m.columns {
				if ci > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, c)
			}
			strings.write_string(&sb, `]}`)
		}
		fmt.sbprintf(&sb, `],"count":%d}}`, len(metas))
		return strings.to_string(sb), ""

	case "clear", "delete":
		if len(pipe_ref) == 0 do return "", "pipe clear requires pipe"
		existed, cerr := pipe_clear(pipe_ref)
		if len(cerr) > 0 do return "", cerr
		safe, _ := pipe_normalize_name(pipe_ref, context.temp_allocator)
		return fmt.aprintf(`{{"action":"clear","pipe":"@pipe:%s","cleared":true,"existed":%s}}`,
			safe, existed ? "true" : "false", allocator = allocator), ""

	case "write", "append", "upsert":
		dst_ref := len(pipe_ref) > 0 ? pipe_ref : strings.trim_space(jstr(aobj, "into"))
		if len(dst_ref) == 0 do return "", "pipe write requires pipe or into"
		rows := make([dynamic]Pipe_Row, 0, 8, context.temp_allocator)
		if rv, has_r := aobj["rows"]; has_r {
			rarr, ok_a := rv.(json.Array)
			if !ok_a do return "", "pipe write: rows must be an array of objects"
			for item in rarr {
				if obj, is_o := item.(json.Object); is_o {
					append(&rows, pipe_row_from_json(obj, context.temp_allocator))
				}
			}
		} else if rv1, has_r1 := aobj["row"]; has_r1 {
			if obj, is_o := rv1.(json.Object); is_o {
				append(&rows, pipe_row_from_json(obj, context.temp_allocator))
			} else {
				return "", "pipe write: row must be an object"
			}
		} else {
			return "", "pipe write requires rows array or row object"
		}
		merge_key := strings.trim_space(jstr(aobj, "merge_key"))
		dedupe_by := strings.trim_space(jstr(aobj, "dedupe_by"))
		if len(merge_key) > 0 || act == "upsert" {
			upd, ins, tot, uerr := pipe_upsert_batch(dst_ref, rows[:], merge_key)
			if len(uerr) > 0 do return "", uerr
			sum, _ := pipe_summary(dst_ref, 3, context.temp_allocator)
			return fmt.aprintf(`{{"action":"write","updated":%d,"inserted":%d,"total":%d,"summary":%s}}`,
				upd, ins, tot, sum, allocator = allocator), ""
		}
		added, tot, aerr := pipe_append(dst_ref, rows[:], dedupe_by)
		if len(aerr) > 0 do return "", aerr
		sum, _ := pipe_summary(dst_ref, 3, context.temp_allocator)
		return fmt.aprintf(`{{"action":"write","added":%d,"total":%d,"summary":%s}}`,
			added, tot, sum, allocator = allocator), ""

	case "peek", "summary", "filter", "transform", "query":
		if len(pipe_ref) == 0 do return "", "pipe op requires pipe"
		ff := jstr(aobj, "filter_field")
		fc := jstr(aobj, "filter_contains")
		fnc := jstr(aobj, "filter_not_contains")
		sb_col := jstr(aobj, "sort_by")
		desc := jbool(aobj, "desc", false)
		off := max(0, jint(aobj, "offset", 0))
		into_ref := strings.trim_space(jstr(aobj, "into"))
		def_lim := len(into_ref) > 0 ? 0 : (act == "summary" ? 3 : 5)
		lim := max(0, jint(aobj, "limit", def_lim))

		if act == "summary" && len(fc) == 0 && len(fnc) == 0 && len(into_ref) == 0 {
			sum, serr := pipe_summary(pipe_ref, lim > 0 ? lim : 3, allocator)
			if len(serr) > 0 do return "", serr
			return sum, ""
		}

		qrows, total_matched, qerr := pipe_query(pipe_ref, ff, fc, fnc, sb_col, desc, off, lim, context.temp_allocator)
		if len(qerr) > 0 do return "", qerr

		// Optional field mapping/templating via `pipe_map` or `map`.
		fmap: map[string]string
		if mv, has_m := aobj["pipe_map"]; has_m {
			if mo, ok_m := mv.(json.Object); ok_m {
				fmap = make(map[string]string, len(mo), context.temp_allocator)
				for k, v in mo {
					if s, ok_s := v.(json.String); ok_s do fmap[k] = s
				}
			}
		} else if mv2, has_m2 := aobj["map"]; has_m2 {
			if mo, ok_m := mv2.(json.Object); ok_m {
				fmap = make(map[string]string, len(mo), context.temp_allocator)
				for k, v in mo {
					if s, ok_s := v.(json.String); ok_s do fmap[k] = s
				}
			}
		}
		if len(fmap) > 0 && len(qrows) > 0 {
			mapped := make([]Pipe_Row, len(qrows), context.temp_allocator)
			for r, i in qrows {
				mapped[i] = pipe_transform_map(r, fmap, context.temp_allocator)
			}
			qrows = mapped
		}

		if len(into_ref) > 0 {
			dedupe_by := strings.trim_space(jstr(aobj, "dedupe_by"))
			append_mode := jbool(aobj, "append", false)
			written := 0
			if append_mode {
				added, _, aerr := pipe_append(into_ref, qrows, dedupe_by)
				if len(aerr) > 0 do return "", aerr
				written = added
			} else {
				w, rerr := pipe_replace(into_ref, qrows, dedupe_by)
				if len(rerr) > 0 do return "", rerr
				written = w
			}
			sum, _ := pipe_summary(into_ref, 3, context.temp_allocator)
			return fmt.aprintf(`{{"action":"filter","matched":%d,"written":%d,"summary":%s}}`,
				total_matched, written, sum, allocator = allocator), ""
		}

		safe, _ := pipe_normalize_name(pipe_ref, context.temp_allocator)
		sb := strings.builder_make(0, 256, allocator)
		strings.write_string(&sb, `{"action":`)
		write_json_string(&sb, act)
		strings.write_string(&sb, `,"pipe":`)
		write_json_string(&sb, pipe_format_ref(safe, context.temp_allocator))
		fmt.sbprintf(&sb, `,"total_matched":%d,"offset":%d,"returned":%d`, total_matched, off, len(qrows))
		if off + len(qrows) < total_matched {
			fmt.sbprintf(&sb, `,"next_offset":%d`, off + len(qrows))
		}
		strings.write_string(&sb, `,"rows":[`)
		for r, ri in qrows {
			if ri > 0 do strings.write_byte(&sb, ',')
			// Stable key order for peek output.
			keys := make([dynamic]string, 0, len(r), context.temp_allocator)
			for k in r do append(&keys, k)
			slice.sort(keys[:])
			pipe_write_row_json(&sb, r, keys[:])
		}
		strings.write_string(&sb, `]}`)
		return strings.to_string(sb), ""
	}
	return "", fmt.tprintf("unknown pipe action %q (expected list|peek|write|filter|clear)", act)
}
