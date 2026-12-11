package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Which projects are collapsed in the sidebar, kept across launches in
// ~/.diri-odin/collapsed.json ({"version":1,"collapsed":["/path", …]}), by project folder.
// Read once at startup (a few hundred bytes); written off the main thread when one is toggled.

g_collapsed_paths: map[string]bool // keys owned
g_collapse_writing: bool
g_collapse_write_again: bool

project_collapse_file :: proc() -> string {
	return fmt.tprintf("%s/collapsed.json", diri_data_dir(context.temp_allocator))
}

project_collapse_parse :: proc(data: []u8, out: ^map[string]bool) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	o, ok := v.(json.Object)
	if !ok do return
	arr, aok := o["collapsed"].(json.Array)
	if !aok do return
	for item in arr {
		p, is_s := item.(json.String)
		if !is_s || len(p) == 0 || len(p) > 1024 || string(p) in out^ do continue
		out^[strings.clone(string(p))] = true
	}
}

project_collapse_json :: proc(m: ^map[string]bool, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "{\"version\":1,\"collapsed\":[")
	first := true
	for p in m^ {
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, p)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

project_collapse_load :: proc() {
	path := project_collapse_file()
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 1 << 20 do return
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr == nil do project_collapse_parse(data, &g_collapsed_paths)
}

project_collapse_saved :: proc(path: string) -> bool {
	return len(path) > 0 && g_collapsed_paths[path]
}

// Records group `gidx`'s state after the person (or the 1.0 import) changed it.
project_collapse_note :: proc(app: ^App_State, gidx: int) {
	if gidx < 0 || gidx >= app.group_count do return
	g := &app.groups[gidx]
	path := strings.trim_right(string(g.path_buf[:g.path_len]), "/")
	if len(path) == 0 do return
	context.allocator = runtime.heap_allocator() // the list outlives the caller
	if g.collapsed {
		if path in g_collapsed_paths do return
		g_collapsed_paths[strings.clone(path)] = true
	} else {
		if !(path in g_collapsed_paths) do return
		k, _ := delete_key(&g_collapsed_paths, path)
		delete(k)
	}
	project_collapse_write()
}

@(private = "file")
project_collapse_write :: proc() {
	when ODIN_TEST do return
	if g_collapse_writing {
		g_collapse_write_again = true
		return
	}
	g_collapse_writing = true
	body := new(string)
	body^ = strings.clone(project_collapse_json(&g_collapsed_paths))
	diri_os_dispatch_async_bg(pc_write_work, pc_write_done, body)
}

@(private = "file")
pc_write_work :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	body := (^string)(ud)
	diri_posix_mkdir_0700(strings.clone_to_cstring(diri_data_dir(context.temp_allocator), context.temp_allocator))
	_ = diri_atomic_write_file(strings.clone_to_cstring(project_collapse_file(), context.temp_allocator), raw_data(body^), i32(len(body^)))
}

@(private = "file")
pc_write_done :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	body := (^string)(ud)
	delete(body^)
	free(body)
	g_collapse_writing = false
	if g_collapse_write_again {
		g_collapse_write_again = false
		project_collapse_write()
	}
}
