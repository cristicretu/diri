package diri

// Remote hosts, app side: the hosts the user added (~/.diri-odin/hosts.json, written only by the
// app), the remote sessions this app knows (~/.diri-odin/remote-sessions.json), and the glue that
// makes a remote session an ordinary sidebar row + terminal pane.
//
// A remote session row is a .Terminal agent with id "r:<sid>". It lives in its project folder like
// any local terminal: the project is the local folder whose repository has the same origin
// (the canonical repo key), so one repo is one folder across machines. Spawning in a
// project asks the host for its own clone of that repo (`serve` looks under $HOME), else $HOME.
//
// Cost: remote_tick is a few integer compares per frame; files are written off the main thread
// on user actions only; sessions not shown hold no socket (the terminal attaches lazily when the
// row is first shown, like restored local terminals).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:sync"
import "../sysport/posix"
import rp "../rproto"

Remote_Host_Entry :: struct {
	name:      string,
	added:     i64,
	last_seen: i64, // unix; last time a frame arrived from it (remote_stats.odin)
	dest:      string,           // "user@host:port" from `ssh -G` ("" = not resolved yet; remote_hosts_dedupe.odin)
	aliases:   [dynamic]string,  // names of duplicates merged into this entry
	// Waking it when it is off (remote_wake.odin). No mac = it can't be woken.
	mac:       string, // "aa:bb:cc:dd:ee:ff"
	wake_addr: string, // where else to send the packet: a name or address outside this network ("" = nowhere)
	wake_port: int,    // at wake_addr (0 = WAKE_PORT)
	folders:   [dynamic]string, // picked there lately, newest first (remote_folders.odin)
}

Remote_Record :: struct {
	sid:     string,
	host:    string,
	agent:   Tui_Agent_Kind,
	cwd:     string,
	project: string,
	title:   string,
	named:   bool, // session_rename.odin
	parent:  string,
	ts:      i64,
	// term_end.odin: launch reconcile and the ended state
	touched:   bool,          // someone typed into it (persisted): kept, not removed, when it is gone at launch
	from_disk: bool,          // loaded at launch and not yet checked against its host's first list
	end_kind:  Term_End_Kind, // runtime: why the session is over (None = live)
	end_code:  i32,
	d1:        string,        // diri1_remote.odin: how to resume a session that came from Diri 1.0
	conv:      string,        // machine_move.odin: the conversation a moved session resumed
}

Remote_Term_Link :: struct {
	app_fd:  i32,
	host:    string,
	sid:     string,
	fg_seen: u32, // g_remote_fg_gen last looked at (remote_fg.odin)
	fg_gen:  u32, // this session's Fg report last applied
}

Remote_Registry :: struct {
	booted:        bool,
	no_persist:    bool, // tests / headless probes: never touch ~/.diri-odin
	hosts_path:    string,
	sessions_path: string,
	hosts:         [dynamic]Remote_Host_Entry,
	conns:         [dynamic]^Remote_Conn, // parallel to hosts
	list_seen:     [dynamic]int,          // parallel to hosts
	records:       [dynamic]Remote_Record,
	links:         [dynamic]Remote_Term_Link,
	closed:        [dynamic]string, // sids closed here: never re-adopted from a host list
	machine:       int,             // new sessions: 0 = this Mac, i+1 = hosts[i]
	cloud:         bool,            // new sessions: Claude's cloud, while machine = 0 (remote_cloud.odin)
	folder:        Remote_Folder_Pick, // new sessions: where on that host (remote_folders.odin)
	scope_machine: int,             // sidebar filter: 0 = all, 1 = this Mac, i+2 = hosts[i]
	origins:       map[string]Remote_Origin, // by project folder
	checkout_pill: Rect, // last ⌘T checkout pill (headless probes click it)
}

// Which repository a project folder is a clone of ("" = none), read from its git config. Read again
// after a while: the person may add or change the remote while the app runs.
Remote_Origin :: struct {
	key: string,
	at:  time.Tick,
}

REMOTE_ORIGIN_TTL :: 30 * time.Second
REMOTE_ORIGINS_MAX :: 2 * MAX_GROUPS

g_remote: Remote_Registry

REMOTE_ID_PREFIX :: "r:"

remote_agent_is :: proc(a: ^Agent_Thread) -> bool {
	return row_kind(a) == .Terminal && a.id_len > 2 && a.id_buf[0] == 'r' && a.id_buf[1] == ':'
}

remote_agent_sid :: proc(a: ^Agent_Thread) -> string {
	return remote_agent_is(a) ? string(a.id_buf[2:a.id_len]) : ""
}

remote_record_index :: proc(sid: string) -> int {
	for r, i in g_remote.records do if r.sid == sid do return i
	return -1
}

remote_host_index :: proc(name: string) -> int {
	for h, i in g_remote.hosts do if h.name == name do return i
	return remote_alias_index(name) // remote_hosts_dedupe.odin: a merged duplicate's old name
}

// Host of a remote row ("" for local rows).
remote_agent_host :: proc(a: ^Agent_Thread) -> string {
	if !remote_agent_is(a) do return ""
	ri := remote_record_index(remote_agent_sid(a))
	return ri >= 0 ? g_remote.records[ri].host : ""
}

remote_host_conn :: proc(name: string) -> ^Remote_Conn {
	if cn := remote_retired_conn(name); cn != nil do return cn
	hi := remote_host_index(name)
	return hi >= 0 ? g_remote.conns[hi] : nil
}

remote_host_state :: proc(name: string) -> Remote_Host_State {
	cn := remote_host_conn(name)
	return cn != nil ? remote_conn_state(cn) : .Offline
}

// ── Persistence ──────────────────────────────────────────────────────────────

Remote_Write_Job :: struct {
	path:  string,
	bytes: []u8,
}

@(private = "file")
write_work :: proc "c" (p: rawptr) {
	j := (^Remote_Write_Job)(p)
	cp: [1024]u8
	n := min(len(j.path), len(cp) - 1)
	copy(cp[:n], j.path[:n])
	diri_atomic_write_file(cstring(&cp[0]), raw_data(j.bytes), i32(len(j.bytes)))
}

@(private = "file")
write_done :: proc "c" (p: rawptr) {
	context = g_remote_ctx
	j := (^Remote_Write_Job)(p)
	delete(j.path)
	delete(j.bytes)
	free(j)
}

g_remote_ctx: runtime.Context

remote_write_file_bg :: proc(path: string, data: string) {
	if g_remote.no_persist || len(path) == 0 || !store_may_write(path) do return
	j := new(Remote_Write_Job)
	j.path = strings.clone(path)
	j.bytes = transmute([]u8)strings.clone(data)
	g_remote_ctx = context
	diri_os_dispatch_async_bg(write_work, write_done, j)
}

remote_hosts_json :: proc(hosts: []Remote_Host_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"hosts":[`, STORE_VERSION[.Hosts])
	for h, i in hosts {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		json_write_str(&sb, h.name)
		fmt.sbprintf(&sb, `,"added":%d,"last_seen":%d`, h.added, h.last_seen)
		remote_host_json_extra(&sb, h) // remote_hosts_dedupe.odin
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

remote_parse_hosts :: proc(data: []u8, allocator := context.allocator) -> [dynamic]Remote_Host_Entry {
	root, _ := store_parse(.Hosts, data)
	return remote_hosts_from_json(root, allocator)
}

remote_hosts_from_json :: proc(root: json.Object, allocator := context.allocator) -> [dynamic]Remote_Host_Entry {
	out := make([dynamic]Remote_Host_Entry, allocator)
	arr, _ := root["hosts"].(json.Array)
	for e in arr {
		o, ook := e.(json.Object)
		if !ook do continue
		name := json_obj_str(o, "name", "")
		if !remote_valid_target(name) do continue
		dup := false
		for h in out do if h.name == name do dup = true
		if dup do continue
		append(&out, Remote_Host_Entry{name = strings.clone(name, allocator), added = json_obj_i64(o, "added", 0), last_seen = json_obj_i64(o, "last_seen", 0)})
		remote_parse_host_extra(o, &out[len(out) - 1], allocator) // remote_hosts_dedupe.odin
	}
	return out
}

remote_sessions_json :: proc(recs: []Remote_Record, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"sessions":[`, STORE_VERSION[.Remote_Sessions])
	for r, i in recs {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"sid":`)
		json_write_str(&sb, r.sid)
		strings.write_string(&sb, `,"host":`)
		json_write_str(&sb, r.host)
		strings.write_string(&sb, `,"agent":`)
		json_write_str(&sb, fmt.tprint(r.agent))
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, r.cwd)
		strings.write_string(&sb, `,"project":`)
		json_write_str(&sb, r.project)
		strings.write_string(&sb, `,"title":`)
		json_write_str(&sb, r.title)
		if r.named do strings.write_string(&sb, `,"named":true`)
		strings.write_string(&sb, `,"parent":`)
		json_write_str(&sb, r.parent)
		if len(r.d1) > 0 {
			strings.write_string(&sb, `,"d1":`)
			json_write_str(&sb, r.d1)
		}
		if len(r.conv) > 0 {
			strings.write_string(&sb, `,"conv":`)
			json_write_str(&sb, r.conv)
		}
		if r.touched do strings.write_string(&sb, `,"touched":true`)
		fmt.sbprintf(&sb, `,"ts":%d}}`, r.ts)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

remote_agent_kind_from :: proc(s: string) -> Tui_Agent_Kind {
	for k in Tui_Agent_Kind do if fmt.tprint(k) == s do return k
	return .Shell
}

remote_parse_sessions :: proc(data: []u8, allocator := context.allocator) -> [dynamic]Remote_Record {
	root, _ := store_parse(.Remote_Sessions, data)
	return remote_sessions_from_json(root, allocator)
}

remote_sessions_from_json :: proc(root: json.Object, allocator := context.allocator) -> [dynamic]Remote_Record {
	out := make([dynamic]Remote_Record, allocator)
	arr, _ := root["sessions"].(json.Array)
	for e in arr {
		o, ook := e.(json.Object)
		if !ook do continue
		sid := json_obj_str(o, "sid", "")
		host := json_obj_str(o, "host", "")
		if !rp.valid_sid(sid) || !remote_valid_target(host) do continue
		append(&out, Remote_Record{
			sid = strings.clone(sid, allocator), host = strings.clone(host, allocator),
			agent = remote_agent_kind_from(json_obj_str(o, "agent", "Shell")),
			cwd = strings.clone(json_obj_str(o, "cwd", ""), allocator),
			project = strings.clone(json_obj_str(o, "project", ""), allocator),
			title = strings.clone(json_obj_str(o, "title", ""), allocator),
			named = json_obj_bool(o, "named", false),
			parent = strings.clone(json_obj_str(o, "parent", ""), allocator),
			ts = json_obj_i64(o, "ts", 0),
			touched = json_obj_bool(o, "touched", false), from_disk = true,
			d1 = strings.clone(json_obj_str(o, "d1", ""), allocator),
		})
	}
	return out
}

remote_save_hosts :: proc() {
	remote_write_file_bg(g_remote.hosts_path, remote_hosts_json(g_remote.hosts[:]))
}

remote_save_sessions :: proc() {
	remote_write_file_bg(g_remote.sessions_path, remote_sessions_json(g_remote.records[:]))
}

// ── Boot / tick ──────────────────────────────────────────────────────────────

remote_boot :: proc(app: ^App_State) {
	g_remote.booted = true
	if g_remote.no_persist do return
	dir := diri_ensure_data_dir()
	g_remote.hosts_path = fmt.aprintf("%s/hosts.json", dir)
	g_remote.sessions_path = fmt.aprintf("%s/remote-sessions.json", dir)
	if root, _ := store_open(.Hosts, g_remote.hosts_path); root != nil do g_remote.hosts = remote_hosts_from_json(root)
	if root, _ := store_open(.Remote_Sessions, g_remote.sessions_path); root != nil do g_remote.records = remote_sessions_from_json(root)
	for r in g_remote.records do remote_make_row(app, r, false)
	for h in g_remote.hosts {
		append(&g_remote.conns, remote_conn_start(h.name, lazy = true)) // no ssh until something needs the host
		append(&g_remote.list_seen, 0)
	}
	sandbox_probe_async() // an installed sandbox runtime shows the machine pill
	remote_dedupe_start() // remote_hosts_dedupe.odin: one entry per ssh destination
	if len(g_remote.records) > 0 do sbg_mark_dirty(app, false)
}

// Once per frame: boot after the first state sync, then adopt sessions hosts report.
remote_tick :: proc(app: ^App_State) {
	if !g_remote.booted {
		if !app.prefs_synced_once do return
		remote_boot(app)
	}
	for cn, hi in g_remote.conns {
		if cn == nil || cn.list_gen == g_remote.list_seen[hi] do continue
		g_remote.list_seen[hi] = cn.list_gen
		remote_reconcile(app, hi)
	}
	remote_stats_tick() // remote_stats.odin: remember when each host was last seen
	move_tick(app)      // machine_move.odin: a session moving between machines
}

// Sessions a host lists that this app has no row for (spawned by another client or an agent, or
// a lost sessions file) become rows; repo identity puts them in the right project folder.
remote_reconcile :: proc(app: ^App_State, hi: int) {
	remote_launch_reconcile(app, hi) // term_end.odin: stale records from the last run
	cn := g_remote.conns[hi]
	host := g_remote.hosts[hi].name
	changed := false
	sync_lock(cn)
	for l in cn.listed {
		if remote_record_index(l.sid) >= 0 do continue
		closed := false
		for c in g_remote.closed do if c == l.sid do closed = true
		if closed || !l.alive || remote_listed_is_chat(l.agent) do continue // chat turns are the daemon's (remote_chat_adopt.odin)
		project := remote_project_for_origin(app, l.origin)
		r := Remote_Record{
			sid = strings.clone(l.sid), host = strings.clone(host), agent = remote_agent_kind_from(l.agent),
			cwd = strings.clone(l.cwd), project = strings.clone(project), title = strings.clone(l.title),
			ts = diri_now_unix(),
		}
		append(&g_remote.records, r)
		remote_make_row(app, r, false)
		changed = true
	}
	sync_unlock(cn)
	if changed {
		remote_save_sessions()
		sbg_mark_dirty(app, true)
	}
}

// The local project folder whose repository has this origin key ("" = none).
remote_project_for_origin :: proc(app: ^App_State, key: string) -> string {
	if len(key) == 0 do return ""
	for g in 0 ..< app.group_count {
		p := strings.trim_right(string(app.groups[g].path_buf[:app.groups[g].path_len]), "/")
		if len(p) == 0 do continue
		if remote_project_origin(p) == key do return p
	}
	return ""
}

remote_group_for_path :: proc(app: ^App_State, path: string) -> int {
	if len(path) == 0 do return -1
	for g in 0 ..< app.group_count {
		if strings.trim_right(string(app.groups[g].path_buf[:app.groups[g].path_len]), "/") == path do return g
	}
	return -1
}

// Adds the sidebar row for a record (lazy: the terminal attaches when shown).
remote_make_row :: proc(app: ^App_State, r: Remote_Record, at_front: bool) -> int {
	id := strings.concatenate({REMOTE_ID_PREFIX, r.sid}, context.temp_allocator)
	if idx := find_agent_idx_by_id(app, id); idx >= 0 do return idx
	idx := -1
	if at_front {
		idx = alloc_agent_at_front(app)
	} else if app.agent_count < MAX_AGENTS {
		idx = app.agent_count
		app.agent_count += 1
	}
	if idx < 0 do return -1
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Terminal_Data{agent = r.agent},
		group   = remote_group_for_path(app, r.project),
		sort_ts = r.ts > 0 ? r.ts : diri_now_unix(),
	}
	a.id_len = copy(a.id_buf[:], id)
	a.parent_id_len = copy(a.parent_id_buf[:], r.parent)
	td := row_terminal(a)
	td.cwd_len = copy(td.cwd_buf[:], r.cwd)
	a.project_path_len = copy(a.project_path_buf[:], r.project)
	title := len(r.title) > 0 ? r.title : tui_agent_display_name(r.agent)
	a.title_len = copy(a.title_buf[:], title)
	a.named = r.named
	return idx
}

// Saves the row's name with its session on a host. False when the row isn't one.
remote_rename :: proc(a: ^Agent_Thread) -> bool {
	sid := remote_agent_sid(a)
	if len(sid) == 0 do return false
	for &r in g_remote.records {
		if r.sid != sid do continue
		delete(r.title)
		r.title = strings.clone(string(a.title_buf[:a.title_len]))
		r.named = a.named
		remote_save_sessions()
		break
	}
	return true
}

// ── Hosts ────────────────────────────────────────────────────────────────────

remote_add_host :: proc(name: string) -> int {
	if !remote_valid_target(name) do return -1
	if hi := remote_host_index(name); hi >= 0 do return hi
	append(&g_remote.hosts, Remote_Host_Entry{name = strings.clone(name), added = diri_now_unix()})
	append(&g_remote.conns, remote_conn_start(name, lazy = true))
	append(&g_remote.list_seen, 0)
	remote_conn_hold(g_remote.conns[len(g_remote.conns) - 1], REMOTE_HOLD_MS) // show its live state
	remote_save_hosts()
	remote_dedupe_start()
	return len(g_remote.hosts) - 1
}

remote_remove_host :: proc(name: string) {
	hi := remote_host_index(name)
	if hi < 0 do return
	remote_conn_stop(g_remote.conns[hi])
	remote_host_entry_free_extra(&g_remote.hosts[hi])
	delete(g_remote.hosts[hi].name)
	ordered_remove(&g_remote.hosts, hi)
	ordered_remove(&g_remote.conns, hi)
	ordered_remove(&g_remote.list_seen, hi)
	if g_remote.machine == hi + 1 do g_remote.machine = 0
	if g_remote.machine > hi + 1 do g_remote.machine -= 1
	g_remote.scope_machine = 0
	remote_save_hosts()
}

// ── Sessions ─────────────────────────────────────────────────────────────────

remote_new_sid :: proc() -> string {
	b: [6]u8
	x := remote_rand_u64()
	for i in 0 ..< len(b) do b[i] = u8(x >> (8 * uint(i)))
	return remote_hex(b[:])
}

remote_argv_for :: proc(agent: Tui_Agent_Kind) -> []string {
	if agent == .Shell || agent == .Generic do return nil
	bin := string(term_manifest_binary(agent))
	if len(bin) == 0 do return nil
	out := make([]string, 1, context.temp_allocator)
	out[0] = bin
	return out
}

// Starts `agent` (a shell when .Shell) on host `hi` in project `group_idx`; returns the new row.
// `command`: instead of the agent by its name alone. `folder`: where on the host, when one was picked.
// Works while the host is offline: the spawn is queued and runs when the link comes up.
remote_spawn :: proc(app: ^App_State, hi: int, agent: Tui_Agent_Kind, group_idx: int, parent_id := "", select := true, command: []string = nil, title := "", folder: ^Remote_Folder_Pick = nil) -> int {
	if hi < 0 || hi >= len(g_remote.hosts) || app.agent_count >= MAX_AGENTS do return -1
	project := ""
	if group_idx >= 0 && group_idx < app.group_count {
		project = strings.trim_right(string(app.groups[group_idx].path_buf[:app.groups[group_idx].path_len]), "/")
	}
	origin := folder != nil ? folder.origin : remote_project_origin(project)
	cwd := folder != nil ? folder.path : "" // "" = the host looks for its clone
	sid := remote_new_sid()
	r := Remote_Record{
		sid = sid, host = strings.clone(g_remote.hosts[hi].name), agent = agent, project = strings.clone(project), cwd = strings.clone(cwd),
		title = strings.clone(len(title) > 0 ? title : tui_agent_display_name(agent)), parent = strings.clone(parent_id), ts = diri_now_unix(),
	}
	append(&g_remote.records, r)
	frame := make([dynamic]u8)
	argv := len(command) > 0 ? command : remote_argv_for(agent)
	env := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Diri")
	remote_auth_prepare_tui(g_remote.conns[hi], g_remote.hosts[hi].name, agent, &env)
	rp.write_spawn(&frame, rp.Spawn_Req{
		sid = sid, agent = fmt.tprint(agent), title = r.title, argv = argv, cwd = cwd,
		env = env[:],
		cols = 96, rows = 30, flags = len(argv) > 0 ? rp.FLAG_RETURN_SHELL : 0, origin = origin,
	})
	remote_conn_push(g_remote.conns[hi], Remote_Cmd{kind = .Spawn, sid = strings.clone(sid), frame = frame[:]})
	remote_conn_kick(g_remote.conns[hi])
	remote_save_sessions()
	idx := remote_make_row(app, r, true)
	if idx >= 0 {
		if group_idx >= 0 do expand_project_if_valid(app, group_idx)
		if select do select_agent(app, idx)
		sbg_mark_dirty(app, true)
	}
	return idx
}

// The result is good until the next call.
remote_project_origin :: proc(project: string) -> string {
	return remote_project_origin_at(project, time.tick_now())
}

remote_project_origin_at :: proc(project: string, now: time.Tick) -> string {
	if len(project) == 0 do return ""
	if o, ok := &g_remote.origins[project]; ok {
		if time.tick_diff(o.at, now) < REMOTE_ORIGIN_TTL do return o.key
		if len(o.key) > 0 do delete(o.key)
		o^ = {rp.repo_origin_for_dir(project), now}
		return o.key
	}
	if len(g_remote.origins) >= REMOTE_ORIGINS_MAX { // the one read longest ago leaves
		oldest, at := "", now
		for k, o in g_remote.origins do if len(oldest) == 0 || time.tick_diff(o.at, at) > 0 do oldest, at = k, o.at
		_, gone := delete_key(&g_remote.origins, oldest)
		if len(gone.key) > 0 do delete(gone.key)
		delete(oldest)
	}
	key := rp.repo_origin_for_dir(project)
	g_remote.origins[strings.clone(project)] = {key, now}
	return key
}

remote_origins_destroy :: proc() {
	for k, o in g_remote.origins {
		delete(k)
		if len(o.key) > 0 do delete(o.key)
	}
	delete(g_remote.origins)
	g_remote.origins = nil
}

// ensure_terminal_spawned for "r:" rows: a terminal whose master end is a socketpair the host
// connection multiplexes.
remote_ensure_terminal :: proc(app: ^App_State, idx: int) -> ^Term_Session {
	a := &app.agents[idx]
	td := row_terminal(a)
	ri := remote_record_index(remote_agent_sid(a))
	if td == nil || ri < 0 do return nil
	rec := &g_remote.records[ri]
	cn := remote_host_conn(rec.host)
	if cn == nil do return nil
	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if app.terms[i] == nil {
			slot = i
			break
		}
	}
	if slot < 0 do return nil
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return nil
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	big: i32 = 1 << 20
	setsockopt(i32(sv[0]), 0xffff, 0x1002, &big, 4) // SOL_SOCKET, SO_RCVBUF
	setsockopt(i32(sv[1]), 0xffff, 0x1001, &big, 4) // SOL_SOCKET, SO_SNDBUF
	init_cols, init_rows, measured := app_initial_term_size(app)
	ts := term_session_create(init_cols, init_rows, app.dark_mode)
	ts.master_fd = i32(sv[0])
	ts.pid = -1
	ts.remote = true
	ts.launch_agent = rec.agent
	ts.agent_kind = rec.agent
	ts.launch_cwd_len = copy(ts.launch_cwd_buf[:], rec.cwd)
	term_end_attach_remote(ts, rec) // term_end.odin: host name, ended state already known
	diri_os_watch_extra_fd(ts.master_fd)
	app.terms[slot] = ts
	td.slot = slot
	for l, i in g_remote.links {
		if l.app_fd == ts.master_fd {
			unordered_remove(&g_remote.links, i)
			break
		}
	}
	append(&g_remote.links, Remote_Term_Link{app_fd = ts.master_fd, host = rec.host, sid = rec.sid})
	d1_remote_start(cn, rec) // diri1_remote.odin: a session from Diri 1.0 starts here
	remote_conn_push(cn, Remote_Cmd{
		kind = .Attach, sid = strings.clone(rec.sid), mux_fd = sv[1],
		cols = measured ? u16(ts.primary.cols) : 0, rows = measured ? u16(ts.primary.rows) : 0,
	})
	remote_conn_kick(cn) // opening a remote tab is a user action: connect now
	return ts
}

// term_session_resize hook for remote terminals.
remote_term_resize :: proc(app_fd: i32, cols, rows: int) {
	for l in g_remote.links {
		if l.app_fd != app_fd do continue
		if cn := remote_host_conn(l.host); cn != nil {
			remote_conn_push(cn, Remote_Cmd{kind = .Resize, sid = strings.clone(l.sid), cols = u16(cols), rows = u16(rows)})
		}
		return
	}
}

// Ends a remote session on the host and drops its record, even without a sidebar row.
remote_close_sid :: proc(sid: string) -> bool {
	ri := remote_record_index(sid)
	if ri < 0 do return false
	rec := g_remote.records[ri]
	if cn := remote_host_conn(rec.host); cn != nil {
		remote_conn_push(cn, Remote_Cmd{kind = .Kill, sid = strings.clone(sid)})
	}
	append(&g_remote.closed, strings.clone(sid))
	ordered_remove(&g_remote.records, ri)
	remote_save_sessions()
	return true
}

// close_session_at hook: closing a remote row ends the session on the host. True when it was one.
remote_on_close :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	if !remote_agent_is(a) do return false
	return remote_close_sid(remote_agent_sid(a))
}

// Sidebar machine filter (sbg_rebuild): false hides the row.
remote_scope_admits :: proc(a: ^Agent_Thread) -> bool {
	m := g_remote.scope_machine
	if m == 0 do return true
	host := remote_agent_host(a)
	if m == 1 do return len(host) == 0
	hi := m - 2
	return hi >= 0 && hi < len(g_remote.hosts) && g_remote.hosts[hi].name == host
}

@(private = "file")
sync_lock :: proc(cn: ^Remote_Conn) {
	sync.mutex_lock(&cn.mu)
}

@(private = "file")
sync_unlock :: proc(cn: ^Remote_Conn) {
	sync.mutex_unlock(&cn.mu)
}
