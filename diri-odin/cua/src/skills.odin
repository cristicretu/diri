package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// APP SKILLS — LEARN ONCE, REPLAY WITH ZERO MODEL CALLS
//
// Ported from Diri's App Skills (`diri/crates/diri-engine/src/computer/skills*`)
// and wired natively into Odin's unified `diri-cua` engine:
//   - On-disk schema v1 compatible with old Diri (`~/.diri-odin/app-skills/<bundle-id>/`)
//   - Automatic import of any existing skills from `~/.diri*/app-skills`
//   - Learn mode records successful `cua_act` steps as durable `{role, name, nth}`
//     selectors (never ephemeral @refs, pids, or window_ids)
//   - `save` compiles, validates templates/params, replays with `example_args`
//     (`full`, `until_last` for destructive skills, or `none`), and versions
//   - `run` replays parameterized skills (single or `args_list` batch up to 50)
//     in the background with zero LLM calls in the loop, tracks app version drift
//     and consecutive failures, and emits a structured self-repair report on break
// ═════════════════════════════════════════════════════════════════════════════

SKILL_SCHEMA_VERSION :: 1
SKILL_BROKEN_AFTER   :: 3
SKILL_MAX_STEPS      :: 64
SKILL_MAX_ITEMS      :: 50
SKILL_PIPE_MAX_BATCH :: 200
SKILL_KEPT_VERSIONS  :: 5
SKILL_KEPT_APP_VERS  :: 10
SKILL_HISTORY_RUNS   :: 20
SKILL_RUNS_LOG_CAP   :: 256 * 1024
SKILL_MAX_REC_STEPS  :: 200
SKILL_FAIL_TREE_CAP  :: 6000
SKILL_RUN_BUDGET_MS  :: 600_000.0

Skill_Status :: enum u8 {
	Unverified,
	Verified,
	Broken,
}

skill_status_str :: proc(s: Skill_Status) -> string {
	switch s {
	case .Verified:   return "verified"
	case .Unverified: return "unverified"
	case .Broken:     return "broken"
	}
	return "unverified"
}

skill_status_parse :: proc(s: string) -> Skill_Status {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "verified": return .Verified
	case "broken":   return .Broken
	}
	return .Unverified
}

Skill_Param_Kind :: enum u8 {
	String,
	Number,
	Boolean,
}

skill_param_kind_str :: proc(k: Skill_Param_Kind) -> string {
	switch k {
	case .String:  return "string"
	case .Number:  return "number"
	case .Boolean: return "boolean"
	}
	return "string"
}

skill_param_kind_parse :: proc(s: string) -> (Skill_Param_Kind, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "string": return .String, true
	case "number":     return .Number, true
	case "boolean":    return .Boolean, true
	}
	return .String, false
}

Skill_App_Ref :: struct {
	bundle_id: string,
	name:      string,
}

Skill_Param :: struct {
	name:        string,
	kind:        Skill_Param_Kind,
	description: string,
}

Skill_Stats :: struct {
	runs:                 u64,
	failures:             u64,
	consecutive_failures: u32,
	has_last_ok:          bool,
	last_ok_at:           u64,
	has_last_run:         bool,
	last_run_at:          u64,
}

Skill_App_Meta :: struct {
	bundle_id:     string,
	name:          string,
	versions_seen: [dynamic]string,
}

Skill_Run_Record :: struct {
	at:              u64,
	skill:           string,
	version:         u32,
	outcome:         string, // "ok" | "failed" | "verify_ok" | "verify_failed"
	has_failed_step: bool,
	failed_step:     int,
	duration_ms:     u64,
}

// Stored skill record. `steps_json`, `preconditions_json`, and `postconditions_json`
// preserve the exact validated canonical JSON arrays (compatible with both Odin CUA
// ops and old Diri `run_steps` schemas).
Skill_Record :: struct {
	schema_version:      u32,
	name:                string,
	app:                 Skill_App_Ref,
	goal:                string,
	params:              [dynamic]Skill_Param,
	steps_json:          string, // JSON array string
	step_count:          int,
	has_pixel_steps:     bool,
	preconditions_json:  string, // JSON array string (or "")
	postconditions_json: string, // JSON array string (or "")
	recover_json:        string, // Optional JSON array of recovery steps run between failed batch items
	destructive:         bool,
	app_version:         string,
	status:              Skill_Status,
	version:             u32,
	saved_at:            u64,
	stats:               Skill_Stats,
}

Skill_Rec_Row :: struct {
	ref_key: string, // "12" or "e5"
	role:    string,
	label:   string,
}

Skill_Rec_Entry :: struct {
	step_json: string,
	warnings:  [dynamic]string,
	is_pixel:  bool,
	// Candidate parameter hints extracted from typed literals
	cand_field:   string,
	cand_literal: string,
}

Skill_Learning :: struct {
	active:       bool,
	app:          Skill_App_Ref,
	goal:         string,
	started:      time.Tick,
	home_title:   string,
	cur_title:    string,
	last_surface: string,
	rows:         [dynamic]Skill_Rec_Row,
	entries:      [dynamic]Skill_Rec_Entry,
	reads:        int,
	failed:       int,
	overflow:     bool,
}

Skill_Engine :: struct {
	root:         string,
	migrated:     bool,
	learning:     Skill_Learning,
	auto_log:     [dynamic]Skill_Auto_Step,
	passive_rows: [dynamic]Skill_Rec_Row,
	detected:     Skill_Detected_Draft,
}

// ── Lifecycle & Root Path ────────────────────────────────────────────────────

skills_default_root :: proc(allocator := context.allocator) -> string {
	if env := os.get_env("DIRI_CUA_SKILLS_DIR", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := cua_home_dir()
	if len(home) == 0 do return fmt.aprintf("%s/diri-odin-app-skills", cua_tmp_dir(), allocator = allocator)
	return fmt.aprintf("%s/.diri-odin/app-skills", home, allocator = allocator)
}

skills_init :: proc(eng: ^Skill_Engine, root := "") {
	eng^ = {}
	eng.root = len(root) > 0 ? strings.clone(root) : skills_default_root()
}

skills_destroy :: proc(eng: ^Skill_Engine) {
	if eng == nil do return
	skills_learning_clear(&eng.learning)
	skills_auto_destroy(eng)
	delete(eng.root)
	eng^ = {}
}

skills_learning_clear :: proc(l: ^Skill_Learning) {
	delete(l.app.bundle_id)
	delete(l.app.name)
	delete(l.goal)
	delete(l.home_title)
	delete(l.cur_title)
	delete(l.last_surface)
	for r in l.rows {
		delete(r.ref_key)
		delete(r.role)
		delete(r.label)
	}
	delete(l.rows)
	for &e in l.entries {
		delete(e.step_json)
		for w in e.warnings do delete(w)
		delete(e.warnings)
		delete(e.cand_field)
		delete(e.cand_literal)
	}
	delete(l.entries)
	l^ = {}
}

skills_now_ms :: proc() -> u64 {
	return u64(time.time_to_unix_nano(time.now()) / 1_000_000)
}

// ── Path & Identifier Validation (matches old Diri store.rs) ─────────────────

skills_valid_bundle_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 255 do return false
	if id[0] == '.' || strings.contains(id, "..") do return false
	for i := 0; i < len(id); i += 1 {
		c := id[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_'
		if !ok do return false
	}
	return true
}

skills_valid_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 do return false
	if name[0] < 'a' || name[0] > 'z' do return false
	for i := 1; i < len(name); i += 1 {
		c := name[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
		if !ok do return false
	}
	return true
}

skills_valid_param_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 40 do return false
	if name[0] < 'a' || name[0] > 'z' do return false
	for i := 1; i < len(name); i += 1 {
		c := name[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
		if !ok do return false
	}
	return true
}

@(private = "file")
skills_is_symlink :: proc(path: string) -> bool {
	return cua_is_symlink(path)
}

skills_mkdir_private :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if skills_is_symlink(dir) do return false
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
		return cua_is_dir(dir)
	}
}

skills_write_atomic :: proc(path: string, data: []u8) -> bool {
	if skills_is_symlink(path) do return false
	parent := filepath.dir(path)
	if !skills_mkdir_private(parent) do return false
	tmp := fmt.tprintf("%s.tmp-%d-%d", path, os.get_pid(), skills_now_ms())
	if !cua_write_private_file(tmp, data) do return false
	if !cua_rename_atomic(tmp, path) {
		cua_unlink_file(tmp)
		return false
	}
	return true
}

@(private = "file")
skills_copy_dir_if_missing :: proc(src_dir, dst_dir: string) {
	if skills_is_symlink(src_dir) || skills_is_symlink(dst_dir) do return
	if cua_lstat_exists(dst_dir) do return
	entries, err := os.read_all_directory_by_path(src_dir, context.temp_allocator)
	if err != nil do return
	if !skills_mkdir_private(dst_dir) do return
	for fi in entries {
		sp := fmt.tprintf("%s/%s", src_dir, fi.name)
		dp := fmt.tprintf("%s/%s", dst_dir, fi.name)
		if skills_is_symlink(sp) do continue
		if cua_lstat_is_dir(sp) {
			skills_copy_dir_if_missing(sp, dp)
		} else if cua_lstat_is_reg(sp) {
			if bytes, rerr := os.read_entire_file(sp, context.temp_allocator); rerr == nil {
				_ = skills_write_atomic(dp, bytes)
			}
		}
	}
}

// One-shot import of any App Skills already saved by old Diri (`~/.diri`, `~/.diri-v2`, `~/.diri-canary`).
skills_maybe_migrate_old_diri :: proc(eng: ^Skill_Engine) {
	if eng.migrated do return
	eng.migrated = true
	if len(os.get_env("DIRI_CUA_SKILLS_DIR", context.temp_allocator)) > 0 do return
	home := cua_home_dir()
	if len(home) == 0 do return
	sources := [3]string{
		fmt.tprintf("%s/.diri/app-skills", home),
		fmt.tprintf("%s/.diri-v2/app-skills", home),
		fmt.tprintf("%s/.diri-canary/app-skills", home),
	}
	for src in sources {
		if skills_is_symlink(src) do continue
		entries, err := os.read_all_directory_by_path(src, context.temp_allocator)
		if err != nil do continue
		for fi in entries {
			if !skills_valid_bundle_id(fi.name) do continue
			skills_copy_dir_if_missing(fmt.tprintf("%s/%s", src, fi.name), fmt.tprintf("%s/%s", eng.root, fi.name))
		}
	}
}

// ── On-Disk Store Operations ─────────────────────────────────────────────────

skills_app_dir :: proc(eng: ^Skill_Engine, bundle_id: string, allocator := context.temp_allocator) -> (string, bool) {
	if !skills_valid_bundle_id(bundle_id) do return "", false
	p := fmt.aprintf("%s/%s", eng.root, bundle_id, allocator = allocator)
	if skills_is_symlink(p) do return "", false
	return p, true
}

skills_dir_for_app :: proc(eng: ^Skill_Engine, bundle_id: string, allocator := context.temp_allocator) -> (string, bool) {
	ad, ok := skills_app_dir(eng, bundle_id, context.temp_allocator)
	if !ok do return "", false
	p := fmt.aprintf("%s/skills", ad, allocator = allocator)
	if skills_is_symlink(p) do return "", false
	return p, true
}

skills_file_path :: proc(eng: ^Skill_Engine, bundle_id, name: string, ver: u32 = 0, allocator := context.temp_allocator) -> (string, bool) {
	if !skills_valid_name(name) do return "", false
	sd, ok := skills_dir_for_app(eng, bundle_id, context.temp_allocator)
	if !ok do return "", false
	if ver > 0 {
		return fmt.aprintf("%s/%s.v%d.json", sd, name, ver, allocator = allocator), true
	}
	return fmt.aprintf("%s/%s.json", sd, name, allocator = allocator), true
}

skills_store_list_apps :: proc(eng: ^Skill_Engine, allocator := context.temp_allocator) -> [dynamic]string {
	skills_maybe_migrate_old_diri(eng)
	out := make([dynamic]string, 0, 8, allocator)
	if skills_is_symlink(eng.root) do return out
	entries, err := os.read_all_directory_by_path(eng.root, context.temp_allocator)
	if err != nil do return out
	for fi in entries {
		if !skills_valid_bundle_id(fi.name) do continue
		full := fmt.tprintf("%s/%s", eng.root, fi.name)
		if cua_lstat_is_dir(full) {
			append(&out, strings.clone(fi.name, allocator))
		}
	}
	slice.sort(out[:])
	return out
}

skills_store_list_names :: proc(eng: ^Skill_Engine, bundle_id: string, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, allocator)
	sd, ok := skills_dir_for_app(eng, bundle_id, context.temp_allocator)
	if !ok do return out
	entries, err := os.read_all_directory_by_path(sd, context.temp_allocator)
	if err != nil do return out
	for fi in entries {
		if !strings.has_suffix(fi.name, ".json") do continue
		stem := fi.name[:len(fi.name) - 5]
		if skills_valid_name(stem) {
			append(&out, strings.clone(stem, allocator))
		}
	}
	slice.sort(out[:])
	return out
}

skills_store_archived_versions :: proc(eng: ^Skill_Engine, bundle_id, name: string, allocator := context.temp_allocator) -> [dynamic]u32 {
	out := make([dynamic]u32, 0, 8, allocator)
	sd, ok := skills_dir_for_app(eng, bundle_id, context.temp_allocator)
	if !ok do return out
	entries, err := os.read_all_directory_by_path(sd, context.temp_allocator)
	if err != nil do return out
	prefix := fmt.tprintf("%s.v", name)
	for fi in entries {
		if !strings.has_prefix(fi.name, prefix) || !strings.has_suffix(fi.name, ".json") do continue
		num_s := fi.name[len(prefix):len(fi.name) - 5]
		if v, vok := strconv.parse_uint(num_s); vok && v > 0 {
			append(&out, u32(v))
		}
	}
	slice.sort(out[:])
	return out
}

skills_store_load_app_meta :: proc(eng: ^Skill_Engine, bundle_id: string, allocator := context.temp_allocator) -> (meta: Skill_App_Meta, ok: bool) {
	ad, aok := skills_app_dir(eng, bundle_id, context.temp_allocator)
	if !aok do return {}, false
	path := fmt.tprintf("%s/app.json", ad)
	bytes, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return {}, false
	val, perr := json.parse(bytes, allocator = context.temp_allocator)
	if perr != .None do return {}, false
	obj, is_obj := val.(json.Object)
	if !is_obj do return {}, false
	meta.bundle_id = strings.clone(jstr(obj, "bundle_id", bundle_id), allocator)
	meta.name = strings.clone(jstr(obj, "name"), allocator)
	meta.versions_seen = make([dynamic]string, 0, 4, allocator)
	if vv, has_v := obj["versions_seen"]; has_v {
		if arr, ok_a := vv.(json.Array); ok_a {
			for item in arr {
				if s, ok_s := item.(json.String); ok_s && len(s) > 0 {
					append(&meta.versions_seen, strings.clone(s, allocator))
				}
			}
		}
	}
	return meta, true
}

skills_store_note_app :: proc(eng: ^Skill_Engine, app: Skill_App_Ref, version: string) {
	ad, aok := skills_app_dir(eng, app.bundle_id, context.temp_allocator)
	if !aok do return
	if !skills_mkdir_private(ad) do return
	meta, exists := skills_store_load_app_meta(eng, app.bundle_id, context.temp_allocator)
	if !exists {
		meta.bundle_id = app.bundle_id
		meta.versions_seen = make([dynamic]string, 0, 4, context.temp_allocator)
	}
	if len(app.name) > 0 do meta.name = app.name
	if len(version) > 0 {
		seen := false
		for v in meta.versions_seen do if v == version { seen = true; break }
		if !seen {
			append(&meta.versions_seen, version)
			if len(meta.versions_seen) > SKILL_KEPT_APP_VERS {
				excess := len(meta.versions_seen) - SKILL_KEPT_APP_VERS
				copy(meta.versions_seen[:], meta.versions_seen[excess:])
				resize(&meta.versions_seen, SKILL_KEPT_APP_VERS)
			}
		}
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\n  \"bundle_id\": ")
	write_json_string(&sb, meta.bundle_id)
	strings.write_string(&sb, ",\n  \"name\": ")
	write_json_string(&sb, meta.name)
	strings.write_string(&sb, ",\n  \"versions_seen\": [")
	for v, i in meta.versions_seen {
		if i > 0 do strings.write_string(&sb, ", ")
		write_json_string(&sb, v)
	}
	strings.write_string(&sb, "]\n}\n")
	_ = skills_write_atomic(fmt.tprintf("%s/app.json", ad), transmute([]u8)strings.to_string(sb))
}

@(private = "file")
skills_marshal_value :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	b, err := json.marshal(v, allocator = allocator)
	if err != nil do return "[]"
	return string(b)
}

skills_parse_skill_obj :: proc(obj: json.Object, allocator := context.temp_allocator) -> (sk: Skill_Record, ok: bool) {
	sk.schema_version = u32(max(1, jint(obj, "schema_version", SKILL_SCHEMA_VERSION)))
	sk.name = strings.clone(jstr(obj, "name"), allocator)
	sk.goal = strings.clone(jstr(obj, "goal"), allocator)
	if av, has_a := obj["app"]; has_a {
		if aobj, ok_a := av.(json.Object); ok_a {
			sk.app.bundle_id = strings.clone(jstr(aobj, "bundle_id"), allocator)
			sk.app.name = strings.clone(jstr(aobj, "name"), allocator)
		}
	}
	sk.params = make([dynamic]Skill_Param, 0, 4, allocator)
	if pv, has_p := obj["params"]; has_p {
		if parr, ok_p := pv.(json.Array); ok_p {
			for item in parr {
				if po, ok_po := item.(json.Object); ok_po {
					pk, _ := skill_param_kind_parse(jstr(po, "type", "string"))
					append(&sk.params, Skill_Param{
						name        = strings.clone(jstr(po, "name"), allocator),
						kind        = pk,
						description = strings.clone(jstr(po, "description"), allocator),
					})
				}
			}
		}
	}
	if sv, has_s := obj["steps"]; has_s {
		if sarr, ok_s := sv.(json.Array); ok_s {
			sk.step_count = len(sarr)
			sk.steps_json = skills_marshal_value(sv, allocator)
			for st in sarr {
				if so, ok_so := st.(json.Object); ok_so && jbool(so, "pixel", false) {
					sk.has_pixel_steps = true
				}
			}
		}
	}
	if len(sk.steps_json) == 0 do sk.steps_json = strings.clone("[]", allocator)
	if pv, has_pre := obj["preconditions"]; has_pre {
		if parr, ok_pre := pv.(json.Array); ok_pre && len(parr) > 0 {
			sk.preconditions_json = skills_marshal_value(pv, allocator)
		}
	}
	if pv, has_post := obj["postconditions"]; has_post {
		if parr, ok_post := pv.(json.Array); ok_post && len(parr) > 0 {
			sk.postconditions_json = skills_marshal_value(pv, allocator)
		}
	}
	if rv, has_rec := obj["recover"]; has_rec {
		if rarr, ok_rec := rv.(json.Array); ok_rec && len(rarr) > 0 {
			sk.recover_json = skills_marshal_value(rv, allocator)
		}
	}
	sk.destructive = jbool(obj, "destructive", false)
	sk.app_version = strings.clone(jstr(obj, "app_version"), allocator)
	sk.status = skill_status_parse(jstr(obj, "status", "unverified"))
	sk.version = u32(max(0, jint(obj, "version", 0)))
	sk.saved_at = u64(max(0, jint64(obj, "saved_at", 0)))
	if stv, has_st := obj["stats"]; has_st {
		if sto, ok_st := stv.(json.Object); ok_st {
			sk.stats.runs = u64(max(0, jint64(sto, "runs", 0)))
			sk.stats.failures = u64(max(0, jint64(sto, "failures", 0)))
			sk.stats.consecutive_failures = u32(max(0, jint(sto, "consecutive_failures", 0)))
			if v_ok, has_ok := sto["last_ok_at"]; has_ok {
				if iv := json_val_i64(v_ok); iv > 0 {
					sk.stats.has_last_ok = true
					sk.stats.last_ok_at = u64(iv)
				}
			}
			if v_run, has_run := sto["last_run_at"]; has_run {
				if iv := json_val_i64(v_run); iv > 0 {
					sk.stats.has_last_run = true
					sk.stats.last_run_at = u64(iv)
				}
			}
		}
	}
	return sk, len(sk.name) > 0
}

@(private = "file")
json_val_i64 :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float:   return i64(x)
	}
	return 0
}

@(private = "file")
jint64 :: proc(obj: json.Object, key: string, def: i64 = 0) -> i64 {
	v, ok := obj[key]
	if !ok do return def
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float:   return i64(x)
	}
	return def
}

skills_write_skill_json :: proc(sb: ^strings.Builder, sk: ^Skill_Record) {
	strings.write_string(sb, "{\n  \"schema_version\": ")
	fmt.sbprintf(sb, "%d", sk.schema_version)
	strings.write_string(sb, ",\n  \"name\": ")
	write_json_string(sb, sk.name)
	strings.write_string(sb, ",\n  \"app\": {\"bundle_id\": ")
	write_json_string(sb, sk.app.bundle_id)
	strings.write_string(sb, ", \"name\": ")
	write_json_string(sb, sk.app.name)
	strings.write_string(sb, "},\n  \"goal\": ")
	write_json_string(sb, sk.goal)
	strings.write_string(sb, ",\n  \"params\": [")
	for p, i in sk.params {
		if i > 0 do strings.write_string(sb, ", ")
		strings.write_string(sb, "{\"name\": ")
		write_json_string(sb, p.name)
		strings.write_string(sb, ", \"type\": ")
		write_json_string(sb, skill_param_kind_str(p.kind))
		strings.write_string(sb, ", \"description\": ")
		write_json_string(sb, p.description)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "],\n  \"steps\": ")
	strings.write_string(sb, len(sk.steps_json) > 0 ? sk.steps_json : "[]")
	if len(sk.preconditions_json) > 0 {
		strings.write_string(sb, ",\n  \"preconditions\": ")
		strings.write_string(sb, sk.preconditions_json)
	}
	if len(sk.postconditions_json) > 0 {
		strings.write_string(sb, ",\n  \"postconditions\": ")
		strings.write_string(sb, sk.postconditions_json)
	}
	if len(sk.recover_json) > 0 {
		strings.write_string(sb, ",\n  \"recover\": ")
		strings.write_string(sb, sk.recover_json)
	}
	strings.write_string(sb, ",\n  \"destructive\": ")
	strings.write_string(sb, sk.destructive ? "true" : "false")
	if len(sk.app_version) > 0 {
		strings.write_string(sb, ",\n  \"app_version\": ")
		write_json_string(sb, sk.app_version)
	}
	strings.write_string(sb, ",\n  \"status\": ")
	write_json_string(sb, skill_status_str(sk.status))
	fmt.sbprintf(sb, ",\n  \"version\": %d,\n  \"saved_at\": %d,\n  \"stats\": {{\"runs\": %d, \"failures\": %d, \"consecutive_failures\": %d",
		sk.version, sk.saved_at, sk.stats.runs, sk.stats.failures, sk.stats.consecutive_failures)
	if sk.stats.has_last_ok do fmt.sbprintf(sb, ", \"last_ok_at\": %d", sk.stats.last_ok_at)
	if sk.stats.has_last_run do fmt.sbprintf(sb, ", \"last_run_at\": %d", sk.stats.last_run_at)
	strings.write_string(sb, "}\n}\n")
}

skills_store_load :: proc(eng: ^Skill_Engine, bundle_id, name: string, ver: u32 = 0, allocator := context.temp_allocator) -> (sk: Skill_Record, ok: bool) {
	p, pok := skills_file_path(eng, bundle_id, name, ver, context.temp_allocator)
	if !pok do return {}, false
	bytes, rerr := os.read_entire_file(p, context.temp_allocator)
	if rerr != nil do return {}, false
	val, perr := json.parse(bytes, allocator = context.temp_allocator)
	if perr != .None do return {}, false
	obj, is_obj := val.(json.Object)
	if !is_obj do return {}, false
	return skills_parse_skill_obj(obj, allocator)
}

skills_store_save_new_version :: proc(eng: ^Skill_Engine, sk: ^Skill_Record) -> (u32, bool) {
	sd, sok := skills_dir_for_app(eng, sk.app.bundle_id, context.temp_allocator)
	if !sok || !skills_mkdir_private(sd) do return 0, false

	cur, has_cur := skills_store_load(eng, sk.app.bundle_id, sk.name, 0, context.temp_allocator)
	highest: u32 = has_cur ? cur.version : 0
	archived := skills_store_archived_versions(eng, sk.app.bundle_id, sk.name, context.temp_allocator)
	for v in archived do if v > highest do highest = v

	if has_cur && cur.version > 0 {
		arch_p, aok := skills_file_path(eng, sk.app.bundle_id, sk.name, cur.version, context.temp_allocator)
		if aok {
			asb := strings.builder_make(context.temp_allocator)
			skills_write_skill_json(&asb, &cur)
			_ = skills_write_atomic(arch_p, transmute([]u8)strings.to_string(asb))
		}
	}
	sk.version = highest + 1
	cur_p, cok := skills_file_path(eng, sk.app.bundle_id, sk.name, 0, context.temp_allocator)
	if !cok do return 0, false
	sb := strings.builder_make(context.temp_allocator)
	skills_write_skill_json(&sb, sk)
	if !skills_write_atomic(cur_p, transmute([]u8)strings.to_string(sb)) do return 0, false

	// Prune older archives beyond SKILL_KEPT_VERSIONS.
	archived2 := skills_store_archived_versions(eng, sk.app.bundle_id, sk.name, context.temp_allocator)
	if len(archived2) > SKILL_KEPT_VERSIONS {
		excess := len(archived2) - SKILL_KEPT_VERSIONS
		for i := 0; i < excess; i += 1 {
			if dp, dok := skills_file_path(eng, sk.app.bundle_id, sk.name, archived2[i], context.temp_allocator); dok {
				cua_unlink_file(dp)
			}
		}
	}
	return sk.version, true
}

skills_store_rewrite_in_place :: proc(eng: ^Skill_Engine, sk: ^Skill_Record) -> bool {
	cur, ok := skills_store_load(eng, sk.app.bundle_id, sk.name, 0, context.temp_allocator)
	if !ok || cur.version != sk.version do return false
	cur_p, cok := skills_file_path(eng, sk.app.bundle_id, sk.name, 0, context.temp_allocator)
	if !cok do return false
	sb := strings.builder_make(context.temp_allocator)
	skills_write_skill_json(&sb, sk)
	return skills_write_atomic(cur_p, transmute([]u8)strings.to_string(sb))
}

skills_rm_rf :: proc(path: string) {
	if skills_is_symlink(path) {
		cua_unlink_file(path)
		return
	}
	if !cua_lstat_is_dir(path) {
		cua_unlink_file(path)
		return
	}
	if entries, err := os.read_all_directory_by_path(path, context.temp_allocator); err == nil {
		for fi in entries {
			child := fmt.tprintf("%s/%s", path, fi.name)
			if cua_lstat_is_dir(child) {
				skills_rm_rf(child)
			} else {
				cua_unlink_file(child)
			}
		}
	}
	cua_rmdir_empty(path)
}

skills_store_forget :: proc(eng: ^Skill_Engine, bundle_id, name: string) -> bool {
	cur_p, cok := skills_file_path(eng, bundle_id, name, 0, context.temp_allocator)
	if !cok do return false
	existed := cua_lstat_exists(cur_p)
	cua_unlink_file(cur_p)
	for v in skills_store_archived_versions(eng, bundle_id, name, context.temp_allocator) {
		if vp, vok := skills_file_path(eng, bundle_id, name, v, context.temp_allocator); vok {
			cua_unlink_file(vp)
		}
	}
	rem := skills_store_list_names(eng, bundle_id, context.temp_allocator)
	if len(rem) == 0 {
		if ad, aok := skills_app_dir(eng, bundle_id, context.temp_allocator); aok {
			skills_rm_rf(ad)
		}
	}
	return existed
}

skills_store_append_run :: proc(eng: ^Skill_Engine, bundle_id: string, rec: Skill_Run_Record) {
	ad, aok := skills_app_dir(eng, bundle_id, context.temp_allocator)
	if !aok || !skills_mkdir_private(ad) do return
	path := fmt.tprintf("%s/runs.jsonl", ad)
	if skills_is_symlink(path) do return
	// Trim to newer half past SKILL_RUNS_LOG_CAP.
	if existing, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(existing) > SKILL_RUNS_LOG_CAP {
		lines := strings.split_lines(string(existing), context.temp_allocator)
		half := len(lines) / 2
		nsb := strings.builder_make(context.temp_allocator)
		for i := half; i < len(lines); i += 1 {
			if len(strings.trim_space(lines[i])) == 0 do continue
			strings.write_string(&nsb, lines[i])
			strings.write_byte(&nsb, '\n')
		}
		_ = skills_write_atomic(path, transmute([]u8)strings.to_string(nsb))
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"at":%d,"skill":`, rec.at)
	write_json_string(&sb, rec.skill)
	fmt.sbprintf(&sb, `,"version":%d,"outcome":`, rec.version)
	write_json_string(&sb, rec.outcome)
	if rec.has_failed_step do fmt.sbprintf(&sb, `,"failed_step":%d`, rec.failed_step)
	fmt.sbprintf(&sb, `,"duration_ms":%d}}`, rec.duration_ms)
	strings.write_byte(&sb, '\n')
	_ = cua_append_line_private(path, strings.to_string(sb))
}

skills_store_load_runs :: proc(eng: ^Skill_Engine, bundle_id, skill_name: string, limit: int, allocator := context.temp_allocator) -> [dynamic]Skill_Run_Record {
	out := make([dynamic]Skill_Run_Record, 0, min(limit, 32), allocator)
	ad, aok := skills_app_dir(eng, bundle_id, context.temp_allocator)
	if !aok do return out
	bytes, rerr := os.read_entire_file(fmt.tprintf("%s/runs.jsonl", ad), context.temp_allocator)
	if rerr != nil do return out
	lines := strings.split_lines(string(bytes), context.temp_allocator)
	for line in lines {
		t := strings.trim_space(line)
		if len(t) == 0 do continue
		val, perr := json.parse(transmute([]u8)t, allocator = context.temp_allocator)
		if perr != .None do continue
		obj, is_obj := val.(json.Object)
		if !is_obj do continue
		if jstr(obj, "skill") != skill_name do continue
		rec := Skill_Run_Record{
			at          = u64(max(0, jint64(obj, "at", 0))),
			skill       = strings.clone(skill_name, allocator),
			version     = u32(max(0, jint(obj, "version", 0))),
			outcome     = strings.clone(jstr(obj, "outcome"), allocator),
			duration_ms = u64(max(0, jint64(obj, "duration_ms", 0))),
		}
		if fv, has_f := obj["failed_step"]; has_f {
			if _, is_null := fv.(json.Null); !is_null {
				rec.has_failed_step = true
				rec.failed_step = int(json_val_i64(fv))
			}
		}
		append(&out, rec)
	}
	if len(out) > limit {
		start := len(out) - limit
		copy(out[:], out[start:])
		resize(&out, limit)
	}
	return out
}

// ── Template Parsing & Parameter Validation (matches old Diri compile.rs) ───

@(private = "file")
Template_Piece :: struct {
	is_param: bool,
	text:     string,
}

@(private = "file")
skills_parse_template :: proc(text: string, allocator := context.temp_allocator) -> (pieces: [dynamic]Template_Piece, err: string) {
	pieces = make([dynamic]Template_Piece, 0, 4, allocator)
	lit := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(text) {
		c := text[i]
		if c == '{' {
			if i + 1 < len(text) && text[i + 1] == '{' {
				strings.write_byte(&lit, '{')
				i += 2
				continue
			}
			close_idx := -1
			for j := i + 1; j < len(text); j += 1 {
				if text[j] == '}' {
					close_idx = j
					break
				}
			}
			if close_idx < 0 {
				return pieces, fmt.aprintf("%q has an unclosed brace; write {{{{ and }}}} for literal braces", text, allocator = allocator)
			}
			pname := text[i + 1:close_idx]
			if !skills_valid_param_name(pname) {
				return pieces, fmt.aprintf("%q has a brace that is not a {{param}} placeholder; write {{{{ and }}}} for literal braces", text, allocator = allocator)
			}
			if strings.builder_len(lit) > 0 {
				append(&pieces, Template_Piece{is_param = false, text = strings.clone(strings.to_string(lit), allocator)})
				strings.builder_reset(&lit)
			}
			append(&pieces, Template_Piece{is_param = true, text = strings.clone(pname, allocator)})
			i = close_idx + 1
		} else if c == '}' {
			if i + 1 < len(text) && text[i + 1] == '}' {
				strings.write_byte(&lit, '}')
				i += 2
				continue
			}
			return pieces, fmt.aprintf("%q has a lone }}; write }}}} for a literal brace", text, allocator = allocator)
		} else {
			strings.write_byte(&lit, c)
			i += 1
		}
	}
	if strings.builder_len(lit) > 0 {
		append(&pieces, Template_Piece{is_param = false, text = strings.clone(strings.to_string(lit), allocator)})
	}
	return pieces, ""
}

@(private = "file")
skills_collect_placeholders :: proc(v: json.Value, used: ^map[string]bool, problems: ^[dynamic]string) {
	#partial switch x in v {
	case json.String:
		pieces, err := skills_parse_template(x, context.temp_allocator)
		if len(err) > 0 {
			append(problems, err)
			return
		}
		for p in pieces {
			if p.is_param do used[p.text] = true
		}
	case json.Array:
		for item in x do skills_collect_placeholders(item, used, problems)
	case json.Object:
		for _, item in x do skills_collect_placeholders(item, used, problems)
	}
}

skills_substitute_value :: proc(v: json.Value, args: json.Object, allocator := context.temp_allocator) -> json.Value {
	#partial switch x in v {
	case json.String:
		pieces, err := skills_parse_template(x, context.temp_allocator)
		if len(err) > 0 do return json.String(strings.clone(x, allocator))
		// Single placeholder of a number/bool arg preserves its typed JSON value.
		if len(pieces) == 1 && pieces[0].is_param {
			if av, has := args[pieces[0].text]; has {
				if _, is_s := av.(json.String); !is_s {
					return av
				}
			}
		}
		sb := strings.builder_make(allocator)
		for p in pieces {
			if !p.is_param {
				strings.write_string(&sb, p.text)
			} else if av, has := args[p.text]; has {
				#partial switch a in av {
				case json.String:  strings.write_string(&sb, a)
				case json.Integer: fmt.sbprintf(&sb, "%d", a)
				case json.Float:   fmt.sbprintf(&sb, "%g", a)
				case json.Boolean: strings.write_string(&sb, a ? "true" : "false")
				}
			}
		}
		return json.String(strings.to_string(sb))
	case json.Array:
		out := make(json.Array, len(x), allocator)
		for item, i in x do out[i] = skills_substitute_value(item, args, allocator)
		return out
	case json.Object:
		out := make(json.Object, len(x), allocator)
		for k, item in x do out[strings.clone(k, allocator)] = skills_substitute_value(item, args, allocator)
		return out
	}
	return v
}

skills_check_args :: proc(params: []Skill_Param, args_v: json.Value, has_args: bool, allocator := context.temp_allocator) -> (out: json.Object, err: string) {
	if !has_args {
		out = make(json.Object, 0, allocator)
	} else {
		#partial switch a in args_v {
		case json.Null:
			out = make(json.Object, 0, allocator)
		case json.Object:
			out = a
		case:
			return nil, strings.clone("args must be an object of param values", allocator)
		}
	}
	problems := make([dynamic]string, 0, 4, context.temp_allocator)
	for p in params {
		v, ok := out[p.name]
		if !ok {
			append(&problems, fmt.tprintf("missing %s", p.name))
			continue
		}
		fits := false
		switch p.kind {
		case .String:  _, fits = v.(json.String)
		case .Number:
			_, is_i := v.(json.Integer)
			_, is_f := v.(json.Float)
			fits = is_i || is_f
		case .Boolean: _, fits = v.(json.Boolean)
		}
		if !fits {
			append(&problems, fmt.tprintf("%s must be a %s", p.name, skill_param_kind_str(p.kind)))
		}
	}
	for k in out {
		known := false
		for p in params do if p.name == k { known = true; break }
		if !known do append(&problems, fmt.tprintf("%s is not a param of this skill", k))
	}
	if len(problems) > 0 {
		return nil, strings.join(problems[:], "; ", allocator)
	}
	return out, ""
}

// ── Step Validation & Compilation (supports BOTH Odin ops & old Diri tools) ──

skills_is_allowed_op :: proc(op: string) -> bool {
	switch op {
	// Odin CUA ops:
	case "click", "fill", "type", "patch_text", "key", "press", "scroll", "swipe", "drag", "gesture", "pinch", "rotate", "smart_zoom", "hover",
	     "clear", "select", "scroll_to", "jump_to", "scroll_to_top", "harvest_list", "menu", "wait", "goto", "back", "home", "open",
	     "upload", "dialog", "collect", "read", "pipe", "handoff", "continuity", "watch", "stream":
		return true
	// Old Diri run_steps tools (backward compatibility):
	case "double_click", "right_click", "set_value", "set_state", "clear_value",
	     "type_text", "press_key", "hotkey", "move_cursor":
		return true
	}
	return false
}

@(private = "file")
skills_check_launch_bound :: proc(v: json.Value, at: string, problems: ^[dynamic]string) {
	#partial switch x in v {
	case json.Object:
		for k, item in x {
			switch k {
			case "ref", "sref", "element_token", "element_index", "pid", "window_id", "session":
				append(problems, fmt.tprintf("%s uses %s, which only lasts one launch; target by role/name/nth instead", at, k))
			case:
				skills_check_launch_bound(item, at, problems)
			}
		}
	case json.Array:
		for item in x do skills_check_launch_bound(item, at, problems)
	}
}

@(private = "file")
skills_takes_focus :: proc(v: json.Value) -> bool {
	#partial switch x in v {
	case json.Object:
		if jstr(x, "delivery_mode") == "foreground" || jbool(x, "foreground", false) || jbool(x, "foreground_fallback", false) {
			return true
		}
		for _, item in x {
			if skills_takes_focus(item) do return true
		}
	case json.Array:
		for item in x {
			if skills_takes_focus(item) do return true
		}
	}
	return false
}

skills_compile_draft :: proc(
	params: []Skill_Param,
	steps_arr: json.Array,
	pre_arr: json.Array,
	post_arr: json.Array,
	allocator := context.temp_allocator,
) -> (has_pixel: bool, err: string) {
	problems := make([dynamic]string, 0, 8, context.temp_allocator)
	if len(steps_arr) == 0 {
		append(&problems, "a skill needs at least one step")
	}
	total := len(steps_arr) + len(pre_arr) + len(post_arr)
	if total > SKILL_MAX_STEPS {
		append(&problems, fmt.tprintf("%d steps and checks; a skill holds at most %d", total, SKILL_MAX_STEPS))
	}
	declared := make(map[string]bool, len(params) * 2 + 4, context.temp_allocator)
	for p in params {
		if !skills_valid_param_name(p.name) {
			append(&problems, fmt.tprintf("param %q must be snake_case", p.name))
		}
		if declared[p.name] {
			append(&problems, fmt.tprintf("param %s is declared twice", p.name))
		}
		declared[p.name] = true
	}

	used := make(map[string]bool, len(params) * 2 + 4, context.temp_allocator)
	produced := make(map[string]bool, 8, context.temp_allocator)
	for item, idx in steps_arr {
		at := fmt.tprintf("step %d", idx + 1)
		so, is_obj := item.(json.Object)
		if !is_obj {
			append(&problems, fmt.tprintf("%s is not an object", at))
			continue
		}
		op := jstr(so, "op")
		tool := jstr(so, "tool")
		has_check := false
		if _, ok := so["wait"]; ok do has_check = true
		if _, ok := so["wait_for"]; ok do has_check = true
		if _, ok := so["expect"]; ok do has_check = true

		action_name := len(op) > 0 ? op : tool
		if len(action_name) > 0 {
			if !skills_is_allowed_op(strings.to_lower(action_name, context.temp_allocator)) {
				append(&problems, fmt.tprintf("%s: %s cannot run in a skill", at, action_name))
			}
			// Raw pixel click check (matches old Diri: require "pixel": true)
			pixel := jbool(so, "pixel", false)
			if pixel do has_pixel = true
			arg_src := so
			if av, has_a := so["args"]; has_a {
				if ao, ok_a := av.(json.Object); ok_a do arg_src = ao
			}
			_, has_x := arg_src["x"]
			_, has_y := arg_src["y"]
			if has_x && has_y && !pixel {
				append(&problems, fmt.tprintf("%s clicks raw pixels; target by role/name, or mark it \"pixel\": true if no selector reaches it", at))
			}
		} else if !has_check {
			append(&problems, fmt.tprintf("%s has no action and no check", at))
		}

		skills_check_launch_bound(item, at, &problems)
		if skills_takes_focus(item) {
			append(&problems, fmt.tprintf("%s asks for the foreground; skills run in the background only", at))
		}
		if vs_v, has_vs := so["verify_state"]; has_vs {
			if vs_s, is_s := vs_v.(json.String); !is_s || len(strings.trim_space(vs_s)) == 0 {
				append(&problems, fmt.tprintf("%s: verify_state must be a non-empty string", at))
			}
		}
		if sn_v, has_sn := so["state_name"]; has_sn {
			if sn_s, is_s := sn_v.(json.String); !is_s || len(strings.trim_space(sn_s)) == 0 {
				append(&problems, fmt.tprintf("%s: state_name must be a non-empty string", at))
			}
		}
		if ar_v, has_ar := so["auto_rewind"]; has_ar {
			if _, is_b := ar_v.(json.Boolean); !is_b {
				append(&problems, fmt.tprintf("%s: auto_rewind must be a boolean", at))
			}
		}
		SPATIAL_STR_FIELDS :: [?]string{
			"same_row_as", "right_of", "left_of", "below", "above", "inside", "near", "icon",
			"to_same_row_as", "to_right_of", "to_left_of", "to_below", "to_above", "to_inside", "to_near", "to_icon",
		}
		for sf in SPATIAL_STR_FIELDS {
			if sv, has_sv := so[sf]; has_sv {
				if _, is_s := sv.(json.String); !is_s {
					append(&problems, fmt.tprintf("%s: %s must be a string", at, sf))
				}
			}
		}
		for surf_k in ([?]string{"surface", "from_surface", "to_surface"}) {
			if sv, has_sv := so[surf_k]; has_sv {
				if ss, is_s := sv.(json.String); !is_s || len(strings.trim_space(ss)) == 0 {
					append(&problems, fmt.tprintf("%s: %s must be a non-empty string", at, surf_k))
				}
			}
		}
		skills_collect_placeholders(item, &used, &problems)
		// Track step-produced variables (`as` on read/collect/handoff) so subsequent steps can reference `{<as>}`.
		op_l := strings.to_lower(strings.trim_space(action_name), context.temp_allocator)
		if op_l == "read" || op_l == "collect" || op_l == "handoff" || op_l == "continuity" || op_l == "watch" || op_l == "stream" {
			if as_k := strings.trim_space(jstr(so, "as")); len(as_k) > 0 {
				produced[as_k] = true
			}
		}
	}
	for item, idx in pre_arr {
		at := fmt.tprintf("precondition %d", idx + 1)
		if _, is_obj := item.(json.Object); !is_obj do append(&problems, fmt.tprintf("%s is not a check object", at))
		skills_check_launch_bound(item, at, &problems)
		skills_collect_placeholders(item, &used, &problems)
	}
	for item, idx in post_arr {
		at := fmt.tprintf("postcondition %d", idx + 1)
		if _, is_obj := item.(json.Object); !is_obj do append(&problems, fmt.tprintf("%s is not a check object", at))
		skills_check_launch_bound(item, at, &problems)
		skills_collect_placeholders(item, &used, &problems)
	}
	for pname in used {
		if !declared[pname] && !produced[pname] {
			append(&problems, fmt.tprintf("placeholder {{{%s}}} is not declared in params", pname))
		}
	}
	for p in params {
		if !used[p.name] {
			append(&problems, fmt.tprintf("param %s is never used in any step or check", p.name))
		}
	}
	if len(problems) > 0 {
		return has_pixel, strings.join(problems[:], "; ", allocator)
	}
	return has_pixel, ""
}

// ── App Resolution & Bundle Info ─────────────────────────────────────────────

Skill_Target :: struct {
	surface:     string,
	pid:         i32,
	window_id:   u32,
	app_name:    string,
	bundle_id:   string,
	app_version: string,
}

skills_bundle_info_for_pid :: proc(pid: i32, allocator := context.temp_allocator) -> (bid, name, ver: string, ok: bool) {
	if pid <= 0 do return "", "", "", false
	bbuf: [128]u8
	nbuf: [128]u8
	vbuf: [64]u8
	if !cua_hal_app_bundle_info(pid, &bbuf[0], i32(len(bbuf)), &nbuf[0], i32(len(nbuf)), &vbuf[0], i32(len(vbuf))) {
		return "", "", "", false
	}
	return strings.clone(cstr_buf_to_string(bbuf[:]), allocator),
	       strings.clone(cstr_buf_to_string(nbuf[:]), allocator),
	       strings.clone(cstr_buf_to_string(vbuf[:]), allocator),
	       true
}

skills_resolve_app :: proc(ctx: ^Mcp_Context, query: string, allocator := context.temp_allocator) -> (ref: Skill_App_Ref, ok: bool, err: string) {
	q := strings.trim_space(query)
	if len(q) == 0 do return {}, false, strings.clone("missing app", allocator)
	ql := strings.to_lower(q, context.temp_allocator)

	// 0. Cross-device continuity virtual app (`continuity`, `cross-device`, or logical surface alias).
	if ql == "continuity" || ql == "cross-device" || ql == "continuity.cross_device" {
		return Skill_App_Ref{bundle_id = strings.clone("continuity.cross_device", allocator), name = strings.clone("Continuity", allocator)}, true, ""
	}
	if continuity_is_logical_alias(q) {
		if rsid, rok, _ := continuity_resolve_surface(ctx.reg, ctx.sm, q, context.temp_allocator); rok {
			for &m in ctx.reg.mocks {
				if m.info.id == rsid {
					bid := skills_valid_bundle_id(m.info.app_or_url) ? m.info.app_or_url : fmt.tprintf("mock.%s", m.info.id)
					return Skill_App_Ref{bundle_id = strings.clone(bid, allocator), name = strings.clone(m.info.title, allocator)}, true, ""
				}
			}
			if ref_s, sok := skills_surface_app_ref(ctx, rsid, allocator); sok {
				return ref_s, true, ""
			}
		}
		return Skill_App_Ref{bundle_id = strings.clone("continuity.cross_device", allocator), name = strings.clone("Continuity", allocator)}, true, ""
	}

	// 1. Check mock surfaces (for tests).
	for &m in ctx.reg.mocks {
		if strings.equal_fold(m.info.app_or_url, q) || strings.equal_fold(m.info.title, q) || strings.equal_fold(m.info.id, q) {
			bid := skills_valid_bundle_id(m.info.app_or_url) ? m.info.app_or_url : fmt.tprintf("mock.%s", m.info.id)
			return Skill_App_Ref{bundle_id = strings.clone(bid, allocator), name = strings.clone(m.info.title, allocator)}, true, ""
		}
	}

	// 1b. Web app URL / web.<host> / open browser surface.
	if wbid, wdisp, wok := skills_web_origin_key(q, allocator); wok {
		return Skill_App_Ref{bundle_id = wbid, name = wdisp}, true, ""
	}
	if ext_is_surface(q) || surface_id_prefix(q) == "tab" || surface_id_prefix(q) == "win" {
		if ref_s, sok := skills_surface_app_ref(ctx, q, allocator); sok {
			return ref_s, true, ""
		}
	}

	// 2. Check running desktop windows via HAL.
	if !ctx.reg.mock_only {
		wins: [128]Cua_Window_Info
		wn := int(cua_hal_list_windows(&wins[0], i32(len(wins))))
		for i := 0; i < wn; i += 1 {
			w := wins[i]
			wbid := cstr_buf_to_string(w.bundle_id[:])
			wapp := cstr_buf_to_string(w.app_name[:])
			if strings.equal_fold(wbid, q) || strings.equal_fold(wapp, q) {
				if len(wbid) > 0 && skills_valid_bundle_id(wbid) {
					return Skill_App_Ref{
						bundle_id = strings.clone(wbid, allocator),
						name      = strings.clone(len(wapp) > 0 ? wapp : wbid, allocator),
					}, true, ""
				}
				if bid, nm, _, bok := skills_bundle_info_for_pid(w.pid, allocator); bok && skills_valid_bundle_id(bid) {
					return Skill_App_Ref{bundle_id = bid, name = len(nm) > 0 ? nm : bid}, true, ""
				}
			}
		}

		// 3. Check installed macOS applications via NSWorkspace / Applications folders.
		bbuf: [128]u8
		nbuf: [128]u8
		vbuf: [64]u8
		if cua_hal_resolve_installed_app(strings.clone_to_cstring(q, context.temp_allocator), &bbuf[0], i32(len(bbuf)), &nbuf[0], i32(len(nbuf)), &vbuf[0], i32(len(vbuf))) {
			bid := cstr_buf_to_string(bbuf[:])
			nm := cstr_buf_to_string(nbuf[:])
			if skills_valid_bundle_id(bid) {
				return Skill_App_Ref{
					bundle_id = strings.clone(bid, allocator),
					name      = strings.clone(len(nm) > 0 ? nm : bid, allocator),
				}, true, ""
			}
		}
	}

	// 4. Already stored app by name or bundle id.
	for stored in skills_store_list_apps(ctx.skills, context.temp_allocator) {
		if strings.equal_fold(stored, q) {
			meta, mok := skills_store_load_app_meta(ctx.skills, stored, context.temp_allocator)
			return Skill_App_Ref{
				bundle_id = strings.clone(stored, allocator),
				name      = strings.clone(mok && len(meta.name) > 0 ? meta.name : stored, allocator),
			}, true, ""
		}
		if meta, mok := skills_store_load_app_meta(ctx.skills, stored, context.temp_allocator); mok && strings.equal_fold(meta.name, q) {
			return Skill_App_Ref{
				bundle_id = strings.clone(stored, allocator),
				name      = strings.clone(meta.name, allocator),
			}, true, ""
		}
	}

	// 5. Accept explicit bundle id (contains '.') verbatim.
	if strings.index_byte(ql, '.') >= 0 && skills_valid_bundle_id(q) {
		return Skill_App_Ref{bundle_id = strings.clone(q, allocator), name = strings.clone(q, allocator)}, true, ""
	}
	return {}, false, fmt.aprintf("no app %q is running or installed; pass its bundle id", q, allocator = allocator)
}

skills_stored_app :: proc(eng: ^Skill_Engine, query: string, allocator := context.temp_allocator) -> (string, bool) {
	apps := skills_store_list_apps(eng, context.temp_allocator)
	for bid in apps {
		if bid == query do return strings.clone(bid, allocator), true
	}
	for bid in apps {
		if strings.equal_fold(bid, query) do return strings.clone(bid, allocator), true
		if meta, ok := skills_store_load_app_meta(eng, bid, context.temp_allocator); ok && strings.equal_fold(meta.name, query) {
			return strings.clone(bid, allocator), true
		}
	}
	return "", false
}

skills_locate_app :: proc(ctx: ^Mcp_Context, bundle_id, app_name: string, allocator := context.temp_allocator) -> (t: Skill_Target, found: bool) {
	// Cross-device continuity skills resolve per-step `"surface"` / `"from_surface"` / `"to_surface"` at runtime.
	if bundle_id == "continuity.cross_device" {
		return Skill_Target{
			surface     = "",
			app_name    = strings.clone("Continuity", allocator),
			bundle_id   = strings.clone(bundle_id, allocator),
			app_version = strings.clone("1.0", allocator),
		}, true
	}
	// Web app support (`web.<host>`): locate matching open browser tab (headless or extension).
	if strings.has_prefix(bundle_id, "web.") {
		return skills_locate_web_app(ctx, bundle_id, app_name, allocator)
	}
	// Mock surface support for deterministic tests.
	for &m in ctx.reg.mocks {
		if strings.equal_fold(m.info.app_or_url, bundle_id) ||
		   (len(app_name) > 0 && (strings.equal_fold(m.info.app_or_url, app_name) || strings.equal_fold(m.info.title, app_name))) ||
		   fmt.tprintf("mock.%s", m.info.id) == bundle_id {
			return Skill_Target{
				surface     = strings.clone(m.info.id, allocator),
				pid         = m.info.pid,
				window_id   = m.info.window_id,
				app_name    = strings.clone(len(m.info.title) > 0 ? m.info.title : m.info.app_or_url, allocator),
				bundle_id   = strings.clone(bundle_id, allocator),
				app_version = strings.clone("1.0", allocator),
			}, true
		}
	}
	if ctx.reg.mock_only do return {}, false

	// Fast path: if ctx.last_surface is already an open win:/mirror: matching this app, use O(1) lookup.
	if lp := surface_id_prefix(ctx.last_surface); lp == "mirror" || lp == "win" {
		if colon := strings.index_byte(ctx.last_surface, ':'); colon > 0 {
			if wid := u32(strconv.parse_int(ctx.last_surface[colon + 1:]) or_else 0); wid > 0 {
				w: Cua_Window_Info
				if cua_hal_get_window_info(wid, &w) && w.w >= 20 && w.h >= 20 {
					wbid := cstr_buf_to_string(w.bundle_id[:])
					wapp := cstr_buf_to_string(w.app_name[:])
					if strings.equal_fold(wbid, bundle_id) || (len(app_name) > 0 && strings.equal_fold(wapp, app_name)) {
						_, _, ver, _ := skills_bundle_info_for_pid(w.pid, allocator)
						return Skill_Target{
							surface     = fmt.aprintf("%s:%d", w.is_iphone_mirror ? "mirror" : "win", w.window_id, allocator = allocator),
							pid         = w.pid,
							window_id   = w.window_id,
							app_name    = strings.clone(wapp, allocator),
							bundle_id   = strings.clone(bundle_id, allocator),
							app_version = ver,
						}, true
					}
				}
			}
		}
	}

	wins: [128]Cua_Window_Info
	wn := int(cua_hal_list_windows(&wins[0], i32(len(wins))))
	best := -1
	for i := 0; i < wn; i += 1 {
		w := wins[i]
		if w.w < 20 || w.h < 20 do continue
		wbid := cstr_buf_to_string(w.bundle_id[:])
		wapp := cstr_buf_to_string(w.app_name[:])
		if strings.equal_fold(wbid, bundle_id) || (len(app_name) > 0 && strings.equal_fold(wapp, app_name)) {
			if best < 0 || (w.is_onscreen && !wins[best].is_onscreen) {
				best = i
			}
		}
	}
	if best < 0 do return {}, false
	w := wins[best]
	_, _, ver, _ := skills_bundle_info_for_pid(w.pid, allocator)
	return Skill_Target{
		surface     = fmt.aprintf("%s:%d", w.is_iphone_mirror ? "mirror" : "win", w.window_id, allocator = allocator),
		pid         = w.pid,
		window_id   = w.window_id,
		app_name    = strings.clone(cstr_buf_to_string(w.app_name[:]), allocator),
		bundle_id   = strings.clone(bundle_id, allocator),
		app_version = ver,
	}, true
}

skills_ensure_running :: proc(ctx: ^Mcp_Context, app: Skill_App_Ref, allocator := context.temp_allocator) -> (t: Skill_Target, err: string) {
	if loc, ok := skills_locate_app(ctx, app.bundle_id, app.name, allocator); ok {
		return loc, ""
	}
	if strings.has_prefix(app.bundle_id, "web.") {
		return {}, fmt.aprintf("no open browser tab matches %s; open it first with cua_open", app.bundle_id, allocator = allocator)
	}
	if ctx.reg.mock_only {
		return {}, fmt.aprintf("mock app %q has no open surface", app.bundle_id, allocator = allocator)
	}
	// Launch in background (never foreground).
	rep := open_target(ctx.reg, "", app.bundle_id, false, context.temp_allocator)
	if !rep.ok && len(app.name) > 0 && app.name != app.bundle_id {
		rep = open_target(ctx.reg, "", app.name, false, context.temp_allocator)
	}
	if !rep.ok {
		return {}, strings.clone(len(rep.error) > 0 ? rep.error : "could not launch app", allocator)
	}
	if loc, ok := skills_locate_app(ctx, app.bundle_id, app.name, allocator); ok {
		return loc, ""
	}
	if len(rep.surface) > 0 {
		_, _, ver, _ := skills_bundle_info_for_pid(rep.pid, allocator)
		return Skill_Target{
			surface     = strings.clone(rep.surface, allocator),
			pid         = rep.pid,
			app_name    = strings.clone(rep.app, allocator),
			bundle_id   = strings.clone(app.bundle_id, allocator),
			app_version = ver,
		}, ""
	}
	return {}, fmt.aprintf("app %q launched but has no window yet", app.bundle_id, allocator = allocator)
}

// ── Recorder (Learn Mode) ────────────────────────────────────────────────────
// Zero cost when `!eng.learning.active` (one bool check).

@(private = "file")
skills_ingest_snapshot_text :: proc(l: ^Skill_Learning, text: string) {
	if len(text) == 0 do return
	for r in l.rows {
		delete(r.ref_key)
		delete(r.role)
		delete(r.label)
	}
	clear(&l.rows)
	lines := strings.split_lines(text, context.temp_allocator)
	for line in lines {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "# ") {
			// Header format: `# Surface Title (app)`
			rest := t[2:]
			if idx := strings.last_index(rest, " ("); idx > 0 {
				rest = rest[:idx]
			}
			if len(l.home_title) == 0 do l.home_title = strings.clone(rest)
			delete(l.cur_title)
			l.cur_title = strings.clone(rest)
			continue
		}
		if !strings.has_prefix(t, "@") do continue
		sp1 := strings.index_byte(t, ' ')
		if sp1 <= 1 do continue
		ref_k := t[1:sp1]
		rest := strings.trim_space(t[sp1 + 1:])
		if len(rest) == 0 do continue
		sp2 := strings.index_byte(rest, ' ')
		role := sp2 > 0 ? rest[:sp2] : rest
		label := ""
		if q1 := strings.index_byte(rest, '"'); q1 >= 0 {
			after := rest[q1 + 1:]
			if q2 := strings.index_byte(after, '"'); q2 >= 0 {
				label = after[:q2]
			}
		}
		append(&l.rows, Skill_Rec_Row{
			ref_key = strings.clone(ref_k),
			role    = strings.clone(role),
			label   = strings.clone(label),
		})
	}
}

@(private = "file")
skills_resolve_recorded_selector :: proc(l: ^Skill_Learning, ref_key: string) -> (role, label: string, nth: int, ok: bool) {
	idx := -1
	for r, i in l.rows {
		if r.ref_key == ref_key {
			idx = i
			break
		}
	}
	if idx < 0 do return "", "", 0, false
	target := l.rows[idx]
	if len(strings.trim_space(target.label)) == 0 do return "", "", 0, false
	same_before := 0
	for i := 0; i < idx; i += 1 {
		if strings.equal_fold(l.rows[i].role, target.role) && strings.equal_fold(l.rows[i].label, target.label) {
			same_before += 1
		}
	}
	return target.role, target.label, same_before, true
}

skills_default_intent :: proc(op, role, name, key, text: string, allocator := context.temp_allocator) -> string {
	switch op {
	case "click":
		if len(name) > 0 do return fmt.aprintf("Click %s %q", len(role) > 0 ? role : "element", name, allocator = allocator)
		return strings.clone("Click control", allocator)
	case "fill", "type":
		if len(name) > 0 do return fmt.aprintf("Fill %q", name, allocator = allocator)
		return strings.clone("Enter text", allocator)
	case "key", "press":
		return fmt.aprintf("Press %s", len(key) > 0 ? key : "key", allocator = allocator)
	case "clear":
		if len(name) > 0 do return fmt.aprintf("Clear %q", name, allocator = allocator)
		return strings.clone("Clear field", allocator)
	case "menu":
		return fmt.aprintf("Choose menu %q", text, allocator = allocator)
	case "scroll":
		return strings.clone("Scroll view", allocator)
	}
	return fmt.aprintf("Run %s", op, allocator = allocator)
}

// Called from `mcp_handle_line` after `cua_open`, `cua_observe`, `cua_act`.
// Handles both explicit `learn` mode and passive automatic repetition detection.
skills_observe_tool_call :: proc(ctx: ^Mcp_Context, tool_name: string, args: json.Object, payload: string, is_err: bool) -> string {
	if ctx.skills == nil do return ""
	auto_hint := skills_auto_observe(ctx, tool_name, args, payload, is_err)
	if !ctx.skills.learning.active do return auto_hint
	l := &ctx.skills.learning

	switch tool_name {
	case "cua_open":
		l.reads += 1
		if !is_err {
			if val, perr := json.parse(transmute([]u8)payload, allocator = context.temp_allocator); perr == .None {
				if obj, is_obj := val.(json.Object); is_obj {
					if snap := jstr(obj, "snapshot"); len(snap) > 0 {
						skills_ingest_snapshot_text(l, snap)
					}
					if sid := jstr(obj, "surface"); len(sid) > 0 {
						delete(l.last_surface)
						l.last_surface = strings.clone(sid)
					}
				}
			} else {
				skills_ingest_snapshot_text(l, payload)
			}
		}

	case "cua_observe", "cua_find", "cua_list_surfaces":
		l.reads += 1
		if !is_err && (tool_name == "cua_observe" || tool_name == "cua_find") {
			// Also prefer fresh Ui_Snapshot from session if available.
			surface := jstr(args, "surface")
			if s := session_find_by_surface(ctx.sm, surface); s != nil {
				snap := session_curr_snapshot(s)
				if snap != nil && len(snap.nodes) > 0 {
					for r in l.rows {
						delete(r.ref_key)
						delete(r.role)
						delete(r.label)
					}
					clear(&l.rows)
					if len(l.home_title) == 0 && len(snap.title) > 0 {
						l.home_title = strings.clone(snap.title)
					}
					if len(snap.title) > 0 {
						delete(l.cur_title)
						l.cur_title = strings.clone(snap.title)
					}
					for n in snap.nodes {
						append(&l.rows, Skill_Rec_Row{
							ref_key = fmt.aprintf("%d", n.ref),
							role    = strings.clone(node_role_short(n.role)),
							label   = strings.clone(n.label),
						})
					}
				} else {
					skills_ingest_snapshot_text(l, payload)
				}
			} else {
				skills_ingest_snapshot_text(l, payload)
			}
		}

	case "cua_act":
		if is_err {
			l.failed += 1
			return auto_hint
		}
		arr_v, has_a := args["actions"]
		if !has_a do return auto_hint
		arr, ok_a := arr_v.(json.Array)
		if !ok_a do return auto_hint

		// Refresh rows from session snapshot BEFORE recording, in case the caller didn't call observe in between.
		surface := mcp_resolve_surface_arg(ctx, args)
		arr, _ = shot_steps_to_page(surface, arr) // a replay has no screenshot to measure against
		if len(l.rows) == 0 {
			if s := session_find_by_surface(ctx.sm, surface); s != nil {
				if snap := session_curr_snapshot(s); snap != nil && len(snap.nodes) > 0 {
					for n in snap.nodes {
						append(&l.rows, Skill_Rec_Row{
							ref_key = fmt.aprintf("%d", n.ref),
							role    = strings.clone(node_role_short(n.role)),
							label   = strings.clone(n.label),
						})
					}
				}
			}
		}

		for item in arr {
			if len(l.entries) >= SKILL_MAX_REC_STEPS {
				l.overflow = true
				break
			}
			aobj, ok_o := item.(json.Object)
			if !ok_o do continue
			op := strings.to_lower(jstr(aobj, "op"), context.temp_allocator)
			if len(op) == 0 do continue

			role := jstr(aobj, "role")
			name := jstr(aobj, "name")
			nth := max(0, jint(aobj, "nth", 0))
			text := jstr(aobj, "text")
			key := jstr(aobj, "key")
			path := jstr(aobj, "path")
			warns := make([dynamic]string, 0, 2)

			rn, rs := jref(aobj)
			ref_key := ""
			if rn > 0 {
				ref_key = fmt.tprintf("%d", rn)
			} else if len(rs) > 0 {
				ref_key = rs
			}
			if len(ref_key) > 0 && len(name) == 0 {
				if r_role, r_lbl, r_nth, rok := skills_resolve_recorded_selector(l, ref_key); rok {
					role = r_role
					name = r_lbl
					nth = r_nth
				} else {
					append(&warns, fmt.aprintf("@%s could not be turned into a selector (unlabeled or snapshot missing); rewrite with role/name/nth", ref_key))
				}
			}

			_, has_x := aobj["x"]
			_, has_y := aobj["y"]
			is_pixel := has_x && has_y && len(name) == 0

			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":`)
			write_json_string(&sb, op)
			if len(role) > 0 {
				strings.write_string(&sb, `,"role":`)
				write_json_string(&sb, role)
			}
			if len(name) > 0 {
				strings.write_string(&sb, `,"name":`)
				write_json_string(&sb, name)
			}
			if nth > 0 {
				fmt.sbprintf(&sb, `,"nth":%d`, nth)
			}
			if len(text) > 0 {
				strings.write_string(&sb, `,"text":`)
				write_json_string(&sb, text)
			}
			if len(path) > 0 {
				strings.write_string(&sb, `,"path":`)
				write_json_string(&sb, path)
			}
			if jbool(aobj, "submit", false) do strings.write_string(&sb, `,"submit":true`)
			if jbool(aobj, "double", false) do strings.write_string(&sb, `,"double":true`)
			if jbool(aobj, "right", false) do strings.write_string(&sb, `,"right":true`)
			if len(key) > 0 {
				strings.write_string(&sb, `,"key":`)
				write_json_string(&sb, key)
			}
			if mods := jint(aobj, "mods", 0); mods > 0 do fmt.sbprintf(&sb, `,"mods":%d`, mods)
			if jbool(aobj, "optional", false) do strings.write_string(&sb, `,"optional":true`)
			if vs := strings.trim_space(jstr(aobj, "verify_state")); len(vs) > 0 {
				strings.write_string(&sb, `,"verify_state":`)
				write_json_string(&sb, vs)
			}
			if jbool(aobj, "auto_rewind", false) do strings.write_string(&sb, `,"auto_rewind":true`)
			if sn := strings.trim_space(jstr(aobj, "state_name")); len(sn) > 0 {
				strings.write_string(&sb, `,"state_name":`)
				write_json_string(&sb, sn)
			}
			if op == "scroll" {
				fmt.sbprintf(&sb, `,"dx":%.0f,"dy":%.0f`, jf32(aobj, "dx", 0), jf32(aobj, "dy", 360))
			}
			if op == "scroll_to" {
				if ms := jint(aobj, "max_scrolls", 0); ms > 0 {
					fmt.sbprintf(&sb, `,"max_scrolls":%d`, ms)
				}
			}
			_, has_px := aobj["px"]
			_, has_py := aobj["py"]
			if has_px && has_py {
				fmt.sbprintf(&sb, `,"px":%.4f,"py":%.4f`, jf32(aobj, "px", 0.5), jf32(aobj, "py", 0.5))
			} else if is_pixel {
				fmt.sbprintf(&sb, `,"x":%.4f,"y":%.4f,"pixel":true`, jf32(aobj, "x", 0.5), jf32(aobj, "y", 0.5))
			}
			if len(l.home_title) > 0 && len(l.cur_title) > 0 && l.cur_title != l.home_title {
				strings.write_string(&sb, `,"window":`)
				write_json_string(&sb, l.cur_title)
			}
			strings.write_string(&sb, `,"intent":`)
			write_json_string(&sb, skills_default_intent(op, role, name, key, len(path) > 0 ? path : text))
			strings.write_byte(&sb, '}')

			entry := Skill_Rec_Entry{
				step_json = strings.clone(strings.to_string(sb)),
				warnings  = warns,
				is_pixel  = is_pixel,
			}
			if (op == "fill" || op == "type" || op == "select") && len(text) > 0 {
				entry.cand_field = strings.clone("text")
				entry.cand_literal = strings.clone(text)
			}
			append(&l.entries, entry)
		}

		// Update cached rows from post-action snapshot so the NEXT action in learn mode resolves too.
		if s := session_find_by_surface(ctx.sm, surface); s != nil {
			if snap := session_curr_snapshot(s); snap != nil && len(snap.nodes) > 0 {
				for r in l.rows {
					delete(r.ref_key)
					delete(r.role)
					delete(r.label)
				}
				clear(&l.rows)
				for n in snap.nodes {
					append(&l.rows, Skill_Rec_Row{
						ref_key = fmt.aprintf("%d", n.ref),
						role    = strings.clone(node_role_short(n.role)),
						label   = strings.clone(n.label),
					})
				}
			}
		}
	}
	return auto_hint
}

// ── Zero-LLM Skill Replay Engine ─────────────────────────────────────────────

Skill_Reach :: enum u8 {
	Full,
	Until_Last,
}

Skill_Failure :: struct {
	part:           string, // "precondition" | "step" | "postcondition"
	index:          int,
	phase:          string,
	code:           string,
	message:        string,
	window_tree:    string,
	ood_detected:   bool,
	rewound:        bool,
	observed_state: string,
	state_sim:      f32,
}

// Evaluates a `wait_for` or `expect` check object (`{text}` and/or `{role, name}`) against live UI.
@(private = "file")
skills_eval_check :: proc(ctx: ^Mcp_Context, surface, agent: string, check: json.Object, timeout_ms: int) -> (ok: bool, tree_out: string, err_msg: string) {
	want_text := jstr(check, "text")
	want_role := jstr(check, "role")
	want_name := jstr(check, "name")
	want_label := len(want_name) > 0 ? want_name : jstr(check, "label")
	deadline := time.tick_now()
	for {
		tree, oerr := registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, 120, context.temp_allocator, "", false)
		if len(oerr) > 0 {
			return false, "", oerr
		}
		matched := true
		if len(want_text) > 0 {
			if !strings.contains(strings.to_lower(tree, context.temp_allocator), strings.to_lower(want_text, context.temp_allocator)) {
				matched = false
			}
		}
		if matched && (len(want_role) > 0 || len(want_label) > 0) {
			s := session_find_by_surface(ctx.sm, surface)
			snap := s != nil ? session_curr_snapshot(s) : nil
			if snap != nil && len(snap.nodes) > 0 {
				_, found := snapshot_find_semantic(snap, want_role, want_label, max(0, jint(check, "nth", 0)))
				if !found do matched = false
			} else {
				// Fallback to text match when no Ui_Snapshot exists.
				if len(want_label) > 0 && !strings.contains(strings.to_lower(tree, context.temp_allocator), strings.to_lower(want_label, context.temp_allocator)) {
					matched = false
				}
			}
		}
		if matched do return true, tree, ""
		if time.duration_milliseconds(time.tick_since(deadline)) >= f64(timeout_ms) {
			if len(want_text) > 0 {
				return false, tree, fmt.tprintf("expected text %q did not appear", want_text)
			}
			return false, tree, fmt.tprintf("expected element role=%q name=%q did not appear", want_role, want_label)
		}
		time.sleep(80 * time.Millisecond)
	}
}

@(private = "file")
skills_eval_checks_val :: proc(ctx: ^Mcp_Context, surface, agent: string, v: json.Value, timeout_ms: int) -> (ok: bool, tree_out: string, err_msg: string) {
	#partial switch x in v {
	case json.Object:
		return skills_eval_check(ctx, surface, agent, x, timeout_ms)
	case json.Array:
		for item in x {
			if co, is_o := item.(json.Object); is_o {
				cok, tree, cerr := skills_eval_check(ctx, surface, agent, co, timeout_ms)
				if !cok do return false, tree, cerr
			}
		}
		return true, "", ""
	}
	return true, "", ""
}

@(private = "file")
skills_json_scalar_str :: proc(obj: json.Object, key: string, def := "", allocator := context.temp_allocator) -> string {
	v, ok := obj[key]
	if !ok do return def
	#partial switch x in v {
	case json.String:  return strings.clone(x, allocator)
	case json.Integer: return fmt.aprintf("%d", x, allocator = allocator)
	case json.Float:   return fmt.aprintf("%g", x, allocator = allocator)
	case json.Boolean: return strings.clone(x ? "true" : "false", allocator)
	}
	return def
}

// Translates either an Odin CUA step object OR an old-Diri `{tool, args}` step into an `Action`.
skills_step_to_action :: proc(so: json.Object, allocator := context.temp_allocator) -> (act: Action, has_action: bool, err: string) {
	act, has_action, err = skills_step_to_action_raw(so, allocator)
	if has_action && len(err) == 0 {
		v := parse_action_verify(so, allocator)
		if len(v.verify_state) == 0 && !v.auto_rewind && len(v.state_name) == 0 {
			if av, has_a := so["args"]; has_a {
				if ao, ok_a := av.(json.Object); ok_a {
					v = parse_action_verify(ao, allocator)
				}
			}
		}
		if len(v.verify_state) > 0 || v.auto_rewind || len(v.state_name) > 0 {
			action_set_verify_opts(&act, v)
		}
	}
	return act, has_action, err
}

@(private = "file")
skills_step_to_action_raw :: proc(so: json.Object, allocator := context.temp_allocator) -> (act: Action, has_action: bool, err: string) {
	op := strings.to_lower(jstr(so, "op"), context.temp_allocator)
	src := so
	if len(op) == 0 {
		tool := strings.to_lower(jstr(so, "tool"), context.temp_allocator)
		if len(tool) == 0 do return {}, false, ""
		if av, has_a := so["args"]; has_a {
			if ao, ok_a := av.(json.Object); ok_a do src = ao
		}
		switch tool {
		case "click":        op = "click"
		case "double_click": op = "double_click"
		case "right_click":  op = "right_click"
		case "set_value", "type_text": op = "fill"
		case "clear_value":  op = "clear"
		case "press_key", "hotkey": op = "key"
		case "scroll":       op = "scroll"
		case "scroll_to":    op = "scroll_to"
		case "drag":         op = "drag"
		case "move_cursor":  op = "hover"
		case "set_state":    op = "click"
		case:                op = tool
		}
	}

	role := jstr(src, "role")
	name := jstr(src, "name", jstr(src, "label"))
	nth := max(0, jint(src, "nth", 0))
	spatial := parse_spatial_anchor(src, allocator)

	switch op {
	case "click", "double_click", "right_click":
		_, has_px := src["px"]
		_, has_py := src["py"]
		is_phone := has_px || has_py || strings.equal_fold(jstr(src, "coord_space"), "phone")
		return Act_Click{
			x             = is_phone ? jf32(src, "px", jf32(src, "x", 0.5)) : jf32(src, "x", 0.5),
			y             = is_phone ? jf32(src, "py", jf32(src, "y", 0.5)) : jf32(src, "y", 0.5),
			phone_coords  = is_phone,
			double        = op == "double_click" || jbool(src, "double", false),
			right         = op == "right_click" || jbool(src, "right", false),
			expect_change = jbool(src, "expect_change", false),
			role          = strings.clone(role, allocator),
			name          = strings.clone(name, allocator),
			prompt        = strings.clone(jstr(src, "prompt"), allocator),
			anchor        = strings.clone(jstr(src, "anchor"), allocator),
			relation      = strings.clone(jstr(src, "relation"), allocator),
			target_kind   = strings.clone(jstr(src, "target_kind"), allocator),
			spatial       = spatial,
			nth           = nth,
		}, true, ""
	case "fill", "type":
		txt := skills_json_scalar_str(src, "text", "", context.temp_allocator)
		if len(txt) == 0 do txt = skills_json_scalar_str(src, "value", "", context.temp_allocator)
		return Act_Fill{
			text    = strings.clone(txt, allocator),
			submit  = jbool(src, "submit", false),
			mode    = parse_fill_mode(jstr(src, "mode"), op == "type"),
			role    = strings.clone(role, allocator),
			name    = strings.clone(name, allocator),
			spatial = spatial,
			nth     = nth,
		}, true, ""
	case "clear":
		return Act_Clear{
			role    = strings.clone(role, allocator),
			name    = strings.clone(name, allocator),
			spatial = spatial,
		}, true, ""
	case "hover":
		return Act_Hover{
			x       = jf32(src, "x", 0.5),
			y       = jf32(src, "y", 0.5),
			role    = strings.clone(role, allocator),
			name    = strings.clone(name, allocator),
			spatial = spatial,
		}, true, ""
	case "key", "press":
		k := jstr(src, "key", "Enter")
		mods := parse_mods_value(src)
		if kv, has_keys := src["keys"]; has_keys {
			if karr, ok_k := kv.(json.Array); ok_k {
				for ke in karr {
					ks, is_s := ke.(json.String)
					if !is_s do continue
					switch strings.to_lower(ks, context.temp_allocator) {
					case "shift":              mods |= 1
					case "ctrl", "control":    mods |= 2
					case "alt", "option":      mods |= 4
					case "cmd", "command", "meta": mods |= 8
					case:                      k = ks
					}
				}
			}
		}
		return Act_Key{key = strings.clone(k, allocator), mods = mods}, true, ""
	case "scroll":
		return Act_Scroll{
			dx = jf32(src, "dx", 0),
			dy = jf32(src, "dy", 360),
		}, true, ""
	case "scroll_to", "jump_to":
		return Act_Scroll_To{
			name        = strings.clone(jstr(src, "name", jstr(src, "text", jstr(src, "find"))), allocator),
			direction   = strings.clone(jstr(src, "direction", "down"), allocator),
			max_scrolls = max(0, jint(src, "max_scrolls", 5)),
			use_atlas   = jbool(src, "use_atlas", true),
		}, true, ""
	case "patch_text":
		ft := skills_json_scalar_str(src, "find_text", jstr(src, "find"), context.temp_allocator)
		rt := skills_json_scalar_str(src, "replace_text", jstr(src, "replace"), context.temp_allocator)
		return Act_Patch_Text{
			role         = strings.clone(role, allocator),
			name         = strings.clone(name, allocator),
			find_text    = strings.clone(ft, allocator),
			replace_text = strings.clone(rt, allocator),
			occurrence   = max(0, jint(src, "occurrence", nth)),
			section      = strings.clone(jstr(src, "section"), allocator),
			verify_ocr   = jbool(src, "verify_ocr", false),
			critic       = jbool(src, "critic", false),
			auto_fix     = jbool(src, "auto_fix", false),
		}, true, ""
	case "scroll_to_top":
		return Act_Scroll_To_Top{}, true, ""
	case "harvest_list":
		mp := jint(src, "max_pages", 5)
		if mp <= 0 do mp = 5
		return Act_Harvest_List{
			max_pages = clamp(mp, 1, 15),
			direction = strings.clone(jstr(src, "direction", "down"), allocator),
			stop_text = strings.clone(jstr(src, "stop_text"), allocator),
			into      = strings.clone(jstr(src, "into", jstr(src, "into_pipe")), allocator),
			dedupe_by = strings.clone(jstr(src, "dedupe_by"), allocator),
		}, true, ""
	case "drag":
		return Act_Drag{
			x0          = jf32(src, "x0", 0.3),
			y0          = jf32(src, "y0", 0.5),
			x1          = jf32(src, "x1", 0.7),
			y1          = jf32(src, "y1", 0.5),
			duration_ms = u16(max(20, jint(src, "duration_ms", 200))),
			from_role   = strings.clone(jstr(src, "from_role", role), allocator),
			from_name   = strings.clone(jstr(src, "from_name", name), allocator),
			spatial     = spatial,
			to_role     = strings.clone(jstr(src, "to_role"), allocator),
			to_name     = strings.clone(jstr(src, "to_name"), allocator),
			to_spatial  = parse_drag_dest_anchor(src, allocator),
		}, true, ""
	case "swipe":
		_, has_px0 := src["px0"]
		_, has_py0 := src["py0"]
		_, has_px1 := src["px1"]
		_, has_py1 := src["py1"]
		pcoords := (has_px0 && has_py0 && has_px1 && has_py1) || jstr(src, "coord_space") == "phone"
		no_in := !jbool(src, "inertia", true)
		return Act_Swipe{
			x0           = pcoords && has_px0 ? jf32(src, "px0", 0.5) : jf32(src, "x0", 0.5),
			y0           = pcoords && has_py0 ? jf32(src, "py0", 0.75) : jf32(src, "y0", 0.75),
			x1           = pcoords && has_px1 ? jf32(src, "px1", 0.5) : jf32(src, "x1", 0.5),
			y1           = pcoords && has_py1 ? jf32(src, "py1", 0.25) : jf32(src, "y1", 0.25),
			phone_coords = pcoords,
			no_inertia   = no_in,
			duration_ms  = u16(max(20, jint(src, "duration_ms", no_in ? 260 : 180))),
		}, true, ""
	case "gesture", "pinch", "rotate", "smart_zoom", "smartzoom":
		if ga, ok_g := parse_gesture_action(op, src, allocator); ok_g {
			return ga, true, ""
		}
		return {}, false, "invalid gesture step"
	case "menu":
		p := jstr(src, "path", jstr(src, "text"))
		return Act_Menu{path = strings.clone(p, allocator)}, true, ""
	case "select":
		txt := skills_json_scalar_str(src, "text", "", context.temp_allocator)
		if len(txt) == 0 do txt = skills_json_scalar_str(src, "value", "", context.temp_allocator)
		return Act_Select{
			text    = strings.clone(txt, allocator),
			role    = strings.clone(role, allocator),
			name    = strings.clone(name, allocator),
			spatial = spatial,
			nth     = nth,
		}, true, ""
	case "upload":
		paths := make([dynamic]string, 0, 4, allocator)
		if pv, has_p := src["paths"]; has_p {
			if parr, ok_p := pv.(json.Array); ok_p {
				for pe in parr {
					if ps, ok_s := pe.(json.String); ok_s && len(ps) > 0 {
						append(&paths, strings.clone(ps, allocator))
					}
				}
			}
		}
		return Act_Upload{
			role  = strings.clone(role, allocator),
			name  = strings.clone(name, allocator),
			paths = paths[:],
		}, true, ""
	case "dialog":
		return Act_Dialog{
			accept = jbool(src, "accept", true),
			text   = strings.clone(skills_json_scalar_str(src, "text", "", context.temp_allocator), allocator),
		}, true, ""
	case "wait":
		wt := jstr(src, "text")
		wnt := jstr(src, "not_text", jstr(src, "absent"))
		def_ms := (len(wt) > 0 || len(wnt) > 0) ? 5000 : 120
		return Act_Wait_Idle{
			timeout_ms   = u16(clamp(jint(src, "ms", jint(src, "duration_ms", jint(src, "timeout_ms", def_ms))), 10, 60_000)),
			text         = strings.clone(wt, allocator),
			not_text     = strings.clone(wnt, allocator),
			after_change = jbool(src, "after_change", false),
		}, true, ""
	case "goto":
		return Act_Goto{
			url           = strings.clone(jstr(src, "url", jstr(src, "text")), allocator),
			expect_change = jbool(src, "expect_change", false),
		}, true, ""
	case "back":
		return Act_Goto{
			url           = "back",
			expect_change = jbool(src, "expect_change", false),
		}, true, ""
	case "home":
		return Act_Goto{
			url           = "home",
			expect_change = jbool(src, "expect_change", false),
		}, true, ""
	case "open":
		if app := strings.trim_space(jstr(src, "app")); len(app) > 0 {
			return Act_Goto{
				url           = fmt.aprintf("app:%s", app, allocator = allocator),
				expect_change = jbool(src, "expect_change", false),
			}, true, ""
		}
		return Act_Goto{
			url           = strings.clone(jstr(src, "url", jstr(src, "text")), allocator),
			expect_change = jbool(src, "expect_change", false),
		}, true, ""
	}
	return {}, false, fmt.aprintf("unsupported step op %q", op, allocator = allocator)
}

// Extracts compact non-chrome text from the current surface snapshot for `collect`/`read` steps
// inside zero-LLM skill batches (e.g. harvesting 10-20 creator bios in one tool call).
@(private = "file")
skills_collect_snapshot_text :: proc(
	ctx: ^Mcp_Context,
	surface, agent: string,
	refresh: bool,
	max_chars: int,
	allocator := context.temp_allocator,
) -> string {
	cap_n := max_chars > 0 ? clamp(max_chars, 64, 4096) : 640
	if ext_is_surface(surface) {
		txt, _, err := ext_observe(surface, "snapshot", "", cap_n, allocator, false, 0)
		if len(err) == 0 do return txt
		return ""
	}
	if surface_id_prefix(surface) == "tab" {
		txt, _, err := ab_observe(surface, "snapshot", "", cap_n, allocator, false, 0)
		if len(err) == 0 do return txt
		return ""
	}
	sess := session_find_by_surface(ctx.sm, surface)
	snap := sess != nil ? session_curr_snapshot(sess) : nil
	if refresh || snap == nil || len(snap.nodes) == 0 {
		_, _ = registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, MAX_NODES, context.temp_allocator)
		sess = session_find_by_surface(ctx.sm, surface)
		snap = sess != nil ? session_curr_snapshot(sess) : nil
	}
	if snap == nil do return ""

	is_mirror := surface_id_prefix(surface) == "mirror"
	sb := strings.builder_make(allocator)
	for n in snap.nodes {
		lbl := strings.trim_space(n.label)
		if len(lbl) == 0 do continue
		if is_mirror {
			if strings.equal_fold(lbl, "Home") || strings.equal_fold(lbl, "Rotate Left") || strings.equal_fold(lbl, "App Switcher") do continue
			if n.bounds.y < 0.08 && len(lbl) <= 10 do continue
		}
		if strings.builder_len(sb) > 0 {
			if strings.builder_len(sb) + 3 + len(lbl) > cap_n do break
			strings.write_string(&sb, " | ")
		} else if len(lbl) > cap_n {
			strings.write_string(&sb, lbl[:cap_n])
			break
		}
		strings.write_string(&sb, lbl)
	}
	return strings.to_string(sb)
}

// Runs a skill's optional `recover` sequence after a failed batch item so one bad profile
// (e.g. DMs disabled or private account) never strands the rest of a 50-item batch.
@(private = "file")
skills_run_recover :: proc(ctx: ^Mcp_Context, sk: ^Skill_Record, args: json.Object, surface, agent: string) {
	if len(sk.recover_json) == 0 do return
	rv, rerr := json.parse(transmute([]u8)sk.recover_json, allocator = context.temp_allocator)
	if rerr != .None do return
	rarr, ok_r := rv.(json.Array)
	if !ok_r do return
	for item in rarr {
		sub := skills_substitute_value(item, args, context.temp_allocator)
		ro, is_o := sub.(json.Object)
		if !is_o do continue
		if until := strings.trim_space(jstr(ro, "until")); len(until) > 0 {
			if sess := session_find_by_surface(ctx.sm, surface); sess != nil {
				if snap := session_curr_snapshot(sess); snap != nil {
					if _, matched := snapshot_find_semantic(snap, "", until, 0); matched {
						return
					}
				}
			}
		}
		act, has_act, aerr := skills_step_to_action(ro, context.temp_allocator)
		if len(aerr) == 0 && has_act {
			one := [1]Action{act}
			_ = session_act_batch(ctx.reg, ctx.sm, surface, agent, one[:], false, context.temp_allocator)
		}
	}
}

skills_run_once :: proc(
	ctx: ^Mcp_Context,
	sk: ^Skill_Record,
	args: json.Object,
	reach: Skill_Reach,
	surface: string,
	agent: string,
	fast_batch := false,
	collected_out: ^string = nil,
	harvested_out: ^[dynamic]string = nil,
	collected_fields_out: ^map[string]string = nil,
) -> (ok: bool, fail: Skill_Failure) {
	is_browser := len(surface) > 0 && (ext_is_surface(surface) || surface_id_prefix(surface) == "tab")
	is_mirror := len(surface) > 0 && surface_id_prefix(surface) == "mirror"
	// Desktop surfaces need a fresh AX snapshot for semantic selector resolution; browser tabs
	// resolve selectors live in the DOM, and mirrored iPhone batches reuse a fresh (<2s) snapshot
	// committed by the previous item's wait(text) — saving ~140ms per item!
	need_pre_observe := len(surface) > 0 && !is_browser
	if is_mirror {
		if sess := session_find_by_surface(ctx.sm, surface); sess != nil && sess.seq > 0 {
			if time.diff(sess.last_snap_at, time.now()) < 2 * time.Second {
				need_pre_observe = false
			}
		}
	}
	if need_pre_observe {
		_, oerr := registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, 120, context.temp_allocator, "", false)
		if len(oerr) > 0 {
			return false, Skill_Failure{part = "precondition", index = 0, code = "observe_failed", message = oerr}
		}
	}

	// Per-run variables map initialized from skill `args`; steps with `as` (`read`/`collect`/`handoff`)
	// populate this map so subsequent steps on other surfaces can reference `{<as>}` with 0 LLM calls.
	run_vars := make(json.Object, len(args) + 4, context.temp_allocator)
	for k, v in args do run_vars[k] = v

	// 1. Preconditions
	if len(sk.preconditions_json) > 0 {
		if pv, perr := json.parse(transmute([]u8)sk.preconditions_json, allocator = context.temp_allocator); perr == .None {
			if parr, ok_p := pv.(json.Array); ok_p {
				for item, i in parr {
					sub := skills_substitute_value(item, run_vars, context.temp_allocator)
					if co, is_o := sub.(json.Object); is_o {
						chk_surf := surface
						if raw_cs := strings.trim_space(jstr(co, "surface")); len(raw_cs) > 0 {
							if rcs, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_cs, context.temp_allocator); rok {
								chk_surf = rcs
							} else {
								return false, Skill_Failure{part = "precondition", index = i, phase = "wait_for", code = "surface_not_found", message = rerr}
							}
						}
						cok, tree, cerr := skills_eval_check(ctx, chk_surf, agent, co, jint(co, "timeout_ms", 2500))
						if !cok {
							return false, Skill_Failure{part = "precondition", index = i, phase = "wait_for", code = "precondition_failed", message = cerr, window_tree = tree}
						}
					}
				}
			}
		}
	}

	// 2. Steps — coalesce consecutive pure action steps into one atomic batch for maximum speed!
	sv, serr := json.parse(transmute([]u8)sk.steps_json, allocator = context.temp_allocator)
	if serr != .None {
		return false, Skill_Failure{part = "step", index = 0, code = "corrupt_skill", message = "could not parse skill steps"}
	}
	sarr, ok_s := sv.(json.Array)
	if !ok_s {
		return false, Skill_Failure{part = "step", index = 0, code = "corrupt_skill", message = "skill steps is not an array"}
	}
	limit := reach == .Until_Last ? max(0, len(sarr) - 1) : len(sarr)

	batch := make([dynamic]Action, 0, limit, context.temp_allocator)
	batch_json := make([dynamic]string, 0, limit, context.temp_allocator)
	batch_start := 0
	flush_batch :: proc(
		ctx: ^Mcp_Context,
		surface, agent: string,
		batch: ^[dynamic]Action,
		batch_json: ^[dynamic]string,
		start_idx: int,
		fast_batch: bool,
		skip_observe := false,
		harvested_out: ^[dynamic]string = nil,
	) -> (ok: bool, fail: Skill_Failure) {
		if len(batch) == 0 do return true, {}
		n := len(batch)
		if ext_is_surface(surface) {
			jsb := strings.builder_make(context.temp_allocator)
			strings.write_byte(&jsb, '[')
			for s, bi in batch_json {
				if bi > 0 do strings.write_byte(&jsb, ',')
				strings.write_string(&jsb, s)
			}
			strings.write_byte(&jsb, ']')
			txt, err := ext_act(surface, strings.to_string(jsb), "", 0, context.temp_allocator, fast_batch)
			clear(batch)
			clear(batch_json)
			if len(err) > 0 {
				return false, Skill_Failure{part = "step", index = start_idx, phase = "act", code = "action_failed", message = err}
			}
			if idx_stop := strings.index(txt, "\nstopped: "); idx_stop >= 0 {
				rest := txt[idx_stop + 10:]
				if nl := strings.index_byte(rest, '\n'); nl >= 0 do rest = rest[:nl]
				return false, Skill_Failure{part = "step", index = start_idx, phase = "act", code = "action_failed", message = rest}
			}
			return true, {}
		}
		if surface_id_prefix(surface) == "tab" {
			sess, lerr := session_acquire(ctx.sm, surface, agent)
			if len(lerr) > 0 {
				clear(batch); clear(batch_json)
				return false, Skill_Failure{part = "step", index = start_idx, phase = "act", code = "lease_failed", message = lerr}
			}
			txt, err := ab_act(surface, batch[:], "", 0, context.temp_allocator, ctx.sm, sess, fast_batch)
			clear(batch)
			clear(batch_json)
			if len(err) > 0 {
				return false, Skill_Failure{part = "step", index = start_idx, phase = "act", code = "action_failed", message = err}
			}
			if idx_stop := strings.index(txt, "\nstopped: "); idx_stop >= 0 {
				rest := txt[idx_stop + 10:]
				if nl := strings.index_byte(rest, '\n'); nl >= 0 do rest = rest[:nl]
				return false, Skill_Failure{part = "step", index = start_idx, phase = "act", code = "action_failed", message = rest}
			}
			return true, {}
		}
		rep := session_act_batch(ctx.reg, ctx.sm, surface, agent, batch[:], false, context.temp_allocator, skip_observe)
		if harvested_out != nil {
			for row in rep.harvested {
				append(harvested_out, strings.clone(row, harvested_out.allocator))
			}
		}
		clear(batch)
		clear(batch_json)
		if len(rep.error_msg) > 0 || rep.executed < n {
			return false, Skill_Failure{
				part           = "step",
				index          = rep.ood_detected ? start_idx + max(0, rep.executed - 1) : start_idx + rep.executed,
				phase          = rep.ood_detected ? "verify_state" : "act",
				code           = rep.ood_detected ? "ood_detected" : "action_failed",
				message        = len(rep.error_msg) > 0 ? rep.error_msg : "action did not execute",
				ood_detected   = rep.ood_detected,
				rewound        = rep.rewound,
				observed_state = rep.observed_state,
				state_sim      = rep.state_sim,
			}
		}
		return true, {}
	}

	batch_surface := surface
	for i := 0; i < limit; i += 1 {
		sub := skills_substitute_value(sarr[i], run_vars, context.temp_allocator)
		so, is_o := sub.(json.Object)
		if !is_o {
			return false, Skill_Failure{part = "step", index = i, code = "invalid_step", message = "step is not an object"}
		}

		// Optional per-step cross-device surface override ("phone", "mac:Numbers", "web:...", or explicit surface ID).
		step_surface := surface
		if raw_s := strings.trim_space(jstr(so, "surface")); len(raw_s) > 0 {
			rs, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_s, context.temp_allocator)
			if !rok {
				if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
				return false, Skill_Failure{part = "step", index = i, phase = "act", code = "surface_not_found", message = rerr}
			}
			step_surface = rs
		}
		if len(batch) > 0 && step_surface != batch_surface {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			batch_surface = step_surface
		} else if len(batch) == 0 {
			batch_surface = step_surface
		}

		timeout_ms := jint(so, "timeout_ms", 2500)
		wf, has_wf := so["wait_for"]
		ex, has_ex := so["expect"]

		if has_wf {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, false, harvested_out); !bok do return false, bfail
			cok, tree, cerr := skills_eval_checks_val(ctx, step_surface, agent, wf, timeout_ms)
			if !cok {
				return false, Skill_Failure{part = "step", index = i, phase = "wait_for", code = "wait_for_timeout", message = cerr, window_tree = tree}
			}
		}

		op_lc := strings.to_lower(strings.trim_space(jstr(so, "op")), context.temp_allocator)
		if op_lc == "pipe" {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			_, perr := pipe_exec_act_op(so, context.temp_allocator)
			if len(perr) > 0 && !jbool(so, "optional", false) {
				return false, Skill_Failure{part = "step", index = i, phase = "act", code = "pipe_failed", message = perr}
			}
			continue
		}
		if op_lc == "watch" {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			wargs := so
			if len(jstr(so, "surface")) == 0 && len(step_surface) > 0 && len(jstr(so, "watch_id")) == 0 {
				wcopy := make(json.Object, len(so) + 2, context.temp_allocator)
				for wk, wv in so do wcopy[wk] = wv
				wcopy["surface"] = json.String(step_surface)
				if _, has_act := wcopy["action"]; !has_act do wcopy["action"] = json.String("wait")
				wargs = wcopy
			}
			wres, werr := watch_dispatch_mcp(ctx, wargs, context.temp_allocator)
			if werr {
				if !jbool(so, "optional", false) {
					return false, Skill_Failure{part = "step", index = i, phase = "act", code = "watch_failed", message = wres}
				}
			} else {
				if as_key := strings.trim_space(jstr(so, "as", jstr(so, "label"))); len(as_key) > 0 {
					val_s := wres
					if pv, perr := json.parse(transmute([]u8)wres, allocator = context.temp_allocator); perr == .None {
						if po, ok_p := pv.(json.Object); ok_p {
							if nt := jstr(po, "new_text"); len(nt) > 0 do val_s = nt
						}
					}
					run_vars[as_key] = json.String(val_s)
					if collected_fields_out != nil do collected_fields_out^[as_key] = val_s
				}
			}
			continue
		}
		if op_lc == "stream" {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			sargs := so
			if (len(jstr(so, "surface")) == 0 && len(step_surface) > 0 && len(jstr(so, "stream_id")) == 0) || len(jstr(so, "action")) == 0 {
				scopy := make(json.Object, len(so) + 2, context.temp_allocator)
				for sk, sv in so do scopy[sk] = sv
				if len(jstr(scopy, "surface")) == 0 && len(step_surface) > 0 && len(jstr(scopy, "stream_id")) == 0 {
					scopy["surface"] = json.String(step_surface)
				}
				if _, has_act := scopy["action"]; !has_act do scopy["action"] = json.String("start")
				sargs = scopy
			}
			sres, serr := stream_dispatch_mcp(ctx, sargs, context.temp_allocator)
			if serr {
				if !jbool(so, "optional", false) {
					return false, Skill_Failure{part = "step", index = i, phase = "act", code = "stream_failed", message = sres}
				}
			} else {
				if as_key := strings.trim_space(jstr(so, "as", jstr(so, "label"))); len(as_key) > 0 {
					run_vars[as_key] = json.String(sres)
					if collected_fields_out != nil do collected_fields_out^[as_key] = sres
				}
			}
			continue
		}
		if op_lc == "handoff" || op_lc == "continuity" {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			ho, herr := continuity_exec_handoff(ctx, so, step_surface, agent, context.temp_allocator)
			if len(herr) > 0 {
				if !jbool(so, "optional", false) {
					return false, Skill_Failure{part = "step", index = i, phase = "act", code = "handoff_failed", message = herr}
				}
			} else if len(ho.extracted_value) > 0 {
				if as_key := strings.trim_space(jstr(so, "as")); len(as_key) > 0 {
					run_vars[as_key] = json.String(ho.extracted_value)
					if collected_fields_out != nil {
						collected_fields_out^[as_key] = ho.extracted_value
					}
				}
				if collected_out != nil {
					if len(collected_out^) > 0 {
						collected_out^ = fmt.tprintf("%s\n%s", collected_out^, ho.extracted_value)
					} else {
						collected_out^ = ho.extracted_value
					}
				}
			}
			if has_ex {
				ex_surf := len(ho.resolved_to) > 0 ? ho.resolved_to : step_surface
				cok, tree, cerr := skills_eval_checks_val(ctx, ex_surf, agent, ex, jint(so, "timeout_ms", 1500))
				if !cok {
					return false, Skill_Failure{part = "step", index = i, phase = "expect", code = "expect_failed", message = cerr, window_tree = tree}
				}
			}
			continue
		}
		if op_lc == "collect" || op_lc == "read" {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
			ext_k := strings.trim_space(jstr(so, "extract"))
			r_into := strings.trim_space(jstr(so, "into", jstr(so, "into_pipe")))
			as_key := strings.trim_space(jstr(so, "as", jstr(so, "label")))
			want_read := collected_out != nil || collected_fields_out != nil || len(r_into) > 0 || len(as_key) > 0 || len(ext_k) > 0
			if want_read {
				txt := ""
				if len(ext_k) > 0 && !ext_is_surface(step_surface) && surface_id_prefix(step_surface) != "tab" {
					_, oerr := registry_observe(ctx.reg, ctx.sm, step_surface, agent, .Tree, MAX_NODES, context.temp_allocator)
					if len(oerr) == 0 {
						if sess := session_find_by_surface(ctx.sm, step_surface); sess != nil {
							if er, eok := continuity_extract_from_snapshot(ext_k, session_curr_snapshot(sess), context.temp_allocator); eok {
								txt = er.primary
							}
						}
					}
					if len(txt) == 0 && !jbool(so, "optional", false) {
						return false, Skill_Failure{part = "step", index = i, phase = "act", code = "extract_failed", message = fmt.tprintf("extract %q found no match on %s", ext_k, step_surface)}
					}
				} else {
					txt = skills_collect_snapshot_text(ctx, step_surface, agent, jbool(so, "refresh", step_surface != surface), jint(so, "max_chars", 640), context.temp_allocator)
					if len(ext_k) > 0 {
						if er, eok := continuity_extract(ext_k, txt, context.temp_allocator); eok {
							txt = er.primary
						} else if !jbool(so, "optional", false) {
							return false, Skill_Failure{part = "step", index = i, phase = "act", code = "extract_failed", message = fmt.tprintf("extract %q found no match on %s", ext_k, step_surface)}
						} else {
							txt = ""
						}
					}
				}
				if len(txt) > 0 {
					if len(as_key) > 0 {
						run_vars[as_key] = json.String(txt)
					}
					if collected_out != nil {
						if len(collected_out^) > 0 {
							collected_out^ = fmt.tprintf("%s\n%s", collected_out^, txt)
						} else {
							collected_out^ = txt
						}
					}
					if collected_fields_out != nil {
						eff_as := len(as_key) > 0 ? as_key : "collected"
						if prev, exists := collected_fields_out^[eff_as]; exists && len(prev) > 0 {
							collected_fields_out^[eff_as] = fmt.tprintf("%s\n%s", prev, txt)
						} else {
							collected_fields_out^[eff_as] = txt
						}
					}
					if len(r_into) > 0 {
						prow := make(Pipe_Row, 4, context.temp_allocator)
						col := len(as_key) > 0 ? as_key : "value"
						prow[col] = txt
						merge_k := strings.trim_space(jstr(so, "merge_key"))
						key_v := jstr(so, "key_value")
						dedupe_k := strings.trim_space(jstr(so, "dedupe_by"))
						if len(merge_k) > 0 && len(key_v) > 0 do prow[merge_k] = key_v
						perr := ""
						if len(merge_k) > 0 {
							_, _, perr = pipe_upsert(r_into, prow, merge_k)
						} else {
							one := [1]Pipe_Row{prow}
							_, _, perr = pipe_append(r_into, one[:], dedupe_k)
						}
						if len(perr) > 0 && !jbool(so, "optional", false) {
							return false, Skill_Failure{part = "step", index = i, phase = "act", code = "pipe_failed", message = perr}
						}
					}
				}
			}
			if has_ex {
				cok, tree, cerr := skills_eval_checks_val(ctx, step_surface, agent, ex, jint(so, "timeout_ms", 1500))
				if !cok {
					return false, Skill_Failure{part = "step", index = i, phase = "expect", code = "expect_failed", message = cerr, window_tree = tree}
				}
			}
			continue
		}

		act, has_act, aerr := skills_step_to_action(so, context.temp_allocator)
		if len(aerr) > 0 {
			return false, Skill_Failure{part = "step", index = i, phase = "act", code = "invalid_step", message = aerr}
		}
		if has_act {
			if len(step_surface) == 0 {
				return false, Skill_Failure{part = "step", index = i, phase = "act", code = "surface_not_found", message = "step requires a surface override or app target surface"}
			}
			fb_val, has_fb := so["fallback"]
			if jbool(so, "optional", false) {
				// Optional skill step (e.g. dismiss popups or check a button that may not exist):
				// flush preceding required steps, then run isolated and ignore failures cleanly.
				if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
				opt_batch := [1]Action{act}
				opt_rep := session_act_batch(ctx.reg, ctx.sm, step_surface, agent, opt_batch[:], false, context.temp_allocator, true)
				if harvested_out != nil {
					for row in opt_rep.harvested do append(harvested_out, strings.clone(row, harvested_out.allocator))
				}
			} else if has_fb {
				// Step with explicit `fallback` (single action object OR array of actions, e.g.
				// click "Mensaje..." falling back to phone-relative px/py + Cmd+A + Backspace
				// when a creator already has an older unsent draft).
				if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, true, harvested_out); !bok do return false, bfail
				pri_batch := [1]Action{act}
				pri_rep := session_act_batch(ctx.reg, ctx.sm, step_surface, agent, pri_batch[:], false, context.temp_allocator, true)
				if harvested_out != nil {
					for row in pri_rep.harvested do append(harvested_out, strings.clone(row, harvested_out.allocator))
				}
				if len(pri_rep.error_msg) > 0 || pri_rep.executed == 0 {
					fb_acts := make([dynamic]Action, 0, 4, context.temp_allocator)
					switch fb in fb_val {
					case json.Object:
						fa, fhas, ferr := skills_step_to_action(fb, context.temp_allocator)
						if len(ferr) == 0 && fhas do append(&fb_acts, fa)
					case json.Array:
						for fe in fb {
							if fo, is_fo := fe.(json.Object); is_fo {
								fa, fhas, ferr := skills_step_to_action(fo, context.temp_allocator)
								if len(ferr) == 0 && fhas do append(&fb_acts, fa)
							}
						}
					case json.Null, json.Integer, json.Float, json.Boolean, json.String:
					}
					if len(fb_acts) == 0 {
						return false, Skill_Failure{part = "step", index = i, phase = "act", code = "action_failed", message = len(pri_rep.error_msg) > 0 ? pri_rep.error_msg : "action failed"}
					}
					fb_rep := session_act_batch(ctx.reg, ctx.sm, step_surface, agent, fb_acts[:], false, context.temp_allocator, true)
					if len(fb_rep.error_msg) > 0 || fb_rep.executed < len(fb_acts) {
						return false, Skill_Failure{part = "step", index = i, phase = "act", code = "action_failed", message = len(fb_rep.error_msg) > 0 ? fb_rep.error_msg : "fallback action failed"}
					}
				}
			} else {
				if len(batch) == 0 {
					batch_start = i
					batch_surface = step_surface
				}
				append(&batch, act)
				append(&batch_json, skills_marshal_value(sub, context.temp_allocator))
			}
		}

		if has_ex {
			if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, false, false, harvested_out); !bok do return false, bfail
			cok, tree, cerr := skills_eval_checks_val(ctx, step_surface, agent, ex, jint(so, "timeout_ms", 1500))
			if !cok {
				return false, Skill_Failure{part = "step", index = i, phase = "expect", code = "expect_failed", message = cerr, window_tree = tree}
			}
			if sname := strings.trim_space(jstr(so, "state_name")); len(sname) > 0 && reflex_sidecar_daemon_listening() {
				if sinfo, sfound := registry_resolve_surface(ctx.reg, ctx.sm, step_surface, context.temp_allocator); sfound && sinfo.window_id != 0 {
					_ = reflex_sidecar_state_learn(sinfo.window_id, sinfo.pid, sk.app.bundle_id, sname, "", jstr(so, "op", "expect"))
				}
			}
		}
	}
	batch_is_mirror := len(batch_surface) > 0 && surface_id_prefix(batch_surface) == "mirror"
	if bok, bfail := flush_batch(ctx, batch_surface, agent, &batch, &batch_json, batch_start, fast_batch, fast_batch && batch_is_mirror, harvested_out); !bok do return false, bfail

	// 3. Postconditions (Full reach only)
	if reach == .Full && len(sk.postconditions_json) > 0 {
		if pv, perr := json.parse(transmute([]u8)sk.postconditions_json, allocator = context.temp_allocator); perr == .None {
			if parr, ok_p := pv.(json.Array); ok_p {
				for item, i in parr {
					sub := skills_substitute_value(item, run_vars, context.temp_allocator)
					if co, is_o := sub.(json.Object); is_o {
						chk_surf := surface
						if raw_cs := strings.trim_space(jstr(co, "surface")); len(raw_cs) > 0 {
							if rcs, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_cs, context.temp_allocator); rok {
								chk_surf = rcs
							} else {
								return false, Skill_Failure{part = "postcondition", index = i, phase = "expect", code = "surface_not_found", message = rerr}
							}
						}
						cok, tree, cerr := skills_eval_check(ctx, chk_surf, agent, co, jint(co, "timeout_ms", 1500))
						if !cok {
							return false, Skill_Failure{part = "postcondition", index = i, phase = "expect", code = "postcondition_failed", message = cerr, window_tree = tree}
						}
					}
				}
			}
		}
	}

	return true, {}
}

@(private = "file")
skills_failure_report_json :: proc(
	ctx: ^Mcp_Context,
	sk: ^Skill_Record,
	fail: Skill_Failure,
	surface, agent: string,
	saved_false: bool,
	drift_msg: string,
	duration_ms: u64,
	allocator := context.temp_allocator,
) -> string {
	tree := fail.window_tree
	if len(tree) == 0 && len(surface) > 0 {
		t, terr := registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, 120, context.temp_allocator, "", false)
		if len(terr) == 0 do tree = t
	}
	if len(tree) > SKILL_FAIL_TREE_CAP {
		tree = fmt.tprintf("%s\n... (cut; read the window with cua_observe for the rest)", tree[:SKILL_FAIL_TREE_CAP])
	}

	// Pull failing step intent & raw step JSON if possible.
	intent := ""
	step_raw := "null"
	src_json := sk.steps_json
	if fail.part == "precondition" do src_json = sk.preconditions_json
	if fail.part == "postcondition" do src_json = sk.postconditions_json
	if len(src_json) > 0 {
		if pv, perr := json.parse(transmute([]u8)src_json, allocator = context.temp_allocator); perr == .None {
			if parr, ok_p := pv.(json.Array); ok_p && fail.index >= 0 && fail.index < len(parr) {
				step_raw = skills_marshal_value(parr[fail.index], context.temp_allocator)
				if so, ok_o := parr[fail.index].(json.Object); ok_o {
					intent = jstr(so, "intent")
				}
			}
		}
	}

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ok":false`)
	if saved_false do strings.write_string(&sb, `,"saved":false`)
	strings.write_string(&sb, `,"skill":`)
	write_json_string(&sb, sk.name)
	fmt.sbprintf(&sb, `,"version":%d,"goal":`, sk.version)
	write_json_string(&sb, sk.goal)
	strings.write_string(&sb, `,"failed":`)
	write_json_string(&sb, fail.part)
	fmt.sbprintf(&sb, `,"failed_step":%d`, fail.index)
	if len(fail.phase) > 0 {
		strings.write_string(&sb, `,"phase":`)
		write_json_string(&sb, fail.phase)
	}
	if len(intent) > 0 {
		strings.write_string(&sb, `,"intent":`)
		write_json_string(&sb, intent)
	}
	strings.write_string(&sb, `,"step":`)
	strings.write_string(&sb, step_raw)
	if len(fail.code) > 0 {
		strings.write_string(&sb, `,"driver_code":`)
		write_json_string(&sb, fail.code)
	}
	strings.write_string(&sb, `,"driver_error":`)
	write_json_string(&sb, fail.message)
	if fail.ood_detected do strings.write_string(&sb, `,"ood_detected":true`)
	if fail.rewound do strings.write_string(&sb, `,"rewound":true`)
	if len(fail.observed_state) > 0 {
		strings.write_string(&sb, `,"observed_state":`)
		write_json_string(&sb, fail.observed_state)
		fmt.sbprintf(&sb, `,"state_sim":%.3f`, fail.state_sim)
	}
	strings.write_string(&sb, `,"status":`)
	write_json_string(&sb, skill_status_str(sk.status))
	fmt.sbprintf(&sb, `,"consecutive_failures":%d,"duration_ms":%d`, sk.stats.consecutive_failures, duration_ms)
	if len(drift_msg) > 0 {
		strings.write_string(&sb, `,"drift":`)
		write_json_string(&sb, drift_msg)
	}
	strings.write_string(&sb, `,"window":{"surface":`)
	write_json_string(&sb, surface)
	strings.write_string(&sb, `,"tree":`)
	write_json_string(&sb, tree)
	strings.write_string(&sb, `},"saved_skill":{"name":`)
	write_json_string(&sb, sk.name)
	strings.write_string(&sb, `,"app":{"bundle_id":`)
	write_json_string(&sb, sk.app.bundle_id)
	strings.write_string(&sb, `,"name":`)
	write_json_string(&sb, sk.app.name)
	strings.write_string(&sb, `},"goal":`)
	write_json_string(&sb, sk.goal)
	strings.write_string(&sb, `,"params":[`)
	for p, i in sk.params {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		write_json_string(&sb, p.name)
		strings.write_string(&sb, `,"type":`)
		write_json_string(&sb, skill_param_kind_str(p.kind))
		strings.write_string(&sb, `,"description":`)
		write_json_string(&sb, p.description)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"steps":`)
	strings.write_string(&sb, sk.steps_json)
	if len(sk.preconditions_json) > 0 {
		strings.write_string(&sb, `,"preconditions":`)
		strings.write_string(&sb, sk.preconditions_json)
	}
	if len(sk.postconditions_json) > 0 {
		strings.write_string(&sb, `,"postconditions":`)
		strings.write_string(&sb, sk.postconditions_json)
	}
	if len(sk.recover_json) > 0 {
		strings.write_string(&sb, `,"recover":`)
		strings.write_string(&sb, sk.recover_json)
	}
	strings.write_string(&sb, `,"destructive":`)
	strings.write_string(&sb, sk.destructive ? "true" : "false")
	strings.write_string(&sb, `},"repair":`)
	if saved_false {
		write_json_string(&sb, "Verification replayed the skill with example_args and it failed here, so nothing was saved. Fix the step (selector, a wait_for/expect, or the order) and call cua_skills save again.")
	} else {
		write_json_string(&sb, "Fix the step(s) (look at the window with cua_observe if needed) and call cua_skills save with the corrected saved_skill and example_args; that verifies and bumps the version. If it failed because this account lacks permission or the data differs, not because the app changed, don't overwrite the skill.")
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// ── MCP Tool Dispatch: `cua_skills` ──────────────────────────────────────────

skills_dispatch :: proc(ctx: ^Mcp_Context, args: json.Object, allocator := context.allocator) -> (payload: string, is_error: bool) {
	if ctx.skills == nil {
		return strings.clone("skills engine not initialized", allocator), true
	}
	eng := ctx.skills
	skills_maybe_migrate_old_diri(eng)
	action := strings.to_lower(strings.trim_space(jstr(args, "action")), context.temp_allocator)
	agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)

	switch action {
	case "list":
		return skills_action_list(eng, jstr(args, "app"), allocator)
	case "summary":
		return skills_action_summary(eng, allocator), false
	case "learn":
		return skills_action_learn(ctx, args, allocator)
	case "trace":
		return skills_action_trace(eng, allocator)
	case "abandon":
		was := eng.learning.active
		skills_learning_clear(&eng.learning)
		return fmt.aprintf(`{{"abandoned":%s}}`, was ? "true" : "false", allocator = allocator), false
	case "detected":
		return skills_action_detected(eng, allocator)
	case "save_detected":
		return skills_action_save_detected(ctx, args, agent, allocator)
	case "save":
		return skills_action_save(ctx, args, agent, allocator)
	case "run":
		return skills_action_run(ctx, args, agent, allocator)
	case "forget":
		return skills_action_forget(eng, args, allocator)
	case "history":
		return skills_action_history(eng, args, allocator)
	case "rollback":
		return skills_action_rollback(eng, args, allocator)
	case "policy_run":
		return skills_action_policy_run(ctx, args, allocator)
	}
	return fmt.aprintf("unknown action %q; use list, summary, learn, trace, detected, save_detected, save, run, policy_run, forget, history, rollback or abandon", action, allocator = allocator), true
}

// Dispatches a compiled zero-LLM visual-motor policy to the optional Apple Silicon
// `diri-reflex` sidecar over the Unix socket boundary (`reflex.policy_run`).
@(private = "file")
skills_action_policy_run :: proc(ctx: ^Mcp_Context, args: json.Object, allocator := context.allocator) -> (string, bool) {
	pol_v, has_pol := args["policy"]
	if !has_pol {
		return strings.clone("policy_run requires a `policy` object", allocator), true
	}
	pol_bytes, merr := json.marshal(pol_v, allocator = context.temp_allocator)
	if merr != nil {
		return strings.clone("failed to serialize policy", allocator), true
	}
	items_json := ""
	if iv, has_i := args["items"]; has_i {
		if ib, ierr := json.marshal(iv, allocator = context.temp_allocator); ierr == nil {
			items_json = string(ib)
		}
	}
	wid: u32 = u32(max(0, jint(args, "window_id", 0)))
	pid: i32 = i32(max(0, jint(args, "pid", 0)))
	if wid == 0 {
		surf := mcp_resolve_surface_arg(ctx, args)
		if len(surf) > 0 {
			if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surf, context.temp_allocator); found {
				wid = info.window_id
				pid = info.pid
			}
		}
	}
	resp, ok := reflex_sidecar_policy_run(wid, pid, string(pol_bytes), items_json, allocator)
	if !ok {
		return strings.clone("reflex sidecar unavailable for policy_run (requires Apple Silicon + diri-reflex)", allocator), true
	}
	return resp, false
}

@(private = "file")
skills_action_list :: proc(eng: ^Skill_Engine, app_filter: string, allocator := context.allocator) -> (string, bool) {
	only := ""
	if len(app_filter) > 0 {
		bid, ok := skills_stored_app(eng, app_filter, context.temp_allocator)
		if !ok do return fmt.aprintf("computer_skill_not_found: no skills for app %q", app_filter, allocator = allocator), true
		only = bid
	}
	apps := skills_store_list_apps(eng, context.temp_allocator)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"apps":[`)
	emitted := 0
	for bid in apps {
		if len(only) > 0 && bid != only do continue
		names := skills_store_list_names(eng, bid, context.temp_allocator)
		if len(names) == 0 do continue
		meta, mok := skills_store_load_app_meta(eng, bid, context.temp_allocator)
		aname := mok && len(meta.name) > 0 ? meta.name : bid
		if emitted > 0 do strings.write_byte(&sb, ',')
		emitted += 1
		strings.write_string(&sb, `{"bundle_id":`)
		write_json_string(&sb, bid)
		strings.write_string(&sb, `,"name":`)
		write_json_string(&sb, aname)
		strings.write_string(&sb, `,"skills":[`)
		sc := 0
		for nm in names {
			sk, sok := skills_store_load(eng, bid, nm, 0, context.temp_allocator)
			if !sok do continue
			if sc > 0 do strings.write_byte(&sb, ',')
			sc += 1
			strings.write_string(&sb, `{"name":`)
			write_json_string(&sb, sk.name)
			strings.write_string(&sb, `,"goal":`)
			write_json_string(&sb, sk.goal)
			strings.write_string(&sb, `,"params":[`)
			for p, pi in sk.params {
				if pi > 0 do strings.write_byte(&sb, ',')
				strings.write_string(&sb, `{"name":`)
				write_json_string(&sb, p.name)
				strings.write_string(&sb, `,"type":`)
				write_json_string(&sb, skill_param_kind_str(p.kind))
				strings.write_string(&sb, `,"description":`)
				write_json_string(&sb, p.description)
				strings.write_byte(&sb, '}')
			}
			strings.write_string(&sb, `],"status":`)
			write_json_string(&sb, skill_status_str(sk.status))
			fmt.sbprintf(&sb, `,"version":%d,"destructive":%s,"steps":%d`, sk.version, sk.destructive ? "true" : "false", sk.step_count)
			if len(sk.app_version) > 0 {
				strings.write_string(&sb, `,"app_version":`)
				write_json_string(&sb, sk.app_version)
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, `],"hint":`)
	if emitted == 0 {
		write_json_string(&sb, "No skills yet. For a task you'll repeat, call cua_skills {action:\"learn\", app, goal}, do it once with cua_open/cua_act, then trace and save.")
	} else {
		write_json_string(&sb, "cua_skills {action:\"run\", app, skill, args} replays one with zero model calls (args_list for up to 50 items). A broken or unverified skill may need repair: run it, read the failure, fix the steps, save.")
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_summary :: proc(eng: ^Skill_Engine, allocator := context.allocator) -> string {
	apps := skills_store_list_apps(eng, context.temp_allocator)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"apps":[`)
	emitted := 0
	for bid in apps {
		names := skills_store_list_names(eng, bid, context.temp_allocator)
		if len(names) == 0 do continue
		meta, mok := skills_store_load_app_meta(eng, bid, context.temp_allocator)
		aname := mok && len(meta.name) > 0 ? meta.name : bid
		if emitted > 0 do strings.write_byte(&sb, ',')
		emitted += 1
		strings.write_string(&sb, `{"bundle_id":`)
		write_json_string(&sb, bid)
		strings.write_string(&sb, `,"name":`)
		write_json_string(&sb, aname)
		strings.write_string(&sb, `,"skills":[`)
		sc := 0
		for nm in names {
			sk, sok := skills_store_load(eng, bid, nm, 0, context.temp_allocator)
			if !sok do continue
			if sc > 0 do strings.write_byte(&sb, ',')
			sc += 1
			strings.write_string(&sb, `{"name":`)
			write_json_string(&sb, sk.name)
			strings.write_string(&sb, `,"goal":`)
			write_json_string(&sb, sk.goal)
			strings.write_string(&sb, `,"params":[`)
			for p, pi in sk.params {
				if pi > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, p.name)
			}
			strings.write_string(&sb, `],"status":`)
			write_json_string(&sb, skill_status_str(sk.status))
			fmt.sbprintf(&sb, `,"version":%d,"destructive":%s,"runs":%d`, sk.version, sk.destructive ? "true" : "false", sk.stats.runs)
			if len(sk.app_version) > 0 {
				strings.write_string(&sb, `,"app_version":`)
				write_json_string(&sb, sk.app_version)
			}
			if sk.stats.has_last_ok do fmt.sbprintf(&sb, `,"last_ok_at":%d`, sk.stats.last_ok_at)
			if sk.stats.has_last_run do fmt.sbprintf(&sb, `,"last_run_at":%d`, sk.stats.last_run_at)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
skills_action_learn :: proc(ctx: ^Mcp_Context, args: json.Object, allocator := context.allocator) -> (string, bool) {
	app_q := strings.trim_space(jstr(args, "app"))
	goal := strings.trim_space(jstr(args, "goal"))
	if len(app_q) == 0 do return strings.clone("computer_skill_invalid: missing app", allocator), true
	if len(goal) == 0 do return strings.clone("computer_skill_invalid: missing goal", allocator), true

	ref, rok, rerr := skills_resolve_app(ctx, app_q, context.temp_allocator)
	if !rok do return fmt.aprintf("computer_skill_not_found: %s", rerr, allocator = allocator), true

	eng := ctx.skills
	skills_learning_clear(&eng.learning)
	eng.learning.active = true
	eng.learning.app = Skill_App_Ref{bundle_id = strings.clone(ref.bundle_id), name = strings.clone(ref.name)}
	eng.learning.goal = strings.clone(goal)
	eng.learning.started = time.tick_now()
	eng.learning.rows = make([dynamic]Skill_Rec_Row, 0, 64)
	eng.learning.entries = make([dynamic]Skill_Rec_Entry, 0, 16)

	existing := skills_store_list_names(eng, ref.bundle_id, context.temp_allocator)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"learning":true,"app":{"bundle_id":`)
	write_json_string(&sb, ref.bundle_id)
	strings.write_string(&sb, `,"name":`)
	write_json_string(&sb, ref.name)
	strings.write_string(&sb, `},"goal":`)
	write_json_string(&sb, goal)
	strings.write_string(&sb, `,"existing_skills":[`)
	for ex, i in existing {
		if i > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, ex)
	}
	strings.write_string(&sb, `],"next":"Do the task once now with cua_open / cua_observe / cua_act as you normally would. Only successful actions are recorded; reads are not. Use real example values for anything that varies. Then call cua_skills {action:\"trace\"}, parameterize the draft into a skill, and call cua_skills {action:\"save\"} with example_args."}`)
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_trace :: proc(eng: ^Skill_Engine, allocator := context.allocator) -> (string, bool) {
	if !eng.learning.active {
		return strings.clone("computer_skill_invalid: this session is not learning; call learn {app, goal} first", allocator), true
	}
	l := &eng.learning
	elapsed := u64(time.duration_milliseconds(time.tick_since(l.started)))
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"app":{"bundle_id":`)
	write_json_string(&sb, l.app.bundle_id)
	strings.write_string(&sb, `,"name":`)
	write_json_string(&sb, l.app.name)
	strings.write_string(&sb, `},"goal":`)
	write_json_string(&sb, l.goal)
	strings.write_string(&sb, `,"steps":[`)
	for e, i in l.entries {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, e.step_json)
	}
	strings.write_string(&sb, `],"candidate_params":[`)
	cc := 0
	for e, i in l.entries {
		if len(e.cand_field) == 0 do continue
		if cc > 0 do strings.write_byte(&sb, ',')
		cc += 1
		fmt.sbprintf(&sb, `{{"step":%d,"field":`, i + 1)
		write_json_string(&sb, e.cand_field)
		strings.write_string(&sb, `,"literal":`)
		write_json_string(&sb, e.cand_literal)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"warnings":[`)
	wc := 0
	for e, i in l.entries {
		for w in e.warnings {
			if wc > 0 do strings.write_byte(&sb, ',')
			wc += 1
			write_json_string(&sb, fmt.tprintf("step %d: %s", i + 1, w))
		}
		if e.is_pixel {
			if wc > 0 do strings.write_byte(&sb, ',')
			wc += 1
			write_json_string(&sb, fmt.tprintf("step %d: clicks raw pixels; replace with a role/name selector if one exists", i + 1))
		}
	}
	if l.overflow {
		if wc > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, fmt.tprintf("only the first %d actions were recorded", SKILL_MAX_REC_STEPS))
	}
	fmt.sbprintf(&sb, `],"dropped":{{"reads":%d,"failed_actions":%d}},"elapsed_ms":%d,"next":`, l.reads, l.failed, elapsed)
	if len(l.entries) == 0 {
		write_json_string(&sb, "Nothing recorded yet: do the task with cua_act first.")
	} else {
		write_json_string(&sb, "Edit this into a skill: replace typed literals with {param} placeholders and declare them in params, keep only the steps the task needs, add expect/wait_for checks where a step's effect matters, then call cua_skills {action:\"save\", skill, example_args}. Never save passwords or secrets as literals.")
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_save :: proc(ctx: ^Mcp_Context, args: json.Object, agent: string, allocator := context.allocator) -> (string, bool) {
	eng := ctx.skills
	sk_v, has_sk := args["skill"]
	if !has_sk do return strings.clone("computer_skill_invalid: missing skill (the skill object to save)", allocator), true
	sk_o, is_obj := sk_v.(json.Object)
	if !is_obj do return strings.clone("computer_skill_invalid: skill must be an object", allocator), true

	name := strings.trim_space(jstr(sk_o, "name"))
	if !skills_valid_name(name) {
		return fmt.aprintf("computer_skill_invalid: skill name %q must be snake_case (a-z, 0-9, _), at most 64 characters", name, allocator = allocator), true
	}
	goal := strings.trim_space(jstr(sk_o, "goal"))
	if len(goal) == 0 {
		return strings.clone("computer_skill_invalid: goal must say in one sentence what the skill does", allocator), true
	}

	// Resolve target app: skill.app > args.app > active learning app.
	app_ref: Skill_App_Ref
	if av, has_a := sk_o["app"]; has_a {
		if ao, ok_a := av.(json.Object); ok_a {
			if bid := strings.trim_space(jstr(ao, "bundle_id")); len(bid) > 0 {
				app_ref = Skill_App_Ref{bundle_id = bid, name = jstr(ao, "name", bid)}
			}
		}
	}
	if len(app_ref.bundle_id) == 0 {
		if aq := strings.trim_space(jstr(args, "app")); len(aq) > 0 {
			if stored, sok := skills_stored_app(eng, aq, context.temp_allocator); sok {
				meta, mok := skills_store_load_app_meta(eng, stored, context.temp_allocator)
				app_ref = Skill_App_Ref{bundle_id = stored, name = mok && len(meta.name) > 0 ? meta.name : stored}
			} else {
				r, rok, rerr := skills_resolve_app(ctx, aq, context.temp_allocator)
				if !rok do return fmt.aprintf("computer_skill_not_found: %s", rerr, allocator = allocator), true
				app_ref = r
			}
		} else if eng.learning.active {
			app_ref = eng.learning.app
		} else {
			return strings.clone("computer_skill_invalid: which app? pass app (or skill.app.bundle_id), or call learn first", allocator), true
		}
	}
	if !skills_valid_bundle_id(app_ref.bundle_id) {
		return fmt.aprintf("computer_skill_invalid: %q is not a bundle id", app_ref.bundle_id, allocator = allocator), true
	}

	// Parse params.
	params := make([dynamic]Skill_Param, 0, 4, context.temp_allocator)
	if pv, has_p := sk_o["params"]; has_p {
		parr, ok_p := pv.(json.Array)
		if !ok_p do return strings.clone("computer_skill_invalid: params must be an array", allocator), true
		for item in parr {
			po, ok_o := item.(json.Object)
			if !ok_o do return strings.clone("computer_skill_invalid: each param must be an object", allocator), true
			pk, pkok := skill_param_kind_parse(jstr(po, "type", "string"))
			if !pkok do return fmt.aprintf("computer_skill_invalid: unknown param type %q", jstr(po, "type"), allocator = allocator), true
			append(&params, Skill_Param{
				name        = jstr(po, "name"),
				kind        = pk,
				description = jstr(po, "description"),
			})
		}
	}

	steps_v, has_st := sk_o["steps"]
	if !has_st do return strings.clone("computer_skill_invalid: missing steps", allocator), true
	steps_arr, ok_st := steps_v.(json.Array)
	if !ok_st do return strings.clone("computer_skill_invalid: steps must be an array", allocator), true

	pre_arr: json.Array
	if pv, has_pre := sk_o["preconditions"]; has_pre {
		if a, ok_a := pv.(json.Array); ok_a do pre_arr = a
	}
	post_arr: json.Array
	if pv, has_post := sk_o["postconditions"]; has_post {
		if a, ok_a := pv.(json.Array); ok_a do post_arr = a
	}
	rec_arr: json.Array
	if rv, has_rec := sk_o["recover"]; has_rec {
		if a, ok_a := rv.(json.Array); ok_a do rec_arr = a
	}

	has_pixel, cerr := skills_compile_draft(params[:], steps_arr, pre_arr, post_arr, context.temp_allocator)
	if len(cerr) > 0 {
		return fmt.aprintf("computer_skill_invalid: the skill was not saved: %s", cerr, allocator = allocator), true
	}

	destructive := jbool(sk_o, "destructive", false)
	verify_mode := strings.to_lower(strings.trim_space(jstr(args, "verify")), context.temp_allocator)
	do_verify := true
	reach := Skill_Reach.Full
	switch verify_mode {
	case "":
		if destructive do reach = .Until_Last
	case "full":
		reach = .Full
	case "until_last":
		reach = .Until_Last
	case "none":
		do_verify = false
	case:
		return fmt.aprintf("computer_skill_invalid: verify %q: use full, until_last or none", verify_mode, allocator = allocator), true
	}

	ex_v, has_ex := args["example_args"]
	ex_args: json.Object
	if do_verify || has_ex {
		ex_err: string
		ex_args, ex_err = skills_check_args(params[:], ex_v, has_ex, context.temp_allocator)
		if len(ex_err) > 0 {
			return fmt.aprintf("computer_skill_invalid: example_args: %s", ex_err, allocator = allocator), true
		}
	}

	sk := Skill_Record{
		schema_version      = SKILL_SCHEMA_VERSION,
		name                = name,
		app                 = app_ref,
		goal                = goal,
		params              = params,
		steps_json          = skills_marshal_value(steps_v, context.temp_allocator),
		step_count          = len(steps_arr),
		has_pixel_steps     = has_pixel,
		preconditions_json  = len(pre_arr) > 0 ? skills_marshal_value(sk_o["preconditions"], context.temp_allocator) : "",
		postconditions_json = len(post_arr) > 0 ? skills_marshal_value(sk_o["postconditions"], context.temp_allocator) : "",
		recover_json        = len(rec_arr) > 0 ? skills_marshal_value(sk_o["recover"], context.temp_allocator) : "",
		destructive         = destructive,
		status              = .Unverified,
		saved_at            = skills_now_ms(),
	}

	verify_ms: u64 = 0
	verified := false
	if do_verify {
		target, terr := skills_ensure_running(ctx, app_ref, context.temp_allocator)
		if len(terr) > 0 do return fmt.aprintf("driver_error: %s", terr, allocator = allocator), true
		sk.app_version = target.app_version
		t0 := time.tick_now()
		rok, rfail := skills_run_once(ctx, &sk, ex_args, reach, target.surface, agent)
		verify_ms = u64(time.duration_milliseconds(time.tick_since(t0)))
		if !rok {
			skills_store_append_run(eng, app_ref.bundle_id, Skill_Run_Record{
				at              = skills_now_ms(),
				skill           = sk.name,
				version         = 0,
				outcome         = "verify_failed",
				has_failed_step = rfail.part == "step",
				failed_step     = rfail.index,
				duration_ms     = verify_ms,
			})
			return skills_failure_report_json(ctx, &sk, rfail, target.surface, agent, true, "", verify_ms, allocator), false
		}
		verified = true
	} else {
		if loc, lok := skills_locate_app(ctx, app_ref.bundle_id, app_ref.name, context.temp_allocator); lok {
			sk.app_version = loc.app_version
		}
	}

	if verified && !sk.has_pixel_steps {
		sk.status = .Verified
	}
	ver, sok := skills_store_save_new_version(eng, &sk)
	if !sok do return strings.clone("driver_error: could not save skill to disk", allocator), true
	skills_store_note_app(eng, app_ref, sk.app_version)
	if do_verify {
		skills_store_append_run(eng, app_ref.bundle_id, Skill_Run_Record{
			at          = skills_now_ms(),
			skill       = sk.name,
			version     = ver,
			outcome     = "verify_ok",
			duration_ms = verify_ms,
		})
	}
	if eng.learning.active && eng.learning.app.bundle_id == app_ref.bundle_id {
		skills_learning_clear(&eng.learning)
	}

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"saved":true,"app":{"bundle_id":`)
	write_json_string(&sb, app_ref.bundle_id)
	strings.write_string(&sb, `,"name":`)
	write_json_string(&sb, app_ref.name)
	strings.write_string(&sb, `},"skill":`)
	write_json_string(&sb, sk.name)
	fmt.sbprintf(&sb, `,"version":%d,"status":`, ver)
	write_json_string(&sb, skill_status_str(sk.status))
	if len(sk.app_version) > 0 {
		strings.write_string(&sb, `,"app_version":`)
		write_json_string(&sb, sk.app_version)
	}
	fmt.sbprintf(&sb, `,"verify_ms":%d`, verify_ms)
	if do_verify && reach == .Until_Last {
		strings.write_string(&sb, `,"note":"Verified up to, not including, the final step: the app is left mid-flow there. Cancel or finish it with cua_act, or tell the person."`)
	}
	if sk.has_pixel_steps {
		strings.write_string(&sb, `,"warning":"Saved unverified: it has pixel steps, which break when a window moves or resizes."`)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
skills_load_target_skill :: proc(eng: ^Skill_Engine, args: json.Object, allocator := context.temp_allocator) -> (sk: Skill_Record, ok: bool, err: string) {
	aq := strings.trim_space(jstr(args, "app"))
	nm := strings.trim_space(jstr(args, "skill"))
	if len(aq) == 0 do return {}, false, strings.clone("computer_skill_invalid: missing app", allocator)
	if len(nm) == 0 do return {}, false, strings.clone("computer_skill_invalid: missing skill", allocator)
	bid, bok := skills_stored_app(eng, aq, context.temp_allocator)
	if !bok do return {}, false, fmt.aprintf("computer_skill_not_found: no skills for app %q", aq, allocator = allocator)
	s, sok := skills_store_load(eng, bid, nm, 0, allocator)
	if !sok do return {}, false, fmt.aprintf("computer_skill_not_found: %s has no skill %q", bid, nm, allocator = allocator)
	return s, true, ""
}

@(private = "file")
skills_pipe_row_to_args_obj :: proc(params: []Skill_Param, row: Pipe_Row, allocator := context.temp_allocator) -> json.Object {
	obj := make(json.Object, len(params), allocator)
	for p in params {
		val, ok := row[p.name]
		if !ok do continue
		switch p.kind {
		case .String:
			obj[p.name] = json.String(val)
		case .Number:
			if f, fok := strconv.parse_f64(strings.trim_space(val)); fok {
				obj[p.name] = json.Float(f)
			} else {
				obj[p.name] = json.String(val)
			}
		case .Boolean:
			low := strings.to_lower(strings.trim_space(val), context.temp_allocator)
			if low == "true" || low == "1" {
				obj[p.name] = json.Boolean(true)
			} else if low == "false" || low == "0" {
				obj[p.name] = json.Boolean(false)
			} else {
				obj[p.name] = json.String(val)
			}
		}
	}
	return obj
}

@(private = "file")
skills_action_run :: proc(ctx: ^Mcp_Context, args: json.Object, agent: string, allocator := context.allocator) -> (string, bool) {
	eng := ctx.skills
	sk, sok, serr := skills_load_target_skill(eng, args, context.temp_allocator)
	if !sok do return strings.clone(serr, allocator), true

	from_pipe := strings.trim_space(jstr(args, "from_pipe"))
	into_pipe := strings.trim_space(jstr(args, "into_pipe", jstr(args, "into")))
	merge_key := strings.trim_space(jstr(args, "merge_key"))
	dedupe_by := strings.trim_space(jstr(args, "dedupe_by"))
	if len(into_pipe) > 0 {
		if _, ok_ip := pipe_normalize_name(into_pipe, context.temp_allocator); !ok_ip {
			return strings.clone("computer_skill_invalid: invalid into_pipe name (must match [a-zA-Z0-9_-]{1,64})", allocator), true
		}
	}

	// Build item list (`from_pipe`, `args_list`, or single `args`).
	items := make([dynamic]json.Value, 0, 8, context.temp_allocator)
	pipe_source_rows := make([dynamic]Pipe_Row, 0, 0, context.temp_allocator)
	is_batch := false
	pipe_total_matched := 0
	pipe_offset := 0
	pipe_has_next := false
	pipe_next_offset := 0
	from_pipe_ref := ""

	if len(from_pipe) > 0 {
		safe_fp, ok_fp := pipe_normalize_name(from_pipe, context.temp_allocator)
		if !ok_fp {
			return strings.clone("computer_skill_invalid: invalid from_pipe name (must match [a-zA-Z0-9_-]{1,64})", allocator), true
		}
		from_pipe_ref = pipe_format_ref(safe_fp, context.temp_allocator)
		is_batch = true

		ff := jstr(args, "filter_field")
		fc := jstr(args, "filter_contains")
		fnc := jstr(args, "filter_not_contains")
		sb_col := jstr(args, "pipe_sort_by", jstr(args, "sort_by"))
		pdesc := jbool(args, "pipe_desc", jbool(args, "desc", false))
		if fv, has_f := args["pipe_filter"]; has_f {
			if fo, ok_f := fv.(json.Object); ok_f {
				if v := jstr(fo, "field"); len(v) > 0 do ff = v
				if v := jstr(fo, "contains"); len(v) > 0 do fc = v
				if v := jstr(fo, "not_contains"); len(v) > 0 do fnc = v
				if v := jstr(fo, "sort_by"); len(v) > 0 do sb_col = v
				if _, has_d := fo["desc"]; has_d do pdesc = jbool(fo, "desc", pdesc)
			}
		}

		fmap: map[string]string
		if mv, has_m := args["pipe_map"]; has_m {
			if mo, ok_m := mv.(json.Object); ok_m {
				fmap = make(map[string]string, len(mo), context.temp_allocator)
				for k, v in mo {
					if s, ok_s := v.(json.String); ok_s do fmap[k] = s
				}
			}
		}

		pipe_offset = max(0, jint(args, "pipe_offset", jint(args, "offset", 0)))
		raw_lim := jint(args, "pipe_limit", jint(args, "batch_size", SKILL_MAX_ITEMS))
		pipe_limit := clamp(raw_lim > 0 ? raw_lim : SKILL_MAX_ITEMS, 1, SKILL_PIPE_MAX_BATCH)

		qrows, total_matched, qerr := pipe_query(from_pipe, ff, fc, fnc, sb_col, pdesc, pipe_offset, pipe_limit, context.temp_allocator)
		if len(qerr) > 0 {
			return fmt.aprintf("computer_skill_invalid: %s", qerr, allocator = allocator), true
		}
		pipe_total_matched = total_matched
		pipe_next_offset = pipe_offset + len(qrows)
		pipe_has_next = pipe_next_offset < total_matched
		if len(qrows) == 0 {
			sb := strings.builder_make(allocator)
			strings.write_string(&sb, `{"ok":true,"skill":`)
			write_json_string(&sb, sk.name)
			fmt.sbprintf(&sb, `,"version":%d,"status":`, sk.version)
			write_json_string(&sb, skill_status_str(sk.status))
			strings.write_string(&sb, `,"from_pipe":`)
			write_json_string(&sb, from_pipe_ref)
			fmt.sbprintf(&sb, `,"total_matched":%d,"offset":%d,"ran":0,"succeeded":0,"failed":0,"duration_ms":0}}`, total_matched, pipe_offset)
			return strings.to_string(sb), false
		}
		reserve(&items, len(qrows))
		reserve(&pipe_source_rows, len(qrows))
		for r in qrows {
			eff_row := len(fmap) > 0 ? pipe_transform_map(r, fmap, context.temp_allocator) : r
			append(&pipe_source_rows, eff_row)
			append(&items, skills_pipe_row_to_args_obj(sk.params[:], eff_row, context.temp_allocator))
		}
	} else if lv, has_l := args["args_list"]; has_l {
		larr, ok_l := lv.(json.Array)
		if !ok_l do return strings.clone("computer_skill_invalid: args_list must be an array of args objects", allocator), true
		is_batch = true
		for it in larr do append(&items, it)
	} else if av, has_a := args["args"]; has_a {
		append(&items, av)
	} else {
		append(&items, json.Null{})
	}
	if len(items) == 0 do return strings.clone("computer_skill_invalid: args_list is empty", allocator), true
	if len(from_pipe) == 0 && len(items) > SKILL_MAX_ITEMS {
		return fmt.aprintf("computer_skill_invalid: %d items; one run takes at most %d, so split it", len(items), SKILL_MAX_ITEMS, allocator = allocator), true
	}
	if sk.destructive && len(items) > 1 && !jbool(args, "confirm", false) {
		return fmt.aprintf("computer_skill_confirm: %s is destructive (%s) and would run %d times. Ask the person first; only after they agree, call run again with confirm: true.",
			sk.name, sk.goal, len(items), allocator = allocator), true
	}

	checked := make([dynamic]json.Object, 0, len(items), context.temp_allocator)
	for it, i in items {
		co, cerr := skills_check_args(sk.params[:], it, true, context.temp_allocator)
		if len(cerr) > 0 {
			return fmt.aprintf("computer_skill_invalid: item %d: %s", i, cerr, allocator = allocator), true
		}
		append(&checked, co)
	}
	continue_on_error := jbool(args, "continue_on_error", false)

	target, terr := skills_ensure_running(ctx, sk.app, context.temp_allocator)
	if len(terr) > 0 do return fmt.aprintf("driver_error: %s", terr, allocator = allocator), true

	drift_msg := ""
	if len(sk.app_version) > 0 && len(target.app_version) > 0 && sk.app_version != target.app_version {
		aname := len(sk.app.name) > 0 ? sk.app.name : sk.app.bundle_id
		drift_msg = fmt.tprintf("%s changed version (%s -> %s); the skill was marked unverified until a clean run", aname, sk.app_version, target.app_version)
		if sk.status == .Verified {
			sk.status = .Unverified
			_ = skills_store_rewrite_in_place(eng, &sk)
		}
		skills_store_note_app(eng, sk.app, target.app_version)
	}

	t_all := time.tick_now()
	Item_Result :: struct {
		item:         int,
		ok:           bool,
		duration_ms:  u64,
		failed:       string,
		failed_step:  int,
		err_msg:      string,
		collected:    string,
		harvested:    []string,
		ood_detected: bool,
		rewound:      bool,
	}
	results := make([dynamic]Item_Result, 0, len(checked), context.temp_allocator)
	pipe_out_rows := make([dynamic]Pipe_Row, 0, len(into_pipe) > 0 ? len(checked) : 0, context.temp_allocator)
	not_run := make([dynamic]int, 0, 4, context.temp_allocator)
	has_first_fail := false
	first_fail_json := ""
	succeeded_cnt := 0
	failed_cnt := 0

	for item, idx in checked {
		if (has_first_fail && !continue_on_error) || time.duration_milliseconds(time.tick_since(t_all)) >= SKILL_RUN_BUDGET_MS {
			append(&not_run, idx)
			continue
		}
		t0 := time.tick_now()
		fast_item := (idx < len(checked) - 1) && len(sk.postconditions_json) == 0
		collected := ""
		collected_fields: map[string]string
		if len(into_pipe) > 0 {
			collected_fields = make(map[string]string, 4, context.temp_allocator)
		}
		item_harvested := make([dynamic]string, 0, 0, context.temp_allocator)
		rok, rfail := skills_run_once(
			ctx, &sk, item, .Full, target.surface, agent, fast_item,
			&collected, &item_harvested, len(into_pipe) > 0 ? &collected_fields : nil,
		)
		ms := u64(time.duration_milliseconds(time.tick_since(t0)))

		now := skills_now_ms()
		sk.stats.runs += 1
		sk.stats.has_last_run = true
		sk.stats.last_run_at = now
		if rok {
			sk.stats.consecutive_failures = 0
			sk.stats.has_last_ok = true
			sk.stats.last_ok_at = now
			if !sk.has_pixel_steps do sk.status = .Verified
			if len(target.app_version) > 0 do sk.app_version = target.app_version
		} else {
			sk.stats.failures += 1
			sk.stats.consecutive_failures += 1
			if sk.stats.consecutive_failures >= SKILL_BROKEN_AFTER {
				sk.status = .Broken
			}
		}
		if idx == len(checked) - 1 || !rok {
			_ = skills_store_rewrite_in_place(eng, &sk)
		}
		skills_store_append_run(eng, sk.app.bundle_id, Skill_Run_Record{
			at              = now,
			skill           = sk.name,
			version         = sk.version,
			outcome         = rok ? "ok" : "failed",
			has_failed_step = !rok && rfail.part == "step",
			failed_step     = rfail.index,
			duration_ms     = ms,
		})

		if rok {
			succeeded_cnt += 1
			append(&results, Item_Result{item = idx, ok = true, duration_ms = ms, collected = collected, harvested = item_harvested[:]})
			if len(into_pipe) > 0 {
				out_row := make(Pipe_Row, 8, context.temp_allocator)
				if idx < len(pipe_source_rows) {
					for skey, sval in pipe_source_rows[idx] do out_row[skey] = sval
				}
				for akey, aval in pipe_row_from_json(item, context.temp_allocator) do out_row[akey] = aval
				for ckey, cval in collected_fields do out_row[ckey] = cval
				if len(item_harvested) > 0 {
					out_row["harvested"] = strings.join(item_harvested[:], "\n", context.temp_allocator)
				}
				append(&pipe_out_rows, out_row)
			}
		} else {
			failed_cnt += 1
			append(&results, Item_Result{item = idx, ok = false, duration_ms = ms, failed = rfail.part, failed_step = rfail.index, err_msg = rfail.message, collected = collected, harvested = item_harvested[:], ood_detected = rfail.ood_detected, rewound = rfail.rewound})
			if !has_first_fail {
				has_first_fail = true
				first_fail_json = skills_failure_report_json(ctx, &sk, rfail, target.surface, agent, false, drift_msg, ms, context.temp_allocator)
			}
			if continue_on_error && idx + 1 < len(checked) && len(sk.recover_json) > 0 {
				skills_run_recover(ctx, &sk, item, target.surface, agent)
			}
		}
	}

	if len(from_pipe) > 0 || len(into_pipe) > 0 {
		pipe_sum_json := ""
		if len(into_pipe) > 0 {
			perr := ""
			if len(merge_key) > 0 {
				_, _, _, perr = pipe_upsert_batch(into_pipe, pipe_out_rows[:], merge_key)
			} else {
				_, _, perr = pipe_append(into_pipe, pipe_out_rows[:], dedupe_by)
			}
			if len(perr) > 0 {
				return fmt.aprintf("pipe_error: %s", perr, allocator = allocator), true
			}
			pipe_sum_json, _ = pipe_summary(into_pipe, 3, context.temp_allocator)
		}
		all_ok := !has_first_fail && len(not_run) == 0
		sb := strings.builder_make(allocator)
		fmt.sbprintf(&sb, `{{"ok":%s,"skill":`, all_ok ? "true" : "false")
		write_json_string(&sb, sk.name)
		fmt.sbprintf(&sb, `,"version":%d,"status":`, sk.version)
		write_json_string(&sb, skill_status_str(sk.status))
		if len(from_pipe_ref) > 0 {
			strings.write_string(&sb, `,"from_pipe":`)
			write_json_string(&sb, from_pipe_ref)
			fmt.sbprintf(&sb, `,"total_matched":%d,"offset":%d`, pipe_total_matched, pipe_offset)
			if pipe_has_next {
				fmt.sbprintf(&sb, `,"next_offset":%d`, pipe_next_offset)
			}
		}
		fmt.sbprintf(&sb, `,"ran":%d,"succeeded":%d,"failed":%d,"duration_ms":%d`,
			len(results), succeeded_cnt, failed_cnt, u64(time.duration_milliseconds(time.tick_since(t_all))))
		if len(not_run) > 0 {
			fmt.sbprintf(&sb, `,"not_run":%d`, len(not_run))
		}
		if len(pipe_sum_json) > 0 {
			strings.write_string(&sb, `,"pipe":`)
			strings.write_string(&sb, pipe_sum_json)
		}
		if has_first_fail {
			strings.write_string(&sb, `,"first_failure":`)
			strings.write_string(&sb, first_fail_json)
		}
		if len(drift_msg) > 0 {
			strings.write_string(&sb, `,"drift":`)
			write_json_string(&sb, drift_msg)
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false
	}

	if len(checked) == 1 && !is_batch {
		if has_first_fail do return strings.clone(first_fail_json, allocator), false
		sb := strings.builder_make(allocator)
		strings.write_string(&sb, `{"ok":true,"skill":`)
		write_json_string(&sb, sk.name)
		fmt.sbprintf(&sb, `,"version":%d,"status":`, sk.version)
		write_json_string(&sb, skill_status_str(sk.status))
		fmt.sbprintf(&sb, `,"duration_ms":%d`, results[0].duration_ms)
		if len(results[0].collected) > 0 {
			strings.write_string(&sb, `,"collected":`)
			write_json_string(&sb, results[0].collected)
		}
		if len(results[0].harvested) > 0 {
			strings.write_string(&sb, `,"harvested":[`)
			for row, hi in results[0].harvested {
				if hi > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, row)
			}
			strings.write_byte(&sb, ']')
		}
		if len(drift_msg) > 0 {
			strings.write_string(&sb, `,"drift":`)
			write_json_string(&sb, drift_msg)
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false
	}

	all_ok := !has_first_fail && len(not_run) == 0
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"ok":%s,"skill":`, all_ok ? "true" : "false")
	write_json_string(&sb, sk.name)
	fmt.sbprintf(&sb, `,"version":%d,"status":`, sk.version)
	write_json_string(&sb, skill_status_str(sk.status))
	strings.write_string(&sb, `,"items":[`)
	for r, i in results {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"item":%d,"ok":%s,"duration_ms":%d`, r.item, r.ok ? "true" : "false", r.duration_ms)
		if len(r.collected) > 0 {
			strings.write_string(&sb, `,"collected":`)
			write_json_string(&sb, r.collected)
		}
		if len(r.harvested) > 0 {
			strings.write_string(&sb, `,"harvested":[`)
			for row, hi in r.harvested {
				if hi > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, row)
			}
			strings.write_byte(&sb, ']')
		}
		if !r.ok {
			strings.write_string(&sb, `,"failed":`)
			write_json_string(&sb, r.failed)
			fmt.sbprintf(&sb, `,"failed_step":%d,"driver_error":`, r.failed_step)
			write_json_string(&sb, r.err_msg)
			if r.ood_detected do strings.write_string(&sb, `,"ood_detected":true`)
			if r.rewound do strings.write_string(&sb, `,"rewound":true`)
		}
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"duration_ms":%d`, u64(time.duration_milliseconds(time.tick_since(t_all))))
	if len(not_run) > 0 {
		strings.write_string(&sb, `,"not_run":[`)
		for nr, i in not_run {
			if i > 0 do strings.write_byte(&sb, ',')
			fmt.sbprintf(&sb, "%d", nr)
		}
		strings.write_byte(&sb, ']')
	}
	if has_first_fail {
		strings.write_string(&sb, `,"first_failure":`)
		strings.write_string(&sb, first_fail_json)
	}
	if len(drift_msg) > 0 {
		strings.write_string(&sb, `,"drift":`)
		write_json_string(&sb, drift_msg)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_forget :: proc(eng: ^Skill_Engine, args: json.Object, allocator := context.allocator) -> (string, bool) {
	aq := strings.trim_space(jstr(args, "app"))
	nm := strings.trim_space(jstr(args, "skill"))
	if len(aq) == 0 do return strings.clone("computer_skill_invalid: missing app", allocator), true
	if len(nm) == 0 do return strings.clone("computer_skill_invalid: missing skill", allocator), true
	bid, bok := skills_stored_app(eng, aq, context.temp_allocator)
	if !bok do return fmt.aprintf("computer_skill_not_found: no skills for app %q", aq, allocator = allocator), true
	if !skills_store_forget(eng, bid, nm) {
		return fmt.aprintf("computer_skill_not_found: %s has no skill %q", bid, nm, allocator = allocator), true
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"forgotten":`)
	write_json_string(&sb, nm)
	strings.write_string(&sb, `,"app":`)
	write_json_string(&sb, bid)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_history :: proc(eng: ^Skill_Engine, args: json.Object, allocator := context.allocator) -> (string, bool) {
	sk, sok, serr := skills_load_target_skill(eng, args, context.temp_allocator)
	if !sok do return strings.clone(serr, allocator), true
	archived := skills_store_archived_versions(eng, sk.app.bundle_id, sk.name, context.temp_allocator)
	runs := skills_store_load_runs(eng, sk.app.bundle_id, sk.name, SKILL_HISTORY_RUNS, context.temp_allocator)

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"skill":`)
	write_json_string(&sb, sk.name)
	strings.write_string(&sb, `,"app":{"bundle_id":`)
	write_json_string(&sb, sk.app.bundle_id)
	strings.write_string(&sb, `,"name":`)
	write_json_string(&sb, sk.app.name)
	fmt.sbprintf(&sb, `}},"stats":{{"runs":%d,"failures":%d,"consecutive_failures":%d}},"versions":[`,
		sk.stats.runs, sk.stats.failures, sk.stats.consecutive_failures)
	vc := 0
	for v in archived {
		if old, ook := skills_store_load(eng, sk.app.bundle_id, sk.name, v, context.temp_allocator); ook {
			if vc > 0 do strings.write_byte(&sb, ',')
			vc += 1
			fmt.sbprintf(&sb, `{{"version":%d,"saved_at":%d,"status":`, old.version, old.saved_at)
			write_json_string(&sb, skill_status_str(old.status))
			fmt.sbprintf(&sb, `,"steps":%d}}`, old.step_count)
		}
	}
	if vc > 0 do strings.write_byte(&sb, ',')
	fmt.sbprintf(&sb, `{{"version":%d,"saved_at":%d,"status":`, sk.version, sk.saved_at)
	write_json_string(&sb, skill_status_str(sk.status))
	fmt.sbprintf(&sb, `,"steps":%d,"current":true}}],"runs":[`, sk.step_count)
	for r, i in runs {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"at":%d,"version":%d,"outcome":`, r.at, r.version)
		write_json_string(&sb, r.outcome)
		if r.has_failed_step do fmt.sbprintf(&sb, `,"failed_step":%d`, r.failed_step)
		fmt.sbprintf(&sb, `,"duration_ms":%d}}`, r.duration_ms)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb), false
}

@(private = "file")
skills_action_rollback :: proc(eng: ^Skill_Engine, args: json.Object, allocator := context.allocator) -> (string, bool) {
	cur, sok, serr := skills_load_target_skill(eng, args, context.temp_allocator)
	if !sok do return strings.clone(serr, allocator), true
	ver := u32(max(0, jint(args, "version", 0)))
	if ver == 0 do return strings.clone("computer_skill_invalid: missing version (see history)", allocator), true
	old, ook := skills_store_load(eng, cur.app.bundle_id, cur.name, ver, context.temp_allocator)
	if !ook do return fmt.aprintf("computer_skill_not_found: no version %d", ver, allocator = allocator), true
	old.status = .Unverified
	old.stats = {}
	old.saved_at = skills_now_ms()
	new_v, nvok := skills_store_save_new_version(eng, &old)
	if !nvok do return strings.clone("driver_error: could not restore skill version", allocator), true
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"skill":`)
	write_json_string(&sb, old.name)
	fmt.sbprintf(&sb, `,"restored":%d,"version":%d,"status":"unverified"}}`, ver, new_v)
	return strings.to_string(sb), false
}
