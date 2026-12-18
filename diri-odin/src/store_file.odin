package diri

// Reading and writing the JSON files in ~/.diri-odin that Diri keeps for a person.
//
// Every file says which version wrote it, and is checked once, where it is read:
//
//   older      each step (store_migrate.odin) takes it up one version, its result is written out, read
//              back and checked, and only then does the file on disk change
//   newer      a later Diri wrote it. It isn't read and is never written over: the folder is left for
//              the Diri that understands it, and what changes here lasts until Diri quits
//   not JSON   set aside as <name>.unreadable, so the next save can't replace it
//
// A file has one owner that opens it (store_open) and saves it. Everything else (the phone's lists,
// the MCP tools, the other process) only looks: store_read never moves, writes or holds anything.
// New optional keys don't need a new version. Diri 1.0's own files never come through here.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

Store_Kind :: enum u8 {
	State,
	Layout,
	Ui_State,
	Diri1_Rows,
	Diri1_Import,
	Hosts,
	Remote_Sessions,
	Project_Style,
	Mcp_Servers,
	Mcp_Secrets,
	Worktree_Cleanup,
	Diff_Comments,
	Model_Cache,
}

// What this build writes. Raising one needs a step in STORE_STEPS.
STORE_VERSION := [Store_Kind]int {
	.State            = 1,
	.Layout           = 2,
	.Ui_State         = 2,
	.Diri1_Rows       = 2,
	.Diri1_Import     = 1,
	.Hosts            = 1,
	.Remote_Sessions  = 1,
	.Project_Style    = 1,
	.Mcp_Servers      = 1,
	.Mcp_Secrets      = 1,
	.Worktree_Cleanup = 1,
	.Diff_Comments    = 1,
	.Model_Cache      = 2,
}

Store_Read :: enum u8 {
	Ok,
	Migrated, // read, and it was an older version
	Missing,
	Newer,
	Corrupt,
	Blocked,  // there, but it couldn't be opened
}

// `root` is nil unless st is Ok or Migrated. Everything in it is allocated in `allocator`.
// `dir` is the folder the file is in, for a step that needs its neighbours.
store_parse :: proc(kind: Store_Kind, data: []u8, dir := "", allocator := context.temp_allocator) -> (root: json.Object, st: Store_Read) {
	v, err := json.parse(data, allocator = allocator)
	is_obj: bool
	if root, is_obj = v.(json.Object); err != .None || !is_obj {
		json.destroy_value(v, allocator)
		return nil, .Corrupt
	}
	from := 1 // files from before they said
	if vv, has := root["version"]; has {
		f, is_num := vv.(json.Float)
		from = int(f)
		if !is_num || from < 1 || json.Float(from) != f {
			json.destroy_value(v, allocator)
			return nil, .Corrupt
		}
	}
	if from == STORE_VERSION[kind] do return root, .Ok
	if from > STORE_VERSION[kind] {
		json.destroy_value(v, allocator)
		return nil, .Newer
	}
	for at in from ..< STORE_VERSION[kind] {
		step := store_step(kind, at)
		ok := step.up != nil && step.up(&root, dir, allocator)
		if ok do root, ok = store_round_trip(root, at + 1, step.check, allocator)
		if !ok {
			dlog_as("diri", "%v: the step from version %d gave something that can't be read", kind, at)
			return nil, .Corrupt
		}
	}
	return root, .Migrated
}

// What a step made, as the next reader gets it: written out, parsed again and checked.
@(private = "file")
store_round_trip :: proc(root: json.Object, version: int, check: proc(root: json.Object) -> bool, allocator: runtime.Allocator) -> (back: json.Object, ok: bool) {
	root := root
	root["version"] = json.Float(version)
	sb := strings.builder_make(context.temp_allocator)
	phone_write_value(&sb, root)
	v, err := json.parse(sb.buf[:], allocator = allocator)
	if err != .None do return
	back = v.(json.Object) or_return
	return back, json_obj_int(back, "version") == version && check(back)
}

// For anyone but the owner: reads, and leaves the file alone.
store_read :: proc(kind: Store_Kind, path: string, allocator := context.temp_allocator) -> (root: json.Object, st: Store_Read) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	defer delete(data)
	if err != nil do return nil, os.exists(path) ? .Blocked : .Missing
	return store_parse(kind, data, store_dir(path), allocator)
}

// For the owner, once, before its first save.
store_open :: proc(kind: Store_Kind, path: string, allocator := context.temp_allocator) -> (root: json.Object, st: Store_Read) {
	root, st = store_read(kind, path, allocator)
	store_hold(path, false)
	// A power cut (or a full disk) can leave the newest save empty, zeroed or cut off, or lose its
	// rename. The save before it (<path>.prev, store_save) was flushed long before: use that.
	// Missing falls back only for state.json, the one file nothing ever deletes on purpose.
	if st == .Corrupt || (st == .Missing && kind == .State) {
		prev := fmt.tprintf("%s.prev", path)
		if proot, pst := store_read(kind, prev, allocator); pst == .Ok || pst == .Migrated {
			if st == .Corrupt {
				if to, ok := store_set_aside(path); ok do dlog_as("diri", "%s: couldn't be read; kept as %s", path, to)
			}
			dlog_as("diri", "%s: %s, so the previous save (%s) was used", path, st == .Corrupt ? "couldn't be read" : "was missing", prev)
			sb := strings.builder_make(context.temp_allocator)
			phone_write_value(&sb, proot)
			// Written back at once, so the file is whole again before anything else reads it.
			if !store_replace(path, strings.to_string(sb)) do dlog_as("diri", "%s: couldn't be restored from %s", path, prev)
			return proot, pst
		} else if pst != .Missing {
			json.destroy_value(proot, allocator)
		}
	}
	switch st {
	case .Ok:
		// It reads: whatever the next save leaves behind, this copy is one to come back to.
		diri_file_keep_prev(strings.clone_to_cstring(path, context.temp_allocator))
	case .Missing:
	case .Migrated:
		sb := strings.builder_make(context.temp_allocator)
		phone_write_value(&sb, root)
		if !store_replace(path, strings.to_string(sb)) do dlog_as("diri", "%s: couldn't be saved as version %d", path, STORE_VERSION[kind])
	case .Newer:
		store_hold(path, true)
		store_problem_note(.Newer, path)
		dlog_as("diri", "%s: from a newer Diri (this one writes version %d); not read, and not written over", path, STORE_VERSION[kind])
	case .Blocked:
		store_hold(path, true)
		store_problem_note(.Blocked, path)
		dlog_as("diri", "%s: couldn't be opened; not written over", path)
	case .Corrupt:
		if to, ok := store_set_aside(path); ok {
			store_problem_note(.Corrupt, to)
			dlog_as("diri", "%s: couldn't be read; kept as %s", path, to)
		} else {
			store_hold(path, true)
			store_problem_note(.Blocked, path)
			dlog_as("diri", "%s: couldn't be read or moved aside; not written over", path)
		}
	}
	return
}

// The file it replaces stays as <path>.prev, for store_open to fall back to.
store_save :: proc(path, body: string) -> bool {
	return store_may_write(path) && diri_atomic_write_file_keep_prev(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) == 0
}

@(private = "file")
store_replace :: proc(path, body: string) -> bool {
	return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) == 0
}

@(private = "file")
store_dir :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '/')
	when ODIN_OS == .Windows do i = max(i, strings.last_index_byte(path, '\\'))
	return i > 0 ? path[:i] : "."
}

// Never over an earlier one: that may be the only copy of something too.
@(private = "file")
store_set_aside :: proc(path: string) -> (to: string, ok: bool) {
	to = fmt.tprintf("%s.unreadable", path)
	for n := 2; os.exists(to); n += 1 do to = fmt.tprintf("%s.unreadable-%d", path, n)
	return to, os.rename(path, to) == nil
}

// ── Files that must stay as they are ─────────────────────────────────────────

@(private = "file")
g_store_mu: sync.Mutex // the daemon's threads and the app's background writers ask too

@(private = "file")
g_store_held: [dynamic]string // heap, this process

@(private = "file")
store_hold :: proc(path: string, on: bool) {
	sync.mutex_guard(&g_store_mu)
	context.allocator = runtime.heap_allocator()
	for p, i in g_store_held do if p == path {
		if !on {
			delete(p)
			unordered_remove(&g_store_held, i)
		}
		return
	}
	if on do append(&g_store_held, strings.clone(path))
}

store_may_write :: proc(path: string) -> bool {
	sync.mutex_guard(&g_store_mu)
	for p in g_store_held do if p == path do return false
	return true
}
