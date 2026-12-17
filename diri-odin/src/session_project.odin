package diri

// The project of a session an agent opens in a folder. A folder no project holds becomes one, as it
// does when a person opens it.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Whether the project at `gp` holds `dir`. The home folder as a project holds only itself: everything
// is under it.
project_holds :: proc(gp, dir, home: string) -> bool {
	g, p := strings.trim_right(path_clean(gp), "/"), strings.trim_right(path_clean(dir), "/")
	if len(g) == 0 || len(p) == 0 do return false
	if path_same(g, p) do return true
	if path_same(g, strings.trim_right(path_clean(home), "/")) do return false
	return len(p) > len(g) && p[len(g)] == '/' && path_same(p[:len(g)], g)
}

// The innermost project holding `dir`, -1 when none does.
project_for_dir :: proc(st: ^Store_State, dir, home: string) -> int {
	best, best_len := -1, 0
	for g, i in st.groups do if len(g.path) > best_len && project_holds(g.path, dir, home) do best, best_len = i, len(g.path)
	return best
}

// Daemon: finds or adds the project for `cwd`. -1 (no project) for the home folder, scratch folders
// and ones that don't exist.
session_project_for :: proc(d: ^Daemon, cwd: string) -> int {
	home := strings.trim_right(path_clean(os.get_env("HOME", context.temp_allocator)), "/")
	dir := strings.trim_right(path_clean(cwd), "/")
	if len(dir) < 2 || !path_abs(dir) do return -1
	if g := project_for_dir(&d.state, dir, home); g >= 0 do return g
	root := resolve_canonical_repo_root(dir) // a worktree belongs to its repo's project
	if g := project_for_dir(&d.state, root, home); g >= 0 do return g
	if path_same(root, home) do root = dir // dotfiles kept in a repo at home
	if path_same(root, home) || !os.is_dir(root) || path_is_scratch(root) do return -1
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"add_group","name":`)
	json_write_str(&sb, root[strings.last_index_byte(root, '/') + 1:])
	strings.write_string(&sb, `,"path":`)
	json_write_str(&sb, root)
	strings.write_byte(&sb, '}')
	daemon_handle_client_line(d, -1, strings.to_string(sb))
	return project_for_dir(&d.state, root, home)
}

// The project an open_session op names: its number, or the one its folder belongs to.
session_op_project :: proc(d: ^Daemon, obj: json.Object, cwd: string) -> int {
	if json_obj_bool(obj, "project_from_cwd", false) do return session_project_for(d, cwd)
	return json_obj_int(obj, "group_idx", 0)
}

// "~/code/x" as agents write it.
path_expand_home :: proc(p: string) -> string {
	if p != "~" && !strings.has_prefix(p, "~/") && !(ODIN_OS == .Windows && strings.has_prefix(p, "~\\")) do return p
	return fmt.tprintf("%s%s", strings.trim_right(os.get_env("HOME", context.temp_allocator), "/"), p[1:])
}
