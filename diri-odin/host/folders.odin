package main

// Folders for the app's project menu: the repositories under the home folder, and what is in one
// folder while a path is typed. Only names of folders leave the host, never files.

import "core:os"
import "core:strings"
import "core:time"
import rp "../rproto"

REPO_SCAN_MAX    :: 20000 // entries looked at, as find_repo
REPO_SCAN_BUDGET :: 1500 * time.Millisecond // terminals wait meanwhile: a slow disk gives what it has by then

// "~/src/" -> "/home/me/src"; "" when it is not a path from the root or the home folder.
folder_abs :: proc(path: string, home: string) -> string {
	p := path
	when ODIN_OS == .Windows do p, _ = strings.replace_all(p, "\\", "/", context.temp_allocator)
	if p == "~" || strings.has_prefix(p, "~/") do p = strings.concatenate({strings.trim_right(home, "/"), p[1:]}, context.temp_allocator)
	if !rp.is_abs(p) || strings.index_byte(p, 0) >= 0 do return ""
	t := strings.trim_right(p, "/")
	if len(t) == 0 do return "/"
	if len(t) == 2 && t[1] == ':' do return strings.concatenate({t, "/"}, context.temp_allocator)
	return t
}

folder_info :: proc(path: string) -> rp.Folder {
	return {path = path, origin = rp.repo_origin_for_dir(path, context.temp_allocator), branch = repo_branch(path)}
}

serve_folder_list :: proc(s: ^Serve, asked: string) {
	path := folder_abs(asked, home_dir())
	if len(path) == 0 || !os.is_dir(path) {
		rp.write_folder_listed(&s.out, asked, {}, nil)
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	folder_names(path, &names, rp.FOLDER_NAMES_MAX)
	rp.write_folder_listed(&s.out, asked, folder_info(path), names[:])
}

// Every repository find_repo could answer with, nearest to the home folder first.
list_repos :: proc(home: string, budget := REPO_SCAN_BUDGET) -> []rp.Folder {
	out := make([dynamic]rp.Folder, context.temp_allocator)
	curr := make([dynamic]Repo_Dir, 0, 256, context.temp_allocator)
	next := make([dynamic]Repo_Dir, 0, 256, context.temp_allocator)
	append(&curr, Repo_Dir{home, 0})
	visited := 0
	start := time.tick_now()
	for depth := 0; depth <= 3 && len(curr) > 0; depth += 1 {
		clear(&next)
		for d in curr {
			if visited >= REPO_SCAN_MAX || len(out) >= rp.FOLDER_REPOS_MAX || time.tick_since(start) > budget do return out[:]
			if depth > 0 && probe_git_entry(d.path) != .None {
				append(&out, folder_info(d.path))
				continue
			}
			if depth < 3 do find_repo_enqueue_subdirs(d.path, depth + 1, &next, &visited)
		}
		curr, next = next, curr
	}
	return out[:]
}

serve_repo_list :: proc(s: ^Serve) {
	rp.write_repo_listed(&s.out, list_repos(home_dir()))
}
