package diri

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"

changes_take :: proc(rest: ^string, delim: u8 = 0) -> string {
	n := strings.index_byte(rest^, delim)
	if n < 0 {
		rest^ = ""
		return ""
	}
	part := rest^[:n]
	rest^ = rest^[n + 1:]
	return part
}

changes_oid :: proc(p: string) -> bool {
	if len(p) != 40 && len(p) != 64 do return false
	for c in p do if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	return true
}

// Porcelain v2 is a stream of NUL records. Never split the path on
// whitespace, including leading spaces and tabs.
changes_records :: proc(raw: string, r: ^Changes_Root, files: ^[dynamic]Changes_File) -> Changes_Error {
	rest := raw
	for len(rest) > 0 {
		rec := changes_take(&rest)
		if len(rec) < 3 || rec[1] != ' ' do return .Invalid
		if rec[0] == '#' {
			if strings.has_prefix(rec, "# branch.oid ") {
				if r.base != "" do return .Invalid
				r.base = rec[13:]
				r.unborn = r.base == "(initial)"
				if !r.unborn && !changes_oid(r.base) do return .Invalid
			}
			continue
		}
		if len(files^) >= 2000 do return .Output_Limit
		kind := rec[0]
		f := Changes_File{rel = rec[2:]}
		switch kind {
		case '?': f.status, f.unstaged = '?', true
		case '1','2','u':
			xy := changes_take(&f.rel, ' ')
			if len(xy) != 2 do return .Invalid
			f.staged, f.unstaged = xy[0] != '.', xy[1] != '.'
			r.staged |= f.staged
			n := kind == '1' ? 6 : (kind == '2' ? 7 : 8)
			for i in 0 ..< n {
				field := changes_take(&f.rel, ' ')
				if field == "" do return .Invalid
				if i == 0 && field[0] == 'S' do f.problem = .Untrusted
			}
			if kind == '2' {
				f.old = changes_take(&rest)
				if !changes_relative(f.old) do return .Invalid
			}
			if kind == 'u' do f.problem = .Conflict
		case: return .Invalid
		}
		if !changes_relative(f.rel) do return .Invalid
		append(files, f)
	}
	return r.base != "" ? .None : .Invalid
}

// `git rm --cached` leaves the file behind: git lists it as a staged removal and as untracked.
// Both are one path, so they are one row.
changes_join_kept :: proc(files: ^[dynamic]Changes_File) {
	tracked := make(map[string]int, context.temp_allocator)
	for f, i in files do if f.status != '?' do tracked[f.rel] = i
	kept := 0
	for f in files {
		if f.status == '?' {
			if i, twin := tracked[f.rel]; twin {
				if files[i].problem == .None do files[i].problem = .Kept
				continue
			}
		}
		files[kept] = f
		kept += 1
	}
	resize(files, kept)
}

// Join the two net-HEAD reports by exact path. Status entries absent
// from both are index changes cancelled by unstaged edits.
changes_merge :: proc(files: []Changes_File, names, stats: string) -> Changes_Error {
	by_path := make(map[string]int, context.temp_allocator)
	for f, i in files {
		if _, exists := by_path[f.rel]; exists do return .Invalid
		by_path[f.rel] = i
	}
	rest := names
	pending := make(map[string]bool, context.temp_allocator)
	for len(rest) > 0 {
		code := changes_take(&rest)
		if code == "" || strings.index_byte("AMDRTU", code[0]) < 0 do return .Invalid
		old := code[0] == 'R' ? changes_take(&rest) : ""
		path := changes_take(&rest)
		i, ok := by_path[path]
		// Touched but unchanged: status compares the bytes, --name-status only the time. A real
		// change also has a --numstat record, which is refused below.
		if !ok && code[0] == 'M' do continue
		if !ok || files[i].status != 0 || old != files[i].old do return .Invalid
		files[i].status = code[0]
		pending[path] = true
	}
	rest = stats
	for len(rest) > 0 {
		rec := changes_take(&rest)
		a, d := changes_take(&rec, '\t'), changes_take(&rec, '\t')
		old := ""
		if rec == "" {
			old = changes_take(&rest)
			rec = changes_take(&rest)
			if old == "" do return .Invalid
		}
		if !pending[rec] do return .Invalid
		delete_key(&pending, rec)
		f := &files[by_path[rec]]
		if f.old != old do return .Invalid
		if a == "-" && d == "-" {
			f.binary = true
		} else {
			add, ok := strconv.parse_int(a)
			del, valid := strconv.parse_int(d)
			if !ok || !valid || add < 0 || del < 0 do return .Invalid
			f.add, f.del = add, del
		}
	}
	// With diff.autoRefreshIndex off, --name-status can still report
	// an MM file whose worktree bytes match HEAD. --numstat omits it.
	for path in pending {
		f := &files[by_path[path]]
		if f.status != 'M' || !f.staged || !f.unstaged do return .Invalid
		f.status = 0
	}
	for &f in files {
		if f.status == 0 {
			f.status = 'M'
			if f.problem == .None do f.problem = .Offset
		}
	}
	return .None
}

changes_diff :: proc(g: ^Changes_Git, base, mode: string, file: ^Changes_File = nil, renames := true) -> string {
	args := make([dynamic]string, context.temp_allocator)
	common := DIFF_GIT_DIFF_ARGS
	append(&args, ..common[:])
	append(&args, "--ignore-submodules=all", mode)
	if !renames do append(&args, "--no-renames")
	if file == nil do append(&args, "-z")
	append(&args, base, "--")
	if file != nil {
		if file.old != "" do append(&args, file.old)
		append(&args, file.rel)
	}
	return changes_git(g, args[:], file == nil ? 2<<20 : 4<<20)
}

changes_check_attrs :: proc(g: ^Changes_Git, files: []Changes_File) -> bool {
	for start := 0; start < len(files); {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "check-attr", "-z", "filter", "--")
		first, bytes := start, 0
		for start < len(files) && bytes < 10000 {
			f := &files[start]
			append(&args, f.rel)
			if f.old != "" do append(&args, f.old)
			bytes += len(f.rel) + len(f.old) + 4
			start += 1
		}
		rest := changes_git(g, args[:])
		for &f in files[first:start] {
			for p in ([2]string{f.rel, f.old}) {
				if p == "" do continue
				if changes_take(&rest) != p || changes_take(&rest) != "filter" do return false
				attr := changes_take(&rest)
				if attr == "" do return false
				if attr != "unspecified" && attr != "unset" do f.problem = .Untrusted
			}
		}
		if rest != "" do return false
	}
	return true
}

changes_index :: proc(id: Changes_Identity) -> (Changes_Version, bool) {
	return changes_file_version(id.git_dir, "index")
}

changes_unchanged :: proc(g: ^Changes_Git, r: ^Changes_Root) -> bool {
	id, ok := changes_identity(g.cwd)
	idx, valid := changes_index(r.id)
	if !ok || id != r.id || !valid || idx != r.index do return false
	if r.unborn {
		out := changes_git(g, {"rev-parse", "--verify", "--quiet", "HEAD"}, config = true)
		return out == "" && g.err == .None
	}
	head := changes_git(g, {"rev-parse", "--verify", "HEAD"})
	return strings.trim_right(head, "\r\n") == r.base && g.err == .None
}

changes_scan_root :: proc(s: ^Changes_Snapshot, parent, name: string, deadline: i64) {
	scratch: virtual.Arena
	_ = virtual.arena_init_growing(&scratch)
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	g := Changes_Git{cwd = fmt.tprintf("%s/%s", parent, name), deadline = deadline}
	r := Changes_Root{prefix = name}
	ok: bool
	r.id, ok = changes_identity(g.cwd)
	reason := Changes_Error.Untrusted
	defer if reason != .None do changes_issue(s, name, g.err != .None ? g.err : reason)
	if !ok {
		if changes_shared(g.cwd) do reason = .Shared
		return
	}
	for other in s.roots do if other.id.work_id == r.id.work_id do return
	if !changes_prepare(&g, r.id) do return
	r.index, ok = changes_index(r.id)
	if !ok do return
	files := make([dynamic]Changes_File, context.temp_allocator)
	// Status pairs renames through the index, the diff against the work tree. After a rename and a
	// rewrite they disagree about what was renamed; without renames both name the same paths.
	for renames in ([2]bool{true, false}) {
		clear(&files)
		r.base, r.staged = "", false
		status := changes_git(&g, {"status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--ignore-submodules=all", renames ? "--find-renames" : "--no-renames"})
		reason = changes_records(status, &r, &files)
		if reason != .None do return
		if r.unborn do r.base = strings.trim_right(changes_git(&g, {"hash-object", "-t", "tree", "--stdin"}), "\r\n")
		reason = .Invalid
		if !changes_oid(r.base) do return
		if len(files) == 0 do break
		changes_join_kept(&files)
		names := changes_diff(&g, r.base, "--name-status", renames = renames)
		stats := changes_diff(&g, r.base, "--numstat", renames = renames)
		if g.err != .None do return
		if changes_merge(files[:], names, stats) == .None {
			if !changes_check_attrs(&g, files[:]) do return
			for f in files do if f.staged && f.problem != .None && f.problem != .Kept do r.staged = false
			break
		}
		if !renames do return
	}
	reason = .Changed
	if !changes_unchanged(&g, &r) do return
	a := virtual.arena_allocator(&s.arena)
	r.id.top = strings.clone(r.id.top, a)
	r.id.git_dir = strings.clone(r.id.git_dir, a)
	r.id.common = strings.clone(r.id.common, a)
	r.base, r.prefix = strings.clone(r.base, a), strings.clone(name, a)
	slice.sort_by_cmp(files[:], proc(a, b: Changes_File) -> slice.Ordering {return slice.Ordering(ftree_path_cmp(a.rel, b.rel))})
	reason = .Output_Limit
	total := s.bytes
	for f in files do total += len(name)+1+len(f.rel)+(f.old == "" ? 0 : len(name)+1+len(f.old))
	if len(s.files)+len(files) > 8000 || total > 4<<20 do return
	s.bytes = total
	for &f in files {
		f.root = len(s.roots)
		f.project = fmt.aprintf("%s/%s", name, f.rel, allocator = a)
		f.rel = f.project[len(name)+1:]
		if f.old != "" {
			f.previous = fmt.aprintf("%s/%s", name, f.old, allocator = a)
			f.old = f.previous[len(name)+1:]
		}
		append(&s.files, f)
	}
	append(&s.roots, r)
	reason = .None
}
