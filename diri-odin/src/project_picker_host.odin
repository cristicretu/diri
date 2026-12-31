package diri

// The new-chat project menu while "Runs on" names a host: folders there instead of on this Mac.
//
// The field empty, it lists the folders picked there lately and the host's repositories; words filter
// them. A path ("/srv/api", "~/src") lists the folders in it instead, and the row under the list uses
// that path once the host says it exists. "Choose folder..." starts at the home folder. Rows that only
// go deeper keep the menu open.
//
// Everything here is rebuilt when the text, an answer or the connection changes, never per frame.

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import rp "../rproto"

Pph_Kind :: enum u8 {
	Home,   // "No project"
	Folder, // picks it
	Open,   // goes into it; path is what the field then says
	Up,     // the same, one level up
}

Pph_Row :: struct {
	kind:  Pph_Kind,
	label: string,
	shown: string, // the path beside the name
	path:  string,
	root:  string, // the project here with the same repository, for its icon
	at:    rp.Folder,
	hl:    Folder_Hl,
}

g_pph: struct {
	arena:   virtual.Arena, // every string below, until the next build
	rows:    []Pph_Row,
	note:    string, // a line under the rows: still looking, can't reach it, no such folder
	typed:   string, // a path is being typed: this one ("" = not a path)
	target:  rp.Folder, // that path, once the host says it is a folder
	waiting: bool,   // for the host to say so
	enter:   bool,   // Return was pressed meanwhile
	placed:  int,    // the row this menu highlighted by itself
	key:     u64,
	q_buf:   [1024]u8, // the text it was built from
	q_len:   int,
}

@(private = "file")
pph_conn :: proc() -> ^Remote_Conn {
	hi := g_pp.host - 1
	return hi >= 0 && hi < len(g_remote.conns) ? g_remote.conns[hi] : nil
}

@(private = "file")
pph_name :: proc() -> string {
	hi := g_pp.host - 1
	return hi >= 0 && hi < len(g_remote.hosts) ? g_remote.hosts[hi].name : ""
}

pph_opened :: proc() {
	g_pph.key, g_pph.q_len, g_pph.enter, g_pph.placed = 0, 0, false, -1
	remote_folders_refresh(pph_conn())
}

// "/srv", "~", "~/src", and a Windows path either way round; "" for anything else.
pph_path :: proc(text: string) -> string {
	t := strings.trim_space(text)
	drive := len(t) >= 3 && t[1] == ':' && (t[2] == '/' || t[2] == '\\') && rp.is_abs(t)
	if drive do t, _ = strings.replace_all(t, "\\", "/", context.temp_allocator)
	return drive || t == "~" || strings.has_prefix(t, "~/") || strings.has_prefix(t, "/") ? t : ""
}

// "~/src/ap" -> "~/src", "ap". A root keeps its slash.
pph_split :: proc(path: string) -> (dir, rest: string) {
	i := strings.last_index_byte(path, '/')
	if i < 0 do return path, ""
	dir, rest = path[:i + 1], path[i + 1:]
	for len(dir) > 1 && dir[len(dir) - 1] == '/' && !(len(dir) == 3 && dir[1] == ':') do dir = dir[:len(dir) - 1]
	return
}

@(private = "file")
has_prefix_fold :: proc(s, p: string) -> bool {
	return len(s) >= len(p) && strings.equal_fold(s[:len(p)], p)
}

@(private = "file")
pph_note_waiting :: proc(app: ^App_State, cn: ^Remote_Conn, al: runtime.Allocator) -> string {
	id: Remote_Str = remote_conn_state(cn) == .Offline ? .Tip_Offline_Bare : .Folder_Looking
	return fmt.aprintf(rtr(app.locale, id), pph_name(), allocator = al)
}

// True when the rows were rebuilt.
pph_build :: proc(app: ^App_State) -> bool {
	h, cn := &g_pph, pph_conn()
	if cn == nil do return false
	q := field_str(&g_pp.field)
	q = q[:min(len(q), len(h.q_buf))]
	key: u64 = 14695981039346656037
	for b in transmute([]u8)q do key = (key ~ u64(b)) * 1099511628211
	key = (key ~ u64(sync.atomic_load(&cn.folders.gen))) * 1099511628211
	key = (key ~ u64(remote_conn_state(cn)) + 1) * 1099511628211
	key = max(key, 1)
	if key == h.key do return false
	if string(h.q_buf[:h.q_len]) != q do h.enter = false
	h.key = key
	h.q_len = copy(h.q_buf[:], q)
	virtual.arena_free_all(&h.arena)
	al := virtual.arena_allocator(&h.arena)
	h.note, h.typed, h.target, h.waiting = "", strings.clone(pph_path(q), al), {}, false
	rows := make([dynamic]Pph_Row, al)
	if len(h.typed) > 0 do pph_build_path(app, cn, &rows, al)
	else do pph_build_list(app, cn, strings.trim_space(q), &rows, al)
	if len(rows) == 0 && len(h.note) == 0 do h.note = tr(app.locale, .No_Matches)
	h.rows = rows[:]
	g_pp.row_count = len(rows)
	return true
}

@(private = "file")
pph_build_list :: proc(app: ^App_State, cn: ^Remote_Conn, q: string, rows: ^[dynamic]Pph_Row, al: runtime.Allocator) {
	toks := strings.fields(q, context.temp_allocator)
	home := remote_conn_home(cn)
	none := tr(app.locale, .No_Project)
	if has_prefix_fold(none, q) do append(rows, Pph_Row{kind = .Home, label = none})

	found := make([dynamic]rp.Folder, context.temp_allocator)
	for path in g_remote.hosts[g_pp.host - 1].folders {
		if d := remote_folders_dir(cn, path); len(d.at.path) > 0 do append(&found, d.at) // gone since: left out
	}
	recent := len(found)
	repos, known := remote_folders_repos(cn)
	repos_loop: for r in repos {
		for f in found[:recent] do if f.path == r.path do continue repos_loop
		append(&found, r)
	}
	// Names that match come before folders that only lie on a matching path.
	for by_path in ([2]bool{false, true}) do for f in found {
		if by_path && len(toks) == 0 do break
		row := Pph_Row{kind = .Folder, label = remote_folder_name(f.path)}
		buf: [1200]u8
		row.shown = folder_display_path(f.path, home, buf[:])
		if len(toks) > 0 {
			named := pp_label_match(toks, row.label, &row.hl)
			if named == by_path do continue
			if by_path {
				row.hl = {}
				all := true
				for t in toks do all &&= contains_ci(row.shown, t)
				if !all do continue
			}
		}
		row.at = {strings.clone(f.path, al), strings.clone(f.origin, al), strings.clone(f.branch, al)}
		row.path, row.label, row.shown = row.at.path, strings.clone(row.label, al), strings.clone(row.shown, al)
		row.root = strings.clone(remote_project_for_origin(app, f.origin), al)
		append(rows, row)
	}
	if !known do g_pph.note = pph_note_waiting(app, cn, al)
}

@(private = "file")
pph_build_path :: proc(app: ^App_State, cn: ^Remote_Conn, rows: ^[dynamic]Pph_Row, al: runtime.Allocator) {
	h := &g_pph
	dir, rest := pph_split(h.typed)
	d := remote_folders_dir(cn, dir)
	h.waiting = !d.known
	there := d
	if len(rest) > 0 {
		there = {}
		// Asked by itself only when it can be there: listed, or in a folder that can't be listed.
		ask := d.known && (len(d.names) == 0 || len(d.names) >= rp.FOLDER_NAMES_MAX)
		for n in d.names do ask ||= n == rest
		if ask {
			there = remote_folders_dir(cn, h.typed)
			h.waiting = !there.known
		}
	}
	h.target = {strings.clone(there.at.path, al), strings.clone(there.at.origin, al), strings.clone(there.at.branch, al)}

	base := strings.has_suffix(dir, "/") ? dir : strings.concatenate({dir, "/"}, al)
	if up, _ := pph_split(d.at.path); len(rest) == 0 && len(d.at.path) > 0 && up != d.at.path {
		if !strings.has_suffix(up, "/") do up = strings.concatenate({up, "/"}, context.temp_allocator)
		buf: [1200]u8
		home := remote_conn_home(cn)
		append(rows, Pph_Row{kind = .Up, label = "..", path = strings.clone(folder_display_path(up, home, buf[:]), al)})
	}
	for n in d.names {
		if !has_prefix_fold(n, rest) || n[0] == '.' && !strings.has_prefix(rest, ".") do continue
		row := Pph_Row{kind = .Open, label = strings.clone(n, al), path = strings.concatenate({base, n, "/"}, al)}
		if len(rest) > 0 do folder_hl_add(&row.hl, 0, len(rest))
		append(rows, row)
	}
	switch {
	case h.waiting:
		h.note = pph_note_waiting(app, cn, al)
	case len(h.target.path) == 0 && len(rows) == 0:
		h.note = rtr(app.locale, .Folder_None)
	}
}

// What Return takes when nobody moved the highlight: the path typed, or the first match.
pph_default :: proc(app: ^App_State) -> int {
	h := &g_pph
	if len(h.typed) > 0 {
		if len(h.target.path) > 0 || h.waiting do return len(h.rows)
		for r, i in h.rows do if r.kind == .Open do return i
		return len(h.rows)
	}
	if h.q_len == 0 {
		for r, i in h.rows do if pph_is_current(app, r) do return i
	}
	return 0
}

pph_sync :: proc(app: ^App_State) {
	h := &g_pph
	top, _ := behavior_top_overlay(&app.beh)
	sel := int(top.roving_index)
	kind, path, on_row := Pph_Kind.Home, "", sel >= 0 && sel < len(h.rows)
	if on_row do kind, path = h.rows[sel].kind, strings.clone(h.rows[sel].path, context.temp_allocator)
	typed := string(h.q_buf[:h.q_len]) != field_str(&g_pp.field)
	if !pph_build(app) do return
	if h.enter && len(h.target.path) > 0 {
		behavior_dismiss_top(&app.beh)
		pph_confirm(app, len(h.rows))
		return
	}
	want := pph_default(app)
	if !typed && sel != h.placed {
		want = len(h.rows)
		if on_row do for r, i in h.rows do if r.kind == kind && r.path == path do want = i
	} else {
		h.placed = want
	}
	if typed do g_pp.scroll = 0
	behavior_set_roving_count(&app.beh, ID_PROJECT_TARGET_MENU, i32(len(h.rows) + 1))
	behavior_set_roving_index(&app.beh, ID_PROJECT_TARGET_MENU, i32(want))
	behavior_set_overlay_bounds(&app.beh, ID_PROJECT_TARGET_MENU, pp_popup_rect())
	pp_follow(want)
}

// Rows on screen: the folders and the line under them.
pph_lines :: proc() -> int {
	return len(g_pph.rows) + (len(g_pph.note) > 0 ? 1 : 0)
}

pph_is_current :: proc(app: ^App_State, r: Pph_Row) -> bool {
	#partial switch r.kind {
	case .Home:
		return app.new_chat_group < 0 && remote_folder_now(app) == nil
	case .Folder:
		st, path, _ := ckm_remote_clone(app)
		return st == .Found && path == r.path
	}
	return false
}

@(private = "file")
pph_go :: proc(app: ^App_State, path: string) {
	to := strings.clone(path, context.temp_allocator) // a row's own string goes with the next build
	field_clear(&g_pp.field)
	_ = field_append_text(&g_pp.field, to)
	pp_sync(app)
}

// Row i was clicked or Return was pressed on it. True when the menu stays open for it.
pph_press :: proc(app: ^App_State, i: int) -> bool {
	h := &g_pph
	if i < 0 || i > len(h.rows) do return true
	if i == len(h.rows) {
		if len(h.typed) == 0 {
			pph_go(app, "~/")
			return true
		}
		h.enter = h.waiting
		return len(h.target.path) == 0
	}
	if r := h.rows[i]; r.kind == .Open || r.kind == .Up {
		pph_go(app, r.path)
		return true
	}
	return false
}

// Return with the menu open, before the overlay closes on it. True when it only went deeper.
pph_key :: proc(app: ^App_State, ev: Event) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_PROJECT_TARGET_MENU || g_pp.host <= 0 || ev.key != .Enter do return false
	pp_sync(app)
	if !pp_is_open(app) do return true // it had been pressed before the host answered
	return pph_press(app, int(top.roving_index))
}

pph_confirm :: proc(app: ^App_State, i: int) {
	h := &g_pph
	if i < 0 || i > len(h.rows) do return
	if i == len(h.rows) {
		remote_folder_pick(app, g_pp.host - 1, h.target)
		return
	}
	#partial switch r := h.rows[i]; r.kind {
	case .Home:   pp_pick_target(app, Project_Target_Entry{kind = .No_Project, group_idx = -1})
	case .Folder: remote_folder_pick(app, g_pp.host - 1, r.at)
	}
}

// The row under the list, and whether it does anything yet.
pph_foot :: proc(app: ^App_State) -> (label: string, ok: bool) {
	h := &g_pph
	if len(h.typed) == 0 do return tr(app.locale, .Choose_Folder), true
	t := strings.trim_right(h.typed, "/")
	return fmt.tprintf(rtr(app.locale, .Folder_Use), len(t) > 0 ? t : "/"), len(h.target.path) > 0
}
