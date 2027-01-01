package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// Only display paths are relative to the project. Git always receives literal
// paths relative to one verified top, including both names of a rename.
Changes_Id :: struct {
	device: u64,
	inode: u128,
}

Changes_Version :: struct {
	id: Changes_Id,
	size: i64,
	mtime: time.Time,
}

changes_relative :: proc(p: string) -> bool {
	if p == "" || path_drive_len(p) != 0 || !utf8.valid_string(p) || strings.contains_any(p, "\x00\r\n") do return false
	when ODIN_OS == .Windows {
		if strings.contains_any(p, "\\:") do return false
	}
	rest := p
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || strings.equal_fold(part, ".git") do return false
		when ODIN_OS == .Windows {
			if strings.trim_right(part, ". ") != part do return false
		}
	}
	return p[len(p)-1] != '/'
}

changes_project_rel :: proc(parent, raw: string) -> string {
	p := path_own(raw)
	if path_abs(p) {
		if len(parent) == 0 || len(p) <= len(parent) || p[len(parent)] != '/' || !path_same(p[:len(parent)], parent) do return ""
		p = p[len(parent)+1:]
	}
	return changes_relative(p) && strings.contains(p, "/") ? p : ""
}

changes_local :: proc(p: string) -> bool {
	if !path_abs(p) || strings.has_prefix(p, "//") || strings.has_prefix(p, "\\\\") || strings.contains_any(p, "\r\n\x00") || !utf8.valid_string(p) do return false
	when ODIN_OS == .Windows {
		if path_drive_len(p) != 2 || len(p) <= 3 || !changes_local_drive(p) do return false
	}
	return len(p) > 1
}

changes_info :: proc(p: string) -> (os.File_Info, os.Error) {
	fi, err := os.lstat(p, context.temp_allocator)
	when ODIN_OS == .Windows {
		if err == nil do return changes_windows_info(p, fi)
	}
	return fi, err
}

changes_version :: proc(fi: os.File_Info) -> Changes_Version {
	return {{fi.device, fi.inode}, fi.size, fi.modification_time}
}

changes_dir_id :: proc(path: string) -> Changes_Id {
	fi, err := changes_info(path)
	when ODIN_OS != .Windows {
		if err == nil && fi.type == .Directory && !diri_changes_local_dir(strings.clone_to_cstring(path, context.temp_allocator)) do return {}
	}
	if err != nil || fi.type != .Directory || fi.inode == 0 do return {}
	return {fi.device, fi.inode}
}

// Refuse links at every component. A missing tail is allowed only for a
// deletion, never as evidence of an accessible file.
changes_file_version :: proc(top, rel: string) -> (Changes_Version, bool) {
	if !changes_relative(rel) || changes_dir_id(top) == {} do return {}, false
	for i in 0 ..= len(rel) {
		if i < len(rel) && rel[i] != '/' do continue
		fi, err := changes_info(fmt.tprintf("%s/%s", top, rel[:i]))
		if err == .Not_Exist do return {}, true
		if err != nil || fi.inode == 0 do return {}, false
		if i == len(rel) do return changes_version(fi), fi.type == .Regular
		if fi.type != .Directory || changes_dir_id(fmt.tprintf("%s/%s", top, rel[:i])) == {} do return {}, false
	}
	return {}, false
}

changes_read :: proc(path: string, version: Changes_Version, limit: int) -> (string, bool) {
	if version.id == {} || version.size < 0 || version.size > i64(limit) do return "", false
	f, err := os.open(path)
	if err != nil do return "", false
	defer os.close(f)
	info, stat_err := os.fstat(f, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || changes_version(info) != version do return "", false
	data := make([]u8, int(version.size), context.temp_allocator)
	n, _ := os.read_full(f, data)
	after, e := changes_info(path)
	return string(data), n == len(data) && e == nil && changes_version(after) == version
}

changes_pointer :: proc(path, prefix: string) -> string {
	fi, err := changes_info(path)
	if err != nil || fi.type != .Regular do return ""
	body, ok := changes_read(path, changes_version(fi), 8192)
	if !ok || !strings.has_prefix(body, prefix) do return ""
	value := strings.trim_suffix(strings.trim_suffix(body[len(prefix):], "\n"), "\r")
	if value == "" || strings.contains_any(value, "\x00\r\n") do return ""
	return path_own(value)
}

// Git writes relative pointers too. Resolve them component by component so
// that ".." cannot conceal a symlink.
changes_resolve :: proc(base, raw: string) -> string {
	if raw == "" do return ""
	p, rest := base, raw
	if path_abs(raw) {
		if !changes_local(raw) do return ""
		p, rest = raw[:path_drive_len(raw)], raw[path_drive_len(raw)+1:]
	}
	for part in strings.split_iterator(&rest, "/") {
		if part == "." || part == "" do continue
		if part == ".." {
			k := strings.last_index_byte(p, '/')
			if k < 0 do return ""
			p = p[:k]
			continue
		}
		p = fmt.tprintf("%s/%s", p, part)
		if changes_dir_id(p) == {} do return ""
	}
	return changes_local(p) ? p : ""
}

Changes_Identity :: struct {
	top, git_dir, common: string,
	work_id, git_id, common_id: Changes_Id,
}

// Made with `git clone --shared` or `--reference`.
changes_shared :: proc(top: string) -> bool {
	_, e := changes_info(fmt.tprintf("%s/.git/objects/info/alternates", top))
	return e == nil
}

changes_identity :: proc(top: string) -> (Changes_Identity, bool) {
	x := Changes_Identity{top = top, work_id = changes_dir_id(top)}
	if x.work_id == {} || !path_same(wtc_realpath(top), top) do return {}, false
	k := strings.last_index_byte(top,'/')
	if k <= 0 || changes_dir_id(top[:k]) == {} do return {}, false
	marker := fmt.tprintf("%s/.git", top)
	fi, err := changes_info(marker)
	if err != nil do return {}, false
	x.git_dir = marker
	if fi.type == .Regular {
		x.git_dir = changes_resolve(top, changes_pointer(marker, "gitdir: "))
		if x.git_dir == "" do return {}, false
	}
	x.git_id = changes_dir_id(x.git_dir)
	if x.git_id == {} do return {}, false
	x.common = x.git_dir
	cp := fmt.tprintf("%s/commondir", x.git_dir)
	if _, ce := changes_info(cp); ce != .Not_Exist {
		x.common = changes_resolve(x.git_dir, changes_pointer(cp, ""))
		if x.common == "" || !strings.has_prefix(x.git_dir, fmt.tprintf("%s/worktrees/", x.common)) do return {}, false
		back := changes_pointer(fmt.tprintf("%s/gitdir", x.git_dir), "")
		if !strings.has_suffix(back, "/.git") || !path_same(changes_resolve(x.git_dir, back[:len(back)-5]), top) do return {}, false
	} else if !strings.has_prefix(x.git_dir, fmt.tprintf("%s/", top)) {
		return {}, false
	}
	x.common_id = changes_dir_id(x.common)
	for p in ([]string{fmt.tprintf("%s/config", x.common), fmt.tprintf("%s/HEAD", x.git_dir), fmt.tprintf("%s/index", x.git_dir)}) {
		if f, e := changes_info(p); e != .Not_Exist && (e != nil || f.type != .Regular) do return {}, false
	}
	// Neither a symlinked object store nor an alternates file is part
	// of the verified metadata boundary.
	if changes_dir_id(fmt.tprintf("%s/objects", x.common)) == {} do return {}, false
	for alt in ([]string{"alternates","http-alternates"}) {
		if _, e := changes_info(fmt.tprintf("%s/objects/info/%s", x.common, alt)); e != .Not_Exist do return {}, false
	}
	return x, x.common_id != {}
}
