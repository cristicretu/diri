package diri

// Window layout across quit / relaunch, app-side in ~/.diri-odin/layout.json (never state.json):
// every split tree (directions + ratios), what each pane holds, the focused pane, the shown split / session / home, and whether the sidebar is collapsed.
//
//   {"version":2,"sidebar_open":true,
//    "splits":[{"focused":1,"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"d":"col","r":0.5,"a":{"p":1},"b":{"p":2}}},
//               "panes":[{"k":"chat","id":"t-1"},{"k":"draft","project":"/repo"},{"k":"term",...}]}],
//    "active":{"split":0}}            (or {"pane":{...}} for a single session, {"home":"/repo"} for ⌘T)
//
// Pane kinds: chat (daemon thread id), note (note agent id), term (agent, cwd, project, title,
// resume, ts: restored as a lazy terminal that spawns when shown), browser (url), diff (cwd, src
// thread, scope), draft (new-session pane: project path). Panes whose session is gone are dropped;
// a split left with < 2 panes dissolves. Chat scroll positions are not kept: after a relaunch every chat opens at its end.
//
// Cost: one ~200 byte signature hash per frame; on change the file is serialized (< 2 KB) and
// written off the main thread (tmp + rename), at most every LAYOUT_SAVE_INTERVAL seconds.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

LAYOUT_SAVE_INTERVAL :: 0.25

Layout_Store :: struct {
	path:        string, // heap; empty = no persistence (tests, perf replay)
	restored:    bool,   // restore ran (saves start only after it, so a cold boot never wipes the file)
	last_sig:    u64,
	saved_hash:  u64,    // hash of the bytes last handed to the writer
	dirty:       bool,
	last_write:  f64,
	writing:     bool,
	write_again: bool,
}

layout_default_path :: proc() -> string {
	return fmt.aprintf("%s/layout.json", diri_ensure_data_dir())
}

@(private = "file")
fnv_mix :: #force_inline proc(h: ^u64, v: u64) {
	x := v
	for _ in 0 ..< 8 {
		h^ = (h^ ~ (x & 0xFF)) * 0x100000001b3
		x >>= 8
	}
}

@(private = "file")
fnv_bytes :: proc(b: []u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for c in b do h = (h ~ u64(c)) * 0x100000001b3
	return h
}

// Cheap per-frame fingerprint of everything the file records (no allocation, no strings).
layout_signature :: proc(app: ^App_State) -> u64 {
	h: u64 = 0xcbf29ce484222325
	fnv_mix(&h, u64(app.active_agent + 1))
	fnv_mix(&h, u64(app.agent_count))
	fnv_mix(&h, u64(app.split_home_draft))
	fnv_mix(&h, u64(app.new_chat_group + 2))
	fnv_mix(&h, app.sidebar_open ? 1 : 0)
	fnv_mix(&h, g_dv.list_hidden ? 1 : 0)
	fnv_mix(&h,u64(g_dv.mode))
	if m := g_dv.multi; m != nil do fnv_mix(&h,m.layout_rev)
	fnv_mix(&h, u64(app.home_drafts.rev))
	fnv_mix(&h, u64(app.checkout.choices_rev))
	fnv_mix(&h, sbg_tree_saved_sig(app)) // sidebar_tree.odin: collapsed parent rows
	fnv_mix(&h, app.sbg.up.on ? 1 : 0) // sidebar_gather.odin
	fnv_mix(&h, g_agent_tab_rev) // browser_agent_tab.odin
	fnv_mix(&h, canvas_saved_sig()) // canvas.odin: where the canvas was last left
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active do continue
		fnv_mix(&h, sp.lead)
		fnv_mix(&h, u64(si + 1) << 32 | u64(sp.pane_count) << 8 | u64(sp.focused))
		for pi in 0 ..< sp.pane_count {
			fnv_mix(&h, u64(sp.panes[pi] + 1) << 32 | u64(sp.draft_serial[pi]))
		}
		for ni in 0 ..< sp.node_count {
			nd := sp.nodes[ni]
			fnv_mix(&h, nd.fold ? 1 : 0)
			fnv_mix(&h, u64(nd.dir) | u64(u8(nd.pane)) << 8 | u64(u8(nd.a)) << 16 | u64(u8(nd.b)) << 24 | u64(transmute(u32)nd.ratio) << 32)
		}
	}
	return h
}

// Call once per frame. Returns true while a trailing save still needs one more frame.
layout_store_tick :: proc(app: ^App_State) -> (keep_alive: bool) {
	ls := &app.layout_store
	if len(ls.path) == 0 || !ls.restored do return false
	sig := layout_signature(app)
	if sig != ls.last_sig {
		ls.last_sig = sig
		ls.dirty = true
	}
	if !ls.dirty do return false
	if app.elapsed_sec - ls.last_write < LAYOUT_SAVE_INTERVAL && app.elapsed_sec >= ls.last_write do return true
	ls.dirty = false
	ls.last_write = app.elapsed_sec
	layout_store_save(app)
	return false
}

// ── Encode ───────────────────────────────────────────────────────────────────

group_path :: proc(app: ^App_State, g: int) -> string {
	if g < 0 || g >= app.group_count || app.groups[g].path_len <= 0 do return ""
	return sidebar_group_path(&app.groups[g])
}

@(private = "file")
layout_group_by_path :: proc(app: ^App_State, path: string) -> int {
	want := strings.trim_right(path, "/")
	if len(want) == 0 do return -1
	for gi in 0 ..< app.group_count {
		if path_same(strings.trim_right(group_path(app, gi), "/"), want) do return gi
	}
	return -1
}

@(private = "file")
write_kv :: proc(sb: ^strings.Builder, key, val: string) {
	strings.write_byte(sb, ',')
	json_write_str(sb, key)
	strings.write_byte(sb, ':')
	json_write_str(sb, val)
}

layout_write_agent :: proc(app: ^App_State, sb: ^strings.Builder, ai: int) {
	if ai < 0 || ai >= app.agent_count {
		strings.write_string(sb, `{"k":"none"}`)
		return
	}
	a := &app.agents[ai]
	id := agent_id(a)
	switch row_kind(a) {
	case .Chat:
		if len(id) == 0 {
			strings.write_string(sb, `{"k":"none"}`)
			return
		}
		strings.write_string(sb, `{"k":"chat"`)
		write_kv(sb, "id", id)
	case .Note:
		strings.write_string(sb, `{"k":"note"`)
		write_kv(sb, "id", id)
	case .Terminal:
		if remote_agent_is(a) { // remote.odin rows restore by id (remote-sessions.json owns them)
			strings.write_string(sb, `{"k":"remote"`)
			write_kv(sb, "id", id)
			break
		}
		strings.write_string(sb, `{"k":"term"`)
		write_kv(sb, "agent", fmt.tprint(row_term_agent(a)))
		write_kv(sb, "cwd", row_cwd(a))
		write_kv(sb, "project", string(a.project_path_buf[:a.project_path_len]))
		write_kv(sb, "title", string(a.title_buf[:a.title_len]))
		if icon := row_terminal(a).icon; icon != 0 do fmt.sbprintf(sb, `,"icon":%d`, int(icon))
		if len(row_resume_id(a)) > 0 do write_kv(sb, "resume", row_resume_id(a))
		if len(row_dterm_id(a)) > 0 {
			write_kv(sb, "dt", row_dterm_id(a))
		} else {
			write_kv(sb, "row", id) // not started yet: keeps its id
		}
		if len(row_d1_sid(a)) > 0 do write_kv(sb, "d1_sid", row_d1_sid(a))
		fmt.sbprintf(sb, `,"ts":%d`, a.sort_ts)
	case .Browser:
		url := ""
		if bt := row_browser(app, a); bt != nil do url = browser_tab_url(bt)
		strings.write_string(sb, `{"k":"browser"`)
		write_kv(sb, "url", url)
		if bt := row_browser(app, a); bt != nil && bt.chat_len > 0 {
			write_kv(sb, "chat", agent_tab_chat(bt))
			if bt.name_len > 0 do write_kv(sb, "tab", agent_tab_name(bt))
		}
		write_kv(sb, "project", group_path(app, a.group))
	case .Phone:
		strings.write_string(sb, `{"k":"phone"`)
		write_kv(sb, "project", group_path(app, a.group))
		if pp := app_phone_for_agent(app, ai); pp != nil && pp.has_device {
			write_kv(sb, "surface", phone_device_surface_id(&pp.device))
			write_kv(sb, "device", phone_device_name(&pp.device))
			if pp.landscape do strings.write_string(sb, `,"landscape":true`)
		}
	case .Diff:
		strings.write_string(sb, `{"k":"diff"`)
		write_kv(sb, "cwd", diff_view_cwd())
		write_kv(sb, "src", diff_view_tid())
		fmt.sbprintf(sb, `,"scope":%d`, int(g_dv.scope))
		if m := g_dv.multi; m != nil {
			if m.wanted != "" do write_kv(sb,"changes_file",m.wanted)
			strings.write_string(sb,`,"changes_folds":[`)
			count := 0
			for path in m.pending_folds {
				if count > 0 do strings.write_byte(sb,',')
				json_write_str(sb,path)
				count += 1
			}
			for n in g_dv.ctree.nodes {
				if count >= 64 do break
				if n.entry >= 0 || n.path == "" || !g_dv.ccollapsed[dv_key(&g_dv,n.path)] do continue
				if count > 0 do strings.write_byte(sb,',')
				json_write_str(sb,n.path)
				count += 1
			}
			strings.write_byte(sb,']')
		}
		if g_dv.mode == .Files {
			strings.write_string(sb, `,"mode":"files"`)
			if g_fv.doc != nil do write_kv(sb, "file", fv_rel(g_fv.doc))
		}
	case .Plugin:
		strings.write_string(sb, `{"k":"plugin"`)
		write_kv(sb, "plugin_id", row_plugin_id(a))
		write_kv(sb, "project", group_path(app, a.group))
		if a.pinned do strings.write_string(sb, `,"pinned":true`)
	}
	if a.named && row_kind(a) != .Chat {
		strings.write_string(sb, `,"named":true`)
		if row_kind(a) != .Terminal do write_kv(sb, "title", string(a.title_buf[:a.title_len]))
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
layout_write_node :: proc(sb: ^strings.Builder, sp: ^Split_Tab, n: int) {
	if n < 0 || n >= sp.node_count {
		strings.write_string(sb, `{"p":0}`)
		return
	}
	nd := sp.nodes[n]
	if nd.dir == .Leaf {
		fmt.sbprintf(sb, nd.fold ? `{{"p":%d,"f":1}}` : `{{"p":%d}}`, nd.pane)
		return
	}
	fmt.sbprintf(sb, `{{"d":"%s","r":%.4f,"a":`, nd.dir == .Row ? "row" : "col", nd.ratio)
	layout_write_node(sb, sp, int(nd.a))
	strings.write_string(sb, `,"b":`)
	layout_write_node(sb, sp, int(nd.b))
	strings.write_byte(sb, '}')
}

layout_serialize :: proc(app: ^App_State, sb: ^strings.Builder) {
	fmt.sbprintf(sb, `{{"version":%d,"sidebar_open":%v,"splits":[`, STORE_VERSION[.Layout], app.sidebar_open)
	active_si := split_active_index(app)
	out_k, active_k := 0, -1
	for si in 0 ..< MAX_SPLITS {
		sp := &app.splits[si]
		if !sp.active || sp.pane_count < 2 do continue
		split_tree_ensure(sp)
		if out_k > 0 do strings.write_byte(sb, ',')
		if si == active_si do active_k = out_k
		fmt.sbprintf(sb, `{{"focused":%d,`, sp.focused)
		if l := split_pane_of_key(sp, sp.lead); l > 0 do fmt.sbprintf(sb, `"lead":%d,`, l)
		strings.write_string(sb, `"panes":[`)
		for pi in 0 ..< sp.pane_count {
			if pi > 0 do strings.write_byte(sb, ',')
			if split_is_draft(sp, pi) {
				strings.write_string(sb, `{"k":"draft"`)
				write_kv(sb, "project", group_path(app, sp.draft_group[pi]))
				strings.write_byte(sb, '}')
			} else {
				layout_write_agent(app, sb, sp.panes[pi])
			}
		}
		strings.write_string(sb, `],"tree":`)
		layout_write_node(sb, sp, 0)
		strings.write_byte(sb, '}')
		out_k += 1
	}
	strings.write_string(sb, `],"active":`)
	if active_k >= 0 {
		fmt.sbprintf(sb, `{{"split":%d}}`, active_k)
	} else if app.active_agent >= 0 && app.active_agent < app.agent_count {
		strings.write_string(sb, `{"pane":`)
		layout_write_agent(app, sb, app.active_agent)
		strings.write_byte(sb, '}')
	} else {
		strings.write_string(sb, `{"home":`)
		json_write_str(sb, group_path(app, app.new_chat_group))
		strings.write_byte(sb, '}')
	}
	home_draft_write_json(app, sb) // home_drafts.odin: ,"drafts":[...] when any
	checkout_write_json(&app.checkout, sb) // checkout.odin: ,"checkouts":[...] when any
	sbg_tree_write_json(app, sb) // sidebar_tree.odin: ,"collapsed_trees":[...] when any
	if app.sbg.up.on do strings.write_string(sb, `,"active_on_top":true`) // sidebar_gather.odin
	if g_dv.list_hidden do strings.write_string(sb, `,"files_list_hidden":true`) // diff_view.odin
	canvas_write_json(app, sb) // canvas.odin: the overview last left and where each tile is
	// Save open/pinned standalone plugin tabs so pinned plugins survive restarts.
	plug_n := 0
	for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Plugin do continue
		if plug_n == 0 do strings.write_string(sb, `,"plugins":[`)
		else do strings.write_byte(sb, ',')
		layout_write_agent(app, sb, ai)
		plug_n += 1
	}
	if plug_n > 0 do strings.write_byte(sb, ']')
	strings.write_string(sb, "}\n")
}

// ── Write (off the main thread, never overlapping) ───────────────────────────

Layout_Write_Job :: struct {
	path:  string,
	bytes: []u8,
}

layout_write_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := (^Layout_Write_Job)(p)
	if !store_may_write(job.path) do return // store_file.odin
	_ = save_or_keep(job.path, string(job.bytes)) // save_keep.odin: it holds the drafts too
}

@(private = "file")
layout_write_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	job := (^Layout_Write_Job)(p)
	ha := runtime.heap_allocator()
	delete(job.path, ha)
	delete(job.bytes, ha)
	free(job, ha)
	g_app.layout_store.writing = false
	if g_app.layout_store.write_again {
		g_app.layout_store.write_again = false
		layout_store_save(&g_app)
	}
}

layout_store_save :: proc(app: ^App_State) {
	ls := &app.layout_store
	if len(ls.path) == 0 do return
	if ls.writing {
		ls.write_again = true
		return
	}
	sb := strings.builder_make(0, 2048, context.temp_allocator)
	layout_serialize(app, &sb)
	h := fnv_bytes(sb.buf[:])
	if h == ls.saved_hash do return
	ls.saved_hash = h
	ha := runtime.heap_allocator()
	job := new(Layout_Write_Job, ha)
	job.path = strings.clone(ls.path, ha)
	job.bytes = make([]u8, len(sb.buf), ha)
	copy(job.bytes, sb.buf[:])
	ls.writing = true
	diri_os_dispatch_async_bg(layout_write_work, layout_write_done, job)
}

// ── Decode / restore ─────────────────────────────────────────────────────────

// Runs once, after the first daemon sync has built the sidebar (so thread ids resolve).
layout_store_restore_once :: proc(app: ^App_State) {
	ls := &app.layout_store
	if ls.restored || !app.prefs_synced_once do return
	ls.restored = true
	if len(ls.path) == 0 do return
	d1_rows_restore(app) // diri1_rows.odin: first, so its rows are found below
	if root, _ := store_open(.Layout, ls.path); root != nil do layout_restore(app, root)
	dterm_client_sync_rows(app) // dterm_client.odin: daemon terminals the layout didn't show
	ls.last_sig = layout_signature(app)
	sb := strings.builder_make(0, 2048, context.temp_allocator)
	layout_serialize(app, &sb)
	ls.saved_hash = fnv_bytes(sb.buf[:])
}

@(private = "file")
Layout_Pending :: struct {
	src_k:    int,
	count:    int,
	focused:  int,
	lead:     int,
	ids:      [MAX_SPLIT_PANES]string,
	draft:    [MAX_SPLIT_PANES]bool,
	group:    [MAX_SPLIT_PANES]int,
	nodes:    [MAX_SPLIT_NODES]Split_Node,
	node_cnt: int,
	tree_ok:  bool,
}

@(private = "file")
parse_node :: proc(v: json.Value, p: ^Layout_Pending) -> int {
	o, ok := v.(json.Object)
	if !ok || p.node_cnt >= MAX_SPLIT_NODES do return -1
	me := p.node_cnt
	p.node_cnt += 1
	if _, leaf := o["p"]; leaf {
		pi := json_obj_int(o, "p", -1)
		if pi < 0 || pi >= p.count do return -1
		p.nodes[me] = Split_Node{dir = .Leaf, pane = i8(pi), fold = json_obj_int(o, "f", 0) == 1}
		return me
	}
	d := json_obj_str(o, "d", "")
	dir: Split_Dir = d == "row" ? .Row : (d == "col" ? .Column : .Leaf)
	if dir == .Leaf do return -1
	av, has_a := o["a"]
	bv, has_b := o["b"]
	if !has_a || !has_b do return -1
	a := parse_node(av, p)
	b := parse_node(bv, p)
	if a < 0 || b < 0 do return -1
	p.nodes[me] = Split_Node{dir = dir, a = i8(a), b = i8(b), ratio = clamp(json_obj_f32(o, "r", 0.5), 0.05, 0.95)}
	return me
}

@(private = "file")
make_terminal :: proc(app: ^App_State, o: json.Object) -> string {
	kind_s := json_obj_str(o, "agent", "Shell")
	agent := Tui_Agent_Kind.Shell
	for k in Tui_Agent_Kind {
		if fmt.tprint(k) == kind_s {
			agent = k
			break
		}
	}
	if dt := json_obj_str(o, "dt", ""); len(dt) > 0 { // one row per daemon terminal
		if di := dterm_agent_index(app, dt); di >= 0 do return strings.clone(agent_id(&app.agents[di]), context.temp_allocator)
	}
	rid := json_obj_str(o, "row", "")
	if len(rid) > 0 && find_agent_idx_by_id(app, rid) >= 0 do return rid // diri1_rows.odin made this one already
	idx := alloc_agent_at_front(app)
	if idx < 0 do return ""
	project := json_obj_str(o, "project", "")
	cwd := json_obj_str(o, "cwd", "")
	title := json_obj_str(o, "title", "")
	if len(title) == 0 do title = tui_agent_display_name(agent)
	resume := json_obj_str(o, "resume", "")
	ts := json_obj_i64(o, "ts", 0)
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Terminal_Data{agent = agent},
		group   = layout_group_by_path(app, project),
		sort_ts = ts > 0 ? ts : diri_now_unix(),
	}
	td := row_terminal(a)
	td.cwd_len = copy(td.cwd_buf[:], cwd)
	a.project_path_len = copy(a.project_path_buf[:], project)
	a.title_len = copy(a.title_buf[:], title)
	a.named = json_obj_bool(o, "named", false)
	td.resume_len = copy(td.resume_buf[:], resume)
	td.icon = u8(clamp(json_obj_i64(o, "icon", 0), 0, i64(len(Term_Prog_Icon) - 1)))
	if dt := json_obj_str(o, "dt", ""); len(dt) > 0 && len(dt) <= len(td.dterm_id_buf) do td.dterm_id_len = copy(td.dterm_id_buf[:], dt)
	if d1 := json_obj_str(o, "d1_sid", ""); d1h_sid_ok(d1) do td.d1_sid_len = copy(td.d1_sid_buf[:], d1)
	if dt := row_dterm_id(a); term_row_is_dterm_id(dt) { // term_family_app.odin
		a.id_len = copy(a.id_buf[:], dt)
	} else if term_row_is_dterm_id(rid) {
		a.id_len = copy(a.id_buf[:], rid)
	} else {
		_ = term_row_new_id(a)
	}
	a.parent_id_len = copy(a.parent_id_buf[:], json_obj_str(o, "parent", ""))
	return strings.clone(agent_id(a), context.temp_allocator)
}

make_diff :: proc(app: ^App_State, o: json.Object) -> string {
	if diff_agent_idx(app) >= 0 do return DIFF_AGENT_ID
	cwd := json_obj_str(o, "cwd", "")
	src := json_obj_str(o, "src", "")
	si := find_agent_idx_by_id(app, src)
	if len(cwd) == 0 || (si < 0 && len(src) > 0) do return ""
	scope := json_obj_int(o, "scope", int(Diff_Scope.Uncommitted))
	if scope < 0 || scope > int(max(Diff_Scope)) do scope = int(Diff_Scope.Uncommitted)
	gidx := si >= 0 ? app.agents[si].group : layout_group_by_path(app, cwd) // no chat: opened on a project
	_, saved := o["changes_folds"]
	if (saved || json_obj_str(o,"changes_file","") != "") && !changes_target_valid(app, src, cwd, gidx) do return ""
	if src == "" && gidx < 0 do return ""
	if si >= 0 {
		if remote_agent_is(&app.agents[si]) || app.agents[si].cloud_session do return ""
		if st := app_store_thread_for_agent(app,si); st != nil && st.host != "" do return ""
	}
	changes_route(app, cwd, src, Diff_Scope(scope), project = gidx)
	if m := g_dv.multi; m != nil {
		path := json_obj_str(o,"changes_file","")
		if changes_relative(path) && strings.contains(path,"/") do changes_own(&m.wanted,path)
		if arr,ok := o["changes_folds"].(json.Array); ok {
			h := runtime.heap_allocator()
			m.pending_folds = make([dynamic]string,h)
			for item in arr {
				fold,valid := item.(json.String)
				if valid && changes_relative(fold) do append(&m.pending_folds,strings.clone(fold,h))
				if len(m.pending_folds) == 64 do break
			}
		}
	}
	if diff_agent_alloc(app, gidx) < 0 { changes_close(&g_dv); return "" }
	if json_obj_str(o, "mode", "") == "files" {
		diff_view_set_mode(app, .Files)
		if f := json_obj_str(o, "file", ""); len(f) > 0 do fv_open(strings.clone(f, context.temp_allocator))
	} else if g_dv.multi != nil {
		diff_view_set_mode(app, .Changes)
	}
	return DIFF_AGENT_ID
}

layout_make_terminal :: proc(app: ^App_State, o: json.Object) -> string {
	return make_terminal(app, o)
}

// Resolves one pane record to a session id, creating terminal / browser / diff sessions as needed.
// Empty = the session no longer exists.
@(private = "file")
resolve_pane :: proc(app: ^App_State, v: json.Value) -> (id: string) {
	o, ok := v.(json.Object)
	if !ok do return ""
	switch json_obj_str(o, "k", "") {
	case "chat", "note", "remote":
		id = json_obj_str(o, "id", "")
		if find_agent_idx_by_id(app, id) < 0 do id = ""
	case "term":
		if d1_row_closed(&app.d1_rows, json_obj_str(o, "dt", json_obj_str(o, "row", ""))) do return // on the phone since
		id = make_terminal(app, o)
	case "browser":
		url := json_obj_str(o, "url", "")
		if idx := create_browser_session(app, layout_group_by_path(app, json_obj_str(o, "project", "")), url); idx >= 0 {
			agent_tab_mark(app_browser_for_agent(app, idx), json_obj_str(o, "chat", ""), json_obj_str(o, "tab", ""))
			id = strings.clone(agent_id(&app.agents[idx]), context.temp_allocator)
		}
	case "phone":
		if HAS_PHONE_PANE {
			if idx := create_phone_session(app, layout_group_by_path(app, json_obj_str(o, "project", "")), show = false); idx >= 0 {
				if pp := app_phone_for_agent(app, idx); pp != nil {
					pp.landscape = json_obj_bool(o, "landscape", false)
				}
				id = strings.clone(agent_id(&app.agents[idx]), context.temp_allocator)
			}
		}
	case "diff":
		id = make_diff(app, o)
	case "plugin":
		pid := json_obj_str(o, "plugin_id", "")
		gidx := layout_group_by_path(app, json_obj_str(o, "project", ""))
		if idx := plugin_open_tab(app, pid, gidx, select_now = false); idx >= 0 {
			if json_obj_bool(o, "pinned", false) do app.agents[idx].pinned = true
			id = strings.clone(agent_id(&app.agents[idx]), context.temp_allocator)
		}
	}
	if k := json_obj_str(o, "k", ""); (k == "browser" || k == "phone" || k == "diff" || k == "plugin") && json_obj_bool(o, "named", false) {
		if i := find_agent_idx_by_id(app, id); i >= 0 {
			a := &app.agents[i]
			a.title_len = set_buf(a.title_buf[:], json_obj_str(o, "title", ""))
			a.named = a.title_len > 0
		}
	}
	return
}

layout_restore_from_bytes :: proc(app: ^App_State, data: []u8) {
	if root, _ := store_parse(.Layout, data); root != nil do layout_restore(app, root)
}

layout_restore :: proc(app: ^App_State, root: json.Object) {
	hydrate_saved_notes_once(app)
	prev_active := strings.clone(app.active_agent >= 0 && app.active_agent < app.agent_count ? agent_id(&app.agents[app.active_agent]) : "", context.temp_allocator)

	if sv, has := root["sidebar_open"]; has {
		if b, is_b := sv.(json.Boolean); is_b && b != app.sidebar_open {
			app.sidebar_open = b
			app.sidebar_open_sp = spring_init(b ? 1.0 : 0.0)
		}
	}

	checkout_read_json(&app.checkout, root) // checkout.odin: the branch each project starts from
	home_draft_read_json(app, root) // before the ⌘T restore below enters its draft
	if hv, has := root["files_list_hidden"]; has {
		if b, is_b := hv.(json.Boolean); is_b do g_dv.list_hidden = bool(b)
	}
	sbg_tree_read_json(app, root) // sidebar_tree.odin: collapsed parent rows
	if on, ok := root["active_on_top"].(json.Boolean); ok do sbu_restore(app, bool(on)) // sidebar_gather.odin
	if pv, has := root["plugins"]; has {
		if arr, is_arr := pv.(json.Array); is_arr {
			for item in arr do _ = resolve_pane(app, item)
		}
	}
	if co, is_obj := root["canvas"].(json.Object); is_obj { // canvas.odin
		canvas_read_json(co)
	}
	ao, _ := root["active"].(json.Object)
	active_k := json_obj_int(ao, "split", -1)

	// 1. Resolve every pane to a session id first: creating sessions shifts agent indices.
	pend: [MAX_SPLITS]Layout_Pending
	npend := 0
	if arr, is_arr := root["splits"].(json.Array); is_arr {
		for sv, k in arr {
			if npend >= MAX_SPLITS do break
			so, is_obj := sv.(json.Object)
			if !is_obj do continue
			panes, has_panes := so["panes"].(json.Array)
			if !has_panes || len(panes) < 2 || len(panes) > MAX_SPLIT_PANES do continue
			p := &pend[npend]
			p.src_k = k
			p.count = len(panes)
			p.focused = json_obj_int(so, "focused", 0)
			p.lead = json_obj_int(so, "lead", 0)
			for pv, pi in panes {
				po, _ := pv.(json.Object)
				if json_obj_str(po, "k", "") == "draft" {
					p.draft[pi] = true
					p.group[pi] = layout_group_by_path(app, json_obj_str(po, "project", ""))
				} else {
					p.ids[pi] = resolve_pane(app, pv)
				}
			}
			if tv, has_t := so["tree"]; has_t {
				p.tree_ok = parse_node(tv, p) == 0
			}
			npend += 1
		}
	}

	// 2. Build the split tabs from ids.
	active_si := -1
	for k in 0 ..< npend {
		p := &pend[k]
		free_si := -1
		for s in 0 ..< MAX_SPLITS {
			if !app.splits[s].active {
				free_si = s
				break
			}
		}
		if free_si < 0 do break
		sp := &app.splits[free_si]
		sp^ = Split_Tab{active = true, pane_count = p.count}
		for pi in 0 ..< p.count {
			sp.panes[pi] = -1
			if p.draft[pi] {
				app.split_draft_seq += 1
				sp.draft_serial[pi] = app.split_draft_seq
				sp.draft_group[pi] = p.group[pi]
			} else if idx := find_agent_idx_by_id(app, p.ids[pi]); len(p.ids[pi]) > 0 && idx >= 0 {
				sp.panes[pi] = idx
				split_set_pane_id(sp, pi, p.ids[pi])
			}
		}
		if p.tree_ok {
			sp.nodes = p.nodes
			sp.node_count = p.node_cnt
		}
		split_tree_ensure(sp)
		sp.focused = clamp(p.focused, 0, p.count - 1)
		sp.lead = split_key(sp, clamp(p.lead, 0, p.count - 1))
		for pi := sp.pane_count - 1; pi >= 0; pi -= 1 {
			if sp.panes[pi] < 0 && sp.draft_serial[pi] == 0 do split_drop_pane(sp, pi, nil)
		}
		live := 0
		for pi in 0 ..< sp.pane_count {
			if sp.panes[pi] >= 0 do live += 1
		}
		if sp.pane_count < 2 || (live == 0 && p.src_k != active_k) {
			sp^ = Split_Tab{}
			continue
		}
		if p.src_k == active_k do active_si = free_si
	}

	// 3. What was on screen.
	if app.onboarding.active do return
	// The split on screen may hold the chat that was already active, so selecting it is no switch.
	defer if si := split_active_index(app); si >= 0 do restore_split_scroll_positions(app, si)
	if active_si >= 0 {
		sp := &app.splits[active_si]
		app.split_vis.pane_scrolls = {}
		if split_is_draft(sp, sp.focused) {
			_ = app_set_active(app, -1)
			split_focus_draft(app, active_si, sp.focused)
		} else {
			select_agent(app, sp.panes[sp.focused])
		}
		split_spawn_visible_terms(app, active_si)
		return
	}
	if po, has_pane := ao["pane"]; has_pane {
		if id := resolve_pane(app, po); len(id) > 0 {
			if idx := find_agent_idx_by_id(app, id); idx >= 0 {
				select_agent(app, idx)
				return
			}
		}
	} else if hv, has_home := ao["home"]; has_home {
		hp, _ := hv.(json.String)
		start_new_chat_home(app, layout_group_by_path(app, hp))
		return
	}
	// Nothing recorded (or it is gone): keep what the daemon sync chose.
	if idx := find_agent_idx_by_id(app, prev_active); len(prev_active) > 0 && idx >= 0 && idx != app.active_agent {
		select_agent(app, idx)
	}
}
