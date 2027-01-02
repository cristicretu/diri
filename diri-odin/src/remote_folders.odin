package diri

// Folders on a host, for the ⌘T project menu (project_picker_host.odin). The host lists its
// repositories, and the folders inside a path being typed. Answers stay with the link until the menu
// opens again; the folder picked there is where the next session on that host starts.
//
// A pick holds only for the host and project it was made with. Choosing another machine or project
// leaves it behind without anything having to clear it.

import "core:encoding/json"
import "core:slice"
import "core:strings"
import "core:sync"
import rp "../rproto"

REMOTE_DIRS_KEPT   :: 24
REMOTE_RECENTS_MAX :: 6

Remote_Dir :: struct {
	asked: string, // as the app wrote it: "~/src", "/srv"
	known: bool,   // the host has answered
	at:    rp.Folder, // at.path "" = no such folder
	names: []string,  // folders in it, sorted
}

Remote_Folders :: struct {
	// Under the link's mu.
	repos:       []rp.Folder, // sorted by name
	repos_known: bool,
	repos_asked: bool,
	dirs:        [dynamic]Remote_Dir, // oldest first
	gen:         u32, // atomic: goes up with every answer
	// Link thread only. "" = the repositories.
	reqs, sent:  [dynamic]string,
}

@(private = "file")
folder_clone :: proc(f: rp.Folder, allocator := context.allocator) -> rp.Folder {
	return {strings.clone(f.path, allocator), strings.clone(f.origin, allocator), strings.clone(f.branch, allocator)}
}

@(private = "file")
folder_free :: proc(f: rp.Folder) {
	delete(f.path)
	delete(f.origin)
	delete(f.branch)
}

@(private = "file")
dir_free :: proc(d: Remote_Dir) {
	delete(d.asked)
	folder_free(d.at)
	for n in d.names do delete(n)
	delete(d.names)
}

@(private = "file")
repos_free :: proc(repos: []rp.Folder) {
	for f in repos do folder_free(f)
	delete(repos)
}

remote_folders_destroy :: proc(cn: ^Remote_Conn) {
	fs := &cn.folders
	repos_free(fs.repos)
	for d in fs.dirs do dir_free(d)
	delete(fs.dirs)
	for k in fs.reqs do delete(k)
	for k in fs.sent do delete(k)
	delete(fs.reqs)
	delete(fs.sent)
	fs^ = {}
}

// ── Link thread ──────────────────────────────────────────────────────────────

remote_folders_request :: proc(cn: ^Remote_Conn, asked: string) {
	append(&cn.folders.reqs, strings.clone(asked))
}

remote_folders_flush :: proc(cn: ^Remote_Conn) {
	fs := &cn.folders
	for k in fs.reqs {
		if len(k) == 0 do rp.write_repo_list(&cn.out)
		else do rp.write_folder_list(&cn.out, k)
		append(&fs.sent, k)
	}
	clear(&fs.reqs)
}

// A new link: what the last one never answered is asked again.
remote_folders_relink :: proc(cn: ^Remote_Conn) {
	append(&cn.folders.reqs, ..cn.folders.sent[:])
	clear(&cn.folders.sent)
	remote_folders_flush(cn)
}

remote_folders_waiting :: proc(cn: ^Remote_Conn) -> bool {
	return len(cn.folders.reqs) > 0 || len(cn.folders.sent) > 0
}

@(private = "file")
answered :: proc(cn: ^Remote_Conn, asked: string) {
	for k, i in cn.folders.sent do if k == asked {
		delete(k)
		ordered_remove(&cn.folders.sent, i)
		return
	}
}

@(private = "file")
name_less :: proc(a, b: string) -> bool {
	n := min(len(a), len(b))
	for i in 0 ..< n do if x, y := folder_lower(a[i]), folder_lower(b[i]); x != y do return x < y
	return len(a) != len(b) ? len(a) < len(b) : a < b
}

remote_on_folder_listed :: proc(cn: ^Remote_Conn, payload: []u8) {
	asked, at, names, ok := rp.read_folder_listed(payload)
	if !ok do return
	mine := make([]string, len(names))
	for n, i in names do mine[i] = strings.clone(n)
	slice.sort_by(mine, name_less)
	d := Remote_Dir{strings.clone(asked), true, folder_clone(at), mine}
	sync.mutex_lock(&cn.mu)
	at_i := -1
	for e, i in cn.folders.dirs do if e.asked == asked do at_i = i
	if at_i >= 0 {
		dir_free(cn.folders.dirs[at_i])
		cn.folders.dirs[at_i] = d
	} else {
		dir_free(d) // forgotten since: the menu was opened again
	}
	sync.mutex_unlock(&cn.mu)
	answered(cn, asked)
	sync.atomic_add(&cn.folders.gen, 1)
	remote_request_render()
}

remote_on_repo_listed :: proc(cn: ^Remote_Conn, payload: []u8) {
	repos, ok := rp.read_repo_listed(payload)
	if !ok do return
	mine := make([]rp.Folder, len(repos))
	for f, i in repos do mine[i] = folder_clone(f)
	slice.sort_by(mine, proc(a, b: rp.Folder) -> bool {
		x, y := remote_folder_name(a.path), remote_folder_name(b.path)
		return x != y ? name_less(x, y) : name_less(a.path, b.path)
	})
	sync.mutex_lock(&cn.mu)
	repos_free(cn.folders.repos)
	cn.folders.repos = mine
	cn.folders.repos_known = true
	sync.mutex_unlock(&cn.mu)
	answered(cn, "")
	sync.atomic_add(&cn.folders.gen, 1)
	remote_request_render()
}

// ── Main thread: asking ──────────────────────────────────────────────────────

// The menu opens: look again. The repositories known so far stay listed until the host answers.
remote_folders_refresh :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.mutex_lock(&cn.mu)
	for d in cn.folders.dirs do dir_free(d)
	clear(&cn.folders.dirs)
	cn.folders.repos_asked = false
	sync.mutex_unlock(&cn.mu)
	remote_folders_look(cn)
	remote_conn_hold(cn, REMOTE_HOLD_MS)
	if remote_conn_state(cn) == .Offline do remote_conn_kick(cn) // it may be back: don't sit out the back-off
}

// Asks for the host's repositories, once until the next refresh.
remote_folders_look :: proc(cn: ^Remote_Conn) {
	if cn == nil do return
	sync.mutex_lock(&cn.mu)
	asked := cn.folders.repos_asked
	cn.folders.repos_asked = true
	sync.mutex_unlock(&cn.mu)
	if !asked do remote_conn_push(cn, Remote_Cmd{kind = .Folders})
}

remote_folders_repos :: proc(cn: ^Remote_Conn, allocator := context.temp_allocator) -> (repos: []rp.Folder, known: bool) {
	if cn == nil do return
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	repos = make([]rp.Folder, len(cn.folders.repos), allocator)
	for f, i in cn.folders.repos do repos[i] = folder_clone(f, allocator)
	return repos, cn.folders.repos_known
}

// What is in `asked` ("~", "~/src", "/srv"). Asks the host the first time.
remote_folders_dir :: proc(cn: ^Remote_Conn, asked: string, allocator := context.temp_allocator) -> (d: Remote_Dir) {
	if cn == nil || len(asked) == 0 do return
	sync.mutex_lock(&cn.mu)
	for e in cn.folders.dirs do if e.asked == asked {
		d = {strings.clone(e.asked, allocator), e.known, folder_clone(e.at, allocator), make([]string, len(e.names), allocator)}
		for n, i in e.names do d.names[i] = strings.clone(n, allocator)
		sync.mutex_unlock(&cn.mu)
		return
	}
	if len(cn.folders.dirs) >= REMOTE_DIRS_KEPT {
		dir_free(cn.folders.dirs[0])
		ordered_remove(&cn.folders.dirs, 0)
	}
	append(&cn.folders.dirs, Remote_Dir{asked = strings.clone(asked)})
	sync.mutex_unlock(&cn.mu)
	remote_conn_push(cn, Remote_Cmd{kind = .Folders, sid = strings.clone(asked)})
	return
}

remote_conn_home :: proc(cn: ^Remote_Conn) -> string {
	if cn == nil do return ""
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	return strings.clone(cn.host_home, context.temp_allocator)
}

// ── Main thread: the folder picked ───────────────────────────────────────────

Remote_Folder_Pick :: struct {
	host:       string, // "" = none
	group:      int,    // app.new_chat_group it was picked with
	using what: rp.Folder,
}

// "/srv/api" -> "api"; "/" stays.
remote_folder_name :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '/')
	return i >= 0 && i + 1 < len(path) ? path[i + 1:] : path
}

// The folder a session started on the new-session page goes to, when one was picked on this host.
remote_folder_now :: proc(app: ^App_State) -> ^Remote_Folder_Pick {
	f, hi := &g_remote.folder, ckm_host()
	if len(f.host) == 0 || hi < 0 || g_remote.hosts[hi].name != f.host || app.new_chat_group != f.group do return nil
	return f
}

remote_folder_drop :: proc() {
	f := &g_remote.folder
	delete(f.host)
	folder_free(f.what)
	f^ = {}
}

// Files the session under the project here that has the same repository, if one does.
remote_folder_pick :: proc(app: ^App_State, hi: int, what: rp.Folder) {
	if hi < 0 || hi >= len(g_remote.hosts) || len(what.path) == 0 do return
	picked := Remote_Folder_Pick{strings.clone(g_remote.hosts[hi].name), -1, folder_clone(what)}
	remote_folder_drop()
	picked.group = remote_group_for_path(app, remote_project_for_origin(app, picked.origin))
	app.new_chat_group = picked.group
	g_remote.folder = picked
	remote_recents_push(&g_remote.hosts[hi], picked.path)
	remote_save_hosts()
}

// What the project pill says.
new_session_project_label :: proc(app: ^App_State) -> string {
	if f := remote_folder_now(app); f != nil do return remote_folder_name(f.path)
	g := app.new_chat_group
	if k := space_draft_index(g); k >= 0 do return space_chat_label(app.locale, k)
	return g >= 0 && g < app.group_count ? group_label(&app.groups[g], app.locale) : tr(app.locale, .No_Project)
}

// ── The last few picked on each host (hosts.json) ────────────────────────────

remote_recents_push :: proc(h: ^Remote_Host_Entry, path: string) {
	mine := strings.clone(path)
	for f, i in h.folders do if f == path {
		delete(f)
		ordered_remove(&h.folders, i)
		break
	}
	inject_at(&h.folders, 0, mine)
	for len(h.folders) > REMOTE_RECENTS_MAX do delete(pop(&h.folders))
}

remote_recents_write :: proc(sb: ^strings.Builder, h: Remote_Host_Entry) {
	if len(h.folders) == 0 do return
	strings.write_string(sb, `,"folders":[`)
	for f, i in h.folders {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, f)
	}
	strings.write_byte(sb, ']')
}

remote_recents_read :: proc(o: json.Object, e: ^Remote_Host_Entry, allocator := context.allocator) {
	e.folders = make([dynamic]string, allocator)
	arr, _ := o["folders"].(json.Array)
	for v in arr {
		f, ok := v.(json.String)
		if ok && rp.is_abs(f) && len(e.folders) < REMOTE_RECENTS_MAX do append(&e.folders, strings.clone(f, allocator))
	}
}

remote_recents_free :: proc(e: ^Remote_Host_Entry) {
	for f in e.folders do delete(f)
	delete(e.folders)
	e.folders = nil
}
