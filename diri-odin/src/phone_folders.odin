package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Quick folders (⌘P) for the iPhone app: searches the same folder-index.tsv and folder-recents.txt
// that the Mac palette keeps in ~/.diri-odin, and opening a folder adds it as a project if needed.

Phone_Folders_Cache :: struct {
	mu:            sync.Mutex,
	index:         Folder_Index,
	index_stamp:   u64,
	index_path:    string,
	home:          string,
	recents:       [dynamic]string,
	recents_stamp: u64,
	recents_path:  string,
	walking:       bool, // atomic
}

@(private = "file")
g_pf: Phone_Folders_Cache

@(private = "file")
pf_stat_stamp :: proc(path: string) -> u64 {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0
	ns := time.to_unix_nanoseconds(fi.modification_time)
	return u64(ns) ~ (u64(fi.size) << 40) ~ 1
}

phone_folders_reset :: proc() {
	sync.mutex_guard(&g_pf.mu)
	folder_index_destroy(&g_pf.index)
	g_pf.index_stamp = 0
	delete(g_pf.index_path)
	g_pf.index_path = ""
	delete(g_pf.home)
	g_pf.home = ""
	for r in g_pf.recents do delete(r)
	delete(g_pf.recents)
	g_pf.recents = nil
	g_pf.recents_stamp = 0
	delete(g_pf.recents_path)
	g_pf.recents_path = ""
}

@(private = "file")
pf_load_recents_locked :: proc(path: string) {
	for r in g_pf.recents do delete(r)
	clear(&g_pf.recents)
	raw, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	text := string(raw)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_right(strings.trim_space(line), "/")
		if len(l) == 0 || !path_abs(l) do continue
		if len(g_pf.recents) >= FOLDER_MAX_RECENTS do break
		dup := false
		for r in g_pf.recents do if r == l { dup = true; break }
		if !dup do append(&g_pf.recents, strings.clone(l))
	}
}

@(private = "file")
pf_save_recents_locked :: proc(path: string) {
	if len(path) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	for r in g_pf.recents do fmt.sbprintf(&sb, "%s\n", r)
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, sb.buf[:]) != nil do return
	_ = os.rename(tmp, path)
	g_pf.recents_stamp = pf_stat_stamp(path)
}

@(private = "file")
pf_push_recent_locked :: proc(path: string) {
	clean := strings.trim_right(path, "/")
	if len(clean) == 0 do return
	for r, i in g_pf.recents {
		if r == clean {
			s := g_pf.recents[i]
			ordered_remove(&g_pf.recents, i)
			inject_at(&g_pf.recents, 0, s)
			return
		}
	}
	inject_at(&g_pf.recents, 0, strings.clone(clean))
	for len(g_pf.recents) > FOLDER_MAX_RECENTS {
		delete(pop(&g_pf.recents))
	}
}

@(private = "file")
Walk_Job :: struct {
	home:       string,
	index_path: string,
}

@(private = "file")
pf_kick_walk :: proc(home, index_path: string) {
	when ODIN_TEST do return
	if sync.atomic_exchange(&g_pf.walking, true) do return
	job := new(Walk_Job)
	job.home = strings.clone(home)
	job.index_path = strings.clone(index_path)
	t := thread.create_and_start_with_poly_data(job, proc(j: ^Walk_Job) {
		defer {
			delete(j.home)
			delete(j.index_path)
			free(j)
			sync.atomic_store(&g_pf.walking, false)
		}
		idx: Folder_Index
		folder_walk(j.home, &idx)
		idx.built_unix = diri_now_unix()
		ok := len(idx.entries) > 1
		if ok do _ = folder_index_save(&idx, j.index_path)
		stamp := pf_stat_stamp(j.index_path)
		sync.mutex_lock(&g_pf.mu)
		if ok && g_pf.home == j.home && g_pf.index_path == j.index_path {
			folder_index_destroy(&g_pf.index)
			g_pf.index = idx
			g_pf.index_stamp = stamp
		} else {
			folder_index_destroy(&idx)
		}
		sync.mutex_unlock(&g_pf.mu)
	}, self_cleanup = true)
	if t == nil {
		delete(job.home)
		delete(job.index_path)
		free(job)
		sync.atomic_store(&g_pf.walking, false)
	}
}

@(private = "file")
pf_sync_locked :: proc(home, data_dir: string) -> (need_walk: bool) {
	idx_path := fmt.tprintf("%s/folder-index.tsv", data_dir)
	rec_path := fmt.tprintf("%s/folder-recents.txt", data_dir)
	if g_pf.home != home || g_pf.index_path != idx_path {
		folder_index_destroy(&g_pf.index)
		g_pf.index_stamp = 0
		delete(g_pf.home)
		g_pf.home = strings.clone(home)
		delete(g_pf.index_path)
		g_pf.index_path = strings.clone(idx_path)
	}
	if g_pf.recents_path != rec_path {
		delete(g_pf.recents_path)
		g_pf.recents_path = strings.clone(rec_path)
		g_pf.recents_stamp = 0
	}
	rs := pf_stat_stamp(rec_path)
	if rs != g_pf.recents_stamp {
		pf_load_recents_locked(rec_path)
		g_pf.recents_stamp = rs
	}
	is := pf_stat_stamp(idx_path)
	if is != 0 && is != g_pf.index_stamp {
		next: Folder_Index
		if folder_index_load(&next, idx_path, home) {
			folder_index_destroy(&g_pf.index)
			g_pf.index = next
		} else {
			folder_index_destroy(&next)
		}
		g_pf.index_stamp = is
	}
	if len(g_pf.index.entries) <= 1 || diri_now_unix() - g_pf.index.built_unix > FOLDER_INDEX_MAX_AGE {
		need_walk = true
	}
	return
}

@(private = "file")
folder_section_wire :: proc(s: Cmd_Section) -> string {
	#partial switch s {
	case .Folder_Projects: return "projects"
	case .Folder_Recent:   return "recent"
	case .Folder_Results:  return "results"
	}
	return "results"
}

@(private = "file")
Group_Paths :: struct {
	paths: [dynamic]string, // cloned into temp_allocator? No: heap, freed by caller
	ids:   [dynamic]string,
}

phone_folders :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	q_raw, _ := phone_query(r, "q")
	q := strings.trim_space(q_raw)
	if len(q) > 255 do q = clip_utf8(q, 255)
	limit := FOLDER_MAX_RESULTS
	if lstr, has := phone_query(r, "limit"); has {
		if n, ok := phone_parse_uint(lstr, FOLDER_MAX_RESULTS); ok && n > 0 do limit = n
	}

	gp: Group_Paths
	defer {
		for s in gp.paths do delete(s)
		for s in gp.ids do delete(s)
		delete(gp.paths)
		delete(gp.ids)
	}
	reached := phone_on_main(&gp, proc(d: ^Daemon, g: ^Group_Paths) {
		for &gr in d.state.groups {
			p := strings.trim_right(gr.path, "/")
			if len(p) == 0 || !path_abs(p) do continue
			append(&g.paths, strings.clone(p))
			append(&g.ids, strings.clone(phone_group_id(&gr)))
		}
	})
	if !reached {
		phone_unavailable(res)
		return
	}

	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	data_dir := phone_data_dir()

	results: [FOLDER_MAX_RESULTS]Folder_Result
	count := 0
	indexing := false
	need_walk := false
	idx_path := ""

	sync.mutex_lock(&g_pf.mu)
	need_walk = pf_sync_locked(home, data_dir)
	idx_path = strings.clone(g_pf.index_path, context.temp_allocator)

	pinned := make([dynamic]Folder_Pinned, 0, len(gp.paths) + len(g_pf.recents), context.temp_allocator)
	for p in gp.paths {
		dup := false
		for e in pinned do if e.path == p { dup = true; break }
		if !dup do append(&pinned, Folder_Pinned{path = p, tier = .Project})
	}
	for rec in g_pf.recents {
		dup := false
		for e in pinned do if e.path == rec { dup = true; break }
		if !dup do append(&pinned, Folder_Pinned{path = rec, tier = .Recent})
	}
	for &p in pinned do p.flags = folder_index_flags_for(&g_pf.index, p.path)

	count = folder_search(&g_pf.index, pinned[:], home, q, results[:limit])
	indexing = (need_walk || sync.atomic_load(&g_pf.walking)) && len(g_pf.index.entries) <= 1
	sync.mutex_unlock(&g_pf.mu)

	if need_walk do pf_kick_walk(home, idx_path)

	proj_by_path := make(map[string]string, len(gp.paths) + 4, context.temp_allocator)
	for i in 0 ..< len(gp.paths) do proj_by_path[gp.paths[i]] = gp.ids[i]

	sb := strings.builder_make(0, 8 * 1024, context.temp_allocator)
	fmt.sbprintf(&sb, `{{"indexing":%v,"items":[`, indexing)
	disp_buf: [600]u8
	for i in 0 ..< count {
		it := &results[i]
		path := folder_result_path(it)
		name := folder_result_name(it)
		disp := folder_display_path(path, home, disp_buf[:])
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		phone_json_str(&sb, name)
		strings.write_string(&sb, `,"path":`)
		phone_json_str(&sb, path)
		strings.write_string(&sb, `,"displayPath":`)
		phone_json_str(&sb, disp)
		fmt.sbprintf(&sb, `,"section":"%s","git":%v`, folder_section_wire(it.section), (it.flags & FOLDER_FLAG_GIT) != 0)
		if pid, ok := proj_by_path[path]; ok && len(pid) > 0 {
			strings.write_string(&sb, `,"projectID":`)
			phone_json_str(&sb, pid)
		}
		if it.hl_n > 0 {
			strings.write_string(&sb, `,"highlights":[`)
			for k in 0 ..< it.hl_n {
				if k > 0 do strings.write_byte(&sb, ',')
				fmt.sbprintf(&sb, `[%d,%d]`, it.hl[k][0], it.hl[k][1])
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
Open_Folder_Args :: struct {
	path:       string,
	project_id: string, // heap
	name:       string, // heap
}

phone_folders_open :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	raw := strings.trim_space(json_obj_str(o, "path", ""))
	if len(raw) == 0 {
		phone_error(res, 400, "missing folder path")
		return
	}
	for c in transmute([]u8)raw do if c < 0x20 || c == 0x7f {
		phone_error(res, 400, "that isn't a folder path")
		return
	}
	full := phone_expand_home(raw)
	if len(full) == 0 || !path_abs(full) || !os.is_dir(full) {
		phone_error(res, 404, "that folder isn't on your Mac")
		return
	}
	if len(full) > 1 do full = strings.trim_right(full, "/")

	args := Open_Folder_Args{path = full}
	reached := phone_on_main(&args, proc(d: ^Daemon, a: ^Open_Folder_Args) {
		gi := phone_ensure_group(d, a.path)
		if gi >= 0 && gi < len(d.state.groups) {
			a.project_id = strings.clone(phone_group_id(&d.state.groups[gi]))
			a.name = strings.clone(d.state.groups[gi].name)
		} else {
			a.name = strings.clone(a.path[folder_basename_off(a.path):])
		}
		phone_list_changed()
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	defer delete(args.project_id)
	defer delete(args.name)

	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	data_dir := phone_data_dir()
	sync.mutex_lock(&g_pf.mu)
	_ = pf_sync_locked(home, data_dir)
	pf_push_recent_locked(full)
	pf_save_recents_locked(g_pf.recents_path)
	sync.mutex_unlock(&g_pf.mu)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"path":`)
	phone_json_str(&sb, full)
	if len(args.project_id) > 0 {
		strings.write_string(&sb, `,"projectID":`)
		phone_json_str(&sb, args.project_id)
	}
	strings.write_string(&sb, `,"name":`)
	phone_json_str(&sb, args.name)
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

_ :: json.Null
