package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

Changes_Kind :: enum { Unknown, Single, Parent, Empty, Failed }
Changes_Error :: enum { None, Denied, Broken, Untrusted, Changed, Timeout, Output_Limit, Entry_Limit, Repo_Limit, Missing_Git, Invalid, Binary, Large, Conflict, Offset, Kept, Shared }
Changes_Root :: struct {
	id: Changes_Identity,
	prefix, base: string,
	index: Changes_Version,
	staged, unborn: bool,
}
Changes_File :: struct {
	root: int,
	rel, old, project, previous: string,
	status: u8,
	staged, unstaged, binary: bool,
	add, del: int,
	problem: Changes_Error,
}
Changes_Issue :: struct {name: string, reason: Changes_Error}

// One arena per published snapshot. Only the UI thread changes its reference
// count. A worker holding a reference can read it even after closing the pane.
Changes_Snapshot :: struct {
	arena: virtual.Arena,
	refs: int,
	kind: Changes_Kind,
	roots: [dynamic]Changes_Root,
	files: [dynamic]Changes_File,
	issues: [dynamic]Changes_Issue,
	bytes: int,
}

changes_snapshot :: proc() -> ^Changes_Snapshot {
	s := new(Changes_Snapshot, runtime.heap_allocator())
	s.refs = 1
	_ = virtual.arena_init_growing(&s.arena, 16<<10)
	a := virtual.arena_allocator(&s.arena)
	s.files = make([dynamic]Changes_File, a)
	s.roots = make([dynamic]Changes_Root, a)
	s.issues = make([dynamic]Changes_Issue, a)
	return s
}

changes_release :: proc(s: ^Changes_Snapshot) {
	if s == nil do return
	s.refs -= 1
	if s.refs == 0 {
		virtual.arena_destroy(&s.arena)
		free(s, runtime.heap_allocator())
	}
}

changes_issue :: proc(s: ^Changes_Snapshot, name: string, reason: Changes_Error) {
	append(&s.issues, Changes_Issue{strings.clone(name, virtual.arena_allocator(&s.arena)), reason})
}

Changes_Git :: struct {
	cwd: string,
	deadline: i64,
	options: [dynamic]string,
	err: Changes_Error,
	said: string, // why the last command failed, in git's words
}

changes_git :: proc(g: ^Changes_Git, args: []string, limit := 2<<20, probe := false, config := false, stdin: ^os.File = nil) -> string {
	if g.err != .None do return ""
	ms := min(2000, int(g.deadline - dterm_now_ms()))
	if ms <= 0 {
		g.err = .Timeout
		return ""
	}
	git := workspace_find_bin("git")
	if !path_abs(git) {
		g.err = .Missing_Git
		return ""
	}
	t := context.temp_allocator
	cmd := make([dynamic]string, t)
	append(&cmd, git, "--no-pager", "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false",
	       "-c", "diff.autoRefreshIndex=false", "-c", "core.quotePath=false", "-c", "core.hooksPath=" + ("NUL" when ODIN_OS == .Windows else "/dev/null"),
	       "-c", "submodule.recurse=false", "-c", "protocol.allow=never", "-c", "commit.gpgSign=false")
	append(&cmd, ..g.options[:])
	append(&cmd, ..args)
	env := make([dynamic]string, t)
	base, _ := os.environ(t)
	for kv in base {
		if len(kv) >= 4 && strings.equal_fold(kv[:4], "GIT_") || strings.has_prefix(kv, "LC_ALL=") do continue
		append(&env, kv)
	}
	append(&env, "GIT_TERMINAL_PROMPT=0", "GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL=", "LC_ALL=C")
	st, out, stderr, err := proc_exec({command = cmd[:], working_dir = g.cwd, env = env[:], stdin = stdin}, t, ms, {limit, 8192})
	if err == .Timeout do g.err = .Timeout
	else if err == .Short_Buffer do g.err = .Output_Limit
	else if err != nil || !st.exited do g.err = .Broken
	else if st.exit_code != 0 {
		if config && st.exit_code == 1 && len(out) == 0 && len(stderr) == 0 do return ""
		if probe && st.exit_code == 128 && strings.has_prefix(string(stderr), "fatal: not a git repository") do return ""
		g.err = .Broken
		g.said = diff_git_first_error_line(string(stderr), string(out))
	}
	return g.err == .None ? string(out) : ""
}

// Never run a work-tree command with an inherited clean or process driver.
// A configured driver (commonly LFS) only restricts files using that attribute.
changes_prepare :: proc(g: ^Changes_Git, id: Changes_Identity) -> bool {
	now, ok := changes_identity(g.cwd)
	if !ok || now != id do return false
	out := changes_git(g, {"rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"})
	parts := strings.split(strings.trim_right(out, "\r\n"), "\n", context.temp_allocator)
	if len(parts) != 3 do return false
	for p, i in ([3]string{id.top, id.git_dir, id.common}) {
		if !path_same(path_own(strings.trim_suffix(parts[i], "\r")), p) do return false
	}
	cfg := changes_git(g, {"config", "--includes", "--null", "--name-only", "--get-regexp", "^filter\\..*\\.(clean|smudge|process)$"}, config = true)
	g.options = make([dynamic]string, context.temp_allocator)
	append(&g.options, fmt.tprintf("--git-dir=%s", id.git_dir), fmt.tprintf("--work-tree=%s", id.top))
	for k in strings.split_iterator(&cfg, "\x00") {
		if k == "" do continue
		i := strings.last_index_byte(k, '.')
		if i <= 7 || len(g.options) > 256 do return false
		driver := k[7:i]
		for c in driver {
			if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_' || c == '-' || c == '.') do return false
		}
		for suffix in ([]string{"clean=", "smudge=", "process=", "required=false"}) do append(&g.options, "-c", fmt.tprintf("filter.%s.%s", driver, suffix))
	}
	return g.err == .None
}

changes_skip_dir :: proc(name: string) -> bool {
	if name == "" || name[0] == '.' do return true
	switch strings.to_lower(name, context.temp_allocator) {
	case "node_modules", "vendor", "target", "dist", "build", "cache", "caches", "__pycache__", "deriveddata": return true
	}
	return false
}

// Only called for an explicit local project. No child Git processes are
// started for a workspace hint. Unknown failures never authorize descent.
changes_discover :: proc(cwd: string, hint := false) -> ^Changes_Snapshot {
	s := changes_snapshot()
	s.kind = .Failed
	if !path_abs(cwd) || !os.is_dir(cwd) {
		changes_issue(s, "", .Denied)
		return s
	}
	end := dterm_now_ms() + 12000
	parent := wtc_realpath(cwd)
	g := Changes_Git{cwd = cwd, deadline = end}
	probe := changes_git(&g, {"rev-parse", "--is-inside-work-tree", "--show-toplevel"}, probe = true)
	if g.err != .None {
		changes_issue(s, "", g.err)
		return s
	}
	if strings.has_prefix(probe, "true\n") || strings.has_prefix(probe, "true\r\n") {
		s.kind = .Single
		return s
	}
	// Only a folder that is about to be searched has to be local and not a link. An ordinary
	// repository on a network drive or behind a symlink opens as it always did.
	if !changes_local(cwd) || changes_dir_id(cwd) == {} {
		changes_issue(s, "", .Denied)
		return s
	}
	home, _ := os.user_home_dir(context.temp_allocator)
	if probe != "" || !changes_local(parent) || parent == "/private/tmp" || parent == "/tmp" || home == "" || changes_dir_id(parent) == changes_dir_id(path_own(home)) {
		changes_issue(s, "", .Denied)
		return s
	}
	ancestor := parent
	for {
		if _, e := changes_info(fmt.tprintf("%s/.git", ancestor)); e != .Not_Exist {
			changes_issue(s, "", .Broken)
			return s
		}
		i := strings.last_index_byte(ancestor, '/')
		if i < 0 do break
		ancestor = ancestor[:i]
	}
	entries, err := os.read_directory_by_path(parent, 257, context.temp_allocator)
	if err != nil {
		changes_issue(s, "", .Denied)
		return s
	}
	names := make([dynamic]string, context.temp_allocator)
	if len(entries) > 256 do changes_issue(s, "", .Entry_Limit)
	for entry in entries[:min(len(entries), 256)] {
		name := entry.name
		if changes_skip_dir(name) || entry.type != .Directory do continue
		top := fmt.tprintf("%s/%s", parent, name)
		when ODIN_OS == .Windows {
			if changes_windows_hidden(top) do continue
		}
		if !changes_relative(name) || changes_dir_id(top) == {} {
			changes_issue(s, name, .Denied)
			continue
		}
		if _, e := changes_info(fmt.tprintf("%s/.git", top)); e == .Not_Exist do continue
		append(&names, name)
	}
	slice.sort_by_cmp(names[:], proc(a, b: string) -> slice.Ordering {return slice.Ordering(ftree_name_cmp(a, b))})
	if len(names) > 16 do changes_issue(s, "", .Repo_Limit)
	if len(names) == 0 {
		if len(s.issues) == 0 do s.kind = .Empty
		return s
	}
	s.kind = .Parent
	if hint do return s
	for name in names[:min(16, len(names))] {
		if dterm_now_ms() >= end {
			changes_issue(s, name, .Timeout)
			break
		}
		changes_scan_root(s, parent, name, min(end, dterm_now_ms()+4000))
	}
	if len(s.roots) == 0 do s.kind = .Failed
	return s
}
